//! Las cuentas del vídeo VP9 que se hacen con los puntos de la imagen: adivinar un bloque por
//! lo que lo rodea o por otra imagen, sumarle lo que falta y suavizar las junturas.
//!
//! Aquí no se lee nada del archivo. Quien llama asegura que todo cae dentro de los planos, y
//! por eso se calcula sin comprobar cada índice: es donde se va el tiempo. Todo está hecho
//! para puntos de ocho y de diez bits.

const std = @import("std");
const codes = @import("codes9.zig");

/// El lado del bloque más grande.
pub const most = 64;

/// Cómo se transformó: por filas o por columnas, con cosenos o con senos.
pub const Way = enum(u2) { both, sine_down, sine_across, sine_both };

/// Lo que se ve alrededor de un bloque. `up[0]` es la esquina, y luego va lo de arriba.
pub fn Edge(comptime T: type) type {
    return struct { up: [2 * 32 + 1]T, left: [32]T };
}

/// Hasta dónde se puede tocar una juntura.
pub const Force = struct { limit: i16, both: i16, high: i16 };

fn cosine(comptime angle: comptime_int) comptime_int {
    return @intFromFloat(@round(16384.0 * @cos(@as(comptime_float, angle) * std.math.pi / 64.0)));
}
fn sine(comptime angle: comptime_int) comptime_int {
    return cosine(angle - 32);
}
fn flipped(comptime bits: comptime_int, comptime x: comptime_int) comptime_int {
    comptime var out = 0;
    inline for (0..bits) |i| out |= (x >> i & 1) << (bits - 1 - i);
    return out;
}

