//! Imágenes en movimiento: fotogramas de GIF, con su propia paleta y solo lo que cambia, y
//! JPEG, que es lo que lleva dentro un vídeo AVI.

const std = @import("std");
const picture = @import("picture.zig");
const jpeg = @import("jpeg.zig");
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayListUnmanaged(u8);

fn channel(p: u32, comptime c: usize) u8 {
    return @truncate(p >> (16 - 8 * c));
}

// ---------------------------------------------------------------------- GIF

/// Diferencia por canal que no se nota y no obliga a volver a pintar un píxel.
const slack = 5;
/// El último color de la paleta es «lo que había».
const clear = 255;

/// Colores de cinco bits por canal: cuántos hay y su suma.
const Bin = struct { count: u32 = 0, sum: [3]u32 = .{ 0, 0, 0 } };

const Box = struct {
    from: usize,
    to: usize,
    axis: u4,
    weight: f32,

    fn of(bins: []const Bin, list: []const u16, from: usize, to: usize) Box {
        var low: [3]u16 = @splat(31);
        var high: [3]u16 = @splat(0);
        var count: f32 = 0;
        for (list[from..to]) |b| {
            for (0..3) |c| {
                const v = b >> @intCast(10 - 5 * c) & 31;
                low[c] = @min(low[c], v);
                high[c] = @max(high[c], v);
            }
            count += @floatFromInt(bins[b].count);
        }
        var axis: u4 = 0;
        for (1..3) |c| if (high[c] - low[c] > high[axis] - low[axis]) {
            axis = @intCast(c);
        };
        const wide: f32 = @floatFromInt(high[axis] - low[axis]);
        // Con la raíz, las zonas pequeñas también tienen sus colores.
        return .{ .from = from, .to = to, .axis = axis, .weight = wide * @sqrt(count) };
    }
};

/// Parte los colores en grupos hasta tener 255 y toma la media de cada uno.
fn palette(a: Allocator, bins: []const Bin, out: *[256][3]u8) Allocator.Error!usize {
    const list = try a.alloc(u16, bins.len);
    var n: usize = 0;
    for (bins, 0..) |b, i| if (b.count > 0) {
        list[n] = @intCast(i);
        n += 1;
    };
    @memset(out, .{ 0, 0, 0 });
    if (n == 0) return 1;
    var boxes: [clear]Box = undefined;
    boxes[0] = .of(bins, list, 0, n);
    var count: usize = 1;
    while (count < boxes.len) {
        var big: usize = 0;
        for (boxes[0..count], 0..) |b, i| if (b.weight > boxes[big].weight) {
            big = i;
        };
        const b = boxes[big];
        if (b.weight <= 0) break;
        const own = list[b.from..b.to];
        std.mem.sort(u16, own, b.axis, struct {
            fn less(axis: u4, x: u16, y: u16) bool {
                const s: u4 = 10 - 5 * axis;
                return if (x >> s & 31 != y >> s & 31) x >> s & 31 < y >> s & 31 else x < y;
            }
        }.less);
        var all: u64 = 0;
        for (own) |k| all += bins[k].count;
        var sum: u64 = 0;
        var cut: usize = 1;
        for (own[0 .. own.len - 1], 1..) |k, i| {
            sum += bins[k].count;
            cut = i;
            if (sum * 2 >= all) break;
        }
        boxes[big] = .of(bins, list, b.from, b.from + cut);
        boxes[count] = .of(bins, list, b.from + cut, b.to);
        count += 1;
    }
    for (boxes[0..count], out[0..count]) |b, *o| {
        var sum: [3]u64 = @splat(0);
        var all: u64 = 0;
        for (list[b.from..b.to]) |k| {
            all += bins[k].count;
            for (&sum, bins[k].sum) |*s, v| s.* += v;
        }
        for (o, sum) |*c, s| c.* = @intCast(s / all);
    }
    return count;
}

