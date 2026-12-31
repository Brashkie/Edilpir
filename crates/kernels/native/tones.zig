//! De tonos a sonido: la transformada que usan Opus, Vorbis y AAC para juntar cuántos hay de cada
//! frecuencia y sacar la onda.

const std = @import("std");

pub const Tones = struct {
    /// Cuántos tonos entran. Salen otras tantas muestras, sin repetir las que se deducen.
    size: usize,
    twist: []Pair,
    turns: []Pair,

    const Pair = [2]f32;

    pub fn init(gpa: std.mem.Allocator, size: usize) !Tones {
        return over(try gpa.alloc(Pair, size));
    }

    /// Igual, en un sitio que ya se tiene.
    pub fn over(all: []Pair) Tones {
        const size = all.len;
        const half = size / 2;
        const n: f64 = @floatFromInt(size);
        for (all[0..half], all[half..], 0..) |*t, *u, i| {
            const k: f64 = @floatFromInt(i);
            t.* = around(std.math.pi * (k + 0.125) / n);
            u.* = around(4 * std.math.pi * k / n);
        }
        return .{ .size = size, .twist = all[0..half], .turns = all[half..] };
    }

    pub fn deinit(t: *Tones, gpa: std.mem.Allocator) void {
        gpa.free(t.twist.ptr[0..t.size]);
    }

    fn around(angle: f64) Pair {
        return .{ @floatCast(@cos(angle)), @floatCast(-@sin(angle)) };
    }

    fn mul(a: Pair, b: Pair) Pair {
        return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
    }

    /// `out[n]` es la suma de `in[k * step]` por el coseno de `π/N (n + ½)(k + ½)`.
    /// `room` tiene que ser el doble de grande.
    pub fn run(t: *const Tones, in: []const f32, step: usize, out: []f32, room: []f32) void {
        @setRuntimeSafety(false);
        const n = t.size;
        const half = n / 2;
        var a: [*]Pair = @ptrCast(room.ptr);
        var b = a + half;
        for (0..half) |i| a[i] = mul(.{ in[2 * i * step], in[(n - 1 - 2 * i) * step] }, t.twist[i]);
        var left = half;
        var done: usize = 1;
        while (left > 1) {
            const by: usize = if (left % 4 == 0) 4 else if (left % 2 == 0) 2 else if (left % 3 == 0) 3 else 5;
            left /= by;
            switch (by) {
                inline 2, 3, 4, 5 => |p| t.pass(p, a, b, left, done),
                else => unreachable,
            }
            done *= by;
            std.mem.swap([*]Pair, &a, &b);
        }
        for (0..half) |i| {
            const v = mul(a[i], t.twist[i]);
            out[2 * i] = v[0];
            out[n - 1 - 2 * i] = -v[1];
        }
    }

    fn pass(t: *const Tones, comptime p: usize, a: [*]const Pair, b: [*]Pair, left: usize, done: usize) void {
        @setRuntimeSafety(false);
        for (0..left) |i| {
            var turn: [p]Pair = undefined;
            for (&turn, 0..) |*w, k| w.* = t.turns[i * k * done];
            const from = a + i * done;
            const to = b + i * done * p;
            for (0..done) |j| {
                var x: [p]Pair = undefined;
                inline for (0..p) |k| x[k] = from[j + k * left * done];
                const y = small(p, x);
                to[j] = y[0];
                inline for (1..p) |k| to[j + k * done] = mul(y[k], turn[k]);
            }
        }
    }

    fn add(a: Pair, b: Pair) Pair {
        return .{ a[0] + b[0], a[1] + b[1] };
    }
    fn sub(a: Pair, b: Pair) Pair {
        return .{ a[0] - b[0], a[1] - b[1] };
    }
    /// Un cuarto de vuelta hacia atrás.
    fn quarter(a: Pair) Pair {
        return .{ a[1], -a[0] };
    }

    inline fn small(comptime p: usize, x: [p]Pair) [p]Pair {
        switch (p) {
            2 => return .{ add(x[0], x[1]), sub(x[0], x[1]) },
            4 => {
                const s, const d = .{ add(x[0], x[2]), sub(x[0], x[2]) };
                const u, const v = .{ add(x[1], x[3]), quarter(sub(x[1], x[3])) };
                return .{ add(s, u), add(d, v), sub(s, u), sub(d, v) };
            },
            else => {
                // Las parejas opuestas comparten cosenos.
                const half = (p - 1) / 2;
                var s: [half]Pair = undefined;
                var d: [half]Pair = undefined;
                var y: [p]Pair = undefined;
                y[0] = x[0];
                inline for (0..half) |k| {
                    s[k] = add(x[k + 1], x[p - 1 - k]);
                    d[k] = quarter(sub(x[k + 1], x[p - 1 - k]));
                    y[0] = add(y[0], s[k]);
                }
                inline for (1..half + 1) |m| {
                    var r = x[0];
                    var q: Pair = .{ 0, 0 };
                    inline for (0..half) |k| {
                        const angle = comptime 2.0 * std.math.pi * @as(f64, @floatFromInt(m * (k + 1) % p)) / @as(f64, @floatFromInt(p));
                        const c: f32 = comptime @floatCast(@cos(angle));
                        const z: f32 = comptime @floatCast(@sin(angle));
                        r = add(r, .{ s[k][0] * c, s[k][1] * c });
                        q = add(q, .{ d[k][0] * z, d[k][1] * z });
                    }
                    y[m] = add(r, q);
                    y[p - m] = sub(r, q);
                }
                return y;
            },
        }
    }

    /// Los `2N` valores de un trozo, contando los que se deducen por simetría.
    pub inline fn at(half: []const f32, n: usize) f32 {
        @setRuntimeSafety(false);
        const size = half.len;
        if (n < size / 2) return half[n + size / 2];
        if (n < 3 * size / 2) return -half[3 * size / 2 - 1 - n];
        return -half[n - 3 * size / 2];
    }
};

test "los tonos salen como la suma de cosenos" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 32, 64, 120, 240, 480, 960 }) |n| {
        var t = try Tones.init(gpa, n);
        defer t.deinit(gpa);
        var in: [960]f32 = undefined;
        for (&in, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i * 7919 % 101)) / 50 - 1;
        var out: [960]f32 = undefined;
        var room: [1920]f32 = undefined;
        t.run(in[0..n], 1, out[0..n], room[0 .. 2 * n]);
        for (out[0..n], 0..) |v, i| {
            var sum: f64 = 0;
            for (in[0..n], 0..) |x, k| sum += x * @cos(std.math.pi / @as(f64, @floatFromInt(n)) * (@as(f64, @floatFromInt(i)) + 0.5) * (@as(f64, @floatFromInt(k)) + 0.5));
            try std.testing.expectApproxEqAbs(sum, v, 2e-3);
        }
    }
}
