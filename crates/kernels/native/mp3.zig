//! Leer un MP3 (MPEG 1, 2 y 2.5, capa III) y pasarlo a muestras de 16 bits.
//!
//! Los datos de un trozo pueden empezar en trozos anteriores: primero se juntan todos en
//! una sola tira. Después cada trozo se descifra, se le da su escala, se separan los
//! canales y pasa por dos transformadas, que dan 32 muestras por cada 32 bandas.

const std = @import("std");
const memory = @import("memory.zig");
const a = memory.a;
const must = memory.must;
const real = std.math.lossyCast;

pub const Clip = struct { samples: std.ArrayListUnmanaged(i16) = .empty, channels: u32 = 0, rate: u32 = 0 };

// ------------------------------------------------------------------ cabeceras

const Head = struct {
    /// Capa III de MPEG 1; si no, de MPEG 2 o 2.5, con la mitad de muestras.
    full: bool,
    rate: u32,
    /// Fila de las tablas de bandas.
    family: u8,
    channels: u8,
    /// Dos bits: intensidad, y centro y lados.
    joint: u2,
    checked: bool,
    size: usize,

    fn read(p: []const u8) ?Head {
        if (p.len < 4 or p[0] != 0xFF or p[1] & 0xE6 != 0xE2) return null;
        const version = p[1] >> 3 & 3;
        const kilobits = p[2] >> 4;
        const step = p[2] >> 2 & 3;
        if (version == 1 or kilobits == 0 or kilobits == 15 or step == 3) return null;
        const full = version == 3;
        const rates = [3]u32{ 44100, 48000, 32000 };
        const rate = rates[step] >> switch (version) {
            3 => 0,
            2 => 1,
            else => 2,
        };
        const speeds = if (full)
            [_]u32{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 }
        else
            [_]u32{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 };
        const mode = p[3] >> 6;
        const slots: usize = (if (full) @as(u32, 144_000) else 72_000) * speeds[kilobits] / rate;
        return .{
            .full = full,
            .rate = rate,
            .family = @as(u8, switch (version) {
                3 => 0,
                2 => 3,
                else => 6,
            }) + step,
            .channels = if (mode == 3) 1 else 2,
            .joint = if (mode == 1) @intCast(p[3] >> 4 & 3) else 0,
            .checked = p[1] & 1 == 0,
            .size = slots + (p[2] >> 1 & 1),
        };
    }

    fn alike(h: Head, o: Head) bool {
        return h.full == o.full and h.rate == o.rate;
    }

    fn sideSize(h: Head) usize {
        return if (h.full) (if (h.channels == 2) 32 else 17) else if (h.channels == 2) 17 else 9;
    }
};

/// Dónde empieza el primer trozo desde `from`: una cabecera a la que sigue otra igual.
fn seek(data: []const u8, from: usize) ?usize {
    var at = from;
    while (at + 4 <= data.len) : (at += 1) {
        at += std.mem.indexOfScalar(u8, data[at..], 0xFF) orelse return null;
        const h = Head.read(data[at..]) orelse continue;
        const next = at + h.size;
        if (next > data.len) continue;
        const rest = data[next..];
        // El último, o el único: detrás no hay nada, o las etiquetas del final.
        if (rest.len < 4 or std.mem.startsWith(u8, rest, "TAG") or std.mem.startsWith(u8, rest, "APET")) return at;
        if (Head.read(rest)) |o| if (h.alike(o)) return at;
    }
    return null;
}

/// Lo que ocupan las etiquetas del principio, con el título y la carátula.
pub fn tags(data: []const u8) usize {
    var at: usize = 0;
    while (data.len - at >= 10 and std.mem.eql(u8, data[at..][0..3], "ID3")) {
        var size: usize = 10;
        for (data[at + 6 ..][0..4], 0..) |b, i| size += @as(usize, b & 127) << @intCast(21 - 7 * i);
        if (data[at + 5] & 16 != 0) size += 10;
        if (size > data.len - at) return data.len;
        at += size;
    }
    return at;
}

pub fn isOne(data: []const u8) bool {
    return seek(data, tags(data)) != null;
}

// ---------------------------------------------------------------------- bits

const Bits = struct {
    /// Con ocho bytes de más al final.
    data: []const u8,
    at: usize,
    end: usize,

    fn peek(b: *const Bits) u32 {
        const word = std.mem.readInt(u64, b.data[b.at >> 3 ..][0..8], .big);
        return @truncate(word << @intCast(b.at & 7) >> 32);
    }

    fn skip(b: *Bits, n: usize) void {
        b.at = @min(b.at + n, b.end);
    }

    /// Pasado el final, ceros.
    fn take(b: *Bits, n: u5) u32 {
        if (n == 0 or b.at + n > b.end) {
            b.skip(n);
            return 0;
        }
        const x = b.peek() >> @intCast(32 - @as(u6, n));
        b.at += n;
        return x;
    }
};

/// Un código, con cada hoja en orden: los bits que tiene, en base 36, y lo que vale.
const Book = struct { table: u8, code: []const u8 };

/// Listo para usar.
const Code = struct {
    const near = 9;
    /// Por los primeros bits, la hoja, o la primera de las que empiezan así.
    fast: [1 << near]u8,
    starts: [256]u32,
    sizes: [256]u8,
    values: [256]u8,
    count: usize,

    fn init(c: *Code, comptime book: Book) void {
        c.count = book.code.len / 3;
        var at: u64 = 0;
        for (0..c.count) |i| {
            const p = book.code[i * 3 ..][0..3];
            c.starts[i] = @intCast(at);
            c.sizes[i] = std.fmt.charToDigit(p[0], 36) catch unreachable;
            c.values[i] = std.fmt.parseInt(u8, p[1..3], 16) catch unreachable;
            at += @as(u64, 1) << @intCast(32 - c.sizes[i]);
        }
        var leaf: usize = 0;
        for (&c.fast, 0..) |*f, i| {
            const first = @as(u32, @intCast(i)) << (32 - near);
            while (leaf + 1 < c.count and c.starts[leaf + 1] <= first) leaf += 1;
            f.* = @intCast(leaf);
        }
    }

    fn read(c: *const Code, b: *Bits) u8 {
        const next = b.peek();
        var i: usize = c.fast[next >> (32 - near)];
        while (i + 1 < c.count and c.starts[i + 1] <= next) i += 1;
        b.skip(c.sizes[i]);
        return c.values[i];
    }
};

