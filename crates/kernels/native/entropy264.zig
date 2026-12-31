//! Leer los números de un vídeo H.264: bit a bit, con códigos de largo variable o con el
//! contador aritmético, que gasta menos de un bit cuando acierta lo que viene.
//!
//! Los datos vienen de fuera: pasado el final todo son ceros, y nada se sale de su sitio.

const std = @import("std");
const codes = @import("codes264.zig");

pub const Damaged = error{Damaged};

/// Ceros que se dejan tras los datos para poder leer de ocho en ocho.
pub const spare = 16;

/// Quita los bytes que se pusieron para no imitar un comienzo, y deja sitio detrás.
pub fn plain(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error![]const u8 {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(a, data.len + spare);
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, data, from, &.{ 0, 0, 3 })) |i| {
        out.appendSliceAssumeCapacity(data[from .. i + 2]);
        from = i + 3;
    }
    out.appendSliceAssumeCapacity(data[from..]);
    out.appendNTimesAssumeCapacity(0, spare);
    return out.items;
}

pub const Bits = struct {
    /// Con `spare` ceros detrás.
    data: []const u8,
    at: usize = 0,
    /// Dónde está el bit que marca el final.
    end: usize,

    pub fn init(data: []const u8) Bits {
        var n = data.len - spare;
        while (n > 0 and data[n - 1] == 0) n -= 1;
        return .{ .data = data, .end = if (n == 0) 0 else n * 8 - 1 - @ctz(data[n - 1]) };
    }

    pub inline fn peek(b: *const Bits) u32 {
        const byte = @min(b.at >> 3, b.data.len - spare);
        const all = std.mem.readInt(u64, b.data[byte..][0..8], .big);
        return @truncate(all >> @intCast(32 - (b.at & 7)));
    }

    pub inline fn skip(b: *Bits, n: usize) void {
        b.at += n;
    }

    pub inline fn get(b: *Bits, comptime n: u6) u32 {
        const v = b.peek() >> (32 - n);
        b.at += n;
        return v;
    }

    pub fn some(b: *Bits, n: u5) u32 {
        if (n == 0) return 0;
        const v = b.peek() >> @intCast(32 - @as(u6, n));
        b.at += n;
        return v;
    }

    pub inline fn flag(b: *Bits) bool {
        return b.get(1) == 1;
    }

    /// Cuántos ceros van antes del siguiente uno. Se los salta, con el uno.
    pub inline fn zeros(b: *Bits) u6 {
        const n = @clz(b.peek());
        b.at += n + 1;
        return n;
    }

    pub fn number(b: *Bits) u32 {
        const n = b.zeros();
        if (n > 24) return std.math.maxInt(u32) >> 1;
        return (@as(u32, 1) << @intCast(n)) - 1 + b.some(@intCast(n));
    }

    pub fn signed(b: *Bits) i32 {
        const n: i32 = @intCast(b.number());
        return if (n & 1 == 1) (n >> 1) + 1 else -(n >> 1);
    }

    /// Un número que no puede pasar de `most`.
    pub fn below(b: *Bits, most: u32) Damaged!u32 {
        const n = b.number();
        return if (n > most) error.Damaged else n;
    }

    pub fn more(b: *const Bits) bool {
        return b.at < b.end;
    }
};

// ------------------------------------------------------- largo variable

const Count = packed struct { size: u5, ones: u2, total: u5 };

/// Tras los ceros y el primer uno quedan como mucho tres bits.
const counts = blk: {
    @setEvalBranchQuota(200_000);
    var out: [3][16][8]Count = @splat(@splat(@splat(.{ .size = 0, .ones = 0, .total = 0 })));
    for (&out, codes.count_sizes[0..3], codes.count_bits[0..3]) |*table, sizes, bits| {
        for (sizes, bits, 0..) |size, code, i| {
            if (size == 0) continue;
            const long = 16 - @clz(@as(u16, code));
            const rest = long - 1;
            if (rest > 3) @compileError("más de tres bits");
            const low = (code & ((1 << rest) - 1)) << (3 - rest);
            for (0..1 << (3 - rest)) |k| {
                table[size - long][low + k] = .{ .size = size, .ones = i & 3, .total = i >> 2 };
            }
        }
    }
    break :blk out;
};

