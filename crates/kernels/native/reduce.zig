//! Reducir una malla: quita triángulos donde menos se nota.
//!
//! Cada paso junta los dos extremos de una arista en el punto que menos se aparta de los
//! planos que había alrededor (cuádricas de Garland y Heckbert, 1997). Para saber cuál toca
//! no se ordenan las aristas: se reparten en cubetas según los primeros bits de su coste, y
//! poner y sacar una cuesta siempre lo mismo.
//!
//! Las mallas grandes se reparten: los puntos se ordenan por cercanía y cada hilo junta
//! aristas en su zona, solo las que no llegan a las de al lado. En cada vuelta las zonas se
//! corren, y todas paran en el mismo coste: sale lo mismo con uno que con muchos hilos.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const memory = @import("memory.zig");
const P = m.P;
const Uv = [2]f32;
const D = @Vector(3, f64);
const Allocator = std.mem.Allocator;

const none: u32 = std.math.maxInt(u32);

pub const Result = struct { positions: []P, triangles: [][3]u32, uvs: [][3]Uv };

inline fn all(x: f64) D {
    return @splat(x);
}
inline fn dot(a: D, b: D) f64 {
    return @reduce(.Add, a * b);
}
inline fn cross(a: D, b: D) D {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Cuánto se aparta un punto de varios planos, al cuadrado y por el área de cada uno.
const Quadric = struct {
    /// xx, yy y zz; xy, yz y zx; y los términos sueltos.
    square: D = all(0),
    mixed: D = all(0),
    line: D = all(0),
    rest: f64 = 0,

    fn plane(n: D, d: f64, weight: f64) Quadric {
        const w = all(weight);
        return .{ .square = n * n * w, .mixed = n * D{ n[1], n[2], n[0] } * w, .line = n * all(d * weight), .rest = d * d * weight };
    }
    fn add(q: *Quadric, o: Quadric) void {
        q.square += o.square;
        q.mixed += o.mixed;
        q.line += o.line;
        q.rest += o.rest;
    }
    inline fn times(q: *const Quadric, p: D) D {
        return .{
            q.square[0] * p[0] + q.mixed[0] * p[1] + q.mixed[2] * p[2],
            q.mixed[0] * p[0] + q.square[1] * p[1] + q.mixed[1] * p[2],
            q.mixed[2] * p[0] + q.mixed[1] * p[1] + q.square[2] * p[2],
        };
    }
    inline fn at(q: *const Quadric, p: D) f64 {
        return @max(dot(p, q.times(p)) + 2 * dot(p, q.line) + q.rest, 0);
    }
    /// El punto que menos se aparta. Donde da igual, como en un plano, el más cercano a `near`.
    fn best(q: *const Quadric, near: D) D {
        const pull = @reduce(.Add, q.square) * 1e-6 + 1e-300;
        const a = q.square + all(pull);
        const xy, const yz, const zx = @as([3]f64, q.mixed);
        const right = -q.line - q.times(near);
        const c0 = D{ a[1] * a[2] - yz * yz, zx * yz - xy * a[2], xy * yz - zx * a[1] };
        const c1 = D{ c0[1], a[0] * a[2] - zx * zx, xy * zx - a[0] * yz };
        const c2 = D{ c0[2], c1[2], a[0] * a[1] - xy * xy };
        const whole = a[0] * c0[0] + xy * c0[1] + zx * c0[2];
        if (!(whole > 0)) return near;
        return near + D{ dot(c0, right), dot(c1, right), dot(c2, right) } / all(whole);
    }
};

/// Dónde acabaría una arista al juntar sus extremos.
const Plan = struct { point: D, t: f64, cost: f32 };

const Bid = struct { u: u32, v: u32, ages: [2]u32, next: u32 };

/// La malla, que comparten todos los que la reducen.
const Shared = struct {
    points: []D,
    planes: []Quadric,
    /// Vértices de cada triángulo; `none` en el primero si ya no está.
    triangles: [][3]u32,
    uvs: [][3]Uv,
    /// Las esquinas de cada vértice, encadenadas.
    first: []u32,
    next: []u32,
    last: []u32,
    /// Cambia cada vez que lo hace el vértice: lo que se pensó antes ya no vale.
    ages: []u32,
    marks: []u32,
    /// No se toca: une más de dos caras.
    stuck: []bool,
    border: []bool,
    /// En esta vuelta no se toca: tiene vecinos en otra zona.
    far: []bool,
};

/// El que junta aristas, de toda la malla o de una zona.
const Reducer = struct {
    a: Allocator,
    mesh: Shared,
    mark: u32 = 0,
    /// Sus puntos.
    from: u32 = 0,
    to: u32,
    /// Lo que puede quitar en esta vuelta.
    quota: usize = 0,
    /// La primera de cada cubeta, y la más barata en la que puede haber algo.
    buckets: []u32,
    lowest: usize,
    bids: std.ArrayListUnmanaged(Bid) = .empty,
    spare: u32 = none,
    alive: usize,

    /// Siete bits de la parte decimal: dos costes de la misma cubeta se parecen en un 1 %.
    fn init(s: *const Shared, a: Allocator, buckets: []u32) Reducer {
        return .{ .a = a, .mesh = s.*, .buckets = buckets, .lowest = bucket_count, .alive = 0, .to = @intCast(s.points.len) };
    }

    const shift = 16;
    const bucket_count = (1 << (31 - shift));

    fn bucket(cost: f32) usize {
        return @as(u32, @bitCast(@max(cost, 0))) >> shift;
    }

    fn corners(r: *const Reducer, v: u32) Corners {
        return .{ .r = r, .at = r.mesh.first[v] };
    }

    const Corners = struct {
        r: *const Reducer,
        at: u32,
        inline fn step(c: *Corners) ?u32 {
            while (c.at != none) {
                const own = c.at;
                c.at = c.r.mesh.next[own];
                if (c.r.mesh.triangles[own / 3][0] != none) return own;
            }
            return null;
        }
    };

    /// Quita de la cadena las esquinas de los triángulos que ya no están.
    fn tidy(r: *Reducer, v: u32) void {
        var link = &r.mesh.first[v];
        r.mesh.last[v] = none;
        while (link.* != none) {
            if (r.mesh.triangles[link.* / 3][0] == none) {
                link.* = r.mesh.next[link.*];
            } else {
                r.mesh.last[v] = link.*;
                link = &r.mesh.next[link.*];
            }
        }
    }

    inline fn others(r: *const Reducer, corner: u32) [2]u32 {
        const t = &r.mesh.triangles[corner / 3];
        return switch (corner % 3) {
            0 => .{ t[1], t[2] },
            1 => .{ t[2], t[0] },
            else => .{ t[0], t[1] },
        };
    }

    /// Si al mover `u` siguen a juego las imágenes de las dos caras de cada costura: cada
    /// trozo de imagen que toca a `u` ha de tener una cara que desaparece.
    fn loose(r: *const Reducer, u: u32, v: u32) bool {
        var it = r.corners(u);
        while (it.step()) |c| {
            const x, const y = r.others(c);
            if (x == v or y == v) continue;
            const own = r.mesh.uvs[c / 3][c % 3];
            var twin = r.corners(u);
            const found = while (twin.step()) |d| {
                const p, const q = r.others(d);
                if ((p == v or q == v) and std.meta.eql(r.mesh.uvs[d / 3][d % 3], own)) break true;
            } else false;
            if (!found) return false;
        }
        return true;
    }

    fn plan(r: *const Reducer, u: u32, v: u32) ?Plan {
        if (r.mesh.stuck[u] or r.mesh.stuck[v] or r.mesh.far[u] or r.mesh.far[v]) return null;
        var q = r.mesh.planes[u];
        q.add(r.mesh.planes[v]);
        const from = r.mesh.points[u];
        const way = r.mesh.points[v] - from;
        const size = dot(way, way);
        var out: Plan = undefined;
        if (r.mesh.uvs.len == 0) {
            const middle = from + way * all(0.5);
            out.point = q.best(middle);
            const off = out.point - middle;
            // Con planos casi paralelos el cruce puede caer muy lejos.
            if (!(dot(off, off) < size * 4)) out.point = middle;
        } else {
            // Con imagen, a la altura de un punto de la arista: así se sabe qué punto de la imagen toca.
            const one = r.loose(u, v);
            const two = r.loose(v, u);
            if (!one and !two) return null;
            const turned = q.times(way);
            const steep = dot(way, turned) + @reduce(.Add, q.square) * size * 1e-6;
            const ideal = if (steep > 0) 0.5 - (dot(turned, from + way * all(0.5)) + dot(way, q.line)) / steep else 0.5;
            out.t = if (!one) 0 else if (!two) 1 else std.math.clamp(ideal, 0, 1);
            out.point = from + way * all(out.t);
            // Y de ahí hacia donde más se acerca a los planos: si no, lo curvo encogería.
            const slope = q.times(out.point) + q.line;
            const fall = dot(slope, q.times(slope));
            if (fall > 0) {
                const off = slope * all(dot(slope, slope) / fall);
                if (dot(off, off) < size) out.point -= off;
            }
        }
        // En lo plano todo cuesta cero: antes las aristas cortas.
        out.cost = @floatCast(q.at(out.point) + size * size * 1e-7);
        return if (std.math.isFinite(out.cost)) out else null;
    }

    fn bid(r: *Reducer, u: u32, v: u32) Allocator.Error!void {
        const p = r.plan(u, v) orelse return;
        const b = bucket(p.cost);
        const new: Bid = .{ .u = u, .v = v, .ages = .{ r.mesh.ages[u], r.mesh.ages[v] }, .next = r.buckets[b] };
        if (r.spare != none) {
            const at = r.spare;
            r.spare = r.bids.items[at].next;
            r.bids.items[at] = new;
            r.buckets[b] = at;
        } else {
            r.buckets[b] = @intCast(r.bids.items.len);
            try r.bids.append(r.a, new);
        }
        r.lowest = @min(r.lowest, b);
    }

    /// La arista más barata que sigue como cuando se pensó.
    fn take(r: *Reducer) ?struct { u32, u32, usize } {
        while (r.lowest < bucket_count) {
            const at = r.buckets[r.lowest];
            if (at == none) {
                r.lowest += 1;
                continue;
            }
            const b = r.bids.items[at];
            r.buckets[r.lowest] = b.next;
            r.bids.items[at].next = r.spare;
            r.spare = at;
            if (r.mesh.ages[b.u] == b.ages[0] and r.mesh.ages[b.v] == b.ages[1]) return .{ b.u, b.v, r.lowest };
        }
        return null;
    }

    /// Todas las aristas que quedan entre sus puntos.
    fn bidAll(r: *Reducer) Allocator.Error!void {
        @memset(r.buckets, none);
        r.bids.clearRetainingCapacity();
        r.spare = none;
        r.lowest = bucket_count;
        for (r.from..r.to) |v_| {
            const v: u32 = @intCast(v_);
            if (r.mesh.far[v] or r.mesh.first[v] == none) continue;
            r.mark += 1;
            var it = r.corners(v);
            while (it.step()) |c| for (r.others(c)) |w| {
                if (w <= v or r.mesh.far[w] or r.mesh.marks[w] == r.mark) continue;
                r.mesh.marks[w] = r.mark;
                try r.bid(v, w);
            };
        }
    }

    /// Junta aristas hasta que queden `target` triángulos, o hasta que cuesten más que `most`.
    fn run(r: *Reducer, target: usize, most: usize) Allocator.Error!void {
        while (r.alive > target) {
            const u, const v, const level = r.take() orelse return;
            if (level > most) return;
            const p = r.plan(u, v) orelse continue;
            // Ha subido mientras esperaba, porque ha cambiado su costura.
            if (bucket(p.cost) > level) {
                try r.bid(u, v);
                continue;
            }
            _ = try r.join(u, v, p);
        }
    }

    /// Si se puede mover `u` a `p` sin que se dé la vuelta ninguna cara que se queda.
    fn clear(r: *const Reducer, u: u32, v: u32, p: D) bool {
        var it = r.corners(u);
        while (it.step()) |c| {
            const x, const y = r.others(c);
            if (x == v or y == v) continue;
            const a = r.mesh.points[x];
            const side = r.mesh.points[y] - a;
            const was = cross(side, r.mesh.points[u] - a);
            const is = cross(side, p - a);
            const old = dot(was, was);
            const new = dot(is, is);
            if (!(new > 0) and old > 0) return false;
            const along = dot(was, is);
            if (old > 0 and (along <= 0 or along * along < 0.04 * old * new)) return false;
            // Ni agujas peores que la que había.
            const s = dot(side, side);
            const thin = struct {
                fn of(area: f64, base: f64, e: D, f: D) f64 {
                    const sum = base + dot(e, e) + dot(f, f);
                    return area / (sum * sum);
                }
            }.of;
            const now = thin(new, s, p - a, p - r.mesh.points[y]);
            if (now < 1e-5 and now < thin(old, s, r.mesh.points[u] - a, r.mesh.points[u] - r.mesh.points[y])) return false;
        }
        return true;
    }

    /// Junta `u` y `v` si la superficie sigue siendo la misma.
    fn join(r: *Reducer, u: u32, v: u32, p: Plan) Allocator.Error!bool {
        // Los vecinos de los dos han de ser justo los de los triángulos que desaparecen; si
        // no, quedarían dos caras pegadas o una arista con más de dos.
        r.mark += 2;
        var shared: usize = 0;
        var ends: [2]u32 = .{ none, none };
        var it = r.corners(u);
        while (it.step()) |c| {
            const x, const y = r.others(c);
            r.mesh.marks[x] = r.mark;
            r.mesh.marks[y] = r.mark;
            if (x == v or y == v) {
                if (shared < 2) ends[shared] = if (x == v) y else x;
                shared += 1;
            }
        }
        if (shared == 0 or shared > 2) return false;
        var common: usize = 0;
        it = r.corners(v);
        while (it.step()) |c| for (r.others(c)) |w| {
            if (w != u and r.mesh.marks[w] == r.mark) {
                common += 1;
                r.mesh.marks[w] = r.mark - 1;
            }
        };
        if (common != shared) return false;
        if (shared == 2) {
            // Un tetraedro se quedaría en nada.
            const closes = struct {
                fn of(own: *const Reducer, w: u32, e: [2]u32) bool {
                    var i = own.corners(w);
                    while (i.step()) |c| {
                        const x, const y = own.others(c);
                        if ((x == e[0] and y == e[1]) or (x == e[1] and y == e[0])) return true;
                    }
                    return false;
                }
            }.of;
            if (closes(r, u, ends) and closes(r, v, ends)) return false;
        }
        // Una arista de dentro entre dos puntos del borde partiría la malla en dos.
        if (shared == 2 and r.mesh.border[u] and r.mesh.border[v]) return false;
        if (!r.clear(u, v, p.point) or !r.clear(v, u, p.point)) return false;

        if (r.mesh.uvs.len > 0) r.paint(u, v, p.t);
        it = r.corners(u);
        while (it.step()) |c| {
            const x, const y = r.others(c);
            if (x == v or y == v) {
                r.mesh.triangles[c / 3][0] = none;
                r.alive -= 1;
            } else r.mesh.triangles[c / 3][c % 3] = v;
        }
        r.tidy(u);
        r.tidy(v);
        if (r.mesh.last[v] != none) r.mesh.next[r.mesh.last[v]] = r.mesh.first[u] else r.mesh.first[v] = r.mesh.first[u];
        r.mesh.first[u] = none;
        r.mesh.points[v] = p.point;
        r.mesh.border[v] = r.mesh.border[v] or r.mesh.border[u];
        r.mesh.planes[v].add(r.mesh.planes[u]);
        r.mesh.ages[u] +%= 1;
        r.mesh.ages[v] +%= 1;
        r.mark += 1;
        it = r.corners(v);
        while (it.step()) |c| for (r.others(c)) |w| {
            if (r.mesh.marks[w] == r.mark) continue;
            r.mesh.marks[w] = r.mark;
            try r.bid(v, w);
        };
        return true;
    }

    /// Lleva la imagen de las caras que se quedan al punto en que se juntan.
    fn paint(r: *Reducer, u: u32, v: u32, t: f64) void {
        const Seam = struct { from: [2]Uv, to: Uv };
        var seams: [2]Seam = undefined;
        var count: usize = 0;
        var it = r.corners(u);
        while (it.step()) |c| {
            const own = r.mesh.triangles[c / 3];
            const other = for (own, 0..) |w, k| {
                if (w == v) break k;
            } else continue;
            const a = r.mesh.uvs[c / 3][c % 3];
            const b = r.mesh.uvs[c / 3][other];
            const k: f32 = @floatCast(t);
            seams[count] = .{ .from = .{ a, b }, .to = .{ a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k } };
            count += 1;
            if (count == 2) break;
        }
        for ([2]u32{ u, v }, 0..) |w, side| {
            it = r.corners(w);
            while (it.step()) |c| {
                const uv = &r.mesh.uvs[c / 3][c % 3];
                for (seams[0..count]) |s| if (std.meta.eql(uv.*, s.from[side])) {
                    uv.* = s.to;
                    break;
                };
            }
        }
    }
};

/// Los puntos que quedan en una zona cuando la malla se reparte, más o menos.
const zone = 8192;
/// Si una vuelta ha quitado menos, a uno solo ya le cuesta menos que repartirlo otra vez.
const little = 12_000;
/// Los que se quitan sin mirar la malla entera: basta con un trozo.
const few = 200;

/// Las vueltas de todos los hilos a la vez. Deja poco para que lo acabe uno solo.
const Crew = struct {
    shared: *const Shared,
    workers: []Reducer,
    /// Cuánto se han corrido las zonas.
    slide: u32 = 0,
    most: usize = 0,
    /// Por zona y por escalón de coste, cuántas aristas.
    sizes: []u32,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(c: *Crew, comptime what: fn (*Crew, *Reducer) Allocator.Error!void) Allocator.Error!void {
        const task = struct {
            fn task(raw: *const anyopaque, i: usize) callconv(.c) void {
                const own: *Crew = @constCast(@ptrCast(@alignCast(raw)));
                what(own, &own.workers[i]) catch own.failed.store(true, .monotonic);
            }
        }.task;
        if (tasks.Pool.shared()) |p| p.run(c.workers.len, c, task) else for (0..c.workers.len) |i| task(c, i);
        if (c.failed.raw) return error.OutOfMemory;
    }

    /// Solo se tocan los puntos con todos sus vecinos en la misma zona.
    fn prepare(c: *Crew, r: *Reducer) Allocator.Error!void {
        for (r.from..r.to) |v| {
            var it = r.corners(@intCast(v));
            r.mesh.far[v] = while (it.step()) |corner| {
                const x, const y = r.others(corner);
                if (@min(x, y) < r.from or @max(x, y) >= r.to) break true;
            } else false;
        }
        try r.bidAll();
        const own = c.sizes[(r.buckets.ptr - c.workers[0].buckets.ptr)..][0..r.buckets.len];
        @memset(own, 0);
        for (own[r.lowest..], r.buckets[r.lowest..]) |*n, head| {
            var at = head;
            while (at != none) : (at = r.bids.items[at].next) n.* += 1;
        }
    }

    /// Cuántas aristas de la zona cuestan `most` o menos: no quitará más que esas.
    fn count(c: *const Crew, i: usize) usize {
        var sum: usize = 0;
        for (c.sizes[i * Reducer.bucket_count ..][0 .. c.most + 1]) |n| sum += n;
        return sum;
    }

    fn work(c: *Crew, r: *Reducer) Allocator.Error!void {
        // Cada una quita dos triángulos: lo que pueda quitar, contado desde arriba.
        const start = 1 << 40;
        r.alive = start;
        try r.run(start - r.quota * 2, c.most);
        r.quota = start - r.alive;
    }

    /// Devuelve los triángulos que quedan, y deja en `mark` una marca sin usar.
    fn reduce(s: *const Shared, alive_: usize, target: usize, mark: *u32) Allocator.Error!usize {
        const a = memory.a;
        var alive = alive_;
        const count_: u32 = @intCast(s.points.len);
        const total = count_ / zone + 2;
        const workers = try a.alloc(Reducer, total);
        defer a.free(workers);
        const buckets = try a.alloc(u32, total * Reducer.bucket_count);
        defer a.free(buckets);
        const sizes = try a.alloc(u32, total * Reducer.bucket_count);
        defer a.free(sizes);
        const whole = try a.alloc(u32, Reducer.bucket_count);
        defer a.free(whole);
        for (workers, 0..) |*w, i| w.* = .init(s, a, buckets[i * Reducer.bucket_count ..][0..Reducer.bucket_count]);
        defer for (workers) |*w| w.bids.deinit(a);
        var c: Crew = .{ .shared = s, .workers = workers, .sizes = sizes };
        var last: usize = little;
        var endings: usize = 0;
        for (0..20) |round| {
            const zones = alive / (zone * 2);
            if (alive <= target + few or zones < 2) break;
            // Cuando falta poco se quita justo lo que falta, entre todas: acabarlo de una en
            // una obligaría a valorar de nuevo la malla entera.
            const ending = (alive - target) * 8 < alive and endings < 3;
            endings += @intFromBool(ending);
            if (last < little and !ending) break;
            // Van creciendo según se vacían: en una pequeña casi todo es orilla.
            const wide = @max(count_ / zones + 1, zone);
            c.slide = @intFromFloat(@as(f64, @floatFromInt(wide)) * 0.618 * @as(f64, @floatFromInt(round % 2)));
            for (workers, 0..) |*w, i| {
                w.mark = mark.*;
                w.from = @intCast(@min(i * wide -| c.slide, count_));
                w.to = @intCast(@min((i + 1) * wide - c.slide, count_));
            }
            try c.run(prepare);
            @memset(whole, 0);
            for (0..total) |i| {
                for (whole, c.sizes[i * Reducer.bucket_count ..][0..Reducer.bucket_count]) |*sum, n| sum.* += n;
            }
            var free: usize = 0;
            for (whole) |n| free += n;
            // Hasta qué coste hay tantas aristas como sobran. Como al juntar una se van
            // varias, no se pasa. De las que se pueden tocar, solo su parte: si no, pagarían
            // por las de las orillas.
            const left = (alive - target + 1) / 2;
            const need = if (ending) left * 5 else @min(left * free / alive, left);
            var sum: usize = 0;
            c.most = for (whole, 0..) |n, level| {
                sum += n;
                if (sum >= need) break level;
            } else Reducer.bucket_count - 1;
            // Del último escalón, solo lo que falta.
            var spare = if (ending) left else need;
            const share = spare;
            for (workers, 0..) |*w, i| {
                w.quota = c.count(i) * share / @max(sum, 1);
                spare -= w.quota;
            }
            if (ending) for (workers, 0..) |*w, i| {
                // Lo que se pierde al redondear.
                const more = @min(spare, @intFromBool(c.count(i) > w.quota));
                w.quota += more;
                spare -= more;
            };
            try c.run(Crew.work);
            var gone: usize = 0;
            for (workers) |w| {
                gone += w.quota;
                mark.* = @max(mark.*, w.mark);
            }
            alive -= gone;
            last = gone;
        }
        @memset(s.far, false);
        return alive;
    }
};

/// Dónde cae cada punto a lo largo de una curva que pasa cerca de lo que está cerca (Morton).
fn nearness(a: Allocator, points: []const D) Allocator.Error![]u32 {
    const Item = struct { code: u32, v: u32 };
    var list = try memory.a.alloc(Item, points.len);
    defer memory.a.free(list);
    var spare = try memory.a.alloc(Item, points.len);
    defer memory.a.free(spare);
    for (list, points, 0..) |*o, p, v| {
        var code: u32 = 0;
        const cell: @Vector(3, u32) = @intFromFloat(@min(@max(p, all(0)) * all(1024), all(1023)));
        for (0..3) |k| {
            var x = cell[k];
            x = (x | x << 16) & 0x030000FF;
            x = (x | x << 8) & 0x0300F00F;
            x = (x | x << 4) & 0x030C30C3;
            x = (x | x << 2) & 0x09249249;
            code |= x << @intCast(k);
        }
        o.* = .{ .code = code, .v = @intCast(v) };
    }
    for (0..3) |pass| {
        const by: u5 = @intCast(pass * 10);
        var counts: [1024]u32 = @splat(0);
        for (list) |i| counts[i.code >> by & 1023] += 1;
        var sum: u32 = 0;
        for (&counts) |*c| {
            sum += c.*;
            c.* = sum - c.*;
        }
        for (list) |i| {
            const at = &counts[i.code >> by & 1023];
            spare[at.*] = i;
            at.* += 1;
        }
        std.mem.swap([]Item, &list, &spare);
    }
    const place = try a.alloc(u32, points.len);
    for (list, 0..) |i, at| place[i.v] = @intCast(at);
    return place;
}

/// Deja la malla en unos `target` triángulos, o en los menos que pueda sin romperla.
pub fn reduce(a: Allocator, positions: []const P, source: []const [3]u32, uvs: []const [3]Uv, target: usize) Allocator.Error!Result {
    const count = positions.len;
    // A un tamaño conocido, para que los márgenes valgan igual en milímetros que en kilómetros.
    var low: D = all(std.math.inf(f64));
    var high: D = -low;
    for (positions) |p| {
        low = @min(low, D{ p[0], p[1], p[2] });
        high = @max(high, D{ p[0], p[1], p[2] });
    }
    const widest = if (count > 0) @reduce(.Max, high - low) else 0;
    const scale = if (widest > 0) 1 / widest else 1;

    var s: Shared = .{
        .points = try a.alloc(D, count),
        .planes = try a.alloc(Quadric, count),
        .triangles = try a.alloc([3]u32, source.len),
        .uvs = try a.alloc([3]Uv, uvs.len),
        .first = try a.alloc(u32, count),
        .next = try a.alloc(u32, source.len * 3),
        .last = try a.alloc(u32, count),
        .ages = try a.alloc(u32, count),
        .marks = try a.alloc(u32, count),
        .stuck = try a.alloc(bool, count),
        .border = try a.alloc(bool, count),
        .far = try a.alloc(bool, count),
    };
    for (s.points, positions) |*o, p| o.* = (D{ p[0], p[1], p[2] } - low) * all(scale);
    // Lo que está cerca en el espacio, también en la memoria.
    const place: ?[]const u32 = if (count > zone * 2) try nearness(a, s.points) else null;
    if (place) |where| {
        for (where, positions) |at, p| s.points[at] = (D{ p[0], p[1], p[2] } - low) * all(scale);
        const starts = try a.alloc(u32, count + 1);
        @memset(starts, 0);
        for (source) |t| starts[@min(where[t[0]], where[t[1]], where[t[2]]) + 1] += 1;
        for (1..count + 1) |i| starts[i] += starts[i - 1];
        for (source, 0..) |t, f| {
            const own = [3]u32{ where[t[0]], where[t[1]], where[t[2]] };
            const at = &starts[@min(own[0], own[1], own[2])];
            s.triangles[at.*] = own;
            if (uvs.len > 0) s.uvs[at.*] = uvs[f];
            at.* += 1;
        }
    } else {
        @memcpy(s.triangles, source);
        @memcpy(s.uvs, uvs);
    }
    @memset(s.first, none);
    @memset(s.ages, 0);
    @memset(s.marks, 0);
    @memset(s.stuck, false);
    @memset(s.border, false);
    @memset(s.far, false);

    var alive = source.len;
    for (s.triangles, 0..) |*t, f| {
        if (t[0] == t[1] or t[1] == t[2] or t[2] == t[0]) {
            t[0] = none;
            alive -= 1;
            continue;
        }
        for (t, 0..) |v, k| {
            const c: u32 = @intCast(f * 3 + k);
            s.next[c] = s.first[v];
            s.first[v] = c;
        }
    }
    tasks.split(tasks.Pool.shared(), count, 4096, &s, around);

    var mark: u32 = 0;
    if (place != null) alive = try Crew.reduce(&s, alive, target, &mark);
    var r: Reducer = .init(&s, a, try a.alloc(u32, Reducer.bucket_count));
    r.alive = alive;
    r.mark = mark;
    // Lo que no se pudo juntar puede poderse después, cuando ha cambiado lo de alrededor.
    var before = r.alive + 1;
    if (place != null and r.alive > target and r.alive <= target + few) {
        r.to = zone;
        try r.bidAll();
        try r.run(target, Reducer.bucket_count);
        r.to = @intCast(count);
    }
    while (r.alive > target and r.alive < before) {
        before = r.alive;
        try r.bidAll();
        try r.run(target, Reducer.bucket_count);
    }

    const map = try a.alloc(u32, count);
    @memset(map, none);
    var out: Result = .{
        .positions = try a.alloc(P, count),
        .triangles = try a.alloc([3]u32, r.alive),
        .uvs = try a.alloc([3]Uv, if (uvs.len > 0) r.alive else 0),
    };
    for (r.mesh.triangles) |t| if (t[0] != none) for (t) |v| {
        map[v] = 0;
    };
    var used: u32 = 0;
    for (map, r.mesh.points) |*slot, p| {
        if (slot.* == none) continue;
        slot.* = used;
        const q = p * all(widest) + low;
        out.positions[used] = .{ @floatCast(q[0]), @floatCast(q[1]), @floatCast(q[2]) };
        used += 1;
    }
    // Los que no se han movido, sin el redondeo de ir y volver.
    for (positions, 0..) |p, v| {
        const at = if (place) |where| where[v] else v;
        if (map[at] != none and r.mesh.ages[at] == 0) out.positions[map[at]] = p;
    }
    out.positions = out.positions[0..used];
    var at: usize = 0;
    for (r.mesh.triangles, 0..) |t, f| {
        if (t[0] == none) continue;
        out.triangles[at] = .{ map[t[0]], map[t[1]], map[t[2]] };
        if (uvs.len > 0) out.uvs[at] = r.mesh.uvs[f];
        at += 1;
    }
    return out;
}

/// Los planos que pasan por cada punto y, si está en un borde, otro de pie sobre cada arista
/// suelta, para que no encoja.
fn around(s: *Shared, _: usize, from: usize, to: usize) void {
    const r: Reducer = .init(s, undefined, &.{});
    for (from..to) |v_| {
        const v: u32 = @intCast(v_);
        var q: Quadric = .{};
        var it = r.corners(v);
        while (it.step()) |c| {
            const t = r.mesh.triangles[c / 3];
            const n = cross(r.mesh.points[t[1]] - r.mesh.points[t[0]], r.mesh.points[t[2]] - r.mesh.points[t[0]]);
            const size = @sqrt(dot(n, n));
            const unit = if (size > 0) n / all(size) else all(0);
            q.add(.plane(unit, -dot(unit, r.mesh.points[t[0]]), size));
            for (r.others(c)) |w| {
                // Cuántas caras tienen la misma arista. Son pocas: basta con volver a mirarlas.
                var times: usize = 0;
                var twin = r.corners(v);
                while (twin.step()) |d| {
                    const x, const y = r.others(d);
                    times += @intFromBool(x == w or y == w);
                    if (times > 2) break;
                }
                if (times > 2) s.stuck[v] = true;
                if (times != 1) continue;
                s.border[v] = true;
                const along = r.mesh.points[w] - r.mesh.points[v];
                const wall = cross(n, along);
                const tall = @sqrt(dot(wall, wall));
                if (!(tall > 0)) continue;
                const way = wall / all(tall);
                q.add(.plane(way, -dot(way, r.mesh.points[v]), dot(along, along) * 20));
            }
        }
        s.planes[v] = q;
    }
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const Sample = struct {
    positions: []P,
    triangles: [][3]u32,
    uvs: [][3]Uv,

    /// Una rejilla de `n` por `k`; con `round`, cerrada en un toro. `rough` la arruga.
    fn grid(a: Allocator, n: usize, k: usize, round: bool, rough: f32, random: std.Random) !Sample {
        const wide = if (round) n else n + 1;
        const tall = if (round) k else k + 1;
        const s: Sample = .{
            .positions = try a.alloc(P, wide * tall),
            .triangles = try a.alloc([3]u32, n * k * 2),
            .uvs = try a.alloc([3]Uv, n * k * 2),
        };
        for (0..tall) |j| for (0..wide) |i| {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const v = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(k));
            const more = rough * (random.float(f32) - 0.5);
            const thick = 0.4 + more;
            const tau = std.math.tau;
            s.positions[i + j * wide] = if (round)
                .{ (1 + thick * @cos(v * tau)) * @cos(u * tau), thick * @sin(v * tau), (1 + thick * @cos(v * tau)) * @sin(u * tau) }
            else
                .{ u, more, v };
        };
        for (0..k) |j| for (0..n) |i| {
            const q = [4]usize{ i + j * wide, (i + 1) % wide + j * wide, (i + 1) % wide + (j + 1) % tall * wide, i + (j + 1) % tall * wide };
            const f = (i + j * n) * 2;
            s.triangles[f] = .{ @intCast(q[0]), @intCast(q[2]), @intCast(q[1]) };
            s.triangles[f + 1] = .{ @intCast(q[0]), @intCast(q[3]), @intCast(q[2]) };
            const at = struct {
                fn of(x: usize, y: usize, w: usize, h: usize) Uv {
                    return .{ @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(w)), @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(h)) };
                }
            }.of;
            s.uvs[f] = .{ at(i, j, n, k), at(i + 1, j + 1, n, k), at(i + 1, j, n, k) };
            s.uvs[f + 1] = .{ at(i, j, n, k), at(i, j + 1, n, k), at(i + 1, j + 1, n, k) };
        };
        return s;
    }
};