/// Los de la norma.
const books = [_]Book{
    .{ .table = 1, .code = "311301210100" },
    .{ .table = 2, .code = "622602512521520311301310100" },
    .{ .table = 3, .code = "622602512521520310211201200" },
    .{ .table = 5, .code = "833823732631713703730722612621602620311301310100" },
    .{ .table = 6, .code = "733703623632630513531522502412421420301211310300" },
    .{ .table = 7, .code = "a55a45a54a53935944925952815851905934850943933824842714741740804823832803713731730722612521602620411301310100" },
    .{ .table = 8, .code = "b55b54a45953a35a44925952905815851934943950933824842814741804840823832813831803830622602620412421211301310200" },
    .{ .table = 9, .code = "955945835853954905844825852815751734743850804724742733740614641623632513531603630522502412421420311301310300" },
    .{ .table = 10, .code = "b77b67b76b57b75b66a47a74a56a65a37a73a46b55b54a63927972a64a07970962a45a35906a53a44817871936926a25a52915951a34a43816861860905950924942933904814841840823" ++
        "832803713731730722612621602620411301310100" },
    .{ .table = 11, .code = "a77a67a76a75a66a47a74b57b55a56a65937973946a45a54a35a53827872964907771817870836863860944925952905815762826806716761851834850943933824842814841804840723" ++
        "732613631703730622521412502520311301310200" },
    .{ .table = 12, .code = "a77a67976957975966947974965856837973955827872846864817871907970836863845854844906905726762761816860835853825852715751734743850804724742714633641623632" ++
        "740703630513531522412421502520400311301310" },
    .{ .table = 13, .code = "jfejfcifdhedgffgefgdfgeegcfgdegbfgfbgcegdchafhe9fecfddgfagcdfbefebf9fff9feafbdfdbf8fff8fccgaeg9ef8eg7fg7eef7edafadfbcfcbff6e6fee8e5fe9ded9ef5ee7eacebb" ++
        "e4fef4fcafe6ef3d3fe8ded8d2fdf2e6ee9cd0fec9e5edabe7ded7d4eec8ed6d3edb9e9beaac1fcf1cf0dbade5de4d8cd6dde3ce2d2ed0ec1ece1de0d5ddd5d7cdc7d4dd8bdb8dd4d9ada9" ++
        "d6ccc6c3ddd3d7bc2dcd2c1dcb7d5cdc5d99d7acc3da7d97c4bbd1c0dcd0c8aca8c4ccc4c6bcb6b3cb2cbc2b5bcb5c89b1cbc1c98c0cbc0cb4c6aca6c79b3bbb3c88c5ab2bca5c69ba4c78" ++
        "c87b94c77c76ab2a1bab1b0bbb0b96b4ab3aba3b59b95a2aaa2a1aaa1b0ab68aa0b86b49a93b39b58b85b67a29a92b57b75a38a83b66b47b74b56b65b73919991a09a90a48a84a72b46b64" ++
        "928982918a37a27917971a55a07a70a36a63a45a54a26a62a35881908980916961906960a53a44925952905815851934943950924942933814741804840823832713731703730722612621" ++
        "602620411401310100" },
    .{ .table = 15, .code = "dffdefdfeddfceedfddcfdfcddededdbfcfbdcedeccddcafcfacbecebccdcdcc9fcf9ceacbdcdbc8fcf8cccc9ece9c7fcf7cadcdacbcc6fdaed0fbcbbf6c8ece8c5fc9dbf5b7ebe7bacbca" ++
        "bbbcd9c8db4fbf4b3fbf3bd8be6b2fbf2c6ecf0b1fbf1b9cbc9b5ebabbbabe5b7dbd7b4ebe4b8cbc8b3eb6dbd6be3b9bbb9b2ebaabe2b1ebe1c0ece0b5dbd5b7cbc7b4db8bad4bb8b9aba9" ++
        "b6cbc6b3dad3ad2b2db0da1da7bab7ad1b5cbd0ac5a8aaa8a4cac4a6bab6b99b0ca3cac3a7aaa7aa6bc0b0b9c2a2ca5bab5a1ca89a98ac1a4bab4a6aa3ba799b3a97a88a2ba5a9b2aa5a1b" ++
        "9b1ab0a69a96a4aaa4a78a87a3a9a395999592a9a291a9a1a0aaa0968986949994939993a77a09958985929967976992891919990948984957975938983966947828882818881974908980" ++
        "956965937973946827872864817855871907970836863845854826862816906960835761853844725752715751805850734743724742733641714704623632740703613631630522512521" ++
        "502520311401410300" },
    .{ .table = 16, .code = "befbfebdfbfdbcfbfcbbfbfbaafbfab9fbf9bf8a8fa7faf7a6faf68ffa5faf594f9f49f39f0a3fgcehechddfdefe9geagd9eeefedfebebeecdfdcfdbeaeeccfadfdaf7efacecafc9f7de5e" ++
        "dbd8f292f90f81f8f1d9eebcecbe8eee8e9dee7ebbe8ded8e6ede6d9ceabebaee5ed7d4eee4e8cdc8d3ed6ded6e9beb9eaade1dd4eb8ea9d7beb7ed0ce3d0ede0d5ddd5d7cdc7d4dd8bd9a" ++
        "d6cdc6d3dd5cdc5c0dd8ada8d99d4cdb6d7ac3cd5bd89c1ccc0d98d79be2c2ec1ecd3c2dcd2cd1c3bd97d88b1dcc4c6bcc3ca7b2ccc2cb5cc1c0cc4bcb4c6aca6bb3c5aca5b2bbb2b1bbb1" ++
        "c0bcb0c69c96c4aca4c78c87ba3c3ac59b2ac95c68ba1c86c77b94c49c57b67aa2a1ab0aba0b39b93b58b85a29a92b76b09a19a91b90b48b84b75b38b83b66b28a82b47b74a18a81a80b08" ++
        "b56a37a73b65b46a27a72b64b55a07917971a70a36a63a45a54a26962916961a06a60953a35a44925952851915905934943950924942933814841904940823832713731803830722612621" ++
        "602620411401310100" },
    .{ .table = 24, .code = "8ef8fe8df8fd8cf8fc8bf8fb7fa8af89f7f97f888f87f7f776f7f675f7f574f7f473f7f372f7f27f181f8f090fbeebdebedbcebecbddbbebebbcdbdcbaebeabbdbdbbccb9ebe9badbdabbc" ++
        "bcbb8ebe8b9dbd9b7ebe7bac4ffbcabbbb8dbd8c0ece0b0dae6b6eb9cac9a5eabaae5babb7dad7ae4a8cac8b4eb2ea3ea6dad6ae3a9bab9aaaae2a1eae1a5dad5a7cac7a4da8bab8ad4a9a" ++
        "aa9a6cac6a3dad3a2dad2a1da7bab7ad1a5cac5a8aaa8a99a4cac4a6bab6bd0b0ca3cac3a7aaa7a2cac2a5bab5a1ca89a98ac1a4bbc0b0ba3bbb0b0aa1a9b4a6aaa6a79a97ba0b09a909b3" ++
        "988a2ba5a9b2aa5a1bab1a699969a4a4aa7898793a9a395999592a9a29a1968986977949994939993958985929967976992919991948984957975938983966928982918947974981a08a80" ++
        "956965917a07a70873937927872846864855871836863845854826862816861906960835853844825852815905950751834843724742733714741804840723732613631703730622512521" ++
        "602620411401410400" },
    .{ .table = 32, .code = "60b60f60d60e60760550950650350a50c402401404408100" },
};
/// Cuál usa cada tabla, y cuántos bits siguen a un 15.
const book_of = [32]u8{ 0, 1, 2, 3, 0, 5, 6, 7, 8, 9, 10, 11, 12, 13, 0, 15, 16, 16, 16, 16, 16, 16, 16, 16, 24, 24, 24, 24, 24, 24, 24, 24 };
const extra_of = [32]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 6, 8, 10, 13, 4, 5, 6, 7, 8, 9, 11, 13 };