const Short = packed struct { size: u4, value: u5 };

fn quick(comptime width: usize, comptime rows: usize, comptime n: usize, sizes: [rows][n]u8, bits: [rows][n]u8) [rows][1 << width]Short {
    @setEvalBranchQuota(200_000);
    var out: [rows][1 << width]Short = @splat(@splat(.{ .size = 0, .value = 0 }));
    for (&out, sizes, bits) |*table, line, words| {
        for (line, words, 0..) |size, code, i| {
            if (size == 0 or size > width) continue;
            const first = @as(usize, code) << (width - size);
            for (table[first..][0 .. 1 << (width - size)]) |*o| o.* = .{ .size = size, .value = i };
        }
    }
    return out;
}

const zeros4 = quick(9, codes.zeros_sizes.len, codes.zeros_sizes[0].len, codes.zeros_sizes, codes.zeros_bits);
const zeros2 = quick(3, codes.color_zeros_sizes.len, codes.color_zeros_sizes[0].len, codes.color_zeros_sizes, codes.color_zeros_bits);
const runs = quick(3, codes.run_sizes.len, codes.run_sizes[0].len, codes.run_sizes, codes.run_bits);
const count2 = quick(8, 1, 20, .{codes.color_count_sizes}, .{codes.color_count_bits});

/// Los valores de un bloque: dónde va cada uno y cuánto vale.
pub const Values = struct {
    n: usize = 0,
    at: [64]u8 = undefined,
    is: [64]i32 = undefined,
};

/// `near` dice lo llenos que están los vecinos; -1 es la media del color.
pub fn block(b: *Bits, near: i32, most: usize, out: *Values) Damaged!void {
    out.n = 0;
    var total: usize = undefined;
    var ones: usize = undefined;
    if (near < 0) {
        const word = b.peek();
        const c = count2[0][word >> 24];
        if (c.size == 0) return error.Damaged;
        b.skip(c.size);
        total = c.value >> 2;
        ones = c.value & 3;
    } else if (near >= 8) {
        const v = b.get(6);
        total = if (v == 3) 0 else (v >> 2) + 1;
        ones = if (v == 3) 0 else v & 3;
    } else {
        const word = b.peek();
        const lead = @clz(word);
        if (lead > 15) return error.Damaged;
        const c = counts[if (near < 2) 0 else if (near < 4) 1 else 2][lead][word << @intCast(lead) << 1 >> 29];
        if (c.size == 0) return error.Damaged;
        b.skip(c.size);
        total = c.total;
        ones = c.ones;
    }
    if (total == 0) return;
    if (total > most or ones > total) return error.Damaged;
    out.n = total;
    var long: u5 = if (total > 10 and ones < 3) 1 else 0;
    for (0..total) |i| {
        if (i < ones) {
            out.is[i] = if (b.flag()) -1 else 1;
            continue;
        }
        const lead = b.zeros();
        if (lead > 25) return error.Damaged;
        var code: i32 = @as(i32, @min(15, lead)) << long;
        if (lead >= 15) {
            code += @intCast(b.some(@intCast(lead - 3)));
            if (long == 0) code += 15;
            if (lead >= 16) code += (@as(i32, 1) << @intCast(lead - 3)) - 4096;
        } else if (lead == 14 and long == 0) {
            code += @intCast(b.get(4));
        } else code += @intCast(b.some(long));
        if (i == ones and ones < 3) code += 2;
        const value = if (code & 1 == 0) (code + 2) >> 1 else (-code - 1) >> 1;
        out.is[i] = value;
        if (long == 0) long = 1;
        if (@abs(value) > @as(u32, 3) << (long - 1) and long < 6) long += 1;
    }
    var left: usize = 0;
    if (total < most) {
        const c = if (near < 0) zeros2[total - 1][b.peek() >> 29] else zeros4[total - 1][b.peek() >> 23];
        if (c.size == 0) return error.Damaged;
        b.skip(c.size);
        left = c.value;
    }
    if (left + total > most) return error.Damaged;
    var at = left + total - 1;
    for (0..total) |i| {
        out.at[i] = @intCast(at);
        if (i + 1 == total) break;
        var gap: usize = 0;
        if (left > 0) {
            const top = b.peek() >> 29;
            if (left <= 6) {
                const c = runs[left - 1][top];
                b.skip(c.size);
                gap = c.value;
            } else if (top != 0) {
                b.skip(3);
                gap = 7 - top;
            } else {
                gap = @as(usize, b.zeros()) + 4;
            }
            if (gap > left) return error.Damaged;
            left -= gap;
        }
        at -= 1 + gap;
    }
}

