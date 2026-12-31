//! Lo que AV1 adivina de cada trozo antes de corregirlo: a partir de lo de al lado o
//! copiándolo de otra imagen.

const std = @import("std");
const codes = @import("codes1.zig");
const warps = @import("warps1.zig");

/// El bloque más grande.
pub const most = 128;

/// Lo que hay alrededor de un trozo.
pub const Around = struct {
    up: bool,
    left: bool,
    /// Cuántos puntos ya pintados hay encima, contando los de la derecha, y a la izquierda.
    above: usize,
    beside: usize,
    /// Cuánto queda hasta el borde de la imagen.
    right: usize,
    below: usize,
    /// Se liman los bordes, y si alguno de al lado es suave.
    filed: bool,
    smooth: bool,
};

pub const Way = struct {
    mode: u8,
    angle: i32 = 0,
    recursive: u8 = 255,
};

const smooth_weights: [5][]const u8 = .{ &codes.sm_weights_tx_4x4, &codes.sm_weights_tx_8x8, &codes.sm_weights_tx_16x16, &codes.sm_weights_tx_32x32, &codes.sm_weights_tx_64x64 };

/// Los filtros partidos por dos, que así caben en menos sitio: todos son pares.
const taps: [6][16][8]i16 = blk: {
    @setEvalBranchQuota(4000);
    var out: [6][16][8]i16 = undefined;
    for (&out, codes.subpel_filters) |*a, b| for (a, b) |*c, d| for (c, d) |*to, v| {
        to.* = @divExact(v, 2);
    };
    break :blk out;
};

/// Qué filtro toca: los trozos estrechos usan uno más corto.
fn filterFor(kind: u8, size: usize) usize {
    if (size > 4) return kind;
    return switch (kind) {
        0, 2 => 4,
        1 => 5,
        else => kind,
    };
}