// -------------------------------------------------------------------- bandas

/// Líneas de cada banda, por frecuencia de muestreo.
const long_bands = [9][22]u8{
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 8, 8, 10, 12, 16, 20, 24, 28, 34, 42, 50, 54, 76, 158 },
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 6, 8, 10, 12, 16, 18, 22, 28, 34, 40, 46, 54, 54, 192 },
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 8, 10, 12, 16, 20, 24, 30, 38, 46, 56, 68, 84, 102, 26 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 18, 22, 26, 32, 38, 46, 54, 62, 70, 76, 36 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 12, 12, 12, 12, 12, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 76, 90, 2, 2, 2, 2, 2 },
};
const short_bands = [9][13]u8{
    .{ 4, 4, 4, 4, 6, 8, 10, 12, 14, 18, 22, 30, 56 },
    .{ 4, 4, 4, 4, 6, 6, 10, 12, 14, 16, 20, 26, 66 },
    .{ 4, 4, 4, 4, 6, 8, 12, 16, 20, 26, 34, 42, 12 },
    .{ 4, 4, 4, 6, 6, 8, 10, 14, 18, 26, 32, 42, 18 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 32, 44, 12 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 30, 40, 18 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 30, 40, 18 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 30, 40, 18 },
    .{ 8, 8, 8, 12, 16, 20, 24, 28, 36, 2, 2, 2, 26 },
};
/// Lo que se sube cada banda alta si se pide.
const raised = [22]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 3, 2, 0 };

/// Lo que dice la cabecera de un canal en medio trozo.
const Part = struct {
    bits: usize = 0,
    /// Líneas que van de dos en dos.
    pairs: usize = 0,
    gain: i32 = 0,
    compress: u32 = 0,
    /// Forma de la ventana; la 2 son tres cortas.
    shape: u2 = 0,
    mixed: bool = false,
    /// Las dos primeras bandas, con la ventana de siempre.
    calm: bool = false,
    tables: [3]u8 = @splat(0),
    lower: [3]i32 = @splat(0),
    regions: [2]usize = @splat(0),
    raise: bool = false,
    coarse: bool = false,
    other: bool = false,
    kept: u4 = 0,

    /// Bandas largas, y después cortas de tres en tres.
    fn longs(p: *const Part, full: bool) usize {
        return if (p.shape != 2) 22 else if (!p.mixed) 0 else if (full) 8 else 6;
    }
};

const lines = 576;
const most_bands = 39;

const Channel = struct {
    x: [lines]f32 = @splat(0),
    /// Hasta dónde hay algo.
    top: usize = 0,
    /// Escala de cada banda, y la posición si es la que no significa nada.
    scale: [most_bands]u8 = @splat(0),
    void_at: [most_bands]u8 = @splat(255),
    /// Lo que cada banda deja para el medio trozo siguiente.
    tail: [32][18]f32 = @splat(@splat(0)),
    /// Las últimas 16 tandas de la segunda transformada.
    ring: [16][64]f32 = @splat(@splat(0)),
    turn: usize = 0,
};

const Bands = struct {
    start: [most_bands + 1]usize = @splat(lines),
    longs: usize = 0,
    count: usize = 0,

    fn of(family: usize, part: *const Part, full: bool) Bands {
        var b: Bands = .{ .longs = part.longs(full) };
        var at: usize = 0;
        for (long_bands[family][0..b.longs]) |w| {
            b.start[b.count] = at;
            b.count += 1;
            at += w;
        }
        if (part.shape == 2) for (short_bands[family][if (b.longs > 0) 3 else 0..]) |w| for (0..3) |_| {
            b.start[b.count] = at;
            b.count += 1;
            at += w;
        };
        return b;
    }
};

// -------------------------------------------------------------------- tablas

const V8 = @Vector(8, f32);

