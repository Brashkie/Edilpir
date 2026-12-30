//! Punto más cercano de una malla de triángulos, y de qué lado se está.

const std = @import("std");
const builtin = @import("builtin");
const drift = @import("drift.zig");
const m = @import("math.zig");
const V = m.V;
const P = m.P;
const dot = m.dot;
const cross = m.cross;
const splat = m.splat;
const Allocator = std.mem.Allocator;

const none = std.math.maxInt(u32);
/// Como en closest.c.
const flat: u32 = 1 << 31;
/// Triángulos en cada hoja del árbol.
const leaf = 4;

const Node = struct {
    low: V,
    high: V,
    /// Primero de la hoja, o el hijo derecho; el izquierdo es el siguiente nodo.
    next: u32,
    /// 0 si no es una hoja.
    count: u32,
};

/// Los puntos que se miran juntos.
pub const lanes = 8;
const F = @Vector(lanes, f32);

/// Un triángulo como lo quiere `closest.c`.
const Face = extern struct {
    corner: P,
    ab: P,
    ac: P,
    normal: P,
    ab2: f32,
    ac2: f32,
    both: f32,
    one: f32,
    two: f32,
    three: f32,

    fn of(a: V, b: V, c: V) Face {
        const ab = b - a;
        const ac = c - a;
        // Un obstáculo que se deforma puede dejar aristas de largo cero.
        const least = std.math.floatMin(f32);
        return .{
            .corner = a,
            .ab = ab,
            .ac = ac,
            .normal = m.normalize(cross(ab, ac)),
            .ab2 = dot(ab, ab),
            .ac2 = dot(ac, ac),
            .both = dot(ab, ac),
            .one = 1 / @max(dot(ab, ab), least),
            .two = 1 / @max(dot(ac, ac), least),
            .three = 1 / @max(dot(c - b, c - b), least),
        };
    }
};

const native = struct {
    extern fn edilpir_closest_base(faces: [*]const Face, count: u32, first: u32, p: *const [3][lanes]f32, best: *[lanes]f32, which: *[lanes]u32) void;
    extern fn edilpir_closest_wide(faces: [*]const Face, count: u32, first: u32, p: *const [3][lanes]f32, best: *[lanes]f32, which: *[lanes]u32) void;
};

pub const Touch = struct {
    /// Punto de la superficie.
    at: V,
    /// Hacia fuera, o hacia el lado desde el que se llega.
    normal: V,
    /// Negativa dentro.
    distance: f32,
    triangle: u32,
    /// Cuánto hay de cada esquina en `at`.
    parts: V,
};

/// Dónde cae el punto más cercano de un triángulo.
pub const Place = struct { parts: V, feature: enum { face, edge, corner }, slot: usize = 0 };

pub fn project(p: V, a: V, b: V, c: V) Place {
    const ab = b - a;
    const ac = c - a;
    const ap = p - a;
    const d1 = dot(ab, ap);
    const d2 = dot(ac, ap);
    if (d1 <= 0 and d2 <= 0) return .{ .parts = .{ 1, 0, 0 }, .feature = .corner, .slot = 0 };
    const bp = p - b;
    const d3 = dot(ab, bp);
    const d4 = dot(ac, bp);
    if (d3 >= 0 and d4 <= d3) return .{ .parts = .{ 0, 1, 0 }, .feature = .corner, .slot = 1 };
    const vc = d1 * d4 - d3 * d2;
    if (vc <= 0 and d1 >= 0 and d3 <= 0) {
        const t = d1 / (d1 - d3);
        return .{ .parts = .{ 1 - t, t, 0 }, .feature = .edge, .slot = 0 };
    }
    const cp = p - c;
    const d5 = dot(ab, cp);
    const d6 = dot(ac, cp);
    if (d6 >= 0 and d5 <= d6) return .{ .parts = .{ 0, 0, 1 }, .feature = .corner, .slot = 2 };
    const vb = d5 * d2 - d1 * d6;
    if (vb <= 0 and d2 >= 0 and d6 <= 0) {
        const t = d2 / (d2 - d6);
        return .{ .parts = .{ 1 - t, 0, t }, .feature = .edge, .slot = 2 };
    }
    const va = d3 * d6 - d5 * d4;
    if (va <= 0 and d4 - d3 >= 0 and d5 - d6 >= 0) {
        const t = (d4 - d3) / ((d4 - d3) + (d5 - d6));
        return .{ .parts = .{ 0, 1 - t, t }, .feature = .edge, .slot = 1 };
    }
    const scale = 1 / (va + vb + vc);
    return .{ .parts = .{ va * scale, vb * scale, vc * scale }, .feature = .face };
}

