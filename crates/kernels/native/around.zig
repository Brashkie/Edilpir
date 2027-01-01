//! Cuánto rodea una superficie a un punto: 1 dentro, 0 fuera, y algo entre medias cerca de
//! un agujero. Así se sabe qué es el interior aunque la malla no esté cerrada.
//!
//! Es la suma de los ángulos con que se ve cada triángulo. Lo que queda lejos se suma de una
//! vez, como si fuera una sola cara (Barill y otros, 2018).

const std = @import("std");
const m = @import("math.zig");
const Shape = @import("collide.zig").Shape;
const V = m.V;
const splat = m.splat;
const dot = m.dot;

/// A partir de cuántas veces su tamaño se ve un grupo como una sola cara.
const far_enough = 2.2;

/// Un grupo de triángulos visto de lejos.
const Group = struct { center: V, area: V, reach: f32 };

pub const Around = struct {
    shape: *const Shape,
    /// Uno por nodo de la malla.
    groups: []Group,

    pub fn of(a: std.mem.Allocator, s: *const Shape) std.mem.Allocator.Error!Around {
        const groups = try a.alloc(Group, s.nodes.len);
        const sizes = try a.alloc(f32, s.nodes.len);
        defer a.free(sizes);
        var i = groups.len;
        while (i > 0) {
            i -= 1;
            const n = &s.nodes[i];
            var area = m.zero;
            var center = m.zero;
            var size: f32 = 0;
            if (n.count == 0) {
                for ([2]usize{ i + 1, n.next }) |k| {
                    area += groups[k].area;
                    center += groups[k].center * splat(sizes[k]);
                    size += sizes[k];
                }
            } else for (s.order[n.next..][0..n.count]) |o| {
                const t = s.triangles[o];
                const p = s.points[t[0]];
                const own = m.cross(s.points[t[1]] - p, s.points[t[2]] - p) * splat(0.5);
                const weight = m.length(own);
                area += own;
                center += (p + s.points[t[1]] + s.points[t[2]]) * splat(weight / 3);
                size += weight;
            }
            const middle = if (size > 0) center / splat(size) else (n.low + n.high) * splat(0.5);
            // Lo más lejos que puede estar algo suyo.
            const corner = @max(n.high - middle, middle - n.low);
            groups[i] = .{ .center = middle, .area = area, .reach = m.length(corner) };
            sizes[i] = size;
        }
        return .{ .shape = s, .groups = groups };
    }

    pub fn at(w: *const Around, q: V) f32 {
        const s = w.shape;
        if (s.nodes.len == 0) return 0;
        var sum: f32 = 0;
        var stack: [64]u32 = undefined;
        stack[0] = 0;
        var size: usize = 1;
        while (size > 0) {
            size -= 1;
            const i = stack[size];
            const g = &w.groups[i];
            const d = g.center - q;
            const d2 = dot(d, d);
            if (d2 > g.reach * g.reach * far_enough * far_enough) {
                sum += dot(g.area, d) / (d2 * @sqrt(d2));
                continue;
            }
            const n = &s.nodes[i];
            if (n.count == 0) {
                stack[size] = i + 1;
                stack[size + 1] = n.next;
                size += 2;
                continue;
            }
            for (s.order[n.next..][0..n.count]) |o| {
                const t = s.triangles[o];
                sum += angle(s.points[t[0]] - q, s.points[t[1]] - q, s.points[t[2]] - q);
            }
        }
        return sum / (4 * std.math.pi);
    }

    /// El ángulo sólido de un triángulo visto desde el origen (Van Oosterom y Strackee, 1983).
    fn angle(a: V, b: V, c: V) f32 {
        const x = m.length(a);
        const y = m.length(b);
        const z = m.length(c);
        const top = dot(a, m.cross(b, c));
        const under = x * y * z + dot(a, b) * z + dot(b, c) * x + dot(c, a) * y;
        return 2 * std.math.atan2(top, under);
    }
};

const testing = std.testing;
const collide = @import("collide.zig");

test "dentro de un cubo es 1, fuera 0, y sin una cara queda entre medias en el hueco" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = try Shape.init(a, &collide.cube_points, &collide.cube_triangles);
    const w: Around = try .of(a, &whole);
    var random = std.Random.DefaultPrng.init(1);
    const r = random.random();
    for (0..2000) |_| {
        const p = (V{ r.float(f32), r.float(f32), r.float(f32) } - splat(0.5)) * splat(5);
        const inside = @reduce(.Max, @abs(p)) < 1;
        if (@abs(@reduce(.Max, @abs(p)) - 1) < 0.01) continue;
        try testing.expectApproxEqAbs(@as(f32, if (inside) 1 else 0), w.at(p), 0.03);
    }
    // Sin la cara de Z = 1.
    var open: [10][3]u32 = undefined;
    @memcpy(open[0..2], collide.cube_triangles[0..2]);
    @memcpy(open[2..], collide.cube_triangles[4..]);
    const cut = try Shape.init(a, &collide.cube_points, &open);
    const o: Around = try .of(a, &cut);
    try testing.expectApproxEqAbs(0.5, o.at(.{ 0, 0, 1 }), 0.02);
    try testing.expect(o.at(.{ 0, 0, -0.5 }) > 0.9 and o.at(.{ 0, 0, 1.8 }) < 0.3);
}
