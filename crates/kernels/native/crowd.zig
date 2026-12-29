//! Dónde está, cómo gira, cuánto mide y de qué color es cada copia de un objeto. Cada una
//! se calcula sin saber de las demás, y cualquier fotograma, sin los anteriores.

const std = @import("std");
const m = @import("math.zig");
const strands = @import("strands.zig");
const clones = @import("clones.zig");
const Clones = clones.Clones;
const Dice = strands.Dice;
const V = m.V;
const P = m.P;
const splat = m.splat;
const tau = std.math.tau;

/// Lo que tarda en aparecer cada una, en segundos.
const entry = 0.6;

export fn edilpir_clones_clean(c: *Clones) void {
    c.* = c.clean();
}

export fn edilpir_clones_total(c: *const Clones) u32 {
    return c.clean().total();
}

/// Lo que hay alrededor. Debe coincidir con `Stage` en `src/clones.rs`.
const Stage = extern struct {
    /// Posición, giro y escala del original.
    body: [9]f32,
    now: f32,
    fps: f32,
    /// Dónde está el campo, si hay.
    has_field: bool,
    field: P,
    /// Malla sobre la que se reparten, y su sitio. A lo largo de una curva, por cada copia
    /// dónde está y hacia dónde sigue, ya en el mundo.
    points: [*]const P,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    ground: m.Affine,
};

fn order(goal: f32, x: f32) std.math.Order {
    return std.math.order(goal, x);
}

const Copy = extern struct { place: [9]f32, color: P };

fn curve(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

/// De 0 a 1, pasándose un poco antes de parar.
fn pop(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1) - 1;
    return 1 + t * t * (2.4 * t + 1.4);
}

fn turned(angles: P) m.Affine {
    var out: m.Affine = undefined;
    m.rotation(&angles, &out);
    return out;
}

/// Primero `b` y luego `a`, solo los giros.
fn joined(a: *const m.Affine, b: *const m.Affine) m.Affine {
    var out = a.*;
    for (out[0..3], b[0..3]) |*o, axis| o.* = m.vector(a, axis);
    return out;
}

