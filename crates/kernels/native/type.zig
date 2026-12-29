//! Texto con volumen: toma los contornos de la letra (`font.zig`), los rellena de
//! triángulos dejando los huecos y les da grosor, con el canto biselado.

const std = @import("std");
const font = @import("font.zig");
const picture = @import("picture.zig");
const Letters = @import("letters.zig").Letters;
const Allocator = std.mem.Allocator;
const Error = font.Error;

export fn edilpir_letters_clean(l: *Letters) void {
    l.* = l.clean();
}

/// En doble precisión, para que un punto casi en la recta no cambie de lado.
const D2 = [2]f64;

/// Más puntos en una letra es que está dañada.
const most_corners = 4096;

/// Recoge los contornos en puntos.
pub const Trace = struct {
    a: Allocator,
    steps: usize,
    points: std.ArrayListUnmanaged(D2) = .empty,
    starts: std.ArrayListUnmanaged(usize) = .empty,
    failed: bool = false,

    pub fn begin(t: *Trace, at: [2]f32) void {
        t.starts.append(t.a, t.points.items.len) catch {
            t.failed = true;
        };
        t.put(at);
    }

    fn put(t: *Trace, at: [2]f32) void {
        t.points.append(t.a, .{ at[0], at[1] }) catch {
            t.failed = true;
        };
    }

    pub fn line(t: *Trace, _: [2]f32, to: [2]f32) void {
        t.put(to);
    }

    pub fn curve(t: *Trace, a: [2]f32, b: [2]f32, d: [2]f32) void {
        for (1..t.steps + 1) |i| {
            const k = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(t.steps));
            const s = 1 - k;
            t.put(if (i == t.steps) d else .{
                s * s * a[0] + 2 * s * k * b[0] + k * k * d[0],
                s * s * a[1] + 2 * s * k * b[1] + k * k * d[1],
            });
        }
    }
};

/// Dos veces el área del triángulo; positiva si gira a la izquierda.
fn cross(a: D2, b: D2, c: D2) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn area(p: []const D2) f64 {
    var sum: f64 = 0;
    for (p, 0..) |a, i| {
        const b = p[(i + 1) % p.len];
        sum += a[0] * b[1] - a[1] * b[0];
    }
    return sum / 2;
}

fn holds(p: []const D2, q: D2) bool {
    var in = false;
    var j = p.len - 1;
    for (p, 0..) |a, i| {
        const b = p[j];
        if ((a[1] > q[1]) != (b[1] > q[1]) and q[0] < (b[0] - a[0]) * (q[1] - a[1]) / (b[1] - a[1]) + a[0]) in = !in;
        j = i;
    }
    return in;
}

/// Contorno ya limpio, girando a la izquierda por fuera y a la derecha los huecos.
const Loop = struct {
    points: []D2,
    /// Los mismos, metidos hacia dentro del trazo lo que mide el bisel.
    inner: []D2,
    /// Contornos que lo rodean, y el que lo rodea de cerca.
    depth: usize = 0,
    owner: usize = 0,
    /// Primer vértice de cada anillo en la malla.
    base: u32 = 0,
};

