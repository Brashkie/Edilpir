//! Un paso de 64 partículas a la vez. En los procesadores con AVX2 lo hace `drift.S`, que
//! es lo más rápido de lo que se ha probado; en los demás, `step`, que da lo mismo.

const std = @import("std");
const builtin = @import("builtin");
const waves = @import("waves.zig");

/// Las que van juntas.
pub const lanes = 64;
const List = [lanes]f32;
const wide = 8;
const W = @Vector(wide, f32);
const Yes = @Vector(wide, bool);

/// `drift.S` lee estos campos en este orden.
pub const Drift = extern struct {
    at: [3]List align(32) = @splat(@splat(0)),
    speed: [3]List = @splat(@splat(0)),
    /// La mitad de lo que miden.
    half: List = @splat(0),
    /// En segundos: el momento, y lo que les queda por recorrer.
    time: List = @splat(0),
    left: List = @splat(0),
    /// Por eje, seno y coseno. Sin remolino se quedan en cero.
    waves: [3][2]List = @splat(@splat(@splat(0))),
    /// Lo que empuja siempre igual.
    push: [3]f32,
    swirl: f32,
    drag: f32,
    bounce: f32,
    step: f32,
    /// Todos los bits si hay suelo; si no, cero.
    floor: u32,
};

/// Lo que cada segundo cambia de sitio el remolino, en vueltas.
const rates = [3]f32{ 0.7 * turn, 0.4 * turn, -0.5 * turn };
/// Vueltas que da en un metro.
const often = 1.3 * turn;
const turn = 1.0 / std.math.tau;

/// Constantes, repetidas para cargarlas de una vez.
const Table = extern struct { rows: [15][wide]f32 align(32) };
const table: Table = .{ .rows = rows: {
    var out: [15][wide]f32 = undefined;
    for ([1]f32{often} ++ waves.sine ++ waves.cosine ++ [1]f32{1} ++ rates ++ [2]f32{ -stop, slow }, &out) |x, *row| row.* = @splat(x);
    break :rows out;
} };

/// Más despacio que esto no rebota, y lo que conserva de lado al tocar.
pub const stop = 0.3;
pub const slow = 0.8;

const assembly = struct {
    extern fn edilpir_drift_ready() u32;
    extern fn edilpir_drift(d: *Drift, t: *const Table) void;
    var known = std.atomic.Value(u32).init(2);

    fn ready() bool {
        if (known.load(.monotonic) == 2) known.store(edilpir_drift_ready(), .monotonic);
        return known.load(.monotonic) == 1;
    }
};

/// Si el procesador tiene AVX2.
pub const ready = assembly.ready;

/// Avanza cada una `step`, o lo que le quede.
pub fn advance(d: *Drift) void {
    if (builtin.cpu.arch == .x86_64 and assembly.ready()) return assembly.edilpir_drift(d, &table);
    step(d);
}

inline fn all(x: f32) W {
    return @splat(x);
}

inline fn both(a: Yes, b: Yes) Yes {
    return @select(bool, a, b, @as(Yes, @splat(false)));
}

/// El entero más cercano, sumando y restando un número tan grande que no le caben
/// decimales. Los que ya son así de grandes son enteros.
inline fn whole(x: W) W {
    const big = all(12582912);
    return @select(f32, @abs(x) < all(4194304), (x + big) - big, x);
}

/// Seno y coseno de `x` vueltas.
inline fn wave(x: W) [2]W {
    const f = @min(@max(x - whole(x), all(-0.5)), all(0.5));
    const z = f * f;
    var s = all(waves.sine[0]);
    var c = all(waves.cosine[0]);
    inline for (waves.sine[1..], waves.cosine[1..]) |p, q| {
        s = s * z + all(p);
        c = c * z + all(q);
    }
    s *= f;
    return .{ s * c, all(1) - s * s };
}

