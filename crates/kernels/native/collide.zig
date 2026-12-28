//! Punto más cercano de una malla de triángulos, y de qué lado se está.

const std = @import("std");
const m = @import("math.zig");
const V = m.V;
const P = m.P;
const dot = m.dot;
const cross = m.cross;
const splat = m.splat;
const Allocator = std.mem.Allocator;

const none = std.math.maxInt(u32);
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
const Place = struct { parts: V, feature: enum { face, edge, corner }, slot: usize = 0 };

fn project(p: V, a: V, b: V, c: V) Place {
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
        const place = found orelse return null;
        const at = s.blend(which, place.parts);
        const distance = @sqrt(best);
        const d = p - at;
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
