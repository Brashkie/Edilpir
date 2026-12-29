//! Lectura de JPEG, tanto secuencial como progresivo, de 8 bits por canal.
//!
//! Como `picture.zig`, se compila siempre con comprobaciones: los datos pueden
//! venir dañados.

const std = @import("std");
const picture = @import("picture.zig");
const Allocator = std.mem.Allocator;
const Failure = picture.Failure;
const Image = picture.Image;
const Report = picture.Report;

const cut = "JPEG incompleto";
const wrong = "JPEG no válido";

/// Orden en zigzag de los coeficientes de un bloque.
pub const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const fast_bits = 9;

const Huffman = struct {
    /// Para códigos cortos, `símbolo << 8 | longitud`, o 0.
    fast: [1 << fast_bits]u16 = @splat(0),
    symbols: []const u8,
    /// Por longitud: primer código que ya no le pertenece, alineado a 16 bits, y
    /// lo que hay que sumar a un código para hallar su símbolo.
    limit: [17]u32 = @splat(0),
    offset: [17]i32 = @splat(0),

    fn init(counts: *const [16]u8, symbols: []const u8, report: *Report) Failure!Huffman {
        var table: Huffman = .{ .symbols = symbols };
        var code: u32 = 0;
        var index: usize = 0;
        for (counts, 1..) |count, length| {
            table.offset[length] = @as(i32, @intCast(index)) - @as(i32, @intCast(code));
            for (0..count) |_| {
                if (code >> @intCast(length) != 0) return report.say(wrong);
                if (length <= fast_bits) {
                    const unused: u5 = @intCast(fast_bits - length);
                    const entry = @as(u16, symbols[index]) << 8 | @as(u16, @intCast(length));
                    @memset(table.fast[code << unused ..][0 .. @as(usize, 1) << unused], entry);
                }
                code += 1;
                index += 1;
            }
            table.limit[length] = code << @intCast(16 - length);
            code <<= 1;
        }
        return table;
    }
};

/// Bits de un tramo comprimido, con el más significativo primero.
const Bits = struct {
    data: []const u8,
    buffer: u64 = 0,
    count: u32 = 0,
    /// Bits a cero inventados al llegar a una marca o al final.
    extra: u32 = 0,

    inline fn fill(b: *Bits) void {
        if (b.count > 48) return;
        b.more();
    }
    fn more(b: *Bits) void {
        while (b.count <= 48) {
            var byte: u8 = 0;
            const data = b.data;
            if (data.len > 0 and data[0] != 0xFF) {
                byte = data[0];
                b.data = data[1..];
            } else if (data.len > 1 and data[1] == 0) {
                byte = 0xFF;
                b.data = data[2..];
            } else b.extra += 8;
            b.buffer |= @as(u64, byte) << @intCast(56 - b.count);
            b.count += 8;
        }
    }
    inline fn skip(b: *Bits, n: u32) void {
        b.buffer <<= @intCast(n);
        b.count -= n;
    }
    /// Hasta 16 bits.
    inline fn take(b: *Bits, n: u32) i32 {
        if (n == 0) return 0;
        b.fill();
        const value: i32 = @intCast(b.buffer >> @intCast(64 - n));
        b.skip(n);
        return value;
    }
    /// Entero con signo de `n` bits, como lo codifica JPEG.
    inline fn signed(b: *Bits, n: u32) i32 {
        if (n == 0) return 0;
        const value = b.take(n);
        return if (value < @as(i32, 1) << @intCast(n - 1)) value - (@as(i32, 1) << @intCast(n)) + 1 else value;
    }
    inline fn symbol(b: *Bits, table: *const Huffman, report: *Report) Failure!u32 {
        b.fill();
        const entry = table.fast[b.buffer >> (64 - fast_bits)];
        if (entry != 0) {
            b.skip(entry & 255);
            return entry >> 8;
        }
        const next: u32 = @intCast(b.buffer >> 48);
        for (fast_bits + 1..17) |length| {
            if (next < table.limit[length]) {
                b.skip(@intCast(length));
                const index = @as(i32, @intCast(next >> @intCast(16 - length))) + table.offset[length];
                if (index < 0 or index >= table.symbols.len) return report.say(wrong);
                return table.symbols[@intCast(index)];
            }
        }
        return report.say(wrong);
    }
    inline fn overrun(b: *const Bits) bool {
        return b.extra > b.count;
    }
};

const Block = [64]i16;