fn step(d: *Drift) void {
    if (d.swirl != 0) for (&d.at, &d.waves, rates) |*at, *out, rate| {
        var i: usize = 0;
        while (i < lanes) : (i += wide) {
            const s, const c = wave(@as(W, at[i..][0..wide].*) * all(often) + @as(W, d.time[i..][0..wide].*) * all(rate));
            out[0][i..][0..wide].* = s;
            out[1][i..][0..wide].* = c;
        }
    };
    const none = all(0);
    const floor: Yes = @splat(d.floor != 0);
    var i: usize = 0;
    while (i < lanes) : (i += wide) {
        const left: W = d.left[i..][0..wide].*;
        const h = @min(left, all(d.step));
        d.left[i..][0..wide].* = left - h;
        d.time[i..][0..wide].* = @as(W, d.time[i..][0..wide].*) + h;
        const kept = all(1) / (all(1) + all(d.drag) * h);
        var speed: [3]W = undefined;
        var at: [3]W = undefined;
        inline for (0..3) |k| {
            // Aire que gira sin acumularse en ningún sitio (flujo de Arnold, Beltrami y
            // Childress), y otro el doble de fino que gira al revés, con los senos y
            // cosenos del ángulo doble: sen·cos y 1/2 - sen². Ese medio va en `push`.
            const s: W = d.waves[(k + 2) % 3][0][i..][0..wide].*;
            const t: W = d.waves[(k + 1) % 3][0][i..][0..wide].*;
            const c: W = d.waves[(k + 1) % 3][1][i..][0..wide].*;
            const eddy = s + c + t * c - s * s;
            speed[k] = (@as(W, d.speed[k][i..][0..wide].*) + (all(d.push[k]) + all(d.swirl) * eddy) * h) * kept;
            at[k] = @as(W, d.at[k][i..][0..wide].*) + speed[k] * h;
        }
        const half: W = d.half[i..][0..wide].*;
        const above = @as(W, d.at[1][i..][0..wide].*) + half > none;
        const hit = both(both(both(floor, h > none), above), both(at[1] < half, speed[1] < none));
        const up = -speed[1] * all(d.bounce);
        at[1] = @select(f32, hit, half, at[1]);
        speed[1] = @select(f32, hit, @select(f32, up > all(stop), up, none), speed[1]);
        inline for (.{ 0, 2 }) |k| speed[k] *= @select(f32, hit, all(slow), all(1));
        inline for (0..3) |k| {
            d.at[k][i..][0..wide].* = at[k];
            d.speed[k][i..][0..wide].* = speed[k];
        }
    }
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

test "seno y coseno de una vuelta" {
    var x: f32 = -300;
    while (x < 300) : (x += 0.0371) {
        const s, const c = wave(all(x));
        const a = (@as(f64, x) - @round(@as(f64, x))) * std.math.tau;
        try testing.expectApproxEqAbs(@sin(a), s[0], 2e-5);
        try testing.expectApproxEqAbs(@cos(a), c[0], 2e-5);
    }
}

test "el ensamblador da lo mismo" {
    if (builtin.cpu.arch != .x86_64 or !assembly.ready()) return;
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..300) |round| {
        var a: Drift = .{
            .push = .{ r.float(f32) * 4 - 2, r.float(f32) * 20 - 15, r.float(f32) * 4 - 2 },
            .swirl = if (round % 3 == 0) 0 else r.float(f32) * 10,
            .drag = r.float(f32) * 3,
            .bounce = r.float(f32),
            .step = 1.0 / 60.0,
            .floor = if (round % 4 == 0) 0 else std.math.maxInt(u32),
        };
        for (0..lanes) |i| {
            for (0..3) |k| {
                a.at[k][i] = r.float(f32) * 6 - 1;
                a.speed[k][i] = r.float(f32) * 10 - 5;
            }
            a.half[i] = r.float(f32) * 0.2;
            a.time[i] = r.float(f32) * 200 - 50;
            // Unas ya han acabado y otras acaban a mitad de un paso.
            a.left[i] = if (i % 7 == 0) 0 else r.float(f32) * 0.05;
        }
        const start = a;
        var b = a;
        for (0..4) |_| {
            step(&a);
            assembly.edilpir_drift(&b, &table);
        }
        inline for (.{ "at", "speed" }) |f| for (@field(a, f), @field(b, f)) |p, q| for (p, q) |x, y| {
            try testing.expectApproxEqAbs(x, y, 2e-4);
        };
        for (0..lanes) |i| {
            try testing.expect(@abs(a.left[i]) < 1e-6 and a.left[i] == b.left[i] and a.time[i] == b.time[i]);
            // La que ha acabado no se mueve.
            if (i % 7 == 0) for (0..3) |k| try testing.expect(a.at[k][i] == start.at[k][i] and b.at[k][i] == start.at[k][i]);
            if (a.floor != 0 and i % 7 != 0) try testing.expect(a.at[1][i] >= @min(a.half[i], start.at[1][i]) - 1e-6 or start.at[1][i] <= -a.half[i]);
        }
    }
}
