//! Las cuentas que deshacen los valores guardados de AV1 y dan lo que hay que sumar a lo
//! adivinado. Van por filas y luego por columnas, varias a la vez.

const std = @import("std");
const codes = @import("codes1.zig");
const blocks = @import("blocks1.zig");
const cross = @import("pixels9.zig").cross;

const Kind = enum { cosine, sine, same };

/// Qué se hace con las filas y con las columnas, y si salen del revés.
const Plan = struct { row: Kind, column: Kind, over: bool = false, down: bool = false };
const plans: [16]Plan = .{
    .{ .row = .cosine, .column = .cosine },
    .{ .row = .cosine, .column = .sine },
    .{ .row = .sine, .column = .cosine },
    .{ .row = .sine, .column = .sine },
    .{ .row = .cosine, .column = .sine, .down = true },
    .{ .row = .sine, .column = .cosine, .over = true },
    .{ .row = .sine, .column = .sine, .over = true, .down = true },
    .{ .row = .sine, .column = .sine, .over = true },
    .{ .row = .sine, .column = .sine, .down = true },
    .{ .row = .same, .column = .same },
    .{ .row = .same, .column = .cosine },
    .{ .row = .cosine, .column = .same },
    .{ .row = .same, .column = .sine },
    .{ .row = .sine, .column = .same },
    .{ .row = .same, .column = .sine, .down = true },
    .{ .row = .sine, .column = .same, .over = true },
};

fn cosine(comptime angle: comptime_int) comptime_int {
    const a = @mod(angle, 256);
    if (a <= 64) return codes.cos128_lookup[a];
    if (a <= 128) return -@as(comptime_int, codes.cos128_lookup[128 - a]);
    if (a <= 192) return -@as(comptime_int, codes.cos128_lookup[a - 128]);
    return codes.cos128_lookup[256 - a];
}

fn mirrored(comptime bits: comptime_int, comptime x: comptime_int) comptime_int {
    var out = 0;
    for (0..bits) |i| out += ((x >> i) & 1) << (bits - 1 - i);
    return out;
}