/// Compresor de GIF: códigos de 9 a 12 bits, en trozos de hasta 255 bytes.
const Squeeze = struct {
    a: Allocator,
    out: *Bytes,
    hold: u32 = 0,
    held: u5 = 0,
    part: [255]u8 = undefined,
    size: usize = 0,

    fn put(s: *Squeeze, code: u32, bits: u5) Allocator.Error!void {
        s.hold |= code << s.held;
        s.held += bits;
        while (s.held >= 8) {
            try s.byte(@truncate(s.hold));
            s.hold >>= 8;
            s.held -= 8;
        }
    }

    fn byte(s: *Squeeze, b: u8) Allocator.Error!void {
        s.part[s.size] = b;
        s.size += 1;
        if (s.size == s.part.len) try s.flush();
    }

    fn flush(s: *Squeeze) Allocator.Error!void {
        if (s.size == 0) return;
        try s.out.append(s.a, @intCast(s.size));
        try s.out.appendSlice(s.a, s.part[0..s.size]);
        s.size = 0;
    }

    /// Tabla de sitio fijo: de «código anterior y color» a código nuevo.
    const Slot = struct { key: u32 = std.math.maxInt(u32), code: u16 = 0 };

    fn run(s: *Squeeze, data: []const u8) Allocator.Error!void {
        const reset = 256;
        const slots = try s.a.alloc(Slot, 1 << 14);
        defer s.a.free(slots);
        @memset(slots, .{});
        try s.out.append(s.a, 8);
        var bits: u5 = 9;
        var next: u32 = reset + 2;
        try s.put(reset, bits);
        var last: u32 = data[0];
        for (data[1..]) |c| {
            const key = last << 8 | c;
            var at = key *% 0x9E3779B1 >> 18;
            while (slots[at].key != key and slots[at].key != std.math.maxInt(u32)) at = at + 1 & (1 << 14) - 1;
            if (slots[at].key == key) {
                last = slots[at].code;
                continue;
            }
            try s.put(last, bits);
            last = c;
            if (next < 4096) {
                slots[at] = .{ .key = key, .code = @intCast(next) };
                if (next == @as(u32, 1) << bits) bits += 1;
                next += 1;
            } else {
                try s.put(reset, bits);
                @memset(slots, .{});
                bits = 9;
                next = reset + 2;
            }
        }
        try s.put(last, bits);
        // El que lee también ha apuntado uno más.
        if (next < 4096 and next == @as(u32, 1) << bits) bits += 1;
        try s.put(reset + 1, bits);
        if (s.held > 0) try s.put(0, 8 - s.held);
        try s.flush();
        try s.out.append(s.a, 0);
    }
};

/// Trama de 8 por 8, de -0,5 a 0,5: disimula los saltos de color, y como no se mueve no
/// hace temblar la imagen.
const weave: [64]f32 = table: {
    var t: [64]f32 = undefined;
    for (&t, 0..) |*o, i| {
        const x = i % 8;
        const y = (i / 8) ^ x;
        var v: usize = 0;
        for (0..3) |b| v |= (y >> b & 1) << (5 - 2 * b) | (x >> b & 1) << (4 - 2 * b);
        o.* = (@as(f32, @floatFromInt(v)) + 0.5) / 64.0 - 0.5;
    }
    break :table t;
};

fn far(a: u32, b: u32, most: u32) bool {
    inline for (0..3) |c| if (@abs(@as(i32, channel(a, c)) - channel(b, c)) > most) return true;
    return false;
}

/// Una diferencia pequeña no se ve al pasar, pero al quedarse deja una sombra de lo que
/// había: a los pocos fotogramas también se pinta.
const patience = 3;
const paint_now = 0x80 << 24;

/// Lo que hay que recordar de un píxel que ahora es `p` y se pintó como `q`. Los ocho bits
/// que no son color cuentan cuánto lleva siendo un poco distinto.
fn judge(p: u32, q: u32, first: bool) u32 {
    const color = p & 0xFF_FF_FF;
    if (first or far(p, q, slack)) return color | paint_now;
    if (!far(p, q, slack / 4)) return q & 0xFF_FF_FF;
    const age = (q >> 24 & 0x7F) + 1;
    return if (age >= patience) color | paint_now else q & 0xFF_FF_FF | age << 24;
}

