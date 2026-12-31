//! La mitad de Opus hecha para la voz (SILK).
//!
//! La garganta se imita con dos filtros: uno repite lo de hace unos milisegundos, que es el
//! tono, y otro le da la forma de la boca. Lo que se guarda es cómo son esos filtros y unos
//! pocos golpes que los hacen sonar. Todo va en enteros, como en la norma, porque cada trozo
//! se apoya en el anterior y un redondeo distinto se iría notando.

const std = @import("std");
const codes = @import("codesopus.zig");
const Range = @import("range.zig").Range;

// ---------------------------------------------------------------- cuentas

/// `a` por `b`, sobre 65536.
fn part(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) * b >> 16);
}
fn high(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) * b >> 32);
}
/// Dividir entre `1 << n`, al más cercano.
fn near(a: i32, n: u5) i32 {
    return (a >> (n - 1)) +% 1 >> 1;
}
fn small(a: i32) i16 {
    return @intCast(std.math.clamp(a, -32768, 32767));
}
fn log(a: i32) i32 {
    return 32 - @as(i32, @clz(a));
}
fn lift(a: i32, n: i32) i32 {
    return @intCast(std.math.clamp(@as(i64, a) << @intCast(std.math.clamp(n, 0, 31)), std.math.minInt(i32), std.math.maxInt(i32)));
}

/// `1 << unit` entre `b`, casi exacto.
fn inverse(b: i32, unit: i32) i32 {
    const room: u5 = @intCast(@clz(b) - 1);
    const n = b << room;
    const first = @divTrunc(std.math.maxInt(i32) >> 2, n >> 16);
    const rest = ((1 << 29) -% part(n, first)) << 3;
    const out = (first << 16) +% part(rest, first);
    const less = 61 - @as(i32, room) - unit;
    return if (less <= 0) lift(out, -less) else if (less < 32) out >> @intCast(less) else 0;
}

/// `x` entre `b`, en 1/65536.
fn ratio(x: i32, b: i32) i32 {
    const room_x: u5 = @intCast(@clz(x) - 1);
    const room_b: u5 = @intCast(@clz(b) - 1);
    const n = b << room_b;
    const first = @divTrunc(std.math.maxInt(i32) >> 2, n >> 16);
    var out = part(x << room_x, first);
    const rest = (x << room_x) -% (high(n, out) << 3);
    out +%= part(rest, first);
    const less = 13 + @as(i32, room_x) - room_b;
    return if (less < 0) lift(out, -less) else if (less < 32) out >> @intCast(less) else 0;
}

/// 2 elevado a `x / 128`.
fn power(x: i32) i32 {
    const whole = @as(i32, 1) << @intCast(x >> 7);
    const f = x & 127;
    const bend = (-174 * f * (128 - f) >> 16) + f;
    return whole + (if (x < 2048) whole * bend >> 7 else (whole >> 7) * bend);
}

// -------------------------------------------------------- forma de la boca

const Bend = [16]i32;

/// De la forma en 32768 partes de media vuelta a los pesos del filtro, en 1/4096.
fn filter(shape: *const [16]i16, order: usize) Bend {
    const place: []const u8 = if (order == 16) &.{ 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1 } else &.{ 0, 9, 6, 3, 4, 5, 8, 1, 2, 7 };
    var turns: [16]i64 = undefined;
    for (place, shape[0..order]) |p, s| {
        const i: usize = @intCast(s >> 8);
        const from = codes.cosines[i];
        turns[p] = (from * 256 + (codes.cosines[i + 1] - from) * (s & 255) + 8) >> 4;
    }
    const half = order / 2;
    var two: [2][9]i64 = undefined;
    for (&two, 0..) |*p, side| {
        p[0] = 1 << 16;
        p[1] = -turns[side];
        for (1..half) |k| {
            const c = turns[2 * k + side];
            p[k + 1] = 2 * p[k - 1] - (c * p[k] + 32768 >> 16);
            var j = k;
            while (j > 1) : (j -= 1) p[j] += p[j - 2] - (c * p[j - 1] + 32768 >> 16);
            p[1] -= c;
        }
    }
    var a: Bend = @splat(0);
    for (0..half) |k| {
        const sum = two[0][k + 1] + two[0][k];
        const gap = two[1][k + 1] - two[1][k];
        a[k] = @truncate(-gap - sum);
        a[order - k - 1] = @truncate(gap - sum);
    }
    // Que quepan.
    for (0..10) |round| {
        var top: usize = 0;
        for (a[0..order], 0..) |v, i| {
            if (@abs(v) > @abs(a[top])) top = i;
        }
        const most: i32 = @intCast(@min(@abs(a[top]) +| 16 >> 5, 163838));
        if (most <= 32767) break;
        soften(a[0..order], 65470 - @divTrunc((most - 32767) << 14, most * @as(i32, @intCast(top + 1)) >> 2));
        if (round == 9) for (a[0..order]) |*v| {
            v.* = @as(i32, small(near(v.*, 5))) << 5;
        };
    }
    // Y que no se embale.
    for (0..16) |i| {
        var out: Bend = @splat(0);
        for (out[0..order], a[0..order]) |*o, v| o.* = near(v, 5);
        if (steady(out[0..order])) return out;
        soften(a[0..order], 65536 - (@as(i32, 2) << @intCast(i)));
    }
    return @splat(0);
}