const Tables = struct {
    codes: [books.len]Code = undefined,
    place: [33]u8 = undefined,
    /// Potencias de 4/3.
    power: [8207]f32 = undefined,
    /// Primera transformada, ya con cada ventana: por forma y línea.
    first: [3][18][36]f32 = undefined,
    brief: [6][12]f32 = undefined,
    /// Segunda: por banda, los valores del 17 al 48. Los demás se repiten.
    second: [32][32]f32 = undefined,
    window: [512]f32 = undefined,
    turn: [8][2]f32 = undefined,

    fn init(t: *Tables) void {
        inline for (books, 0..) |book, i| {
            t.codes[i].init(book);
            t.place[book.table] = i;
        }
        for (&t.power, 0..) |*p, i| p.* = std.math.pow(f32, real(f32, i), 4.0 / 3.0);
        const pi = std.math.pi;
        for (&t.first, 0..) |*shape, s| for (shape, 0..) |*row, k| for (row, 0..) |*o, i| {
            const at = real(f64, i) + 0.5;
            const j: usize = if (s == 2) 35 - i else i;
            const early = @sin(pi / 36.0 * at);
            // La 1 baja de golpe y la 3 (aquí la 2) sube de golpe: una es la otra al revés.
            const w = if (s == 0 or j < 18) early else if (j < 24) 1 else if (j < 30) @sin(pi / 12.0 * (real(f64, j) - 18 + 0.5)) else 0;
            o.* = @floatCast(w * @cos(pi / 72.0 * (2 * real(f64, i) + 19) * (2 * real(f64, k) + 1)));
        };
        for (&t.brief, 0..) |*row, k| for (row, 0..) |*o, i| {
            o.* = @floatCast(@sin(pi / 12.0 * (real(f64, i) + 0.5)) * @cos(pi / 24.0 * (2 * real(f64, i) + 7) * (2 * real(f64, k) + 1)));
        };
        for (&t.second, 0..) |*row, k| for (row, 17..) |*o, i| {
            o.* = @floatCast(@cos(pi / 64.0 * real(f64, (16 + i) * (2 * k + 1))));
        };
        for (0..257) |i| {
            const v = real(f32, half_window[i]) / 65536;
            t.window[i] = v;
            if (i > 0) t.window[512 - i] = if (i % 64 != 0) -v else v;
        }
        for (&t.turn, [8]f64{ -0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037 }) |*o, c| {
            const n = @sqrt(1 + c * c);
            o.* = .{ @floatCast(1 / n), @floatCast(c / n) };
        }
    }
};

/// La mitad de la ventana de la segunda transformada, en partes de 65536.
const half_window = [257]i32{
    0,      -1,     -1,     -1,     -1,     -1,     -1,     -2,     -2,     -2,     -2,     -3,     -3,     -4,     -4,     -5,
    -5,     -6,     -7,     -7,     -8,     -9,     -10,    -11,    -13,    -14,    -16,    -17,    -19,    -21,    -24,    -26,
    -29,    -31,    -35,    -38,    -41,    -45,    -49,    -53,    -58,    -63,    -68,    -73,    -79,    -85,    -91,    -97,
    -104,   -111,   -117,   -125,   -132,   -139,   -147,   -154,   -161,   -169,   -176,   -183,   -190,   -196,   -202,   -208,
    213,    218,    222,    225,    227,    228,    228,    227,    224,    221,    215,    208,    200,    189,    177,    163,
    146,    127,    106,    83,     57,     29,     -2,     -36,    -72,    -111,   -153,   -197,   -244,   -294,   -347,   -401,
    -459,   -519,   -581,   -645,   -711,   -779,   -848,   -919,   -991,   -1064,  -1137,  -1210,  -1283,  -1356,  -1428,  -1498,
    -1567,  -1634,  -1698,  -1759,  -1817,  -1870,  -1919,  -1962,  -2001,  -2032,  -2057,  -2075,  -2085,  -2087,  -2080,  -2063,
    2037,   2000,   1952,   1893,   1822,   1739,   1644,   1535,   1414,   1280,   1131,   970,    794,    605,    402,    185,
    -45,    -288,   -545,   -814,   -1095,  -1388,  -1692,  -2006,  -2330,  -2663,  -3004,  -3351,  -3705,  -4063,  -4425,  -4788,
    -5153,  -5517,  -5879,  -6237,  -6589,  -6935,  -7271,  -7597,  -7910,  -8209,  -8491,  -8755,  -8998,  -9219,  -9416,  -9585,
    -9727,  -9838,  -9916,  -9959,  -9966,  -9935,  -9863,  -9750,  -9592,  -9389,  -9139,  -8840,  -8492,  -8092,  -7640,  -7134,
    6574,   5959,   5288,   4561,   3776,   2935,   2037,   1082,   70,     -998,   -2122,  -3300,  -4533,  -5818,  -7154,  -8540,
    -9975,  -11455, -12980, -14548, -16155, -17799, -19478, -21189, -22929, -24694, -26482, -28289, -30112, -31947, -33791, -35640,
    -37489, -39336, -41176, -43006, -44821, -46617, -48390, -50137, -51853, -53534, -55178, -56778, -58333, -59838, -61289, -62684,
    -64019, -65290, -66494, -67629, -68692, -69679, -70590, -71420, -72169, -72835, -73415, -73908, -74313, -74630, -74856, -74992,
    75038,
};
/// Dos elevado a cuartos.
fn quarter(x: i32) f32 {
    return @floatCast(std.math.exp2(@as(f64, @floatFromInt(x)) / 4));
}

// ------------------------------------------------------------------ descifrar

fn readPart(b: *Bits, full: bool) Part {
    var p: Part = .{};
    p.bits = b.take(12);
    p.pairs = @min(b.take(9), lines / 2);
    p.gain = @as(i32, @intCast(b.take(8))) - 210;
    p.compress = b.take(if (full) 4 else 9);
    if (b.take(1) != 0) {
        p.shape = @intCast(b.take(2));
        p.calm = b.take(1) != 0;
        p.mixed = p.calm and p.shape == 2;
        for (p.tables[0..2]) |*t| t.* = @intCast(b.take(5));
        for (&p.lower) |*l| l.* = @intCast(b.take(3));
        // Una sola frontera, a las ocho bandas largas o a las tres cortas.
        p.regions = .{ if (p.shape == 2 and !p.mixed) 9 else if (p.shape == 2 and !full) 6 else 8, most_bands };
    } else {
        for (&p.tables) |*t| t.* = @intCast(b.take(5));
        p.regions[0] = b.take(4) + 1;
        p.regions[1] = p.regions[0] + b.take(3) + 1;
    }
    if (full) p.raise = b.take(1) != 0;
    p.coarse = b.take(1) != 0;
    p.other = b.take(1) != 0;
    return p;
}