fn word(a: Allocator, out: *Bytes, v: usize) Allocator.Error!void {
    try out.appendSlice(a, &.{ @truncate(v), @truncate(v >> 8) });
}

/// `last` guarda de qué color era cada píxel cuando se pintó por última vez.
fn gif(a: Allocator, pixels: []const u32, last: []u32, w: usize, h: usize, first: bool, delay: u16) Allocator.Error![]u8 {
    var out: Bytes = .empty;
    if (first) {
        try out.appendSlice(a, "GIF89a");
        try word(a, &out, w);
        try word(a, &out, h);
        // Sin paleta común, y que se repita siempre.
        try out.appendSlice(a, &.{ 0x70, 0, 0 });
        try out.appendSlice(a, "\x21\xFF\x0BNETSCAPE2.0\x03\x01\x00\x00\x00");
    }
    // El recuadro de lo que ha cambiado, y sus colores.
    var x0, var y0, var x1, var y1 = .{ w, h, @as(usize, 0), @as(usize, 0) };
    const bins = try a.alloc(Bin, 1 << 15);
    @memset(bins, .{});
    for (pixels, last, 0..) |p, *q, i| {
        q.* = judge(p, q.*, first);
        if (q.* & paint_now == 0) continue;
        x0 = @min(x0, i % w);
        x1 = @max(x1, i % w + 1);
        y0 = @min(y0, i / w);
        y1 = @max(y1, i / w + 1);
        const c = [3]u32{ channel(p, 0), channel(p, 1), channel(p, 2) };
        const b = &bins[c[0] >> 3 << 10 | c[1] >> 3 << 5 | c[2] >> 3];
        b.count += 1;
        for (&b.sum, c) |*s, v| s.* +%= v;
    }
    if (x1 == 0) {
        x0, y0, x1, y1 = .{ 0, 0, 1, 1 };
    }
    var colors: [256][3]u8 = undefined;
    const count = try palette(a, bins, &colors);
    // Separación media entre los colores: lo que tiene que disimular la trama.
    const spread: f32 = if (count < clear) 0 else 10;
    const nearest = try a.alloc(u16, 1 << 18);
    @memset(nearest, std.math.maxInt(u16));
    const drawn = try a.alloc(u8, (x1 - x0) * (y1 - y0));
    for (y0..y1) |y| for (x0..x1) |x| {
        const i = y * w + x;
        const o = &drawn[(y - y0) * (x1 - x0) + x - x0];
        const p = pixels[i];
        if (last[i] & paint_now == 0) {
            o.* = clear;
            continue;
        }
        last[i] = p & 0xFF_FF_FF;
        const by = weave[y % 8 * 8 + x % 8] * spread;
        var bin: usize = 0;
        inline for (0..3) |c| {
            const v = std.math.clamp(@as(f32, @floatFromInt(channel(p, c))) + by, 0, 255);
            bin = bin << 6 | @as(usize, @intFromFloat(v)) >> 2;
        }
        if (nearest[bin] == std.math.maxInt(u16)) {
            const c = [3]i32{ @intCast(bin >> 12), @intCast(bin >> 6 & 63), @intCast(bin & 63) };
            var best: i32 = std.math.maxInt(i32);
            for (colors[0..count], 0..) |k, n| {
                var d: i32 = 0;
                for (c, k, [3]i32{ 3, 6, 1 }) |v, own, much| {
                    const gap = v * 4 + 2 - own;
                    d += gap * gap * much;
                }
                if (d < best) {
                    best = d;
                    nearest[bin] = @intCast(n);
                }
            }
        }
        o.* = @intCast(nearest[bin]);
    };
    // Lo que no se pinta se queda como estaba.
    try out.appendSlice(a, &.{ 0x21, 0xF9, 4, 1 << 2 | @as(u8, @intFromBool(!first)) });
    try word(a, &out, delay);
    try out.appendSlice(a, &.{ clear, 0, 0x2C });
    for ([_]usize{ x0, y0, x1 - x0, y1 - y0 }) |v| try word(a, &out, v);
    try out.append(a, 0x87);
    for (colors) |c| try out.appendSlice(a, &c);
    var squeeze: Squeeze = .{ .a = a, .out = &out };
    try squeeze.run(drawn);
    return out.items;
}