/// Las transformadas de una tira, varias a la vez, tal como las escribe la norma. `M` es lo que
/// cabe en cada cuenta: con diez bits por punto hay valores que no caben en 32.
fn Turns(comptime M: type, comptime lanes: comptime_int) type {
    return struct {
        const V = @Vector(lanes, M);

        inline fn small(x: V) V {
            return (x +% @as(V, @splat(8192))) >> @splat(14);
        }
        inline fn by(x: V, comptime k: comptime_int) V {
            return x *% @as(V, @splat(k));
        }
        /// Un giro, con las dos salidas cambiadas de sitio si `swap`.
        inline fn spin(t: anytype, comptime a: usize, comptime b: usize, comptime angle: comptime_int, comptime swap: bool) void {
            const x = small(by(t[a], cosine(angle)) -% by(t[b], sine(angle)));
            const y = small(by(t[a], sine(angle)) +% by(t[b], cosine(angle)));
            t[a] = if (swap) y else x;
            t[b] = if (swap) x else y;
        }
        inline fn sum(t: anytype, comptime a_: usize, comptime b_: usize, comptime swap: bool) void {
            const a = if (swap) b_ else a_;
            const b = if (swap) a_ else b_;
            const x = t[a];
            t[a] = x +% t[b];
            t[b] = x -% t[b];
        }

        fn cosines(comptime log: comptime_int, in: *const [1 << log]V) [1 << log]V {
            @setRuntimeSafety(false);
            @setEvalBranchQuota(100_000);
            var t: [1 << log]V = undefined;
            inline for (0..1 << log) |i| t[i] = in[flipped(log, i)];
            step(log, &t);
            return t;
        }
        inline fn step(comptime n: comptime_int, t: anytype) void {
            const n0 = 1 << n;
            const n1 = n0 >> 1;
            const n2 = n0 >> 2;
            const n3 = n0 >> 3;
            if (n == 2) spin(t, 0, 1, 16, true) else step(n - 1, t);
            inline for (0..n2) |i| spin(t, n1 + i, n0 - 1 - i, 32 - @as(comptime_int, flipped(5, n1 + i)), false);
            if (n >= 3) inline for (0..n3) |i| inline for (0..2) |j| sum(t, n1 + 4 * i + 2 * j, n1 + 1 + 4 * i + 2 * j, j == 1);
            if (n == 5) {
                inline for (0..2) |i| inline for (0..2) |j| spin(t, n0 - n + 3 - n2 * j - 4 * i, n1 + n - 4 + n2 * j + 4 * i, 28 - 16 * @as(comptime_int, i) + 56 * j, true);
                inline for (0..2) |i| inline for (0..4) |j| sum(t, n1 + n3 * j + i, n1 + n2 - 5 + n3 * j - i, j & 1 == 1);
            }
            if (n >= 4) {
                inline for (0..if (n == 5) 2 else 1) |i| inline for (0..2) |j| spin(t, n0 - n + 2 - i - n2 * j, n1 + n - 3 + i + n2 * j, 24 + 48 * j, true);
                inline for (0..2 * n - 6) |i| inline for (0..2) |j| sum(t, n1 + n2 * j + i, n1 + n2 - 1 + n2 * j - i, j == 1);
            }
            if (n >= 3) inline for (0..n3) |i| spin(t, n0 - n3 - 1 - i, n1 + n3 + i, 16, true);
            inline for (0..n1) |i| sum(t, i, n0 - 1 - i, false);
        }

        /// Un giro sin redondear todavía.
        inline fn turn(t: anytype, s: anytype, comptime a: usize, comptime b: usize, comptime angle: comptime_int) void {
            s[b] = by(t[a], cosine(angle)) -% by(t[b], sine(angle));
            s[a] = by(t[a], sine(angle)) +% by(t[b], cosine(angle));
        }
        inline fn close(t: anytype, s: anytype, comptime a: usize, comptime b: usize) void {
            t[a] = small(s[a] +% s[b]);
            t[b] = small(s[a] -% s[b]);
        }

        fn sines(comptime log: comptime_int, in: *const [1 << log]V) [1 << log]V {
            @setRuntimeSafety(false);
            @setEvalBranchQuota(100_000);
            const n = 1 << log;
            if (log == 2) {
                const x0 = by(in[0], 5283) +% by(in[2], 15212) +% by(in[3], 9929);
                const x1 = by(in[0], 9929) -% by(in[2], 5283) -% by(in[3], 15212);
                const x2 = by(in[0] -% in[2] +% in[3], 13377);
                const x3 = by(in[1], 13377);
                return .{ small(x0 +% x3), small(x1 +% x3), small(x2), small(x0 +% x1 -% x3) };
            }
            var t: [n]V = undefined;
            var s: [n]V = undefined;
            inline for (0..n / 2) |i| {
                t[2 * i] = in[n - 1 - 2 * i];
                t[2 * i + 1] = in[2 * i];
            }
            if (log == 3) {
                inline for (0..4) |i| turn(&t, &s, 2 * i, 2 * i + 1, 30 - 8 * @as(comptime_int, i));
                inline for (0..4) |i| close(&t, &s, i, 4 + i);
                inline for (0..2) |i| turn(&t, &s, 4 + 3 * i, 5 + i, 24 - 16 * @as(comptime_int, i));
                inline for (0..2) |i| close(&t, &s, 4 + i, 6 + i);
                inline for (0..2) |i| sum(&t, i, 2 + i, false);
                inline for (0..2) |i| spin(&t, 2 + 4 * i, 3 + 4 * i, 16, true);
            } else {
                inline for (0..8) |i| turn(&t, &s, 2 * i, 2 * i + 1, 31 - 4 * @as(comptime_int, i));
                inline for (0..8) |i| close(&t, &s, i, 8 + i);
                inline for (0..4) |i| turn(&t, &s, 8 + 2 * i, 9 + 2 * i, 28 - 16 * @as(comptime_int, i));
                inline for (0..4) |i| close(&t, &s, 8 + i, 12 + i);
                inline for (0..4) |i| sum(&t, i, 4 + i, false);
                inline for (0..2) |i| inline for (0..2) |j| turn(&t, &s, 4 + 8 * i + 3 * j, 5 + 8 * i + j, 24 - 16 * @as(comptime_int, j));
                inline for (0..2) |i| inline for (0..2) |j| close(&t, &s, 4 + 8 * j + i, 6 + 8 * j + i);
                inline for (0..2) |i| inline for (0..2) |j| sum(&t, 8 * j + i, 2 + 8 * j + i, false);
                inline for (0..2) |i| inline for (0..2) |j| spin(&t, 2 + 4 * j + 8 * i, 3 + 4 * j + 8 * i, 48 + 64 * (i ^ j), false);
            }
            var out: [n]V = undefined;
            inline for (0..n) |i| {
                // Los bits, del revés y cada uno cambiado con el de al lado.
                const gray = i ^ (i >> 1);
                out[i] = t[flipped(log, gray)];
            }
            const odd = if (log == 3) [_]usize{ 1, 3, 5, 7 } else [_]usize{ 1, 3, 13, 15 };
            inline for (odd) |i| out[i] = -%out[i];
            return out;
        }
    };
}