/// A qué distancia está la superficie, en una rejilla. Un punto no puede estar más cerca
/// de ella que el centro de su celda menos lo que hay entre los dos: con eso se descarta
/// casi todo lo que no toca sin mirar ni un triángulo.
pub const Field = struct {
    const side = 20;

    far: *const [side * side * side]f32,
    low: V,
    cell: V,
    scale: V,

    pub fn of(a: Allocator, s: *const Shape) Allocator.Error!Field {
        const far = try a.create([side * side * side]f32);
        const cell = @max(s.high - s.low, splat(1e-9)) / splat(side);
        var i: usize = 0;
        while (i < far.len) : (i += lanes) {
            var p: [3][lanes]f32 = undefined;
            for (0..lanes) |k| {
                const at = i + k;
                const q = s.low + cell * V{ @as(f32, @floatFromInt(at % side)) + 0.5, @as(f32, @floatFromInt(at / side % side)) + 0.5, @as(f32, @floatFromInt(at / (side * side))) + 0.5 };
                for (&p, 0..) |*axis, x| axis[k] = q[x];
            }
            var found: [lanes]?Touch = undefined;
            s.touches(&p, @splat(true), s.high, m.length(s.high - s.low) * 2, false, &found);
            for (far[i..][0..lanes], found) |*o, t| o.* = if (t) |x| @abs(x.distance) else 0;
        }
        return .{ .far = far, .low = s.low, .cell = cell, .scale = splat(1) / cell };
    }

    /// Los que pueden tener la superficie a menos de `reach`.
    pub inline fn near(f: *const Field, p: *const [3]F, reach: f32) @Vector(lanes, bool) {
        const I = @Vector(lanes, i32);
        var index: I = @splat(0);
        var off: F = @splat(0);
        inline for (.{ 2, 1, 0 }) |k| {
            const x = @max(@min((p[k] - @as(F, @splat(f.low[k]))) * @as(F, @splat(f.scale[k])), @as(F, @splat(side - 1))), @as(F, @splat(0)));
            const at: I = @intFromFloat(x);
            index = index * @as(I, @splat(side)) + at;
            const d = p[k] - (@as(F, @floatFromInt(at)) + @as(F, @splat(0.5))) * @as(F, @splat(f.cell[k])) - @as(F, @splat(f.low[k]));
            off += d * d;
        }
        var far: [lanes]f32 = undefined;
        for (&far, @as([lanes]i32, index)) |*o, i| o.* = f.far[@intCast(i)];
        // Más cerca que `far - |off|` no puede estar.
        const spare = @max(@as(F, far) * @as(F, @splat(0.9999)) - @as(F, @splat(reach)), @as(F, @splat(0)));
        return off >= spare * spare;
    }
};