// --------------------------------------------------------------------- JPEG

/// Tablas de la norma (ITU T.81, anexo K), en orden de filas.
const coarse = [2][64]u8{ .{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
}, .{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
} ++ @as([32]u8, @splat(99)) };

pub const Table = struct {
    counts: [16]u8,
    symbols: []const u8,

    /// Código y longitud de cada símbolo.
    fn codes(comptime t: Table) [256][2]u16 {
        var out: [256][2]u16 = @splat(.{ 0, 0 });
        var code: u16 = 0;
        var i: usize = 0;
        for (t.counts, 1..) |n, length| {
            for (0..n) |_| {
                out[t.symbols[i]] = .{ code, length };
                code += 1;
                i += 1;
            }
            code <<= 1;
        }
        return out;
    }
};

const steps = "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b";
pub const tables = [4]Table{
    .{ .counts = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }, .symbols = steps },
    .{ .counts = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125 }, .symbols = "\x01\x02\x03\x00\x04\x11\x05\x12\x21\x31\x41\x06\x13\x51\x61\x07\x22\x71\x14\x32\x81\x91\xa1\x08\x23\x42\xb1\xc1\x15\x52\xd1\xf0\x24\x33\x62\x72\x82\x09\x0a\x16\x17\x18\x19\x1a\x25\x26\x27\x28\x29\x2a\x34\x35\x36\x37\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58\x59\x5a\x63\x64\x65\x66\x67\x68\x69\x6a\x73\x74\x75\x76\x77\x78\x79\x7a\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe1\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa" },
    .{ .counts = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 }, .symbols = steps },
    .{ .counts = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 119 }, .symbols = "\x00\x01\x02\x03\x11\x04\x05\x21\x31\x06\x12\x41\x51\x07\x61\x71\x13\x22\x32\x81\x08\x14\x42\x91\xa1\xb1\xc1\x09\x23\x33\x52\xf0\x15\x62\x72\xd1\x0a\x16\x24\x34\xe1\x25\xf1\x17\x18\x19\x1a\x26\x27\x28\x29\x2a\x35\x36\x37\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58\x59\x5a\x63\x64\x65\x66\x67\x68\x69\x6a\x73\x74\x75\x76\x77\x78\x79\x7a\x82\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa" },
};
const codes = table: {
    @setEvalBranchQuota(10_000);
    break :table [4][256][2]u16{ tables[0].codes(), tables[1].codes(), tables[2].codes(), tables[3].codes() };
};

const cosines: [8][8]f32 = table: {
    @setEvalBranchQuota(10_000);
    var t: [8][8]f32 = undefined;
    for (&t, 0..) |*row, u| for (row, 0..) |*o, x| {
        const scale: f64 = if (u == 0) @sqrt(0.125) else 0.5;
        o.* = @floatCast(scale * @cos(@as(f64, (2 * x + 1) * u) * std.math.pi / 16.0));
    };
    break :table t;
};