pub fn Guess(comptime depth: comptime_int) type {
    return struct {
        pub const T = if (depth == 8) u8 else u16;
        const top = (1 << depth) - 1;

        inline fn clip(x: anytype) T {
            return @intCast(std.math.clamp(x, 0, top));
        }

        // -------------------------------------------- a partir de lo de al lado

        const Edge = struct {
            room: [32 + 288]T align(32) = undefined,
            const from = 16;
            inline fn at(e: *Edge) [*]T {
                return e.room[from..].ptr;
            }
        };

        pub fn intra(out: [*]T, stride: usize, w_log: u3, h_log: u3, way: Way, a: *const Around) void {
            @setRuntimeSafety(false);
            const w = @as(usize, 1) << w_log;
            const h = @as(usize, 1) << h_log;
            const all = w + h;
            var above: Edge = .{};
            var beside: Edge = .{};
            const u = above.at();
            const l = beside.at();
            const up = out - stride;
            const half = 1 << (depth - 1);
            if (a.up) {
                const n = @min(a.above, all);
                @memcpy(u[0..n], up[0..n]);
                @memset(u[n..all], up[n - 1]);
            } else @memset(u[0..all], if (a.left) (out - 1)[0] else half - 1);
            if (a.left) {
                const n = @min(a.beside, all);
                for (l[0..n], 0..) |*v, i| v.* = (out + i * stride - 1)[0];
                @memset(l[n..all], l[n - 1]);
            } else @memset(l[0..all], if (a.up) up[0] else half + 1);
            const corner: T = if (a.up and a.left) (up - 1)[0] else if (a.up) up[0] else if (a.left) (out - 1)[0] else half;
            (u - 1)[0] = corner;
            (l - 1)[0] = corner;
            if (way.recursive != 255) return recurse(out, stride, w, h, u, l, way.recursive);
            switch (way.mode) {
                0 => flat(out, stride, w, h, w_log, h_log, u, l, a),
                1...8 => turned(out, stride, w, h, u, l, way, a),
                9 => {
                    const wx = smooth_weights[w_log - 2];
                    const wy = smooth_weights[h_log - 2];
                    for (0..h) |y| {
                        const k: u32 = wy[y];
                        const low = (256 - k) * l[h - 1] + 256;
                        const side: u32 = l[y];
                        const far: u32 = u[w - 1];
                        for (out[y * stride ..][0..w], u[0..w], wx) |*to, v, x| {
                            to.* = @intCast((k * v + low + x * side + (256 - @as(u32, x)) * far) >> 9);
                        }
                    }
                },
                10 => {
                    const wy = smooth_weights[h_log - 2];
                    for (0..h) |y| {
                        const k: u32 = wy[y];
                        const low = (256 - k) * l[h - 1] + 128;
                        for (out[y * stride ..][0..w], u[0..w]) |*to, v| to.* = @intCast((k * v + low) >> 8);
                    }
                },
                11 => {
                    const wx = smooth_weights[w_log - 2];
                    const far: u32 = u[w - 1];
                    for (0..h) |y| {
                        const side: u32 = l[y];
                        for (out[y * stride ..][0..w], wx) |*to, x| to.* = @intCast((x * side + (256 - @as(u32, x)) * far + 128) >> 8);
                    }
                },
                else => {
                    const c: i16 = @intCast(corner);
                    for (0..h) |y| {
                        const side: i16 = @intCast(l[y]);
                        for (out[y * stride ..][0..w], u[0..w]) |*to, v_| {
                            const v: i16 = @intCast(v_);
                            const by_left = @abs(v - c);
                            const by_top = @abs(side - c);
                            const by_corner = @abs(v + side - 2 * c);
                            const second = if (by_top <= by_corner) v else c;
                            to.* = @intCast(if (by_left <= by_top and by_left <= by_corner) side else second);
                        }
                    }
                },
            }
        }

        fn fill(out: [*]T, stride: usize, w: usize, h: usize, v: T) void {
            for (0..h) |y| @memset(out[y * stride ..][0..w], v);
        }

        fn flat(out: [*]T, stride: usize, w: usize, h: usize, w_log: u5, h_log: u5, u: [*]const T, l: [*]const T, a: *const Around) void {
            @setRuntimeSafety(false);
            var sum: u32 = 0;
            if (a.up) for (u[0..w]) |v| {
                sum += v;
            };
            if (a.left) for (l[0..h]) |v| {
                sum += v;
            };
            const v: u32 = if (a.up and a.left)
                (sum + @as(u32, @intCast((w + h) >> 1))) / @as(u32, @intCast(w + h))
            else if (a.left)
                (sum + @as(u32, @intCast(h >> 1))) >> h_log
            else if (a.up)
                (sum + @as(u32, @intCast(w >> 1))) >> w_log
            else
                1 << (depth - 1);
            fill(out, stride, w, h, @intCast(v));
        }

        fn recurse(out: [*]T, stride: usize, w: usize, h: usize, u: [*]const T, l: [*]const T, kind: u8) void {
            @setRuntimeSafety(false);
            const table = &codes.intra_filter_taps[kind];
            var y: usize = 0;
            while (y < h) : (y += 2) {
                var x: usize = 0;
                while (x < w) : (x += 4) {
                    var p: [7]i32 = undefined;
                    const row = out + y * stride + x;
                    const over = if (y == 0) u + x else row - stride;
                    p[0] = if (x == 0 and y > 0) l[y - 1] else (over - 1)[0];
                    for (p[1..5], over[0..4]) |*to, v| to.* = v;
                    p[5] = if (x == 0) l[y] else (row - 1)[0];
                    p[6] = if (x == 0) l[y + 1] else (row + stride - 1)[0];
                    for (0..2) |j| for (0..4) |i| {
                        var sum: i32 = 0;
                        for (table[j * 4 + i], p) |k, v| sum += k * v;
                        row[j * stride + i] = clip(if (sum < 0) -((8 - sum) >> 4) else (sum + 8) >> 4);
                    };
                }
            }
        }

        fn strength(size: usize, soft: bool, far: u32) u32 {
            if (!soft) {
                if (size <= 8) return @intFromBool(far >= 56);
                if (size <= 16) return @intFromBool(far >= 40);
                if (size <= 24) return if (far >= 32) 3 else if (far >= 16) 2 else @intFromBool(far >= 8);
                if (size <= 32) return if (far >= 32) 3 else if (far >= 4) 2 else 1;
                return 3;
            }
            if (size <= 8) return if (far >= 64) 2 else @intFromBool(far >= 40);
            if (size <= 16) return if (far >= 48) 2 else @intFromBool(far >= 20);
            if (size <= 24) return if (far >= 4) 3 else 0;
            return 3;
        }

        /// Lima un borde. `e[-1]` es la esquina.
        fn file(e: [*]T, n: usize, how: u32) void {
            @setRuntimeSafety(false);
            if (how == 0) return;
            const k = codes.intra_edge_kernel[how - 1];
            var old: [160]u32 = undefined;
            const v = old[2..];
            for (v[0..n], (e - 1)[0..n]) |*to, x| to.* = x;
            old[0] = v[0];
            old[1] = v[0];
            v[n] = v[n - 1];
            v[n + 1] = v[n - 1];
            for (e[0 .. n - 1], 1..) |*to, i| {
                to.* = @intCast((k[0] * (old[i] + old[i + 4]) + k[1] * (old[i + 1] + old[i + 3]) + k[2] * old[i + 2] + 8) >> 4);
            }
        }

        /// Pone un punto más entre cada dos.
        fn finer(e: [*]T, n: usize) void {
            @setRuntimeSafety(false);
            var old: [36]i32 = undefined;
            old[0] = (e - 1)[0];
            for (old[1 .. n + 2], (e - 1)[0 .. n + 1]) |*to, x| to.* = x;
            old[n + 2] = e[n - 1];
            (e - 2)[0] = @intCast(old[0]);
            for (0..n) |i| {
                const s = 9 * (old[i + 1] + old[i + 2]) - old[i] - old[i + 3];
                (e + 2 * i - 1)[0] = clip((s + 8) >> 4);
                e[2 * i] = @intCast(old[i + 2]);
            }
        }

        fn turned(out: [*]T, stride: usize, w: usize, h: usize, u: [*]T, l: [*]T, way: Way, a: *const Around) void {
            @setRuntimeSafety(false);
            const angle = @as(i32, codes.mode_to_angle[way.mode]) + way.angle * 3;
            if (angle == 90) {
                for (0..h) |y| @memcpy(out[y * stride ..][0..w], u[0..w]);
                return;
            }
            if (angle == 180) {
                for (0..h) |y| @memset(out[y * stride ..][0..w], l[y]);
                return;
            }
            var fine_up: u1 = 0;
            var fine_left: u1 = 0;
            const from_up = @abs(angle - 90);
            const from_left = @abs(angle - 180);
            if (a.filed) {
                if (angle > 90 and angle < 180 and w + h >= 24) {
                    const v: T = @intCast((@as(u32, l[0]) * 5 + @as(u32, (u - 1)[0]) * 6 + @as(u32, u[0]) * 5 + 8) >> 4);
                    (u - 1)[0] = v;
                    (l - 1)[0] = v;
                }
                if (a.up) file(u, @min(w, a.right) + (if (angle < 90) h else 0) + 1, strength(w + h, a.smooth, from_up));
                if (a.left) file(l, @min(h, a.below) + (if (angle > 180) w else 0) + 1, strength(w + h, a.smooth, from_left));
                const small = w + h <= @as(usize, if (a.smooth) 8 else 16);
                if (small and from_up < 40) {
                    fine_up = 1;
                    finer(u, w + if (angle < 90) h else 0);
                }
                if (small and from_left < 40) {
                    fine_left = 1;
                    finer(l, h + if (angle > 180) w else 0);
                }
            }
            if (angle < 90) {
                lean(out, stride, w, h, u, codes.dr_intra_derivative[@intCast(angle)], fine_up, (w + h - 1) << fine_up);
            } else if (angle > 180) {
                // Lo mismo, tumbado.
                var room: [64 * 64]T align(32) = undefined;
                lean(&room, h, h, w, l, codes.dr_intra_derivative[@intCast(270 - angle)], fine_left, 1 << 20);
                for (0..h) |y| for (out[y * stride ..][0..w], 0..) |*to, x| {
                    to.* = room[x * h + y];
                };
            } else {
                const dx: i32 = codes.dr_intra_derivative[@intCast(180 - angle)];
                const dy: i32 = codes.dr_intra_derivative[@intCast(angle - 90)];
                for (0..h) |y_| {
                    const y: i32 = @intCast(y_);
                    const row = out + y_ * stride;
                    // Hasta dónde sale de la izquierda.
                    const least = -(@as(i32, 1) << fine_up);
                    const start = -(y + 1) * dx;
                    var x_: usize = 0;
                    while (x_ < w) : (x_ += 1) {
                        const x: i32 = @intCast(x_);
                        const at = (x << 6) + start;
                        if (at >> (@as(u5, 6) - fine_up) >= least) break;
                        const other = (y << 6) - (x + 1) * dy;
                        const base = other >> (@as(u5, 6) - fine_left);
                        const part: u32 = @intCast(((other << fine_left) >> 1) & 31);
                        const p = l + @as(usize, @bitCast(@as(isize, base)));
                        row[x_] = @intCast((@as(u32, p[0]) * (32 - part) + @as(u32, p[1]) * part + 16) >> 5);
                    }
                    if (x_ == w) continue;
                    const at = (@as(i32, @intCast(x_)) << 6) + start;
                    const base = at >> (@as(u5, 6) - fine_up);
                    const part: u32 = @intCast(((at << fine_up) >> 1) & 31);
                    between(row + x_, w - x_, u + @as(usize, @bitCast(@as(isize, base))), part, fine_up);
                }
            }
        }

        inline fn between(out: [*]T, n: usize, p: [*]const T, part: u32, fine: u1) void {
            @setRuntimeSafety(false);
            const k: u16 = @intCast(part);
            if (fine == 1) {
                for (out[0..n], 0..) |*to, i| to.* = @intCast((@as(u16, p[2 * i]) * (32 - k) + @as(u16, p[2 * i + 1]) * k + 16) >> 5);
            } else for (out[0..n], p[0..n], p[1 .. n + 1]) |*to, a, b| {
                to.* = @intCast((@as(u16, a) * (32 - k) + @as(u16, b) * k + 16) >> 5);
            }
        }

        fn lean(out: [*]T, stride: usize, w: usize, h: usize, e: [*]const T, dx: usize, fine: u1, last: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const at = (y + 1) * dx;
                const base = at >> (@as(u6, 6) - fine);
                const row = out + y * stride;
                const n = @min(w, ((last -| base) + fine) >> fine);
                between(row, n, e + base, @intCast(((at << fine) >> 1) & 31), fine);
                if (n < w) @memset(row[n..w], e[last]);
            }
        }

        /// El color a partir de la luz: lo que se aparta de la media, más o menos.
        pub fn fromLuma(out: [*]T, stride: usize, w: usize, h: usize, light: [*]const T, step: usize, own_w: usize, own_h: usize, alpha: i32) void {
            @setRuntimeSafety(false);
            var room: [32 * 32]i32 = undefined;
            var sum: i32 = 0;
            for (0..h) |y| {
                const from = light + @min(y, own_h - 1) * 2 * step;
                const row = room[y * 32 ..][0..w];
                for (row[0..@min(w, own_w)], 0..) |*to, x| {
                    to.* = (@as(i32, from[2 * x]) + from[2 * x + 1] + from[step + 2 * x] + from[step + 2 * x + 1]) << 1;
                }
                if (own_w < w) @memset(row[own_w..], row[own_w - 1]);
                for (row) |v| sum += v;
            }
            const all: i32 = @intCast(w * h);
            const mean = (sum + (all >> 1)) >> @intCast(@ctz(all));
            for (0..h) |y| for (out[y * stride ..][0..w], room[y * 32 ..][0..w]) |*to, v| {
                const x = alpha * (v - mean);
                const by = if (x < 0) -((32 - x) >> 6) else (x + 32) >> 6;
                to.* = clip(@as(i32, to.*) + by);
            };
        }

        // --------------------------------------------------- de otra imagen

        /// Cómo se guarda: ya hecho, o con más precisión para juntarlo con otro.
        fn Out(comptime rough: bool) type {
            return if (rough) i16 else T;
        }

        inline fn across(comptime n: usize, p: [*]const T, k: *const [8]i16) @Vector(n, i16) {
            @setRuntimeSafety(false);
            const M = if (depth == 8) i16 else i32;
            var sum: @Vector(n, M) = @splat(2);
            inline for (0..8) |i| {
                const v: @Vector(n, T) = (p + i)[0..n].*;
                sum += @as(@Vector(n, M), v) * @as(@Vector(n, M), @splat(k[i]));
            }
            return @intCast(sum >> @splat(2));
        }

        inline fn finish(comptime n: usize, comptime rough: bool, out: [*]Out(rough), v: anytype) void {
            @setRuntimeSafety(false);
            const V = @TypeOf(v);
            if (rough) {
                out[0..n].* = @as(@Vector(n, i16), @intCast(v));
            } else {
                const x = @min(@max(v, @as(V, @splat(0))), @as(V, @splat(top)));
                out[0..n].* = @as(@Vector(n, T), @intCast(x));
            }
        }

        fn sideways(comptime n: usize, comptime rough: bool, from: [*]const T, step: usize, k: *const [8]i16, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const v = across(n, from + y * step - 3, k);
                finish(n, rough, out + y * stride, if (rough) v else (v + @as(@Vector(n, i16), @splat(8))) >> @splat(4));
            }
        }

        fn downwards(comptime n: usize, comptime rough: bool, from: [*]const T, step: usize, k: *const [8]i16, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            const M = if (depth == 8) i16 else i32;
            const by = if (rough) 2 else 6;
            for (0..h) |y| {
                const p = from + y * step - 3 * step;
                var sum: @Vector(n, M) = @splat(1 << (by - 1));
                inline for (0..8) |i| {
                    const v: @Vector(n, T) = (p + i * step)[0..n].*;
                    sum += @as(@Vector(n, M), v) * @as(@Vector(n, M), @splat(k[i]));
                }
                finish(n, rough, out + y * stride, sum >> @splat(by));
            }
        }

        fn both(comptime n: usize, comptime rough: bool, from: [*]const T, step: usize, kx: *const [8]i16, ky: *const [8]i16, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            var room: [(most + 7) * n]i16 align(32) = undefined;
            for (0..h + 7) |y| room[y * n ..][0..n].* = across(n, from + y * step - 3 * step - 3, kx);
            const by = if (rough) 6 else 10;
            for (0..h) |y| {
                const p = room[y * n ..].ptr;
                var sum: @Vector(n, i32) = @splat(1 << (by - 1));
                inline for (0..8) |i| {
                    const v: @Vector(n, i16) = (p + i * n)[0..n].*;
                    sum += @as(@Vector(n, i32), v) * @as(@Vector(n, i32), @splat(ky[i]));
                }
                finish(n, rough, out + y * stride, sum >> @splat(by));
            }
        }

        fn straight(comptime n: usize, comptime rough: bool, from: [*]const T, step: usize, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const v: @Vector(n, T) = (from + y * step)[0..n].*;
                (out + y * stride)[0..n].* = if (rough) @as(@Vector(n, i16), @intCast(@as(@Vector(n, u16), v) << @splat(4))) else v;
            }
        }

        /// Copia un trozo movido `x` e `y` dieciseisavos de punto.
        pub fn move(comptime rough: bool, from: [*]const T, step: usize, kinds: [2]u8, x: usize, y: usize, w: usize, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            const kx = &taps[filterFor(kinds[1], w)][x];
            const ky = &taps[filterFor(kinds[0], h)][y];
            var c: usize = 0;
            while (c < w) {
                const left = w - c;
                const f = from + c;
                const o = out + c;
                const lanes: usize = if (left >= 16) 16 else if (left >= 8) 8 else if (left >= 4) 4 else 2;
                switch (lanes) {
                    inline 2, 4, 8, 16 => |n| {
                        if (x == 0 and y == 0) straight(n, rough, f, step, h, o, stride) else if (y == 0) sideways(n, rough, f, step, kx, h, o, stride) else if (x == 0) downwards(n, rough, f, step, ky, h, o, stride) else both(n, rough, f, step, kx, ky, h, o, stride);
                        c += n;
                    },
                    else => unreachable,
                }
            }
        }

        /// De una imagen de otro tamaño: cada punto avanza `by`, en 1024 avos. `reach` es hasta
        /// dónde hay imagen.
        pub fn scale(comptime rough: bool, from: [*]const T, step: usize, kinds: [2]u8, at: [2]i32, by: [2]i32, reach: [2]i32, w: usize, h: usize, out: [*]Out(rough), stride: usize) void {
            var room: [(2 * most + 16) * most]i32 = undefined;
            const fx = &taps[filterFor(kinds[1], w)];
            const fy = &taps[filterFor(kinds[0], h)];
            const rows: usize = @intCast(((@as(i32, @intCast(h - 1)) * by[1] + 1023) >> 10) + 8);
            for (0..rows) |r| {
                const y: usize = @intCast(std.math.clamp((at[1] >> 10) + @as(i32, @intCast(r)) - 3, 0, reach[1]));
                for (0..w) |c| {
                    const p = at[0] + by[0] * @as(i32, @intCast(c));
                    var sum: i32 = 2;
                    for (fx[@intCast((p >> 6) & 15)], 0..) |k, t| {
                        const x: usize = @intCast(std.math.clamp((p >> 10) + @as(i32, @intCast(t)) - 3, 0, reach[0]));
                        sum += @as(i32, from[y * step + x]) * k;
                    }
                    room[r * most + c] = sum >> 2;
                }
            }
            const down = if (rough) 6 else 10;
            for (0..h) |r| {
                const p = (at[1] & 1023) + by[1] * @as(i32, @intCast(r));
                const k = &fy[@intCast((p >> 6) & 15)];
                for (0..w) |c| {
                    var sum: i32 = 1 << (down - 1);
                    for (k, 0..) |v, t| sum += room[(@as(usize, @intCast(p >> 10)) + t) * most + c] * v;
                    out[r * stride + c] = if (rough) @intCast(sum >> down) else clip(sum >> down);
                }
            }
        }

        /// Ocho por ocho puntos torcidos. `x` e `y` son dónde cae el centro, en 65536 avos.
        pub fn bend(comptime rough: bool, from: [*]const T, step: usize, x: i32, y: i32, s: warps.Shear, reach: [2]i32, w: usize, h: usize, out: [*]Out(rough), stride: usize) void {
            @setRuntimeSafety(false);
            const V = @Vector(8, i32);
            const ix = x >> 16;
            const iy = y >> 16;
            const sx = x & 0xFFFF;
            const sy = y & 0xFFFF;
            var room: [15][8]i32 = undefined;
            const inside = ix >= 7 and ix + 8 <= reach[0];
            for (&room, 0..) |*row, r| {
                const down = @as(i32, @intCast(r)) - 7;
                const line = from + @as(usize, @intCast(std.math.clamp(iy + down, 0, reach[1]))) * step;
                var near: [16]T = undefined;
                if (inside) {
                    near = (line + @as(usize, @intCast(ix - 7)))[0..16].*;
                } else for (&near, 0..) |*to, i| {
                    to.* = line[@intCast(std.math.clamp(ix - 7 + @as(i32, @intCast(i)), 0, reach[0]))];
                }
                var at = sx + s.beta * down - 4 * s.alpha;
                for (row, 0..) |*to, i| {
                    const k: V = codes.warped_filters[@intCast(((at + 512) >> 10) + 64)];
                    const v: @Vector(8, T) = near[i..][0..8].*;
                    to.* = (@reduce(.Add, k * @as(V, v)) + 4) >> 3;
                    at += s.alpha;
                }
            }
            const by = if (rough) 7 else 11;
            for (0..h) |r| {
                var at = sy + s.delta * (@as(i32, @intCast(r)) - 4) - 4 * s.gamma;
                for (0..w) |c| {
                    const k = &codes.warped_filters[@intCast(((at + 512) >> 10) + 64)];
                    var sum: i32 = 1 << (by - 1);
                    for (k, room[r..][0..8]) |a, b| sum += a * b[c];
                    out[r * stride + c] = if (rough) @intCast(sum >> by) else clip(sum >> by);
                    at += s.gamma;
                }
            }
        }

        // --------------------------------------------------- juntar dos

        /// La media de dos, cada una con su peso; los dos suman 16.
        pub fn average(out: [*]T, stride: usize, a: [*]const i16, b: [*]const i16, w: usize, h: usize, weights: [2]i32) void {
            @setRuntimeSafety(false);
            for (0..h) |y| {
                const row = out[y * stride ..][0..w];
                const p = a[y * most ..][0..w];
                const q = b[y * most ..][0..w];
                if (weights[0] == 8) {
                    for (row, p, q) |*to, u, v| to.* = clip((@as(i32, u) + v + 16) >> 5);
                } else for (row, p, q) |*to, u, v| {
                    to.* = clip((weights[0] * u + weights[1] * v + 128) >> 8);
                }
            }
        }

        /// Lo que se parecen las dos decide cuánto cuenta cada una.
        pub fn compare(mask: [*]u8, a: [*]const i16, b: [*]const i16, w: usize, h: usize, turned_: bool) void {
            @setRuntimeSafety(false);
            const by = depth - 8 + 4;
            for (0..h) |y| for (mask[y * most ..][0..w], a[y * most ..][0..w], b[y * most ..][0..w]) |*to, u, v| {
                const far = (@abs(@as(i32, u) - v) + (1 << (by - 1))) >> by;
                const m: u8 = @intCast(@min(64, 38 + (far >> 4)));
                to.* = if (turned_) 64 - m else m;
            };
        }

        inline fn heft(mask: [*]const u8, step: usize, half: bool, x: usize, y: usize) i32 {
            @setRuntimeSafety(false);
            if (!half) return mask[y * step + x];
            const p = mask + 2 * y * step + 2 * x;
            return @intCast((@as(u32, p[0]) + p[1] + p[step] + p[step + 1] + 2) >> 2);
        }

        /// Cada punto con su propio peso, de 0 a 64. `half` si la máscara es de la luz.
        pub fn blend(out: [*]T, stride: usize, a: [*]const i16, b: [*]const i16, w: usize, h: usize, mask: [*]const u8, step: usize, half: bool) void {
            @setRuntimeSafety(false);
            for (0..h) |y| for (out[y * stride ..][0..w], a[y * most ..][0..w], b[y * most ..][0..w], 0..) |*to, u, v, x| {
                const m = heft(mask, step, half, x, y);
                to.* = clip((m * u + (64 - m) * v + 512) >> 10);
            };
        }

        /// Lo adivinado de al lado, que ya está puesto, con lo copiado de otra imagen.
        pub fn join(out: [*]T, stride: usize, other: [*]const T, w: usize, h: usize, mask: [*]const u8, step: usize, half: bool) void {
            @setRuntimeSafety(false);
            for (0..h) |y| for (out[y * stride ..][0..w], other[y * most ..][0..w], 0..) |*to, v, x| {
                const m = heft(mask, step, half, x, y);
                to.* = @intCast((m * to.* + (64 - m) * v + 32) >> 6);
            };
        }

        /// Lo que daría el movimiento del vecino, que cuenta menos cuanto más lejos.
        pub fn fade(out: [*]T, stride: usize, other: [*]const T, w: usize, h: usize, down: bool) void {
            @setRuntimeSafety(false);
            const mask = fades[@ctz(if (down) h else w)];
            for (0..h) |y| for (out[y * stride ..][0..w], other[y * most ..][0..w], 0..) |*to, v, x| {
                const m: u32 = mask[if (down) y else x];
                to.* = @intCast((m * to.* + (64 - m) * v + 32) >> 6);
            };
        }
    };
}

