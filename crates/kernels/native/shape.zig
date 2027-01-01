//! Deformaciones que mueven los puntos de una malla sin tocar sus caras: torcer, afinar,
//! doblar y levantar relieve con ruido.

const std = @import("std");
const tasks = @import("tasks.zig");
const m = @import("math.zig");

const P = m.P;
const V = m.V;
const lanes = 8;
const F = @Vector(lanes, f32);
const I = @Vector(lanes, i32);
const U = @Vector(lanes, u32);

fn wide(x: f32) F {
    return @splat(x);
}

/// Puntos por trozo al repartir entre los hilos.
const grain = 1 << 13;

/// Tuerce y afina a lo largo de un eje. En medio todo se queda como está.
pub fn twist(points: []P, axis: usize, low: f32, high: f32, turn: f32, taper: f32) void {
    const Context = struct { points: []P, axis: usize, low: f32, scale: f32, turn: f32, taper: f32 };
    const context: Context = .{ .points = points, .axis = axis, .low = low, .scale = 1 / (high - low), .turn = turn, .taper = taper };
    tasks.split(tasks.Pool.shared(), points.len, grain, context, struct {
        fn part(o: Context, _: usize, from: usize, to: usize) void {
            const u = (o.axis + 1) % 3;
            const v = (o.axis + 2) % 3;
            for (o.points[from..to]) |*p| {
                const at = (p[o.axis] - o.low) * o.scale - 0.5;
                const size = 1 - o.taper * at * 2;
                const c = @cos(o.turn * at) * size;
                const s = @sin(o.turn * at) * size;
                const x = p[u];
                p[u] = x * c - p[v] * s;
                p[v] = x * s + p[v] * c;
            }
        }
    }.part);
}

/// Dobla en arco lo que va de `low` a `high` por un eje: `angle` es el que forman los dos
/// extremos, y `lean`, hacia qué lado. La línea que pasa por el centro del objeto conserva
/// su largo.
pub fn bend(points: []P, axis: usize, low: f32, high: f32, angle: f32, lean: f32) void {
    const Context = struct { points: []P, axis: usize, middle: f32, curve: f32, side: [2]f32 };
    const context: Context = .{
        .points = points,
        .axis = axis,
        .middle = (low + high) * 0.5,
        .curve = angle / (high - low),
        .side = .{ @cos(lean), @sin(lean) },
    };
    tasks.split(tasks.Pool.shared(), points.len, grain, context, struct {
        fn part(o: Context, _: usize, from: usize, to: usize) void {
            const u = (o.axis + 1) % 3;
            const v = (o.axis + 2) % 3;
            for (o.points[from..to]) |*p| {
                const along = p[o.axis] - o.middle;
                const near = p[u] * o.side[0] + p[v] * o.side[1];
                const half = o.curve * along * 0.5;
                const s = @sin(half);
                const c = @cos(half);
                // Seno de la mitad entre la mitad: así vale también para un arco casi recto,
                // cuyo centro está lejísimos.
                const share = if (@abs(half) < 1e-4) 1 else s / half;
                const moved = near * (1 - 2 * s * s) + along * share * s;
                p[o.axis] = o.middle + along * share * c - near * 2 * s * c;
                p[u] += (moved - near) * o.side[0];
                p[v] += (moved - near) * o.side[1];
            }
        }
    }.part);
}

/// Mueve cada punto por su normal lo que diga el ruido: `height` es lo más que puede
/// moverse y `size`, lo que miden los bultos grandes.
pub fn bumps(points: []P, normals: []const P, height: f32, size: f32) void {
    const Context = struct { points: []P, normals: []const P, height: f32, scale: f32 };
    const context: Context = .{ .points = points, .normals = normals, .height = height, .scale = 1 / size };
    tasks.split(tasks.Pool.shared(), points.len, grain, context, struct {
        fn part(o: Context, _: usize, from: usize, to: usize) void {
            var i = from;
            while (i < to) : (i += lanes) {
                const n = @min(lanes, to - i);
                var at: [3][lanes]f32 = @splat(@splat(0));
                for (o.points[i..][0..n], 0..) |p, k| for (0..3) |a| {
                    at[a][k] = p[a] * o.scale;
                };
                const rise: [lanes]f32 = layered(.{ at[0], at[1], at[2] });
                for (o.points[i..][0..n], o.normals[i..][0..n], rise[0..n]) |*p, way, r| {
                    p.* = @as(V, p.*) + @as(V, way) * m.splat(r * o.height);
                }
            }
        }
    }.part);
}