fn soften(a: []i32, by: i32) void {
    var now: i64 = by;
    for (a) |*v| {
        v.* = @truncate(v.* * now >> 16);
        now = now * by + 32768 >> 16;
    }
}

/// Si el filtro acaba callándose solo.
fn steady(a: []const i32) bool {
    var now: Bend = undefined;
    var sum: i32 = 0;
    for (now[0..a.len], a) |*o, v| {
        o.* = v << 12;
        sum += v;
    }
    if (sum >= 4096) return false;
    var gain: i32 = 1 << 30;
    var k = a.len;
    while (k > 0) {
        k -= 1;
        if (@abs(now[k]) > 16773022) return false;
        const back = -now[k] << 7;
        const by = (1 << 30) - high(back, back);
        gain = high(gain, by) << 2;
        if (gain < 107374) return false;
        const bits = log(by);
        const less: u5 = @intCast(bits - 16);
        const first = @divTrunc((1 << 29) - 1, by >> (less + 1));
        const rest = (1 << 29) - part(by << @intCast(15 - @as(i32, less)), first);
        const up: i64 = (first << 16) + (@as(i32, @truncate(@as(i64, rest) * first >> 13)));
        const old = now;
        for (now[0..k], 0..) |*o, n| {
            const v = old[n] -| @as(i32, @truncate(@as(i64, old[k - n - 1]) * back + (1 << 30) >> 31));
            const w = (v * up >> @intCast(bits - 1)) + 1 >> 1;
            if (w != @as(i32, @truncate(w))) return false;
            o.* = @intCast(w);
        }
    }
    return true;
}

/// Separa los puntos de la forma lo mínimo que hace falta.
fn spread(shape: []i16, apart: []const i32) void {
    const n = shape.len;
    for (0..20) |_| {
        var worst: i32 = std.math.maxInt(i32);
        var at: usize = 0;
        for (apart, 0..) |least, i| {
            const from: i32 = if (i == 0) 0 else shape[i - 1];
            const to: i32 = if (i == n) 32768 else shape[i];
            if (to - from - least < worst) {
                worst = to - from - least;
                at = i;
            }
        }
        if (worst >= 0) return;
        if (at == 0) shape[0] = @intCast(apart[0]) else if (at == n) shape[n - 1] = @intCast(32768 - apart[n]) else {
            const half = apart[at] >> 1;
            var low = half;
            for (apart[0..at]) |v| low += v;
            var top = 32768 - half;
            for (apart[at + 1 ..]) |v| top -= v;
            const middle = @min(@max((@as(i32, shape[at - 1]) + shape[at] + 1) >> 1, low), top);
            shape[at - 1] = @intCast(middle - half);
            shape[at] = @intCast(middle - half + apart[at]);
        }
    }
    std.mem.sort(i16, shape, {}, std.sort.asc(i16));
    shape[0] = @intCast(@max(shape[0], apart[0]));
    for (1..n) |i| shape[i] = small(@max(shape[i], @as(i32, shape[i - 1]) + apart[i]));
    shape[n - 1] = @intCast(@min(shape[n - 1], 32768 - apart[n]));
    var i = n - 1;
    while (i > 0) : (i -= 1) shape[i - 1] = @intCast(@min(shape[i - 1], shape[i] - apart[i]));
}

// ---------------------------------------------------------------- un canal

/// Cómo se apoya un trozo en el anterior.
const Lean = enum { alone, alone_same_echo, on_last };