/// `M` es lo que ocupa cada valor y `reach` hasta dónde puede llegar, en bits.
fn Turns(comptime M: type, comptime lanes: comptime_int, comptime reach: comptime_int) type {
    return struct {
        const V = @Vector(lanes, M);
        const W = @Vector(lanes, i32);
        const zero: V = @splat(0);

        inline fn less(x: W) V {
            return if (M == i32) x else @truncate(x);
        }
        inline fn hold(x: W) V {
            const top = (1 << (reach - 1)) - 1;
            return @intCast(@min(@max(x, @as(W, @splat(-top - 1))), @as(W, @splat(top))));
        }
        inline fn times(x: V, comptime k: comptime_int) W {
            return @as(W, x) *% @as(W, @splat(k));
        }
        inline fn close(x: W) V {
            return less((x +% @as(W, @splat(2048))) >> @splat(12));
        }

        /// Gira dos valores, y puede que los cambie de sitio.
        inline fn spin(t: anytype, comptime a: usize, comptime b: usize, comptime angle: comptime_int, comptime swap: bool) void {
            const c = cosine(angle);
            const s = cosine(angle - 64);
            const x = close(times(t[a], c) -% times(t[b], s));
            const y = close(times(t[a], s) +% times(t[b], c));
            t[if (swap) b else a] = x;
            t[if (swap) a else b] = y;
        }

        /// La suma y la diferencia, sin pasarse.
        inline fn sum(t: anytype, comptime a_: usize, comptime b_: usize, comptime swap: bool) void {
            const a = if (swap) b_ else a_;
            const b = if (swap) a_ else b_;
            const x = t[a];
            const y = t[b];
            if (M == i16) {
                t[a] = x +| y;
                t[b] = x -| y;
            } else {
                t[a] = hold(x +% y);
                t[b] = hold(x -% y);
            }
        }

        inline fn cosines(comptime n: comptime_int, in: *const [1 << n]V) [1 << n]V {
            @setEvalBranchQuota(20000);
            var t: [1 << n]V = undefined;
            inline for (0..1 << n) |i| t[i] = in[comptime mirrored(n, i)];
            const p = &t;
            if (n == 6) inline for (0..16) |i| spin(p, 32 + i, 63 - i, 63 - 4 * mirrored(4, i), false);
            if (n >= 5) inline for (0..8) |i| spin(p, 16 + i, 31 - i, 6 + (mirrored(3, 7 - i) << 3), false);
            if (n == 6) inline for (0..16) |i| sum(p, 32 + i * 2, 33 + i * 2, i & 1 == 1);
            if (n >= 4) inline for (0..4) |i| spin(p, 8 + i, 15 - i, 12 + (mirrored(2, 3 - i) << 4), false);
            if (n >= 5) inline for (0..8) |i| sum(p, 16 + 2 * i, 17 + 2 * i, i & 1 == 1);
            if (n == 6) inline for (0..4) |i| inline for (0..2) |j| spin(p, 62 - i * 4 - j, 33 + i * 4 + j, 60 - 16 * mirrored(2, i) + 64 * j, true);
            if (n >= 3) inline for (0..2) |i| spin(p, 4 + i, 7 - i, 56 - 32 * i, false);
            if (n >= 4) inline for (0..4) |i| sum(p, 8 + 2 * i, 9 + 2 * i, i & 1 == 1);
            if (n >= 5) inline for (0..2) |i| inline for (0..2) |j| spin(p, 30 - 4 * i - j, 17 + 4 * i + j, 24 + (j << 6) + ((1 - i) << 5), true);
            if (n == 6) inline for (0..8) |i| inline for (0..2) |j| sum(p, 32 + i * 4 + j, 35 + i * 4 - j, i & 1 == 1);
            inline for (0..2) |i| spin(p, 2 * i, 2 * i + 1, 32 + 16 * i, i == 0);
            if (n >= 3) inline for (0..2) |i| sum(p, 4 + 2 * i, 5 + 2 * i, i == 1);
            if (n >= 4) inline for (0..2) |i| spin(p, 14 - i, 9 + i, 48 + 64 * i, true);
            if (n >= 5) inline for (0..4) |i| inline for (0..2) |j| sum(p, 16 + 4 * i + j, 19 + 4 * i - j, i & 1 == 1);
            if (n == 6) inline for (0..2) |i| inline for (0..4) |j| spin(p, 61 - i * 8 - j, 34 + i * 8 + j, 56 - i * 32 + (j >> 1) * 64, true);
            inline for (0..2) |i| sum(p, i, 3 - i, false);
            if (n >= 3) spin(p, 6, 5, 32, true);
            if (n >= 4) inline for (0..2) |i| inline for (0..2) |j| sum(p, 8 + 4 * i + j, 11 + 4 * i - j, i == 1);
            if (n >= 5) inline for (0..4) |i| spin(p, 29 - i, 18 + i, 48 + (i >> 1) * 64, true);
            if (n == 6) inline for (0..4) |i| inline for (0..4) |j| sum(p, 32 + 8 * i + j, 39 + 8 * i - j, i & 1 == 1);
            if (n >= 3) inline for (0..4) |i| sum(p, i, 7 - i, false);
            if (n >= 4) inline for (0..2) |i| spin(p, 13 - i, 10 + i, 32, true);
            if (n >= 5) inline for (0..2) |i| inline for (0..4) |j| sum(p, 16 + i * 8 + j, 23 + i * 8 - j, i == 1);
            if (n == 6) inline for (0..8) |i| spin(p, 59 - i, 36 + i, if (i < 4) 48 else 112, true);
            if (n >= 4) inline for (0..8) |i| sum(p, i, 15 - i, false);
            if (n >= 5) inline for (0..4) |i| spin(p, 27 - i, 20 + i, 32, true);
            if (n == 6) inline for (0..8) |i| {
                sum(p, 32 + i, 47 - i, false);
                sum(p, 48 + i, 63 - i, true);
            };
            if (n >= 5) inline for (0..16) |i| sum(p, i, 31 - i, false);
            if (n == 6) inline for (0..8) |i| spin(p, 55 - i, 40 + i, 32, true);
            if (n == 6) inline for (0..32) |i| sum(p, i, 63 - i, false);
            return t;
        }

        inline fn sines(comptime n: comptime_int, in: *const [1 << n]V) [1 << n]V {
            @setEvalBranchQuota(20000);
            if (n == 2) {
                const a = times(in[0], 1321) +% times(in[2], 3803) +% times(in[3], 2482);
                const b = times(in[0], 2482) -% times(in[2], 1321) -% times(in[3], 3803);
                const c = times(in[1], 3344);
                const d = (@as(W, in[0]) -% in[2] +% in[3]) *% @as(W, @splat(3344));
                return .{ close(a +% c), close(b +% c), close(d), close(a +% b -% c) };
            }
            const size = 1 << n;
            var t: [size]V = undefined;
            inline for (0..size) |i| t[i] = in[if (i & 1 == 1) i - 1 else size - i - 1];
            const p = &t;
            if (n == 3) {
                inline for (0..4) |i| spin(p, 2 * i, 2 * i + 1, 60 - 16 * i, true);
                inline for (0..4) |i| sum(p, i, 4 + i, false);
                inline for (0..2) |i| spin(p, 4 + 3 * i, 5 + i, 48 - 32 * i, true);
                inline for (0..2) |i| inline for (0..2) |j| sum(p, 4 * j + i, 2 + 4 * j + i, false);
                inline for (0..2) |i| spin(p, 2 + 4 * i, 3 + 4 * i, 32, true);
            } else {
                inline for (0..8) |i| spin(p, 2 * i, 2 * i + 1, 62 - 8 * i, true);
                inline for (0..8) |i| sum(p, i, 8 + i, false);
                inline for (0..2) |i| {
                    spin(p, 8 + 2 * i, 9 + 2 * i, 56 - 32 * i, true);
                    spin(p, 13 + 2 * i, 12 + 2 * i, 8 + 32 * i, true);
                }
                inline for (0..4) |i| inline for (0..2) |j| sum(p, 8 * j + i, 4 + 8 * j + i, false);
                inline for (0..2) |i| inline for (0..2) |j| spin(p, 4 + 8 * j + 3 * i, 5 + 8 * j + i, 48 - 32 * i, true);
                inline for (0..2) |i| inline for (0..4) |j| sum(p, 4 * j + i, 2 + 4 * j + i, false);
                inline for (0..4) |i| spin(p, 2 + 4 * i, 3 + 4 * i, 32, true);
            }
            var out: [size]V = undefined;
            inline for (0..size) |i| {
                const a = (i >> 3) & 1;
                const b = ((i >> 2) & 1) ^ a;
                const c = ((i >> 1) & 1) ^ ((i >> 2) & 1);
                const d = (i & 1) ^ ((i >> 1) & 1);
                const v = t[((d << 3) | (c << 2) | (b << 1) | a) >> (4 - n)];
                out[i] = if (i & 1 == 1) zero -| v else v;
            }
            return out;
        }

        /// Una tanda entera. Con `few` solo cuentan los ocho primeros.
        fn turn(comptime n: comptime_int, comptime kind: Kind, comptime few: bool, v: *[1 << n]V) void {
            @setRuntimeSafety(false);
            if (kind == .same) {
                for (v) |*x| x.* = hold(switch (n) {
                    2 => (times(x.*, 5793) +% @as(W, @splat(2048))) >> @splat(12),
                    3 => times(x.*, 2),
                    4 => (times(x.*, 11586) +% @as(W, @splat(2048))) >> @splat(12),
                    else => times(x.*, 4),
                });
                return;
            }
            var in = v.*;
            if (few) inline for (8..1 << n) |i| {
                in[i] = zero;
            };
            v.* = if (kind == .cosine) cosines(n, &in) else sines(n, &in);
        }

        fn go(comptime n: comptime_int, kind: Kind, few: bool, v: *[1 << n]V) void {
            switch (kind) {
                .cosine => if (n > 3 and few) turn(n, .cosine, true, v) else turn(n, .cosine, false, v),
                .sine => if (n > 4) unreachable else turn(n, .sine, false, v),
                .same => if (n > 5) unreachable else turn(n, .same, false, v),
            }
        }
    };
}