pub const Shape = struct {
    points: []V,
    /// Sin los que no tienen área al empezar, y orientados hacia fuera.
    triangles: [][3]u32,
    /// El triángulo que hay al otro lado de cada arista.
    twins: [][3]u32,
    /// De cada vértice, con el peso del ángulo de cada cara.
    normals: []V,
    /// Vértices del borde de una malla abierta.
    border: []bool,
    closed: bool,
    nodes: []Node,
    order: []u32,
    /// En el orden de `order`.
    faces: []Face,
    low: V = m.zero,
    high: V = m.zero,

    pub fn init(a: Allocator, positions: []const P, triangles: []const [3]u32) Allocator.Error!Shape {
        const points = try a.alloc(V, positions.len);
        for (points, positions) |*p, q| p.* = q;
        var kept: std.ArrayListUnmanaged([3]u32) = .{};
        try kept.ensureTotalCapacity(a, triangles.len);
        var volume: f64 = 0;
        for (triangles) |t| {
            const x = points[t[0]];
            const area = cross(points[t[1]] - x, points[t[2]] - x);
            if (!(dot(area, area) > 0)) continue;
            volume += dot(x - points[0], area);
            kept.appendAssumeCapacity(t);
        }
        // Un reflejo da la vuelta a las caras.
        if (volume < 0) for (kept.items) |*t| std.mem.swap(u32, &t[1], &t[2]);
        const all = kept.items;

        const twins = try a.alloc([3]u32, all.len);
        const border = try a.alloc(bool, positions.len);
        @memset(border, false);
        var sides: std.AutoHashMapUnmanaged([2]u32, u32) = .{};
        defer sides.deinit(a);
        try sides.ensureTotalCapacity(a, @intCast(all.len * 3));
        var closed = all.len > 0;
        for (all, 0..) |t, i| for (0..3) |k| {
            const known = sides.getOrPutAssumeCapacity(.{ t[k], t[(k + 1) % 3] });
            if (known.found_existing) closed = false; // más de dos caras en una arista
            known.value_ptr.* = @intCast(i);
        };
        for (all, twins) |t, *twin| for (0..3) |k| {
            twin[k] = sides.get(.{ t[(k + 1) % 3], t[k] }) orelse none;
            if (twin[k] == none) {
                closed = false;
                border[t[k]] = true;
                border[t[(k + 1) % 3]] = true;
            }
        };
        var s: Shape = .{
            .points = points,
            .triangles = all,
            .twins = twins,
            .normals = try a.alloc(V, points.len),
            .border = border,
            .closed = closed,
            .nodes = &.{},
            .order = try a.alloc(u32, all.len),
            .faces = try a.alloc(Face, all.len),
        };
        try s.build(a);
        s.refit();
        return s;
    }

    /// Ordena los triángulos por una curva que pasa cerca de los vecinos y los va
    /// partiendo por la mitad.
    fn build(s: *Shape, a: Allocator) Allocator.Error!void {
        for (s.order, 0..) |*o, i| o.* = @intCast(i);
        if (s.order.len == 0) return;
        var low = splat(std.math.inf(f32));
        var high = splat(-std.math.inf(f32));
        for (s.points) |p| {
            low = @min(low, p);
            high = @max(high, p);
        }
        const scale = splat(1023) / @max(high - low, splat(1e-30));
        const codes = try a.alloc(u32, s.order.len);
        defer a.free(codes);
        for (s.triangles, codes) |t, *code| {
            const middle = (s.points[t[0]] + s.points[t[1]] + s.points[t[2]]) / splat(3);
            const cell = @max(@min((middle - low) * scale, splat(1023)), splat(0));
            code.* = 0;
            for (0..3) |k| {
                var x: u32 = @intFromFloat(cell[k]);
                x = (x | x << 16) & 0x030000FF;
                x = (x | x << 8) & 0x0300F00F;
                x = (x | x << 4) & 0x030C30C3;
                x = (x | x << 2) & 0x09249249;
                code.* |= x << @intCast(k);
            }
        }
        std.sort.pdq(u32, s.order, codes, struct {
            fn less(c: []u32, x: u32, y: u32) bool {
                return c[x] < c[y] or (c[x] == c[y] and x < y);
            }
        }.less);
        var nodes: std.ArrayListUnmanaged(Node) = .{};
        try nodes.ensureTotalCapacity(a, s.order.len + 1);
        try grow(a, &nodes, 0, @intCast(s.order.len));
        s.nodes = nodes.items;
    }

    fn grow(a: Allocator, nodes: *std.ArrayListUnmanaged(Node), from: u32, to: u32) Allocator.Error!void {
        const own = nodes.items.len;
        const small = to - from <= leaf;
        try nodes.append(a, .{ .low = m.zero, .high = m.zero, .next = from, .count = if (small) to - from else 0 });
        if (small) return;
        const half = from + (to - from) / 2;
        try grow(a, nodes, from, half);
        nodes.items[own].next = @intCast(nodes.items.len);
        try grow(a, nodes, half, to);
    }

    /// Pone al día cajas y normales después de mover los puntos.
    pub fn refit(s: *Shape) void {
        @memset(s.normals, m.zero);
        for (s.triangles) |t| {
            const p = [3]V{ s.points[t[0]], s.points[t[1]], s.points[t[2]] };
            const n = m.normalize(cross(p[1] - p[0], p[2] - p[0]));
            for (0..3) |k| {
                const u = m.normalize(p[(k + 1) % 3] - p[k]);
                const v = m.normalize(p[(k + 2) % 3] - p[k]);
                s.normals[t[k]] += n * splat(std.math.acos(std.math.clamp(dot(u, v), -1, 1)));
            }
        }
        for (s.order, s.faces) |o, *face| {
            const t = s.triangles[o];
            face.* = .of(s.points[t[0]], s.points[t[1]], s.points[t[2]]);
        }
        var i = s.nodes.len;
        while (i > 0) {
            i -= 1;
            const n = &s.nodes[i];
            if (n.count == 0) {
                n.low = @min(s.nodes[i + 1].low, s.nodes[n.next].low);
                n.high = @max(s.nodes[i + 1].high, s.nodes[n.next].high);
                continue;
            }
            n.low = splat(std.math.inf(f32));
            n.high = splat(-std.math.inf(f32));
            for (s.order[n.next..][0..n.count]) |o| for (s.triangles[o]) |v| {
                n.low = @min(n.low, s.points[v]);
                n.high = @max(n.high, s.points[v]);
            };
        }
        if (s.nodes.len > 0) {
            s.low = s.nodes[0].low;
            s.high = s.nodes[0].high;
        }
    }

    pub fn faceNormal(s: *const Shape, i: u32) V {
        const t = s.triangles[i];
        const p = s.points[t[0]];
        return m.normalize(cross(s.points[t[1]] - p, s.points[t[2]] - p));
    }

    /// Lo más cercano a `p` a menos de `reach`. En una malla abierta no hay dentro ni
    /// fuera: se está del lado en el que está `from`.
    pub fn touch(s: *const Shape, p: V, from: V, reach: f32) ?Touch {
        if (s.nodes.len == 0) return null;
        const away = struct {
            inline fn away(n: *const Node, q: V) f32 {
                const d = @max(@max(n.low - q, q - n.high), splat(0));
                return dot(d, d);
            }
        }.away;
        var best = reach * reach;
        var found: ?Place = null;
        var which: u32 = 0;
        var stack: [64]u32 = undefined;
        var size: usize = 0;
        if (away(&s.nodes[0], p) < best) {
            stack[0] = 0;
            size = 1;
        }
        while (size > 0) {
            size -= 1;
            const i = stack[size];
            const n = &s.nodes[i];
            if (away(n, p) >= best) continue;
            if (n.count == 0) {
                // Se mira antes el que está más cerca.
                const l = away(&s.nodes[i + 1], p);
                const r = away(&s.nodes[n.next], p);
                stack[size] = if (l < r) n.next else i + 1;
                stack[size + 1] = if (l < r) i + 1 else n.next;
                size += 2;
                continue;
            }
            for (s.order[n.next..][0..n.count]) |o| {
                const place = project(p, s.points[s.triangles[o][0]], s.points[s.triangles[o][1]], s.points[s.triangles[o][2]]);
                const d = p - s.blend(o, place.parts);
                if (dot(d, d) < best) {
                    best = dot(d, d);
                    found = place;
                    which = o;
                }
            }
        }
        return s.finish(p, from, which, found orelse return null);
    }

    /// Lo mismo con varios puntos a la vez; `p` va por ejes. Los que no son verdad en
    /// `wanted` no se miran. Sin `parts` no siempre se dice en qué parte del triángulo.
    pub fn touches(s: *const Shape, p: *const [3][lanes]f32, wanted: @Vector(lanes, bool), from: V, reach: f32, parts: bool, out: *[lanes]?Touch) void {
        out.* = @splat(null);
        if (s.nodes.len == 0) return;
        const points = [3]F{ p[0], p[1], p[2] };
        // Con algo de margen: lo que cuenta es la distancia exacta, que sale al final.
        var best: [lanes]f32 = @select(f32, wanted, @as(F, @splat(reach * reach * 1.001)), @as(F, @splat(-1)));
        var which: [lanes]u32 = @splat(none);
        const look = if (builtin.cpu.arch == .x86_64 and drift.ready()) &native.edilpir_closest_wide else &native.edilpir_closest_base;
        if (s.faces.len <= 16) {
            look(s.faces.ptr, @intCast(s.faces.len), 0, p, &best, &which);
        } else {
            const away = struct {
                /// Lo que le falta al que más cerca está, si le puede interesar a alguno.
                inline fn away(n: *const Node, q: *const [3]F, limit: F) f32 {
                    var sum: F = @splat(0);
                    inline for (0..3) |k| {
                        const d = @max(@max(@as(F, @splat(n.low[k])) - q[k], q[k] - @as(F, @splat(n.high[k]))), @as(F, @splat(0)));
                        sum += d * d;
                    }
                    const far: F = @splat(std.math.inf(f32));
                    return @reduce(.Min, @select(f32, sum < limit, sum, far));
                }
            }.away;
            var stack: [64]u32 = undefined;
            stack[0] = 0;
            var size: usize = 1;
            while (size > 0) {
                size -= 1;
                const i = stack[size];
                const n = &s.nodes[i];
                if (n.count > 0) {
                    look(s.faces.ptr + n.next, n.count, n.next, p, &best, &which);
                    continue;
                }
                const l = away(&s.nodes[i + 1], &points, best);
                const r = away(&s.nodes[n.next], &points, best);
                const order = if (l < r) [2]u32{ n.next, i + 1 } else [2]u32{ i + 1, n.next };
                for (order, if (l < r) [2]f32{ r, l } else [2]f32{ l, r }) |child, far| if (far != std.math.inf(f32)) {
                    stack[size] = child;
                    size += 1;
                };
            }
        }
        for (which, 0..) |w, i| if (w != none) {
            const o = s.order[w & ~flat];
            const t = s.triangles[o];
            const q: V = .{ p[0][i], p[1][i], p[2][i] };
            if (w & flat != 0 and !parts) {
                // Dentro de una cara, que es donde caen casi todos, basta la altura.
                const face = &s.faces[w & ~flat];
                const n: V = face.normal;
                const corner: V = face.corner;
                const height = dot(q - corner, n);
                const side: f32 = if (!s.closed and dot(from - corner, n) < 0) -1 else 1;
                if (@abs(height) < reach) out[i] = .{ .at = q - n * splat(height), .normal = n * splat(side), .distance = height * side, .triangle = o, .parts = m.zero };
                continue;
            }
            const touched = s.finish(q, from, o, project(q, s.points[t[0]], s.points[t[1]], s.points[t[2]]));
            if (@abs(touched.distance) < reach) out[i] = touched;
        };
    }

    /// Lo que se sabe de un punto cuando ya se conoce el triángulo que tiene más cerca.
    fn finish(s: *const Shape, p: V, from: V, which: u32, place: Place) Touch {
        const at = s.blend(which, place.parts);
        const d = p - at;
        const distance = m.length(d);
        const face = s.faceNormal(which);
        const straight = if (distance > 1e-9) d / splat(distance) else face;
        const t = s.triangles[which];
        var out: Touch = .{ .at = at, .normal = straight, .distance = distance, .triangle = which, .parts = place.parts };
        if (s.closed) {
            const facing = switch (place.feature) {
                .face => face,
                .edge => face + s.faceNormal(s.twins[which][place.slot]),
                .corner => s.normals[t[place.slot]],
            };
            if (distance <= 1e-9) out.normal = m.normalize(facing);
            if (dot(d, facing) < 0) {
                out.normal = -straight;
                out.distance = -distance;
            }
            return out;
        }
        // Más allá del borde no se ha cruzado nada.
        const outside = switch (place.feature) {
            .face => false,
            .edge => s.twins[which][place.slot] == none,
            .corner => s.border[t[place.slot]],
        };
        if (outside and distance > 1e-9) return out;
        const side: f32 = if (dot(from - at, face) < 0) -1 else 1;
        if (distance <= 1e-9 or dot(d, face) * side < 0) {
            out.normal = face * splat(side);
            out.distance = -distance;
        }
        return out;
    }

    pub fn blend(s: *const Shape, i: u32, parts: V) V {
        const t = s.triangles[i];
        return s.points[t[0]] * splat(parts[0]) + s.points[t[1]] * splat(parts[1]) + s.points[t[2]] * splat(parts[2]);
    }
};

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