const fades: [6][]const u8 = .{
    &.{64},
    &.{ 45, 64 },
    &.{ 39, 50, 59, 64 },
    &.{ 36, 42, 48, 53, 57, 61, 64, 64 },
    &.{ 34, 37, 40, 43, 46, 49, 52, 54, 56, 58, 60, 61, 64, 64, 64, 64 },
    &.{ 33, 35, 36, 38, 40, 41, 43, 44, 45, 47, 48, 50, 51, 52, 53, 55, 56, 57, 58, 59, 60, 60, 61, 62, 64, 64, 64, 64, 64, 64, 64, 64 },
};

// ------------------------------------------------------------- máscaras

/// Las cuñas: por dónde se cortan los bloques que son mitad de una imagen y mitad de otra.
pub const Wedges = struct {
    /// Para cada tamaño, dónde empiezan.
    var from: [22]usize = @splat(0);
    var room: [2 * 16 * 3136]u8 = undefined;
    var once = std.once(make);

    pub fn prepare() void {
        once.call();
    }

    pub fn get(size: u8, turned: bool, which: u8, area: usize) [*]const u8 {
        return room[from[size] + (@as(usize, @intFromBool(turned)) * 16 + which) * area ..].ptr;
    }

    fn make() void {
        const n = 64;
        var master: [6][n][n]u8 = undefined;
        for (0..n) |i| for (0..n) |j| {
            const shift = @as(isize, 16) - @as(isize, @intCast(i / 2)) - @as(isize, @intCast(i & 1));
            const at: usize = @intCast(std.math.clamp(@as(isize, @intCast(j)) - shift, 0, n - 1));
            const v = if (i & 1 == 0) codes.wedge_master_oblique_even[at] else codes.wedge_master_oblique_odd[at];
            master[3][i][j] = v;
            master[2][j][i] = v;
            master[4][i][n - 1 - j] = 64 - v;
            master[5][n - 1 - j][i] = 64 - v;
            master[1][i][j] = codes.wedge_master_vertical[j];
            master[0][j][i] = codes.wedge_master_vertical[j];
        };
        const blocks = @import("blocks1.zig");
        var at: usize = 0;
        for (0..22) |size| {
            if (codes.wedge_bits[size] == 0) continue;
            const w = blocks.wide(@intCast(size)) * 4;
            const h = blocks.tall(@intCast(size)) * 4;
            from[size] = at;
            const shape: usize = if (h > w) 0 else if (h < w) 1 else 2;
            for (0..16) |which| {
                const code = codes.wedge_codebook[shape][which];
                const m = &master[code[0]];
                const x = 32 - ((@as(usize, code[1]) * w) >> 3);
                const y = 32 - ((@as(usize, code[2]) * h) >> 3);
                var sum: usize = 0;
                for (0..w) |i| sum += m[y][x + i];
                for (1..h) |i| sum += m[y + i][x];
                const other = (sum + (w + h - 1) / 2) / (w + h - 1) < 32;
                for (0..2) |turned| for (0..h) |i| for (0..w) |j| {
                    const v = m[y + i][x + j];
                    room[at + (turned * 16 + which) * w * h + i * w + j] = if ((turned == 1) == other) v else 64 - v;
                };
            }
            at += 32 * w * h;
        }
    }
};

/// Cuánto cuenta lo de al lado en cada punto cuando se mezcla con otra imagen.
pub fn nearMask(mask: [*]u8, mode: u8, w: usize, h: usize) void {
    const step = most / @max(w, h);
    for (0..h) |y| for (mask[y * most ..][0..w], 0..) |*to, x| {
        to.* = switch (mode) {
            1 => codes.ii_weights_1d[y * step],
            2 => codes.ii_weights_1d[x * step],
            3 => codes.ii_weights_1d[@min(x, y) * step],
            else => 32,
        };
    };
}

/// Cuánto cuenta cada una de las dos según lo lejos que estén, en dieciseisavos.
pub fn farWeights(first: u32, second: u32) [2]i32 {
    const d0 = @min(second, 31);
    const d1 = @min(first, 31);
    const order: usize = @intFromBool(d0 <= d1);
    const which = if (d0 == 0 or d1 == 0) 3 else for (0..3) |i| {
        const a = d0 * codes.quant_dist_weight[i][order];
        const b = d1 * codes.quant_dist_weight[i][1 - order];
        if (if (order == 1) a > b else a < b) break i;
    } else 3;
    return .{ codes.quant_dist_lookup[which][order], codes.quant_dist_lookup[which][1 - order] };
}