pub const Shape = struct {
    a: Allocator,
    positions: std.ArrayListUnmanaged([3]f32) = .empty,
    corners: std.ArrayListUnmanaged(u32) = .empty,
    ends: std.ArrayListUnmanaged(u32) = .empty,

    fn face(s: *Shape, list: []const u32) Error!void {
        try s.corners.appendSlice(s.a, list);
        try s.ends.append(s.a, @intCast(s.corners.items.len));
    }

    /// Añade una letra, con sus contornos.
    pub fn letter(s: *Shape, a: Allocator, t: *const Trace, l: *const Letters) Error!void {
        var loops: std.ArrayListUnmanaged(Loop) = .empty;
        if (t.points.items.len > most_corners) return error.Bad;
        for (t.starts.items, 0..) |from, i| {
            const to = if (i + 1 < t.starts.items.len) t.starts.items[i + 1] else t.points.items.len;
            const own = try tidy(a, t.points.items[from..to], l.size * 1e-4);
            if (own.len >= 3 and @abs(area(own)) > l.size * l.size * 1e-6) {
                try loops.append(a, .{ .points = own, .inner = own });
            }
        }
        const all = loops.items;
        for (all, 0..) |*o, i| {
            var tight = std.math.inf(f64);
            for (all, 0..) |other, k| {
                const size = @abs(area(other.points));
                if (i == k or size <= @abs(area(o.points)) or !holds(other.points, o.points[0])) continue;
                o.depth += 1;
                if (size < tight) {
                    tight = size;
                    o.owner = k;
                }
            }
        }
        for (all) |*o| {
            if ((area(o.points) > 0) != (o.depth % 2 == 0)) std.mem.reverse(D2, o.points);
            o.inner = if (l.bevel > 0) try inset(a, o.points, l.bevel) else o.points;
            try s.sides(o, l);
        }
        for (all, 0..) |*o, i| {
            if (o.depth % 2 != 0) continue;
            var ring: Ring = .{ .a = a };
            try ring.add(o);
            // Los huecos, del más a la derecha al más a la izquierda, se unen con un corte.
            var holes: std.ArrayListUnmanaged(*const Loop) = .empty;
            for (all) |*h| if (h.depth == o.depth + 1 and h.owner == i) try holes.append(a, h);
            std.mem.sort(*const Loop, holes.items, {}, struct {
                fn f(_: void, x: *const Loop, y: *const Loop) bool {
                    return rightmost(x.inner)[0] > rightmost(y.inner)[0];
                }
            }.f);
            for (holes.items) |h| try ring.join(h);
            try ring.fill(s, l);
        }
    }

    /// Los anillos de vértices y las caras de los lados.
    fn sides(s: *Shape, o: *Loop, l: *const Letters) Error!void {
        const n: u32 = @intCast(o.points.len);
        const half = l.depth / 2;
        const flat = l.bevel <= 0;
        o.base = @intCast(s.positions.items.len);
        const Row = struct { []const D2, f32 };
        const rows: []const Row = if (flat)
            &.{ .{ o.points, half }, .{ o.points, -half } }
        else
            &.{ .{ o.inner, half }, .{ o.points, half - l.bevel }, .{ o.points, l.bevel - half }, .{ o.inner, -half } };
        for (rows) |row| for (row[0]) |p| {
            try s.positions.append(s.a, .{ @floatCast(p[0]), @floatCast(p[1]), row[1] });
        };
        // Sin grosor es solo el dibujo: las dos caras no pueden compartir sitio.
        if (l.depth <= 0) return;
        for (0..rows.len - 1) |r| {
            const top = o.base + @as(u32, @intCast(r)) * n;
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % n;
                try s.face(&.{ top + i, top + n + i, top + n + j, top + j });
            }
        }
    }
};

fn rightmost(p: []const D2) D2 {
    var best = p[0];
    for (p) |q| if (q[0] > best[0]) {
        best = q;
    };
    return best;
}

/// Quita los puntos repetidos y los que no doblan nada.
fn tidy(a: Allocator, p: []const D2, close: f64) Error![]D2 {
    var out: std.ArrayListUnmanaged(D2) = .empty;
    for (p) |q| {
        if (!std.math.isFinite(q[0]) or !std.math.isFinite(q[1])) return error.Bad;
        if (out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            if (@abs(last[0] - q[0]) + @abs(last[1] - q[1]) < close) continue;
        }
        try out.append(a, q);
    }
    while (out.items.len > 1) {
        const last = out.items[out.items.len - 1];
        if (@abs(last[0] - out.items[0][0]) + @abs(last[1] - out.items[0][1]) >= close) break;
        _ = out.pop();
    }
    var i: usize = 0;
    while (out.items.len > 3 and i < out.items.len) {
        const n = out.items.len;
        const b, const c, const d = .{ out.items[(i + n - 1) % n], out.items[i], out.items[(i + 1) % n] };
        const long = std.math.hypot(d[0] - b[0], d[1] - b[1]);
        if (@abs(cross(b, c, d)) < close * 0.5 * long) _ = out.orderedRemove(i) else i += 1;
    }
    return out.items;
}