// ------------------------------------------------------------- aritmético

pub const next_most = blk: {
    var out: [128]u8 = undefined;
    for (&out, 0..) |*o, i| o.* = if (i >> 1 < 62) i + 2 else i;
    break :blk out;
};
pub const next_least = blk: {
    var out: [128]u8 = undefined;
    for (&out, 0..) |*o, i| {
        const down = codes.fall[i >> 1] * 2;
        o.* = down + if (i >> 1 == 0) (i & 1) ^ 1 else i & 1;
    }
    break :blk out;
};

pub const States = [codes.used]u8;

/// Los contadores tal como empiezan un trozo con la calidad `qp`.
pub fn begin(kind: usize, qp: i32) States {
    var out: States = undefined;
    for (&out, codes.starts[kind]) |*s, m| s.* = fresh(m[0], m[1], qp);
    return out;
}

pub fn fresh(by: i32, plus: i32, qp: i32) u8 {
    const v = std.math.clamp(((by * qp) >> 4) + plus, 1, 126);
    return @intCast(if (v <= 63) (63 - v) * 2 else (v - 64) * 2 + 1);
}

/// Qué contadores usan los valores de un bloque: si hay algo en cada sitio, si es el último
/// y cuánto vale.
pub const Places = struct {
    most: usize,
    seen: usize,
    end: usize,
    size: usize,

    /// La clase es 0 para las medias de la luz, 1 para el resto de ese caso, 2 luz de 4x4, 3
    /// medias del color, 4 su resto y 5 luz de 8x8.
    pub fn of(comptime kind: usize) Places {
        if (kind == 5) return .{ .most = 64, .seen = 402, .end = 417, .size = 426 };
        const by = ([5]usize{ 0, 15, 29, 44, 47 })[kind];
        return .{ .most = ([5]usize{ 16, 15, 16, 4, 15 })[kind], .seen = 105 + by, .end = 166 + by, .size = 227 + ([5]usize{ 0, 10, 20, 30, 39 })[kind] };
    }
};