/// Las escalas de MPEG 1.
fn readScales(b: *Bits, p: *const Part, c: *Channel) void {
    const one = [16]u5{ 0, 0, 0, 0, 3, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4 };
    const two = [16]u5{ 0, 1, 2, 3, 0, 1, 2, 3, 1, 2, 3, 1, 2, 3, 2, 3 };
    const sizes = [2]u5{ one[p.compress], two[p.compress] };
    if (p.shape == 2) {
        const half: usize = if (p.mixed) 17 else 18;
        for (c.scale[0 .. half + 18], 0..) |*s, i| s.* = @intCast(b.take(sizes[@intFromBool(i >= half)]));
        @memset(c.scale[half + 18 ..], 0);
    } else {
        const ends = [5]usize{ 0, 6, 11, 16, 21 };
        for (0..4) |g| {
            // Las que son como las del medio trozo anterior no se repiten.
            if (p.kept >> @intCast(3 - g) & 1 != 0) continue;
            for (c.scale[ends[g]..ends[g + 1]]) |*s| s.* = @intCast(b.take(sizes[g / 2]));
        }
        @memset(c.scale[21..], 0);
    }
    @memset(&c.void_at, 7);
}

/// Las de MPEG 2. `leaning` es el canal que dice hacia qué lado va cada banda. Devuelve si
/// hay que subir las altas.
fn readFewScales(b: *Bits, p: *const Part, c: *Channel, leaning: bool) bool {
    const kind: usize = if (p.shape != 2) 0 else if (p.mixed) 2 else 1;
    var x = p.compress;
    var sizes: [4]u32 = undefined;
    var counts: [4]u8 = undefined;
    var raise = false;
    if (leaning) {
        x >>= 1;
        if (x < 180) {
            sizes = .{ x / 36, x % 36 / 6, x % 6, 0 };
            counts = ([3][4]u8{ .{ 7, 7, 7, 0 }, .{ 12, 12, 12, 0 }, .{ 6, 15, 12, 0 } })[kind];
        } else if (x < 244) {
            x -= 180;
            sizes = .{ x >> 4 & 3, x >> 2 & 3, x & 3, 0 };
            counts = ([3][4]u8{ .{ 6, 6, 6, 3 }, .{ 12, 9, 9, 6 }, .{ 6, 12, 9, 6 } })[kind];
        } else {
            x -= 244;
            sizes = .{ x / 3, x % 3, 0, 0 };
            counts = ([3][4]u8{ .{ 8, 8, 5, 0 }, .{ 15, 12, 9, 0 }, .{ 6, 18, 9, 0 } })[kind];
        }
    } else if (x < 400) {
        sizes = .{ (x >> 4) / 5, (x >> 4) % 5, x >> 2 & 3, x & 3 };
        counts = ([3][4]u8{ .{ 6, 5, 5, 5 }, .{ 9, 9, 9, 9 }, .{ 6, 9, 9, 9 } })[kind];
    } else if (x < 500) {
        x -= 400;
        sizes = .{ (x >> 2) / 5, (x >> 2) % 5, x & 3, 0 };
        counts = ([3][4]u8{ .{ 6, 5, 7, 3 }, .{ 9, 9, 12, 6 }, .{ 6, 9, 12, 6 } })[kind];
    } else {
        x -= 500;
        sizes = .{ x / 3, x % 3, 0, 0 };
        counts = ([3][4]u8{ .{ 11, 10, 0, 0 }, .{ 18, 18, 0, 0 }, .{ 15, 18, 0, 0 } })[kind];
        raise = true;
    }
    @memset(&c.scale, 0);
    @memset(&c.void_at, 255);
    var i: usize = 0;
    for (sizes, counts) |size, count| for (0..count) |_| {
        c.scale[i] = @intCast(b.take(@intCast(size)));
        // Con todos los bits a uno no dice ningún lado.
        if (leaning and size > 0) c.void_at[i] = (@as(u8, 1) << @intCast(size)) - 1;
        i += 1;
    };
    return raise;
}

/// Las líneas de un canal, ya con su escala.
fn readLines(t: *const Tables, b: *Bits, p: *const Part, bands: *const Bands, raise: bool, softer: bool, c: *Channel) void {
    // Lo que multiplica a cada banda.
    var gains: [most_bands]f32 = undefined;
    const step: i32 = if (p.coarse) 4 else 2;
    for (gains[0..bands.count], 0..) |*g, i| {
        var down: i32 = c.scale[i];
        if (raise and i < bands.longs and bands.longs == 22) down += raised[i];
        const low = if (i >= bands.longs) p.lower[(i - bands.longs) % 3] * 8 else 0;
        g.* = quarter(p.gain - low - down * step - if (softer) @as(i32, 2) else 0);
    }
    var i: usize = 0;
    var band: usize = 0;
    const pairs = p.pairs * 2;
    const ends = [3]usize{ @min(pairs, bands.start[@min(p.regions[0], bands.count)]), @min(pairs, bands.start[@min(p.regions[1], bands.count)]), pairs };
    for (ends, p.tables) |end, table| {
        const book = book_of[table];
        if (book == 0) {
            while (i < end) : (i += 1) c.x[i] = 0;
            continue;
        }
        const code = &t.codes[t.place[book]];
        const extra = extra_of[table];
        while (i < end and b.at < b.end) : (i += 2) {
            const two = code.read(b);
            for ([2]u8{ two >> 4, two & 15 }, i..) |v, k| {
                while (band + 1 < bands.count and bands.start[band + 1] <= k) band += 1;
                var size: usize = v;
                if (v == 15 and extra > 0) size += b.take(extra);
                if (size == 0) {
                    c.x[k] = 0;
                } else {
                    const own = t.power[size] * gains[band];
                    c.x[k] = if (b.take(1) != 0) -own else own;
                }
            }
        }
    }
    // Después, de cuatro en cuatro, solo ceros y unos.
    const four = &t.codes[t.place[32]];
    while (i + 4 <= lines and b.at < b.end) {
        const v = if (p.other) ~b.take(4) & 15 else four.read(b);
        // Si se acaban los bits a medias, no era de verdad.
        var own: [4]f32 = undefined;
        for (&own, 0..) |*o, k| {
            const at = i + k;
            while (band + 1 < bands.count and bands.start[band + 1] <= at) band += 1;
            o.* = if (v >> @intCast(3 - k) & 1 == 0) 0 else if (b.take(1) != 0) -gains[band] else gains[band];
        }
        c.x[i..][0..4].* = own;
        i += 4;
    }
    @memset(c.x[i..], 0);
    while (i > 0 and c.x[i - 1] == 0) i -= 1;
    c.top = i;
}