fn volume(positions: []const P, triangles: []const [3]u32) f64 {
    var sum: f64 = 0;
    for (triangles) |t| {
        var p: [3]D = undefined;
        for (t, &p) |v, *o| o.* = .{ positions[v][0], positions[v][1], positions[v][2] };
        sum += dot(p[0], cross(p[1], p[2])) / 6;
    }
    return sum;
}

/// Cuántas aristas tienen una sola cara. Falla si alguna tiene dos en el mismo sentido.
fn open(a: Allocator, triangles: []const [3]u32) !usize {
    var sides: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    for (triangles) |t| for (0..3) |k| {
        const was = try sides.getOrPut(a, .{ t[k], t[(k + 1) % 3] });
        try testing.expect(!was.found_existing);
    };
    var count: usize = 0;
    var it = sides.keyIterator();
    while (it.next()) |s| count += @intFromBool(!sides.contains(.{ s[1], s[0] }));
    return count;
}

test "cientos de mallas cerradas siguen cerradas, del mismo tamaño y con los triángulos pedidos" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (0..400) |round| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try Sample.grid(a, r.intRangeAtMost(usize, 3, 50), r.intRangeAtMost(usize, 3, 30), true, if (round % 3 == 0) 0 else r.float(f32) * 0.1, r);
        const target = s.triangles.len * r.intRangeAtMost(usize, 5, 100) / 100;
        const with_uvs = round % 2 == 0;
        const done = try reduce(a, s.positions, s.triangles, if (with_uvs) s.uvs else &.{}, target);
        try testing.expectEqual(0, try open(a, done.triangles));
        // Un toro tiene tantas caras menos como el doble de sus puntos: no ha cambiado de forma.
        try testing.expectEqual(done.positions.len * 2, done.triangles.len);
        if (target > 150 and !with_uvs) {
            try testing.expect(done.triangles.len <= target);
            const was = volume(s.positions, s.triangles);
            try testing.expectApproxEqRel(was, volume(done.positions, done.triangles), 0.12);
        }
        try testing.expectEqual(if (with_uvs) done.triangles.len else 0, done.uvs.len);
    }
}