pub const cube_points = [8]P{
    .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 },
    .{ -1, -1, 1 },  .{ 1, -1, 1 },  .{ 1, 1, 1 },  .{ -1, 1, 1 },
};
pub const cube_triangles = [12][3]u32{
    .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 4, 5, 6 }, .{ 4, 6, 7 }, .{ 0, 1, 5 }, .{ 0, 5, 4 },
    .{ 3, 7, 6 }, .{ 3, 6, 2 }, .{ 0, 4, 7 }, .{ 0, 7, 3 }, .{ 1, 2, 6 }, .{ 1, 6, 5 },
};

test "la distancia a un cubo es la exacta, dentro y fuera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Shape.init(arena.allocator(), &cube_points, &cube_triangles);
    // Al revés debe dar lo mismo: se orienta sola.
    var turned = cube_triangles;
    for (&turned) |*t| std.mem.swap(u32, &t[0], &t[1]);
    const back = try Shape.init(arena.allocator(), &cube_points, &turned);
    try testing.expect(s.closed and back.closed);
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..5000) |_| {
        const p: V = .{ r.float(f32) * 4 - 2, r.float(f32) * 4 - 2, r.float(f32) * 4 - 2 };
        const d = @abs(p) - splat(1);
        const out = @max(d, splat(0));
        const wanted = m.length(out) + @min(@reduce(.Max, d), 0);
        for ([_]*const Shape{ &s, &back }) |shape| {
            const t = shape.touch(p, p, 9).?;
            try testing.expectApproxEqAbs(wanted, t.distance, 1e-5);
            try testing.expect(m.length(t.at + t.normal * splat(t.distance) - p) < 1e-5);
        }
        try testing.expect((s.touch(p, p, 0.3) != null) == (@abs(wanted) < 0.3));
    }
}