/// Vuelve a separar los dos canales de cada banda.
fn separate(h: Head, two: *[2]Channel, bands: *const Bands, compress: u32) void {
    const top = @max(two[0].top, two[1].top);
    const middle = h.joint & 2 != 0;
    if (h.joint & 1 == 0) {
        if (middle) apart(two, 0, top);
    } else {
        // Donde el segundo canal ya no tiene nada, sus escalas dicen hacia qué lado va.
        const right = &two[1];
        var last = [3]isize{ -1, -1, -1 };
        for (0..bands.count) |i| {
            const used = for (right.x[bands.start[i]..bands.start[i + 1]]) |x| {
                if (x != 0) break true;
            } else false;
            if (used) last[if (i < bands.longs) 0 else (i - bands.longs) % 3] = @intCast(i);
        }
        const step: usize = if (bands.count == 22) 1 else 3;
        if (bands.longs > 0) last = @splat(@max(last[0], last[1], last[2]));
        // La última banda no trae escala: va como la anterior.
        for (bands.count - step..bands.count, last[0..step]) |i, own| {
            const lost = own >= @as(isize, @intCast(i - step));
            right.scale[i] = if (!lost) right.scale[i - step] else if (h.full) 3 else 0;
            right.void_at[i] = if (!lost) right.void_at[i - step] else 255;
        }
        for (0..bands.count) |i| {
            const from = bands.start[i];
            const to = bands.start[i + 1];
            const where = right.scale[i];
            if (@as(isize, @intCast(i)) <= last[if (i < bands.longs) 0 else (i - bands.longs) % 3] or where == right.void_at[i] or h.full and where > 6) {
                if (middle) apart(two, from, to);
                continue;
            }
            var share = [2]f32{ 1, 1 };
            if (h.full) {
                const s = @sin(real(f32, where) * std.math.pi / 12.0);
                const c = @cos(real(f32, where) * std.math.pi / 12.0);
                share = .{ s / (s + c), c / (s + c) };
            } else if (where > 0) {
                share[1 - where % 2] = quarter(-@as(i32, (where + 1) / 2) * if (compress & 1 != 0) @as(i32, 2) else 1);
            }
            for (two[0].x[from..to], right.x[from..to]) |*l, *r| {
                r.* = l.* * share[1];
                l.* *= share[0];
            }
        }
    }
    two[0].top = top;
    two[1].top = top;
}

fn apart(two: *[2]Channel, from: usize, to: usize) void {
    for (two[0].x[from..to], two[1].x[from..to]) |*l, *r| {
        const m = l.*;
        l.* = (m + r.*) * std.math.sqrt1_2;
        r.* = (m - r.*) * std.math.sqrt1_2;
    }
}

// -------------------------------------------------------------- transformadas

/// De líneas a muestras. `out` son 18 tandas de 32.
fn wave(t: *const Tables, c: *Channel, p: *const Part, bands: *const Bands, out: *[18 * 32]f32) void {
    @setRuntimeSafety(false);
    // Las cortas vienen seguidas, y hacen falta las tres a la vez.
    if (p.shape == 2) {
        const old = c.x;
        var i = bands.longs;
        while (i < bands.count) : (i += 3) {
            const from = bands.start[i];
            const wide = bands.start[i + 1] - from;
            for (0..wide) |k| for (0..3) |w| {
                c.x[from + k * 3 + w] = old[from + w * wide + k];
            };
        }
        c.top = if (c.top > 0) @min(lines, c.top + 2 * 66) else 0;
    }
    var used = @min(32, (c.top + 17) / 18);
    // Cada banda se ha llevado algo de su vecina.
    const edges = if (p.shape != 2) @min(used, 31) else if (p.mixed) @as(usize, 1) else 0;
    for (0..edges) |e| for (t.turn, 0..) |turn, k| {
        const low = &c.x[e * 18 + 17 - k];
        const high = &c.x[e * 18 + 18 + k];
        const u = low.*;
        const v = high.*;
        low.* = u * turn[0] - v * turn[1];
        high.* = v * turn[0] + u * turn[1];
    };
    if (edges > 0) used = @max(used, @min(edges + 1, 32));

    var bandsOut: [18][32]f32 = undefined;
    for (0..32) |sb| {
        const tail = &c.tail[sb];
        var room: [40]f32 align(32) = @splat(0);
        if (sb < used) {
            const x = c.x[sb * 18 ..][0..18];
            if (p.shape == 2 and !(p.mixed and sb < 2)) {
                for (0..3) |w| for (0..6) |k| {
                    const own = x[k * 3 + w];
                    for (room[6 + w * 6 ..][0..12], t.brief[k]) |*o, m| o.* += own * m;
                };
            } else {
                const table = &t.first[if (p.shape == 2 or p.calm and sb < 2) 0 else if (p.shape == 3) 2 else p.shape];
                for (x, table) |own, *row| {
                    if (own == 0) continue;
                    const all: V8 = @splat(own);
                    inline for (0..4) |g| {
                        room[g * 8 ..][0..8].* = @as(V8, room[g * 8 ..][0..8].*) + all * @as(V8, row[g * 8 ..][0..8].*);
                    }
                    for (room[32..36], row[32..36]) |*o, m| o.* += own * m;
                }
            }
        }
        for (0..18) |i| {
            const own = room[i] + tail[i];
            // En las bandas impares la frecuencia va al revés.
            bandsOut[i][sb] = if (sb & i & 1 != 0) -own else own;
            tail[i] = room[18 + i];
        }
        if (sb >= used) @memset(tail, 0);
    }
    for (&bandsOut, 0..) |*s, i| synth(t, c, s, out[i * 32 ..][0..32]);
}

/// Una muestra de cada banda da 32 seguidas.
fn synth(t: *const Tables, c: *Channel, s: *const [32]f32, out: *[32]f32) void {
    @setRuntimeSafety(false);
    var sum: [4]V8 = @splat(@splat(0));
    for (s, &t.second) |own, *row| {
        if (own == 0) continue;
        const all: V8 = @splat(own);
        for (&sum, 0..) |*o, g| o.* += all * @as(V8, row[g * 8 ..][0..8].*);
    }
    const half: [32]f32 = @bitCast(sum);
    c.turn = (c.turn + 15) & 15;
    const v = &c.ring[c.turn];
    v[16] = 0;
    for (half, 17..) |x, i| {
        v[i] = x;
        if (i <= 32) v[32 - i] = -x;
        if (i > 48) unreachable;
        if (i > 32 and i < 48) v[96 - i] = x;
    }
    var total: [4]V8 = @splat(@splat(0));
    for (0..8) |i| {
        const near = &c.ring[(c.turn + 2 * i) & 15];
        const far = &c.ring[(c.turn + 2 * i + 1) & 15];
        for (&total, 0..) |*o, g| {
            o.* += @as(V8, near[g * 8 ..][0..8].*) * @as(V8, t.window[i * 64 + g * 8 ..][0..8].*);
            o.* += @as(V8, far[32 + g * 8 ..][0..8].*) * @as(V8, t.window[i * 64 + 32 + g * 8 ..][0..8].*);
        }
    }
    out.* = @bitCast(total);
}

