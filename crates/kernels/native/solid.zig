//! Suma, resta e intersección de sólidos.
//!
//! Cada triángulo se corta por donde lo atraviesan los del otro cuerpo, cada trozo se
//! conserva o no según esté dentro o fuera, y los trozos de una misma cara se vuelven a
//! juntar. Las cuentas van en doble precisión.
//!
//! Casi todo se reparte entre hilos. Los trozos en que se divide el trabajo no dependen
//! de cuántos hay, y lo que hace cada uno se junta en orden, así que el resultado tampoco.

const std = @import("std");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const must = memory.must;

const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const List = std.ArrayListUnmanaged;
const Atomic = std.atomic.Value;
const none: u32 = std.math.maxInt(u32);

const P = [3]f32;
const Uv = [2]f32;
const V = @Vector(3, f64);
const F4 = @Vector(4, f32);

inline fn by(v: V, s: f64) V {
    return v * @as(V, @splat(s));
}
inline fn dot(a: V, b: V) f64 {
    const c = a * b;
    return c[0] + c[1] + c[2];
}
inline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
inline fn length(a: V) f64 {
    return @sqrt(dot(a, a));
}
/// El siguiente de `i` en un anillo de `n`, y el anterior.
inline fn after(i: usize, n: usize) usize {
    return if (i + 1 == n) 0 else i + 1;
}
inline fn before(i: usize, n: usize) usize {
    return if (i == 0) n - 1 else i - 1;
}

// ------------------------------------------------------------------ frontera

pub const How = enum(u32) { join, subtract, common };

/// Los dos cuerpos seguidos: primero el que manda y luego el otro.
pub const Input = struct {
    positions: []const P,
    corners: []const u32,
    ends: []const u32,
    /// Por esquina, o vacío.
    uvs: []const Uv,
    /// Por triángulo, sus esquinas en `corners`. Los de cada cara van seguidos, en orden.
    triangles: []const [3]u32,
    /// Del primero.
    own_points: u32,
    own_faces: u32,
    how: How,

    fn start(in: *const Input, face: usize) usize {
        return if (face == 0) 0 else in.ends[face - 1];
    }
    /// Una cara de `n` lados son `n - 2` triángulos.
    fn firstTriangle(in: *const Input, face: usize) usize {
        return in.start(face) - 2 * face;
    }
};

pub const Output = struct {
    positions: []P,
    corners: []u32,
    ends: []u32,
    uvs: []Uv,
    /// Aristas sin pareja que no tenían los originales.
    open: u32,
};

/// `a` es una arena, en la que queda el resultado.
pub fn solve(a: Allocator, in: *const Input, pool: ?*tasks.Pool) Output {
    // Si la unión no queda limpia, los cuerpos se tocan de una forma ambigua: se aparta
    // el segundo una distancia que no se nota y se vuelve a probar.
    const moves = [_]V{ .{ 0, 0, 0 }, .{ 5.3, -7.9, 6.7 }, .{ -23, 17, 11 }, .{ 61, 43, -71 } };
    var best: Output = undefined;
    var crowded: u32 = 0;
    for (moves, 0..) |move, turn| {
        var s: Solver = .{ .in = in, .pool = pool, .arena = .init(memory.a), .a = undefined };
        for (&s.arenas) |*own| own.* = .init(memory.a);
        defer {
            s.arena.deinit();
            for (&s.arenas) |*own| own.deinit();
        }
        s.a = s.arena.allocator();
        s.prepare(move);
        s.intersect();
        s.weld();
        const old = s.unite();
        s.choose();
        s.stitch();
        s.merge();
        s.straighten();
        var now = s.faults();
        if (old.open == 0 and now.open > 0) {
            s.heal();
            now = s.faults();
        }
        if (old.crowded == 0 and now.crowded > 0) {
            s.flatten();
            now = s.faults();
        }
        const open = now.open -| old.open;
        const worse = now.crowded -| old.crowded;
        if (turn == 0 or open < best.open or (open == best.open and worse < crowded)) {
            best = s.write(a, open);
            crowded = worse;
        }
        // En mallas enormes siempre queda alguna, y otro intento costaría lo mismo para nada.
        if (best.open == 0 and crowded <= in.triangles.len / 20000) break;
    }
    return best;
}

// ------------------------------------------------------------------ búsquedas

/// Caja en precisión simple. Quien la hace le deja holgura para el redondeo.
const Box = extern struct {
    low: P = @splat(std.math.inf(f32)),
    id: u32 = 0,
    high: P = @splat(-std.math.inf(f32)),
    count: u32 = 0,

    fn around(points: []const V, margin: f64, id: u32) Box {
        var low = points[0];
        var high = points[0];
        for (points[1..]) |p| {
            low = @min(low, p);
            high = @max(high, p);
        }
        const room: V = @splat(margin);
        return .{
            .low = @as(@Vector(3, f32), @floatCast(low - room)),
            .id = id,
            .high = @as(@Vector(3, f32), @floatCast(high + room)),
        };
    }
    inline fn meets(b: *const Box, o: *const Box) bool {
        // El cuarto carril lleva otra cosa.
        const first = @as(F4, @bitCast([4]f32{ b.low[0], b.low[1], b.low[2], 0 })) <= @as(F4, .{ o.high[0], o.high[1], o.high[2], 0 });
        const second = @as(F4, .{ o.low[0], o.low[1], o.low[2], 0 }) <= @as(F4, .{ b.high[0], b.high[1], b.high[2], 0 });
        return @reduce(.And, first) and @reduce(.And, second);
    }
    fn add(b: *Box, o: *const Box) void {
        b.low = @min(@as(@Vector(3, f32), b.low), @as(@Vector(3, f32), o.low));
        b.high = @max(@as(@Vector(3, f32), b.high), @as(@Vector(3, f32), o.high));
    }
    fn middle(b: *const Box, axis: usize) f32 {
        return b.low[axis] + b.high[axis];
    }
};

/// Árbol de cajas partido siempre por la mitad.
const Tree = struct {
    /// En cada nudo, `id` es el primero de los suyos en `items`, o si `count` es 0, el
    /// primero de sus dos hijos.
    nodes: []Box,
    items: []Box,
    pool: ?*tasks.Pool,

    /// Reordena `items`.
    fn build(a: Allocator, items: []Box, pool: ?*tasks.Pool) Tree {
        const t: Tree = .{ .nodes = must(a.alloc(Box, items.len + 1)), .items = items, .pool = pool };
        t.grow(.{ .node = 0, .next = 1, .from = 0, .count = @intCast(items.len) });
        return t;
    }

    const Branch = struct { node: u32, next: u32, from: u32, count: u32 };
    const Fork = struct {
        tree: *const Tree,
        two: [2]Branch,

        fn side(raw: *const anyopaque, i: usize) callconv(.c) void {
            const f: *const Fork = @ptrCast(@alignCast(raw));
            f.tree.grow(f.two[i]);
        }
    };

    /// Lo que cuelga de un nudo con `n` ocupa como mucho `n - 2` sitios desde `next`, así
    /// que las dos mitades se pueden hacer a la vez.
    fn grow(t: *const Tree, b: Branch) void {
        const own = t.items[b.from..][0..b.count];
        var box: Box = .{ .id = b.from, .count = b.count };
        var centers: Box = .{};
        for (own) |*o| {
            box.add(o);
            const c = @as(@Vector(3, f32), o.low) + @as(@Vector(3, f32), o.high);
            centers.low = @min(@as(@Vector(3, f32), centers.low), c);
            centers.high = @max(@as(@Vector(3, f32), centers.high), c);
        }
        if (own.len > 4) {
            const size: P = @as(@Vector(3, f32), centers.high) - @as(@Vector(3, f32), centers.low);
            const axis: usize = if (size[0] >= size[1]) (if (size[0] >= size[2]) 0 else 2) else (if (size[1] >= size[2]) 1 else 2);
            const half = b.count / 2;
            select(own, half, axis);
            box.id = b.next;
            box.count = 0;
            const fork: Fork = .{ .tree = t, .two = .{
                .{ .node = b.next, .next = b.next + 2, .from = b.from, .count = half },
                .{ .node = b.next + 1, .next = b.next + half, .from = b.from + half, .count = b.count - half },
            } };
            if (own.len > 6000) if (t.pool) |p| {
                p.run(2, &fork, Fork.side);
                t.nodes[b.node] = box;
                return;
            };
            t.grow(fork.two[0]);
            t.grow(fork.two[1]);
        }
        t.nodes[b.node] = box;
    }

    /// Deja a la izquierda de `at` los que tienen el centro más bajo.
    fn select(list: []Box, at: usize, axis: usize) void {
        var low: isize = 0;
        var high: isize = @intCast(list.len - 1);
        while (low < high) {
            const pivot = list[@intCast(@divTrunc(low + high, 2))].middle(axis);
            var i = low;
            var j = high;
            while (i <= j) {
                while (list[@intCast(i)].middle(axis) < pivot) i += 1;
                while (list[@intCast(j)].middle(axis) > pivot) j -= 1;
                if (i <= j) {
                    std.mem.swap(Box, &list[@intCast(i)], &list[@intCast(j)]);
                    i += 1;
                    j -= 1;
                }
            }
            if (at <= j) high = j else if (at >= i) low = i else return;
        }
    }

    /// Añade a `found` los `id` de los que tocan la caja.
    fn find(t: *const Tree, box: *const Box, a: Allocator, found: *List(u32)) void {
        if (t.items.len == 0) return;
        var stack: [64]u32 = undefined;
        stack[0] = 0;
        var depth: usize = 1;
        while (depth > 0) {
            depth -= 1;
            const n = &t.nodes[stack[depth]];
            if (!n.meets(box)) continue;
            if (n.count == 0) {
                stack[depth] = n.id + 1;
                stack[depth + 1] = n.id;
                depth += 2;
            } else for (t.items[n.id..][0..n.count]) |*o| {
                if (o.meets(box)) must(found.append(a, o.id));
            }
        }
    }
};