test "ocho puntos a la vez dan lo mismo que de uno en uno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    // Un paisaje con cientos de triángulos, y un cubo, que no baja por el árbol.
    const n = 18;
    var points: [n * n]P = undefined;
    for (&points, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % n)) * 0.2 - 1.7, r.float(f32) * 0.3, @as(f32, @floatFromInt(i / n)) * 0.2 - 1.7 };
    var triangles: [(n - 1) * (n - 1) * 2][3]u32 = undefined;
    for (0..n - 1) |i| for (0..n - 1) |j| {
        const v: u32 = @intCast(i * n + j);
        triangles[(i * (n - 1) + j) * 2] = .{ v, v + n, v + 1 };
        triangles[(i * (n - 1) + j) * 2 + 1] = .{ v + 1, v + n, v + n + 1 };
    };
    for ([_]Shape{
        try .init(arena.allocator(), &cube_points, &cube_triangles),
        try .init(arena.allocator(), &points, &triangles),
    }) |s| for (0..3000) |round| {
        const reach: f32 = if (round % 2 == 0) 0.2 else 1.5;
        var p: [3][lanes]f32 = undefined;
        for (&p) |*axis| for (axis) |*x| {
            x.* = r.float(f32) * 4 - 2;
        };
        var wanted: @Vector(lanes, bool) = @splat(true);
        wanted[round % lanes] = false;
        const from: V = .{ 0, 3, 0 };
        var all: [lanes]?Touch = undefined;
        s.touches(&p, wanted, from, reach, true, &all);
        for (all, 0..) |t, i| {
            const q: V = .{ p[0][i], p[1][i], p[2][i] };
            const one = if (wanted[i]) s.touch(q, from, reach) else null;
            try testing.expectEqual(one != null, t != null);
            if (one) |x| {
                // Justo en una arista vale cualquiera de sus dos caras, y en una malla
                // abierta no siempre están las dos del mismo lado.
                try testing.expectApproxEqAbs(@abs(x.distance), @abs(t.?.distance), 1e-5);
                try testing.expect(m.length(x.at - t.?.at) < 1e-3);
            }
        }
        if (builtin.cpu.arch == .x86_64 and drift.ready()) {
            var best: [2][lanes]f32 = @splat(@splat(4));
            var which: [2][lanes]u32 = @splat(@splat(none));
            native.edilpir_closest_base(s.faces.ptr, @intCast(s.faces.len), 0, &p, &best[0], &which[0]);
            native.edilpir_closest_wide(s.faces.ptr, @intCast(s.faces.len), 0, &p, &best[1], &which[1]);
            try testing.expectEqual(best[0], best[1]);
            try testing.expectEqual(which[0], which[1]);
        }
    };
}