// --------------------------------------------------------------------- todo

/// Lee el sonido entero, hasta `most` muestras por canal. Vacío si no hay nada que leer.
pub fn read(data: []const u8, most: usize) Clip {
    var clip: Clip = .{};
    var at = seek(data, tags(data)) orelse return clip;
    const first = Head.read(data[at..]).?;
    clip.channels = first.channels;
    clip.rate = first.rate;
    const t = memory.create(Tables);
    defer a.destroy(t);
    t.init();
    const two = memory.create([2]Channel);
    defer a.destroy(two);
    two.* = .{ .{}, .{} };
    // Lo que queda de los trozos anteriores.
    var bank: std.ArrayListUnmanaged(u8) = .empty;
    defer bank.deinit(a);
    var skip: usize = 0;
    var keep: ?usize = null;
    var frames: usize = 0;

    while (at + 4 <= data.len) {
        const h = Head.read(data[at..]) orelse {
            at = seek(data, at + 1) orelse break;
            continue;
        };
        if (!h.alike(first)) {
            at = seek(data, at + 1) orelse break;
            continue;
        }
        // Al último puede faltarle un trozo.
        const own = data[at..][0..@min(h.size, data.len - at)];
        at += own.len;
        const side = 4 + if (h.checked) @as(usize, 2) else 0;
        const from = side + h.sideSize();
        if (from > own.len) continue;
        if (frames == 0) {
            frames = 1;
            if (gaps(own, 4 + h.sideSize(), if (h.full) 1152 else 576, &skip, &keep)) continue;
        }
        const granules: usize = if (h.full) 2 else 1;
        var parts: [2][2]Part = undefined;
        var room: [40]u8 = @splat(0);
        @memcpy(room[0..h.sideSize()], own[side..from]);
        var b: Bits = .{ .data = &room, .at = 0, .end = h.sideSize() * 8 };
        const back = b.take(if (h.full) 9 else 8);
        b.skip(if (h.full) (if (h.channels == 2) 3 else 5) else h.channels);
        var kept: [2]u4 = @splat(0);
        if (h.full) for (kept[0..h.channels]) |*k| {
            k.* = @intCast(b.take(4));
        };
        for (parts[0..granules]) |*g| for (g[0..h.channels]) |*p| {
            p.* = readPart(&b, h.full);
        };
        for (parts[1][0..h.channels], kept[0..h.channels]) |*p, k| if (h.full) {
            p.kept = k;
        };

        // Lo de atrás que hace falta, y lo de este.
        const known = back <= bank.items.len;
        const start = if (known) bank.items.len - back else 0;
        std.mem.copyForwards(u8, bank.items[0 .. bank.items.len - start], bank.items[start..]);
        bank.shrinkRetainingCapacity(bank.items.len - start);
        must(bank.appendSlice(a, own[from..]));
        const size = bank.items.len;
        must(bank.appendNTimes(a, 0, 8));
        defer bank.shrinkRetainingCapacity(size);
        var bit: usize = 0;
        for (parts[0..granules], 0..) |*g, n| {
            var bands: [2]Bands = undefined;
            for (g[0..h.channels], two[0..h.channels], bands[0..h.channels], 0..) |*p, *c, *own_bands, i| {
                own_bands.* = .of(h.family, p, h.full);
                const end = bit + p.bits;
                if (!known or end > size * 8) {
                    // Falta un trozo: silencio.
                    @memset(&c.x, 0);
                    c.top = 0;
                    bit = @min(end, size * 8);
                    continue;
                }
                var own_bits: Bits = .{ .data = bank.items, .at = bit, .end = end };
                var raise = p.raise;
                if (h.full) {
                    if (n == 0) p.kept = 0;
                    if (p.shape == 2) p.kept = 0;
                    readScales(&own_bits, p, c);
                } else raise = readFewScales(&own_bits, p, c, i == 1 and h.joint & 1 != 0);
                readLines(t, &own_bits, p, own_bands, raise, false, c);
                bit = end;
            }
            if (h.channels == 2 and h.joint != 0) separate(h, two, &bands[1], g[1].compress);
            var waves: [2][18 * 32]f32 = undefined;
            for (g[0..h.channels], two[0..h.channels], bands[0..h.channels], waves[0..h.channels]) |*p, *c, *own_bands, *w| wave(t, c, p, own_bands, w);
            must(clip.samples.ensureUnusedCapacity(a, 576 * clip.channels));
            for (0..576) |i| for (0..clip.channels) |c| {
                const x = if (h.channels == clip.channels) waves[c][i] else if (h.channels == 1) waves[0][i] else (waves[0][i] + waves[1][i]) * 0.5;
                clip.samples.appendAssumeCapacity(@intFromFloat(@round(std.math.clamp(x * 32768, -32768, 32767))));
            };
        }
        if (clip.samples.items.len / clip.channels > most +| skip) break;
    }
    trim(&clip, skip, keep);
    return clip;
}

/// Si el primer trozo solo lleva apuntes, y lo que dicen que sobra al principio y al final.
fn gaps(own: []const u8, at: usize, per: usize, skip: *usize, keep: *?usize) bool {
    if (own.len < at + 8) return false;
    const p = own[at..];
    if (!std.mem.eql(u8, p[0..4], "Xing") and !std.mem.eql(u8, p[0..4], "Info")) return false;
    const flags = p[7];
    var i: usize = 8;
    var count: usize = 0;
    if (flags & 1 != 0 and p.len >= 12) count = std.mem.readInt(u32, p[8..12], .big);
    for ([4]usize{ 4, 4, 100, 4 }, 0..) |size, k| if (flags >> @intCast(k) & 1 != 0) {
        i += size;
    };
    if (p.len >= i + 24 and (std.mem.eql(u8, p[i..][0..4], "LAME") or std.mem.eql(u8, p[i..][0..3], "Lav"))) {
        const both = std.mem.readInt(u24, p[i + 21 ..][0..3], .big);
        // Lo que tarda en salir la primera muestra, más lo que añadió quien lo hizo.
        skip.* = (both >> 12) + 529;
        const over = (both >> 12) + (both & 4095);
        if (count * per > over) keep.* = count * per - over;
    }
    return true;
}

