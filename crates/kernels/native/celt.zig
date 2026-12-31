//! La mitad de Opus hecha para la música (CELT).
//!
//! El sonido va en tonos, repartidos en 21 bandas como las del oído. De cada banda se guarda
//! cuánta fuerza lleva y, aparte, su dibujo: unos pocos golpes contados que se giran y se
//! reparten. Cuántos bits toca a cada banda lo deduce el que lee, así que esas cuentas van en
//! enteros y no pueden salir distintas; lo demás puede ir con decimales.

const std = @import("std");
const codes = @import("codesopus.zig");
const Range = @import("range.zig").Range;
const Tones = @import("tones.zig").Tones;

const bands = 21;
const overlap = 120;
/// Lo que hay que recordar para el filtro del tono.
const past = 1026;
pub const most = 960;

fn edge(i: usize) usize {
    return codes.edges[i];
}

// ------------------------------------------------------------ dibujo de golpes

/// De cuántas formas se reparten `k` golpes en `n` sitios empezando por uno positivo.
const ways = blk: {
    @setEvalBranchQuota(20000);
    var t: [15][178]u32 = @splat(@splat(0));
    t[0][0] = 1;
    for (1..15) |n| for (1..178) |k| {
        t[n][k] = t[n - 1][k] +% t[n][k - 1] +% t[n - 1][k - 1];
    };
    break :blk t;
};

inline fn waysOf(n: usize, k: usize) u32 {
    return ways[@min(n, k)][@max(n, k)];
}

/// Lee el dibujo y devuelve la suma de cuadrados.
fn readPulses(r: *Range, out: []i32, count: usize) f32 {
    var k = count;
    var i = r.even(waysOf(out.len, k) +% waysOf(out.len, k + 1));
    var sum: i32 = 0;
    for (out, 0..) |*y, at| {
        if (k == 0) {
            @memset(out[at..], 0);
            break;
        }
        const n = out.len - at;
        const half = waysOf(n, k + 1);
        const minus = i >= half;
        if (minus) i -= half;
        const before = k;
        var p = waysOf(n, k);
        while (p > i) {
            k -= 1;
            p = waysOf(n, k);
        }
        i -= p;
        const v: i32 = @intCast(before - k);
        y.* = if (minus) -v else v;
        sum += v * v;
    }
    return @floatFromInt(sum);
}

fn turn(x: []f32, step: usize, c: f32, s: f32) void {
    if (x.len <= step) return;
    for (0..x.len - step) |i| pair(x, i, step, c, s);
    if (x.len <= 2 * step) return;
    var i = x.len - 2 * step;
    while (i > 0) {
        i -= 1;
        pair(x, i, step, c, s);
    }
}

inline fn pair(x: []f32, i: usize, step: usize, c: f32, s: f32) void {
    @setRuntimeSafety(false);
    const a, const b = .{ x[i], x[i + step] };
    x[i + step] = c * b + s * a;
    x[i] = c * a - s * b;
}

/// Reparte los golpes entre sus vecinos para que no suenen a pitidos.
fn smear(x: []f32, blocks: usize, count: usize, spread: u32) void {
    if (2 * count >= x.len or spread == 0) return;
    const factor = ([3]usize{ 15, 10, 5 })[spread - 1];
    const gain = @as(f32, @floatFromInt(x.len)) / @as(f32, @floatFromInt(x.len + factor * count));
    const angle = gain * gain / 2 * std.math.pi / 2;
    const c, const s = .{ @cos(angle), @sin(angle) };
    var far: usize = 0;
    if (x.len >= 8 * blocks) {
        far = 1;
        while ((far * far + far) * blocks + (blocks >> 2) < x.len) far += 1;
    }
    const size = x.len / blocks;
    for (0..blocks) |b| {
        const own = x[b * size ..][0..size];
        if (far > 0) turn(own, far, s, c);
        turn(own, 1, c, s);
    }
}

fn scale(x: []f32, gain: f32) void {
    var sum: f32 = 1e-15;
    for (x) |v| sum += v * v;
    const by = gain / @sqrt(sum);
    for (x) |*v| v.* *= by;
}

fn haar(x: []f32, step: usize) void {
    for (0..step) |i| {
        var j = i;
        while (j + step < x.len) : (j += 2 * step) {
            const a, const b = .{ x[j] * std.math.sqrt1_2, x[j + step] * std.math.sqrt1_2 };
            x[j] = a + b;
            x[j + step] = a - b;
        }
    }
}

const orders = [_]u8{ 0, 0, 1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5 };

/// Junta lo de cada momento, o lo vuelve a mezclar.
fn sortTimes(copy: *[176]f32, x: []f32, step: usize, ordered: bool, comptime back: bool) void {
    @memcpy(copy[0..x.len], x);
    const size = x.len / step;
    for (0..step) |i| {
        const to = size * if (ordered) orders[step + i] else i;
        for (0..size) |j| {
            if (back) x[j * step + i] = copy[to + j] else x[to + j] = copy[j * step + i];
        }
    }
}

// ------------------------------------------------------------ cuentas exactas

fn part(a: i32, b: i32) i32 {
    return @as(i32, @as(i16, @truncate(a))) * @as(i16, @truncate(b)) + 16384 >> 15;
}

fn cosine(x: i32) i32 {
    const s = 4096 + x * x >> 13;
    return 1 + (32767 - s) + part(s, -7651 + part(s, 8277 + part(-626, s)));
}