/// Una arista de una cara, vista desde ella.
const Side = struct {
    low: u32,
    high: u32,
    owner: u32,
    /// Su sitio en la cara, por dos, más uno si va de `low` a `high`.
    place: u32,

    fn of(a: u32, b: u32, owner: usize, place: usize) Side {
        const up = a < b;
        return .{
            .low = @min(a, b),
            .high = @max(a, b),
            .owner = @intCast(owner),
            .place = @intCast(place * 2 + @intFromBool(up)),
        };
    }
    fn way(s: Side) i32 {
        return if (s.place & 1 == 1) 1 else -1;
    }
    fn less(_: void, x: Side, y: Side) bool {
        return x.high < y.high;
    }
};

/// Aristas ordenadas por sus dos vértices, y a igualdad como estaban. Se reparten en
/// montones según el primero, y cada montón cabe en la caché y se ordena aparte.
const Sides = struct {
    list: []Side,
    starts: [heaps + 1]u32,

    const heaps = 256;

    /// Recorre las aristas de un montón, de una en una con todas sus caras.
    const Each = struct {
        list: []const Side,

        fn next(e: *Each) ?[]const Side {
            while (e.list.len > 0) {
                const first = e.list[0];
                var n: usize = 1;
                while (n < e.list.len and e.list[n].high == first.high and e.list[n].low == first.low) n += 1;
                defer e.list = e.list[n..];
                if (first.low != first.high) return e.list[0..n];
            }
            return null;
        }
    };
    fn heap(s: *const Sides, i: usize) Each {
        return .{ .list = s.list[s.starts[i]..s.starts[i + 1]] };
    }

    const Sorter = struct {
        from: []Side,
        to: []Side,
        shift: u5,
        counts: [][heaps]u32,
        starts: *[heaps + 1]u32,

        fn count(s: *const Sorter, part: usize, from: usize, to: usize) void {
            const own = &s.counts[part];
            @memset(own, 0);
            for (s.from[from..to]) |x| own[x.low >> s.shift] += 1;
        }
        fn scatter(s: *const Sorter, part: usize, from: usize, to: usize) void {
            const own = &s.counts[part];
            for (s.from[from..to]) |x| {
                const at = &own[x.low >> s.shift];
                s.to[at.*] = x;
                at.* += 1;
            }
        }
        fn heapOf(raw: *const anyopaque, i: usize) callconv(.c) void {
            const s: *const Sorter = @ptrCast(@alignCast(raw));
            const from = s.to[s.starts[i]..s.starts[i + 1]];
            const to = s.from[s.starts[i]..s.starts[i + 1]];
            // El primer vértice, contando; el otro, entre los pocos que queden.
            var places: [(1 << most_shift) + 1]u32 = undefined;
            const used = places[0 .. (@as(usize, 1) << s.shift) + 1];
            @memset(used, 0);
            const mask = (@as(u32, 1) << s.shift) - 1;
            for (from) |x| used[(x.low & mask) + 1] += 1;
            for (1..used.len) |k| used[k] += used[k - 1];
            for (from) |x| {
                const at = &used[x.low & mask];
                to[at.*] = x;
                at.* += 1;
            }
            var first: usize = 0;
            for (used[0 .. used.len - 1]) |end| {
                const group = to[first..end];
                first = end;
                if (group.len > 24) {
                    std.sort.block(Side, group, {}, Side.less);
                } else for (1..@max(group.len, 1)) |k| {
                    const x = group[k];
                    var j = k;
                    while (j > 0 and group[j - 1].high > x.high) : (j -= 1) group[j] = group[j - 1];
                    group[j] = x;
                }
            }
        }
    };
    const most_shift = 16;

    /// Los vértices son menores que `vertices`. Usa `list` para trabajar.
    fn sort(a: Allocator, pool: ?*tasks.Pool, list: []Side, vertices: usize) Sides {
        var out: Sides = .{ .list = list, .starts = @splat(0) };
        var shift: u5 = 0;
        while (vertices >> shift > heaps) shift += 1;
        if (shift > most_shift) @panic("demasiados vértices");
        if (vertices >> shift == heaps and vertices & ((@as(usize, 1) << shift) - 1) != 0) shift += 1;
        const grain = 1 << 14;
        var s: Sorter = .{
            .from = list,
            .to = must(a.alloc(Side, list.len)),
            .shift = shift,
            .counts = must(a.alloc([heaps]u32, tasks.parts(list.len, grain))),
            .starts = &out.starts,
        };
        tasks.split(pool, list.len, grain, @as(*const Sorter, &s), Sorter.count);
        var total: u32 = 0;
        for (0..heaps) |h| {
            out.starts[h] = total;
            for (s.counts) |*c| {
                const own = c[h];
                c[h] = total;
                total += own;
            }
        }
        out.starts[heaps] = total;
        tasks.split(pool, list.len, grain, @as(*const Sorter, &s), Sorter.scatter);
        if (list.len > grain and pool != null) {
            pool.?.run(heaps, &s, Sorter.heapOf);
        } else for (0..heaps) |h| {
            if (out.starts[h] < out.starts[h + 1]) Sorter.heapOf(&s, h);
        }
        return out;
    }
};

/// Vértices sin repetir: los que están casi en el mismo sitio son uno.
const Vertices = struct {
    points: List(V) = .empty,
    next: List(u32) = .empty,
    heads: []u32,
    near: f64,

    fn init(a: Allocator, expected: usize, near: f64) Vertices {
        const size = std.math.ceilPowerOfTwoAssert(usize, @max(expected * 2, 1024));
        const v: Vertices = .{ .heads = must(a.alloc(u32, size)), .near = near };
        @memset(v.heads, none);
        return v;
    }

    /// Las celdas son bastante mayores que la tolerancia: casi siempre basta con mirar una.
    inline fn cell(v: *const Vertices, p: V) @Vector(3, i64) {
        return @intFromFloat(@floor(by(p, 1 / (v.near * 16))));
    }
    inline fn slot(v: *const Vertices, c: @Vector(3, i64)) usize {
        const u: @Vector(3, u64) = @bitCast(c);
        const h = u[0] *% 0x9E3779B97F4A7C15 ^ u[1] *% 0xC2B2AE3D27D4EB4F ^ u[2] *% 0x165667B19E3779F9;
        return @intCast((h ^ h >> 29) & (v.heads.len - 1));
    }

    fn insert(v: *Vertices, a: Allocator, p: V, place: usize) u32 {
        const own: u32 = @intCast(v.points.items.len);
        must(v.points.append(a, p));
        must(v.next.append(a, v.heads[place]));
        v.heads[place] = own;
        return own;
    }

    /// El más cercano dentro de la tolerancia, sin contar `skip`.
    fn nearest(v: *const Vertices, p: V, skip: u32) u32 {
        const room: V = @splat(v.near);
        const low = v.cell(p - room);
        const high = v.cell(p + room);
        var best = none;
        var closest = v.near;
        var x = low[0];
        while (x <= high[0]) : (x += 1) {
            var y = low[1];
            while (y <= high[1]) : (y += 1) {
                var z = low[2];
                while (z <= high[2]) : (z += 1) {
                    var i = v.heads[v.slot(.{ x, y, z })];
                    while (i != none) : (i = v.next.items[i]) {
                        if (i == skip) continue;
                        const d = length(v.points.items[i] - p);
                        if (d < closest or (d == closest and i < best)) {
                            closest = d;
                            best = i;
                        }
                    }
                }
            }
        }
        return best;
    }

    fn add(v: *Vertices, a: Allocator, p: V) u32 {
        const known = v.nearest(p, none);
        return if (known != none) known else v.insert(a, p, v.slot(v.cell(p)));
    }
};

// --------------------------------------------------------------------- cortes

/// Por dónde atraviesa a un triángulo otro del otro cuerpo.
const Cut = struct { normal: V, offset: f64, from: V, to: V, triangle: u32, next: u32 = none };
/// Triángulo del otro cuerpo que está en el mismo plano.
const Flush = struct { triangle: u32, other: u32, next: u32 = none };
const Corner = extern struct { v: u32, uv: Uv = .{ 0, 0 } };
const Polygon = struct {
    at: [*]Corner,
    count: u32,
    face: u32,

    inline fn corners(p: Polygon) []Corner {
        return p.at[0..p.count];
    }
    inline fn next(p: Polygon, k: usize) u32 {
        return p.at[after(k, p.count)].v;
    }
};
/// Un trozo de un triángulo.
const Piece = struct { points: []const V, triangle: u32, keep: bool = false };
/// ¿Está `p` dentro del otro cuerpo?
const Ask = struct { p: V, piece: ?*Piece, face: u32, second: bool };
const Faults = struct {
    /// Aristas sin pareja, y con más de dos caras.
    open: u32 = 0,
    crowded: u32 = 0,
};