const Component = struct {
    id: u8,
    /// Factores de muestreo.
    h: usize,
    v: usize,
    quantizer: usize,
    /// Bloques con contenido, y por fila contando el relleno.
    columns: usize = 0,
    rows: usize = 0,
    stride: usize = 0,
    /// En orden natural, no en zigzag.
    blocks: []Block = &.{},
    dc: usize = 0,
    ac: usize = 0,
    predicted: i32 = 0,
};

/// Parámetros de una pasada.
const Pass = struct {
    first: usize,
    last: usize,
    /// Si añade un bit a lo ya leído, y su desplazamiento.
    refine: bool,
    shift: u4,
};

fn ceil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

fn big(data: []const u8) usize {
    return @as(usize, data[0]) << 8 | data[1];
}

const Decoder = struct {
    a: Allocator,
    report: *Report,
    width: usize = 0,
    height: usize = 0,
    progressive: bool = false,
    room: [3]Component = undefined,
    count: usize = 0,
    quantizers: [4]?[64]f32 = @splat(null),
    dc: [4]?Huffman = @splat(null),
    ac: [4]?Huffman = @splat(null),
    restart: usize = 0,
    /// Si los colores son RGB y no YCbCr.
    rgb: ?bool = null,

    fn components(d: *Decoder) []Component {
        return d.room[0..d.count];
    }

    fn readQuantizers(d: *Decoder, data: []const u8) Failure!void {
        var body = data;
        while (body.len > 0) {
            const info = body[0];
            const bytes: usize = if (info >> 4 == 0) 1 else 2;
            if (body.len < 1 + 64 * bytes) return d.report.say(cut);
            var table: [64]f32 = undefined;
            for (zigzag, 0..) |at, i| {
                const value = body[1 + i * bytes ..];
                table[at] = @floatFromInt(if (bytes == 1) value[0] else big(value));
            }
            body = body[1 + 64 * bytes ..];
            if (info & 15 > 3) return d.report.say(wrong);
            d.quantizers[info & 15] = table;
        }
    }

    fn readHuffman(d: *Decoder, data: []const u8) Failure!void {
        var body = data;
        while (body.len > 0) {
            const info = body[0];
            if (body.len < 17) return d.report.say(cut);
            const counts = body[1..17];
            var total: usize = 0;
            for (counts) |c| total += c;
            if (body.len - 17 < total) return d.report.say(cut);
            if (info & 15 > 3) return d.report.say(wrong);
            const set = if (info >> 4 == 0) &d.dc else &d.ac;
            set[info & 15] = try Huffman.init(counts, body[17..][0..total], d.report);
            body = body[17 + total ..];
        }
    }

    fn frame(d: *Decoder, body: []const u8, progressive: bool) Failure!void {
        if (body.len < 6) return d.report.say(cut);
        const count = body[5];
        if (d.count > 0 or body.len - 6 < @as(usize, count) * 3) return d.report.say(wrong);
        if (body[0] != 8 or (count != 1 and count != 3)) {
            return d.report.say("solo se leen JPEG de 8 bits, en gris o en color RGB");
        }
        d.progressive = progressive;
        d.height = big(body[1..]);
        d.width = big(body[3..]);
        if (d.width == 0 or d.height == 0 or d.width * d.height > picture.max_pixels) {
            return d.report.tooLarge(d.width, d.height);
        }
        for (0..count) |i| {
            const part = body[6 + i * 3 ..][0..3];
            var c: Component = .{ .id = part[0], .h = part[1] >> 4, .v = part[1] & 15, .quantizer = part[2] };
            if (c.h < 1 or c.h > 4 or c.v < 1 or c.v > 4) return d.report.say(wrong);
            if (count == 1) {
                c.h = 1; // con un solo canal no significan nada
                c.v = 1;
            }
            d.room[i] = c;
        }
        d.count = count;
        const most = d.sampling();
        const all = d.units();
        for (d.components()) |*c| {
            c.columns = ceil(d.width * c.h, most[0] * 8);
            c.rows = ceil(d.height * c.v, most[1] * 8);
            c.stride = all[0] * c.h;
            c.blocks = try d.a.alloc(Block, c.stride * all[1] * c.v);
            @memset(c.blocks, @splat(0));
        }
    }

    fn sampling(d: *Decoder) [2]usize {
        var most = [2]usize{ 1, 1 };
        for (d.components()) |c| most = .{ @max(most[0], c.h), @max(most[1], c.v) };
        return most;
    }

    /// Grupos de bloques (MCU) a lo ancho y a lo alto.
    fn units(d: *Decoder) [2]usize {
        const most = d.sampling();
        return .{ ceil(d.width, most[0] * 8), ceil(d.height, most[1] * 8) };
    }

    /// Lee una pasada y devuelve lo que queda detrás.
    fn scan(d: *Decoder, body: []const u8, data: []const u8) Failure![]const u8 {
        const report = d.report;
        if (body.len < 1) return report.say(cut);
        const count: usize = body[0];
        if (body.len < 1 + count * 2 + 3) return report.say(cut);
        const tail = body[1 + count * 2 ..];
        if (count == 0 or count > d.count) return report.say(wrong);
        var room: [3]usize = undefined;
        const chosen = room[0..count];
        for (chosen, 0..) |*slot, n| {
            const part = body[1 + n * 2 ..][0..2];
            slot.* = for (d.components(), 0..) |*c, i| {
                if (c.id != part[0]) continue;
                c.dc = part[1] >> 4;
                c.ac = part[1] & 15;
                break i;
            } else return report.say(wrong);
            if (std.mem.indexOfScalar(usize, chosen[0..n], slot.*) != null) return report.say(wrong);
        }
        const pass: Pass = if (d.progressive) .{
            .first = tail[0],
            .last = tail[1],
            .refine = tail[2] >> 4 != 0,
            .shift = @truncate(tail[2]),
        } else .{ .first = 0, .last = 63, .refine = false, .shift = 0 };
        const separate = pass.first == 0 and pass.last > 0 and d.progressive;
        if (pass.first > pass.last or pass.last > 63 or pass.shift > 13 or separate or
            (pass.first > 0 and count != 1)) return report.say(wrong);

        // Con un solo canal se va de bloque en bloque y no por grupos.
        const only = &d.room[chosen[0]];
        const size = if (count == 1) .{ only.columns, only.rows } else d.units();
        const across = size[0];
        var bits: Bits = .{ .data = data };
        var skip: u32 = 0; // bloques seguidos sin más coeficientes
        for (0..across * size[1]) |unit| {
            if (d.restart > 0 and unit > 0 and unit % d.restart == 0) {
                if (bits.overrun()) return report.say(cut);
                // Hasta la marca de reinicio, que descarta los bits sobrantes.
                const at = marker(bits.data, false) orelse return report.say(cut);
                if (bits.data[at + 1] < 0xD0 or bits.data[at + 1] > 0xD7) return report.say(cut);
                bits = .{ .data = bits.data[at + 2 ..] };
                skip = 0;
                for (d.components()) |*c| c.predicted = 0;
            }
            const x = unit % across;
            const y = unit / across;
            for (chosen) |i| {
                const c = &d.room[i];
                const h = if (count == 1) 1 else c.h;
                const v = if (count == 1) 1 else c.v;
                for (0..h * v) |k| {
                    const block = &c.blocks[(y * v + k / h) * c.stride + x * h + k % h];
                    if (pass.first == 0) {
                        if (pass.refine) {
                            block[0] |= @truncate(bits.take(1) << pass.shift);
                        } else {
                            const n = try bits.symbol(try d.pick(&d.dc, c.dc), report);
                            if (n > 15) return report.say(wrong);
                            c.predicted +%= bits.signed(n);
                            block[0] = @truncate(c.predicted << pass.shift);
                        }
                    }
                    if (pass.last > 0) {
                        const table_ac = try d.pick(&d.ac, c.ac);
                        const f = if (pass.refine) &refine else &coefficients;
                        try f(&bits, table_ac, pass, &skip, block, report);
                    }
                }
            }
            if (bits.overrun()) return report.say(cut);
        }
        for (d.components()) |*c| c.predicted = 0;
        return bits.data;
    }

    inline fn pick(d: *Decoder, set: *const [4]?Huffman, index: usize) Failure!*const Huffman {
        if (index < 4) if (set[index]) |*found| return found;
        return d.report.say(wrong);
    }

    fn finish(d: *Decoder) Failure!Image {
        // Base de la transformada inversa del coseno: [frecuencia][posición].
        var basis: [8]Row = undefined;
        for (&basis, 0..) |*row, u| {
            const scale: f32 = if (u == 0) @sqrt(0.125) else 0.5;
            for (0..8) |x| {
                const angle = @as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
                row[x] = scale * @cos(angle);
            }
        }
        const all = d.components();
        var planes: [3][]u8 = undefined;
        for (all, planes[0..all.len]) |*c, *plane| {
            if (c.quantizer > 3) return d.report.say(wrong);
            const table_q = d.quantizers[c.quantizer] orelse return d.report.say(wrong);
            const width = c.stride * 8;
            plane.* = try d.a.alloc(u8, c.blocks.len * 64);
            for (c.blocks, 0..) |*block, i| {
                inverse(block, &table_q, &basis, plane.*[i / c.stride * 8 * width + i % c.stride * 8 ..], width);
            }
        }
        const rgb = d.rgb orelse (all.len == 3 and all[0].id == 'R' and all[1].id == 'G' and all[2].id == 'B');
        const most = d.sampling();
        const pixels = try d.a.alloc(u32, d.width * d.height);
        const samples = try d.a.alloc(f32, d.width * 3);
        // Las columnas que mezcla cada píxel no dependen de la fila.
        const spots = try d.a.alloc(Between, d.width * all.len);
        for (all, 0..) |c, k| for (spots[k * d.width ..][0..d.width], 0..) |*o, x| {
            o.* = between(x, c.h, most[0], ceil(d.width * c.h, most[0]));
        };
        for (0..d.height) |y| {
            for (all, planes[0..all.len], 0..) |c, plane, k| {
                const line = samples[k * d.width ..][0..d.width];
                const at = between(y, c.v, most[1], ceil(d.height * c.v, most[1]));
                const columns = ceil(d.width * c.h, most[0]);
                const upper = plane[at.first * c.stride * 8 ..][0..columns];
                const lower = plane[at.second * c.stride * 8 ..][0..columns];
                if (c.h == most[0]) {
                    for (line, upper, lower) |*o, p, q| o.* = mix(@floatFromInt(p), @floatFromInt(q), at.t);
                } else for (line, spots[k * d.width ..][0..d.width]) |*o, s| {
                    const p = mix(@floatFromInt(upper[s.first]), @floatFromInt(lower[s.first]), at.t);
                    const q = mix(@floatFromInt(upper[s.second]), @floatFromInt(lower[s.second]), at.t);
                    o.* = mix(p, q, s.t);
                }
            }
            const first = samples[0..d.width];
            const second = samples[d.width..][0..d.width];
            const third = samples[2 * d.width ..][0..d.width];
            const out = pixels[y * d.width ..][0..d.width];
            if (all.len == 1) {
                for (out, first) |*o, l| o.* = pack(l, l, l);
            } else if (rgb) {
                for (out, first, second, third) |*o, r, g, b| o.* = pack(r, g, b);
            } else for (out, first, second, third) |*o, l, cb, cr| {
                const b = cb - 128.0;
                const r = cr - 128.0;
                o.* = pack(l + 1.402 * r, l - 0.344_136 * b - 0.714_136 * r, l + 1.772 * b);
            }
        }
        return .{ .width = d.width, .height = d.height, .pixels = pixels };
    }
};

