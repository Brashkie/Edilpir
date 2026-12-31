//! Las cuentas del vídeo H.264 que se hacen con los puntos de la imagen: adivinar un bloque
//! por lo que lo rodea o por otra imagen, sumarle lo que falta y suavizar las junturas.
//!
//! Aquí no se lee nada del archivo. Quien llama asegura que todo cae dentro de los planos, y
//! por eso se calcula sin comprobar cada índice: es donde se va el tiempo. Todo está
//! hecho para puntos de ocho y de diez bits.

const std = @import("std");

/// Un plano de una imagen: luz, o uno de los dos de color.
pub fn Plane(comptime T: type) type {
    return struct {
        data: []T,
        stride: usize,
        width: usize,
        height: usize,

        pub fn at(p: *const @This(), x: usize, y: usize) [*]T {
            return p.data.ptr + y * p.stride + x;
        }
    };
}

/// Los vecinos que ya están hechos.
pub const Around = struct {
    left: bool,
    up: bool,
    corner: bool,
    right: bool,
    /// Si a la izquierda solo se puede mirar media, cuál.
    halves: ?[2]bool = null,
};

/// Hacia dónde se copiaron los vecinos.
pub const Way = enum {
    none,
    down,
    across,

    pub fn of(mode: u8) Way {
        return if (mode == 0) .down else if (mode == 1) .across else .none;
    }
};

/// Cuánto cuenta una imagen y cuánto se le suma.
pub const Weight = struct { by: i32 = 1, plus: i32 = 0 };

pub fn turn4(r: [4]@Vector(4, i32)) [4]@Vector(4, i32) {
    var out: [4]@Vector(4, i32) = undefined;
    inline for (0..4) |i| out[i] = .{ r[0][i], r[1][i], r[2][i], r[3][i] };
    return out;
}

/// Sumas y restas de las dieciséis medias de un cuadro, por filas y por columnas. Hacerlo dos
/// veces multiplica por dieciséis.
pub fn sums(m: *[16]i32) void {
    inline for (.{ [2]usize{ 1, 4 }, [2]usize{ 4, 1 } }) |by| {
        for (0..4) |line| {
            const at = line * by[1];
            const x = [4]i32{ m[at], m[at + by[0]], m[at + 2 * by[0]], m[at + 3 * by[0]] };
            m[at] = x[0] +% x[1] +% x[2] +% x[3];
            m[at + by[0]] = x[0] +% x[1] -% x[2] -% x[3];
            m[at + 2 * by[0]] = x[0] -% x[1] -% x[2] +% x[3];
            m[at + 3 * by[0]] = x[0] -% x[1] +% x[2] -% x[3];
        }
    }
}

/// Lo mismo con las cuatro de un color.
pub fn sums2(m: [4]i32) [4]i32 {
    return .{ m[0] +% m[1] +% m[2] +% m[3], m[0] -% m[1] +% m[2] -% m[3], m[0] +% m[1] -% m[2] -% m[3], m[0] -% m[1] -% m[2] +% m[3] };
}

/// Los bloques son de cuatro, ocho o dieciséis puntos de lado.
fn Line(comptime n: usize, comptime T: type) type {
    return @Vector(n, T);
}

inline fn six(comptime n: usize, comptime T: type, v: [6]Line(n, T)) Line(n, T) {
    return v[0] + v[5] - (v[1] + v[4]) * @as(Line(n, T), @splat(5)) + (v[2] + v[3]) * @as(Line(n, T), @splat(20));
}

const alphas = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 17, 20, 22, 25, 28, 32, 36, 40, 45, 50, 56, 63, 71, 80, 90, 101, 113, 127, 144, 162, 182, 203, 226, 255, 255 };
const betas = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18 };
const limits = [3][52]u8{
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 5, 5, 6, 7, 8, 8, 10, 11, 12, 13, 15, 17 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13, 14, 16, 18, 20, 23, 25 },
};