/// El logaritmo de la tangente, en 1/2048.
fn slope(sine: i32, cos: i32) i32 {
    const a = 32 - @as(i32, @clz(sine));
    const b = 32 - @as(i32, @clz(cos));
    const s = sine << @intCast(15 - a);
    const c = cos << @intCast(15 - b);
    return (a - b) * 2048 + part(s, part(s, -2597) + 7932) - part(c, part(c, -2597) + 7932);
}

fn costOf(band: usize, size: i32) []const u8 {
    const from = codes.cost_from[@intCast(size + 1)][band];
    return if (from < 0) &.{0} else codes.costs[@intCast(from)..];
}

/// Leer el dibujo de las bandas.
const Reader = struct {
    r: *Range,
    band: usize = 0,
    spread: u32,
    same_from: usize,
    change: i32 = 0,
    left: i32 = 0,
    seed: *u32,
    // Sitio de trabajo, para no pedirlo en cada banda.
    room: [176]f32 = undefined,
    copy: [176]f32 = undefined,
    pulses: [176]i32 = undefined,

    fn random(q: *Reader) u32 {
        q.seed.* = q.seed.* *% 1664525 +% 1013904223;
        return q.seed.*;
    }

    fn sign(q: *Reader, x: *f32) void {
        x.* = 1;
        if (q.left >= 8) {
            if (q.r.bits(1) == 1) x.* = -1;
            q.left -= 8;
        }
    }

    const Angle = struct { theta: i32, mid: i32, side: i32, lean: i32, flip: bool, used: i32 };

    /// Cómo se reparte la fuerza entre dos mitades.
    fn angle(q: *Reader, n: usize, bits: i32, blocks: usize, size: i32, both: bool) Angle {
        const r = q.r;
        const num: i32 = @intCast(n);
        const cap = codes.band_logs[q.band] + size * 8;
        const offset = (cap >> 1) - @as(i32, if (both and n == 2) 16 else 4);
        const free = 2 * num - @as(i32, if (both and n == 2) 2 else 1);
        const want = @min(64, bits - cap - 32, @divTrunc(bits + free * offset, free));
        var steps: i32 = 1;
        if (want >= 4) {
            const fine = [8]i32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
            steps = (fine[@intCast(want & 7)] >> @intCast(14 - (want >> 3))) + 1 >> 1 << 1;
        }
        if (both and q.band >= q.same_from) steps = 1;
        const before = r.eighths();
        var out: Angle = .{ .theta = 0, .mid = 32767, .side = 0, .lean = -16384, .flip = false, .used = 0 };
        if (steps != 1) {
            const qn: u32 = @intCast(steps);
            const half = qn / 2;
            var v: u32 = undefined;
            if (both and n > 2) {
                const of = 3 * (half + 1) + half;
                const f = r.look(of);
                if (f < (half + 1) * 3) {
                    v = f / 3;
                    r.take(3 * v, 3 * v + 3, of);
                } else {
                    v = half + 1 + f - (half + 1) * 3;
                    r.take(f, f + 1, of);
                }
            } else if (blocks > 1 or both) v = r.even(qn + 1) else {
                const of = (half + 1) * (half + 1);
                const f = r.look(of);
                if (f < half * (half + 1) / 2) {
                    v = (std.math.sqrt(8 * f + 1) - 1) / 2;
                    const from = v * (v + 1) / 2;
                    r.take(from, from + v + 1, of);
                } else {
                    v = (2 * (qn + 1) - std.math.sqrt(8 * (of - f - 1) + 1)) / 2;
                    const from = of - (qn + 1 - v) * (qn + 2 - v) / 2;
                    r.take(from, from + qn + 1 - v, of);
                }
            }
            out.theta = @intCast(v * 16384 / qn);
        } else if (both and bits > 16 and q.left > 16) out.flip = r.flag(2);
        out.used = r.eighths() - before;
        if (out.theta == 16384) {
            out.mid = 0;
            out.side = 32767;
            out.lean = 16384;
        } else if (out.theta != 0) {
            out.mid = cosine(out.theta);
            out.side = cosine(16384 - out.theta);
            out.lean = part((num - 1) << 7, slope(out.side, out.mid));
        }
        return out;
    }

    fn real(v: i32) f32 {
        return @as(f32, @floatFromInt(v)) / 32768;
    }

    /// Una banda con sus dos canales juntos.
    fn couple(q: *Reader, x: []f32, y: []f32, given: i32, blocks: usize, low: ?[]const f32, size: i32, keep: []f32, fill: u32) u32 {
        const n = x.len;
        if (n == 1) {
            q.sign(&x[0]);
            q.sign(&y[0]);
            keep[0] = x[0];
            return 1;
        }
        const a = q.angle(n, given, blocks, size, true);
        const bits = given - a.used;
        const mid, const side = .{ real(a.mid), real(a.side) };
        var mask: u32 = undefined;
        if (n == 2) {
            const extra: i32 = if (a.theta != 0 and a.theta != 16384) 8 else 0;
            q.left -= a.used + extra;
            const main, const other = if (a.theta > 8192) .{ y, x } else .{ x, y };
            const way: f32 = if (extra > 0 and q.r.bits(1) == 1) -1 else 1;
            mask = q.one(main, bits - extra, blocks, low, size, keep, 1, fill);
            other[0] = -way * main[1];
            other[1] = way * main[0];
            for (x, y) |*l, *t| {
                const m, const s = .{ mid * l.*, side * t.* };
                l.* = m - s;
                t.* = m + s;
            }
        } else {
            var m = std.math.clamp(@divTrunc(bits - a.lean, 2), 0, @max(bits, 0));
            var s = bits - m;
            q.left -= a.used;
            const start = q.left;
            const all = (@as(u32, 1) << @intCast(blocks)) - 1;
            const near = if (a.theta == 16384) 0 else fill & all;
            const far = if (a.theta == 0) 0 else fill >> @intCast(blocks);
            if (m >= s) {
                mask = q.one(x, m, blocks, low, size, keep, 1, near);
                const spare = m - (start - q.left);
                if (spare > 24 and a.theta != 0) s += spare - 24;
                mask |= q.one(y, s, blocks, null, size, null, side, far);
            } else {
                mask = q.one(y, s, blocks, null, size, null, side, far);
                const spare = s - (start - q.left);
                if (spare > 24 and a.theta != 16384) m += spare - 24;
                mask |= q.one(x, m, blocks, low, size, keep, 1, near);
            }
            merge(x, y, mid);
        }
        if (a.flip) for (y) |*v| {
            v.* = -v.*;
        };
        return mask;
    }

    fn merge(x: []f32, y: []f32, mid: f32) void {
        var cross: f32 = 0;
        var side: f32 = 0;
        for (x, y) |a, b| {
            cross += a * b;
            side += b * b;
        }
        cross *= mid;
        const left = mid * mid + side - 2 * cross;
        const right = mid * mid + side + 2 * cross;
        if (left < 6e-4 or right < 6e-4) {
            @memcpy(y, x);
            return;
        }
        const l, const r = .{ 1 / @sqrt(left), 1 / @sqrt(right) };
        for (x, y) |*a, *b| {
            const m, const s = .{ mid * a.*, b.* };
            a.* = l * (m - s);
            b.* = r * (m + s);
        }
    }

    /// Una banda de un canal: puede ir más fina en tiempo o en tono de lo que toca.
    fn one(q: *Reader, x: []f32, bits: i32, given: usize, near: ?[]const f32, size: i32, keep: ?[]f32, gain: f32, filled: u32) u32 {
        const n = x.len;
        if (n == 1) {
            q.sign(&x[0]);
            if (keep) |k| k[0] = x[0];
            return 1;
        }
        var blocks = given;
        var fill = filled;
        var each = n / blocks;
        const room = &q.room;
        var low = near;
        const join: u3 = @intCast(@max(q.change, 0));
        const change = near != null and (join > 0 or (each & 1 == 0 and q.change < 0) or blocks > 1);
        if (change) {
            @memcpy(room[0..n], near.?[0..n]);
            low = room[0..n];
        }
        for (0..join) |k| {
            if (change) haar(room[0..n], @as(usize, 1) << @intCast(k));
            const pairs = [16]u8{ 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3 };
            fill = pairs[fill & 15] | @as(u32, pairs[fill >> 4 & 15]) << 2;
        }
        blocks >>= join;
        each <<= join;
        var splits: u3 = 0;
        while (each & 1 == 0 and q.change + splits < 0) : (splits += 1) {
            if (change) haar(room[0..n], blocks);
            fill |= fill << @intCast(blocks);
            blocks <<= 1;
            each >>= 1;
        }
        const long = given == 1;
        if (blocks > 1 and change) sortTimes(&q.copy, room[0..n], blocks << join, long, false);
        var mask = q.split(x, bits, blocks, low, size, gain, fill);
        if (blocks > 1) sortTimes(&q.copy, x, blocks << join, long, true);
        for (0..splits) |_| {
            blocks >>= 1;
            mask |= mask >> @intCast(blocks);
            haar(x, blocks);
        }
        for (0..join) |k| {
            const apart = [16]u8{ 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF };
            mask = apart[mask & 15];
            haar(x, @as(usize, 1) << @intCast(k));
        }
        blocks <<= join;
        if (keep) |k| {
            const by = @sqrt(@as(f32, @floatFromInt(n)));
            for (k[0..n], x) |*o, v| o.* = by * v;
        }
        return mask & (@as(u32, 1) << @intCast(blocks)) - 1;
    }

    /// Si hay bits de sobra, la banda se parte en dos; si no, se leen los golpes.
    fn split(q: *Reader, x: []f32, given: i32, blocks: usize, low: ?[]const f32, size: i32, gain: f32, filled: u32) u32 {
        const cost = costOf(q.band, size);
        const n = x.len;
        var fill = filled;
        if (size != -1 and n > 2 and given > @as(i32, cost[cost[0]]) + 12) {
            const half = n / 2;
            const less = size - 1;
            if (blocks == 1) fill = fill & 1 | fill << 1;
            const now = (blocks + 1) >> 1;
            var a = q.angle(half, given, blocks, less, false);
            const bits = given - a.used;
            if (blocks > 1 and a.theta & 0x3FFF != 0) {
                if (a.theta > 8192) a.lean -= a.lean >> @intCast(4 - less) else {
                    a.lean = @min(0, a.lean + (@as(i32, @intCast(half)) << 3 >> @intCast(5 - less)));
                }
            }
            var m = std.math.clamp(@divTrunc(bits - a.lean, 2), 0, @max(bits, 0));
            var s = bits - m;
            q.left -= a.used;
            const start = q.left;
            const near = if (a.theta == 16384) 0 else fill & (@as(u32, 1) << @intCast(now)) - 1;
            const far = if (a.theta == 0) 0 else fill >> @intCast(now);
            const second = if (low) |l| l[half..] else null;
            const up: u5 = @intCast(blocks >> 1);
            var mask: u32 = undefined;
            if (m >= s) {
                mask = q.split(x[0..half], m, now, low, less, gain * real(a.mid), near);
                const spare = m - (start - q.left);
                if (spare > 24 and a.theta != 0) s += spare - 24;
                mask |= q.split(x[half..], s, now, second, less, gain * real(a.side), far) << up;
            } else {
                mask = q.split(x[half..], s, now, second, less, gain * real(a.side), far) << up;
                const spare = s - (start - q.left);
                if (spare > 24 and a.theta != 16384) m += spare - 24;
                mask |= q.split(x[0..half], m, now, low, less, gain * real(a.mid), near);
            }
            return mask;
        }

        // Cuántos golpes se pueden pagar.
        var from: usize = 0;
        var to: usize = cost[0];
        for (0..6) |_| {
            const middle = (from + to + 1) / 2;
            if (cost[middle] >= given - 1) to = middle else from = middle;
        }
        const under: i32 = if (from == 0) -1 else cost[from];
        var k = if (given - 1 - under <= @as(i32, cost[to]) - (given - 1)) from else to;
        while (true) : (k -= 1) {
            const price: i32 = if (k == 0) 0 else @as(i32, cost[k]) + 1;
            if (q.left >= price or k == 0) {
                q.left -= price;
                break;
            }
        }
        const all = (@as(u32, 1) << @intCast(blocks)) - 1;
        if (k > 0) {
            const count = if (k < 8) k else (8 + (k & 7)) << @intCast((k >> 3) - 1);
            const y = &q.pulses;
            const by = gain / @sqrt(readPulses(q.r, y[0..n], count));
            for (x, y[0..n]) |*o, v| o.* = by * @as(f32, @floatFromInt(v));
            smear(x, blocks, count, q.spread);
            if (blocks == 1) return 1;
            const each = n / blocks;
            var mask: u32 = 0;
            for (0..blocks) |b| for (y[b * each ..][0..each]) |v| {
                if (v != 0) mask |= @as(u32, 1) << @intCast(b);
            };
            return mask;
        }
        fill &= all;
        if (fill == 0) {
            @memset(x, 0);
            return 0;
        }
        if (low) |l| {
            for (x, l[0..n]) |*o, v| o.* = v + @as(f32, if (q.random() & 0x8000 != 0) 1.0 / 256.0 else -1.0 / 256.0);
        } else for (x) |*o| {
            o.* = @floatFromInt(@as(i32, @bitCast(q.random())) >> 20);
        }
        scale(x, gain);
        return if (low == null) all else fill;
    }
};

