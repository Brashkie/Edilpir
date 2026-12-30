//! Las cuentas del vídeo H.265 que se hacen con los puntos de la imagen: adivinar un bloque
//! por lo que lo rodea o por otra imagen, sumarle lo que falta, suavizar las junturas y
//! corregir lo que quede.
//!
//! Aquí no se lee nada del archivo. Quien llama asegura que todo cae dentro de los planos, y
//! por eso se calcula sin comprobar cada índice: es donde se va el tiempo. Todo está hecho
//! para puntos de ocho y de diez bits.

const std = @import("std");
const codes = @import("codes265.zig");

/// Los bloques que se mueven se preparan en filas de este largo.
pub const line = 72;

pub fn Pixels(comptime depth: comptime_int) type {
    return struct {
        pub const T = if (depth == 8) u8 else u16;
        pub const top = (1 << depth) - 1;

        const V = @Vector(8, i16);
        const W = @Vector(8, i32);
        const D = @Vector(8, T);

        inline fn clip(x: anytype) T {
            return @intCast(@min(@max(x, 0), top));
        }
        inline fn load(p: [*]const T) V {
            const v: D = p[0..8].*;
            // Lo que se lee de más puede ser cualquier cosa.
            return if (depth == 8) v else @bitCast(v);
        }
        inline fn store(p: [*]T, v: V) void {
            const out: D = @intCast(@min(@max(v, @as(V, @splat(0))), @as(V, @splat(top))));
            p[0..8].* = out;
        }
        inline fn narrow(v: W) V {
            const low: W = @splat(-32768);
            const high: W = @splat(32767);
            return @intCast(@min(@max(v, low), high));
        }

        // ------------------------------------------------------ lo que falta

        /// Una vuelta de la transformada: cada columna de `in` acaba en una fila de `out`.
        /// Más allá de la fila `last` todo son ceros.
        fn turn(comptime n: usize, in: *align(16) const [n * n]i16, out: *align(16) [n * n]i16, last: usize, wide: usize, comptime shift: u5) void {
            const lanes = @min(n, 8);
            const S = @Vector(lanes, i16);
            const L = @Vector(lanes, i32);
            var x: usize = 0;
            while (x < n) : (x += lanes) {
                if (x > wide) {
                    for (out[x * n ..][0 .. lanes * n]) |*o| o.* = 0;
                    continue;
                }
                const got = half(n, n, 1, L, S, in[x..].ptr, last);
                var y: usize = 0;
                while (y < n) : (y += lanes) {
                    var rows: [lanes]S = undefined;
                    inline for (0..lanes) |k| {
                        const v = (got[y + k] + @as(L, @splat(1 << (shift - 1)))) >> @splat(shift);
                        rows[k] = @intCast(@min(@max(v, @as(L, @splat(-32768))), @as(L, @splat(32767))));
                    }
                    rows = flip(lanes, rows);
                    inline for (0..lanes) |k| out[(x + k) * n + y ..][0..lanes].* = rows[k];
                }
            }
        }

        fn flip(comptime n: usize, r: [n]@Vector(n, i16)) [n]@Vector(n, i16) {
            var rows = r;
            comptime var step = n / 2;
            inline while (step > 0) : (step /= 2) {
                var next: [n]@Vector(n, i16) = undefined;
                inline for (0..n / 2) |k| {
                    const mixed = std.simd.interlace(.{ rows[k], rows[k + n / 2] });
                    const all: [2]@Vector(n, i16) = @bitCast(mixed);
                    next[2 * k] = all[0];
                    next[2 * k + 1] = all[1];
                }
                rows = next;
            }
            return rows;
        }

        /// Las filas pares forman la misma transformada de la mitad de largo.
        inline fn half(comptime n: usize, comptime all: usize, comptime step: usize, comptime L: type, comptime S: type, in: [*]const i16, last: usize) [n]L {
            const lanes = @typeInfo(L).vector.len;
            if (n == 1) {
                const v: S = in[0..lanes].*;
                return .{@as(L, v) * @as(L, @splat(64))};
            }
            const even = half(n / 2, all, step * 2, L, S, in, last);
            var odd: [n / 2]L = @splat(@splat(0));
            comptime var k = 1;
            inline while (k < n) : (k += 2) {
                if (k * step > last) break;
                const v: S = in[k * step * all ..][0..lanes].*;
                inline for (0..n / 2) |j| {
                    const by = comptime codes.wave((2 * j + 1) * k * (32 / n));
                    odd[j] += @as(L, v) * @as(L, @splat(by));
                }
            }
            var out: [n]L = undefined;
            inline for (0..n / 2) |j| {
                out[j] = even[j] + odd[j];
                out[n - 1 - j] = even[j] - odd[j];
            }
            return out;
        }

        /// Deshace la transformada. Los últimos que no son cero están en `wide` y `tall`.
        pub fn undo(comptime n: usize, c: *align(16) [n * n]i16, wide: usize, tall: usize) void {
            @setRuntimeSafety(false);
            if (wide == 0 and tall == 0) {
                const v = ((@as(i32, c[0]) * 64 + 64) >> 7) * 64;
                const all: @Vector(n * n, i16) = @splat(@intCast((v + (1 << (19 - depth))) >> (20 - depth)));
                c.* = all;
                return;
            }
            var room: [n * n]i16 align(16) = undefined;
            turn(n, c, &room, tall, wide, 7);
            turn(n, &room, c, wide, n, 20 - depth);
        }

        /// La de los bloques de luz de 4x4 que se adivinan por dentro.
        pub fn undoSmall(c: *align(16) [16]i16) void {
            @setRuntimeSafety(false);
            const L = @Vector(4, i32);
            const S = @Vector(4, i16);
            inline for (.{ 7, 20 - depth }) |shift| {
                var r: [4]L = undefined;
                for (&r, 0..) |*o, k| o.* = @as(S, c[k * 4 ..][0..4].*);
                const by = struct {
                    inline fn by(v: L, comptime x: i32) L {
                        return v * @as(L, @splat(x));
                    }
                }.by;
                const sums = [4]L{
                    by(r[0], 29) + by(r[1], 74) + by(r[2], 84) + by(r[3], 55),
                    by(r[0], 55) + by(r[1], 74) - by(r[2], 29) - by(r[3], 84),
                    by(r[0], 74) - by(r[2], 74) + by(r[3], 74),
                    by(r[0], 84) - by(r[1], 74) + by(r[2], 55) - by(r[3], 29),
                };
                var rows: [4]S = undefined;
                for (&rows, sums) |*o, s| {
                    const v = (s + @as(L, @splat(1 << (shift - 1)))) >> @splat(shift);
                    o.* = @intCast(@min(@max(v, @as(L, @splat(-32768))), @as(L, @splat(32767))));
                }
                rows = flip(4, rows);
                for (rows, 0..) |v, k| c[k * 4 ..][0..4].* = v;
            }
        }

        /// Sin transformar: solo se ajusta el tamaño.
        pub fn undoFlat(c: *align(16) [16]i16) void {
            for (c) |*v| v.* = @intCast((@as(i32, v.*) * 128 + (1 << (19 - depth))) >> (20 - depth));
        }

        pub fn add(comptime n: usize, out: [*]T, stride: usize, c: *align(16) const [n * n]i16) void {
            @setRuntimeSafety(false);
            const lanes = @min(n, 8);
            const S = @Vector(lanes, i16);
            for (0..n) |y| {
                var x: usize = 0;
                while (x < n) : (x += lanes) {
                    const p = out + y * stride + x;
                    const own: @Vector(lanes, T) = p[0..lanes].*;
                    const v = @as(S, @intCast(own)) +| @as(S, c[y * n + x ..][0..lanes].*);
                    const o: @Vector(lanes, T) = @intCast(@min(@max(v, @as(S, @splat(0))), @as(S, @splat(top))));
                    p[0..lanes].* = o;
                }
            }
        }

        // ------------------------------------------------- por lo que rodea

        /// Los puntos de alrededor: la esquina está en el centro, hacia arriba y a la derecha
        /// los de encima, y hacia atrás los de la izquierda.
        pub const Around = [2 * 64 + 1 + 16]T;
        pub const middle = 64;

        /// Quita los escalones de los vecinos antes de usarlos.
        pub fn smooth(around: *Around, n: usize, strong: bool) void {
            @setRuntimeSafety(false);
            const m = middle;
            const low: i32 = around[m - 2 * n];
            const high: i32 = around[m + 2 * n];
            const corner: i32 = around[m];
            if (strong and n == 32 and @abs(corner + low - 2 * @as(i32, around[m - 32])) < 1 << (depth - 5) and
                @abs(corner + high - 2 * @as(i32, around[m + 32])) < 1 << (depth - 5))
            {
                for (1..64) |i| {
                    const k: i32 = @intCast(i);
                    around[m - i] = @intCast(((64 - k) * corner + k * low + 32) >> 6);
                    around[m + i] = @intCast(((64 - k) * corner + k * high + 32) >> 6);
                }
                return;
            }
            const all = around.*;
            for (m - 2 * n + 1..m + 2 * n) |i| around[i] = @intCast((@as(u32, all[i - 1]) + 2 * @as(u32, all[i]) + all[i + 1] + 2) >> 2);
        }

        /// Rellena un bloque de `n`. `edges`: en la luz se funden los bordes con lo de fuera.
        pub fn guess(out: [*]T, stride: usize, n: usize, around: *const Around, mode: usize, edges: bool) void {
            @setRuntimeSafety(false);
            const m = middle;
            const up = around[m + 1 ..];
            const log: u5 = @intCast(@ctz(n));
            if (mode == 0) {
                const right: i32 = around[m + 1 + n];
                const low: i32 = around[m - 1 - n];
                for (0..n) |y| {
                    const left: i32 = around[m - 1 - y];
                    const j: i32 = @intCast(y);
                    const size: i32 = @intCast(n);
                    for (out[y * stride ..][0..n], 0..) |*o, x| {
                        const i: i32 = @intCast(x);
                        o.* = @intCast(((size - 1 - i) * left + (i + 1) * right + (size - 1 - j) * up[x] + (j + 1) * low + size) >> (log + 1));
                    }
                }
                return;
            }
            if (mode == 1) {
                var sum: u32 = @intCast(n);
                for (0..n) |i| sum += @as(u32, up[i]) + around[m - 1 - i];
                const v: T = @intCast(sum >> (log + 1));
                for (0..n) |y| @memset(out[y * stride ..][0..n], v);
                if (edges and n < 32) {
                    out[0] = @intCast((@as(u32, up[0]) + around[m - 1] + 2 * @as(u32, v) + 2) >> 2);
                    for (1..n) |i| {
                        out[i] = @intCast((@as(u32, up[i]) + 3 * @as(u32, v) + 2) >> 2);
                        out[i * stride] = @intCast((@as(u32, around[m - 1 - i]) + 3 * @as(u32, v) + 2) >> 2);
                    }
                }
                return;
            }
            const angle: i32 = codes.angles[mode];
            const tall = mode >= 18;
            // Lo de un lado, seguido de lo que le haga falta del otro.
            var room: [3 * 32 + 16]T = undefined;
            const from: usize = 32;
            for (0..2 * n + 1) |i| room[from + i] = if (tall) around[m + i] else around[m - i];
            if (angle < 0) {
                const back: i32 = codes.backs[mode - 11];
                const least = (@as(i32, @intCast(n)) * angle) >> 5;
                var k: i32 = -1;
                while (k >= least) : (k -= 1) {
                    const at: usize = @intCast((k * back + 128) >> 8);
                    room[@intCast(@as(i32, from) + k)] = if (tall) around[m - at] else around[m + at];
                }
            }
            var turned: [32 * 32]T = undefined;
            const to: [*]T = if (tall) out else &turned;
            const by = if (tall) stride else n;
            for (0..n) |y| {
                const shift = (@as(i32, @intCast(y)) + 1) * angle;
                const p = room[@intCast(@as(i32, from) + 1 + (shift >> 5))..];
                const part: i16 = @intCast(shift & 31);
                const row = to + y * by;
                if (part == 0) {
                    @memcpy(row[0..n], p[0..n]);
                } else if (n >= 8 and depth <= 10) {
                    var x: usize = 0;
                    while (x < n) : (x += 8) {
                        const U = @Vector(8, u16);
                        const a: U = @as(D, p[x..][0..8].*);
                        const b: U = @as(D, p[x + 1 ..][0..8].*);
                        const v = (a * @as(U, @splat(@intCast(32 - part))) + b * @as(U, @splat(@intCast(part))) + @as(U, @splat(16))) >> @splat(5);
                        row[x..][0..8].* = @as(D, @intCast(v));
                    }
                } else for (0..n) |x| {
                    row[x] = @intCast((@as(i32, 32 - part) * p[x] + @as(i32, part) * p[x + 1] + 16) >> 5);
                }
            }
            if (!tall) for (0..n) |y| for (0..n) |x| {
                out[y * stride + x] = turned[x * n + y];
            };
            if (angle == 0 and edges and n < 32) {
                const corner: i32 = around[m];
                const v: i32 = room[from + 1];
                for (0..n) |i| {
                    const other: i32 = if (tall) around[m - 1 - i] else around[m + 1 + i];
                    out[if (tall) i * stride else i] = clip(v + ((other - corner) >> 1));
                }
            }
        }

        // ------------------------------------------------- por otra imagen

        /// Un bloque de otra imagen con más precisión, movido una parte de punto. `taps` es
        /// ocho en la luz y cuatro en el color.
        pub fn move(comptime taps: usize, out: *[line * 64]i16, from: [*]const T, stride: usize, w: usize, h: usize, x: *const [taps]i8, y: *const [taps]i8) void {
            @setRuntimeSafety(false);
            const before = taps / 2 - 1;
            const wide = x[before] != 64;
            const tall = y[before] != 64;
            if (!wide and !tall) {
                for (0..h) |j| {
                    const p = from + j * stride;
                    var i: usize = 0;
                    while (i < w) : (i += 8) out[j * line + i ..][0..8].* = load(p + i) << @splat(14 - depth);
                }
                return;
            }
            if (!tall) return across(taps, out, from - before, stride, w, h, x, 1);
            if (!wide) return across(taps, out, from - before * stride, stride, w, h, y, stride);
            var room: [line * (64 + 7)]i16 = undefined;
            across(taps, &room, from - before * stride - before, stride, w, h + taps - 1, x, 1);
            for (0..h) |j| {
                var i: usize = 0;
                while (i < w) : (i += 8) {
                    var sum: W = @splat(0);
                    inline for (0..taps) |k| {
                        const v: V = room[(j + k) * line + i ..][0..8].*;
                        sum += @as(W, v) * @as(W, @as(V, @splat(y[k])));
                    }
                    out[j * line + i ..][0..8].* = @as(V, @truncate(sum >> @splat(6)));
                }
            }
        }

        inline fn across(comptime taps: usize, out: [*]i16, from: [*]const T, stride: usize, w: usize, h: usize, by: *const [taps]i8, step: usize) void {
            // Con ocho bits todo cabe en dieciséis.
            const S = if (depth == 8) V else W;
            var each: [taps]S = undefined;
            for (&each, by) |*e, b| e.* = @splat(b);
            for (0..h) |j| {
                const p = from + j * stride;
                var i: usize = 0;
                while (i < w) : (i += 8) {
                    var sum: S = @splat(0);
                    inline for (0..taps) |k| {
                        if (depth == 8) sum +%= load(p + i + k * step) *% each[k] else sum += @as(W, load(p + i + k * step)) * @as(W, @as(V, @intCast(each[k])));
                    }
                    out[j * line + i ..][0..8].* = if (depth == 8) sum else @as(V, @truncate(sum >> @splat(depth - 8)));
                }
            }
        }

        /// Pone `w` puntos aunque no lleguen a ocho.
        inline fn put(p: [*]T, v: V, w: usize) void {
            if (w >= 8) return store(p, v);
            const all: [8]T = @as(D, @intCast(@min(@max(v, @as(V, @splat(0))), @as(V, @splat(top)))));
            @memcpy(p[0..w], all[0..w]);
        }

        pub fn single(out: [*]T, stride: usize, a: [*]const i16, w: usize, h: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    const v: V = a[y * line + x ..][0..8].*;
                    put(out + y * stride + x, (v +| @as(V, @splat(1 << (13 - depth)))) >> @splat(14 - depth), w - x);
                }
            }
        }

        pub fn both(out: [*]T, stride: usize, a: [*]const i16, b: [*]const i16, w: usize, h: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    const u: V = a[y * line + x ..][0..8].*;
                    const v: V = b[y * line + x ..][0..8].*;
                    put(out + y * stride + x, (u +| v +| @as(V, @splat(1 << (14 - depth)))) >> @splat(15 - depth), w - x);
                }
            }
        }

        pub const Weight = struct { by: i32 = 1, plus: i32 = 0 };

        /// Con pesos dados. `shift` ya cuenta la precisión de más; sin `b`, de una sola.
        pub fn weighed(out: [*]T, stride: usize, a: [*]const i16, b: ?[*]const i16, w: usize, h: usize, shift: u5, one: Weight, two: Weight) void {
            @setRuntimeSafety(false);
            for (0..h) |y| for (0..w) |x| {
                const u = @as(i32, a[y * line + x]) * one.by;
                const v = if (b) |p|
                    (u + @as(i32, p[y * line + x]) * two.by + ((one.plus + two.plus + 1) << shift)) >> (shift + 1)
                else
                    ((u + (@as(i32, 1) << (shift - 1))) >> shift) + one.plus;
                out[y * stride + x] = clip(v);
            };
        }

        // ------------------------------------------------------------ junturas

        /// Suaviza cuatro puntos de juntura de la luz. `a` va a lo largo y `x` la cruza.
        pub fn soften(p: [*]T, a: usize, x: usize, most: i32, step: i32, keep: [2]bool) void {
            @setRuntimeSafety(false);
            const at = struct {
                inline fn at(q: [*]T, i: usize, k: isize, along: usize, over: usize) i32 {
                    const o: isize = k * @as(isize, @intCast(over));
                    return (q + i * along + @as(usize, @bitCast(o)))[0];
                }
            }.at;
            const bend = struct {
                inline fn bend(q: [*]T, i: usize, s: isize, along: usize, over: usize) i32 {
                    // Cuánto se curva cada lado.
                    const near: isize = if (s < 0) -1 else 0;
                    return @intCast(@abs(at(q, i, near + 2 * s, along, over) - 2 * at(q, i, near + s, along, over) + at(q, i, near, along, over)));
                }
            }.bend;
            const p0 = bend(p, 0, -1, a, x);
            const p3 = bend(p, 3, -1, a, x);
            const q0 = bend(p, 0, 1, a, x);
            const q3 = bend(p, 3, 1, a, x);
            if (p0 + q0 + p3 + q3 >= most) return;
            const strong = for ([2]usize{ 0, 3 }, [2]i32{ p0 + q0, p3 + q3 }) |i, d| {
                if (2 * d >= most >> 2) break false;
                const flat = @abs(at(p, i, -4, a, x) - at(p, i, -1, a, x)) + @abs(at(p, i, 0, a, x) - at(p, i, 3, a, x));
                if (flat >= most >> 3 or @abs(at(p, i, -1, a, x) - at(p, i, 0, a, x)) >= (5 * step + 1) >> 1) break false;
            } else true;
            const wide = [2]bool{ p0 + p3 < (most + (most >> 1)) >> 3, q0 + q3 < (most + (most >> 1)) >> 3 };
            for (0..4) |i| {
                var v: [8]i32 = undefined;
                const from = p + i * a - 4 * x;
                for (&v, 0..) |*o, k| o.* = from[k * x];
                if (strong) {
                    const c = 2 * step;
                    const now = [6]i32{
                        (2 * v[0] + 3 * v[1] + v[2] + v[3] + v[4] + 4) >> 3,
                        (v[1] + v[2] + v[3] + v[4] + 2) >> 2,
                        (v[1] + 2 * v[2] + 2 * v[3] + 2 * v[4] + v[5] + 4) >> 3,
                        (v[2] + 2 * v[3] + 2 * v[4] + 2 * v[5] + v[6] + 4) >> 3,
                        (v[3] + v[4] + v[5] + v[6] + 2) >> 2,
                        (v[3] + v[4] + v[5] + 3 * v[6] + 2 * v[7] + 4) >> 3,
                    };
                    for (now, 1..) |n, k| if (!keep[(k - 1) / 3]) {
                        from[k * x] = @intCast(std.math.clamp(n, v[k] - c, v[k] + c));
                    };
                    continue;
                }
                var d = (9 * (v[4] - v[3]) - 3 * (v[5] - v[2]) + 8) >> 4;
                if (@abs(d) >= step * 10) continue;
                d = std.math.clamp(d, -step, step);
                if (!keep[0]) {
                    from[3 * x] = clip(v[3] + d);
                    if (wide[0]) from[2 * x] = clip(v[2] + std.math.clamp((((v[1] + v[3] + 1) >> 1) - v[2] + d) >> 1, -(step >> 1), step >> 1));
                }
                if (!keep[1]) {
                    from[4 * x] = clip(v[4] - d);
                    if (wide[1]) from[5 * x] = clip(v[5] + std.math.clamp((((v[6] + v[4] + 1) >> 1) - v[5] - d) >> 1, -(step >> 1), step >> 1));
                }
            }
        }

        /// Lo mismo para dos puntos de color.
        pub fn softenColor(p: [*]T, a: usize, x: usize, step: i32, keep: [2]bool) void {
            @setRuntimeSafety(false);
            for (0..2) |i| {
                const from = p + i * a - 2 * x;
                const v = [4]i32{ from[0], from[x], from[2 * x], from[3 * x] };
                const d = std.math.clamp((((v[2] - v[1]) << 2) + v[0] - v[3] + 4) >> 3, -step, step);
                if (!keep[0]) from[x] = clip(v[1] + d);
                if (!keep[1]) from[2 * x] = clip(v[2] - d);
            }
        }

        // ---------------------------------------------------- lo que quede

        /// Corrige según el tono en el que cae cada punto.
        pub fn byTone(out: [*]T, from: [*]const T, stride: usize, w: usize, h: usize, first: usize, plus: *const [4]i16) void {
            @setRuntimeSafety(false);
            var table: [32]i16 = @splat(0);
            for (plus, 0..) |v, k| table[(first + k) & 31] = v;
            for (0..h) |y| for (out[y * stride ..][0..w], from[y * stride ..][0..w]) |*o, v| {
                o.* = clip(@as(i32, v) + table[v >> (depth - 5)]);
            };
        }

        /// Corrige según si cada punto sobresale o se hunde entre dos vecinos.
        pub fn byShape(out: [*]T, from: [*]const T, stride: usize, w: usize, h: usize, step: usize, plus: *const [4]i16) void {
            @setRuntimeSafety(false);
            // Valle, media bajada, media subida y pico.
            const table = [5]i16{ plus[0], plus[1], 0, plus[2], plus[3] };
            for (0..h) |y| {
                const p = from + y * stride;
                const q = out + y * stride;
                var x: usize = 0;
                while (x + 8 <= w) : (x += 8) {
                    const v = load(p + x);
                    const a = load(p + x - step);
                    const b = load(p + x + step);
                    const one: V = @splat(1);
                    const none: V = @splat(0);
                    const side = @select(i16, v > a, one, none) - @select(i16, v < a, one, none) + @select(i16, v > b, one, none) - @select(i16, v < b, one, none);
                    var sum = v;
                    inline for (.{ -2, -1, 1, 2 }, .{ 0, 1, 3, 4 }) |s, k| sum += @select(i16, side == @as(V, @splat(s)), @as(V, @splat(table[k])), none);
                    store(q + x, sum);
                }
                while (x < w) : (x += 1) {
                    const v: i32 = p[x];
                    const a: i32 = (p + x - step)[0];
                    const b: i32 = p[x + step];
                    const side = std.math.sign(v - a) + std.math.sign(v - b);
                    q[x] = clip(v + table[@intCast(side + 2)]);
                }
            }
        }
    };
}