const Crowd = struct {
    c: Clones,
    s: *const Stage,
    /// Área acumulada de los triángulos.
    sums: []const f32,
    whole: u32,

    /// Sitio en los ejes del original, y su giro.
    fn spot(w: *const Crowd, i: u32) struct { V, m.Affine } {
        const c = &w.c;
        const f = struct {
            fn f(x: u32) f32 {
                return @floatFromInt(x);
            }
        }.f;
        var out = turned(.{ 0, 0, 0 });
        switch (@as(clones.Way, @enumFromInt(c.way))) {
            .grid => {
                const x, const y, const z = .{ i % c.counts[0], i / c.counts[0] / c.counts[2], i / c.counts[0] % c.counts[2] };
                // Centradas a lo ancho y a lo hondo; a lo alto, desde el original.
                const at: V = .{ f(x) - f(c.counts[0] - 1) / 2, f(y), f(z) - f(c.counts[2] - 1) / 2 };
                return .{ at * @as(V, c.gap), out };
            },
            .ring => {
                const a = tau * f(i % c.counts[0]) / f(c.counts[0]);
                m.rotation(&.{ 0, a, 0 }, &out);
                return .{ .{ @sin(a) * c.radius, f(i / c.counts[0]) * c.gap[1], @cos(a) * c.radius }, out };
            },
            .spiral => {
                const u = w.part(i);
                const a = tau * c.laps * u;
                m.rotation(&.{ 0, a, 0 }, &out);
                return .{ .{ @sin(a) * c.radius, u * c.gap[1], @cos(a) * c.radius }, out };
            },
            .surface => {
                var dice: Dice = .{ .seed = strands.scramble(i, c.seed ^ 0x51A7) };
                // Una por cada trozo igual de superficie, y al azar dentro de él.
                const goal = (f(i) + dice.next()) / f(w.whole) * w.sums[w.sums.len - 1];
                const t = @min(std.sort.lowerBound(f32, w.sums, goal, order), w.sums.len - 1);
                const corners = w.s.triangles[t];
                const a: V, const b: V, const d: V = .{ w.s.points[corners[0]], w.s.points[corners[1]], w.s.points[corners[2]] };
                var p, var q = .{ dice.next(), dice.next() };
                if (p + q > 1) {
                    p, q = .{ 1 - p, 1 - q };
                }
                const g = &w.s.ground;
                const up = m.normalize(m.cross(m.vector(g, b - a), m.vector(g, d - a)));
                const at = m.point(g, a + (b - a) * splat(p) + (d - a) * splat(q));
                const aside = m.normalize(m.cross(up, if (@abs(up[1]) < 0.9) V{ 0, 1, 0 } else V{ 0, 0, -1 }));
                out = .{ aside, up, m.cross(aside, up), .{ 0, 0, 0 } };
                return .{ at + up * splat(c.gap[1]), out };
            },
            .along => {
                const way = m.normalize(w.s.points[i * 2 + 1]);
                const aside = m.normalize(m.cross(if (@abs(way[1]) < 0.999) V{ 0, 1, 0 } else V{ 0, 0, -1 }, way));
                const up = m.cross(way, aside);
                out = .{ aside, up, way, .{ 0, 0, 0 } };
                return .{ @as(V, w.s.points[i * 2]) + up * splat(c.gap[1]), out };
            },
        }
    }

    /// De 0 en la primera a 1 en la última.
    fn part(w: *const Crowd, i: u32) f32 {
        return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(@max(w.whole - 1, 1)));
    }

    fn copy(w: *const Crowd, i: u32) Copy {
        const c = &w.c;
        const s = w.s;
        const u = w.part(i);
        const onto = c.way >= @intFromEnum(clones.Way.surface);
        var at, var axes = w.spot(i);
        const own = turned(s.body[3..6].*);
        var size: f32 = 1 + (c.grow - 1) * u;

        // Lo que alcanza la onda se mide antes de desordenarlas.
        var local = at;
        if (onto) local -= @as(V, s.ground[3]);
        const far = @sqrt(local[0] * local[0] + local[2] * local[2]);
        const swing = @sin(tau * (far / c.long - s.now / s.fps * c.pace));

        var dice: Dice = .{ .seed = strands.scramble(i, c.seed) };
        const pick = dice.next();
        const lost: V = .{ dice.next() * 2 - 1, dice.next() * 2 - 1, dice.next() * 2 - 1 };
        const odd: V = .{ dice.next() * 2 - 1, dice.next() * 2 - 1, dice.next() * 2 - 1 };
        size *= 1 - c.vary * dice.next();
        size *= @max(1 + c.swell * swing, 0);
        const shift = lost * @as(V, c.shake) + V{ 0, c.wave * swing, 0 };
        if (onto) at += m.vector(&axes, shift) else at += shift;

        const step = turned(@as(V, c.turn) * splat(u) + odd * splat(c.spin));
        axes = joined(&axes, &step);
        if (onto) {
            axes = joined(&axes, &own);
        } else {
            at = m.vector(&own, at * @as(V, s.body[6..9].*)) + @as(V, s.body[0..3].*);
            axes = joined(&own, &axes);
        }

        if (c.from != c.to) {
            const born = c.from + (c.to - c.from) * u;
            size *= pop((s.now - born) / s.fps / entry);
        }
        var near: f32 = 0;
        if (s.has_field) {
            const away = at - @as(V, s.field);
            const gap = m.length(away);
            near = curve(1 - gap / c.reach);
            if (gap > 1e-6) at += away * splat(c.push * near / gap);
            size *= 1 + (c.size - 1) * near;
            axes = joined(&axes, &turned(.{ 0, c.twist * near, 0 }));
        }
        const mix = switch (@as(clones.Tint, @enumFromInt(c.tint))) {
            .own => 0,
            .steps => u,
            .random => pick,
            .field => near,
        };
        var out: Copy = undefined;
        out.place[0..3].* = at;
        var angles: P = undefined;
        m.euler(&axes, &angles);
        out.place[3..6].* = angles;
        out.place[6..9].* = @as(V, s.body[6..9].*) * splat(@max(size, 0));
        out.color = @as(V, c.start) + (@as(V, c.end) - @as(V, c.start)) * splat(mix);
        for (out.place) |v| if (!std.math.isFinite(v)) {
            out.place = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
            break;
        };
        return out;
    }
};

/// Escribe las copias en `out`, donde caben `edilpir_clones_total`. `sums` es sitio para un
/// número por triángulo. Devuelve cuántas hay.
export fn edilpir_clones_place(c: *const Clones, s: *const Stage, sums: [*]f32, out: [*]Copy) usize {
    var w: Crowd = .{ .c = c.clean(), .s = s, .sums = &.{}, .whole = 0 };
    w.whole = w.c.total();
    if (w.c.way == @intFromEnum(clones.Way.surface)) {
        var sum: f64 = 0;
        const g = &s.ground;
        for (s.triangles[0..s.triangle_count], sums) |t, *o| {
            const a: V, const b: V, const d: V = .{ s.points[t[0]], s.points[t[1]], s.points[t[2]] };
            const area = m.length(m.cross(m.vector(g, b - a), m.vector(g, d - a)));
            if (std.math.isFinite(area)) sum += area;
            o.* = @floatCast(sum);
        }
        if (!(sum > 0) or !std.math.isFinite(sum)) return 0;
        w.sums = sums[0..s.triangle_count];
    }
    for (0..w.whole, out) |i, *o| o.* = w.copy(@intCast(i));
    return w.whole;
}