/// Lo que se lee de un trozo, sin deshacer.
const Notes = struct {
    /// 0, callado; 1, un siseo; 2, voz con tono.
    kind: u8 = 0,
    offset: u8 = 0,
    gains: [4]i32 = undefined,
    shape: u8 = 0,
    fixes: [16]i32 = undefined,
    mix: i32 = 4,
    lag: i32 = 0,
    bend: u8 = 0,
    book: u8 = 0,
    echoes: [4]u8 = undefined,
    scale: u8 = 0,
    seed: i32 = 0,
};

const most_frame = 320;

const Channel = struct {
    khz: usize = 0,
    /// De cinco milisegundos: dos o cuatro.
    quarters: usize = 0,
    /// Lo último que sonó; al final queda sitio para medio trozo.
    past: [most_frame + 160]i16 = @splat(0),
    tail: [16]i32 = @splat(0),
    gain: i32 = 65536,
    last_gain: i32 = 0,
    last_kind: u8 = 0,
    last_lag: i32 = 0,
    last_shape: [16]i16 = @splat(0),
    fresh: bool = true,
    notes: Notes = .{},
    pulses: [most_frame]i32 = undefined,
    voiced: [3]bool = @splat(false),
    spare: [3]bool = @splat(false),
    up: Up = .{},

    fn size(c: *const Channel) usize {
        return c.quarters * 5 * c.khz;
    }

    fn setup(c: *Channel, khz: usize, quarters: usize) void {
        if (c.khz != khz) {
            c.up = .init(khz);
            c.silence();
        }
        c.khz = khz;
        c.quarters = quarters;
    }

    fn silence(c: *Channel) void {
        c.past = @splat(0);
        c.tail = @splat(0);
        c.last_gain = 10;
        c.fresh = true;
    }

    fn read(c: *Channel, r: *Range, active: bool, lean: Lean) void {
        const n = &c.notes;
        const mark = if (active) r.pick(&codes.kind_active, 8) + 2 else r.pick(&codes.kind_idle, 8);
        n.kind = @intCast(mark >> 1);
        n.offset = @intCast(mark & 1);
        n.gains[0] = if (lean == .on_last) @intCast(r.pick(&codes.gain_change, 8)) else blk: {
            const top = r.pick(&codes.gain_high[n.kind], 8);
            break :blk @intCast(top << 3 | r.pick(&codes.even_8, 8));
        };
        for (n.gains[1..c.quarters]) |*g| g.* = @intCast(r.pick(&codes.gain_change, 8));

        const own = c.book();
        n.shape = @intCast(r.pick(&own.pick[n.kind >> 1], 8));
        for (n.fixes[0..own.order], 0..) |*f, i| {
            const pair = own.choose[(n.shape * own.order + i) / 2];
            var v: i32 = @intCast(r.pick(&own.fix[if (i & 1 == 0) pair >> 1 & 7 else pair >> 5], 8));
            if (v == 0) v -= @intCast(r.pick(&codes.shape_more, 8)) else if (v == 8) v += @intCast(r.pick(&codes.shape_more, 8));
            f.* = v - 4;
        }
        n.mix = if (c.quarters == 4) @intCast(r.pick(&codes.shape_mix, 8)) else 4;

        if (n.kind == 2) {
            const change: i32 = if (lean == .on_last and c.last_kind == 2) @intCast(r.pick(&codes.lag_change, 8)) else 0;
            if (change > 0) n.lag = c.last_lag + change - 9 else {
                n.lag = @intCast(r.pick(&codes.lag_high, 8) * c.khz / 2);
                n.lag += @intCast(r.pick(switch (c.khz) {
                    8 => &codes.even_4,
                    12 => &codes.even_6,
                    else => &codes.even_8,
                }, 8));
            }
            c.last_lag = n.lag;
            const long = c.quarters == 4;
            n.bend = @intCast(r.pick(if (c.khz == 8)
                (if (long) &codes.bend_long_narrow else &codes.bend_short_narrow)
            else
                (if (long) &codes.bend_long else &codes.bend_short), 8));
            n.book = @intCast(r.pick(&codes.echo_book, 8));
            for (n.echoes[0..c.quarters]) |*e| e.* = @intCast(r.pick(switch (n.book) {
                0 => &codes.echo_pick_0,
                1 => &codes.echo_pick_1,
                else => &codes.echo_pick_2,
            }, 8));
            n.scale = if (lean == .alone) @intCast(r.pick(&codes.echo_scale, 8)) else 0;
        }
        c.last_kind = n.kind;
        n.seed = @intCast(r.pick(&codes.even_4, 8));
        c.readPulses(r);
    }

    fn book(c: *const Channel) *const codes.Shape {
        return if (c.khz == 16) &codes.wide else &codes.narrow;
    }

    /// Los golpes, de dieciséis en dieciséis: cuántos, dónde, lo menudo y los signos.
    fn readPulses(c: *Channel, r: *Range) void {
        const n = &c.notes;
        const rate = r.pick(&codes.rates[n.kind >> 1], 8);
        const blocks = (c.size() + 15) / 16;
        var counts: [20]u32 = undefined;
        var shifts: [20]u32 = @splat(0);
        for (counts[0..blocks], shifts[0..blocks]) |*count, *shift| {
            count.* = r.pick(&codes.counts[rate], 8);
            while (count.* == 17) {
                shift.* += 1;
                count.* = r.pick(codes.counts[9][@intFromBool(shift.* == 10)..], 8);
            }
        }
        var all: [20][16]i32 = @splat(@splat(0));
        for (all[0..blocks], counts[0..blocks]) |*own, count| share(r, own, count);
        for (all[0..blocks], shifts[0..blocks]) |*own, shift| if (shift > 0) {
            for (own) |*p| for (0..shift) |_| {
                p.* = p.* << 1 | @as(i32, @intCast(r.pick(&codes.low_bit, 8)));
            };
        };
        for (all[0..blocks], counts[0..blocks], shifts[0..blocks]) |*own, count, shift| if (count > 0 or shift > 0) {
            const sign = [2]u8{ codes.signs[n.kind * 2 + n.offset][@min(count, 6)], 0 };
            for (own) |*p| if (p.* > 0 and r.pick(&sign, 8) == 0) {
                p.* = -p.*;
            };
        };
        for (&c.pulses, 0..) |*p, i| p.* = all[i / 16][i % 16];
    }

    /// Reparte los golpes: cuántos van a cada mitad, y otra vez en cada una.
    fn share(r: *Range, out: []i32, count: u32) void {
        if (count == 0) return;
        if (out.len == 1) {
            out[0] = @intCast(count);
            return;
        }
        const table: []const u8 = switch (out.len) {
            16 => &codes.split_3,
            8 => &codes.split_2,
            4 => &codes.split_1,
            else => &codes.split_0,
        };
        const left = r.pick(table[codes.split_from[count]..], 8);
        share(r, out[0 .. out.len / 2], left);
        share(r, out[out.len / 2 ..], count - left);
    }

    fn readShape(c: *Channel) [16]i16 {
        const own = c.book();
        const n = &c.notes;
        const start = own.start[n.shape * own.order ..][0..own.order];
        var out: [16]i16 = @splat(0);
        var after: i32 = 0;
        var i = own.order;
        while (i > 0) {
            i -= 1;
            const pair = own.choose[(n.shape * own.order + i) / 2];
            const list = if (i & 1 == 0) pair & 1 else pair >> 4 & 1;
            const guess = if (i + 1 < own.order) after * own.lean[i + list * (own.order - 1)] >> 8 else 0;
            const f = n.fixes[i];
            after = guess + part((f << 10) - std.math.sign(f) * 102, own.step);
            const left: i32 = @as(i32, start[i]) - if (i == 0) 0 else start[i - 1];
            const right: i32 = @as(i32, if (i + 1 == own.order) 256 else start[i + 1]) - start[i];
            const square = (@divTrunc(1024, left) + @divTrunc(1024, right)) << 16;
            const l = log(square);
            const y = @as(i32, if (l & 1 == 1) 32768 else 46214) >> @intCast((32 - l) >> 1);
            const weight = y + part(213 * (square >> @intCast(l - 8) & 127), y);
            out[i] = @intCast(std.math.clamp((@as(i32, start[i]) << 7) + @divTrunc(after << 14, weight), 0, 32767));
        }
        spread(out[0..own.order], own.apart);
        return out;
    }

    /// Hace sonar lo leído.
    fn play(c: *Channel, lean: Lean, out: []i16) void {
        const n = &c.notes;
        const order = c.book().order;
        const step = 5 * c.khz;
        const keep = 20 * c.khz;
        const total = c.size();

        const shape = c.readShape();
        var filters: [2]Bend = undefined;
        filters[1] = filter(&shape, order);
        const mixed = !c.fresh and n.mix < 4;
        filters[0] = if (mixed) blk: {
            var half: [16]i16 = @splat(0);
            for (half[0..order], c.last_shape[0..order], shape[0..order]) |*o, old, new| o.* = @intCast(old + (n.mix * (@as(i32, new) - old) >> 2));
            break :blk filter(&half, order);
        } else filters[1];
        c.last_shape = shape;

        var strikes: [most_frame]i32 = undefined;
        var seed: u32 = @bitCast(n.seed);
        const offset = codes.offsets[n.kind >> 1][n.offset] << 4;
        for (strikes[0..total], c.pulses[0..total]) |*e, p| {
            seed = seed *% 196314165 +% 907633515;
            const v = (p << 14) -% std.math.sign(p) * (80 << 4) + offset;
            e.* = if (seed >> 31 == 1) -v else v;
            seed +%= @bitCast(p);
        }

        // Lo ya oído, sin la forma de la boca.
        var bare: [2 * most_frame]i32 = undefined;
        var at = keep;
        var line: [16 + 80]i32 = undefined;
        line[0..16].* = c.tail;
        for (0..c.quarters) |k| {
            const a = filters[k >> 1][0..order];
            if (k == 0 and lean != .on_last) c.last_gain = @max(n.gains[0], c.last_gain - 16) else {
                const change = n.gains[k] - 4;
                const limit = 8 + c.last_gain;
                c.last_gain += if (change > limit) 2 * change - limit else change;
            }
            c.last_gain = std.math.clamp(c.last_gain, 0, 63);
            const gain = power(@min(part(0x1D1C71, c.last_gain) + 2090, 3967));
            var under = inverse(gain, 47);
            const fit = if (gain != c.gain) ratio(c.gain, gain) else 1 << 16;
            if (gain != c.gain) for (line[0..16]) |*v| {
                v.* = part(fit, v.*);
            };
            c.gain = gain;

            var residue: [80]i32 = undefined;
            const now = strikes[k * step ..][0..step];
            if (n.kind == 2) {
                const lag: usize = @intCast(c.lagOf(k));
                if (k == 0 or (k == 2 and mixed)) {
                    if (k == 2) @memcpy(c.past[keep..][0 .. 2 * step], out[0 .. 2 * step]);
                    if (k == 0) under = part(under, codes.echo_scales[n.scale]) << 2;
                    const from = keep - lag - 2;
                    for (from..keep) |i| {
                        const p = c.past[i + k * step - order ..][0 .. order + 1];
                        var sum = @as(i32, p[order]) << 12;
                        for (a, 0..) |w, j| sum -%= w * p[order - 1 - j];
                        bare[at - keep + i] = part(under, small(near(sum, 12)));
                    }
                } else if (fit != 1 << 16) for (bare[at - lag - 2 .. at]) |*v| {
                    v.* = part(fit, v.*);
                };
                const taps = switch (n.book) {
                    0 => &codes.echo_0[n.echoes[k]],
                    1 => &codes.echo_1[n.echoes[k]],
                    else => &codes.echo_2[n.echoes[k]],
                };
                for (&residue, 0..) |*o, i| {
                    if (i == step) break;
                    var guess: i32 = 2;
                    for (taps, 0..) |t, j| guess +%= part(bare[at - lag + 2 - j], @as(i32, t) << 7);
                    o.* = now[i] +% (guess << 1);
                    bare[at] = o.* << 1;
                    at += 1;
                }
            } else @memcpy(residue[0..step], now);

            const loud = gain >> 6;
            for (0..step) |i| {
                var guess: i32 = @intCast(order / 2);
                for (a, 0..) |w, j| guess +%= part(line[15 + i - j], w);
                line[16 + i] = residue[i] +% (guess << 4);
                out[k * step + i] = small(near(part(line[16 + i], loud), 8));
            }
            line[0..16].* = line[step..][0..16].*;
        }
        c.tail = line[0..16].*;
        c.fresh = false;
        c.remember(out);
    }

    fn remember(c: *Channel, out: []const i16) void {
        const keep = 20 * c.khz;
        std.mem.copyForwards(i16, c.past[0 .. keep - out.len], c.past[out.len..keep]);
        @memcpy(c.past[keep - out.len ..][0..out.len], out);
    }

    /// Cada cuánto se repite el tono en un cuarto.
    fn lagOf(c: *const Channel, k: usize) i32 {
        const n = &c.notes;
        const least: i32 = @intCast(2 * c.khz);
        const bend: i32 = if (c.quarters == 4)
            (if (c.khz == 8) codes.bends_long_narrow[n.bend][k] else codes.bends_long[n.bend][k])
        else
            (if (c.khz == 8) codes.bends_short_narrow[n.bend][k] else codes.bends_short[n.bend][k]);
        return std.math.clamp(least + n.lag + bend, least, 9 * least);
    }
};