// ------------------------------------------------------------ reparto de bits

const Plan = struct {
    bits: [bands]i32 = @splat(0),
    fine: [bands]i32 = @splat(0),
    later: [bands]bool = @splat(false),
    coded: usize = 0,
    balance: i32 = 0,
    same_from: usize = 0,
    apart: bool = false,
};

fn plan(r: *Range, start: usize, end: usize, boost: *const [bands]i32, cap: *const [bands]i32, trim: i32, given: i32, channels: usize, size: u5) Plan {
    var p: Plan = .{};
    const c: i32 = @intCast(channels);
    const floor = c * 8;
    var total: i32 = @max(given, 0);
    const skip_bit: i32 = if (total >= 8) 8 else 0;
    total -= skip_bit;
    const logs = [_]u8{ 0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37 };
    var same_bits: i32 = 0;
    var apart_bit: i32 = 0;
    if (channels == 2) {
        same_bits = logs[end - start];
        if (same_bits > total) same_bits = 0 else {
            total -= same_bits;
            if (total >= 8) apart_bit = 8;
            total -= apart_bit;
        }
    }
    var least: [bands]i32 = undefined;
    var tilt: [bands]i32 = undefined;
    var width: [bands]i32 = undefined;
    for (start..end) |j| {
        width[j] = @intCast(edge(j + 1) - edge(j));
        least[j] = @max(floor, (3 * width[j] << size << 3) >> 4);
        tilt[j] = c * width[j] * (trim - 5 - size) * @as(i32, @intCast(end - j - 1)) * (@as(i32, 1) << (size + 3)) >> 6;
        if (width[j] << size == 1) tilt[j] -= floor;
    }
    const Row = struct {
        fn get(row: usize, j: usize, w: i32, n: i32, s: u5, lean: i32) i32 {
            const v = n * w * codes.shares[row][j] << s >> 2;
            return if (v > 0) @max(0, v + lean) else v;
        }
    };
    var low: usize = 1;
    var high: usize = codes.shares.len - 1;
    while (low <= high) {
        const middle = (low + high) / 2;
        var sum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            const v = Row.get(middle, j, width[j], c, size, tilt[j]) + boost[j];
            if (v >= least[j] or done) {
                done = true;
                sum += @min(v, cap[j]);
            } else if (v >= floor) sum += floor;
        }
        if (sum > total) high = middle - 1 else low = middle + 1;
    }
    high = low;
    low -= 1;
    var skip_from = start;
    var base: [bands]i32 = undefined;
    var more: [bands]i32 = undefined;
    for (start..end) |j| {
        base[j] = Row.get(low, j, width[j], c, size, tilt[j]);
        var next = if (high >= codes.shares.len) cap[j] else Row.get(high, j, width[j], c, size, 0);
        if (next > 0) next = @max(0, next + tilt[j]);
        if (low > 0) base[j] += boost[j];
        next += boost[j];
        if (boost[j] > 0) skip_from = j;
        more[j] = @max(0, next - base[j]);
    }

    var from: i32 = 0;
    var to: i32 = 64;
    for (0..6) |_| {
        const middle = (from + to) >> 1;
        var sum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            const v = base[j] + (middle * more[j] >> 6);
            if (v >= least[j] or done) {
                done = true;
                sum += @min(v, cap[j]);
            } else if (v >= floor) sum += floor;
        }
        if (sum > total) to = middle else from = middle;
    }
    var sum: i32 = 0;
    {
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            var v = base[j] + (from * more[j] >> 6);
            if (v < least[j] and !done) v = if (v >= floor) floor else 0 else done = true;
            p.bits[j] = @min(v, cap[j]);
            sum += p.bits[j];
        }
    }

    // Las bandas de arriba se pueden dejar sin dibujo.
    var coded = end;
    while (true) : (coded -= 1) {
        const j = coded - 1;
        if (j <= skip_from) {
            total += skip_bit;
            break;
        }
        const span: i32 = @intCast(edge(coded) - edge(start));
        const each = @divTrunc(total - sum, span);
        const rest = @max(total - sum - span * each - @as(i32, @intCast(edge(j) - edge(start))), 0);
        var own = p.bits[j] + each * width[j] + rest;
        if (own >= @max(least[j], floor + 8)) {
            if (r.flag(1)) break;
            sum += 8;
            own -= 8;
        }
        sum -= p.bits[j] + same_bits;
        if (same_bits > 0) same_bits = logs[j - start];
        sum += same_bits;
        p.bits[j] = if (own >= floor) floor else 0;
        sum += p.bits[j];
    }
    p.coded = coded;
    if (same_bits > 0) p.same_from = start + r.even(@intCast(coded + 1 - start));
    if (p.same_from <= start) {
        total += apart_bit;
        apart_bit = 0;
    }
    if (apart_bit > 0) p.apart = r.flag(1);

    const span: i32 = @intCast(edge(coded) - edge(start));
    const each = @divTrunc(total - sum, span);
    var left = total - sum - span * each;
    for (start..coded) |j| {
        const extra = @min(left, width[j]);
        p.bits[j] += each * width[j] + extra;
        left -= extra;
    }
    var balance: i32 = 0;
    const two: u5 = @intCast(channels - 1);
    for (start..coded) |j| {
        const n = width[j] << size;
        p.bits[j] += balance;
        var over: i32 = undefined;
        if (n > 1) {
            over = @max(p.bits[j] - cap[j], 0);
            p.bits[j] -= over;
            const den = c * n + @intFromBool(channels == 2 and n > 2 and !p.apart and j < p.same_from);
            const weight = den * (codes.band_logs[j] + (@as(i32, size) << 3));
            var offset = (weight >> 1) - den * 21;
            if (n == 2) offset += den << 3 >> 2;
            if (p.bits[j] + offset < den * 2 << 3) offset += weight >> 2 else if (p.bits[j] + offset < den * 3 << 3) offset += weight >> 3;
            var fine: i32 = @max(0, @divTrunc(p.bits[j] + offset + (den << 2), den << 3));
            if (c * fine > p.bits[j] >> 3) fine = p.bits[j] >> two >> 3;
            fine = @min(fine, 8);
            p.later[j] = fine * (den << 3) >= p.bits[j] + offset;
            p.fine[j] = fine;
            p.bits[j] -= c * fine << 3;
        } else {
            over = @max(0, p.bits[j] - floor);
            p.bits[j] -= over;
            p.later[j] = true;
        }
        if (over > 0) {
            const fine: i32 = @min(over >> (two + 3), 8 - p.fine[j]);
            p.fine[j] += fine;
            p.later[j] = fine * c << 3 >= over - balance;
            over -= fine * c << 3;
        }
        balance = over;
    }
    p.balance = balance;
    for (coded..end) |j| {
        p.fine[j] = p.bits[j] >> two >> 3;
        p.bits[j] = 0;
        p.later[j] = p.fine[j] < 1;
    }
    return p;
}

