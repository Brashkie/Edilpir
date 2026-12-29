//! Distancia a una malla, calculada una vez en los nudos de una reja. Después, saber lo
//! lejos que se está de un objeto cuesta lo mismo tenga los triángulos que tenga.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const Shape = @import("collide.zig").Shape;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;

/// Celdas en el lado más largo.
const most = 64;
/// Celdas en el lado de un bloque. Los que están lejos de la superficie se rellenan solo
/// con sus esquinas.
const coarse = 4;
/// Lo que sobresale la reja por cada lado, en partes del más largo.
const margin = 0.12;

/// Debe coincidir con `Grid` en `src/swarm.rs`.
pub const Grid = extern struct {
    /// Nudos en cada eje; ninguno si no hay nada con lo que chocar.
    size: [3]u32 = .{ 0, 0, 0 },
    low: P = .{ 0, 0, 0 },
    cell: f32 = 1,

    fn nodes(g: *const Grid) usize {
        return @as(usize, g.size[0]) * g.size[1] * g.size[2];
    }
};

/// La reja que le toca a una malla.
pub export fn edilpir_grid_fit(positions: [*]const P, count: usize, out: *Grid) usize {
    out.* = .{};
    if (count == 0) return 0;
    var low = splat(std.math.inf(f32));
    var high = -low;
    for (positions[0..count]) |p| {
        low = @min(low, @as(V, p));
        high = @max(high, @as(V, p));
    }
    const long = @reduce(.Max, high - low);
    if (!(long > 1e-12 and long < 1e12) or !m.finite(low)) return 0;
    out.cell = long * (1 + 2 * margin) / most;
    for (&out.size, @as(P, high - low)) |*n, side| {
        n.* = @as(u32, @intFromFloat(@ceil((side + 2 * margin * long) / (out.cell * coarse) - 1e-3))) * coarse + 1;
    }
    // Lo que sobra de redondear, a los dos lados.
    const whole: V = @floatFromInt(@as(@Vector(3, u32), out.size) - @as(@Vector(3, u32), @splat(1)));
    out.low = (low + high) * splat(0.5) - whole * splat(out.cell * 0.5);
    return out.nodes();
}

const Bake = struct {
    grid: Grid,
    shape: *const Shape,
    out: [*]f32,

    fn index(b: *const Bake, at: [3]usize) usize {
        return at[0] + b.grid.size[0] * (at[1] + b.grid.size[1] * at[2]);
    }

    /// La exacta. No está más lejos que `reach`.
    fn exact(b: *const Bake, at: [3]usize, reach: f32) f32 {
        const p = @as(V, b.grid.low) + V{ @floatFromInt(at[0]), @floatFromInt(at[1]), @floatFromInt(at[2]) } * splat(b.grid.cell);
        const far = std.math.inf(f32);
        const t = b.shape.touch(p, p, reach) orelse b.shape.touch(p, p, far) orelse return far;
        // Una malla abierta no tiene dentro: se da el lado de la cara.
        if (!b.shape.closed and dot(p - t.at, b.shape.faceNormal(t.triangle)) < 0) return -t.distance;
        return t.distance;
    }

    /// Las esquinas de los bloques, por filas.
    fn corners(b: *const Bake, _: usize, from: usize, to: usize) void {
        const wide = b.grid.size[1] / coarse + 1;
        for (from..to) |row| {
            // De un nudo al siguiente no puede cambiar más que lo que hay entre ellos.
            var reach = std.math.inf(f32);
            var x: usize = 0;
            while (x < b.grid.size[0]) : (x += coarse) {
                const at = [3]usize{ x, row % wide * coarse, row / wide * coarse };
                const d = b.exact(at, reach);
                b.out[b.index(at)] = d;
                reach = (@abs(d) + b.grid.cell * coarse) * 1.001;
            }
        }
    }

    fn blocks(b: *const Bake, _: usize, from: usize, to: usize) void {
        const nx = b.grid.size[0] / coarse;
        const ny = b.grid.size[1] / coarse;
        for (from..to) |i| b.block(.{ i % nx, i / nx % ny, i / nx / ny });
    }

    fn block(b: *const Bake, which: [3]usize) void {
        const cell = b.grid.cell;
        var known: [8]f32 = undefined;
        for (&known, 0..) |*d, k| {
            d.* = b.out[b.index(.{ (which[0] + (k & 1)) * coarse, (which[1] + (k >> 1 & 1)) * coarse, (which[2] + (k >> 2)) * coarse })];
        }
        const all: @Vector(8, f32) = known;
        const least = @reduce(.Min, @abs(all));
        const far = least > 6 * cell and (@reduce(.Min, all) > 0 or @reduce(.Max, all) < 0);
        // Lo más que se pasa de largo al repartirla por dentro: dos direcciones que se
        // curvan con el radio que hay hasta la superficie. Más cerca de lo que está no
        // importa; más lejos, sí.
        const slack = 2 * (coarse * cell) * (coarse * cell) / (8 * @max(least - 3.5 * cell, cell));
        var end = [3]usize{ coarse, coarse, coarse };
        // El último de cada eje se queda también con el borde.
        for (&end, which, b.grid.size) |*n, w, size| n.* += @intFromBool((w + 1) * coarse + 1 == size);
        for (0..end[2]) |z| for (0..end[1]) |y| for (0..end[0]) |x| {
            if (x % coarse == 0 and y % coarse == 0 and z % coarse == 0) continue;
            const at = [3]usize{ which[0] * coarse + x, which[1] * coarse + y, which[2] * coarse + z };
            const u = @as(V, .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) }) / splat(coarse);
            var sum: f32 = 0;
            var reach = std.math.inf(f32);
            for (known, 0..) |d, k| {
                const c: V = .{ @floatFromInt(k & 1), @floatFromInt(k >> 1 & 1), @floatFromInt(k >> 2) };
                const w = splat(1) - @abs(u - c);
                sum += d * w[0] * w[1] * w[2];
                reach = @min(reach, @abs(d) + m.length(u - c) * coarse * cell);
            }
            b.out[b.index(at)] = if (far) sum - std.math.sign(sum) * slack else b.exact(at, reach * 1.001);
        };
    }
};