/// Cada punto, hacia la izquierda del contorno, que es donde está el trazo.
fn inset(a: Allocator, p: []const D2, by: f64) Error![]D2 {
    const out = try a.alloc(D2, p.len);
    for (p, out, 0..) |c, *o, i| {
        const b, const d = .{ p[(i + p.len - 1) % p.len], p[(i + 1) % p.len] };
        const u = unit(.{ c[0] - b[0], c[1] - b[1] });
        const v = unit(.{ d[0] - c[0], d[1] - c[1] });
        const side: D2 = .{ -(u[1] + v[1]), u[0] + v[0] };
        // En una punta muy aguda no se va más lejos que el doble.
        const room = @max(1 + u[0] * v[0] + u[1] * v[1], 0.5);
        o.* = .{ c[0] + side[0] * by / room, c[1] + side[1] * by / room };
    }
    return out;
}

fn unit(v: D2) D2 {
    const n = std.math.hypot(v[0], v[1]);
    return if (n > 0) .{ v[0] / n, v[1] / n } else .{ 0, 0 };
}

/// Contorno de una cara, con los huecos ya unidos a él.
const Ring = struct {
    a: Allocator,
    points: std.ArrayListUnmanaged(D2) = .empty,
    /// Vértice del frente que le toca a cada uno, y el de atrás.
    front: std.ArrayListUnmanaged(u32) = .empty,
    back: std.ArrayListUnmanaged(u32) = .empty,

    fn put(r: *Ring, o: *const Loop, i: usize) Error!void {
        try r.points.append(r.a, o.inner[i]);
        try r.front.append(r.a, o.base + @as(u32, @intCast(i)));
        const rows: usize = if (o.inner.ptr == o.points.ptr) 1 else 3;
        try r.back.append(r.a, o.base + @as(u32, @intCast(i + rows * o.points.len)));
    }

    fn add(r: *Ring, o: *const Loop) Error!void {
        for (0..o.points.len) |i| try r.put(o, i);
    }

    /// Une un hueco: desde su punto más a la derecha hasta uno del contorno que se vea.
    fn join(r: *Ring, h: *const Loop) Error!void {
        const p = r.points.items;
        var start: usize = 0;
        for (h.inner, 0..) |q, i| if (q[0] > h.inner[start][0]) {
            start = i;
        };
        const m = h.inner[start];
        // El lado más cercano hacia la derecha.
        var best = std.math.inf(f64);
        var at: usize = p.len;
        for (p, 0..) |a, i| {
            const b = p[(i + 1) % p.len];
            if ((a[1] > m[1]) == (b[1] > m[1])) continue;
            const x = a[0] + (b[0] - a[0]) * (m[1] - a[1]) / (b[1] - a[1]);
            if (x >= m[0] and x < best) {
                best = x;
                at = if (a[0] > b[0]) i else (i + 1) % p.len;
            }
        }
        if (at == p.len) return; // hueco que se sale: sin él, la cara se cierra igual
        // Si algún otro punto tapa la vista, el que menos se aparta de la horizontal.
        const hit: D2 = .{ best, m[1] };
        const seen = p[at];
        var slope = std.math.inf(f64);
        var chosen = at;
        for (p, 0..) |q, i| {
            if (q[0] < m[0] or !within(m, hit, seen, q)) continue;
            const own = @abs(q[1] - m[1]) / @max(q[0] - m[0], 1e-12);
            if (own < slope or own == slope and q[0] < p[chosen][0]) {
                // Un punto repetido por otro corte: el que mira hacia el hueco.
                if (std.meta.eql(q, p[chosen]) and !r.faces(i, m)) continue;
                slope = own;
                chosen = i;
            }
        }
        for (p, 0..) |q, i| if (std.meta.eql(q, p[chosen]) and r.faces(i, m)) {
            chosen = i;
            break;
        };
        // Contorno hasta el punto, hueco entero, y vuelta al punto.
        var out: Ring = .{ .a = r.a };
        for (0..chosen + 1) |i| try out.take(r, i);
        for (0..h.inner.len + 1) |k| try out.put(h, (start + k) % h.inner.len);
        for (chosen..p.len) |i| try out.take(r, i);
        r.* = out;
    }

    fn take(r: *Ring, o: *const Ring, i: usize) Error!void {
        try r.points.append(r.a, o.points.items[i]);
        try r.front.append(r.a, o.front.items[i]);
        try r.back.append(r.a, o.back.items[i]);
    }

    /// Si desde el punto `i` se puede salir hacia `m` por dentro.
    fn faces(r: *const Ring, i: usize, m: D2) bool {
        const p = r.points.items;
        const b, const c, const d = .{ p[(i + p.len - 1) % p.len], p[i], p[(i + 1) % p.len] };
        const left = cross(b, c, m) > 0;
        const right = cross(c, d, m) > 0;
        return if (cross(b, c, d) >= 0) left and right else left or right;
    }

    /// Corta orejas hasta que no queda nada.
    fn fill(r: *const Ring, s: *Shape, l: *const Letters) Error!void {
        const p = r.points.items;
        const next = try r.a.alloc(u32, p.len);
        const last = try r.a.alloc(u32, p.len);
        for (next, last, 0..) |*n, *b, i| {
            n.* = @intCast((i + 1) % p.len);
            b.* = @intCast((i + p.len - 1) % p.len);
        }
        var left = p.len;
        var i: u32 = 0;
        var tries: usize = 0;
        while (left > 2) {
            const b, const d = .{ last[i], next[i] };
            // Sin orejas buenas, el contorno se cruza: se corta por donde se pueda.
            if (tries <= left and !ear(p, next, b, i, d)) {
                tries += 1;
                i = d;
                continue;
            }
            const f = r.front.items;
            const k = r.back.items;
            if (cross(p[b], p[i], p[d]) != 0 or f[b] != f[d]) {
                if (f[b] != f[i] and f[i] != f[d] and f[b] != f[d]) {
                    try s.face(&.{ f[b], f[i], f[d] });
                    if (l.depth > 0) try s.face(&.{ k[d], k[i], k[b] });
                }
            }
            next[b] = d;
            last[d] = b;
            left -= 1;
            tries = 0;
            // Saltar uno da triángulos menos afilados.
            i = next[d];
        }
    }

    fn ear(p: []const D2, next: []const u32, b: u32, i: u32, d: u32) bool {
        if (!(cross(p[b], p[i], p[d]) > 0)) return false;
        var k = next[d];
        while (k != b) : (k = next[k]) {
            const q = p[k];
            if (std.meta.eql(q, p[b]) or std.meta.eql(q, p[i]) or std.meta.eql(q, p[d])) continue;
            if (within(p[b], p[i], p[d], q)) return false;
        }
        return true;
    }
};

