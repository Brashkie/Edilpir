//! Escribir un `.mp4` entero: las imágenes y el sonido, y las tablas que dicen dónde está
//! cada cosa y cuándo toca.
//!
//! Lo que ocupa mucho va saliendo según se hace. Las tablas van al final, cuando ya se sabe
//! todo, y entonces se corrige el comienzo, que dice cuánto ocupa lo de en medio.

const std = @import("std");
const memory = @import("memory.zig");
const print264 = @import("print264.zig");
const printaac = @import("printaac.zig");
const a = memory.a;
const must = memory.must;
const List = std.ArrayListUnmanaged;

/// Partes de segundo por imagen, para que cualquier reproductor las cuente bien.
const part = 1000;

/// Las cajas de las que está hecho el archivo, unas dentro de otras.
const Boxes = struct {
    out: *List(u8),

    fn open(b: Boxes, name: *const [4]u8) usize {
        b.word(0);
        must(b.out.appendSlice(a, name));
        return b.out.items.len - 8;
    }

    /// Una que además lleva versión y señas.
    fn full(b: Boxes, name: *const [4]u8, flags: u32) usize {
        const at = b.open(name);
        b.word(flags);
        return at;
    }

    fn close(b: Boxes, at: usize) void {
        std.mem.writeInt(u32, b.out.items[at..][0..4], @intCast(b.out.items.len - at), .big);
    }

    fn word(b: Boxes, v: u32) void {
        b.half(v >> 16);
        b.half(v & 0xFFFF);
    }

    fn half(b: Boxes, v: usize) void {
        must(b.out.appendSlice(a, &.{ @truncate(v >> 8), @truncate(v) }));
    }

    fn words(b: Boxes, all: []const u32) void {
        for (all) |v| b.word(v);
    }

    fn text(b: Boxes, t: []const u8) void {
        must(b.out.appendSlice(a, t));
    }

    fn zeros(b: Boxes, n: usize) void {
        must(b.out.appendNTimes(a, 0, n));
    }
};

const Track = struct {
    sizes: List(u32) = .empty,
    /// Dónde empieza cada montón y cuántos trozos lleva.
    chunks: List(u64) = .empty,
    many: List(u32) = .empty,

    fn deinit(t: *Track) void {
        t.sizes.deinit(a);
        t.chunks.deinit(a);
        t.many.deinit(a);
    }
};

const brand = "\x00\x00\x00\x20ftypisom\x00\x00\x02\x00isomiso2avc1mp41";
/// Tras la marca va lo de en medio, con su largo en 64 bits.
const start = brand.len + 16;