const Print = struct {
    a: Allocator,
    out: Bytes = .empty,
    hold: u32 = 0,
    held: u5 = 0,
    /// Lo que divide a cada coeficiente, en orden de filas.
    scale: [2][64]f32 = undefined,
    last: [3]i32 = @splat(0),

    fn bits(p: *Print, code: u32, count: u5) Allocator.Error!void {
        // Nunca quedan más de 7 pendientes ni se ponen más de 16.
        p.hold = p.hold << count | (code & (@as(u32, 1) << count) - 1);
        p.held += count;
        while (p.held >= 8) {
            const b: u8 = @truncate(p.hold >> (p.held - 8));
            try p.out.append(p.a, b);
            if (b == 0xFF) try p.out.append(p.a, 0);
            p.held -= 8;
        }
    }

    fn number(p: *Print, table: *const [256][2]u16, zeros: u32, v: i32) Allocator.Error!void {
        const size: u5 = @intCast(32 - @clz(@abs(v)));
        const code = table[zeros << 4 | size];
        try p.bits(code[0], @intCast(code[1]));
        if (size > 0) try p.bits(@bitCast(if (v < 0) v - 1 else v), size);
    }

    fn block(p: *Print, s: *const [64]f32, which: usize) Allocator.Error!void {
        const kind: usize = @intFromBool(which > 0);
        var rows: [8]@Vector(8, f32) = undefined;
        for (0..8) |u| {
            rows[u] = @splat(0);
            for (0..8) |y| rows[u] += @as(@Vector(8, f32), s[y * 8 ..][0..8].*) * @as(@Vector(8, f32), @splat(cosines[u][y]));
        }
        var q: [64]i32 = undefined;
        for (0..8) |u| for (0..8) |v| {
            const sum = @reduce(.Add, rows[u] * @as(@Vector(8, f32), cosines[v]));
            q[u * 8 + v] = @intFromFloat(std.math.clamp(@round(sum * p.scale[kind][u * 8 + v]), -1023, 1023));
        };
        try p.number(&codes[kind * 2], 0, q[0] - p.last[which]);
        p.last[which] = q[0];
        const table = &codes[kind * 2 + 1];
        var zeros: u32 = 0;
        for (jpeg.zigzag[1..]) |i| {
            if (q[i] == 0) {
                zeros += 1;
                continue;
            }
            while (zeros > 15) : (zeros -= 16) try p.bits(table[0xF0][0], @intCast(table[0xF0][1]));
            try p.number(table, zeros, q[i]);
            zeros = 0;
        }
        if (zeros > 0) try p.bits(table[0][0], @intCast(table[0][1]));
    }

    fn part(p: *Print, tag: u8, size: usize) Allocator.Error!void {
        try p.out.appendSlice(p.a, &.{ 0xFF, tag, @truncate((size + 2) >> 8), @truncate(size + 2) });
    }
};

fn print(a: Allocator, pixels: []const u32, w: usize, h: usize, quality: u32) Allocator.Error![]u8 {
    var p: Print = .{ .a = a };
    try p.out.appendSlice(a, "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    const good = std.math.clamp(quality, 1, 100);
    const much = if (good < 50) 5000 / good else 200 - 2 * good;
    for (0..2) |k| {
        var own: [64]u8 = undefined;
        for (&own, coarse[k], &p.scale[k]) |*o, c, *s| {
            o.* = @intCast(std.math.clamp((@as(u32, c) * much + 50) / 100, 1, 255));
            s.* = 1 / @as(f32, @floatFromInt(o.*));
        }
        try p.part(0xDB, 65);
        try p.out.append(a, @intCast(k));
        for (jpeg.zigzag) |i| try p.out.append(a, own[i]);
    }
    try p.part(0xC0, 15);
    try p.out.appendSlice(a, &.{ 8, @truncate(h >> 8), @truncate(h), @truncate(w >> 8), @truncate(w), 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 });
    for (tables, [4]u8{ 0x00, 0x10, 0x01, 0x11 }) |t, id| {
        try p.part(0xC4, 17 + t.symbols.len);
        try p.out.append(a, id);
        try p.out.appendSlice(a, &t.counts);
        try p.out.appendSlice(a, t.symbols);
    }
    try p.part(0xDA, 10);
    try p.out.appendSlice(a, &.{ 3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0 });

    // El color, a la mitad de tamaño: cuatro cuadros de luz por uno de cada color.
    var y0: usize = 0;
    while (y0 < h) : (y0 += 16) {
        var x0: usize = 0;
        while (x0 < w) : (x0 += 16) {
            var light: [4][64]f32 = undefined;
            var tones: [2][64]f32 = @splat(@splat(0));
            for (0..16) |y| {
                const row = @min(y0 + y, h - 1) * w;
                for (0..16) |x| {
                    const c = pixels[row + @min(x0 + x, w - 1)];
                    const r: f32 = @floatFromInt(channel(c, 0));
                    const g: f32 = @floatFromInt(channel(c, 1));
                    const b: f32 = @floatFromInt(channel(c, 2));
                    const v = 0.299 * r + 0.587 * g + 0.114 * b;
                    light[y / 8 * 2 + x / 8][y % 8 * 8 + x % 8] = v - 128;
                    const at = y / 2 * 8 + x / 2;
                    tones[0][at] += (b - v) * (0.25 / 1.772);
                    tones[1][at] += (r - v) * (0.25 / 1.402);
                }
            }
            for (&light) |*s| try p.block(s, 0);
            for (&tones, 1..) |*s, i| try p.block(s, i);
        }
    }
    // Lo que falta del último byte se rellena de unos.
    if (p.held > 0) try p.bits(0x7F, 8 - p.held);
    try p.out.appendSlice(a, "\xFF\xD9");
    return p.out.items;
}

// ----------------------------------------------------------------- frontera

fn give(data: Allocator.Error![]u8, own: *picture.Arena, out: *[*]const u8, size: *usize) ?*picture.Arena {
    const bytes = data catch {
        picture.edilpir_files_release(own);
        return null;
    };
    out.* = bytes.ptr;
    size.* = bytes.len;
    return own;
}

export fn edilpir_gif_frame(pixels: [*]const u32, last: [*]u32, w: usize, h: usize, first: bool, delay: u16, out: *[*]const u8, size: *usize) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    return give(gif(own.allocator(), pixels[0 .. w * h], last[0 .. w * h], w, h, first, delay), own, out, size);
}