const Solver = struct {
    in: *const Input,
    pool: ?*tasks.Pool,
    arena: Arena,
    a: Allocator,
    /// La memoria de cada parte del trabajo.
    arenas: [tasks.most_parts]Arena = undefined,

    points: []V = &.{},
    near: f64 = 0,
    own_triangles: u32 = 0,
    /// De longitud 1, o cero si no tiene área. Solo de los que están donde los dos cuerpos.
    normals: []V = &.{},
    cuts: List(Cut) = .empty,
    flushes: List(Flush) = .empty,
    cut_heads: []u32 = &.{},
    flush_heads: []u32 = &.{},
    /// Por cara, si la toca el otro cuerpo.
    touched: []bool = &.{},

    vertices: Vertices = undefined,
    /// Por punto original, su vértice.
    own: []u32 = &.{},
    originals: u32 = 0,
    /// Por cara sin tocar, la primera de las que están seguidas con ella.
    parents: []Atomic(u32) = &.{},
    polygons: []Polygon = &.{},

    fn split(s: *Solver, n: usize, grain: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) void {
        tasks.split(s.pool, n, grain, context, body);
    }
    fn many(s: *Solver, comptime T: type, n: usize) []T {
        return must(s.a.alloc(T, n));
    }
    fn filled(s: *Solver, comptime T: type, n: usize, value: T) []T {
        const list = s.many(T, n);
        @memset(list, value);
        return list;
    }
    /// Junta en orden lo que ha hecho cada parte.
    fn gather(s: *Solver, comptime T: type, lists: []const List(T)) []T {
        var total: usize = 0;
        for (lists) |l| total += l.items.len;
        const all = s.many(T, total);
        const starts = s.many(usize, lists.len);
        total = 0;
        for (lists, starts) |l, *from| {
            from.* = total;
            total += l.items.len;
        }
        const Copy = struct { lists: []const List(T), starts: []const usize, all: []T };
        s.split(lists.len, if (total > 1 << 14) 1 else lists.len, Copy{ .lists = lists, .starts = starts, .all = all }, struct {
            fn copy(c: Copy, _: usize, from: usize, to: usize) void {
                for (c.lists[from..to], c.starts[from..to]) |l, at| @memcpy(c.all[at..][0..l.items.len], l.items);
            }
        }.copy);
        return all;
    }

    inline fn corner(s: *const Solver, t: usize, k: usize) V {
        return s.points[s.in.corners[s.in.triangles[t][k]]];
    }
    inline fn three(s: *const Solver, t: usize) [3]V {
        return .{ s.corner(t, 0), s.corner(t, 1), s.corner(t, 2) };
    }

    fn prepare(s: *Solver, move: V) void {
        const in = s.in;
        var top: f32 = 0;
        for (in.positions) |p| {
            top = @max(top, @max(@abs(p[0]), @max(@abs(p[1]), @abs(p[2]))));
        }
        s.near = @max(@as(f64, top) * 1e-6, 1e-30);
        s.own_triangles = @intCast(in.firstTriangle(in.own_faces));
        s.points = s.many(V, in.positions.len);
        const Move = struct { s: *Solver, by: V };
        s.split(s.points.len, 1 << 14, Move{ .s = s, .by = by(move, s.near) }, struct {
            fn part(c: Move, _: usize, from: usize, to: usize) void {
                for (from..to) |i| {
                    const p: V = @as(@Vector(3, f32), c.s.in.positions[i]);
                    c.s.points[i] = if (i < c.s.in.own_points) p else p + c.by;
                }
            }
        }.part);
        s.touched = s.filled(bool, in.ends.len, false);
        s.normals = s.many(V, in.triangles.len);
        s.cut_heads = s.filled(u32, in.triangles.len, none);
        s.flush_heads = s.filled(u32, in.triangles.len, none);
    }

    // -------------------------------------------------------------- cruces

    /// Los triángulos `from..to` que llegan a la zona `within`, y mide su plano.
    fn reaching(s: *Solver, first: usize, last: usize, within: *const Box) []Box {
        const Context = struct { s: *Solver, first: usize, within: *const Box, lists: [tasks.most_parts]List(Box) };
        var c: Context = .{ .s = s, .first = first, .within = within, .lists = @splat(.empty) };
        s.split(last - first, 4096, &c, struct {
            fn part(x: *Context, i: usize, from: usize, to: usize) void {
                const a = x.s.arenas[i].allocator();
                for (x.first + from..x.first + to) |t| {
                    const p = x.s.three(t);
                    const box: Box = .around(&p, x.s.near * 1.2, @intCast(t));
                    if (!box.meets(x.within)) continue;
                    must(x.lists[i].append(a, box));
                    const u = p[1] - p[0];
                    const v = p[2] - p[0];
                    const n = cross(u, v);
                    const size = length(n);
                    const longest = @max(length(u), @max(length(v), length(v - u)));
                    // Más estrecho que el margen: no tiene un plano fiable.
                    x.s.normals[t] = if (size > longest * x.s.near) by(n, 1 / size) else @splat(0);
                }
            }
        }.part);
        return s.gather(Box, &c.lists);
    }

    fn intersect(s: *Solver) void {
        const in = s.in;
        const own = s.points[0..in.own_points];
        const rest = s.points[in.own_points..];
        if (own.len == 0 or rest.len == 0) return;
        // Solo importa la zona en la que están los dos.
        const margin = s.near * 2;
        const a: Box = .around(own, margin, 0);
        const b: Box = .around(rest, margin, 0);
        const mine = s.reaching(0, s.own_triangles, &b);
        const others = s.reaching(s.own_triangles, in.triangles.len, &a);
        if (mine.len == 0 or others.len == 0) return;
        const tree: Tree = .build(s.a, others, s.pool);

        const Context = struct {
            s: *Solver,
            tree: *const Tree,
            mine: []const Box,
            cuts: [tasks.most_parts]List(Cut) = @splat(.empty),
            flushes: [tasks.most_parts]List(Flush) = @splat(.empty),
        };
        var c: Context = .{ .s = s, .tree = &tree, .mine = mine };
        s.split(mine.len, 256, &c, struct {
            fn part(x: *Context, i: usize, from: usize, to: usize) void {
                const own_a = x.s.arenas[i].allocator();
                var meeting: Meeting = .{ .s = x.s, .a = own_a, .cuts = &x.cuts[i], .flushes = &x.flushes[i] };
                var found: List(u32) = .empty;
                for (x.mine[from..to]) |*box| {
                    found.clearRetainingCapacity();
                    x.tree.find(box, own_a, &found);
                    for (found.items) |o| meeting.meet(box.id, o);
                }
            }
        }.part);
        s.cuts = .fromOwnedSlice(s.gather(Cut, &c.cuts));
        s.flushes = .fromOwnedSlice(s.gather(Flush, &c.flushes));
        for (s.cuts.items, 0..) |*cut, i| {
            cut.next = s.cut_heads[cut.triangle];
            s.cut_heads[cut.triangle] = @intCast(i);
        }
        for (s.flushes.items, 0..) |*flush, i| {
            flush.next = s.flush_heads[flush.triangle];
            s.flush_heads[flush.triangle] = @intCast(i);
        }
        // Se ha tocado una cara si alguno de sus triángulos tiene un corte.
        s.split(in.ends.len, 8192, s, struct {
            fn part(x: *Solver, _: usize, from: usize, to: usize) void {
                for (from..to) |f| {
                    for (x.cut_heads[x.in.firstTriangle(f)..x.in.firstTriangle(f + 1)]) |head| {
                        if (head != none) x.touched[f] = true;
                    }
                }
            }
        }.part);
    }

    const Meeting = struct {
        s: *const Solver,
        a: Allocator,
        cuts: *List(Cut),
        flushes: *List(Flush),

        fn addCut(m: *Meeting, t: u32, normal: V, on: V, from: V, to: V) void {
            must(m.cuts.append(m.a, .{ .normal = normal, .offset = dot(normal, on), .from = from, .to = to, .triangle = t }));
        }

        /// Los puntos en que un triángulo toca un plano, según sus distancias a él.
        fn crossing(p: *const [3]V, d: *const [3]f64) ?[2]V {
            var out: [2]V = undefined;
            var count: usize = 0;
            for (0..3) |i| {
                const j = (i + 1) % 3;
                const on = if (d[i] == 0) p[i] else if (d[i] * d[j] < 0) p[i] + by(p[j] - p[i], d[i] / (d[i] - d[j])) else continue;
                if (count == 2) return null;
                out[count] = on;
                count += 1;
            }
            return if (count == 2) out else null;
        }

        fn meet(m: *Meeting, a: u32, b: u32) void {
            const s = m.s;
            const n = s.normals[a];
            const o = s.normals[b];
            if (dot(n, n) == 0 or dot(o, o) == 0) return;
            const p = s.three(a);
            const q = s.three(b);
            var da: [3]f64 = undefined;
            var db: [3]f64 = undefined;
            for (0..3) |i| {
                const d = dot(o, p[i] - q[0]);
                da[i] = if (@abs(d) <= s.near) 0 else d;
            }
            if ((da[0] > 0 and da[1] > 0 and da[2] > 0) or (da[0] < 0 and da[1] < 0 and da[2] < 0)) return;
            for (0..3) |i| {
                const d = dot(n, q[i] - p[0]);
                db[i] = if (@abs(d) <= s.near) 0 else d;
            }
            if ((db[0] > 0 and db[1] > 0 and db[2] > 0) or (db[0] < 0 and db[1] < 0 and db[2] < 0)) return;
            if ((da[0] == 0 and da[1] == 0 and da[2] == 0) or (db[0] == 0 and db[1] == 0 and db[2] == 0)) {
                for ([2][2]u32{ .{ a, b }, .{ b, a } }) |pair| {
                    must(m.flushes.append(m.a, .{ .triangle = pair[0], .other = pair[1] }));
                    const r = s.three(pair[1]);
                    for (0..3) |i| {
                        const to = r[(i + 1) % 3];
                        const way = cross(s.normals[pair[0]], to - r[i]);
                        m.addCut(pair[0], by(way, 1 / length(way)), r[i], r[i], to);
                    }
                }
                return;
            }
            var pa = crossing(&p, &da) orelse return;
            var pb = crossing(&q, &db) orelse return;
            var way = cross(n, o);
            const size = length(way);
            if (size < 1e-12) return;
            way = by(way, 1 / size);
            var ta = [2]f64{ dot(way, pa[0]), dot(way, pa[1]) };
            var tb = [2]f64{ dot(way, pb[0]), dot(way, pb[1]) };
            if (ta[0] > ta[1]) {
                std.mem.swap(f64, &ta[0], &ta[1]);
                std.mem.swap(V, &pa[0], &pa[1]);
            }
            if (tb[0] > tb[1]) {
                std.mem.swap(f64, &tb[0], &tb[1]);
                std.mem.swap(V, &pb[0], &pb[1]);
            }
            if (@min(ta[1], tb[1]) - @max(ta[0], tb[0]) <= s.near) return;
            const from = if (ta[0] > tb[0]) pa[0] else pb[0];
            const to = if (ta[1] < tb[1]) pa[1] else pb[1];
            m.addCut(a, o, q[0], from, to);
            m.addCut(b, n, p[0], from, to);
        }
    };

    // ------------------------------------------------------------ vértices

    fn weld(s: *Solver) void {
        const count = s.points.len;
        s.vertices = .init(s.a, count + s.cuts.items.len, s.near * 3);
        s.own = s.many(u32, count);
        s.originals = @intCast(count);
        const places = s.many(u32, count);
        const alone = s.many(bool, count);
        const Context = struct { s: *Solver, places: []u32, alone: []bool, together: Atomic(u32) = .init(0) };
        var c: Context = .{ .s = s, .places = places, .alone = alone };
        s.split(count, 8192, &c, struct {
            fn part(x: *Context, _: usize, from: usize, to: usize) void {
                const v = &x.s.vertices;
                for (x.s.points[from..to], x.places[from..to]) |p, *at| at.* = @intCast(v.slot(v.cell(p)));
            }
        }.part);
        const v = &s.vertices;
        must(v.points.ensureTotalCapacity(s.a, count * 5 / 4 + 1024));
        must(v.next.ensureTotalCapacity(s.a, count * 5 / 4 + 1024));
        for (s.points, places) |p, at| _ = v.insert(s.a, p, at);
        // Lo normal es que no haya ninguno repetido, y entonces ya está.
        s.split(count, 4096, &c, struct {
            fn part(x: *Context, _: usize, from: usize, to: usize) void {
                var together: u32 = 0;
                for (x.s.points[from..to], x.alone[from..to], x.s.own[from..to], from..) |p, *alone_, *own, i| {
                    own.* = @intCast(i);
                    alone_.* = x.s.vertices.nearest(p, @intCast(i)) == none;
                    together += @intFromBool(!alone_.*);
                }
                _ = x.together.fetchAdd(together, .monotonic);
            }
        }.part);
        if (c.together.load(.monotonic) == 0) return;
        v.points.clearRetainingCapacity();
        v.next.clearRetainingCapacity();
        @memset(v.heads, none);
        for (s.points, places, alone, s.own) |p, at, lonely, *own| {
            own.* = if (lonely) v.insert(s.a, p, at) else v.add(s.a, p);
        }
        s.originals = @intCast(v.points.items.len);
    }

    fn root(s: *const Solver, face: u32) u32 {
        var i = face;
        while (true) {
            const up = s.parents[i].load(.monotonic);
            if (up == i) return i;
            const top = s.parents[up].load(.monotonic);
            // Acortar el camino es seguro aunque otro lo esté haciendo: siempre se baja.
            if (top != up) _ = s.parents[i].cmpxchgWeak(up, top, .monotonic, .monotonic);
            i = top;
        }
    }

    /// Reúne las caras seguidas que no toca nada, que están todas al mismo lado, y cuenta
    /// las aristas que ya estaban mal.
    fn unite(s: *Solver) Faults {
        const in = s.in;
        s.parents = s.many(Atomic(u32), in.ends.len);
        const Context = struct {
            s: *Solver,
            list: []Side,
            sides: Sides = undefined,
            open: Atomic(u32) = .init(0),
            crowded: Atomic(u32) = .init(0),

            fn heap(raw: *const anyopaque, i: usize) callconv(.c) void {
                const x: *@This() = @constCast(@ptrCast(@alignCast(raw)));
                const own_faces = x.s.in.own_faces;
                var each = x.sides.heap(i);
                var bad: Faults = .{};
                while (each.next()) |group| {
                    tally(group, &bad);
                    const first = group[0].owner;
                    for (group[1..]) |o| {
                        if (x.s.touched[o.owner]) continue;
                        // Se une a otra de su cuerpo que tampoco esté tocada.
                        const other = if (!x.s.touched[first] and (first < own_faces) == (o.owner < own_faces)) first else for (group) |g| {
                            if (!x.s.touched[g.owner] and (g.owner < own_faces) == (o.owner < own_faces)) break g.owner;
                        } else continue;
                        x.join(o.owner, other);
                    }
                }
                _ = x.open.fetchAdd(bad.open, .monotonic);
                _ = x.crowded.fetchAdd(bad.crowded, .monotonic);
            }
            fn join(x: *@This(), one: u32, other: u32) void {
                var a = one;
                var b = other;
                while (true) {
                    a = x.s.root(a);
                    b = x.s.root(b);
                    if (a == b) return;
                    // La mayor cuelga siempre de la menor: al acabar manda la primera de todas.
                    if (a < b) std.mem.swap(u32, &a, &b);
                    if (x.s.parents[a].cmpxchgStrong(a, b, .monotonic, .monotonic) == null) return;
                }
            }
        };
        var c: Context = .{ .s = s, .list = s.many(Side, in.corners.len) };
        s.split(in.ends.len, 8192, &c, struct {
            fn part(x: *Context, _: usize, from: usize, to: usize) void {
                const own = x.s.own;
                for (from..to) |f| {
                    x.s.parents[f] = .init(@intCast(f));
                    const begin = x.s.in.start(f);
                    const face = x.s.in.corners[begin..x.s.in.ends[f]];
                    for (face, 0..) |v, k| x.list[begin + k] = .of(own[v], own[face[after(k, face.len)]], f, k);
                }
            }
        }.part);
        c.sides = .sort(s.a, s.pool, c.list, s.vertices.points.items.len);
        s.heaps(&c, Context.heap);
        return .{ .open = c.open.raw, .crowded = c.crowded.raw };
    }

    fn heaps(s: *Solver, context: *const anyopaque, task: tasks.Task) void {
        if (s.pool) |p| return p.run(Sides.heaps, context, task);
        for (0..Sides.heaps) |i| task(context, i);
    }

    fn tally(group: []const Side, bad: *Faults) void {
        var sum: i32 = 0;
        for (group) |x| sum += x.way();
        bad.open += @intFromBool(sum != 0);
        bad.crowded += @intFromBool(group.len > 2);
    }

    // ------------------------------------------------------- qué se conserva

    /// Lo que se ha hecho con una cara tocada.
    const Carved = struct { face: u32, pieces: []Piece = &.{}, polygons: []Polygon = &.{}, whole: bool = false };

    /// Decide qué queda de cada cara.
    fn choose(s: *Solver) void {
        const in = s.in;
        const faces = in.ends.len;
        var chosen: List(Carved) = .empty;
        var asks: List(Ask) = .empty;
        for (s.touched, 0..) |touched, f| {
            if (touched) {
                must(chosen.append(s.a, .{ .face = @intCast(f) }));
            } else if (s.parents[f].load(.monotonic) == f) {
                const p = s.three(in.firstTriangle(f));
                const middle = by(p[0] + p[1] + p[2], 1.0 / 3.0);
                must(asks.append(s.a, .{ .p = middle, .piece = null, .face = @intCast(f), .second = f >= in.own_faces }));
            }
        }
        const Context = struct {
            s: *Solver,
            chosen: []Carved,
            asks: [tasks.most_parts + 1]List(Ask) = @splat(.empty),
        };
        var c: Context = .{ .s = s, .chosen = chosen.items };
        c.asks[tasks.most_parts] = asks;
        s.split(chosen.items.len, 4, &c, struct {
            fn part(x: *Context, i: usize, from: usize, to: usize) void {
                var carver: Carver = .{ .s = x.s, .a = x.s.arenas[i].allocator(), .asks = &x.asks[i] };
                for (x.chosen[from..to]) |*own| carver.carve(own);
            }
        }.part);

        const all = s.gather(Ask, &c.asks);
        const inside = s.filled(Atomic(i32), all.len, .init(0));
        s.wind(all, inside, false);
        s.wind(all, inside, true);
        const answers = s.filled(bool, faces, false);
        for (all, inside) |ask, sum| {
            const within = sum.raw != 0;
            const keep = switch (in.how) {
                .join => !within,
                .common => within,
                .subtract => within == ask.second,
            };
            if (ask.piece) |piece| piece.keep = keep else answers[ask.face] = keep;
        }

        // Los vértices nuevos se numeran en orden, así que esto lo hace uno solo.
        for (chosen.items) |*own| {
            var kept: usize = 0;
            for (own.pieces) |p| kept += @intFromBool(p.keep);
            own.whole = kept == own.pieces.len;
            if (own.whole) continue;
            const list = s.many(Polygon, kept);
            var used: usize = 0;
            for (own.pieces) |*p| {
                if (!p.keep) continue;
                list[used] = s.shaped(p, own.face) orelse continue;
                used += 1;
            }
            own.polygons = list[0..used];
        }

        const whole = s.many(Corner, in.corners.len);
        const Build = struct {
            s: *Solver,
            chosen: []const Carved,
            answers: []const bool,
            whole: []Corner,
            lists: [tasks.most_parts]List(Polygon) = @splat(.empty),
        };
        var b: Build = .{ .s = s, .chosen = chosen.items, .answers = answers, .whole = whole };
        s.split(faces, 4096, &b, struct {
            fn part(x: *Build, i: usize, from: usize, to: usize) void {
                const a = x.s.arenas[i].allocator();
                const list = &x.lists[i];
                must(list.ensureTotalCapacity(a, to - from + 16));
                var at = std.sort.lowerBound(Carved, x.chosen, from, order);
                for (from..to) |f| {
                    var keep = false;
                    if (x.s.touched[f]) {
                        const own = &x.chosen[at];
                        at += 1;
                        keep = own.whole;
                        if (!keep) must(list.appendSlice(a, own.polygons));
                    } else keep = x.answers[x.s.root(@intCast(f))];
                    if (keep) if (x.s.entire(@intCast(f), x.whole)) |p| must(list.append(a, p));
                }
            }
            fn order(face: usize, own: Carved) std.math.Order {
                return std.math.order(face, own.face);
            }
        }.part);
        s.polygons = s.gather(Polygon, &b.lists);
    }

    const Carver = struct {
        s: *const Solver,
        a: Allocator,
        asks: *List(Ask),
        rough: List(Rough) = .empty,
        points: List(V) = .empty,
        distances: List(f64) = .empty,
        done: List(Piece) = .empty,

        const Rough = struct { start: u32, count: u32 };

        fn carve(c: *Carver, own: *Carved) void {
            const s = c.s;
            c.done.clearRetainingCapacity();
            for (s.in.firstTriangle(own.face)..s.in.firstTriangle(own.face + 1)) |t| {
                c.points.clearRetainingCapacity();
                c.rough.clearRetainingCapacity();
                must(c.points.appendSlice(c.a, &s.three(t)));
                must(c.rough.append(c.a, .{ .start = 0, .count = 3 }));
                var i = s.cut_heads[t];
                while (i != none) : (i = s.cuts.items[i].next) {
                    const n = c.rough.items.len;
                    for (0..n) |k| {
                        const rest = c.split(k, &s.cuts.items[i]) orelse continue;
                        must(c.rough.append(c.a, rest));
                    }
                }
                for (c.rough.items) |r| {
                    const points = must(c.a.dupe(V, c.points.items[r.start..][0..r.count]));
                    must(c.done.append(c.a, .{ .points = points, .triangle = @intCast(t) }));
                }
            }
            own.pieces = must(c.a.dupe(Piece, c.done.items));
            for (own.pieces) |*piece| {
                var middle: V = @splat(0);
                for (piece.points) |p| middle += p;
                middle = by(middle, 1 / @as(f64, @floatFromInt(piece.points.len)));
                if (s.resting(piece.triangle, middle)) |keep| {
                    piece.keep = keep;
                } else must(c.asks.append(c.a, .{
                    .p = middle,
                    .piece = piece,
                    .face = own.face,
                    .second = piece.triangle >= s.own_triangles,
                }));
            }
        }

        /// Parte un trozo por un corte, si pasa por él, y devuelve la otra mitad.
        fn split(c: *Carver, k: usize, cut: *const Cut) ?Rough {
            const near = c.s.near;
            const piece = c.rough.items[k];
            var ups = false;
            var downs = false;
            c.distances.clearRetainingCapacity();
            for (c.points.items[piece.start..][0..piece.count]) |p| {
                const far = dot(cut.normal, p) - cut.offset;
                const d = if (@abs(far) <= near) 0 else far;
                ups = ups or d > 0;
                downs = downs or d < 0;
                must(c.distances.append(c.a, d));
            }
            if (!ups or !downs) return null;
            const d = c.distances.items;
            const way = cut.to - cut.from;
            const size = length(way);
            if (size <= near) return null;
            var low: f64 = std.math.inf(f64);
            var high: f64 = -std.math.inf(f64);
            const start: u32 = @intCast(c.points.items.len);
            must(c.points.ensureUnusedCapacity(c.a, piece.count * 2 + 4));
            var middle: u32 = 0;
            const old = c.points.items[piece.start..][0..piece.count];
            for ([_]f64{ 1, -1 }) |side| {
                for (old, 0..) |p, i| {
                    const j = after(i, old.len);
                    if (d[i] * side >= 0) c.points.appendAssumeCapacity(p);
                    if (d[i] != 0 and d[i] * d[j] >= 0) continue;
                    const on = if (d[i] == 0) p else p + by(old[j] - p, d[i] / (d[i] - d[j]));
                    if (d[i] != 0) c.points.appendAssumeCapacity(on);
                    const t = dot(on - cut.from, way) / size;
                    low = @min(low, t);
                    high = @max(high, t);
                }
                if (side > 0) middle = @intCast(c.points.items.len);
            }
            if (@min(high, size) - @max(low, 0) <= near) {
                c.points.shrinkRetainingCapacity(start);
                return null;
            }
            c.rough.items[k] = .{ .start = start, .count = middle - start };
            return .{ .start = middle, .count = @as(u32, @intCast(c.points.items.len)) - middle };
        }
    };

    /// Si `p`, del triángulo `t`, está sobre una cara del otro cuerpo, dice si se conserva.
    fn resting(s: *const Solver, t: u32, p: V) ?bool {
        var i = s.flush_heads[t];
        while (i != none) : (i = s.flushes.items[i].next) {
            const o = s.flushes.items[i].other;
            const n = s.normals[o];
            const c = s.three(o);
            const within = for (0..3) |k| {
                if (dot(cross(n, c[(k + 1) % 3] - c[k]), p - c[k]) < 0) break false;
            } else true;
            // De dos caras en el mismo sitio queda, como mucho, la del primero.
            if (within) return t < s.own_triangles and (dot(n, s.normals[t]) > 0) == (s.in.how != .subtract);
        }
        return null;
    }

    /// Cuántas veces rodea un cuerpo a cada punto del otro. Se cuenta lo que atraviesa un
    /// rayo, con un criterio en las aristas que nunca cuenta dos veces ni ninguna la que
    /// comparten dos triángulos. Los puntos se reparten en una cuadrícula vista desde el
    /// rayo, y son los triángulos los que los buscan: con muchos triángulos y pocas
    /// preguntas, casi todos acaban en cuanto se miran.
    fn wind(s: *Solver, asks: []const Ask, sums: []Atomic(i32), second: bool) void {
        const Grid = struct {
            const Grid = @This();
            const Flat = struct { x: f64, y: f64, z: f64 };
            const Item = struct { q: Flat, ask: u32 };

            s: *Solver,
            sums: []Atomic(i32),
            first: usize,
            axes: [3]V,
            low: [2]f64 = @splat(std.math.inf(f64)),
            high: [2]f64 = @splat(-std.math.inf(f64)),
            scale: [2]f64 = undefined,
            side: usize = 1,
            starts: []u32 = &.{},
            items: []Item = &.{},

            inline fn turned(g: *const Grid, p: V) Flat {
                return .{ .x = dot(g.axes[0], p), .y = dot(g.axes[1], p), .z = dot(g.axes[2], p) };
            }
            inline fn bin(g: *const Grid, value: f64, axis: usize) usize {
                const at = (value - g.low[axis]) * g.scale[axis];
                const top: f64 = @floatFromInt(g.side - 1);
                return if (at > 0) @intFromFloat(@min(at, top)) else 0;
            }
            /// De qué lado de la arista queda `q`. Al recorrerla al revés da justo lo contrario.
            inline fn left(a: Flat, b: Flat, q: Flat) bool {
                const turn = b.x < a.x or (b.x == a.x and b.y < a.y);
                const p = if (turn) b else a;
                const r = if (turn) a else b;
                return ((r.x - p.x) * (q.y - p.y) - (r.y - p.y) * (q.x - p.x) > 0) != turn;
            }

            fn part(g: *const Grid, _: usize, from: usize, to: usize) void {
                for (g.first + from..g.first + to) |t| {
                    const p = g.s.three(t);
                    const c = [3]Flat{ g.turned(p[0]), g.turned(p[1]), g.turned(p[2]) };
                    const x0 = @min(c[0].x, @min(c[1].x, c[2].x));
                    const x1 = @max(c[0].x, @max(c[1].x, c[2].x));
                    const y0 = @min(c[0].y, @min(c[1].y, c[2].y));
                    const y1 = @max(c[0].y, @max(c[1].y, c[2].y));
                    if (x1 < g.low[0] or x0 > g.high[0] or y1 < g.low[1] or y0 > g.high[1]) continue;
                    const last = g.bin(x1, 0);
                    for (g.bin(y0, 1)..g.bin(y1, 1) + 1) |y| {
                        const row = y * g.side;
                        for (g.items[g.starts[row + g.bin(x0, 0)]..g.starts[row + last + 1]]) |*item| {
                            const q = item.q;
                            const one = left(c[0], c[1], q);
                            if (one != left(c[1], c[2], q) or one != left(c[2], c[0], q)) continue;
                            const ux = c[1].x - c[0].x;
                            const uy = c[1].y - c[0].y;
                            const uz = c[1].z - c[0].z;
                            const vx = c[2].x - c[0].x;
                            const vy = c[2].y - c[0].y;
                            const vz = c[2].z - c[0].z;
                            const nz = ux * vy - uy * vx;
                            if (nz == 0) continue;
                            const slope = (uy * vz - uz * vy) * (q.x - c[0].x) + (uz * vx - ux * vz) * (q.y - c[0].y);
                            if (c[0].z - slope / nz > q.z) _ = g.sums[item.ask].fetchAdd(if (one) 1 else -1, .monotonic);
                        }
                    }
                }
            }
        };
        // Ninguna malla corriente está alineada con esta dirección.
        const up: V = .{ 0.3571346, 0.8133174, 0.4593217 };
        var axes: [3]V = undefined;
        axes[2] = by(up, 1 / length(up));
        const across = cross(.{ 0.6132, -0.2317, 0.1571 }, axes[2]);
        axes[0] = by(across, 1 / length(across));
        axes[1] = cross(axes[2], axes[0]);
        // Los del segundo preguntan por el primero, y al revés.
        const first = if (second) 0 else s.own_triangles;
        const last = if (second) s.own_triangles else s.in.triangles.len;
        var g: Grid = .{ .s = s, .sums = sums, .first = first, .axes = axes };
        var loose: List(Grid.Item) = .empty;
        for (asks, 0..) |ask, i| {
            if (ask.second != second) continue;
            const q = g.turned(ask.p);
            g.low = .{ @min(g.low[0], q.x), @min(g.low[1], q.y) };
            g.high = .{ @max(g.high[0], q.x), @max(g.high[1], q.y) };
            must(loose.append(s.a, .{ .q = q, .ask = @intCast(i) }));
        }
        if (loose.items.len == 0 or last == first) return;
        while (g.side < 1024 and g.side * g.side < loose.items.len) g.side *= 2;
        for (&g.scale, g.low, g.high) |*scale, low, high| {
            scale.* = if (high > low) @as(f64, @floatFromInt(g.side)) / (high - low) else 0;
        }
        g.starts = s.filled(u32, g.side * g.side + 2, 0);
        for (loose.items) |x| g.starts[g.bin(x.q.y, 1) * g.side + g.bin(x.q.x, 0) + 2] += 1;
        for (2..g.starts.len) |i| g.starts[i] += g.starts[i - 1];
        g.items = s.many(Grid.Item, loose.items.len);
        for (loose.items) |x| {
            const at = &g.starts[g.bin(x.q.y, 1) * g.side + g.bin(x.q.x, 0) + 1];
            g.items[at.*] = x;
            at.* += 1;
        }
        s.split(last - first, 1024, @as(*const Grid, &g), Grid.part);
    }

    // --------------------------------------------------------------- caras

    /// Quita los vértices repetidos y los picos que van y vuelven por la misma arista, que
    /// es en lo que puede quedar un trozo muy estrecho. Devuelve cuántos quedan.
    fn tidy(all: []Corner) u32 {
        var at = all;
        var i: usize = 0;
        while (i < at.len and at.len > 2) {
            const last = at[before(i, at.len)].v;
            const next = at[after(i, at.len)].v;
            if (at[i].v != next and last != next) {
                i += 1;
                continue;
            }
            std.mem.copyForwards(Corner, at[i .. at.len - 1], at[i + 1 ..]);
            at.len -= 1;
            i -|= 2;
        }
        return @intCast(at.len);
    }

    fn finished(s: *const Solver, corners: []Corner, face: u32) ?Polygon {
        const used = tidy(corners);
        if (used < 3) return null;
        if (s.in.how == .subtract and face >= s.in.own_faces) std.mem.reverse(Corner, corners[0..used]);
        return .{ .at = corners.ptr, .count = used, .face = face };
    }

    /// Una cara como estaba.
    fn entire(s: *const Solver, face: u32, whole: []Corner) ?Polygon {
        const from = s.in.start(face);
        const at = whole[from..s.in.ends[face]];
        for (at, s.in.corners[from..][0..at.len]) |*c, v| c.* = .{ .v = s.own[v] };
        if (s.in.uvs.len > 0) for (at, s.in.uvs[from..][0..at.len]) |*c, uv| {
            c.uv = uv;
        };
        return s.finished(at, face);
    }

    fn shaped(s: *Solver, piece: *const Piece, face: u32) ?Polygon {
        const at = s.many(Corner, piece.points.len);
        const c = s.three(piece.triangle);
        const u = c[1] - c[0];
        const v = c[2] - c[0];
        const n = cross(u, v);
        const size = dot(n, n);
        for (at, piece.points) |*out, point| {
            out.* = .{ .v = s.vertices.add(s.a, point) };
            if (s.in.uvs.len == 0 or size == 0) continue;
            const p = point - c[0];
            const second = dot(cross(p, v), n) / size;
            const third = dot(cross(u, p), n) / size;
            const t = s.in.triangles[piece.triangle];
            for (&out.uv, s.in.uvs[t[0]], s.in.uvs[t[1]], s.in.uvs[t[2]]) |*uv, x, y, z| {
                const base: f64 = x;
                uv.* = @floatCast(base + (y - base) * second + (z - base) * third);
            }
        }
        return s.finished(at, face);
    }

    /// Quita las caras que se han quedado sin lados.
    fn compact(s: *Solver) void {
        var kept: usize = 0;
        for (s.polygons) |p| {
            if (p.count < 3) continue;
            s.polygons[kept] = p;
            kept += 1;
        }
        s.polygons.len = kept;
    }

    /// Añade a cada lado los vértices de otros que caen en mitad de él.
    fn stitch(s: *Solver) void {
        const near = s.vertices.near;
        const points = s.vertices.points.items;
        const used = s.filled(bool, points.len, false);
        var active: List(Box) = .empty;
        for (s.polygons) |p| {
            if (!s.touched[p.face]) continue;
            for (p.corners()) |c| {
                if (used[c.v]) continue;
                used[c.v] = true;
                must(active.append(s.a, .around(points[c.v..][0..1], near * 0.5, c.v)));
            }
        }
        if (active.items.len == 0) return;
        const tree: Tree = .build(s.a, active.items, s.pool);
        const Context = struct { s: *Solver, tree: *const Tree };
        s.split(s.polygons.len, 512, Context{ .s = s, .tree = &tree }, struct {
            const Found = struct { t: f64, v: u32 };
            fn part(x: Context, i: usize, from: usize, to: usize) void {
                const a = x.s.arenas[i].allocator();
                const all = x.s.vertices.points.items;
                const margin = x.s.vertices.near;
                var nearby: List(u32) = .empty;
                var found: List(Found) = .empty;
                var out: List(Corner) = .empty;
                for (x.s.polygons[from..to]) |*polygon| {
                    const old = polygon.corners();
                    out.clearRetainingCapacity();
                    for (old, 0..) |c, k| {
                        const d = old[after(k, old.len)];
                        must(out.append(a, c));
                        const p = all[c.v];
                        const way = all[d.v] - p;
                        nearby.clearRetainingCapacity();
                        const box: Box = .around(&.{ p, all[d.v] }, margin * 1.1, 0);
                        x.tree.find(&box, a, &nearby);
                        if (nearby.items.len == 0) continue;
                        const size = length(way);
                        found.clearRetainingCapacity();
                        for (nearby.items) |v| {
                            if (v == c.v or v == d.v) continue;
                            const off = all[v] - p;
                            const t = dot(off, way) / size;
                            if (!(t > 0 and t < size) or length(off - by(way, t / size)) > margin) continue;
                            if (for (old) |o| {
                                if (o.v == v) break true;
                            } else false) continue;
                            must(found.append(a, .{ .t = t, .v = v }));
                        }
                        std.sort.pdq(Found, found.items, {}, struct {
                            fn less(_: void, y: Found, z: Found) bool {
                                return y.t < z.t or (y.t == z.t and y.v < z.v);
                            }
                        }.less);
                        for (found.items) |f| {
                            const t: f32 = @floatCast(f.t / size);
                            must(out.append(a, .{ .v = f.v, .uv = .{
                                c.uv[0] + (d.uv[0] - c.uv[0]) * t,
                                c.uv[1] + (d.uv[1] - c.uv[1]) * t,
                            } }));
                        }
                    }
                    if (out.items.len == old.len) continue;
                    const new = must(a.dupe(Corner, out.items));
                    polygon.at = new.ptr;
                    polygon.count = tidy(new);
                }
            }
        }.part);
        s.compact();
    }

    /// Junta dos trozos si comparten un solo tramo seguido. `places` dice dónde está
    /// cada vértice en el primero.
    fn join(s: *Solver, one: Polygon, other: Polygon, places: []const u32) ?Polygon {
        const a = one.corners();
        const b = other.corners();
        var common: usize = 0;
        for (b) |c| common += @intFromBool(places[c.v] != none);
        if (common < 2) return null;
        const Shared = struct {
            fn at(x: []const Corner, y: []const Corner, where: []const u32, i: usize) bool {
                const p = where[y[i % y.len].v];
                const q = where[y[(i + 1) % y.len].v];
                return p != none and q != none and after(q, x.len) == p;
            }
        };
        const first = for (0..b.len) |i| {
            if (Shared.at(a, b, places, i) and !Shared.at(a, b, places, i + b.len - 1)) break i;
        } else return null;
        var run: usize = 1;
        while (Shared.at(a, b, places, first + run)) run += 1;
        if (run + 1 != common or a.len + b.len < 2 * run + 3) return null;
        const at = s.many(Corner, a.len + b.len - 2 * run);
        const from = places[b[first].v];
        for (0..a.len - run + 1) |i| at[i] = a[(from + i) % a.len];
        for (1..b.len - run) |i| at[a.len - run + i] = b[(first + run + i) % b.len];
        return .{ .at = at.ptr, .count = @intCast(at.len), .face = one.face };
    }

    /// Vuelve a juntar los trozos de cada cara.
    fn merge(s: *Solver) void {
        const places = s.filled(u32, s.vertices.points.items.len, none);
        var merger: Merger = .{ .s = s, .places = places };
        var from: usize = 0;
        while (from < s.polygons.len) {
            const face = s.polygons[from].face;
            var end = from + 1;
            while (end < s.polygons.len and s.polygons[end].face == face) end += 1;
            if (end - from > 1) merger.merge(s.polygons[from..end]);
            from = end;
        }
        s.compact();
    }

    /// Cada trozo busca a sus vecinos por las aristas que comparte con ellos, y solo
    /// vuelve a mirar los que no pudo juntar si después ha crecido.
    const Merger = struct {
        s: *Solver,
        places: []u32,
        edges: List(Way) = .empty,
        owners: List(u32) = .empty,
        table: []u32 = &.{},
        waiting: List([2]u32) = .empty,
        failed: List([2]u32) = .empty,

        const Way = struct { a: u32, b: u32, piece: u32 };

        fn slot(x: u32, y: u32, size: usize) usize {
            const h = (@as(u64, x) << 32 | y) *% 0x9E3779B97F4A7C15;
            return @intCast((h ^ h >> 32) & (size - 1));
        }
        fn find(m: *const Merger, x: u32, y: u32) ?u32 {
            if (m.table.len == 0) {
                for (m.edges.items) |e| if (e.a == x and e.b == y) return e.piece;
                return null;
            }
            var at = slot(x, y, m.table.len);
            while (m.table[at] != none) : (at = (at + 1) & (m.table.len - 1)) {
                const e = m.edges.items[m.table[at]];
                if (e.a == x and e.b == y) return e.piece;
            }
            return null;
        }
        fn mark(m: *Merger, p: Polygon) void {
            for (p.corners(), 0..) |c, k| m.places[c.v] = @intCast(k);
        }
        fn clear(m: *Merger, p: Polygon) void {
            for (p.corners()) |c| m.places[c.v] = none;
        }
        fn wait(m: *Merger, p: Polygon) void {
            for (p.corners(), 0..) |c, k| must(m.waiting.append(m.s.a, .{ c.v, p.next(k) }));
        }

        fn merge(m: *Merger, group: []Polygon) void {
            const a = m.s.a;
            m.edges.clearRetainingCapacity();
            m.owners.clearRetainingCapacity();
            for (group, 0..) |p, i| {
                must(m.owners.append(a, @intCast(i)));
                for (p.corners(), 0..) |c, k| must(m.edges.append(a, .{ .a = c.v, .b = p.next(k), .piece = @intCast(i) }));
            }
            m.table = &.{};
            if (m.edges.items.len > 48) {
                m.table = m.s.filled(u32, std.math.ceilPowerOfTwoAssert(usize, m.edges.items.len * 2), none);
                for (m.edges.items, 0..) |e, i| {
                    var at = slot(e.a, e.b, m.table.len);
                    while (m.table[at] != none) at = (at + 1) & (m.table.len - 1);
                    m.table[at] = @intCast(i);
                }
            }
            for (group, 0..) |*p, i| {
                if (p.count == 0) continue;
                m.mark(p.*);
                m.failed.clearRetainingCapacity();
                m.waiting.clearRetainingCapacity();
                m.wait(p.*);
                var grown = false;
                while (true) {
                    const edge = m.waiting.pop() orelse {
                        if (!grown or m.failed.items.len == 0) break;
                        std.mem.swap(List([2]u32), &m.waiting, &m.failed);
                        grown = false;
                        continue;
                    };
                    // Puede que ya no esté en el borde.
                    const from = m.places[edge[0]];
                    if (from == none or p.next(from) != edge[1]) continue;
                    var j = m.find(edge[1], edge[0]) orelse continue;
                    while (m.owners.items[j] != j) j = m.owners.items[j];
                    if (j == i) continue;
                    const joined = m.s.join(p.*, group[j], m.places) orelse {
                        must(m.failed.append(a, edge));
                        continue;
                    };
                    m.clear(p.*);
                    m.wait(group[j]);
                    group[j].count = 0;
                    m.owners.items[j] = @intCast(i);
                    p.* = joined;
                    m.mark(joined);
                    grown = true;
                }
                m.clear(p.*);
            }
        }
    };

    /// Quita los vértices nuevos que quedan en mitad de una arista recta.
    fn straighten(s: *Solver) void {
        const points = s.vertices.points.items[s.originals..];
        if (points.len == 0) return;
        const users = s.many([2]u32, points.len);
        const uses = s.filled(u32, points.len, 0);
        for (s.polygons, 0..) |p, i| {
            for (p.corners()) |c| {
                if (c.v < s.originals) continue;
                const v = c.v - s.originals;
                if (uses[v] < 2) users[v][uses[v]] = @intCast(i);
                uses[v] += 1;
            }
        }
        for (points, users, uses, 0..) |point, user, n, i| {
            if (n == 0 or n > 2) continue;
            var at: [2]usize = undefined;
            var ends: [2][2]u32 = undefined;
            var fits = true;
            for (user[0..n], at[0..n], ends[0..n]) |u, *k, *e| {
                const p = s.polygons[u];
                k.* = for (p.corners(), 0..) |c, place| {
                    if (c.v == i + s.originals) break place;
                } else unreachable;
                e.* = .{ p.at[before(k.*, p.count)].v, p.next(k.*) };
                fits = fits and p.count > 3;
            }
            if (!fits or (n == 2 and (user[0] == user[1] or ends[0][0] != ends[1][1] or ends[0][1] != ends[1][0]))) continue;
            const p = s.vertices.points.items[ends[0][0]];
            const way = s.vertices.points.items[ends[0][1]] - p;
            const d = point - p;
            const size = dot(way, way);
            const t = if (size > 0) dot(d, way) / size else -1;
            if (t <= 0 or t >= 1 or length(d - by(way, t)) > s.vertices.near) continue;
            for (user[0..n], at[0..n]) |u, k| {
                const polygon = &s.polygons[u];
                const c = polygon.corners();
                std.mem.copyForwards(Corner, c[k .. c.len - 1], c[k + 1 ..]);
                polygon.count -= 1;
            }
        }
    }

    // ------------------------------------------------------------- arreglos

    fn sides(s: *Solver) Sides {
        const starts = s.many(u32, s.polygons.len);
        var total: u32 = 0;
        for (s.polygons, starts) |p, *from| {
            from.* = total;
            total += p.count;
        }
        const Context = struct { polygons: []const Polygon, starts: []const u32, list: []Side };
        const c: Context = .{ .polygons = s.polygons, .starts = starts, .list = s.many(Side, total) };
        s.split(s.polygons.len, 8192, c, struct {
            fn part(x: Context, _: usize, from: usize, to: usize) void {
                for (x.polygons[from..to], x.starts[from..to], from..) |p, first, i| {
                    for (p.corners(), 0..) |corner_, k| x.list[first + k] = .of(corner_.v, p.next(k), i, k);
                }
            }
        }.part);
        return .sort(s.a, s.pool, c.list, s.vertices.points.items.len);
    }

    fn faults(s: *Solver) Faults {
        const Context = struct {
            sides: Sides,
            open: Atomic(u32) = .init(0),
            crowded: Atomic(u32) = .init(0),

            fn heap(raw: *const anyopaque, i: usize) callconv(.c) void {
                const x: *@This() = @constCast(@ptrCast(@alignCast(raw)));
                var each = x.sides.heap(i);
                var bad: Faults = .{};
                while (each.next()) |group| tally(group, &bad);
                _ = x.open.fetchAdd(bad.open, .monotonic);
                _ = x.crowded.fetchAdd(bad.crowded, .monotonic);
            }
        };
        var c: Context = .{ .sides = s.sides() };
        s.heaps(&c, Context.heap);
        return .{ .open = c.open.raw, .crowded = c.crowded.raw };
    }

    const Loose = struct { a: u32, b: u32, polygon: u32 };

    /// Cierra las rendijas sin anchura que deja el redondeo: donde un lado va de un
    /// vértice a otro y enfrente hay uno más, algo apartado de la recta.
    fn heal(s: *Solver) void {
        const near = s.vertices.near;
        const points = s.vertices.points.items;
        const all = s.sides();
        var loose: List(Loose) = .empty;
        for (0..Sides.heaps) |h| {
            var each = all.heap(h);
            while (each.next()) |group| {
                var sum: i32 = 0;
                for (group) |x| sum += x.way();
                for (group) |x| {
                    if (sum * x.way() <= 0) continue;
                    sum -= x.way();
                    const p = s.polygons[x.owner];
                    const k = x.place >> 1;
                    must(loose.append(s.a, .{ .a = p.at[k].v, .b = p.next(k), .polygon = x.owner }));
                }
            }
        }
        const list = loose.items;
        if (list.len > 2000) return;
        var polygons: List(Polygon) = .fromOwnedSlice(s.polygons);
        for (list, 0..) |first, i| {
            // Se sigue el borde al revés hasta volver al principio.
            var room: [12]usize = undefined;
            var n: usize = 0;
            var at: ?usize = i;
            while (at) |now| {
                if (n == room.len) break;
                room[n] = now;
                n += 1;
                const from = list[now].a;
                if (list[now].polygon == none or from == first.b) break;
                at = for (list, 0..) |x, j| {
                    if (x.polygon != none and x.b == from and std.mem.indexOfScalar(usize, room[0..n], j) == null) break j;
                } else null;
            }
            const loop = room[0..n];
            if (n < 3 or first.polygon == none or list[loop[n - 1]].a != first.b) continue;
            var area: V = @splat(0);
            var around: f64 = 0;
            var best: f64 = -1;
            var widest: usize = 0;
            for (loop, 0..) |l, k| {
                const p = points[list[l].b];
                const q = points[list[l].a];
                const size = length(q - p);
                area += cross(p - points[first.b], q - points[first.b]);
                around += size;
                if (size > best) {
                    best = size;
                    widest = k;
                }
            }
            if (length(area) > around * near * 20) continue;
            // Al lado más largo se le añaden los vértices de los demás.
            const side = list[loop[widest]];
            const p = polygons.items[side.polygon];
            const new = s.many(Corner, p.count + n);
            var used: usize = 0;
            var fits = false;
            for (p.corners(), 0..) |c, k| {
                new[used] = c;
                used += 1;
                if (fits or c.v != side.a or p.next(k) != side.b) continue;
                fits = true;
                // El borde sigue de `side.a` a `side.b` por el otro camino.
                for (1..n - 1) |j| {
                    new[used] = .{ .v = list[loop[(widest + j) % n]].a, .uv = c.uv };
                    used += 1;
                }
            }
            for (new[0..used], 0..) |c, k| {
                for (new[0..k]) |d| fits = fits and c.v != d.v;
            }
            if (fits) {
                polygons.items[side.polygon] = .{ .at = new.ptr, .count = @intCast(used), .face = p.face };
            } else {
                const cover = s.many(Corner, n);
                for (cover, loop) |*c, l| c.* = .{ .v = list[l].b, .uv = p.at[0].uv };
                must(polygons.append(s.a, .{ .at = cover.ptr, .count = @intCast(n), .face = p.face }));
            }
            for (loop) |l| list[l].polygon = none;
        }
        s.polygons = polygons.items;
    }

    /// Una cara tan estrecha que no se ve, por el margen de las cuentas.
    fn isThin(s: *const Solver, p: Polygon, margin: f64) bool {
        const points = s.vertices.points.items;
        var area: V = @splat(0);
        var around: f64 = 0;
        const from = points[p.at[0].v];
        for (p.corners(), 0..) |c, k| {
            const a = points[c.v];
            const b = points[p.next(k)];
            area += cross(a - from, b - from);
            around += length(b - a);
        }
        return length(area) <= around * s.vertices.near * margin;
    }

    /// Si dos caras son la misma, una del derecho y otra del revés.
    fn cancel(a: Polygon, b: Polygon) bool {
        if (a.count != b.count) return false;
        const first = for (b.corners(), 0..) |c, i| {
            if (c.v == a.at[0].v) break i;
        } else return false;
        for (a.corners(), 0..) |c, k| {
            if (c.v != b.at[(first + b.count - k) % b.count].v) return false;
        }
        return true;
    }

    /// Donde se juntan más de dos caras en una arista suele haber una lámina sin grosor:
    /// se funde con una de sus vecinas. Como la arista que comparten desaparece de las
    /// dos, lo que estaba cerrado sigue cerrado.
    fn flatten(s: *Solver) void {
        const places = s.filled(u32, s.vertices.points.items.len, none);
        for ([_]f64{ 20, 80, 320, 320 }) |margin| {
            const all = s.sides();
            const moved = s.filled(bool, s.polygons.len, false);
            var any = false;
            for (0..Sides.heaps) |h| {
                var each = all.heap(h);
                while (each.next()) |group| {
                    if (group.len < 3) continue;
                    any = true;
                    for (group, 0..) |x, j| {
                        const thin = &s.polygons[x.owner];
                        if (moved[x.owner] or !s.isThin(thin.*, margin)) continue;
                        for (group, 0..) |y, l| {
                            const other = &s.polygons[y.owner];
                            if (l == j or moved[y.owner] or x.owner == y.owner) continue;
                            if (cancel(thin.*, other.*)) {
                                other.count = 0;
                            } else if (!s.absorb(other, thin.*, places)) continue;
                            thin.count = 0;
                            moved[x.owner] = true;
                            moved[y.owner] = true;
                            break;
                        }
                    }
                }
            }
            if (!any) return;
            s.compact();
        }
    }

    fn absorb(s: *Solver, a: *Polygon, thin: Polygon, places: []u32) bool {
        const points = s.vertices.points.items;
        // Sus vértices caen casi encima de los de la otra: toman las UV del más cercano.
        const near = s.many(Corner, thin.count);
        for (near, thin.corners()) |*c, t| {
            var best = std.math.inf(f64);
            for (a.corners()) |o| {
                const d = length(points[o.v] - points[t.v]);
                if (d < best) {
                    best = d;
                    c.uv = o.uv;
                }
            }
            c.v = t.v;
        }
        for (a.corners(), 0..) |c, k| places[c.v] = @intCast(k);
        const joined = s.join(a.*, .{ .at = near.ptr, .count = thin.count, .face = a.face }, places);
        for (a.corners()) |c| places[c.v] = none;
        a.* = joined orelse return false;
        a.count = tidy(a.corners());
        return true;
    }

    // -------------------------------------------------------------- salida

    fn write(s: *Solver, a: Allocator, open: u32) Output {
        const vertices = s.vertices.points.items;
        const names = s.filled(u32, vertices.len, 0);
        const Context = struct { s: *Solver, names: []u32, out: *Output };
        var out: Output = .{ .positions = &.{}, .corners = &.{}, .ends = must(a.alloc(u32, s.polygons.len)), .uvs = &.{}, .open = open };
        const c: Context = .{ .s = s, .names = names, .out = &out };
        s.split(s.polygons.len, 8192, c, struct {
            fn part(x: Context, _: usize, from: usize, to: usize) void {
                // Varios pueden escribir lo mismo a la vez.
                for (x.s.polygons[from..to]) |p| for (p.corners()) |k| {
                    @atomicStore(u32, &x.names[k.v], 1, .monotonic);
                };
            }
        }.part);
        var used: u32 = 0;
        for (names) |*n| {
            const own = n.*;
            n.* = if (own == 0) none else used;
            used += own;
        }
        var total: u32 = 0;
        for (s.polygons, out.ends) |p, *end| {
            total += p.count;
            end.* = total;
        }
        out.positions = must(a.alloc(P, used));
        out.corners = must(a.alloc(u32, total));
        if (s.in.uvs.len > 0) out.uvs = must(a.alloc(Uv, total));
        s.split(vertices.len, 1 << 14, c, struct {
            fn part(x: Context, _: usize, from: usize, to: usize) void {
                for (x.s.vertices.points.items[from..to], x.names[from..to]) |p, n| {
                    if (n != none) x.out.positions[n] = @as(@Vector(3, f32), @floatCast(p));
                }
            }
        }.part);
        s.split(s.polygons.len, 8192, c, struct {
            fn part(x: Context, _: usize, from: usize, to: usize) void {
                for (x.s.polygons[from..to], x.out.ends[from..to]) |p, end| {
                    const first = end - p.count;
                    for (p.corners(), x.out.corners[first..end]) |k, *v| v.* = x.names[k.v];
                    if (x.out.uvs.len > 0) for (p.corners(), x.out.uvs[first..end]) |k, *uv| {
                        uv.* = k.uv;
                    };
                }
            }
        }.part);
        return out;
    }
};

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "las aristas quedan ordenadas, y las iguales como estaban" {
    var arena: Arena = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = tasks.Pool.open(4);
    defer pool.close();
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for ([_]usize{ 1, 7, 255, 256, 257, 511, 513, 70_000 }) |vertices| {
        for ([_]usize{ 0, 1, 90, 40_000 }) |n| {
            const list = must(a.alloc(Side, n));
            for (list, 0..) |*s, i| {
                // La mitad salen del mismo vértice, como en la punta de un cono.
                const first = if (i % 2 == 0) 0 else r.uintLessThan(u32, @intCast(vertices));
                s.* = .of(first, r.uintLessThan(u32, @intCast(vertices)), i, i % 5);
            }
            const sorted: Sides = .sort(a, pool, list, vertices);
            try testing.expectEqual(n, sorted.starts[Sides.heaps]);
            for (1..@max(n, 1)) |i| {
                const x = sorted.list[i - 1];
                const y = sorted.list[i];
                const before_ = @as(u64, x.low) << 32 | x.high;
                const now = @as(u64, y.low) << 32 | y.high;
                try testing.expect(before_ < now or (before_ == now and x.owner < y.owner));
            }
        }
    }
}