pub fn Pixels(comptime depth: comptime_int) type {
    return struct {
        pub const T = if (depth == 8) u8 else u16;
        const top: comptime_int = (1 << depth) - 1;
        const half: comptime_int = 1 << (depth - 1);
        /// Lo que vale aquí un paso de los de ocho bits.
        const unit: comptime_int = 1 << (depth - 8);
        /// Con más de ocho bits, los filtros no caben en dieciséis si los puntos no se
        /// centran en el cero. Como sus pesos suman lo que luego se divide, al final basta
        /// con devolver lo que se quitó.
        const lift: comptime_int = if (depth == 8) 0 else half;

        fn clip(x: i32) T {
            return @intCast(std.math.clamp(x, 0, top));
        }

        inline fn near(comptime n: usize, p: [*]const T) Line(n, i16) {
            return load(n, p) - @as(Line(n, i16), @splat(lift));
        }

        inline fn put(comptime n: usize, p: [*]T, v: Line(n, i16)) void {
            store(n, p, v + @as(Line(n, i16), @splat(lift)));
        }

        inline fn load(comptime n: usize, p: [*]const T) Line(n, i16) {
            const v: @Vector(n, T) = p[0..n].*;
            return if (depth == 8) v else @bitCast(v);
        }

        inline fn store(comptime n: usize, p: [*]T, v: Line(n, i16)) void {
            const zero: Line(n, i16) = @splat(0);
            const most: Line(n, i16) = @splat(top);
            const out: @Vector(n, T) = @intCast(@min(@max(v, zero), most));
            p[0..n].* = out;
        }

        // ---------------------------------------------------------- lo que falta

        /// Deshace la transformada de 4x4 y suma el resultado.
        pub fn add4(out: [*]T, stride: usize, c: *const [16]i32) void {
            @setRuntimeSafety(false);
            const V = @Vector(4, i32);
            const one: @Vector(4, u5) = @splat(1);
            var r: [4]V = .{ c[0..4].*, c[4..8].*, c[8..12].*, c[12..16].* };
            inline for (0..2) |_| {
                // Por filas, y la segunda vez por columnas: cada vez se da la vuelta.
                r = turn4(r);
                const a = r[0] +% r[2];
                const b = r[0] -% r[2];
                const d = (r[1] >> one) -% r[3];
                const e = r[1] +% (r[3] >> one);
                r = .{ a +% e, b +% d, b -% d, a -% e };
            }
            for (r, 0..) |v, y| {
                const p = out + y * stride;
                const old: @Vector(4, T) = p[0..4].*;
                const sum = @as(V, old) +% ((v +% @as(V, @splat(32))) >> @splat(6));
                const all: @Vector(4, T) = @intCast(@min(@max(sum, @as(V, @splat(0))), @as(V, @splat(top))));
                p[0..4].* = all;
            }
        }

        /// Lo mismo cuando solo hay un valor medio.
        pub fn addFlat(comptime n: usize, out: [*]T, stride: usize, value: i32) void {
            @setRuntimeSafety(false);
            const by: Line(n, i16) = @splat(@intCast(std.math.clamp((value +% 32) >> 6, -top - 1, top + 1)));
            for (0..n) |y| store(n, out + y * stride, load(n, out + y * stride) + by);
        }

        /// Lo que falta sin transformar, como va en los vídeos sin pérdida. Si el bloque se
        /// adivinó copiando de arriba o de la izquierda, cada punto se suma al de al lado.
        pub fn addBare(comptime n: usize, out: [*]T, stride: usize, c: *const [n * n]i32, way: Way) void {
            @setRuntimeSafety(false);
            for (0..n) |y| for (0..n) |x| {
                const p = out + y * stride + x;
                // Los vecinos de los de 8x8 se suavizan: el primero parte de lo adivinado.
                const from: [*]T = switch (way) {
                    .none => p,
                    .down => if (n == 4 or y > 0) p - stride else p,
                    .across => if (n == 4 or x > 0) p - 1 else p,
                };
                p[0] = clip(@as(i32, from[0]) +% c[y * n + x]);
            };
        }

        /// Y de 8x8.
        pub fn add8(out: [*]T, stride: usize, c: *const [64]i32) void {
            @setRuntimeSafety(false);
            const V = @Vector(8, i32);
            var r: [8]V = undefined;
            for (&r, 0..) |*v, i| v.* = c[i * 8 ..][0..8].*;
            inline for (0..2) |_| {
                var t: [8]V = undefined;
                inline for (0..8) |i| {
                    var column: [8]i32 = undefined;
                    inline for (0..8) |k| column[k] = r[k][i];
                    t[i] = column;
                }
                const h = struct {
                    inline fn h(v: V, comptime n: u5) V {
                        return v >> @splat(n);
                    }
                }.h;
                const a0 = t[0] +% t[4];
                const a2 = t[0] -% t[4];
                const a4 = h(t[2], 1) -% t[6];
                const a6 = t[2] +% h(t[6], 1);
                const b0 = a0 +% a6;
                const b2 = a2 +% a4;
                const b4 = a2 -% a4;
                const b6 = a0 -% a6;
                const a1 = t[5] -% t[3] -% t[7] -% h(t[7], 1);
                const a3 = t[1] +% t[7] -% t[3] -% h(t[3], 1);
                const a5 = t[7] -% t[1] +% t[5] +% h(t[5], 1);
                const a7 = t[3] +% t[5] +% t[1] +% h(t[1], 1);
                const b1 = a1 +% h(a7, 2);
                const b7 = a7 -% h(a1, 2);
                const b3 = a3 +% h(a5, 2);
                const b5 = h(a3, 2) -% a5;
                r = .{ b0 +% b7, b2 +% b5, b4 +% b3, b6 +% b1, b6 -% b1, b4 -% b3, b2 -% b5, b0 -% b7 };
            }
            for (r, 0..) |v, y| {
                const p = out + y * stride;
                const old: @Vector(8, T) = p[0..8].*;
                const sum = @as(V, old) +% ((v +% @as(V, @splat(32))) >> @splat(6));
                const all: @Vector(8, T) = @intCast(@min(@max(sum, @as(V, @splat(0))), @as(V, @splat(top))));
                p[0..8].* = all;
            }
        }

        // ----------------------------------------------- adivinar por los vecinos

        /// Un bloque de 4x4. `mode` es el de la norma, de 0 a 8.
        pub fn guess4(out: [*]T, stride: usize, mode: u8, has: Around) void {
            // De abajo a la izquierda, por la esquina, hasta arriba a la derecha.
            var e: [13]i32 = @splat(half);
            if (has.left) for (0..4) |i| {
                e[3 - i] = (out + i * stride - 1)[0];
            };
            if (has.corner) e[4] = (out - stride - 1)[0];
            if (has.up) {
                for (0..4) |i| e[5 + i] = (out - stride + i)[0];
                for (0..4) |i| e[9 + i] = if (has.right) (out - stride + 4 + i)[0] else e[8];
            }
            guess(4, out, stride, mode, has, &e);
        }

        /// Uno de 8x8: los vecinos se suavizan antes.
        pub fn guess8(out: [*]T, stride: usize, mode: u8, has: Around) void {
            var raw: [25]i32 = @splat(half);
            if (has.left) for (0..8) |i| {
                raw[7 - i] = (out + i * stride - 1)[0];
            };
            if (has.corner) raw[8] = (out - stride - 1)[0];
            if (has.up) {
                for (0..8) |i| raw[9 + i] = (out - stride + i)[0];
                for (0..8) |i| raw[17 + i] = if (has.right) (out - stride + 8 + i)[0] else raw[16];
            }
            var e = raw;
            if (has.left) {
                for (1..7) |i| e[i] = (raw[i - 1] + 2 * raw[i] + raw[i + 1] + 2) >> 2;
                e[0] = (raw[1] + 3 * raw[0] + 2) >> 2;
                e[7] = if (has.corner) (raw[6] + 2 * raw[7] + raw[8] + 2) >> 2 else (raw[6] + 3 * raw[7] + 2) >> 2;
            }
            if (has.corner) {
                e[8] = if (has.left and has.up) (raw[7] + 2 * raw[8] + raw[9] + 2) >> 2 else if (has.up) (3 * raw[8] + raw[9] + 2) >> 2 else if (has.left) (3 * raw[8] + raw[7] + 2) >> 2 else raw[8];
            }
            if (has.up) {
                for (10..24) |i| e[i] = (raw[i - 1] + 2 * raw[i] + raw[i + 1] + 2) >> 2;
                e[9] = if (has.corner) (raw[8] + 2 * raw[9] + raw[10] + 2) >> 2 else (3 * raw[9] + raw[10] + 2) >> 2;
                e[24] = (raw[23] + 3 * raw[24] + 2) >> 2;
            }
            guess(8, out, stride, mode, has, &e);
        }

        /// `e` son los vecinos en una tira: `e[n]` es la esquina, antes van los de la izquierda, de
        /// abajo arriba, y después los de arriba y los de más a la derecha.
        fn guess(comptime n: usize, out: [*]T, stride: usize, mode: u8, has: Around, e: *const [3 * n + 1]i32) void {
            @setRuntimeSafety(false);
            const two = struct {
                fn two(v: *const [3 * n + 1]i32, i: usize) T {
                    return @intCast((v[i] + v[i + 1] + 1) >> 1);
                }
            }.two;
            const three = struct {
                /// Centrado en `i`.
                fn three(v: *const [3 * n + 1]i32, i: usize) T {
                    const last = v[@min(i + 1, 3 * n)];
                    return @intCast((v[i - 1] + 2 * v[i] + last + 2) >> 2);
                }
            }.three;
            switch (mode) {
                0 => for (0..n) |y| for (0..n) |x| {
                    out[y * stride + x] = @intCast(e[n + 1 + x]);
                },
                1 => for (0..n) |y| @memset(out[y * stride ..][0..n], @intCast(e[n - 1 - y])),
                3 => for (0..n) |y| for (0..n) |x| {
                    out[y * stride + x] = three(e, n + 2 + x + y);
                },
                4 => for (0..n) |y| for (0..n) |x| {
                    out[y * stride + x] = three(e, n + x - y);
                },
                5 => for (0..n) |y| for (0..n) |x| {
                    const z = 2 * @as(i32, @intCast(x)) - @as(i32, @intCast(y));
                    const i = n + x - y / 2;
                    out[y * stride + x] = if (z >= 0 and @mod(z, 2) == 0) two(e, i) else if (z >= -1) three(e, if (z == -1) n else i) else three(e, n + 1 + 2 * x - y);
                },
                6 => for (0..n) |y| for (0..n) |x| {
                    const z = 2 * @as(i32, @intCast(y)) - @as(i32, @intCast(x));
                    out[y * stride + x] = if (z >= 0 and @mod(z, 2) == 0) two(e, n - 1 - (y - x / 2)) else if (z >= -1) three(e, if (z == -1) n else n - (y - x / 2)) else three(e, n - 1 + x - 2 * y);
                },
                7 => for (0..n) |y| for (0..n) |x| {
                    const i = n + 1 + x + y / 2;
                    out[y * stride + x] = if (y % 2 == 0) two(e, i) else three(e, i + 1);
                },
                8 => for (0..n) |y| for (0..n) |x| {
                    const z = x + 2 * y;
                    out[y * stride + x] = if (z > 2 * n - 3) @intCast(e[0]) else if (z == 2 * n - 3) @intCast((e[1] + 3 * e[0] + 2) >> 2) else if (z % 2 == 0) two(e, n - 2 - y - x / 2) else three(e, n - 2 - y - x / 2);
                },
                else => {
                    var sum: i32 = 0;
                    if (has.left) for (e[0..n]) |v| {
                        sum += v;
                    };
                    if (has.up) for (e[n + 1 ..][0..n]) |v| {
                        sum += v;
                    };
                    const side: i32 = n / 2;
                    const mean: i32 = if (has.left and has.up) @divTrunc(sum + 2 * side, 4 * side) else if (has.left or has.up) @divTrunc(sum + side, 2 * side) else half;
                    for (0..n) |y| @memset(out[y * stride ..][0..n], @intCast(mean));
                },
            }
        }

        /// La luz de un macrobloque entero: 0 de arriba, 1 de la izquierda, 2 la media y 3 un plano
        /// inclinado.
        pub fn guess16(out: [*]T, stride: usize, mode: u8, has: Around) void {
            @setRuntimeSafety(false);
            switch (mode) {
                0 => for (0..16) |y| {
                    out[y * stride ..][0..16].* = (out - stride)[0..16].*;
                },
                1 => for (0..16) |y| @memset(out[y * stride ..][0..16], (out + y * stride - 1)[0]),
                3 => slope(16, out, stride),
                else => {
                    var sum: u32 = 0;
                    if (has.up) for ((out - stride)[0..16]) |v| {
                        sum += v;
                    };
                    if (has.left) for (0..16) |y| {
                        sum += (out + y * stride - 1)[0];
                    };
                    const mean: u32 = if (has.up and has.left) (sum + 16) >> 5 else if (has.up or has.left) (sum + 8) >> 4 else half;
                    for (0..16) |y| @memset(out[y * stride ..][0..16], @intCast(mean));
                },
            }
        }

        /// El color de un macrobloque: 0 la media de cada cuarto, 1 de la izquierda, 2 de arriba y 3
        /// un plano inclinado.
        pub fn guessColor(out: [*]T, stride: usize, mode: u8, has: Around) void {
            @setRuntimeSafety(false);
            switch (mode) {
                1 => for (0..8) |y| @memset(out[y * stride ..][0..8], (out + y * stride - 1)[0]),
                2 => for (0..8) |y| {
                    out[y * stride ..][0..8].* = (out - stride)[0..8].*;
                },
                3 => slope(8, out, stride),
                else => {
                    var up: [2]u32 = @splat(0);
                    var left: [2]u32 = @splat(0);
                    const beside: [2]bool = has.halves orelse @splat(has.left);
                    for (0..8) |i| {
                        if (has.up) up[i / 4] += (out - stride + i)[0];
                        if (beside[i / 4]) left[i / 4] += (out + i * stride - 1)[0];
                    }
                    for (0..2) |y| for (0..2) |x| {
                        // En las esquinas de fuera se prefiere un lado.
                        const both = has.up and beside[y] and x == y;
                        const above = if (x > y) has.up else has.up and !beside[y];
                        const mean: u32 = if (both) (up[x] + left[y] + 4) >> 3 else if (above or (x == y and has.up)) (up[x] + 2) >> 2 else if (beside[y]) (left[y] + 2) >> 2 else if (has.up) (up[x] + 2) >> 2 else half;
                        for (0..4) |k| @memset(out[(y * 4 + k) * stride + x * 4 ..][0..4], @intCast(mean));
                    };
                },
            }
        }

        fn slope(comptime n: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const side = n / 2;
            var h: i32 = 0;
            var v: i32 = 0;
            const up = out - stride;
            for (0..side) |i| {
                const by: i32 = @intCast(i + 1);
                const low: [*]const T = if (i == side - 1) up - 1 else up + (side - 2 - i);
                h += by * (@as(i32, up[side + i]) - low[0]);
                const high: [*]const T = if (i == side - 1) up - 1 else out + (side - 2 - i) * stride - 1;
                v += by * (@as(i32, (out + (side + i) * stride - 1)[0]) - high[0]);
            }
            const b = if (n == 16) (5 * h + 32) >> 6 else (34 * h + 32) >> 6;
            const c = if (n == 16) (5 * v + 32) >> 6 else (34 * v + 32) >> 6;
            const a = 16 * (@as(i32, (out + (n - 1) * stride - 1)[0]) + up[n - 1]);
            const middle: i32 = side - 1;
            for (0..n) |y| for (0..n) |x| {
                out[y * stride + x] = clip((a + b * (@as(i32, @intCast(x)) - middle) + c * (@as(i32, @intCast(y)) - middle) + 16) >> 5);
            };
        }

        // -------------------------------------------- adivinar por otra imagen

        /// Sitio para un macrobloque con lo que se necesita alrededor.
        const Room = [24 * 24]T;

        /// Los puntos de un plano desde `(x, y)`, que puede caer fuera: allí se repite el borde.
        fn window(p: *const Plane(T), x: i32, y: i32, w: usize, h: usize, room: *Room) struct { [*]const T, usize } {
            @setRuntimeSafety(false);
            if (x >= 0 and y >= 0 and x + @as(i32, @intCast(w)) <= p.width and y + @as(i32, @intCast(h)) <= p.height) return .{ p.at(@intCast(x), @intCast(y)), p.stride };
            const right: i32 = @intCast(p.width - 1);
            const low: i32 = @intCast(p.height - 1);
            for (0..h) |j| {
                const row = p.data[@as(usize, @intCast(std.math.clamp(y + @as(i32, @intCast(j)), 0, low))) * p.stride ..][0..p.width];
                for (room[j * 24 ..][0..w], 0..) |*o, i| o.* = row[@intCast(std.math.clamp(x + @as(i32, @intCast(i)), 0, right))];
            }
            return .{ room, 24 };
        }

        /// Copia la luz que hay en `p` alrededor de `(x, y)`, en cuartos de punto.
        pub fn moveLight(p: *const Plane(T), x: i32, y: i32, w: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            var room: Room = undefined;
            const dx: u32 = @intCast(x & 3);
            const dy: u32 = @intCast(y & 3);
            // Fuera del todo ya no cambia: así ninguna cuenta se sale.
            const wide: i32 = @intCast(p.width);
            const tall: i32 = @intCast(p.height);
            const gx = std.math.clamp(x >> 2, -40, wide + 40);
            const gy = std.math.clamp(y >> 2, -40, tall + 40);
            const from, const step = window(p, gx - 2, gy - 2, w + 5, h + 5, &room);
            const at = from + 2 * step + 2;
            switch (w) {
                inline 4, 8, 16 => |n| light(n, at, step, dx, dy, h, out, stride),
                else => unreachable,
            }
        }

        fn light(comptime n: usize, from: [*]const T, step: usize, dx: u32, dy: u32, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            if (dx == 0 and dy == 0) {
                for (0..h) |y| out[y * stride ..][0..n].* = from[y * step ..][0..n].*;
                return;
            }
            var one: [16 * 16]T align(16) = undefined;
            const middle = dx == 2 or dy == 2;
            if (dy == 0) {
                across(n, from, step, h, out, stride);
                if (dx != 2) mix(n, out, stride, from + dx / 2, step, h);
            } else if (dx == 0) {
                down(n, from, step, h, out, stride);
                if (dy != 2) mix(n, out, stride, from + dy / 2 * step, step, h);
            } else if (middle) {
                center(n, from, step, h, out, stride);
                if (dx == 2 and dy != 2) {
                    across(n, from + dy / 2 * step, step, h, &one, 16);
                    mix(n, out, stride, &one, 16, h);
                } else if (dy == 2 and dx != 2) {
                    down(n, from + dx / 2, step, h, &one, 16);
                    mix(n, out, stride, &one, 16, h);
                }
            } else {
                across(n, from + dy / 2 * step, step, h, out, stride);
                down(n, from + dx / 2, step, h, &one, 16);
                mix(n, out, stride, &one, 16, h);
            }
        }

        fn across(comptime n: usize, from: [*]const T, step: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const p = from + y * step;
                const v = six(n, i16, .{ near(n, p - 2), near(n, p - 1), near(n, p), near(n, p + 1), near(n, p + 2), near(n, p + 3) });
                put(n, out + y * stride, (v + @as(Line(n, i16), @splat(16))) >> @splat(5));
            }
        }

        fn down(comptime n: usize, from: [*]const T, step: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            var v: [6]Line(n, i16) = undefined;
            for (v[0..5], 0..) |*o, i| o.* = near(n, from + i * step - 2 * step);
            for (0..h) |y| {
                v[5] = near(n, from + (y + 3) * step);
                put(n, out + y * stride, (six(n, i16, v) + @as(Line(n, i16), @splat(16))) >> @splat(5));
                inline for (0..5) |i| v[i] = v[i + 1];
            }
        }

        fn center(comptime n: usize, from: [*]const T, step: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            var v: [6]Line(n, i32) = undefined;
            const row = struct {
                inline fn row(p: [*]const T) Line(n, i32) {
                    return six(n, i16, .{ near(n, p - 2), near(n, p - 1), near(n, p), near(n, p + 1), near(n, p + 2), near(n, p + 3) });
                }
            }.row;
            for (v[0..5], 0..) |*o, i| o.* = row(from + i * step - 2 * step);
            for (0..h) |y| {
                v[5] = row(from + (y + 3) * step);
                const sum = (six(n, i32, v) + @as(Line(n, i32), @splat(512))) >> @splat(10);
                put(n, out + y * stride, @intCast(sum));
                inline for (0..5) |i| v[i] = v[i + 1];
            }
        }

        /// La media de dos bloques, en el primero.
        pub fn mix(comptime n: usize, out: [*]T, stride: usize, other: [*]const T, step: usize, h: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const a = load(n, out + y * stride);
                const b = load(n, other + y * step);
                store(n, out + y * stride, (a + b + @as(Line(n, i16), @splat(1))) >> @splat(1));
            }
        }

        /// Lo mismo con el color, que va en octavos de punto.
        pub fn moveColor(p: *const Plane(T), x: i32, y: i32, w: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            var room: Room = undefined;
            const wide: i32 = @intCast(p.width);
            const tall: i32 = @intCast(p.height);
            const from, const step = window(p, std.math.clamp(x >> 3, -40, wide + 40), std.math.clamp(y >> 3, -40, tall + 40), w + 1, h + 1, &room);
            const dx: i16 = @intCast(x & 7);
            const dy: i16 = @intCast(y & 7);
            switch (w) {
                inline 2, 4, 8 => |n| {
                    const L = Line(n, i16);
                    const a: L = @splat((8 - dx) * (8 - dy));
                    const b: L = @splat(dx * (8 - dy));
                    const c: L = @splat((8 - dx) * dy);
                    const d: L = @splat(dx * dy);
                    for (0..h) |j| {
                        const q = from + j * step;
                        const sum = near(n, q) * a + near(n, q + 1) * b + near(n, q + step) * c + near(n, q + step + 1) * d;
                        put(n, out + j * stride, (sum + @as(L, @splat(32))) >> @splat(6));
                    }
                },
                else => unreachable,
            }
        }

        pub fn weigh(out: [*]T, stride: usize, w: usize, h: usize, shift: u5, by: Weight) void {
            @setRuntimeSafety(false);
            const round: i32 = if (shift > 0) @as(i32, 1) << (shift - 1) else 0;
            for (0..h) |y| for (out[y * stride ..][0..w]) |*p| {
                p.* = clip(((@as(i32, p.*) * by.by + round) >> shift) + by.plus * unit);
            };
        }

        pub fn weighBoth(out: [*]T, stride: usize, other: [*]const T, step: usize, w: usize, h: usize, shift: u5, by: [2]Weight) void {
            @setRuntimeSafety(false);
            const round = @as(i32, 1) << shift;
            const plus = ((by[0].plus + by[1].plus) * unit + 1) >> 1;
            for (0..h) |y| for (out[y * stride ..][0..w], other[y * step ..][0..w]) |*p, q| {
                p.* = clip(((@as(i32, p.*) * by[0].by + @as(i32, q) * by[1].by + round) >> (shift + 1)) + plus);
            };
        }

        // -------------------------------------------------------------- junturas

        /// Suaviza una juntura entera: `step` va de un lado a otro y `along` a lo largo. Cada fuerza,
        /// de 0 a 4, vale para `run` puntos seguidos.
        pub fn seam(out: [*]T, step: usize, along: usize, run: usize, forces: *const [4]u8, qp: i32, plus: [2]i32, color: bool) void {
            @setRuntimeSafety(false);
            const a: usize = @intCast(std.math.clamp(qp + plus[0], 0, 51));
            const b: usize = @intCast(std.math.clamp(qp + plus[1], 0, 51));
            const alpha = @as(i32, alphas[a]) * unit;
            const beta = @as(i32, betas[b]) * unit;
            if (alpha == 0 or beta == 0) return;
            for (forces, 0..) |force, k| {
                if (force == 0) continue;
                for (0..run) |i| {
                    const at = out + (k * run + i) * along;
                    const p0: i32 = (at - step)[0];
                    const p1: i32 = (at - 2 * step)[0];
                    const q0: i32 = at[0];
                    const q1: i32 = (at + step)[0];
                    if (@abs(p0 - q0) >= alpha or @abs(p1 - p0) >= beta or @abs(q1 - q0) >= beta) continue;
                    if (color) {
                        if (force == 4) {
                            (at - step)[0] = @intCast((2 * p1 + p0 + q1 + 2) >> 2);
                            at[0] = @intCast((2 * q1 + q0 + p1 + 2) >> 2);
                        } else {
                            const most = @as(i32, limits[force - 1][a]) * unit + 1;
                            const by = std.math.clamp((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3, -most, most);
                            (at - step)[0] = clip(p0 + by);
                            at[0] = clip(q0 - by);
                        }
                        continue;
                    }
                    const p2: i32 = (at - 3 * step)[0];
                    const q2: i32 = (at + 2 * step)[0];
                    const smooth = [2]bool{ @abs(p2 - p0) < beta, @abs(q2 - q0) < beta };
                    if (force == 4) {
                        const close = @abs(p0 - q0) < (alpha >> 2) + 2;
                        if (close and smooth[0]) {
                            const p3: i32 = (at - 4 * step)[0];
                            (at - step)[0] = @intCast((p2 + 2 * p1 + 2 * p0 + 2 * q0 + q1 + 4) >> 3);
                            (at - 2 * step)[0] = @intCast((p2 + p1 + p0 + q0 + 2) >> 2);
                            (at - 3 * step)[0] = @intCast((2 * p3 + 3 * p2 + p1 + p0 + q0 + 4) >> 3);
                        } else (at - step)[0] = @intCast((2 * p1 + p0 + q1 + 2) >> 2);
                        if (close and smooth[1]) {
                            const q3: i32 = (at + 3 * step)[0];
                            at[0] = @intCast((q2 + 2 * q1 + 2 * q0 + 2 * p0 + p1 + 4) >> 3);
                            (at + step)[0] = @intCast((q2 + q1 + q0 + p0 + 2) >> 2);
                            (at + 2 * step)[0] = @intCast((2 * q3 + 3 * q2 + q1 + q0 + p0 + 4) >> 3);
                        } else at[0] = @intCast((2 * q1 + q0 + p1 + 2) >> 2);
                        continue;
                    }
                    const least = @as(i32, limits[force - 1][a]) * unit;
                    const most = least + @intFromBool(smooth[0]) + @intFromBool(smooth[1]);
                    const by = std.math.clamp((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3, -most, most);
                    if (smooth[0]) (at - 2 * step)[0] = @intCast(p1 + std.math.clamp((p2 + ((p0 + q0 + 1) >> 1) - 2 * p1) >> 1, -least, least));
                    if (smooth[1]) (at + step)[0] = @intCast(q1 + std.math.clamp((q2 + ((p0 + q0 + 1) >> 1) - 2 * q1) >> 1, -least, least));
                    (at - step)[0] = clip(p0 + by);
                    at[0] = clip(q0 - by);
                }
            }
        }
    };
}