// ------------------------------------------------------------ el trozo entero

/// El filtro que refuerza el tono: cada cuánto, cuánto y de qué forma.
const Ring = struct { lag: usize = 15, gain: f32 = 0, kind: u32 = 0 };

/// La entrada suave de cada trozo.
pub const window: [overlap]f32 = blk: {
    @setEvalBranchQuota(20000);
    var w: [overlap]f32 = undefined;
    for (&w, 0..) |*v, i| {
        const s = @sin(std.math.pi / 2.0 * (@as(f64, @floatFromInt(i)) + 0.5) / overlap);
        v.* = @floatCast(@sin(std.math.pi / 2.0 * s * s));
    }
    break :blk w;
};

const means = [bands]f32{ 6.4375, 6.25, 5.75, 5.3125, 5.0625, 4.8125, 4.5, 4.375, 4.875, 4.6875, 4.5625, 4.4375, 4.875, 4.625, 4.3125, 4.5, 4.375, 4.625, 4.75, 4.4375, 3.75 };

const Force = [2][bands]f32;

pub const Celt = struct {
    force: Force,
    before: Force,
    earlier: Force,
    sound: [2][past + most]f32,
    tail: [2][overlap]f32,
    soft: [2]f32,
    ring: Ring,
    ring_old: Ring,
    seed: u32,

    pub const empty: Celt = .{
        .force = @splat(@splat(0)),
        .before = @splat(@splat(-28)),
        .earlier = @splat(@splat(-28)),
        .sound = @splat(@splat(0)),
        .tail = @splat(@splat(0)),
        .soft = @splat(0),
        .ring = .{},
        .ring_old = .{},
        .seed = 0,
    };

    /// Lee un trozo de `120 << size` muestras. Siempre salen los dos canales, entre ±32768.
    pub fn decode(s: *Celt, r: *Range, tones: *const [4]Tones, size: u5, channels: usize, start: usize, end: usize, out: *const [2][]f32) void {
        const n = @as(usize, overlap) << size;
        const many = @as(usize, 1) << size;
        const len: i32 = @intCast(r.data.len);
        if (channels == 1) for (&s.force[0], s.force[1]) |*a, b| {
            a.* = @max(a.*, b);
        };
        var total = len * 8;
        var told = r.told();
        const silent = told >= total or (told == 1 and r.flag(15));
        if (silent) {
            r.total += total - r.told();
            told = total;
        }
        var ring: Ring = .{};
        if (start == 0 and told + 16 <= total) {
            if (r.flag(1)) {
                const octave: u5 = @intCast(r.even(6));
                ring.lag = (@as(usize, 16) << octave) + r.bits(4 + octave) - 1;
                const gain = r.bits(3);
                if (r.told() + 2 <= total) ring.kind = r.pick(&.{ 2, 1, 0 }, 2);
                ring.gain = 0.09375 * @as(f32, @floatFromInt(gain + 1));
            }
            told = r.told();
        }
        const sharp = size > 0 and told + 3 <= total and r.flag(3);
        told = r.told();
        const alone = told + 3 <= total and r.flag(3);
        s.coarse(r, size, channels, start, end, alone);

        const changes = readChanges(r, size, start, end, sharp);
        const spread: u32 = if (r.told() + 4 <= total) r.pick(&.{ 25, 23, 2, 0 }, 5) else 2;

        var cap: [bands]i32 = undefined;
        const c: i32 = @intCast(channels);
        for (&cap, codes.caps[2 * size + channels - 1], 0..) |*o, v, i| o.* = (@as(i32, v) + 64) * c * @as(i32, @intCast((edge(i + 1) - edge(i)) << size)) >> 2;
        var boosts: [bands]i32 = @splat(0);
        total <<= 3;
        told = r.eighths();
        var rare: u5 = 6;
        for (start..end) |i| {
            const width = c * @as(i32, @intCast((edge(i + 1) - edge(i)) << size));
            const unit = @min(width << 3, @max(48, width));
            var now = rare;
            while (told + (@as(i32, now) << 3) < total and boosts[i] < cap[i]) {
                const more = r.flag(now);
                told = r.eighths();
                if (!more) break;
                boosts[i] += unit;
                total -= unit;
                now = 1;
            }
            if (boosts[i] > 0) rare = @max(2, rare - 1);
        }
        const trim: i32 = if (told + 48 <= total) @intCast(r.pick(&.{ 126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0 }, 7)) else 5;
        var bits = (len * 64) - r.eighths() - 1;
        const refill: i32 = if (sharp and size >= 2 and bits >= (@as(i32, size) + 2) << 3) 8 else 0;
        bits -= refill;
        const p = plan(r, start, end, &boosts, &cap, trim, bits, channels, size);

        for (start..end) |i| if (p.fine[i] > 0) for (0..channels) |ch| {
            const v: f32 = @floatFromInt(r.bits(@intCast(p.fine[i])));
            s.force[ch][i] += (v + 0.5) / @as(f32, @floatFromInt(@as(u32, 1) << @intCast(p.fine[i]))) - 0.5;
        };

        var tone: [2][most]f32 = undefined;
        for (tone[0..channels]) |*t| @memset(t[0..n], 0);
        var masks: [bands][2]u32 = @splat(@splat(0));
        readBands(r, &tone, &masks, &p, &changes, len * 64 - refill, size, channels, start, end, sharp, spread, &s.seed);
        const fix = refill > 0 and r.bits(1) == 1;

        var left = len * 8 - r.told();
        for ([2]bool{ false, true }) |later| for (start..end) |i| {
            if (left < c) break;
            if (p.fine[i] >= 8 or p.later[i] != later) continue;
            for (0..channels) |ch| {
                const v = @as(f32, @floatFromInt(r.bits(1))) - 0.5;
                s.force[ch][i] += v / @as(f32, @floatFromInt(@as(u32, 2) << @intCast(p.fine[i])));
                left -= 1;
            }
        };
        if (fix) s.fillGaps(&tone, &masks, &p, size, channels, start, end);
        if (silent) for (s.force[0..channels]) |*f| {
            f.* = @splat(-28);
        };

        for (tone[0..channels], s.force[0..channels]) |*t, force| {
            for (start..end) |i| {
                const by = if (silent) 0 else @exp2(@min(force[i] + means[i], 32));
                for (t[edge(i) << size .. edge(i + 1) << size]) |*v| v.* *= by;
            }
        }
        // La mezcla.
        const pieces: usize = if (sharp) many else 1;
        const each = n / pieces;
        const by = &tones[if (sharp) 0 else size];
        var half: [most]f32 = undefined;
        var room: [2 * most]f32 = undefined;
        for (0..2) |ch| {
            const sound = &s.sound[ch];
            const own = &tone[@min(ch, channels - 1)];
            for (0..pieces) |b| {
                by.run(own[b..], pieces, half[0..each], &room);
                s.join(ch, half[0..each], sound[past + b * each ..][0..each]);
            }
            comb(sound, 0, overlap, s.ring_old, s.ring);
            if (size > 0) comb(sound, overlap, n - overlap, s.ring, ring);
        }
        s.ring_old = if (size > 0) ring else s.ring;
        s.ring = ring;

        if (channels == 1) s.force[1] = s.force[0];
        for (&s.force, &s.before, &s.earlier) |*now, *last, *old| {
            if (!sharp) {
                old.* = last.*;
                last.* = now.*;
            } else for (last, now) |*a, b| {
                a.* = @min(a.*, b);
            }
            for (0..bands) |i| if (i < start or i >= end) {
                now[i] = 0;
                last[i] = -28;
                old[i] = -28;
            };
        }
        s.seed = r.wide;
        for (out, &s.sound, &s.soft) |o, *sound, *soft| {
            var v = soft.*;
            for (o[0..n], sound[past..][0..n]) |*x, y| {
                v = y + v * 0.85000610;
                x.* = v;
            }
            soft.* = v;
            std.mem.copyForwards(f32, sound[0..past], sound[n .. n + past]);
        }
    }

    /// La fuerza de cada banda, a lo basto: cuánto cambia respecto a la de antes y a la de al lado.
    fn coarse(s: *Celt, r: *Range, size: u5, channels: usize, start: usize, end: usize, alone: bool) void {
        const keep: f32 = if (alone) 0 else ([4]f32{ 29440, 26112, 21248, 16384 })[size] / 32768;
        const less: f32 = (if (alone) 4915 else ([4]f32{ 30147, 22282, 12124, 6554 })[size]) / 32768;
        const model = &codes.energy_model[2 * size + @intFromBool(alone)];
        const total: i32 = @intCast(r.data.len * 8);
        var below: [2]f32 = @splat(0);
        for (start..end) |i| for (0..channels) |ch| {
            const left = total - r.told();
            const step: i32 = if (left >= 15)
                laplace(r, @as(u32, model[2 * i]) << 7, @as(u32, model[2 * i + 1]) << 6)
            else if (left >= 2) blk: {
                const v: i32 = @intCast(r.pick(&.{ 2, 1, 0 }, 2));
                break :blk (v >> 1) ^ -(v & 1);
            } else if (left >= 1) -@as(i32, @intFromBool(r.flag(1))) else -1;
            const v: f32 = @floatFromInt(step);
            s.force[ch][i] = keep * @max(-9, s.force[ch][i]) + below[ch] + v;
            below[ch] += v - less * v;
        };
    }

    fn laplace(r: *Range, zero: u32, decay: u32) i32 {
        const f = r.look(32768);
        var size = zero;
        var from: u32 = 0;
        var v: i32 = 0;
        if (f >= size) {
            v = 1;
            from = size;
            size = ((32768 - 32 - size) * (16384 - decay) >> 15) + 1;
            while (size > 1 and f >= from + 2 * size) {
                size *= 2;
                from += size;
                size = ((size - 2) * decay >> 15) + 1;
                v += 1;
            }
            if (size <= 1) {
                const far = (f - from) >> 1;
                v += @intCast(far);
                from += 2 * far;
            }
            if (f < from + size) v = -v else from += size;
        }
        r.take(from, @min(from + size, 32768), 32768);
        return v;
    }

    fn readChanges(r: *Range, size: u5, start: usize, end: usize, sharp: bool) [bands]i32 {
        const table = [4][2][2][2]i8{
            .{ .{ .{ 0, -1 }, .{ 0, -1 } }, .{ .{ 0, -1 }, .{ 0, -1 } } },
            .{ .{ .{ 0, -1 }, .{ 0, -2 } }, .{ .{ 1, 0 }, .{ 1, -1 } } },
            .{ .{ .{ 0, -2 }, .{ 0, -3 } }, .{ .{ 2, 0 }, .{ 1, -1 } } },
            .{ .{ .{ 0, -2 }, .{ 0, -3 } }, .{ .{ 3, 0 }, .{ 1, -1 } } },
        };
        var total: i32 = @intCast(r.data.len * 8);
        var rare: u5 = if (sharp) 2 else 4;
        const choice = size > 0 and r.told() + rare + 1 <= total;
        total -= @intFromBool(choice);
        var now: u1 = 0;
        var some: u1 = 0;
        var marks: [bands]u1 = @splat(0);
        for (marks[start..end]) |*m| {
            if (r.told() + rare <= total) {
                now ^= @intFromBool(r.flag(rare));
                some |= now;
            }
            m.* = now;
            rare = if (sharp) 4 else 5;
        }
        const own = &table[size][@intFromBool(sharp)];
        const which = @intFromBool(choice and own[0][some] != own[1][some] and r.flag(1));
        var out: [bands]i32 = @splat(0);
        for (out[start..end], marks[start..end]) |*o, m| o.* = own[which][m];
        return out;
    }

    /// Da un poco de ruido a los momentos que se quedaron sin nada, para que no se oiga el hueco.
    fn fillGaps(s: *Celt, tone: *[2][most]f32, masks: *const [bands][2]u32, p: *const Plan, size: u5, channels: usize, start: usize, end: usize) void {
        for (start..end) |i| {
            const width = edge(i + 1) - edge(i);
            const n = width << size;
            const depth = @divTrunc(1 + p.bits[i], @as(i32, @intCast(n)));
            const limit = 0.5 * @exp2(-0.125 * @as(f32, @floatFromInt(depth)));
            for (0..channels) |ch| {
                var a = s.before[ch][i];
                var b = s.earlier[ch][i];
                if (channels == 1) {
                    a = @max(a, s.before[1][i]);
                    b = @max(b, s.earlier[1][i]);
                }
                var loud = 2 * @exp2(-@max(0, s.force[ch][i] - @min(a, b)));
                if (size == 3) loud *= std.math.sqrt2;
                loud = @min(limit, loud) / @sqrt(@as(f32, @floatFromInt(n)));
                const x = tone[ch][edge(i) << size ..][0..n];
                var some = false;
                for (0..@as(usize, 1) << size) |k| if (masks[i][ch] >> @intCast(k) & 1 == 0) {
                    for (0..width) |j| {
                        s.seed = s.seed *% 1664525 +% 1013904223;
                        x[(j << size) + k] = if (s.seed & 0x8000 != 0) loud else -loud;
                    }
                    some = true;
                };
                if (some) scale(x, 1);
            }
        }
    }

    fn join(s: *Celt, ch: usize, half: []const f32, out: []f32) void {
        const n = half.len;
        const from = (n - overlap) / 2;
        const tail = &s.tail[ch];
        @setRuntimeSafety(false);
        for (0..overlap) |i| out[i] = tail[i] + window[i] * Tones.at(half, from + i);
        for (overlap..n) |i| out[i] = Tones.at(half, from + i);
        for (tail, 0..) |*t, i| t.* = window[overlap - 1 - i] * Tones.at(half, from + n + i);
    }

    fn comb(sound: *[past + most]f32, from: usize, n: usize, old: Ring, new: Ring) void {
        if (old.gain == 0 and new.gain == 0) return;
        const shapes = [3][3]f32{ .{ 0.3066406250, 0.2170410156, 0.1296386719 }, .{ 0.4638671875, 0.2680664062, 0 }, .{ 0.7998046875, 0.1000976562, 0 } };
        const a, const b = .{ &shapes[old.kind], &shapes[new.kind] };
        @setRuntimeSafety(false);
        for (0..n) |i| {
            const at = past + from + i;
            const f = if (i < overlap) window[i] * window[i] else 1;
            var v = sound[at];
            if (f < 1) v += (1 - f) * old.gain * echo(sound, at - old.lag, a);
            v += f * new.gain * echo(sound, at - new.lag, b);
            sound[at] = v;
        }
    }

    inline fn echo(sound: []const f32, at: usize, by: *const [3]f32) f32 {
        @setRuntimeSafety(false);
        return by[0] * sound[at] + by[1] * (sound[at - 1] + sound[at + 1]) + by[2] * (sound[at - 2] + sound[at + 2]);
    }
};

