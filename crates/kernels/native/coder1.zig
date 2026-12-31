//! El lector de lo que AV1 guarda según lo probable que es cada cosa.

const std = @import("std");

/// Los bits van del revés, para que lo que falta al final valga cero sin mirarlo.
pub const Coder = struct {
    data: []const u8 = &.{},
    at: usize = 0,
    window: u64 = 0,
    /// Cuántos hay listos por debajo de los que se miran.
    left: i32 = 0,
    range: u32 = 1 << 15,
    /// Si se aprende sobre la marcha.
    learn: bool = true,

    pub fn init(data: []const u8, learn: bool) Coder {
        var c: Coder = .{ .data = data, .window = (1 << 63) - 1, .left = -15, .learn = learn };
        c.fill();
        return c;
    }

    fn fill(c: *Coder) void {
        @setRuntimeSafety(false);
        if (c.at + 8 <= c.data.len) {
            // De una vez lo que quepa.
            const n: u32 = @intCast((48 - c.left) >> 3);
            const v = std.mem.readInt(u64, c.data[c.at..][0..8], .big);
            const keep = v >> @intCast(64 - n * 8) << @intCast((48 - c.left) & 7);
            c.window ^= keep;
            c.at += n;
            c.left += @intCast(n * 8);
            return;
        }
        while (c.left <= 40) {
            if (c.at < c.data.len) {
                c.window ^= @as(u64, c.data[c.at]) << @intCast(40 - c.left);
                c.at += 1;
            }
            c.left += 8;
        }
    }

    inline fn take(c: *Coder, prev: u32, cur: u32) void {
        @setRuntimeSafety(false);
        const range = prev - cur;
        const by: u5 = @intCast(@clz(@as(u16, @intCast(range))));
        c.window = ((c.window - (@as(u64, cur) << 48) +% 1) << by) -% 1;
        c.range = range << by;
        c.left -= by;
        if (c.left < 0) c.fill();
    }

    /// Uno de `n - 1` valores. `odds` acaba en 32768 y lleva detrás cuántas veces se ha usado.
    pub inline fn pick(c: *Coder, odds: anytype) u32 {
        @setRuntimeSafety(false);
        const n = @typeInfo(@TypeOf(odds.*)).array.len - 1;
        if (comptime n == 4 or n == 8 or n == 16) return c.pickWide(n, odds);
        const value: u32 = @intCast(c.window >> 48);
        const r = c.range >> 8;
        var prev = c.range;
        var s: u32 = 0;
        while (true) : (s += 1) {
            const cur = ((r * ((32768 - @as(u32, odds[s])) >> 6)) >> 1) + 4 * (n - 1 - s);
            if (value >= cur) {
                c.take(prev, cur);
                break;
            }
            prev = cur;
        }
        if (c.learn) {
            const seen = odds[n];
            const rate: u4 = @intCast(3 + @as(u32, @intFromBool(seen > 15)) + @intFromBool(seen > 31) + comptime @min(std.math.log2_int(u32, n), 2));
            inline for (0..n - 1) |i| {
                const v = odds[i];
                odds[i] = if (i >= s) v + ((32768 - v) >> rate) else v - (v >> rate);
            }
            odds[n] = seen + @intFromBool(seen < 32);
        }
        return s;
    }

    /// Lo mismo, mirando todos los valores de una vez: así no hay que adivinar en cuál se para.
    fn pickWide(c: *Coder, comptime n: usize, odds: *[n + 1]u16) u32 {
        @setRuntimeSafety(false);
        const V = @Vector(n, u16);
        const step = comptime blk: {
            var v: [n]u16 = undefined;
            for (&v, 0..) |*o, i| o.* = 4 * (n - 1 - i);
            break :blk v;
        };
        const v: V = odds[0..n].*;
        const value: u32 = @intCast(c.window >> 48);
        // El último vale 32768 y da cero, así que siempre hay dónde parar.
        const wide = @as(@Vector(n, u32), ((@as(V, @splat(32768)) - v) >> @splat(6)) << @splat(7)) * @as(@Vector(n, u32), @as(V, @splat(@intCast(c.range & 0xFF00))));
        const cur = @as(V, @truncate(wide >> @splat(16))) + @as(V, step);
        const below_ = @as(V, @splat(@intCast(value))) < cur;
        // Van primero los que quedan por encima, todos seguidos.
        const s: u32 = @ctz(~@as(u32, @as(@Type(.{ .int = .{ .signedness = .unsigned, .bits = n } }), @bitCast(below_))));
        var all: [n + 1]u16 = undefined;
        all[0] = @intCast(c.range);
        all[1..].* = cur;
        c.take(all[s], all[s + 1]);
        if (c.learn) {
            const seen = odds[n];
            const rate: u4 = @intCast(5 + @as(u32, @intFromBool(seen > 15)) + @intFromBool(seen > 31));
            const by: @Vector(n, u4) = @splat(rate);
            odds[0..n].* = @select(u16, below_, v - (v >> by), v + ((@as(V, @splat(32768)) - v) >> by));
            odds[n] = seen + @intFromBool(seen < 32);
        }
        return s;
    }

    pub inline fn flag(c: *Coder, odds: *[3]u16) bool {
        return c.pick(odds) == 1;
    }

    /// Sí o no, con lo que se diga y sin aprender. `odds` es lo que acumula el no.
    pub fn chance(c: *Coder, odds: u32) bool {
        const value: u32 = @intCast(c.window >> 48);
        const cur = (((c.range >> 8) * ((32768 - odds) >> 6)) >> 1) + 4;
        const one = value < cur;
        if (one) c.take(cur, 0) else c.take(c.range, cur);
        return one;
    }

    /// Sí o no a partes iguales. No hay forma de prever cuál toca, así que va sin saltos.
    pub inline fn bit(c: *Coder) u32 {
        @setRuntimeSafety(false);
        const cur = ((c.range >> 8) << 7) + 4;
        const one = @intFromBool(@as(u32, @intCast(c.window >> 48)) < cur);
        const no = @as(u32, one) -% 1;
        const range = cur ^ ((cur ^ (c.range - cur)) & no);
        const by: u5 = @intCast(@clz(@as(u16, @intCast(range))));
        c.window = ((c.window - (@as(u64, cur & no) << 48) +% 1) << by) -% 1;
        c.range = range << by;
        c.left -= by;
        if (c.left < 0) c.fill();
        return one;
    }

    pub fn number(c: *Coder, n: usize) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | c.bit();
        return v;
    }

    /// Un número menor que `n`, con los bits justos.
    pub fn below(c: *Coder, n: u32) u32 {
        const w: u5 = @intCast(32 - @clz(n));
        const m = (@as(u32, 1) << w) - n;
        const v = c.number(w - 1);
        return if (v < m) v else (v << 1) - m + c.bit();
    }

    /// Cerca de otro que ya se sabe, entre `low` y `high` sin llegar.
    pub fn near(c: *Coder, low: i32, high: i32, k: u5, other: i32) i32 {
        const all = high - low;
        const at = other - low;
        var i: u5 = 0;
        var mk: u32 = 0;
        const v: i32 = @intCast(while (true) {
            const n: u5 = if (i > 0) k + i - 1 else k;
            const a = @as(u32, 1) << n;
            if (all <= mk + 3 * a) break c.below(@as(u32, @intCast(all)) - mk) + mk;
            if (c.bit() == 0) break c.number(n) + mk;
            i += 1;
            mk += a;
        });
        const x = if (at << 1 <= all) recenter(at, v) else all - 1 - recenter(all - 1 - at, v);
        return x + low;
    }
};

pub fn recenter(at: i32, v: i32) i32 {
    if (v > 2 * at) return v;
    return if (v & 1 == 1) at - ((v + 1) >> 1) else at + (v >> 1);
}