inline fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

inline fn pack(r: f32, g: f32, b: f32) u32 {
    var c: [3]u8 = undefined;
    inline for (&c, .{ r, g, b }) |*o, v| o.* = @intFromFloat(@min(@max(v + 0.5, 0.0), 255.0));
    return picture.rgb(c[0], c[1], c[2]);
}

const Between = struct { first: usize, second: usize, t: f32 };

/// Muestras vecinas y mezcla para el píxel `i` de un canal guardado a `part / whole`
/// de la resolución, con `size` muestras.
fn between(i: usize, part: usize, whole: usize, size: usize) Between {
    const parts: f32 = @floatFromInt(part);
    const at = @max((@as(f32, @floatFromInt(i)) + 0.5) * parts / @as(f32, @floatFromInt(whole)) - 0.5, 0.0);
    const first = @min(@as(usize, @intFromFloat(at)), size - 1);
    return .{ .first = first, .second = @min(first + 1, size - 1), .t = at - @as(f32, @floatFromInt(first)) };
}

/// Primera lectura de los coeficientes de un tramo de frecuencias.
fn coefficients(bits: *Bits, table: *const Huffman, pass: Pass, skip: *u32, block: *Block, report: *Report) Failure!void {
    if (skip.* > 0) {
        skip.* -= 1;
        return;
    }
    var k = @max(pass.first, 1);
    while (k <= pass.last) {
        const symbol = try bits.symbol(table, report);
        const run = symbol >> 4;
        const size = symbol & 15;
        if (size > 0) {
            k += run;
            if (k > 63) return report.say(wrong);
            block[zigzag[k]] = @truncate(bits.signed(size) << pass.shift);
            k += 1;
        } else if (run == 15) {
            k += 16;
        } else {
            skip.* = (@as(u32, 1) << @intCast(run)) - 1 + @as(u32, @intCast(bits.take(run)));
            break;
        }
    }
}

