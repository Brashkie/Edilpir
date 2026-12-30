//! Imágenes: lectura de PNG y JPEG, reducciones, relieve y escritura de PNG.
//!
//! Los archivos pueden venir dañados o hechos a propósito para fallar. Por eso
//! este módulo se compila siempre con las comprobaciones de Zig, también en la
//! versión final: un error de índices pararía el programa, pero no corrompería la
//! memoria.

const std = @import("std");
const builtin = @import("builtin");
const compress = @import("compress.zig");
const jpeg = @import("jpeg.zig");
const Allocator = std.mem.Allocator;

/// Cuatro mil por cuatro mil: 64 MB en memoria.
pub const max_pixels = 4096 * 4096;

pub const Failure = error{ OutOfMemory, Wrong };

/// Por qué ha fallado algo.
pub const Report = struct {
    room: [200]u8 = undefined,
    text: []const u8 = "no hay memoria suficiente",

    pub fn say(r: *Report, text: []const u8) error{Wrong} {
        r.text = text;
        return error.Wrong;
    }
    pub fn print(r: *Report, comptime format: []const u8, values: anytype) error{Wrong} {
        r.text = std.fmt.bufPrint(&r.room, format, values) catch "archivo no válido";
        return error.Wrong;
    }
    pub fn tooLarge(r: *Report, width: usize, height: usize) error{Wrong} {
        return r.print("imagen de {}x{}: el máximo son 16 millones de píxeles", .{ width, height });
    }
};

/// Píxeles con bytes R, G, B y 255, con la fila superior primero.
pub const Image = struct { width: usize, height: usize, pixels: []u32 };

pub inline fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | @as(u32, g) << 8 | @as(u32, b) << 16 | 0xFF00_0000;
}

// ------------------------------------------------------------------- sumas

const crc_tables = blk: {
    @setEvalBranchQuota(100_000);
    var tables: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) 0xEDB8_8320 ^ (c >> 1) else c >> 1;
        tables[0][i] = c;
    }
    for (1..8) |k| for (0..256) |i| {
        const last = tables[k - 1][i];
        tables[k][i] = last >> 8 ^ tables[0][last & 0xFF];
    };
    break :blk tables;
};

/// La versión en ensamblador, en `crc.S`.
const assembly = struct {
    extern fn edilpir_crc_ready() bool;
    extern fn edilpir_crc_fold(crc: u32, data: [*]const u8, size: usize) u32;

    /// 0 sin mirar, 1 no se puede, 2 se puede.
    var state: std.atomic.Value(u8) = .init(0);

    fn ready() bool {
        if (builtin.cpu.arch != .x86_64) return false;
        if (state.load(.monotonic) == 0) state.store(if (edilpir_crc_ready()) 2 else 1, .monotonic);
        return state.load(.monotonic) == 2;
    }
};

/// CRC-32 (IEEE), el mismo que usan PNG y ZIP. Para seguir con más datos se le da
/// el resultado anterior.
pub fn crc32(last: u32, data: []const u8) u32 {
    if (data.len < 64 or !assembly.ready()) return crcByTables(last, data);
    const whole = data.len & ~@as(usize, 15);
    return crcByTables(~assembly.edilpir_crc_fold(~last, data.ptr, whole), data[whole..]);
}

fn crcByTables(last: u32, data: []const u8) u32 {
    var c = ~last;
    var rest = data;
    while (rest.len >= 8) : (rest = rest[8..]) {
        const word = std.mem.readInt(u64, rest[0..8], .little) ^ c;
        c = 0;
        inline for (0..8) |k| c ^= crc_tables[7 - k][@as(u8, @truncate(word >> (k * 8)))];
    }
    for (rest) |byte| c = crc_tables[0][@as(u8, @truncate(c)) ^ byte] ^ c >> 8;
    return ~c;
}

fn adler32(data: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    // Con 5552 bytes todavía no se desborda ninguna suma.
    var parts = std.mem.window(u8, data, 5552, 5552);
    while (parts.next()) |part| {
        for (part) |byte| {
            a += byte;
            b += a;
        }
        a %= 65521;
        b %= 65521;
    }
    return b << 16 | a;
}

// ----------------------------------------------------------------- DEFLATE