pub const Counter = struct {
    data: []const u8,
    /// Siguiente byte por cargar.
    at: usize,
    range: u32,
    value: u64,
    /// Bits cargados de más.
    have: u6,
    states: States = undefined,

    pub fn start(c: *Counter, data: []const u8, at: usize) void {
        c.data = data;
        c.at = at;
        c.range = 510;
        c.value = 0;
        c.have = 0;
        c.load();
        c.have = 32 - 9;
    }

    fn load(c: *Counter) void {
        const from = @min(c.at, c.data.len - spare);
        c.value = c.value << 32 | std.mem.readInt(u32, c.data[from..][0..4], .big);
        c.at += 4;
        c.have +%= 32;
    }

    /// Byte donde siguen los datos que van sin comprimir.
    pub fn place(c: *const Counter) usize {
        return (c.at * 8 - c.have + 7) / 8;
    }

    pub inline fn bit(c: *Counter, which: usize) u1 {
        if (c.have < 9) c.load();
        const s = c.states[which];
        const small: u32 = codes.least[s >> 1][c.range >> 6 & 3];
        const most = c.range - small;
        const edge = @as(u64, most) << c.have;
        if (c.value < edge) {
            const by: u1 = @intFromBool(most < 256);
            c.range = most << by;
            c.have -= by;
            c.states[which] = next_most[s];
            return @truncate(s);
        }
        c.value -= edge;
        const by: u5 = @intCast(@clz(small) - 23);
        c.range = small << by;
        c.have -= by;
        c.states[which] = next_least[s];
        return @truncate(s ^ 1);
    }

    pub inline fn even(c: *Counter) u1 {
        if (c.have < 9) c.load();
        c.have -= 1;
        const edge = @as(u64, c.range) << c.have;
        if (c.value < edge) return 0;
        c.value -= edge;
        return 1;
    }

    pub fn last(c: *Counter) bool {
        if (c.have < 9) c.load();
        c.range -= 2;
        if (c.value >= @as(u64, c.range) << c.have) return true;
        if (c.range < 256) {
            c.range <<= 1;
            c.have -= 1;
        }
        return false;
    }

    /// Se acabaron los datos hace rato.
    pub fn over(c: *const Counter) bool {
        return c.at > c.data.len + 16;
    }

    /// Los valores de un bloque de la clase `kind`, como en `Places`. Si solo lleva filas
    /// alternas (`field`), dónde hay valores se cuenta aparte.
    pub fn block(c: *Counter, comptime kind: usize, field: bool, out: *Values) Damaged!void {
        const p = comptime Places.of(kind);
        const most = p.most;
        const seen: usize = p.seen + if (field) (if (kind == 5) 34 else 172) else @as(usize, 0);
        const end: usize = p.end + if (field) (if (kind == 5) 34 else 172) else @as(usize, 0);
        const eights = &seen8[@intFromBool(field)];
        const size = p.size;
        var n: usize = 0;
        var i: usize = 0;
        while (i < most - 1) : (i += 1) {
            const by: usize = if (kind == 5) eights[i] else if (kind == 3) @min(i, 2) else i;
            if (c.bit(seen + by) == 0) continue;
            out.at[n] = @intCast(i);
            n += 1;
            const stop: usize = if (kind == 5) end8[i] else if (kind == 3) @min(i, 2) else i;
            if (c.bit(end + stop) == 1) break;
        } else {
            out.at[n] = @intCast(most - 1);
            n += 1;
        }
        out.n = n;
        var ones: usize = 1;
        var large: usize = 0;
        while (n > 0) {
            n -= 1;
            const first: usize = if (large > 0) 0 else @min(4, ones);
            var v: i32 = 1;
            if (c.bit(size + first) == 0) {
                ones += 1;
            } else {
                const rest: usize = size + 5 + @min(if (kind == 3) @as(usize, 3) else 4, large);
                v = 2;
                while (v < 15 and c.bit(rest) == 1) v += 1;
                if (v == 15) {
                    var k: u5 = 0;
                    while (c.even() == 1) {
                        v += @as(i32, 1) << k;
                        k += 1;
                        if (k > 20) return error.Damaged;
                    }
                    while (k > 0) {
                        k -= 1;
                        v += @as(i32, c.even()) << k;
                    }
                }
                large += 1;
            }
            out.is[n] = if (c.even() == 1) -v else v;
        }
    }
};

const seen8 = [2][63]u8{ .{
    0,  1, 2, 3,  4,  5,  5,  4, 4, 3, 3, 4,  4,  4, 5, 5, 4,  4,  4,  4,  3, 3, 6,  7,  7, 7,  8,  9,  10, 9,  8,
    7,  7, 6, 11, 12, 13, 11, 6, 7, 8, 9, 14, 10, 9, 8, 6, 11, 12, 13, 11, 6, 9, 14, 10, 9, 11, 12, 13, 11, 14, 10,
    12,
}, .{
    0,  1, 1, 2,  2,  3, 3,  4,  5,  6, 7, 7,  7,  8, 4,  5,  6, 9, 10, 10, 8, 11, 12, 11, 9, 9,  10, 10, 8,  11, 12,
    11, 9, 9, 10, 10, 8, 11, 12, 11, 9, 9, 10, 10, 8, 13, 13, 9, 9, 10, 10, 8, 13, 13, 9,  9, 10, 10, 14, 14, 14, 14,
    14,
} };
const end8 = [63]u8{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7, 8, 8, 8,
};