pub fn cross(comptime n: usize, comptime T: type, r: [n]@Vector(n, T)) [n]@Vector(n, T) {
    var rows = r;
    comptime var step = n / 2;
    inline while (step > 0) : (step /= 2) {
        var next: [n]@Vector(n, T) = undefined;
        inline for (0..n / 2) |k| {
            const pair = std.simd.interlace(.{ rows[k], rows[k + n / 2] });
            const both: [2 * n]T = pair;
            next[2 * k] = both[0..n].*;
            next[2 * k + 1] = both[n..].*;
        }
        rows = next;
    }
    return rows;
}

pub fn Pixels(comptime depth: comptime_int) type {
    return struct {
        pub const T = if (depth == 8) u8 else u16;
        const top: comptime_int = (1 << depth) - 1;
        const half: comptime_int = 1 << (depth - 1);

        inline fn clip(x: anytype) T {
            return @intCast(@min(@max(x, 0), top));
        }

        // ------------------------------------------------------ lo que falta

        /// Deshace la transformada de un bloque y la suma. Los valores van por columnas, y más
        /// allá de `rows` y `columns` todos son cero. `large` dice que alguno puede no caber.
        pub fn add(comptime log: comptime_int, way: Way, c: *align(32) const [1 << 2 * log]i32, rows: usize, columns: usize, large: bool, out: [*]T, stride: usize) void {
            if (depth > 8 and large) return whole(i64, log, way, c, rows, columns, out, stride);
            whole(i32, log, way, c, rows, columns, out, stride);
        }

        fn whole(comptime M: type, comptime log: comptime_int, way: Way, c: *align(32) const [1 << 2 * log]i32, rows: usize, columns: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const n = 1 << log;
            const lanes = @min(n, 8);
            const t = Turns(M, lanes);
            var mid: [n * n]i32 align(32) = undefined;
            const cosines = way == .both or way == .sine_down;
            var i: usize = 0;
            while (i <= rows) : (i += lanes) {
                const own = c[i..];
                const got = if (comptime log == 5) pick(t, log, own.ptr, columns) else if (cosines) pick(t, log, own.ptr, columns) else t.sines(log, &load(t, n, own.ptr));
                var j: usize = 0;
                while (j < n) : (j += lanes) {
                    var r: [lanes]@Vector(lanes, i32) = undefined;
                    inline for (0..lanes) |k| r[k] = if (M == i32) got[j + k] else @truncate(got[j + k]);
                    r = cross(lanes, i32, r);
                    inline for (0..lanes) |k| mid[(i + k) * n + j ..][0..lanes].* = r[k];
                }
            }
            if (i < n) @memset(mid[i * n ..], 0);
            const straight = way == .both or way == .sine_across;
            const shift = @min(6, log + 2);
            i = 0;
            while (i < n) : (i += lanes) {
                const own = mid[i..];
                const got = if (comptime log == 5) pick(t, log, own.ptr, rows) else if (straight) pick(t, log, own.ptr, rows) else t.sines(log, &load(t, n, own.ptr));
                inline for (0..n) |y| {
                    const p = out + y * stride + i;
                    const old: @Vector(lanes, T) = p[0..lanes].*;
                    const V = @Vector(lanes, M);
                    const v = (got[y] +% @as(V, @splat(1 << (shift - 1)))) >> @splat(shift);
                    const all: @Vector(lanes, T) = @intCast(@min(@max(@as(V, old) +% v, @as(V, @splat(0))), @as(V, @splat(top))));
                    p[0..lanes].* = all;
                }
            }
        }

        inline fn load(comptime t: type, comptime n: usize, p: [*]const i32) [n]t.V {
            const lanes = @min(n, 8);
            var v: [n]t.V = undefined;
            inline for (0..n) |k| v[k] = @as(@Vector(lanes, i32), p[k * n ..][0..lanes].*);
            return v;
        }

        /// Casi siempre solo hay algo al principio, y entonces sobra casi todo.
        fn pick(comptime t: type, comptime log: comptime_int, p: [*]const i32, last: usize) [1 << log]t.V {
            @setRuntimeSafety(false);
            const n = 1 << log;
            const lanes = @min(n, 8);
            const parts = switch (log) {
                2 => .{4},
                3 => .{ 4, 8 },
                4 => .{ 4, 8, 16 },
                else => .{ 8, 16, 32 },
            };
            inline for (parts) |part| if (last < part or part == n) {
                var v: [n]t.V = @splat(@splat(0));
                inline for (0..part) |k| v[k] = @as(@Vector(lanes, i32), p[k * n ..][0..lanes].*);
                return t.cosines(log, &v);
            };
            unreachable;
        }

        /// Cuando solo está la media.
        pub fn addFlat(comptime log: comptime_int, value: i32, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const n = 1 << log;
            const shift = @min(6, log + 2);
            var v: i64 = value;
            inline for (0..2) |_| v = (v * 11585 + 8192) >> 14;
            const by: i32 = @intCast(std.math.clamp((v + (1 << (shift - 1))) >> shift, -top - 1, top + 1));
            const L = @Vector(n, i16);
            for (0..n) |y| {
                const p = out + y * stride;
                const old: @Vector(n, T) = p[0..n].*;
                const sum = @as(L, @intCast(old)) + @as(L, @splat(@intCast(by)));
                const all: @Vector(n, T) = @intCast(@min(@max(sum, @as(L, @splat(0))), @as(L, @splat(top))));
                p[0..n].* = all;
            }
        }

        /// La de los vídeos sin pérdida, que solo suma y resta.
        pub fn addExact(c: *const [16]i32, out: [*]T, stride: usize) void {
            var t: [16]i32 = undefined;
            for (0..4) |i| {
                const r = walsh(.{ c[i] >> 2, c[4 + i] >> 2, c[8 + i] >> 2, c[12 + i] >> 2 });
                for (0..4) |j| t[i * 4 + j] = r[j];
            }
            for (0..4) |j| {
                const r = walsh(.{ t[j], t[4 + j], t[8 + j], t[12 + j] });
                for (0..4) |i| {
                    const p = &out[i * stride + j];
                    p.* = clip(@as(i32, p.*) +% r[i]);
                }
            }
        }
        fn walsh(x: [4]i32) [4]i32 {
            var a = x[0] +% x[1];
            var c = x[1];
            var d = x[2] -% x[3];
            var b = x[3];
            const e = (a -% d) >> 1;
            b = e -% b;
            c = e -% c;
            a -%= b;
            d +%= c;
            return .{ a, b, c, d };
        }

        // --------------------------------------------- adivinar por los vecinos

        inline fn two(a: anytype, b: anytype) T {
            return @intCast((@as(u32, a) + b + 1) >> 1);
        }
        inline fn three(a: anytype, b: anytype, c: anytype) T {
            return @intCast((@as(u32, a) + 2 * @as(u32, b) + c + 2) >> 2);
        }

        /// Llena un bloque. `mode` es el de la norma, de 0 a 9.
        pub fn guess(comptime n: usize, mode: u8, has: [2]bool, e: *const Edge(T), out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const up = e.up[1..];
            const left = &e.left;
            const corner = e.up[0];
            // De abajo a la izquierda, por la esquina, hasta arriba a la derecha, suavizado.
            var soft: [2 * n + 1]T = undefined;
            if (mode >= 4 and mode <= 6) {
                var line: [2 * n + 1]T = undefined;
                for (0..n) |i| line[n - 1 - i] = left[i];
                line[n] = corner;
                line[n + 1 ..][0..n].* = up[0..n].*;
                for (1..2 * n) |i| soft[i] = three(line[i - 1], line[i], line[i + 1]);
            }
            switch (mode) {
                1 => for (0..n) |y| {
                    out[y * stride ..][0..n].* = up[0..n].*;
                },
                2 => for (0..n) |y| @memset(out[y * stride ..][0..n], left[y]),
                3 => {
                    var line: [2 * n]T = @splat(up[2 * n - 1]);
                    for (0..2 * n - 2) |i| line[i] = three(up[i], up[i + 1], up[i + 2]);
                    for (0..n) |y| out[y * stride ..][0..n].* = line[y..][0..n].*;
                },
                4 => for (0..n) |y| {
                    out[y * stride ..][0..n].* = soft[n - y ..][0..n].*;
                },
                5 => {
                    var line: [2][n + n / 2]T = undefined;
                    for (0..n) |i| {
                        line[0][n / 2 + i] = two(e.up[i], e.up[i + 1]);
                        line[1][n / 2 + i] = soft[n + i];
                    }
                    for (1..n / 2) |i| {
                        line[0][n / 2 - i] = soft[n + 1 - 2 * i];
                        line[1][n / 2 - i] = soft[n - 2 * i];
                    }
                    for (0..n) |y| out[y * stride ..][0..n].* = line[y & 1][n / 2 - y / 2 ..][0..n].*;
                },
                6 => {
                    var line: [3 * n]T = undefined;
                    for (0..n) |i| {
                        const at = 2 * (n - 1 - i);
                        line[at] = two(if (i == 0) corner else left[i - 1], left[i]);
                        line[at + 1] = soft[n - i];
                    }
                    for (2..n) |j| line[2 * (n - 1) + j] = soft[n - 1 + j];
                    for (0..n) |y| out[y * stride ..][0..n].* = line[2 * (n - 1 - y) ..][0..n].*;
                },
                7 => {
                    var line: [3 * n]T = @splat(left[n - 1]);
                    for (0..n - 1) |i| {
                        line[2 * i] = two(left[i], left[i + 1]);
                        line[2 * i + 1] = three(left[i], left[i + 1], left[@min(i + 2, n - 1)]);
                    }
                    for (0..n) |y| out[y * stride ..][0..n].* = line[2 * y ..][0..n].*;
                },
                8 => {
                    var line: [2][n + n / 2]T = undefined;
                    for (0..n + n / 2 - 1) |i| {
                        line[0][i] = two(up[i], up[i + 1]);
                        line[1][i] = three(up[i], up[i + 1], up[i + 2]);
                    }
                    for (0..n) |y| out[y * stride ..][0..n].* = line[y & 1][y / 2 ..][0..n].*;
                },
                9 => {
                    const L = @Vector(n, i16);
                    const above: @Vector(n, T) = up[0..n].*;
                    const base = @as(L, @intCast(above)) - @as(L, @splat(@intCast(corner)));
                    for (0..n) |y| {
                        const v = base + @as(L, @splat(@intCast(left[y])));
                        const all: @Vector(n, T) = @intCast(@min(@max(v, @as(L, @splat(0))), @as(L, @splat(top))));
                        out[y * stride ..][0..n].* = all;
                    }
                },
                else => {
                    var sum: u32 = 0;
                    if (has[0]) for (left[0..n]) |v| {
                        sum += v;
                    };
                    if (has[1]) for (up[0..n]) |v| {
                        sum += v;
                    };
                    const many = @as(u32, n) * (@as(u32, @intFromBool(has[0])) + @intFromBool(has[1]));
                    const mean: T = if (many == 0) half else @intCast((sum + many / 2) / many);
                    for (0..n) |y| @memset(out[y * stride ..][0..n], mean);
                },
            }
        }

        // --------------------------------------------- adivinar por otra imagen

        /// Con ocho bits se centran los puntos en el cero y todo cabe en dieciséis.
        const C = if (depth == 8) i16 else i32;
        const lift: comptime_int = if (depth == 8) half else 0;

        inline fn near(comptime n: usize, p: [*]const T) @Vector(n, C) {
            const v: @Vector(n, T) = p[0..n].*;
            return @as(@Vector(n, C), v) - @as(@Vector(n, C), @splat(lift));
        }
        inline fn put(comptime n: usize, p: [*]T, sum: @Vector(n, C)) void {
            const L = @Vector(n, C);
            const v = ((sum + @as(L, @splat(64))) >> @splat(7)) + @as(L, @splat(lift));
            const all: @Vector(n, T) = @intCast(@min(@max(v, @as(L, @splat(0))), @as(L, @splat(top))));
            p[0..n].* = all;
        }

        fn strip(comptime n: usize, from: [*]const T, step: usize, beside: usize, taps: *const [8]i16, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const L = @Vector(n, C);
            // El recto y algunos del suave no usan los de los lados.
            const few = taps[0] == 0 and taps[1] == 0 and taps[6] == 0 and taps[7] == 0 and taps[2] == 0 and taps[5] == 0;
            for (0..h) |y| {
                const p = from + y * step;
                var sum: L = @splat(0);
                if (few) {
                    inline for (3..5) |k| sum += near(n, p + k * beside - 3 * beside) * @as(L, @splat(taps[k]));
                } else inline for (0..8) |k| {
                    sum += near(n, p + k * beside - 3 * beside) * @as(L, @splat(taps[k]));
                }
                put(n, out + y * stride, sum);
            }
        }

        fn pass(from: [*]const T, step: usize, beside: usize, taps: *const [8]i16, w: usize, h: usize, out: [*]T, stride: usize) void {
            switch (w) {
                inline 4, 8 => |n| strip(n, from, step, beside, taps, h, out, stride),
                else => {
                    var x: usize = 0;
                    while (x < w) : (x += 16) strip(16, from + x, step, beside, taps, h, out + x, stride);
                },
            }
        }

        /// Copia un bloque movido `x` e `y` dieciseisavos de punto.
        pub fn move(from: [*]const T, step: usize, kind: u8, x: usize, y: usize, w: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const taps = &codes.taps[kind];
            if (x == 0 and y == 0) {
                for (0..h) |j| @memcpy(out[j * stride ..][0..w], from[j * step ..][0..w]);
            } else if (y == 0) {
                pass(from, step, 1, &taps[x], w, h, out, stride);
            } else if (x == 0) {
                pass(from, step, step, &taps[y], w, h, out, stride);
            } else {
                var room: [(most + 7) * most]T align(32) = undefined;
                pass(from - 3 * step, step, 1, &taps[x], w, h + 7, &room, most);
                pass(room[3 * most ..].ptr, most, most, &taps[y], w, h, out, stride);
            }
        }

        /// Lo mismo cuando la otra imagen es de otro tamaño: cada punto avanza `by`.
        pub fn scale(from: [*]const T, step: usize, kind: u8, x: usize, y: usize, by: [2]usize, w: usize, h: usize, out: [*]T, stride: usize) void {
            var room: [(5 * most + 8) * most]T = undefined;
            const taps = &codes.taps[kind];
            const tall = (((h - 1) * by[1] + y) >> 4) + 8;
            for (0..tall) |r| for (0..w) |c| {
                const p = x + by[0] * c;
                const at = from + r * step + (p >> 4) - 3 * step - 3;
                var sum: i32 = 64;
                for (at[0..8], taps[p & 15]) |v, k| sum += @as(i32, v) * k;
                room[r * most + c] = clip(sum >> 7);
            };
            for (0..h) |r| {
                const p = y + by[1] * r;
                for (0..w) |c| {
                    var sum: i32 = 64;
                    for (0..8, taps[p & 15]) |t, k| sum += @as(i32, room[((p >> 4) + t) * most + c]) * k;
                    out[r * stride + c] = clip(sum >> 7);
                }
            }
        }

        /// La media de dos bloques, en el primero.
        pub fn mix(out: [*]T, stride: usize, other: [*]const T, step: usize, w: usize, h: usize) void {
            @setRuntimeSafety(false);
            switch (w) {
                inline 4, 8, 16, 32, 64 => |n| for (0..h) |y| {
                    const L = @Vector(n, u16);
                    const a: @Vector(n, T) = out[y * stride ..][0..n].*;
                    const b: @Vector(n, T) = other[y * step ..][0..n].*;
                    const v: @Vector(n, T) = @intCast((@as(L, a) + @as(L, b) + @as(L, @splat(1))) >> @splat(1));
                    out[y * stride ..][0..n].* = v;
                },
                else => unreachable,
            }
        }

        // ---------------------------------------------------------- junturas

        const S = @Vector(8, i16);
        const Mask = @Vector(8, bool);
        const no: Mask = @splat(false);

        inline fn eight(p: [*]const T) S {
            const v: @Vector(8, T) = p[0..8].*;
            return if (depth == 8) v else @bitCast(v);
        }
        inline fn far(a: S, b: S) S {
            return @intCast(@abs(a - b));
        }
        inline fn over(x: S, k: i16) Mask {
            return x > @as(S, @splat(k));
        }
        inline fn either(a: Mask, b: Mask) Mask {
            return @select(bool, a, @as(Mask, @splat(true)), b);
        }
        inline fn hold(x: S) S {
            return @min(@max(x, @as(S, @splat(-half))), @as(S, @splat(half - 1)));
        }

        /// Suaviza ocho puntos de una juntura. `size` es cuántos puntos se pueden mirar a cada
        /// lado: 4, 8 o 16; `down`, si la juntura es horizontal.
        pub fn seam(comptime size: comptime_int, comptime down: bool, p: [*]T, stride: usize, f: Force) void {
            @setRuntimeSafety(false);
            const n = if (size == 16) 8 else 4;
            var s: [2 * n]S = undefined;
            if (down) {
                inline for (0..2 * n) |i| s[i] = eight(p + i * stride - n * stride);
            } else if (n == 4) {
                var r: [8]S = undefined;
                inline for (0..8) |i| r[i] = eight(p + i * stride - 4);
                s = cross(8, i16, r);
            } else {
                var r: [2][8]S = undefined;
                inline for (0..8) |i| {
                    r[0][i] = eight(p + i * stride - 8);
                    r[1][i] = eight(p + i * stride);
                }
                s = cross(8, i16, r[0]) ++ cross(8, i16, r[1]);
            }
            const unit = 1 << (depth - 8);
            const q0 = s[n];
            const q1 = s[n + 1];
            const p0 = s[n - 1];
            const p1 = s[n - 2];
            const limit = f.limit * unit;
            var bad = over(far(q0, p0) * @as(S, @splat(2)) + (far(p1, q1) >> @splat(1)), f.both * unit);
            inline for (0..3) |i| {
                bad = either(bad, over(far(s[n + i], s[n + i + 1]), limit));
                bad = either(bad, over(far(s[n - 1 - i], s[n - 2 - i]), limit));
            }
            if (@reduce(.And, bad)) return;
            const high = either(over(far(p1, p0), f.high * unit), over(far(q1, q0), f.high * unit));

            var out = s;
            // El corto: como mucho dos a cada lado.
            const base: S = @splat(half);
            const a = [4]S{ p1 - base, p0 - base, q0 - base, q1 - base };
            var by = @select(i16, high, hold(a[0] - a[3]), @as(S, @splat(0)));
            by = hold(by + @as(S, @splat(3)) * (a[2] - a[1]));
            const one = hold(by + @as(S, @splat(4))) >> @splat(3);
            const other = hold(by + @as(S, @splat(3))) >> @splat(3);
            const third = (one + @as(S, @splat(1))) >> @splat(1);
            out[n] = hold(a[2] - one) + base;
            out[n - 1] = hold(a[1] + other) + base;
            out[n + 1] = @select(i16, high, q1, hold(a[3] - third) + base);
            out[n - 2] = @select(i16, high, p1, hold(a[0] + third) + base);
            var reach: usize = 2;
            if (size >= 8) {
                var rough = no;
                inline for (1..4) |i| {
                    rough = either(rough, over(far(s[n + i], q0), unit));
                    rough = either(rough, over(far(s[n - 1 - i], p0), unit));
                }
                rough = either(rough, bad);
                if (!@reduce(.And, rough)) {
                    reach = 3;
                    wide(3, n, &s, &out, rough);
                    if (size == 16) {
                        inline for (4..8) |i| {
                            rough = either(rough, over(far(s[n + i], q0), unit));
                            rough = either(rough, over(far(s[n - 1 - i], p0), unit));
                        }
                        if (!@reduce(.And, rough)) {
                            reach = 7;
                            wide(7, n, &s, &out, rough);
                        }
                    }
                }
            }
            inline for (0..2 * n) |i| out[i] = @select(i16, bad, s[i], out[i]);
            if (down) {
                for (n - reach..n + reach) |i| (p + i * stride - n * stride)[0..8].* = @as(@Vector(8, T), @intCast(out[i]));
            } else if (n == 4) {
                const r = cross(8, i16, out);
                inline for (0..8) |i| (p + i * stride - 4)[0..8].* = @as(@Vector(8, T), @intCast(r[i]));
            } else {
                const r = [2][8]S{ cross(8, i16, out[0..8].*), cross(8, i16, out[8..16].*) };
                inline for (0..8) |i| {
                    (p + i * stride - 8)[0..8].* = @as(@Vector(8, T), @intCast(r[0][i]));
                    (p + i * stride)[0..8].* = @as(@Vector(8, T), @intCast(r[1][i]));
                }
            }
        }

        /// La media de `2 * k + 1` puntos seguidos y el del centro otra vez, donde todo es liso.
        inline fn wide(comptime k: comptime_int, comptime n: comptime_int, s: *const [2 * n]S, out: *[2 * n]S, rough: Mask) void {
            const log = if (k == 7) 4 else 3;
            const low = n - 1 - k;
            const high = n + k;
            var sum: S = @splat(0);
            // Para el primero, `low + 1`.
            inline for (0..2 * k + 1) |j| sum += s[@max(@as(comptime_int, low + 1 + j) - k, low)];
            inline for (low + 1..high) |i| {
                const v = (sum + s[i] + @as(S, @splat(1 << (log - 1)))) >> @splat(log);
                out[i] = @select(i16, rough, out[i], v);
                sum += s[@min(i + k + 1, high)];
                sum -= s[@max(@as(comptime_int, i) - k, low)];
            }
        }
    };
}