pub const Pack = struct {
    image: *print264.Print,
    voice: ?*printaac.Voice,
    pictures: Track = .{},
    sounds: Track = .{},
    /// Las imágenes por las que se puede empezar, contando desde uno.
    keys: List(u32) = .empty,
    size: u64 = 0,
    out: List(u8) = .empty,
    /// El comienzo, ya corregido.
    first: [start]u8 = undefined,

    /// `sound` tiene que durar lo que dure esto.
    pub fn open(width: usize, height: usize, fps: u32, level: usize, sound: []const [2]i16) *Pack {
        const p = memory.create(Pack);
        p.* = .{
            .image = print264.Print.open(width, height, fps, level),
            .voice = if (sound.len > 0) printaac.Voice.open(sound) else null,
        };
        return p;
    }

    pub fn close(p: *Pack) void {
        p.image.close();
        if (p.voice) |v| v.close();
        p.pictures.deinit();
        p.sounds.deinit();
        p.keys.deinit(a);
        p.out.deinit(a);
        a.destroy(p);
    }

    /// Muestras de sonido que caben en `count` imágenes, sin pasar de las que hay.
    fn heard(p: *const Pack, count: usize) usize {
        const v = p.voice orelse return 0;
        return @min(v.sound.len, count * printaac.rate / p.image.fps);
    }

    fn begin(p: *Pack) void {
        p.out.clearRetainingCapacity();
        if (p.size > 0) return;
        must(p.out.appendNTimes(a, 0, start));
        p.size = start;
    }

    fn put(p: *Pack, t: *Track, data: []const u8) void {
        must(t.sizes.append(a, @intCast(data.len)));
        must(p.out.appendSlice(a, data));
        p.size += data.len;
    }

    /// El sonido que falta hasta el trozo `to`.
    fn speak(p: *Pack, to: usize) void {
        const v = p.voice orelse return;
        if (v.n >= to) return;
        must(p.sounds.chunks.append(a, p.size));
        must(p.sounds.many.append(a, @intCast(to - v.n)));
        while (v.n < to) p.put(&p.sounds, v.next());
    }

    /// Lo que hay que escribir a continuación por una imagen más, con su sonido.
    pub fn add(p: *Pack, pixels: []const u32) print264.Failure![]const u8 {
        p.begin();
        const s = try p.image.add(pixels);
        must(p.pictures.chunks.append(a, p.size));
        must(p.pictures.many.append(a, 1));
        p.put(&p.pictures, s.data);
        const count = p.pictures.sizes.items.len;
        if (s.key) must(p.keys.append(a, @intCast(count)));
        // Un poco por delante de la imagen, que es como lo piden los reproductores.
        p.speak(p.heard(count) / printaac.block);
        return p.out.items;
    }

    /// Lo último que hay que escribir. Después, `first` va encima del principio.
    pub fn end(p: *Pack) []const u8 {
        p.begin();
        const count = p.pictures.sizes.items.len;
        const samples = p.heard(count);
        p.speak(printaac.Voice.count(samples));
        p.first = brand.* ++ "\x00\x00\x00\x01mdat".* ++ std.mem.toBytes(std.mem.nativeToBig(u64, p.size - brand.len));

        const b: Boxes = .{ .out = &p.out };
        const scale = p.image.fps * part;
        const long: u32 = @intCast(count * part);
        const all = b.open("moov");
        var at = b.full("mvhd", 0);
        b.words(&.{ 0, 0, scale, long, 0x10000, 0x1000000, 0, 0 });
        b.words(&straight);
        b.zeros(24);
        b.word(if (samples > 0) 3 else 2);
        b.close(at);
        p.describe(b, false, scale, long, long);
        if (samples > 0) {
            // Lo que dura de verdad, en las partes del conjunto.
            const own = std.math.divCeil(u64, @as(u64, samples) * scale, printaac.rate) catch unreachable;
            p.describe(b, true, printaac.rate, @intCast(p.sounds.sizes.items.len * printaac.block), @min(long, @as(u32, @intCast(own))));
        }
        at = b.open("udta");
        b.close(at);
        b.close(all);
        return p.out.items;
    }

    const straight = [9]u32{ 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000 };

    fn describe(p: *Pack, b: Boxes, sound: bool, scale: u32, long: u32, shown: u32) void {
        const t = if (sound) &p.sounds else &p.pictures;
        const w: u32 = @intCast(p.image.width);
        const h: u32 = @intCast(p.image.height);
        const track = b.open("trak");
        var at = b.full("tkhd", 3);
        b.words(&.{ 0, 0, if (sound) 2 else 1, 0, shown, 0, 0, 0, if (sound) 0x1000000 else 0 });
        b.words(&straight);
        b.words(if (sound) &.{ 0, 0 } else &.{ w << 16, h << 16 });
        b.close(at);
        // El primer trozo de sonido solo prepara al segundo: no se oye.
        const cuts = b.open("edts");
        at = b.full("elst", 0);
        b.words(&.{ 1, shown, if (sound) printaac.block else 0, 0x10000 });
        b.close(at);
        b.close(cuts);

        const media = b.open("mdia");
        at = b.full("mdhd", 0);
        b.words(&.{ 0, 0, scale, long, 0x55C40000 });
        b.close(at);
        at = b.full("hdlr", 0);
        b.word(0);
        b.text(if (sound) "soun" else "vide");
        b.zeros(12);
        b.text(if (sound) "Sonido\x00" else "Imagen\x00");
        b.close(at);
        const inside = b.open("minf");
        at = b.full(if (sound) "smhd" else "vmhd", if (sound) 0 else 1);
        b.zeros(if (sound) 4 else 8);
        b.close(at);
        const where = b.open("dinf");
        at = b.full("dref", 0);
        b.word(1);
        b.close(b.full("url ", 1));
        b.close(at);
        b.close(where);
        const table = b.open("stbl");
        at = b.full("stsd", 0);
        b.word(1);
        if (sound) hearing(b, t) else p.looks(b);
        b.close(at);
        at = b.full("stts", 0);
        b.words(&.{ 1, @intCast(t.sizes.items.len), if (sound) printaac.block else part });
        b.close(at);
        if (!sound) {
            at = b.full("stss", 0);
            b.word(@intCast(p.keys.items.len));
            b.words(p.keys.items);
            b.close(at);
        }
        at = b.full("stsc", 0);
        const rows = b.out.items.len;
        b.word(0);
        var n: u32 = 0;
        for (t.many.items, 0..) |many, i| {
            if (i > 0 and t.many.items[i - 1] == many) continue;
            b.words(&.{ @intCast(i + 1), many, 1 });
            n += 1;
        }
        std.mem.writeInt(u32, b.out.items[rows..][0..4], n, .big);
        b.close(at);
        at = b.full("stsz", 0);
        b.words(&.{ 0, @intCast(t.sizes.items.len) });
        b.words(t.sizes.items);
        b.close(at);
        const wide = p.size > std.math.maxInt(u32);
        at = b.full(if (wide) "co64" else "stco", 0);
        b.word(@intCast(t.chunks.items.len));
        for (t.chunks.items) |c| {
            if (wide) b.word(@intCast(c >> 32));
            b.word(@truncate(c));
        }
        b.close(at);
        for ([4]usize{ table, inside, media, track }) |x| b.close(x);
    }

    fn looks(p: *const Pack, b: Boxes) void {
        const one = b.open("avc1");
        b.zeros(6);
        b.half(1);
        b.zeros(16);
        b.half(p.image.width);
        b.half(p.image.height);
        b.words(&.{ 0x480000, 0x480000, 0 });
        b.half(1);
        b.zeros(32);
        b.half(24);
        b.half(0xFFFF);
        var at = b.open("avcC");
        b.text(p.image.head.items);
        b.close(at);
        at = b.open("colr");
        b.text("nclx");
        for (0..3) |_| b.half(1);
        b.text("\x00");
        b.close(at);
        at = b.open("pasp");
        b.words(&.{ 1, 1 });
        b.close(at);
        b.close(one);
    }

    fn hearing(b: Boxes, t: *const Track) void {
        var sum: u64 = 0;
        var most: u32 = 0;
        for (t.sizes.items) |s| {
            sum += s;
            most = @max(most, s);
        }
        const mean: u32 = @intCast(sum * 8 * printaac.rate / (t.sizes.items.len * printaac.block));
        const one = b.open("mp4a");
        b.zeros(6);
        b.half(1);
        b.zeros(8);
        b.half(2);
        b.half(16);
        b.zeros(4);
        b.word(printaac.rate << 16);
        const at = b.full("esds", 0);
        b.text(&.{ 3, 25, 0, 2, 0, 4, 17, 0x40, 0x15, 0 });
        b.half(most);
        b.word(most * 8 * printaac.rate / printaac.block);
        b.word(mean);
        b.text(&.{ 5, 2 });
        b.text(&printaac.head);
        b.text(&.{ 6, 1, 2 });
        b.close(at);
        b.close(one);
    }
};