// ---------------------------------------------------- de su ritmo al de todos

/// Pasa de 8, 12 o 16 mil muestras por segundo a 48 mil: primero el doble y luego entre medias.
const Up = struct {
    khz: usize = 8,
    hold: usize = 0,
    step: u32 = 0,
    state: [2][3]i32 = @splat(@splat(0)),
    ends: [8]i16 = @splat(0),
    wait: [16]i16 = @splat(0),

    fn init(khz: usize) Up {
        var step: u32 = @intCast((khz * 1000 << 15) / 48000 << 2);
        while (step * 48000 >> 16 < khz * 2000) step += 1;
        return .{ .khz = khz, .step = step, .hold = switch (khz) {
            8 => 0,
            12 => 4,
            else => 7,
        } };
    }

    fn run(u: *Up, in: []const i16, out: []i16) void {
        const first = u.khz - u.hold;
        @memcpy(u.wait[u.hold..][0..first], in[0..first]);
        u.piece(u.wait[0..u.khz], out[0..48]);
        var from = first;
        var to: usize = 48;
        while (to < out.len) {
            const n = @min(10 * u.khz, in.len - u.hold - from);
            u.piece(in[from..][0..n], out[to..][0 .. n * 48 / u.khz]);
            from += n;
            to += n * 48 / u.khz;
        }
        @memcpy(u.wait[0..u.hold], in[in.len - u.hold ..]);
    }

    fn piece(u: *Up, in: []const i16, out: []i16) void {
        var room: [8 + 320]i16 = undefined;
        room[0..8].* = u.ends;
        for (in, 0..) |x, i| inline for (.{ codes.up_even, codes.up_odd }, 0..) |by, odd| {
            const s = &u.state[odd];
            var v = @as(i32, x) << 10;
            inline for (0..3) |k| {
                const gap = v -% s[k];
                const move = (if (k == 2) gap else 0) +% part(gap, by[k]);
                const next = s[k] +% move;
                s[k] = v +% move;
                v = next;
            }
            room[8 + 2 * i + odd] = small(near(v, 10));
        };
        for (out, 0..) |*o, i| {
            const at = @as(u32, @intCast(i)) * u.step;
            const p = room[at >> 16 ..][0..8];
            const k = (at & 0xFFFF) * 12 >> 16;
            var sum: i32 = 0;
            for (codes.between[k], p[0..4]) |w, v| sum += w * v;
            for (0..4) |j| sum += codes.between[11 - k][3 - j] * p[4 + j];
            o.* = small(near(sum, 15));
        }
        u.ends = room[2 * in.len ..][0..8].*;
    }
};