export fn edilpir_jpeg_write(pixels: [*]const u32, w: usize, h: usize, quality: u32, out: *[*]const u8, size: *usize) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    return give(print(own.allocator(), pixels[0 .. w * h], w, h, quality), own, out, size);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Imagen con degradados, algo de ruido y un cuadro que se mueve.
fn sample(a: Allocator, w: usize, h: usize, at: usize) ![]u32 {
    const out = try a.alloc(u32, w * h);
    for (out, 0..) |*o, i| {
        const x, const y = .{ i % w, i / w };
        const inside = x >= at and x < at + 9 and y >= 5 and y < 14;
        const r, const g, const b = .{ x * 255 / w, y * 255 / h, (x * 7 + y * 3) % 60 + 90 };
        o.* = if (inside) 0xFFFFFF else @intCast(r << 16 | g << 8 | b);
    }
    return out;
}

/// Lee un fotograma y lo pinta sobre `canvas`. Escrito aparte, según la norma.
fn paint(a: Allocator, data: []const u8, canvas: []u32, w: usize) ![]const u8 {
    try testing.expectEqualSlices(u8, &.{ 0x21, 0xF9, 4 }, data[0..3]);
    const see_through = data[3] & 1 != 0;
    const f = data[8..];
    try testing.expectEqual(0x2C, f[0]);
    const x0, const y0 = .{ std.mem.readInt(u16, f[1..3], .little), std.mem.readInt(u16, f[3..5], .little) };
    const own, const tall = .{ std.mem.readInt(u16, f[5..7], .little), std.mem.readInt(u16, f[7..9], .little) };
    const colors = f[10..][0..768];
    var rest = f[779..];
    var bits: Bytes = .empty;
    while (rest[0] != 0) {
        try bits.appendSlice(a, rest[1..][0..rest[0]]);
        rest = rest[1 + @as(usize, rest[0]) ..];
    }
    var words = std.ArrayListUnmanaged([]const u8).empty;
    var pixels: Bytes = .empty;
    try pixels.ensureTotalCapacity(a, @as(usize, own) * tall + 1);
    var width: u5 = 9;
    var at: usize = 0;
    var last: ?[]const u8 = null;
    while (true) {
        var code: usize = 0;
        for (0..width) |k| code |= @as(usize, bits.items[(at + k) / 8] >> @intCast((at + k) % 8) & 1) << @intCast(k);
        at += width;
        if (code == 257) break;
        if (code == 256) {
            words.clearRetainingCapacity();
            width = 9;
            last = null;
            continue;
        }
        const start = pixels.items.len;
        if (code < 256) {
            pixels.appendAssumeCapacity(@intCast(code));
        } else if (code - 258 < words.items.len) {
            pixels.appendSliceAssumeCapacity(words.items[code - 258]);
        } else {
            try testing.expect(code - 258 == words.items.len);
            pixels.appendSliceAssumeCapacity(last.?);
            pixels.appendAssumeCapacity(last.?[0]);
        }
        if (last) |l| if (words.items.len < 4096 - 258) {
            // La palabra anterior y la primera letra de esta, que van seguidas.
            try words.append(a, pixels.items[start - l.len .. start + 1]);
            if (words.items.len + 258 == @as(usize, 1) << width and width < 12) width += 1;
        };
        last = pixels.items[start..];
    }
    try testing.expectEqual(@as(usize, own) * tall, pixels.items.len);
    for (pixels.items, 0..) |c, i| {
        if (see_through and c == clear) continue;
        canvas[(y0 + i / own) * w + x0 + i % own] = @as(u32, colors[@as(usize, c) * 3]) << 16 | @as(u32, colors[@as(usize, c) * 3 + 1]) << 8 | colors[@as(usize, c) * 3 + 2];
    }
    return rest[1..];
}