/// Añade un bit de precisión a un tramo de frecuencias ya leído.
fn refine(bits: *Bits, table: *const Huffman, pass: Pass, skip: *u32, block: *Block, report: *Report) Failure!void {
    const bit = @as(i16, 1) << pass.shift;
    var k = pass.first;
    while (k <= pass.last) {
        // Sin más valores nuevos solo quedan correcciones de los ya conocidos.
        var zeros: u32 = 64;
        var value: i16 = 0;
        if (skip.* == 0) {
            const symbol = try bits.symbol(table, report);
            const run = symbol >> 4;
            if (symbol & 15 > 0) {
                value = if (bits.take(1) == 1) bit else -bit;
                zeros = run;
            } else if (run == 15) {
                zeros = 15;
            } else {
                skip.* = (@as(u32, 1) << @intCast(run)) + @as(u32, @intCast(bits.take(run)));
            }
        }
        while (k <= pass.last) {
            const old = &block[zigzag[k]];
            k += 1;
            if (old.* != 0) {
                if (bits.take(1) == 1 and @abs(old.*) & @as(u16, @intCast(bit)) == 0) {
                    old.* +%= if (old.* > 0) bit else -bit;
                }
            } else if (zeros == 0) {
                old.* = value;
                break;
            } else zeros -= 1;
        }
    }
    skip.* -|= 1;
}