test "en una malla abierta el lado lo decide de dónde se viene" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const points = [_]P{ .{ -1, 0, -1 }, .{ 1, 0, -1 }, .{ 1, 0, 1 }, .{ -1, 0, 1 } };
    const s = try Shape.init(arena.allocator(), &points, &.{ .{ 0, 2, 1 }, .{ 0, 3, 2 } });
    try testing.expect(!s.closed);
    const up: V = .{ 0, 5, 0 };
    const t = s.touch(.{ 0.2, -0.1, 0.3 }, up, 1).?;
    try testing.expect(t.normal[1] == 1 and @abs(t.distance + 0.1) < 1e-6);
    const same = s.touch(.{ 0.2, -0.1, 0.3 }, -up, 1).?;
    try testing.expect(same.normal[1] == -1 and @abs(same.distance - 0.1) < 1e-6);
    // Lo que cuelga por fuera del borde no lo ha atravesado.
    const past = s.touch(.{ 1.1, -0.1, 0 }, up, 1).?;
    try testing.expect(past.distance > 0 and past.normal[0] > 0.5);
}

test "la rejilla de distancias no descarta nada que esté cerca, y sí lo que está lejos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Shape.init(arena.allocator(), &cube_points, &cube_triangles);
    const f = try Field.of(arena.allocator(), &s);
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    var spared: usize = 0;
    var clear: usize = 0;
    for (0..2000) |_| {
        var p: [3]F = undefined;
        for (0..3) |k| for (0..lanes) |i| {
            p[k][i] = r.float(f32) * 2.6 - 1.3;
        };
        const reach = r.float(f32) * 0.3;
        const near: [lanes]bool = f.near(&p, reach);
        for (near, 0..) |yes, i| {
            const q: V = .{ p[0][i], p[1][i], p[2][i] };
            if (s.touch(q, q, reach) != null) try testing.expect(yes) else clear += 1;
            spared += @intFromBool(!yes);
        }
    }
    try testing.expect(spared > clear / 3);
}