/// Cinco capas de ruido, cada una de bultos la mitad de anchos y de altos. De -1 a 1.
fn layered(start: [3]F) F {
    var at = start;
    var sum = wide(0);
    var weight: f32 = 0.5;
    for (0..5) |_| {
        sum += noise(at) * wide(weight);
        weight *= 0.5;
        // Con un salto que no es entero, los ceros de una capa no caen sobre los de otra.
        for (&at, [3]f32{ 0.37, 0.71, 0.13 }) |*x, jump| x.* = x.* * wide(2) + wide(jump);
    }
    return @min(@max(sum * wide(1.6), wide(-1)), wide(1));
}

/// Ruido de gradientes (Perlin, 2002) en ocho puntos a la vez.
pub fn noise(at: [3]F) F {
    var cell: [3]U = undefined;
    var part: [3]F = undefined;
    var ease: [3]F = undefined;
    for (at, &cell, &part, &ease) |x, *c, *p, *e| {
        // Más lejos no hay decimales, y no cabrían en un entero.
        const kept = @min(@max(x, wide(-8e6)), wide(8e6));
        const cut: I = @intFromFloat(kept);
        const whole: F = @floatFromInt(cut);
        const under = kept < whole;
        const floor = @select(f32, under, whole - wide(1), whole);
        c.* = @bitCast(@select(i32, under, cut - @as(I, @splat(1)), cut));
        p.* = kept - floor;
        e.* = p.* * p.* * p.* * (p.* * (p.* * wide(6) - wide(15)) + wide(10));
    }
    var value: [8]F = undefined;
    for (&value, 0..) |*out, corner| {
        const step = [3]u32{ @intCast(corner & 1), @intCast(corner >> 1 & 1), @intCast(corner >> 2) };
        var hash: U = @splat(0x9e3779b9);
        var d: [3]F = undefined;
        for (0..3) |a| {
            hash = (hash ^ (cell[a] +% @as(U, @splat(step[a])))) *% @as(U, @splat(0x85ebca6b));
            hash ^= hash >> @splat(15);
            d[a] = part[a] - wide(@floatFromInt(step[a]));
        }
        hash *%= @splat(0xc2b2ae35);
        hash ^= hash >> @splat(16);
        out.* = slope(hash, d);
    }
    for (0..3) |a| {
        const half = @as(usize, 4) >> @intCast(a);
        for (0..half) |i| value[i] = value[2 * i] + (value[2 * i + 1] - value[2 * i]) * ease[a];
    }
    return value[0];
}

/// Producto con una de las doce direcciones hacia las aristas de un cubo.
fn slope(hash: U, d: [3]F) F {
    const low = hash & @as(U, @splat(15));
    const four: U = @splat(4);
    const twelve = low == @as(U, @splat(12));
    const fourteen = low == @as(U, @splat(14));
    const u = @select(f32, low < @as(U, @splat(8)), d[0], d[1]);
    const other = @select(f32, twelve, d[0], @select(f32, fourteen, d[0], d[2]));
    const v = @select(f32, low < four, d[1], other);
    const zero: U = @splat(0);
    const a = @select(f32, low & @as(U, @splat(1)) == zero, u, -u);
    const b = @select(f32, low & @as(U, @splat(2)) == zero, v, -v);
    return a + b;
}

// ------------------------------------------------------------------- pruebas

test "el ruido es continuo, no se sale y no se repite" {
    var last = layered(.{ wide(-3), wide(0.3), wide(0.7) });
    var high: f32 = -1;
    var low: f32 = 1;
    for (1..6000) |i| {
        const x = -3 + @as(f32, @floatFromInt(i)) * 0.001;
        const now = layered(.{ wide(x), wide(0.3), wide(0.7) });
        try std.testing.expect(@abs(now[0] - last[0]) < 0.02);
        high = @max(high, now[0]);
        low = @min(low, now[0]);
        last = now;
    }
    try std.testing.expect(high > 0.2 and low < -0.2);
    const far = layered(.{ wide(std.math.inf(f32)), wide(-1e30), wide(1e9) });
    try std.testing.expect(@abs(far[0]) <= 1);
}

test "doblar conserva el largo del centro y junta los extremos de una vuelta" {
    const n = 101;
    var line: [n]P = undefined;
    for (&line, 0..) |*p, i| p.* = .{ 0, @as(f32, @floatFromInt(i)) * 0.04 - 2, 0 };
    for ([_]f32{ 1e-6, 0.5, -2, 2 * std.math.pi }) |angle| {
        var points = line;
        bend(&points, 1, -2, 2, angle, 0.7);
        var sum: f32 = 0;
        for (points[1..], points[0 .. n - 1]) |a, b| sum += m.length(@as(V, a) - @as(V, b));
        try std.testing.expectApproxEqAbs(4, sum, 2e-3);
        if (angle > 6) try std.testing.expect(m.length(@as(V, points[0]) - @as(V, points[n - 1])) < 1e-4);
    }
}
