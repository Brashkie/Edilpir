//! Contorno de un objeto dibujado con líneas: sus esquinas vivas, sus bordes abiertos y
//! lo que lo separa del fondo. Así se ven las piezas que cortan a otras sin taparlas.

const std = @import("std");
const m = @import("math.zig");
const interface = @import("ui.zig");
const Camera = @import("view.zig").Camera;
const V = m.V;
const P = m.P;
const F2 = [2]f32;
const Allocator = std.mem.Allocator;

/// Con más triángulos se dibuja solo la caja.
const limit = 100_000;
/// Coseno del ángulo entre dos caras a partir del que la arista es una esquina.
const sharp = 0.87;

const Edge = struct {
    ends: [2]P,
    /// Normales de los dos lados.
    sides: [2]P,
    always: bool,
};

const Outline = struct {
    edges: []Edge,

    const Side = struct {
        key: u64,
        triangle: u32,

        fn before(_: void, a: Side, b: Side) bool {
            return a.key < b.key;
        }
    };

    fn build(a: Allocator, positions: []const P, triangles: []const [3]u32) ![]Edge {
        if (triangles.len > limit) return box(a, positions);
        const normals = try a.alloc(P, triangles.len);
        defer a.free(normals);
        const sides = try a.alloc(Side, triangles.len * 3);
        defer a.free(sides);
        for (triangles, normals, 0..) |t, *n, i| {
            const o: V = positions[t[0]];
            n.* = m.normalize(m.cross(@as(V, positions[t[1]]) - o, @as(V, positions[t[2]]) - o));
            for (0..3) |k| {
                const x = t[k];
                const y = t[(k + 1) % 3];
                sides[i * 3 + k] = .{ .key = @as(u64, @min(x, y)) << 32 | @max(x, y), .triangle = @intCast(i) };
            }
        }
        std.mem.sortUnstable(Side, sides, {}, Side.before);
        var out: std.ArrayListUnmanaged(Edge) = .{};
        errdefer out.deinit(a);
        var i: usize = 0;
        while (i < sides.len) {
            var end = i + 1;
            while (end < sides.len and sides[end].key == sides[i].key) end += 1;
            defer i = end;
            const one = normals[sides[i].triangle];
            const two = normals[sides[end - 1].triangle];
            const turn = m.dot(one, two);
            // Dentro de una cara plana no hay arista.
            if (end - i == 2 and turn > 0.99999) continue;
            const key = sides[i].key;
            try out.append(a, .{
                .ends = .{ positions[@intCast(key >> 32)], positions[@as(u32, @truncate(key))] },
                .sides = .{ one, two },
                .always = end - i != 2 or turn < sharp,
            });
        }
        return out.toOwnedSlice(a);
    }

    fn box(a: Allocator, positions: []const P) ![]Edge {
        var low: V = @splat(std.math.inf(f32));
        var high: V = @splat(-std.math.inf(f32));
        for (positions) |p| {
            low = @min(low, @as(V, p));
            high = @max(high, @as(V, p));
        }
        const out = try a.alloc(Edge, 12);
        var n: usize = 0;
        for (0..8) |corner| for (0..3) |axis| {
            const other = corner | @as(usize, 1) << @intCast(axis);
            if (other == corner) continue;
            for (&out[n].ends, [2]usize{ corner, other }) |*p, c| for (0..3) |k| {
                p[k] = if (c >> @intCast(k) & 1 == 1) high[k] else low[k];
            };
            out[n].sides = @splat(.{ 0, 0, 0 });
            out[n].always = true;
            n += 1;
        };
        return out;
    }
};

const heap = std.heap.page_allocator;

/// Nulo si no hay memoria. Los índices deben ser válidos.
export fn edilpir_outline_open(positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize) ?*Outline {
    const o = heap.create(Outline) catch return null;
    o.edges = Outline.build(std.heap.smp_allocator, positions[0..count], triangles[0..triangle_count]) catch {
        heap.destroy(o);
        return null;
    };
    return o;
}

export fn edilpir_outline_close(o: *Outline) void {
    std.heap.smp_allocator.free(o.edges);
    heap.destroy(o);
}

/// Recorre las líneas que se ven desde una cámara.
const Lines = struct {
    edges: []const Edge,
    camera: *const Camera,
    to_world: *const m.Affine,
    eye: V,
    /// Aplastado no tiene lados.
    flat: bool,
    corner: F2,
    size: F2,

    fn init(o: *const Outline, area: *const interface.Rect, camera: *const Camera, to_world: *const m.Affine) Lines {
        var to_local: m.Affine = undefined;
        const flat = !m.inverse(to_world, &to_local);
        return .{
            .edges = o.edges,
            .camera = camera,
            .to_world = to_world,
            .eye = if (flat) @splat(0) else m.point(&to_local, camera.eye),
            .flat = flat,
            .corner = .{ @floatFromInt(area.x), @floatFromInt(area.y) },
            .size = .{ @floatFromInt(area.w), @floatFromInt(area.h) },
        };
    }

    fn next(l: *Lines) ?[2]F2 {
        while (l.edges.len > 0) {
            const e = &l.edges[0];
            l.edges = l.edges[1..];
            const away = l.eye - @as(V, e.ends[0]);
            if (!e.always and !l.flat and (m.dot(away, e.sides[0]) > 0) == (m.dot(away, e.sides[1]) > 0)) continue;
            var ends: [2]F2 = undefined;
            for (&ends, e.ends) |*at, p| {
                const seen = l.camera.project(m.point(l.to_world, p), l.size) orelse break;
                at.* = .{ seen[0] + l.corner[0], seen[1] + l.corner[1] };
            } else return ends;
        }
        return null;
    }
};

export fn edilpir_outline_draw(u: *interface.Ui, o: *const Outline, area: *const interface.Rect, camera: *const Camera, to_world: *const m.Affine, color: u32) void {
    const clip = area.cut(u.canvas.clip);
    if (clip.w <= 0 or clip.h <= 0) return;
    var lines = Lines.init(o, area, camera, to_world);
    while (lines.next()) |l| u.canvas.line(clip, l[0], l[1], color);
}

/// Píxeles del ratón a la línea más cercana.
export fn edilpir_outline_near(o: *const Outline, area: *const interface.Rect, camera: *const Camera, to_world: *const m.Affine, mouse: *const [2]i32) f32 {
    const at = F2{ @floatFromInt(mouse[0]), @floatFromInt(mouse[1]) };
    var lines = Lines.init(o, area, camera, to_world);
    var best = std.math.inf(f32);
    while (lines.next()) |l| best = @min(best, interface.segment(at, l[0], l[1]));
    return best;
}

test "un cubo tiene doce aristas, esté abierto o cerrado" {
    const a = std.testing.allocator;
    var points: [8]P = undefined;
    for (&points, 0..) |*p, i| p.* = .{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) };
    const faces = [12][3]u32{
        .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 }, .{ 0, 1, 5 }, .{ 0, 5, 4 },
        .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 },
    };
    const cube = try Outline.build(a, &points, &faces);
    defer a.free(cube);
    try std.testing.expectEqual(12, cube.len);
    for (cube) |e| try std.testing.expect(e.always);
    // Abierto por un lado, el borde también cuenta.
    const open = try Outline.build(a, &points, faces[2..]);
    defer a.free(open);
    try std.testing.expectEqual(12, open.len);
    const around = try Outline.box(a, &points);
    defer a.free(around);
    for (around) |e| try std.testing.expectApproxEqAbs(1, m.length(@as(V, e.ends[0]) - @as(V, e.ends[1])), 1e-6);
}