// ---------------------------------------------------------------- los dos

pub const Voice = struct {
    channels: [2]Channel = .{ .{}, .{} },
    count: usize = 0,
    lean: [2]i32 = @splat(0),
    ends: [2][2]i16 = @splat(@splat(0)),
    only_mid: bool = false,

    /// Empezar de nuevo, pero sin olvidar cómo se reparten los lados.
    pub fn reset(v: *Voice) void {
        v.channels = .{ .{}, .{} };
    }

    fn readLean(r: *Range) [2]i32 {
        const both = r.pick(&codes.stereo_joint, 8);
        var out: [2]i32 = undefined;
        for (&out, [2]u32{ both / 5, both % 5 }) |*o, top| {
            const i = r.pick(&codes.even_3, 8) + 3 * top;
            const fine: i32 = @intCast(2 * r.pick(&codes.even_5, 8) + 1);
            const from: i32 = codes.stereo_steps[i];
            o.* = from + part(codes.stereo_steps[i + 1] - from, 6554) * fine;
        }
        out[0] -= out[1];
        return out;
    }

    /// Un trozo entero, de 10 a 60 milisegundos. Deja los dos canales a 48 mil muestras.
    pub fn decode(v: *Voice, r: *Range, khz: usize, ms: usize, count: usize, out: *[2][]i16) void {
        const c = &v.channels;
        if (count > v.count) c[1] = .{};
        const collapse = count == 1 and v.count == 2 and khz == c[0].khz;
        for (c[0..count]) |*own| own.setup(khz, if (ms == 10) 2 else 4);
        if (count == 2 and v.count == 1) {
            v.lean = @splat(0);
            v.ends[1] = @splat(0);
            c[1].up = c[0].up;
        }
        v.count = count;
        const frames = @max(ms / 20, 1);

        var any: [2]bool = undefined;
        for (c[0..count], 0..) |*own, n| {
            for (own.voiced[0..frames]) |*f| f.* = r.flag(1);
            any[n] = r.flag(1);
        }
        for (c[0..count], any[0..count]) |*own, some| {
            own.spare = .{ some, false, false };
            if (some and frames > 1) {
                const mask = 1 + r.pick(if (frames == 2) &codes.spare_two else &codes.spare_three, 8);
                for (&own.spare, 0..) |*f, i| f.* = mask >> @intCast(i) & 1 == 1;
            }
        }
        // Lo repetido por si se perdió algo: hay que leerlo para llegar a lo demás.
        for (0..frames) |i| for (c[0..count], 0..) |*own, n| if (own.spare[i]) {
            if (count == 2 and n == 0) {
                _ = readLean(r);
                if (!c[1].spare[i]) _ = r.pick(&codes.mid_only, 8);
            }
            own.read(r, true, if (i > 0 and own.spare[i - 1]) .on_last else .alone);
        };

        for (0..frames) |i| {
            var lean: [2]i32 = @splat(0);
            var only_mid = false;
            if (count == 2) {
                lean = readLean(r);
                if (!c[1].voiced[i]) only_mid = r.pick(&codes.mid_only, 8) == 1;
                if (!only_mid and v.only_mid) {
                    c[1].silence();
                    c[1].last_kind = 0;
                }
            }
            const total = c[0].size();
            var both: [2][most_frame + 2]i16 = undefined;
            for (c[0..count], 0..) |*own, n| {
                const to = both[n][2..][0..total];
                if (n == 1 and only_mid) {
                    @memset(to, 0);
                    continue;
                }
                const how: Lean = if (i == 0) .alone else if (n == 1 and v.only_mid) .alone_same_echo else .on_last;
                own.read(r, own.voiced[i], how);
                own.play(how, to);
            }
            for (both[0..count], v.ends[0..count]) |*b, *e| {
                b[0..2].* = e.*;
                e.* = b[total..][0..2].*;
            }
            if (count == 2) v.apart(&both, lean, khz, total);
            v.only_mid = only_mid;

            const size = total * 48 / khz;
            var to: [2][]i16 = undefined;
            for (&to, out) |*t, o| t.* = o[i * size ..][0..size];
            for (c[0..count], both[0..count], to[0..count]) |*own, *b, t| own.up.run(b[1..][0..total], t);
            if (collapse) c[1].up.run(both[0][1..][0..total], to[1]) else if (count == 1) @memcpy(to[1], to[0]);
        }
    }

    /// Del centro y el lado a la izquierda y la derecha.
    fn apart(v: *Voice, both: *[2][most_frame + 2]i16, lean: [2]i32, khz: usize, total: usize) void {
        const ramp = 8 * khz;
        const unit: i32 = @intCast(65536 / ramp);
        var now = v.lean;
        var move: [2]i32 = undefined;
        for (&move, lean, v.lean) |*m, to, from| m.* = near((to - from) *% unit, 16);
        const mid, const side = .{ &both[0], &both[1] };
        for (0..total) |i| {
            if (i < ramp) {
                for (&now, move) |*x, m| x.* += m;
            } else now = lean;
            const soft = (@as(i32, mid[i]) + mid[i + 2] + 2 * @as(i32, mid[i + 1])) << 9;
            const sum = (@as(i32, side[i + 1]) << 8) +% part(soft, now[0]) +% part(@as(i32, mid[i + 1]) << 11, now[1]);
            side[i + 1] = small(near(sum, 8));
        }
        v.lean = lean;
        for (mid[1..][0..total], side[1..][0..total]) |*m, *s| {
            const x: i32 = m.*;
            const y: i32 = s.*;
            m.* = small(x + y);
            s.* = small(x - y);
        }
    }
};