test "el árbol encuentra las mismas cajas que mirarlas todas" {
    var arena: Arena = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = tasks.Pool.open(4);
    defer pool.close();
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for ([_]usize{ 1, 2, 4, 5, 6, 11, 300, 20_000 }) |n| {
        const boxes = must(a.alloc(Box, n));
        for (boxes, 0..) |*b, i| {
            const p: V = .{ r.float(f64), r.float(f64), if (i % 3 == 0) 0 else r.float(f64) };
            b.* = .around(&.{ p, p + by(.{ r.float(f64), r.float(f64), r.float(f64) }, 0.05) }, 0, @intCast(i));
        }
        const tree: Tree = .build(a, must(a.dupe(Box, boxes)), pool);
        for (0..40) |_| {
            const p: V = .{ r.float(f64), r.float(f64), r.float(f64) };
            const box: Box = .around(&.{ p, p + @as(V, @splat(0.1)) }, 0, 0);
            var found: List(u32) = .empty;
            tree.find(&box, a, &found);
            std.sort.pdq(u32, found.items, {}, std.sort.asc(u32));
            var expected: List(u32) = .empty;
            for (boxes, 0..) |*b, i| if (b.meets(&box)) must(expected.append(a, @intCast(i)));
            try testing.expectEqualSlices(u32, expected.items, found.items);
        }
    }
}