test "una malla grande, entre todos los hilos, queda igual de bien" {
    var random = std.Random.DefaultPrng.init(21);
    const r = random.random();
    for (0..6) |round| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try Sample.grid(a, 400, 60 + round * 40, true, 0.002, r);
        const target = s.triangles.len / ([_]usize{ 2, 10, 50 })[round % 3];
        const done = try reduce(a, s.positions, s.triangles, if (round >= 3) s.uvs else &.{}, target);
        try testing.expectEqual(0, try open(a, done.triangles));
        try testing.expectEqual(done.positions.len * 2, done.triangles.len);
        try testing.expect(done.triangles.len <= target and done.triangles.len + 2 >= target);
        try testing.expectApproxEqRel(volume(s.positions, s.triangles), volume(done.positions, done.triangles), 0.005);
    }
}

test "lo plano se queda en lo mínimo y los bordes no se mueven" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..100) |round| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try Sample.grid(a, r.intRangeAtMost(usize, 2, 30), r.intRangeAtMost(usize, 2, 30), false, 0, r);
        const done = try reduce(a, s.positions, s.triangles, if (round % 2 == 0) s.uvs else &.{}, 2);
        try testing.expect(done.triangles.len <= 8);
        var area: f64 = 0;
        for (done.triangles, 0..) |t, f| {
            var p: [3]D = undefined;
            for (t, &p, 0..) |v, *o, k| {
                o.* = .{ done.positions[v][0], done.positions[v][1], done.positions[v][2] };
                // La imagen sigue clavada a la malla.
                if (done.uvs.len > 0) for (0..2) |axis| {
                    try testing.expectApproxEqAbs(done.positions[v][axis * 2], done.uvs[f][k][axis], 1e-4);
                };
            }
            const n = cross(p[1] - p[0], p[2] - p[0]);
            try testing.expect(n[1] > 0);
            area += n[1] / 2;
        }
        try testing.expectApproxEqAbs(1, area, 1e-4);
    }
}