pub fn Turn(comptime depth: comptime_int) type {
    return struct {
        const T = if (depth == 8) u8 else u16;
        const M = if (depth == 8) i16 else i32;
        const top = (1 << depth) - 1;

        /// Las filas, de `lanes` en `lanes`. Tanto `c` como `mid` van por columnas.
        fn rows(comptime n: comptime_int, comptime lanes: comptime_int, kind: Kind, by: u4, few: bool, c: [*]const M, step: usize, last: usize, mid: [*]i16, stride: usize, slim: bool) void {
            @setRuntimeSafety(false);
            const t = Turns(M, lanes, depth + 8);
            const size = @as(usize, if (few) @min(8, 1 << n) else @min(32, 1 << n));
            // Así no se pasa al redondear.
            const odd: t.V = @splat(@intFromBool(by > 0));
            var r: usize = 0;
            while (r < last) : (r += lanes) {
                var v: [1 << n]t.V = undefined;
                for (v[0..size], 0..) |*to, j| {
                    to.* = (c + j * step + r)[0..lanes].*;
                    if (slim) to.* = t.close(t.times(to.*, 2896));
                }
                @memset(v[size..], t.zero);
                t.go(n, kind, few, &v);
                for (&v, 0..) |x, j| {
                    const y = (x >> @splat(by)) + ((x >> @splat(by -| 1)) & odd);
                    (mid + j * stride + r)[0..lanes].* = if (M == i16) y else @as(@Vector(lanes, i16), @intCast(@min(@max(y, @as(t.V, @splat(-32768))), @as(t.V, @splat(32767)))));
                }
            }
        }

        fn columns(comptime n: comptime_int, comptime lanes: comptime_int, plan: Plan, few: bool, mid: [*]const i16, stride: usize, w: usize, out: [*]T, step: usize) void {
            @setRuntimeSafety(false);
            const t = Turns(i16, lanes, 16);
            const h = 1 << n;
            const size = @as(usize, if (few) @min(8, h) else @min(32, h)) / lanes;
            var x: usize = 0;
            while (x < w) : (x += lanes) {
                var v: [h]t.V = undefined;
                for (0..size) |k| {
                    var part: [lanes]t.V = undefined;
                    inline for (0..lanes) |j| part[j] = (mid + (x + j) * stride + k * lanes)[0..lanes].*;
                    v[k * lanes ..][0..lanes].* = cross(lanes, i16, part);
                }
                @memset(v[size * lanes ..], t.zero);
                t.go(n, plan.column, few, &v);
                const to = out + if (plan.over) w - lanes - x else x;
                for (&v, 0..) |own, i| {
                    var y = (own +| @as(t.V, @splat(8))) >> @splat(4);
                    if (plan.over) y = @shuffle(i16, y, undefined, flip(lanes));
                    const p = to + (if (plan.down) h - 1 - i else i) * step;
                    const old: @Vector(lanes, T) = p[0..lanes].*;
                    const sum = @as(t.V, @intCast(old)) +| y;
                    p[0..lanes].* = @as(@Vector(lanes, T), @intCast(@min(@max(sum, t.zero), @as(t.V, @splat(top)))));
                }
            }
        }

        fn flip(comptime lanes: comptime_int) [lanes]i32 {
            var out: [lanes]i32 = undefined;
            for (&out, 0..) |*v, i| v.* = lanes - 1 - i;
            return out;
        }

        /// Suma a lo adivinado lo que dicen los valores de una pieza.
        pub fn add(tx: u8, kind: u8, words: []const u32, out: [*]T, step: usize) void {
            @setRuntimeSafety(false);
            const w_log = @as(u4, blocks.tx_wide[tx]) + 2;
            const h_log = @as(u4, blocks.tx_tall[tx]) + 2;
            const shift = codes.transform_row_shift[tx];
            const slim = @max(w_log, h_log) - @min(w_log, h_log) == 1;
            if (words.len == 1 and kind == 0 and words[0] & 1023 == 0) return level(w_log, h_log, shift, slim, @as(i32, @bitCast(words[0])) >> 10, out, step);
            const own_w = @min(w_log, 5);
            const across = (@as(u32, 1) << @intCast(own_w)) - 1;
            const tall = @as(usize, 1) << @min(h_log, 5);
            var last_r: u32 = 0;
            var last_c: u32 = 0;
            for (words) |v| {
                last_r = @max(last_r, (v & 1023) >> @intCast(own_w));
                last_c = @max(last_c, v & across);
            }
            var c: [32 * 32]M align(32) = undefined;
            const used_w: usize = if (last_c < 8) @min(8, across + 1) else across + 1;
            const used_h: usize = @min(tall, (last_r | 7) + 1);
            @memset(c[0 .. used_w * tall], 0);
            for (words) |v| c[(v & across) * tall + ((v & 1023) >> @intCast(own_w))] = @truncate(@as(i32, @bitCast(v)) >> 10);
            const h = @as(usize, 1) << @intCast(h_log);
            const w = @as(usize, 1) << @intCast(w_log);
            var mid: [64 * 64]i16 align(32) = undefined;
            const plan = plans[kind];
            switch (w_log) {
                inline 2...6 => |n| if (h == 4)
                    rows(n, 4, plan.row, @intCast(shift), last_c < 8, &c, tall, used_h, &mid, h, slim)
                else
                    rows(n, 8, plan.row, @intCast(shift), last_c < 8, &c, tall, used_h, &mid, h, slim),
                else => unreachable,
            }
            if (used_h < tall) for (0..w) |j| @memset(mid[j * h ..][used_h..tall], 0);
            switch (h_log) {
                inline 2...6 => |n| if (n == 2 or w == 4)
                    columns(n, 4, plan, last_r < 8, &mid, h, w, out, step)
                else
                    columns(n, 8, plan, last_r < 8, &mid, h, w, out, step),
                else => unreachable,
            }
        }

        /// Cuando solo está el primero, todo vale lo mismo.
        fn level(w_log: u4, h_log: u4, shift: u8, slim: bool, first: i32, out: [*]T, step: usize) void {
            @setRuntimeSafety(false);
            var v = first;
            if (slim) v = (v * 2896 + 2048) >> 12;
            v = (v * 2896 + 2048) >> 12;
            if (shift > 0) v = (v + (@as(i32, 1) << @intCast(shift - 1))) >> @intCast(shift);
            v = std.math.clamp(v, -32768, 32767);
            v = (((v * 2896 + 2048) >> 12) + 8) >> 4;
            const by: i16 = @intCast(v);
            for (0..@as(usize, 1) << @intCast(h_log)) |y| {
                for ((out + y * step)[0 .. @as(usize, 1) << @intCast(w_log)]) |*p| p.* = @intCast(std.math.clamp(@as(i16, @intCast(p.*)) +| by, 0, top));
            }
        }

        /// Cuatro por cuatro sin perder nada.
        pub fn addExact(words: []const u32, out: [*]T, step: usize) void {
            var c: [4][4]i32 = @splat(@splat(0));
            for (words) |v| c[(v >> 2) & 3][v & 3] = @as(i32, @bitCast(v)) >> 10;
            for (&c) |*r| r.* = walsh(r.*, 2);
            for (0..4) |x| {
                const r = walsh(.{ c[0][x], c[1][x], c[2][x], c[3][x] }, 0);
                for (r, 0..) |v, y| {
                    const p = &out[y * step + x];
                    p.* = @intCast(std.math.clamp(@as(i32, p.*) +| v, 0, top));
                }
            }
        }

        fn walsh(t: [4]i32, shift: u5) [4]i32 {
            var a = t[0] >> shift;
            var c = t[1] >> shift;
            var d = t[2] >> shift;
            var b = t[3] >> shift;
            a += c;
            d -= b;
            const e = (a - d) >> 1;
            b = e - b;
            c = e - c;
            a -= b;
            d += c;
            return .{ a, b, c, d };
        }
    };
}