fn readBands(r: *Range, tone: *[2][most]f32, masks: *[bands][2]u32, p: *const Plan, changes: *const [bands]i32, total: i32, size: u5, channels: usize, start: usize, end: usize, sharp: bool, spread: u32, seed: *u32) void {
    const blocks = if (sharp) @as(usize, 1) << size else 1;
    const all = (@as(u32, 1) << @intCast(blocks)) - 1;
    var q: Reader = .{ .r = r, .spread = spread, .same_from = p.same_from, .seed = seed };
    var kept: [2][800]f32 = undefined;
    var apart = p.apart;
    var balance = p.balance;
    var from: usize = 0;
    var move = true;
    const first = edge(start) << size;
    for (start..end) |i| {
        const at = edge(i) << size;
        const n = (edge(i + 1) << size) - at;
        const told = r.eighths();
        if (i != start) balance -= told;
        q.left = total - told - 1;
        var bits: i32 = 0;
        if (i < p.coded) {
            const share = @divTrunc(balance, @as(i32, @intCast(@min(3, p.coded - i))));
            bits = std.math.clamp(@min(q.left + 1, p.bits[i] + share), 0, 16383);
        }
        if ((at >= first + n or i == start + 1) and (move or from == 0)) from = i;
        if (i == start + 1) {
            // Que la segunda banda tenga de dónde copiar aunque sea más ancha.
            const one = at - first;
            if (n > one) for (kept[0..channels]) |*k| {
                std.mem.copyForwards(f32, k[at..][0 .. n - one], k[at + one - n ..][0 .. n - one]);
            };
        }
        q.band = i;
        q.change = changes[i];
        var low: ?usize = null;
        var fill = [2]u32{ all, all };
        if (from != 0 and (spread != 3 or blocks > 1 or q.change < 0)) {
            const copy = @max(first, (edge(from) << size) -| n);
            low = copy;
            var a = from - 1;
            while (edge(a) << size > copy) a -= 1;
            var b = from;
            while (b < i and edge(b) << size < copy + n) b += 1;
            fill = .{ 0, 0 };
            for (masks[a..b]) |m| {
                fill[0] |= m[0];
                fill[1] |= m[channels - 1];
            }
        }
        if (apart and i == p.same_from) {
            apart = false;
            for (kept[0][first..at], kept[1][first..at]) |*a, b| a.* = (a.* + b) / 2;
        }
        const x = tone[0][at..][0..n];
        const y = tone[1][at..][0..n];
        const near = if (low) |l| kept[0][l..][0..n] else null;
        const keep = kept[0][at..][0..n];
        if (apart) {
            masks[i][0] = q.one(x, bits >> 1, blocks, near, size, keep, 1, fill[0]);
            masks[i][1] = q.one(y, bits >> 1, blocks, if (low) |l| kept[1][l..][0..n] else null, size, kept[1][at..][0..n], 1, fill[1]);
        } else {
            const both = fill[0] | fill[1];
            const m = if (channels == 2) q.couple(x, y, bits, blocks, near, size, keep, both) else q.one(x, bits, blocks, near, size, keep, 1, both);
            masks[i] = .{ m, m };
        }
        balance += p.bits[i] + told;
        move = bits > @as(i32, @intCast(n)) << 3;
    }
}