// ----------------------------------------------------------------- pruebas

const testing = std.testing;

test "las transformadas se parecen a la fórmula" {
    const P = Pixels(8);
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    inline for (.{ 2, 3, 4, 5 }) |log| {
        const n = 1 << log;
        for ([_]usize{ 1, 3, n - 1 }) |last| for (std.enums.values(Way)) |way| {
            if (log == 5 and way != .both) continue;
            // La de cuatro con senos va de otra manera.
            if (log == 2 and way != .both) continue;
            var c: [n * n]i32 align(32) = @splat(0);
            for (0..last + 1) |x| for (0..last + 1) |y| {
                c[x * n + y] = r.intRangeAtMost(i32, -60, 60);
            };
            var out: [n * n]u8 = @splat(128);
            P.add(log, way, &c, last, last, false, &out, n);
            const wave = struct {
                fn wave(sines: bool, k: usize, at: usize) f64 {
                    const x: f64 = @floatFromInt(at);
                    const f: f64 = @floatFromInt(k);
                    if (sines) return @sin(std.math.pi * (2 * x + 1) * (2 * f + 1) / (4 * n));
                    return @cos(std.math.pi * (2 * x + 1) * f / (2 * n)) * @as(f64, if (k == 0) @sqrt(0.5) else 1);
                }
            }.wave;
            for (0..n) |y| for (0..n) |x| {
                var sum: f64 = 0;
                for (0..last + 1) |i| for (0..last + 1) |j| {
                    sum += @as(f64, @floatFromInt(c[j * n + i])) * wave(way == .sine_down or way == .sine_both, i, y) * wave(way == .sine_across or way == .sine_both, j, x);
                };
                const want = std.math.clamp(128 + sum / @as(f64, 1 << @min(6, log + 2)), 0, 255);
                try testing.expectApproxEqAbs(want, @as(f64, @floatFromInt(out[y * n + x])), 1.6);
            };
        };
    }
}

test "la media sola da lo mismo por los dos caminos" {
    const P = Pixels(8);
    inline for (.{ 2, 3, 4, 5 }) |log| for ([_]i32{ -900, -7, 3, 250, 4000 }) |v| {
        const n = 1 << log;
        var c: [n * n]i32 align(32) = @splat(0);
        c[0] = v;
        var one: [n * n]u8 = @splat(100);
        var other = one;
        P.add(log, .both, &c, 0, 0, false, &one, n);
        P.addFlat(log, v, &other, n);
        try testing.expectEqualSlices(u8, &one, &other);
    };
}