test "triángulos al azar: nada se rompe" {
    var random = std.Random.DefaultPrng.init(11);
    const r = random.random();
    for (0..1000) |round| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const positions = try a.alloc(P, r.intRangeAtMost(usize, 1, 40));
        for (positions) |*p| for (p) |*x| {
            x.* = switch (round % 4) {
                0 => @floatFromInt(r.intRangeAtMost(i32, -1, 1)),
                1 => r.float(f32) * 1e30,
                2 => r.float(f32) * 1e-30,
                else => r.float(f32),
            };
        };
        const triangles = try a.alloc([3]u32, r.intRangeAtMost(usize, 0, 200));
        const uvs = try a.alloc([3]Uv, triangles.len);
        for (triangles, uvs) |*t, *uv| for (t, uv) |*v, *p| {
            v.* = r.uintLessThan(u32, @intCast(positions.len));
            p.* = .{ r.float(f32), r.float(f32) };
        };
        const done = try reduce(a, positions, triangles, if (r.boolean()) uvs else &.{}, r.uintLessThan(usize, 50));
        for (done.triangles) |t| {
            for (t) |v| {
                try testing.expect(v < done.positions.len);
                for (done.positions[v]) |x| try testing.expect(std.math.isFinite(x));
            }
            try testing.expect(t[0] != t[1] and t[1] != t[2] and t[2] != t[0]);
        }
    }
}