fn trim(clip: *Clip, skip: usize, keep: ?usize) void {
    const list = &clip.samples;
    const n: usize = @max(clip.channels, 1);
    const from = @min(skip * n, list.items.len);
    const size = @min(list.items.len - from, (keep orelse list.items.len) *| n);
    std.mem.copyForwards(i16, list.items[0..size], list.items[from..][0..size]);
    list.shrinkRetainingCapacity(size);
}

// ------------------------------------------------------------------- pruebas

test "los códigos son completos y no repiten nada" {
    inline for (books) |book| {
        var code: Code = undefined;
        code.init(book);
        var sum: u64 = 0;
        var seen: [256]bool = @splat(false);
        for (code.sizes[0..code.count], code.values[0..code.count]) |size, value| {
            sum += @as(u64, 1) << @intCast(32 - size);
            try std.testing.expect(!seen[value]);
            seen[value] = true;
        }
        try std.testing.expectEqual(1 << 32, sum);
    }
    for (long_bands, short_bands) |l, s| {
        var sum: usize = 0;
        for (l) |w| sum += w;
        for (s) |w| sum += w * 3;
        try std.testing.expectEqual(2 * lines, sum);
    }
}

test "un tono se oye como es" {
    // 500 Hz durante 0,35 segundos, a 8000 muestras por segundo.
    const hex = "ffe338c4000000000000000000496e666f0000000f00000007000002d000666666666666666666666666666680808080808080808080808080809999999999999999999999999999b3b3b3" ++
        "b3b3b3b3b3b3b3b3b3b3b3b3cccccccccccccccccccccccccccce6e6e6e6e6e6e6e6e6e6e6e6e6e6ffffffffffffffffffffffffffff000000004c61766336332e32340000000000000000" ++
        "0000000002f29000000000000002d09c46ff9e0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000ffe318c4000d3002f6" ++
        "59410002924845ffffc007c1f07df280806307c1f7c4197041db960fbf1002129ca07f838731003fac1c398801fd604399007f810e70ff47bd3226881133feffe318c4060e68f6a80194a0" ++
        "004546549a1ceff109863432280e4fc227f844f805b506f08a049a20c458195be0cadf312e97522f17913bfca8882a0a888f7fe0aaffffff52d8c4a8ffe318c4070da0c25001d600002e60" ++
        "c6c1eb8180000e0606026818981be0637b7d81e243b2066f88a818660220080000c1081a0b4a206196488991167affffabfffe11e37c196b27ffe318c40b06e2d61000b80ee8fffabffa87" ++
        "7ffffffff7ffff5ffff9519affffff98206632e4f09e00c010060d5a0601423818c924a062bfe081d78246060c870018b20ac060c013ffe318c42a0e58c64c0156100000400b030220041b" ++
        "bc63876140aa6ef500814b201030140a06037f9a17cc0bdfe3322971718809c22341058439299011dc17020c87c2a1f859d1c8ffe318c42b17b1aec6599398003a4e9f34ffff2003acc871" ++
        "12041ca658fffff44d4dcb870eb9f40ffff5900184036046fffca8700622018104afffff9415480c5906845c920a3fffffe318c4070ce8b6b9b9c21802ca57294b4318daa97318059e52a0" ++
        "633ba0440d2c157a044b0d89415503430f67947a0aff835fe25ffff897fcb24c414d45342e30aaaaaaaaaaaaaa";
    var data: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&data, hex);
    var clip = read(&data, 1 << 20);
    defer clip.samples.deinit(a);
    const s = clip.samples.items;
    try std.testing.expect(clip.rate == 8000 and clip.channels == 1 and s.len > 2700 and s.len < 3500);
    // Cada 16 muestras se repite, y 8 después está al revés.
    var up: f64 = 0;
    var across: f64 = 0;
    var all: f64 = 0;
    for (s[400..2000], s[408..2008], s[404..2004]) |x, y, z| {
        up += @as(f64, @floatFromInt(x)) * @as(f64, @floatFromInt(y));
        across += @as(f64, @floatFromInt(x)) * @as(f64, @floatFromInt(z));
        all += @as(f64, @floatFromInt(x)) * @as(f64, @floatFromInt(x));
    }
    try std.testing.expect(up < -0.99 * all and @abs(across) < 0.02 * all);
    // Con tan pocos bits se pierde algo de fuerza.
    try std.testing.expectApproxEqRel(8192 * std.math.sqrt1_2, @sqrt(all / 1600), 0.1);
    // A medias, o sin principio, se oye lo que queda.
    for ([_][2]usize{ .{ 0, 200 }, .{ 100, data.len }, .{ 0, 3 } }) |cut| {
        var less = read(data[cut[0]..cut[1]], 1 << 20);
        defer less.samples.deinit(a);
        try std.testing.expect(less.samples.items.len < s.len + 2400);
    }
    // Ni dañado hace daño.
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..2000) |_| {
        var bad = data;
        for (0..1 + r.uintLessThan(usize, 6)) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        var other = read(&bad, 1 << 20);
        other.samples.deinit(a);
    }
}

test "datos al azar no hacen daño" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    var data: [6000]u8 = undefined;
    for (0..60) |_| {
        r.bytes(&data);
        // Cabeceras de verdad cada cierto trecho, de cualquier clase.
        const kind = [2]u8{ ([3]u8{ 0xFB, 0xF3, 0xE3 })[r.uintLessThan(usize, 3)], 0x50 | r.uintLessThan(u8, 3) << 2 };
        var at: usize = 0;
        while (at + 4 < data.len) {
            data[at..][0..4].* = .{ 0xFF, kind[0], kind[1], r.int(u8) };
            at += Head.read(data[at..]).?.size;
        }
        var clip = read(&data, 1 << 20);
        defer clip.samples.deinit(a);
        try std.testing.expect(clip.samples.items.len > 0);
    }
}