const Row = @Vector(8, f32);

/// Transformada inversa de un bloque, escrita en `out`.
fn inverse(block: *const Block, table: *const [64]f32, basis: *const [8]Row, out: []u8, width: usize) void {
    var half: [8]Row = @splat(@splat(0));
    for (&half, 0..) |*row, v| for (0..8) |u| {
        const c = block[v * 8 + u];
        if (c != 0) row.* += basis[u] * @as(Row, @splat(@as(f32, @floatFromInt(c)) * table[v * 8 + u]));
    };
    for (0..8) |y| {
        var line: Row = @splat(128.5);
        for (half, 0..) |row, v| line += row * @as(Row, @splat(basis[v][y]));
        const bytes: @Vector(8, u8) = @intFromFloat(@min(@max(line, @as(Row, @splat(0))), @as(Row, @splat(255))));
        out[y * width ..][0..8].* = bytes;
    }
}

/// Posición de la siguiente marca. Si se pide, salta también el relleno.
fn marker(data: []const u8, padding: bool) ?usize {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, data, at, 0xFF)) |i| : (at = i + 1) {
        if (i + 1 >= data.len) return null;
        if (data[i + 1] != 0 and !(padding and data[i + 1] == 0xFF)) return i;
    }
    return null;
}

pub fn read(a: Allocator, data: []const u8, report: *Report) Failure!Image {
    const d = try a.create(Decoder);
    d.* = .{ .a = a, .report = report };
    var rest = data[2..];
    var passes: usize = 0;
    while (true) {
        // Puede haber relleno entre segmentos.
        rest = rest[marker(rest, true) orelse return report.say(cut) ..];
        const kind = rest[1];
        rest = rest[2..];
        if (kind == 0xD9) break;
        if (kind == 0x01 or (kind >= 0xD0 and kind <= 0xD7)) continue;
        if (rest.len < 2) return report.say(cut);
        const size = @max(big(rest), 2);
        if (rest.len < size) return report.say(cut);
        const body = rest[2..size];
        rest = rest[size..];
        switch (kind) {
            0xC0...0xC2 => try d.frame(body, kind == 0xC2),
            0xC4 => try d.readHuffman(body),
            0xC3, 0xC5...0xCF => return report.say("tipo de JPEG poco común, no compatible"),
            0xDB => try d.readQuantizers(body),
            0xDD => d.restart = if (body.len < 2) return report.say(cut) else big(body),
            0xEE => if (std.mem.startsWith(u8, body, "Adobe")) {
                d.rgb = if (body.len > 11) body[11] == 0 else null;
            },
            0xDA => {
                passes += 1;
                if (passes > 300) return report.say(wrong);
                rest = try d.scan(body, rest);
            },
            else => {},
        }
    }
    if (passes == 0) return report.say(cut);
    return d.finish();
}

test "un bloque liso tiene su valor exacto" {
    var out: [64]u8 = undefined;
    var block: Block = @splat(0);
    block[0] = 80;
    var basis: [8]Row = @splat(@splat(0));
    basis[0] = @splat(@sqrt(0.125));
    inverse(&block, &@splat(4), &basis, &out, 8);
    for (out) |v| try std.testing.expectEqual(@as(u8, 128 + 40), v); // 80 * 4 / 8
}