/// Si `q` está dentro del triángulo o en su borde, gire como gire.
fn within(a: D2, b: D2, c: D2, q: D2) bool {
    const x, const y, const z = .{ cross(a, b, q), cross(b, c, q), cross(c, a, q) };
    return x >= 0 and y >= 0 and z >= 0 or x <= 0 and y <= 0 and z <= 0;
}

const Built = extern struct {
    positions: [*]const [3]f32,
    position_count: usize,
    corners: [*]const u32,
    corner_count: usize,
    ends: [*]const u32,
    end_count: usize,
};

fn build(a: Allocator, data: []const u8, given: *const Letters, text: []const u8, out: *Built) Error!void {
    const l = given.clean();
    const face = try font.Face.open(data);
    const scale = l.size / face.unit;
    var s: Shape = .{ .a = a };
    var scratch = std.heap.ArenaAllocator.init(a);
    var x: f32 = 0;
    const letters = std.unicode.Utf8View.init(text) catch return error.Bad;
    var each = letters.iterator();
    while (each.nextCodepoint()) |letter| {
        const g = try face.glyph(letter);
        const own = scratch.allocator();
        var trace: Trace = .{ .a = own, .steps = l.steps };
        var pen: font.Pen(Trace) = .{ .a = own, .face = &face, .cover = &trace };
        try pen.draw(g, .{ .a = scale, .b = 0, .c = 0, .d = scale, .e = x, .f = 0 });
        if (trace.failed) return error.OutOfMemory;
        try s.letter(own, &trace, &l);
        x += try face.advance(g) * scale + l.gap * l.size;
        _ = scratch.reset(.retain_capacity);
    }
    // Centrado, y apoyado en la línea de base.
    const middle = (x - l.gap * l.size) / 2;
    for (s.positions.items) |*p| p[0] -= middle;
    out.* = .{
        .positions = s.positions.items.ptr,
        .position_count = s.positions.items.len,
        .corners = s.corners.items.ptr,
        .corner_count = s.corners.items.len,
        .ends = s.ends.items.ptr,
        .end_count = s.ends.items.len,
    };
}