const Bits = struct {
    data: []const u8,
    buffer: u64 = 0,
    count: u32 = 0,
    /// Bits a cero inventados tras el final.
    extra: u32 = 0,

    inline fn fill(b: *Bits) void {
        while (b.count <= 48) {
            if (b.data.len > 0) {
                b.buffer |= @as(u64, b.data[0]) << @intCast(b.count);
                b.data = b.data[1..];
            } else b.extra += 8;
            b.count += 8;
        }
    }
    inline fn skip(b: *Bits, n: u32) void {
        b.buffer >>= @intCast(n);
        b.count -= n;
    }
    inline fn take(b: *Bits, n: u32) u32 {
        b.fill();
        const value: u32 = @truncate(b.buffer & ((@as(u64, 1) << @intCast(n)) - 1));
        b.skip(n);
        return value;
    }
    inline fn overrun(b: *const Bits) bool {
        return b.extra > b.count;
    }
};

const fast_bits = 9;

/// Código de Huffman canónico. Los códigos cortos se resuelven con una tabla.
const Huffman = struct {
    /// `símbolo << 4 | longitud`, o 0.
    fast: [1 << fast_bits]u16,
    count: [16]u16,
    symbols: [320]u16,

    fn init(h: *Huffman, lengths: []const u8, report: *Report) Failure!void {
        h.count = @splat(0);
        for (lengths) |l| h.count[l] += 1;
        h.count[0] = 0;
        var free: i32 = 1;
        for (h.count[1..]) |c| {
            free = free * 2 - c;
            if (free < 0) return report.say("código de PNG no válido");
        }
        var starts: [16]u16 = @splat(0);
        var codes: [16]u32 = @splat(0);
        for (1..16) |i| {
            starts[i] = starts[i - 1] + h.count[i - 1];
            codes[i] = (codes[i - 1] + h.count[i - 1]) << 1;
        }
        h.symbols = @splat(0);
        h.fast = @splat(0);
        for (lengths, 0..) |length, symbol| {
            if (length == 0) continue;
            h.symbols[starts[length]] = @intCast(symbol);
            starts[length] += 1;
            const code = codes[length];
            codes[length] += 1;
            if (length > fast_bits) continue;
            // Los códigos llegan con el bit más significativo primero.
            var slot: usize = @bitReverse(code) >> @intCast(32 - @as(u32, length));
            while (slot < h.fast.len) : (slot += @as(usize, 1) << @intCast(length)) {
                h.fast[slot] = @as(u16, @intCast(symbol)) << 4 | length;
            }
        }
    }

    inline fn next(h: *const Huffman, bits: *Bits, report: *Report) Failure!u32 {
        bits.fill();
        const entry = h.fast[@as(usize, @truncate(bits.buffer & (h.fast.len - 1)))];
        if (entry != 0) {
            bits.skip(entry & 15);
            return entry >> 4;
        }
        return h.long(bits, report);
    }
    fn long(h: *const Huffman, bits: *Bits, report: *Report) Failure!u32 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        for (1..16) |length| {
            code |= @intCast(bits.buffer >> @intCast(length - 1) & 1);
            const count: i32 = h.count[length];
            if (code - count < first) {
                bits.skip(@intCast(length));
                return h.symbols[@intCast(index + code - first)];
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        return report.say("código de PNG no válido");
    }
};

const lengths_base = compress.length_base;
const distances_base = compress.distance_base;

/// Descomprime en `out` y devuelve cuánto ha ocupado; si no cabe es un error.
fn inflate(data: []const u8, out: []u8, report: *Report) Failure!usize {
    const wrong = "datos comprimidos no válidos";
    var bits: Bits = .{ .data = data };
    var literals: Huffman = undefined;
    var distances: Huffman = undefined;
    var at: usize = 0;
    while (true) {
        const last = bits.take(1) == 1;
        switch (bits.take(2)) {
            0 => {
                bits.skip(bits.count % 8);
                const length = bits.take(16);
                if (length != ~bits.take(16) & 0xFFFF or at + length > out.len) return report.say(wrong);
                for (out[at..][0..length]) |*o| o.* = @intCast(bits.take(8));
                at += length;
            },
            1, 2 => |kind| {
                if (kind == 1) {
                    const fixed = [_]u8{8} ** 144 ++ [_]u8{9} ** 112 ++ [_]u8{7} ** 24 ++ [_]u8{8} ** 8;
                    try literals.init(&fixed, report);
                    try distances.init(&([_]u8{5} ** 30), report);
                } else try dynamic(&bits, &literals, &distances, report);
                while (true) {
                    const symbol = try literals.next(&bits, report);
                    if (symbol < 256) {
                        if (at == out.len) return report.say(wrong);
                        out[at] = @intCast(symbol);
                        at += 1;
                    } else if (symbol == 256) {
                        break;
                    } else {
                        const i = symbol - 257;
                        if (i >= lengths_base.len) return report.say(wrong);
                        const length = lengths_base[i] + bits.take(compress.length_extra[i]);
                        const j = try distances.next(&bits, report);
                        if (j >= distances_base.len) return report.say(wrong);
                        const distance = distances_base[j] + bits.take(compress.distance_extra[j]);
                        if (distance > at or at + length > out.len) return report.say(wrong);
                        // Puede leer lo que él mismo acaba de escribir.
                        for (out[at..][0..length], out[at - distance ..][0..length]) |*o, v| o.* = v;
                        at += length;
                    }
                    if (bits.overrun()) return report.say(wrong);
                }
            },
            else => return report.say(wrong),
        }
        if (bits.overrun()) return report.say(wrong);
        if (last) return at;
    }
}

fn dynamic(bits: *Bits, literals: *Huffman, distances: *Huffman, report: *Report) Failure!void {
    const wrong = "tabla de códigos de PNG no válida";
    const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    const first = bits.take(5) + 257;
    const total = first + bits.take(5) + 1;
    var small: [19]u8 = @splat(0);
    for (order[0 .. bits.take(4) + 4]) |slot| small[slot] = @intCast(bits.take(3));
    try literals.init(&small, report);
    var lengths: [320]u8 = undefined;
    var used: usize = 0;
    while (used < total) {
        const symbol = try literals.next(bits, report);
        const value: u8, const times: usize = switch (symbol) {
            16 => .{ if (used > 0) lengths[used - 1] else return report.say(wrong), 3 + bits.take(2) },
            17 => .{ 0, 3 + bits.take(3) },
            18 => .{ 0, 11 + bits.take(7) },
            else => .{ @intCast(symbol), 1 },
        };
        if (used + times > total) return report.say(wrong);
        @memset(lengths[used..][0..times], value);
        used += times;
    }
    if (bits.overrun()) return report.say(wrong);
    try literals.init(lengths[0..first], report);
    try distances.init(lengths[first..total], report);
}

// --------------------------------------------------------------------- PNG

const signature = "\x89PNG\r\n\x1a\n";

/// Con `clear`, en lugar de 255 va la opacidad de cada píxel.
fn readPng(a: Allocator, data: []const u8, clear: bool, report: *Report) Failure!Image {
    const cut = "PNG incompleto";
    if (!std.mem.startsWith(u8, data, signature)) return report.say("no es una imagen PNG ni JPEG");
    var rest = data[signature.len..];
    var header: ?[]const u8 = null;
    var palette: []const u8 = &.{};
    var opacity: []const u8 = &.{};
    var packed_data: std.ArrayListUnmanaged(u8) = .{};
    while (true) {
        if (rest.len < 12) return report.say(cut);
        const length: usize = std.mem.readInt(u32, rest[0..4], .big);
        if (rest.len - 12 < length) return report.say(cut);
        const body = rest[4..][0 .. length + 4];
        if (crc32(0, body) != std.mem.readInt(u32, rest[length + 8 ..][0..4], .big)) {
            return report.say("PNG dañado (CRC incorrecto)");
        }
        rest = rest[length + 12 ..];
        const kind = body[0..4];
        const own = body[4..];
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (own.len != 13) return report.say(cut);
            header = own;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            palette = own[0 .. own.len / 3 * 3];
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            opacity = own;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try packed_data.appendSlice(a, own);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    const h = header orelse return report.say(cut);
    const width: usize = std.mem.readInt(u32, h[0..4], .big);
    const height: usize = std.mem.readInt(u32, h[4..8], .big);
    const depth: usize = h[8];
    const color = h[9];
    if (width == 0 or height == 0 or width * height > max_pixels) return report.tooLarge(width, height);
    if (h[12] != 0) return report.say("los PNG entrelazados todavía no se pueden leer");
    const known = switch (color) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        2, 4, 6 => depth == 8 or depth == 16,
        else => false,
    };
    if (!known) return report.say("tipo de PNG no válido");
    const channels: usize = switch (color) {
        2 => 3,
        4 => 2,
        6 => 4,
        else => 1,
    };
    const row = (width * channels * depth + 7) / 8;
    // Distancia al byte equivalente del píxel anterior.
    const step = (channels * depth + 7) / 8;
    const size = (row + 1) * height;
    // DEFLATE no pasa de 1032 a 1: un archivo pequeño no puede pedir mucha memoria.
    if (packed_data.items.len < 2 or size / 1032 > packed_data.items.len) return report.say(cut);
    const raw = try a.alloc(u8, size);
    if (try inflate(packed_data.items[2..], raw, report) != size) return report.say(cut);

    const pixels = try a.alloc(u32, width * height);
    const nothing = try a.alloc(u8, row);
    @memset(nothing, 0);
    var above: []const u8 = nothing;
    for (0..height) |y| {
        const line = raw[y * (row + 1) + 1 ..][0..row];
        switch (raw[y * (row + 1)]) {
            0 => {},
            1 => for (step..@max(row, step)) |i| {
                line[i] +%= line[i - step];
            },
            2 => for (line, above) |*o, up| {
                o.* +%= up;
            },
            3 => for (line, above, 0..) |*o, up, i| {
                const left: u16 = if (i >= step) line[i - step] else 0;
                o.* +%= @intCast((left + up) / 2);
            },
            4 => for (line, above, 0..) |*o, up, i| {
                o.* +%= if (i >= step) compress.paeth(line[i - step], up, above[i - step]) else up;
            },
            else => return report.say("filtro de PNG no válido"),
        }
        above = line;
        for (pixels[y * width ..][0..width], 0..) |*o, x| {
            const at = x * channels;
            o.* = switch (color) {
                0, 3, 4 => blk: {
                    // Muestra con su profundidad original, o su byte alto.
                    const sample: usize = switch (depth) {
                        8 => line[at],
                        16 => line[at * 2],
                        else => line[at * depth / 8] >> @intCast(8 - depth - at * depth % 8) &
                            ((@as(u8, 1) << @intCast(depth)) - 1),
                    };
                    if (color == 3) {
                        if (sample * 3 >= palette.len) return report.say("color fuera de la paleta");
                        break :blk rgb(palette[sample * 3], palette[sample * 3 + 1], palette[sample * 3 + 2]);
                    }
                    const most = (@as(usize, 1) << @intCast(@min(depth, 8))) - 1;
                    const v: u8 = @intCast(sample * 255 / most);
                    break :blk rgb(v, v, v);
                },
                else => if (depth == 8)
                    rgb(line[at], line[at + 1], line[at + 2])
                else
                    rgb(line[at * 2], line[at * 2 + 2], line[at * 2 + 4]),
            };
            if (!clear) continue;
            const wide = depth / 8;
            const own: u8 = switch (color) {
                4 => line[(at + 1) * wide],
                6 => line[(at + 3) * wide],
                3 => blk: {
                    const i = line[at * depth / 8] >> @intCast(8 - depth - at * depth % 8) & @as(u8, @intCast((@as(u16, 1) << @intCast(depth)) - 1));
                    break :blk if (i < opacity.len) opacity[i] else 255;
                },
                else => 255,
            };
            o.* = o.* & 0xFF_FFFF | @as(u32, own) << 24;
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// Escribe un PNG con los datos ya en formato zlib.
fn wrap(a: Allocator, width: usize, height: usize, parts: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    var length: usize = 0;
    for (parts) |p| length += p.len;
    try out.ensureTotalCapacityPrecise(a, length + 64);
    try out.appendSlice(a, signature);
    var header: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 2, 0, 0, 0 }; // 8 bits por canal, RGB
    std.mem.writeInt(u32, header[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, header[4..8], @intCast(height), .big);
    try chunk(a, &out, "IHDR", &.{&header});
    try chunk(a, &out, "IDAT", parts);
    try chunk(a, &out, "IEND", &.{});
    return out.items;
}

fn chunk(a: Allocator, out: *std.ArrayListUnmanaged(u8), kind: *const [4]u8, parts: []const []const u8) Allocator.Error!void {
    var length: usize = 0;
    var sum = crc32(0, kind);
    for (parts) |p| {
        length += p.len;
        sum = crc32(sum, p);
    }
    var number: [4]u8 = undefined;
    std.mem.writeInt(u32, &number, @intCast(length), .big);
    try out.appendSlice(a, &number);
    try out.appendSlice(a, kind);
    for (parts) |p| try out.appendSlice(a, p);
    std.mem.writeInt(u32, &number, sum, .big);
    try out.appendSlice(a, &number);
}

/// PNG RGB de 8 bits sin comprimir. Cada fila de `raw` empieza por su filtro.
fn storedPng(a: Allocator, width: usize, height: usize, raw: []const u8) Allocator.Error![]u8 {
    // zlib con bloques almacenados, de 65535 bytes como máximo.
    var zlib: std.ArrayListUnmanaged(u8) = .{};
    try zlib.ensureTotalCapacityPrecise(a, raw.len + raw.len / 65535 * 5 + 16);
    try zlib.appendSlice(a, &.{ 0x78, 0x01 });
    var rest = raw;
    while (rest.len > 0) {
        const part = rest[0..@min(rest.len, 65535)];
        rest = rest[part.len..];
        const size: u16 = @intCast(part.len);
        const low: u8 = @truncate(size);
        const high: u8 = @truncate(size >> 8);
        try zlib.appendSlice(a, &.{ @intFromBool(rest.len == 0), low, high, ~low, ~high });
        try zlib.appendSlice(a, part);
    }
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, adler32(raw), .big);
    return wrap(a, width, height, &.{ zlib.items, &sum });
}

/// PNG RGB comprimido, a partir de píxeles 0x00RRGGBB.
fn writePng(a: Allocator, width: usize, height: usize, pixels: []const u32) Allocator.Error![]u8 {
    const raw = try a.alloc(u8, (width * 3 + 1) * height);
    compress.pngRows(pixels.ptr, width, height, raw.ptr);
    const room = try a.alloc(u8, raw.len);
    const work = try a.create(compress.Work);
    const size = compress.deflate(raw.ptr, raw.len, room.ptr, room.len, work);
    if (size == 0) return storedPng(a, width, height, raw);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, adler32(raw), .big);
    return wrap(a, width, height, &.{ &.{ 0x78, 0x01 }, room[0..size], &sum });
}

// ------------------------------------------------------------- reducciones

pub fn half(a: Allocator, image: Image) Allocator.Error!Image {
    const w = @max(image.width / 2, 1);
    const h = @max(image.height / 2, 1);
    const out = try a.alloc(u32, w * h);
    for (0..h) |y| {
        const upper = image.pixels[@min(y * 2, image.height - 1) * image.width ..][0..image.width];
        const lower = image.pixels[@min(y * 2 + 1, image.height - 1) * image.width ..][0..image.width];
        // De ocho en ocho lo que se pueda.
        const V = @Vector(8, u32);
        const fast = if (image.width >= 2) w / 8 * 8 else 0;
        var from: usize = 0;
        while (from < fast) : (from += 8) {
            var low: V = @splat(0x0002_0002);
            var high: V = @splat(0x0002_0002);
            inline for (.{ upper, lower }) |line| {
                const all: @Vector(16, u32) = line[from * 2 ..][0..16].*;
                inline for (0..2) |side| {
                    const p = @shuffle(u32, all, undefined, std.simd.iota(i32, 8) * @as(@Vector(8, i32), @splat(2)) + @as(@Vector(8, i32), @splat(side)));
                    low += p & @as(V, @splat(0x00FF_00FF));
                    high += p >> @splat(8) & @as(V, @splat(0x00FF_00FF));
                }
            }
            out[y * w + from ..][0..8].* = (low >> @splat(2) & @as(V, @splat(0x00FF_00FF))) | (high >> @splat(2) & @as(V, @splat(0x00FF_00FF))) << @splat(8);
        }
        for (out[y * w ..][fast..w], fast..) |*o, x| {
            const x0 = @min(x * 2, image.width - 1);
            const x1 = @min(x * 2 + 1, image.width - 1);
            // Dos canales por suma, con hueco para que no se mezclen.
            var sums = [2]u32{ 0x0002_0002, 0x0002_0002 };
            for ([4]u32{ upper[x0], upper[x1], lower[x0], lower[x1] }) |p| {
                sums[0] += p & 0x00FF_00FF;
                sums[1] += p >> 8 & 0x00FF_00FF;
            }
            o.* = (sums[0] >> 2 & 0x00FF_00FF) | (sums[1] >> 2 & 0x00FF_00FF) << 8;
        }
    }
    return .{ .width = w, .height = h, .pixels = out };
}

/// Altura del blanco sobre el negro, en partes del ancho de la imagen.
const relief_depth = 0.02;

/// Mapa de normales a partir de alturas en gris, o nulo si no es gris.
fn relief(a: Allocator, image: Image) Allocator.Error!?Image {
    for (image.pixels) |p| {
        const c: [4]u8 = @bitCast(p);
        const x = @max(c[0], c[1]) - @min(c[0], c[1]);
        const y = @max(c[1], c[2]) - @min(c[1], c[2]);
        if (@max(x, y) > 2) return null;
    }
    const w = image.width;
    const h = image.height;
    const height = struct {
        fn height(i: Image, x: usize, y: usize) f32 {
            const c: [4]u8 = @bitCast(i.pixels[y % i.height * i.width + x % i.width]);
            return @as(f32, @floatFromInt(c[1])) / 255.0;
        }
    }.height;
    const out = try a.alloc(u32, w * h);
    for (0..h) |y| for (0..w) |x| {
        // V crece hacia arriba y las filas, hacia abajo.
        const dx = (height(image, x + w - 1, y) - height(image, x + 1, y)) * 0.5 * @as(f32, @floatFromInt(w)) * relief_depth;
        const dy = (height(image, x, y + 1) - height(image, x, y + h - 1)) * 0.5 * @as(f32, @floatFromInt(h)) * relief_depth;
        const scale = 1.0 / @sqrt(dx * dx + dy * dy + 1.0);
        var c: [3]u8 = undefined;
        for (&c, [3]f32{ dx, dy, 1 }) |*o, v| o.* = @intFromFloat(@round((v * scale * 0.5 + 0.5) * 255.0));
        out[y * w + x] = rgb(c[0], c[1], c[2]);
    };
    return .{ .width = w, .height = h, .pixels = out };
}

// ---------------------------------------------------------------- frontera

/// Memoria de una respuesta. Se libera de una vez con `edilpir_files_release`.
pub const Arena = std.heap.ArenaAllocator;

pub fn arena() ?*Arena {
    const own = std.heap.page_allocator.create(Arena) catch return null;
    own.* = Arena.init(std.heap.page_allocator);
    return own;
}

pub export fn edilpir_files_release(own: *Arena) void {
    own.deinit();
    std.heap.page_allocator.destroy(own);
}

pub const Level = extern struct { pixels: [*]const u32, width: u32, height: u32 };

pub const Opened = extern struct {
    /// La imagen y sus reducciones a la mitad, hasta 1x1.
    levels: [26]Level,
    /// Cero si no se ha podido leer o, al pedir relieve, si no hay que convertir.
    count: usize,
    /// Color medio lineal.
    mean: [3]f32,
    message: [*]const u8,
    message_size: usize,
};

fn present(a: Allocator, image: Image, out: *Opened) Allocator.Error!void {
    var table: [256]f32 = undefined;
    for (&table, 0..) |*o, i| {
        const c = @as(f32, @floatFromInt(i)) / 255.0;
        o.* = if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }
    var sum: @Vector(3, f64) = @splat(0);
    for (image.pixels) |p| {
        const c: [4]u8 = @bitCast(p);
        sum += .{ table[c[0]], table[c[1]], table[c[2]] };
    }
    for (0..3) |i| out.mean[i] = @floatCast(sum[i] / @as(f64, @floatFromInt(image.pixels.len)));
    var level = image;
    while (true) {
        out.levels[out.count] = .{ .pixels = level.pixels.ptr, .width = @intCast(level.width), .height = @intCast(level.height) };
        out.count += 1;
        if (level.width * level.height == 1) return;
        level = try half(a, level);
    }
}

/// Lee un PNG o un JPEG, según su contenido.
pub fn read(a: Allocator, data: []const u8, clear: bool, report: *Report) Failure!Image {
    const is_jpeg = std.mem.startsWith(u8, data, &.{ 0xFF, 0xD8 });
    return if (is_jpeg) jpeg.read(a, data, report) else readPng(a, data, clear, report);
}

fn open(a: Allocator, data: []const u8, out: *Opened, report: *Report) Failure!void {
    try present(a, try read(a, data, false, report), out);
}

/// Lee un PNG o un JPEG, según su contenido. Nulo si no hay memoria.
export fn edilpir_picture_open(data: [*]const u8, size: usize, out: *Opened) ?*Arena {
    const own = arena() orelse return null;
    out.count = 0;
    var report: Report = .{};
    open(own.allocator(), data[0..size], out, &report) catch {
        out.count = 0;
        const text = own.allocator().dupe(u8, report.text) catch "";
        out.message = text.ptr;
        out.message_size = text.len;
    };
    return own;
}

/// Convierte una imagen de alturas, si lo es, en mapa de normales.
export fn edilpir_picture_relief(pixels: [*]u32, width: usize, height: usize, out: *Opened) ?*Arena {
    const own = arena() orelse return null;
    const a = own.allocator();
    out.count = 0;
    const image: Image = .{ .width = width, .height = height, .pixels = pixels[0 .. width * height] };
    const map = relief(a, image) catch null;
    if (map) |found| present(a, found, out) catch {
        out.count = 0;
    };
    return own;
}

/// PNG a partir de píxeles 0x00RRGGBB o, si no hay, de filas con su filtro.
export fn edilpir_picture_write(
    pixels: ?[*]const u32,
    raw: [*]const u8,
    width: usize,
    height: usize,
    out: *[*]const u8,
    size: *usize,
) ?*Arena {
    const own = arena() orelse return null;
    const a = own.allocator();
    const file = (if (pixels) |p|
        writePng(a, width, height, p[0 .. width * height])
    else
        storedPng(a, width, height, raw[0 .. (width * 3 + 1) * height])) catch {
        edilpir_files_release(own);
        return null;
    };
    out.* = file.ptr;
    size.* = file.len;
    return own;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "sumas de referencia" {
    try testing.expectEqual(@as(u32, 0xCBF4_3926), crc32(0, "123456789"));
    try testing.expectEqual(@as(u32, 0xCBF4_3926), crc32(crc32(0, "12"), "3456789"));
    try testing.expectEqual(@as(u32, 0x11E6_0398), adler32("Wikipedia"));
    // El ensamblador y las tablas, con todos los tamaños y sin alinear.
    var random = std.Random.DefaultPrng.init(1);
    var data: [700]u8 = undefined;
    random.random().bytes(&data);
    for (0..data.len) |size| for (0..3) |from| {
        const part = data[@min(from, size)..size];
        const last = random.random().int(u32);
        try testing.expectEqual(crcByTables(last, part), crc32(last, part));
    };
}

// `zig test picture.zig crc.S -lc -O ReleaseFast` y la variable EDILPIR_BENCH.
test "medir el CRC" {
    if (!std.process.hasEnvVarConstant("EDILPIR_BENCH")) return error.SkipZigTest;
    const data = try testing.allocator.alloc(u8, 16 << 20);
    defer testing.allocator.free(data);
    var random = std.Random.DefaultPrng.init(1);
    random.random().bytes(data);
    inline for (.{ crcByTables, crc32 }, .{ "tablas", "ensamblador" }) |sum, name| {
        var best: u64 = std.math.maxInt(u64);
        for (0..30) |_| {
            var timer = try std.time.Timer.start();
            std.mem.doNotOptimizeAway(sum(0, data));
            best = @min(best, timer.read());
        }
        std.debug.print("{s}: {d:.2} GB/s\n", .{ name, @as(f64, @floatFromInt(data.len)) / @as(f64, @floatFromInt(best)) });
    }
}

// Salidas reales de `gzip -9`, sin cabecera ni suma final.
test "descomprimir datos de otro programa" {
    var report: Report = .{};
    var out: [2000]u8 = undefined;
    const fixed = "\xCB\x48\xCD\xC9\xC9\x57\xC8\x40\x90\x5C\x00";
    try testing.expectEqualStrings("hello hello hello\n", out[0..try inflate(fixed, &out, &report)]);
    try testing.expectError(error.Wrong, inflate(fixed, out[0..10], &report));
    for (0..fixed.len - 1) |cut| try testing.expectError(error.Wrong, inflate(fixed[0..cut], &out, &report));
    const other = [_]u8{
        0xed, 0x90, 0xdb, 0x8d, 0xc5, 0x20, 0x0c, 0x05, 0x5b, 0x99, 0x12, 0x62, 0x1b, 0x0c, 0xf4,
        0xdf, 0xd8, 0x0e, 0x94, 0xb0, 0xdf, 0x57, 0x8a, 0x50, 0x12, 0xce, 0xfb, 0x23, 0x18, 0x1c,
        0xa2, 0xc9, 0x49, 0x35, 0xe3, 0xd0, 0x83, 0x1d, 0x14, 0x39, 0x18, 0x8b, 0x95, 0x24, 0x15,
        0x74, 0x72, 0x44, 0x14, 0xeb, 0x23, 0x92, 0x59, 0x1c, 0xd1, 0x72, 0x15, 0xf0, 0x7d, 0x30,
        0x3f, 0x36, 0x3d, 0xc9, 0xc5, 0xde, 0xcc, 0x41, 0x26, 0x5b, 0x35, 0xa5, 0x26, 0x11, 0xec,
        0xa6, 0x65, 0x6c, 0x2a, 0x09, 0x91, 0x9c, 0x62, 0x4f, 0xd6, 0x61, 0x79, 0xd6, 0x7b, 0xde,
        0xa7, 0x3f, 0xbd, 0xea, 0x0b, 0x12, 0x2a, 0x41, 0x9a, 0xe4, 0x78, 0x42, 0xca, 0x29, 0xaa,
        0xb4, 0x06, 0xda, 0x68, 0xa6, 0xe5, 0xbe, 0xe6, 0x46, 0xb8, 0x41, 0xe2, 0x85, 0xea, 0x1b,
        0xd0, 0x98, 0x86, 0x35, 0xb2, 0xc1, 0xfb, 0x95, 0xc8, 0x5b, 0xc7, 0x52, 0x56, 0xab, 0x5b,
        0xd2, 0xaa, 0x16, 0xae, 0x57, 0xde, 0x09, 0x8e, 0x5b, 0x04, 0xdf, 0x6f, 0x93, 0xdf, 0x26,
        0xff, 0xdf, 0xe4, 0x0f,
    };
    var text: [2000]u8 = undefined;
    var stream = std.io.fixedBufferStream(&text);
    for (0..300) |i| try stream.writer().print("{} ", .{i * i % 97});
    try testing.expectEqualStrings(stream.getWritten(), out[0..try inflate(&other, &out, &report)]);
}

test "bytes al azar en el descompresor" {
    var random = std.Random.DefaultPrng.init(3);
    var report: Report = .{};
    var out: [1000]u8 = undefined;
    for (0..50_000) |_| {
        var data: [40]u8 = undefined;
        random.random().bytes(&data);
        _ = inflate(&data, &out, &report) catch {};
    }
}

fn testPng(a: Allocator, size: [2]u32, depth: u8, color: u8, palette: []const u8, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    try out.appendSlice(a, signature);
    var header: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, depth, color, 0, 0, 0 };
    std.mem.writeInt(u32, header[0..4], size[0], .big);
    std.mem.writeInt(u32, header[4..8], size[1], .big);
    try chunk(a, &out, "IHDR", &.{&header});
    try chunk(a, &out, "PLTE", &.{palette});
    const n: u8 = @intCast(raw.len);
    try chunk(a, &out, "IDAT", &.{ &.{ 0x78, 1, 1, n, 0, ~n, 255 }, raw });
    try chunk(a, &out, "IEND", &.{});
    return out.items;
}

test "tipos y filtros de PNG" {
    var own = Arena.init(testing.allocator);
    defer own.deinit();
    const a = own.allocator();
    var report: Report = .{};
    // Paleta de 2 bits: índices 0, 1, 2.
    var file = try testPng(a, .{ 3, 1 }, 2, 3, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, &.{ 0, 0b0001_1000 });
    const colors = [3]u32{ rgb(1, 2, 3), rgb(4, 5, 6), rgb(7, 8, 9) };
    try testing.expectEqualSlices(u32, &colors, (try readPng(a, file, false, &report)).pixels);
    // Gris con los filtros izquierda, arriba, media y Paeth.
    file = try testPng(a, .{ 2, 4 }, 8, 0, "", &.{ 1, 10, 5, 2, 1, 1, 3, 5, 5, 4, 1, 1 });
    for ([8]u8{ 10, 15, 11, 16, 10, 18, 11, 19 }, (try readPng(a, file, false, &report)).pixels) |v, p| {
        try testing.expectEqual(rgb(v, v, v), p);
    }
    // Gris de 1 bit y de 16.
    file = try testPng(a, .{ 2, 1 }, 1, 0, "", &.{ 0, 0b0100_0000 });
    try testing.expectEqualSlices(u32, &.{ rgb(0, 0, 0), rgb(255, 255, 255) }, (try readPng(a, file, false, &report)).pixels);
    file = try testPng(a, .{ 1, 1 }, 16, 0, "", &.{ 0, 200, 9 });
    try testing.expectEqual(rgb(200, 200, 200), (try readPng(a, file, false, &report)).pixels[0]);
}