// ----------------------------------------------------------------- frontera

export fn edilpir_pack_open(width: usize, height: usize, fps: u32, level: u32, sound: [*]const [2]i16, count: usize) *Pack {
    return Pack.open(width, height, fps, level, if (count == 0) &.{} else sound[0..count]);
}

/// Falso si la imagen no se pudo escribir.
export fn edilpir_pack_add(p: *Pack, pixels: [*]const u32, out: *[*]const u8, size: *usize) bool {
    const data = p.add(pixels[0 .. p.image.width * p.image.height]) catch return false;
    out.* = data.ptr;
    size.* = data.len;
    return true;
}

export fn edilpir_pack_end(p: *Pack, out: *[*]const u8, size: *usize, first: *[*]const u8, first_size: *usize) void {
    const data = p.end();
    out.* = data.ptr;
    size.* = data.len;
    first.* = &p.first;
    first_size.* = p.first.len;
}

export fn edilpir_pack_close(p: *Pack) void {
    p.close();
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Un archivo entero, tal como quedaría.
fn build(w: usize, h: usize, fps: u32, count: usize, sound: []const [2]i16) !List(u8) {
    const p = Pack.open(w, h, fps, 20, sound);
    defer p.close();
    var file: List(u8) = .empty;
    errdefer file.deinit(a);
    const image = try a.alloc(u32, w * h);
    defer a.free(image);
    for (0..count) |t| {
        for (image, 0..) |*o, i| o.* = @intCast((i % w * 3 + t * 5 & 255) << 16 | (i / w * 2 & 255) << 8 | 90);
        try file.appendSlice(a, try p.add(image));
    }
    try file.appendSlice(a, p.end());
    @memcpy(file.items[0..start], &p.first);
    return file;
}

test "el archivo dice dónde está cada cosa, y lo que se oye es lo que era" {
    const mp4 = @import("mp4.zig");
    const heard = @import("listen.zig");
    const sound = try a.alloc([2]i16, 60000);
    defer a.free(sound);
    var random = std.Random.DefaultPrng.init(5);
    for (sound, 0..) |*s, i| {
        const t = @as(f64, @floatFromInt(i)) / 44100;
        // Dos notas, una por canal, y golpes de ruido que se apagan deprisa.
        const since = @mod(t, 0.31);
        const hit = @exp(-since * 60) * (random.random().float(f64) - 0.5) * 24000;
        s.* = .{ @intFromFloat(6000 * @sin(t * 440 * std.math.tau) + hit), @intFromFloat(5000 * @sin(t * 1320 * std.math.tau) + hit * 0.7) };
    }
    for ([_]usize{ sound.len, 20000, 1, 0 }) |n| {
        var file = try build(66, 50, 24, 30, sound[0..n]);
        defer file.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var film = try mp4.read(arena.allocator(), file.items);
        const image = film.first(.image).?;
        try testing.expectEqual(.{ 30, true }, .{ image.samples.items.len, image.samples.items[0].key });
        try testing.expectEqual(24000, image.scale);
        var d: @import("h264.zig").Decoder = .{};
        defer d.deinit();
        try d.setup(image.head);
        for (image.samples.items, 0..) |s, i| {
            try testing.expectEqual(@as(i64, @intCast(i * 1000)), s.when);
            try d.decode(file.items[s.from..][0..s.len], @intCast(i));
        }
        if (n == 0) {
            try testing.expect(film.first(.sound) == null);
            continue;
        }
        const track = film.first(.sound).?;
        var clip = heard.read(file.items, track, 1 << 20);
        defer clip.samples.deinit(a);
        const all = @min(n, 30 * 44100 / 24);
        try testing.expectEqual(.{ 2, 44100 }, .{ clip.channels, clip.rate });
        try testing.expect(clip.samples.items.len / 2 >= all and clip.samples.items.len / 2 <= all + 2);
        if (n < 1000) continue;
        for (0..2) |c| {
            var power: f64 = 0;
            var wrong: f64 = 0;
            for (sound[0..all], 0..) |s, i| {
                const x: f64 = @floatFromInt(s[c]);
                power += x * x;
                wrong += std.math.pow(f64, x - @as(f64, @floatFromInt(clip.samples.items[i * 2 + c])), 2);
            }
            const clean = 10 * @log10(power / wrong);
            if (clean < 14) {
                std.debug.print("canal {d}: {d:.1} dB\n", .{ c, clean });
                return error.Bad;
            }
        }
    }
}