/// Llena la reja de `edilpir_grid_fit`. Falso si no queda memoria.
pub export fn edilpir_grid_bake(positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize, grid: *const Grid, out: [*]f32) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const shape = Shape.init(arena.allocator(), positions[0..count], triangles[0..triangle_count]) catch return false;
    const bake: Bake = .{ .grid = grid.*, .shape = &shape, .out = out };
    const n = [3]usize{ grid.size[0] / coarse, grid.size[1] / coarse, grid.size[2] / coarse };
    tasks.split(tasks.Pool.shared(), (n[1] + 1) * (n[2] + 1), 4, &bake, Bake.corners);
    tasks.split(tasks.Pool.shared(), n[0] * n[1] * n[2], 16, &bake, Bake.blocks);
    return true;
}

pub const Sample = struct {
    /// Con signo; infinita donde no hay con qué chocar.
    away: f32,
    /// Seguro que no está más cerca que esto.
    least: f32,
    /// Hacia donde crece, sin medir 1.
    slope: V,
};

pub fn sample(g: *const Grid, values: [*]const f32, p: V) Sample {
    const nx: usize = g.size[0];
    const layer = nx * g.size[1];
    const last: V = @floatFromInt(@as(@Vector(3, u32), g.size) - @as(@Vector(3, u32), @splat(1)));
    const q = (p - @as(V, g.low)) / splat(g.cell);
    const inside = @min(@max(q, splat(0)), last);
    const base = @min(@floor(inside), last - splat(1));
    const f = inside - base;
    const at: @Vector(3, u32) = @intFromFloat(base);
    const i = at[0] + at[1] * nx + at[2] * layer;
    const C = @Vector(4, f32);
    // Por parejas en X: (y, z), (y+1, z), (y, z+1), (y+1, z+1).
    const a: C = .{ values[i], values[i + nx], values[i + layer], values[i + layer + nx] };
    const b: C = .{ values[i + 1], values[i + nx + 1], values[i + layer + 1], values[i + layer + nx + 1] };
    const low = @min(@reduce(.Min, a), @reduce(.Min, b));
    const high = @max(@reduce(.Max, a), @reduce(.Max, b));
    const past = m.length(q - inside) * g.cell;
    // Entre dos esquinas la distancia no puede cambiar más que lo que las separa: si cambia
    // más es que solo se pasa de un lado a otro de una malla abierta, más allá de su borde.
    if (!(high - low <= g.cell * 1.8)) {
        const near = @min(@reduce(.Min, @abs(a)), @reduce(.Min, @abs(b)));
        return .{ .away = std.math.inf(f32), .least = @max(near - g.cell * 1.8, past), .slope = m.zero };
    }
    const x = a + (b - a) * @as(C, @splat(f[0]));
    const y0 = x[0] + (x[1] - x[0]) * f[1];
    const y1 = x[2] + (x[3] - x[2]) * f[1];
    const d = y0 + (y1 - y0) * f[2];
    const across = b - a;
    const slope: V = .{
        (across[0] * (1 - f[1]) + across[1] * f[1]) * (1 - f[2]) + (across[2] * (1 - f[1]) + across[3] * f[1]) * f[2],
        (x[1] - x[0]) * (1 - f[2]) + (x[3] - x[2]) * f[2],
        y1 - y0,
    };
    // Fuera de la reja, se cuenta también lo que falta para llegar a ella.
    const sign: f32 = if (d < 0) -1 else 1;
    return .{
        .away = d + sign * past,
        .least = @max(@abs(d) - past - g.cell * 0.2, past),
        .slope = if (past > 0) m.normalize(slope) + m.normalize(q - inside) * splat(sign * past / (@abs(d) + past)) else slope,
    };
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;
const collide = @import("collide.zig");

test "la reja da la distancia a un cubo, con su lado" {
    var g: Grid = undefined;
    const n = edilpir_grid_fit(&collide.cube_points, 8, &g);
    try testing.expect(n > 0 and n <= (most + 5) * (most + 5) * (most + 5));
    const values = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(values);
    try testing.expect(edilpir_grid_bake(&collide.cube_points, 8, &collide.cube_triangles, 12, &g, values.ptr));
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..5000) |_| {
        const p: V = .{ r.float(f32) * 6 - 3, r.float(f32) * 6 - 3, r.float(f32) * 6 - 3 };
        const d = @abs(p) - splat(1);
        const wanted = m.length(@max(d, splat(0))) + @min(@reduce(.Max, d), 0);
        const s = sample(&g, values.ptr, p);
        try testing.expect(s.least <= @abs(wanted) + 1e-4);
        // Cerca de la superficie es casi exacta.
        if (@reduce(.Max, @abs(p)) < 1.2 and @abs(wanted) < g.cell * 4) try testing.expectApproxEqAbs(wanted, s.away, g.cell * 0.5);
    }
    // Junto a una cara lo es del todo.
    const s = sample(&g, values.ptr, .{ 0.3, 1.013, -0.2 });
    try testing.expectApproxEqAbs(0.013, s.away, 1e-5);
    try testing.expect(m.length(m.normalize(s.slope) - V{ 0, 1, 0 }) < 1e-4);
}

test "una hoja tiene dos lados y nada más allá de su borde" {
    const points = [_]P{ .{ -1, 0, -1 }, .{ 1, 0, -1 }, .{ 1, 0, 1 }, .{ -1, 0, 1 } };
    const faces = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };
    var g: Grid = undefined;
    const values = try testing.allocator.alloc(f32, edilpir_grid_fit(&points, 4, &g));
    defer testing.allocator.free(values);
    try testing.expect(edilpir_grid_bake(&points, 4, &faces, 2, &g, values.ptr));
    try testing.expectApproxEqAbs(0.01, sample(&g, values.ptr, .{ 0.2, 0.01, 0.4 }).away, 1e-5);
    try testing.expectApproxEqAbs(-0.01, sample(&g, values.ptr, .{ 0.2, -0.01, 0.4 }).away, 1e-5);
    try testing.expect(@abs(sample(&g, values.ptr, .{ 1.15, 0.001, 0 }).away) > 0.1);
    // Lo que no tiene tamaño no tiene reja.
    try testing.expectEqual(0, edilpir_grid_fit(&.{ .{ 1, 1, 1 }, .{ 1, 1, 1 } }, 2, &g));
}
