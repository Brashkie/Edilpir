//! Las cuentas de lo que se mueve torcido en AV1: girar, acercarse e inclinarse.

const std = @import("std");
const codes = @import("codes1.zig");
const Warp = @import("heads1.zig").Warp;

/// Divide redondeando al más cercano, igual hacia los dos lados.
pub fn round(v: i64, by: u6) i64 {
    if (by == 0) return v;
    const half = @as(i64, 1) << (by - 1);
    return if (v < 0) -((-v + half) >> by) else (v + half) >> by;
}

/// Lo que se habrá movido en `far` imágenes lo que se movió así en `span`.
pub fn project(m: [2]i16, far: i32, span: u32) [2]i16 {
    const by = std.math.clamp(far, -31, 31) * @as(i32, codes.div_mult[@min(span, 31)]);
    var out: [2]i16 = undefined;
    for (&out, m) |*to, v| to.* = @intCast(std.math.clamp(round(@as(i64, v) * by, 14), -16383, 16383));
    return out;
}

/// Por cuánto multiplicar y cuánto correr para dividir por `d`.
fn divisor(d: i64) struct { factor: i64, shift: i32 } {
    const a: u64 = @abs(d);
    const n: u6 = @intCast(63 - @clz(a));
    const e = a - (@as(u64, 1) << n);
    const f: usize = @intCast(if (n > 8) (e + (@as(u64, 1) << (n - 9))) >> (n - 8) else e << (8 - n));
    const v: i64 = codes.div_lut[f];
    return .{ .factor = if (d < 0) -v else v, .shift = @as(i32, n) + 14 };
}

/// La deformación que mejor explica cómo se mueven los de alrededor. `kind` cero es que no sale.
pub fn fit(samples: []const [4]i32, mid_y: i32, mid_x: i32, move: [2]i16) Warp {
    var a: [3]i64 = @splat(0);
    var bx: [2]i64 = @splat(0);
    var by: [2]i64 = @splat(0);
    const Look = struct {
        fn product(p: i64, q: i64) i64 {
            return ((p * q) >> 2) + p + q;
        }
    };
    const m = Look.product;
    for (samples) |s| {
        const sy = s[0] - mid_y * 8;
        const sx = s[1] - mid_x * 8;
        const dy = s[2] - (mid_y * 8 + move[0]);
        const dx = s[3] - (mid_x * 8 + move[1]);
        if (@abs(sx - dx) >= 256 or @abs(sy - dy) >= 256) continue;
        a[0] += m(sx, sx) + 8;
        a[1] += m(sx, sy) + 4;
        a[2] += m(sy, sy) + 8;
        bx[0] += m(sx, dx) + 8;
        bx[1] += m(sy, dx) + 4;
        by[0] += m(sx, dy) + 4;
        by[1] += m(sy, dy) + 8;
    }
    const det = a[0] * a[2] - a[1] * a[1];
    if (det == 0) return .{};
    const d = divisor(det);
    const Fit = struct {
        factor: i64,
        shift: i32,
        fn get(f: @This(), v: i64, unit: i32) i32 {
            const wide = @as(i128, v) * f.factor;
            const x = if (f.shift <= 0) wide else blk: {
                const by_: u7 = @intCast(f.shift);
                const half = @as(i128, 1) << (by_ - 1);
                break :blk if (wide < 0) -((-wide + half) >> by_) else (wide + half) >> by_;
            };
            return @intCast(std.math.clamp(x, unit - (1 << 13) + 1, unit + (1 << 13) - 1));
        }
    };
    var f: Fit = .{ .factor = d.factor, .shift = d.shift - 16 };
    if (f.shift < 0) {
        f.factor <<= @intCast(-f.shift);
        f.shift = 0;
    }
    var out: Warp = .{ .kind = 3 };
    out.m[2] = f.get(a[2] * bx[0] - a[1] * bx[1], 1 << 16);
    out.m[3] = f.get(-a[1] * bx[0] + a[0] * bx[1], 0);
    out.m[4] = f.get(a[2] * by[0] - a[1] * by[1], 0);
    out.m[5] = f.get(-a[1] * by[0] + a[0] * by[1], 1 << 16);
    const x: i64 = mid_x;
    const y: i64 = mid_y;
    const vx = @as(i64, move[1]) * (1 << 13) - (x * (out.m[2] - (1 << 16)) + y * out.m[3]);
    const vy = @as(i64, move[0]) * (1 << 13) - (x * out.m[4] + y * (out.m[5] - (1 << 16)));
    out.m[0] = @intCast(std.math.clamp(vx, -(1 << 23), (1 << 23) - 1));
    out.m[1] = @intCast(std.math.clamp(vy, -(1 << 23), (1 << 23) - 1));
    return out;
}

/// La misma deformación en dos pasos, uno de lado y otro hacia abajo.
pub const Shear = struct { alpha: i32, beta: i32, gamma: i32, delta: i32 };

/// Nada si se inclina tanto que no se puede hacer así.
pub fn shear(m: *const [6]i32) ?Shear {
    if (m[2] <= 0) return null;
    const d = divisor(m[2]);
    const by: u6 = @intCast(d.shift);
    const v = @as(i64, m[4]) << 16;
    const w = @as(i64, m[3]) * m[4];
    const all = [4]i64{
        m[2] - (1 << 16),
        m[3],
        round(v * d.factor, by),
        m[5] - round(w * d.factor, by) - (1 << 16),
    };
    var out: [4]i32 = undefined;
    for (&out, all) |*to, x| to.* = @intCast(round(std.math.clamp(x, -32768, 32767), 6) << 6);
    if (4 * @abs(out[0]) + 7 * @abs(out[1]) >= 1 << 16) return null;
    if (4 * @abs(out[2]) + 4 * @abs(out[3]) >= 1 << 16) return null;
    return .{ .alpha = out[0], .beta = out[1], .gamma = out[2], .delta = out[3] };
}