test "un GIF se lee como dice la norma y se parece a lo que era" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w, const h = .{ 211, 97 };
    const last = try a.alloc(u32, w * h);
    const canvas = try a.alloc(u32, w * h);
    var sizes: [4]usize = undefined;
    for (&sizes, 0..) |*size, k| {
        const image = try sample(a, w, h, 20 + k * 6);
        const data = try gif(a, image, last, w, h, k == 0, 4);
        size.* = data.len;
        const rest = try paint(a, if (k == 0) data[32..] else data, canvas, w);
        try testing.expectEqual(0, rest.len);
        var sum: u64 = 0;
        for (image, canvas) |p, q| inline for (0..3) |c| {
            sum += @abs(@as(i32, channel(p, c)) - channel(q, c));
        };
        try testing.expect(sum / (w * h * 3) < 9);
    }
    // Después del primero solo va lo que cambia.
    try testing.expect(sizes[1] < sizes[0] / 3);
    // Lo que casi no cambia acaba siendo exacto: no queda una sombra.
    const still = try a.alloc(u32, w * h);
    for ([_]u32{ 0x404040, 0x434343, 0x434343, 0x434343, 0x434343 }, 0..) |c, k| {
        @memset(still, c);
        const data = try gif(a, still, last, w, h, k == 0, 4);
        _ = try paint(a, if (k == 0) data[32..] else data, canvas, w);
    }
    try testing.expectEqual(0x434343, canvas[w * 5 + 7]);
    // Sin cambios también es un fotograma.
    _ = try paint(a, try gif(a, try sample(a, w, h, 38), last, w, h, false, 4), canvas, w);
}

test "un JPEG vuelve casi igual" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2]usize{ .{ 64, 48 }, .{ 37, 21 }, .{ 1, 1 } }) |size| {
        const image = try a.alloc(u32, size[0] * size[1]);
        for (image, 0..) |*o, i| {
            const x, const y = .{ i % size[0], i / size[0] };
            o.* = @intCast((x * 255 / size[0]) << 16 | (y * 255 / size[1]) << 8 | 90);
        }
        const data = try print(a, image, size[0], size[1], 95);
        var report: picture.Report = .{};
        const back = try jpeg.read(a, data, &report);
        try testing.expectEqual(size, .{ back.width, back.height });
        for (image, back.pixels) |p, q| {
            // Al leer, los canales van en el orden de los bytes.
            const own = @byteSwap(q) >> 8;
            inline for (0..3) |c| try testing.expect(@abs(@as(i32, channel(p, c)) - channel(own, c)) < 12);
        }
    }
}