/// La malla de un texto en UTF-8. Nulo si la fuente no sirve.
export fn edilpir_letters_build(data: [*]const u8, size: usize, l: *const Letters, text: [*]const u8, len: usize, out: *Built) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    build(own.allocator(), data[0..size], l, text[0..len], out) catch {
        picture.edilpir_files_release(own);
        return null;
    };
    return own;
}

const testing = std.testing;

/// Área que cubren los triángulos del frente de unos contornos.
fn filled(a: Allocator, loops: []const []const D2, l: Letters) !struct { f64, usize } {
    var t: Trace = .{ .a = a, .steps = 1 };
    for (loops) |loop| {
        try t.starts.append(a, t.points.items.len);
        try t.points.appendSlice(a, loop);
    }
    var s: Shape = .{ .a = a };
    try s.letter(a, &t, &l);
    var sum: f64 = 0;
    var from: u32 = 0;
    for (s.ends.items) |end| {
        const f = s.corners.items[from..end];
        from = end;
        if (f.len != 3) continue;
        var p: [3]D2 = undefined;
        for (f, &p) |v, *q| q.* = .{ s.positions.items[v][0], s.positions.items[v][1] };
        if (s.positions.items[f[0]][2] <= 0) continue;
        try testing.expect(cross(p[0], p[1], p[2]) >= 0);
        sum += cross(p[0], p[1], p[2]) / 2;
    }
    // Cada lado de una cara lo comparte otra, al revés: la malla está cerrada.
    var seen = std.AutoHashMap([2]u32, void).init(a);
    from = 0;
    for (s.ends.items) |end| {
        const f = s.corners.items[from..end];
        from = end;
        for (f, 0..) |v, i| try testing.expect(!(try seen.getOrPut(.{ v, f[(i + 1) % f.len] })).found_existing);
    }
    var sides = seen.keyIterator();
    while (sides.next()) |k| try testing.expect(seen.contains(.{ k[1], k[0] }));
    return .{ sum, s.ends.items.len };
}

test "los huecos quedan vacíos y la malla se cierra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const square = [_]D2{ .{ 0, 0 }, .{ 10, 0 }, .{ 10, 10 }, .{ 0, 10 } };
    // Dos huecos, girando cada uno para un lado, y una isla dentro de uno.
    const one = [_]D2{ .{ 1, 1 }, .{ 4, 1 }, .{ 4, 4 }, .{ 1, 4 } };
    const two = [_]D2{ .{ 5, 5 }, .{ 5, 9 }, .{ 9, 9 }, .{ 9, 5 } };
    const isle = [_]D2{ .{ 6, 6 }, .{ 7, 6 }, .{ 7, 7 }, .{ 6, 7 } };
    const sharp: Letters = .{ .size = 10, .depth = 1, .bevel = 0 };
    const got = try filled(a, &.{ &square, &one, &two, &isle }, sharp);
    try testing.expectApproxEqAbs(100.0 - 9 - 16 + 1, got[0], 1e-3);
    // Con bisel, el frente mengua lo que mide.
    const soft: Letters = .{ .size = 10, .depth = 1, .bevel = 0.1 };
    const bevelled = try filled(a, &.{ &square, &one }, soft);
    try testing.expectApproxEqAbs(9.8 * 9.8 - 3.2 * 3.2, bevelled[0], 1e-3);
}

test "contornos al azar con forma de estrella se llenan enteros" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    for (0..300) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const n = 5 + r.uintLessThan(usize, 60);
        const big = try a.alloc(D2, n);
        const small = try a.alloc(D2, n);
        for (big, small, 0..) |*b, *s, i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)) * std.math.tau;
            const far = 5 + 5 * r.float(f64);
            b.* = .{ far * @cos(t), far * @sin(t) };
            // Siempre dentro del grande.
            s.* = .{ far * 0.3 * @cos(t), far * 0.3 * @sin(t) };
        }
        const got = try filled(a, &.{ big, small }, .{ .size = 10, .depth = 1, .bevel = 0 });
        try testing.expectApproxEqRel(area(big) - area(small), got[0], 1e-3);
    }
}
