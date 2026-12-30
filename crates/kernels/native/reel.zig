//! Lo que se pone en el montaje: imágenes con su transparencia, títulos, y los fotogramas de
//! un vídeo: los AVI de imágenes JPEG, que es lo que graba el propio programa y muchas
//! cámaras, se miran aquí, y los `.mp4` en `film.zig`.
//!
//! Los archivos vienen de fuera: véase la nota de `picture.zig`.

const std = @import("std");
const picture = @import("picture.zig");
const font = @import("font.zig");
const movie = @import("movie.zig");
const film = @import("film.zig");
const mp4 = @import("mp4.zig");
const Allocator = std.mem.Allocator;
const Report = picture.Report;
const Failure = picture.Failure;
const Image = picture.Image;
const List = std.ArrayListUnmanaged;

// ------------------------------------------------------------------- capas

/// Pasa una imagen a como se mezcla: B, G, R y opacidad, con el color multiplicado por ella.
/// Con `key` mayor que cero se quita el color de la esquina de arriba a la izquierda y los
/// que se le parecen: más, cuanto mayor sea.
pub fn mixable(image: Image, key: f32) void {
    const none: [4]u8 = @bitCast(image.pixels[0]);
    const back = parts(none);
    for (image.pixels) |*p| {
        var c: [4]u8 = @bitCast(p.*);
        if (key > 0) {
            const own = parts(c);
            // La luz cuenta menos que el color: el fondo casi nunca está iluminado por igual.
            const far = @sqrt((own[0] - back[0]) * (own[0] - back[0]) * 0.25 + (own[1] - back[1]) * (own[1] - back[1]) + (own[2] - back[2]) * (own[2] - back[2]));
            const left = std.math.clamp((far - key * 0.5) / (key * 0.25 + 0.02), 0, 1);
            // En los bordes hay mezclado algo del fondo, y se quita.
            for (c[0..3], none[0..3]) |*x, b| {
                const clean = @as(f32, @floatFromInt(x.*)) - @as(f32, @floatFromInt(b)) * (1 - left);
                x.* = @intFromFloat(std.math.clamp(clean, 0, 255 * left) + 0.499);
            }
            const alpha = @as(f32, @floatFromInt(c[3])) * left;
            p.* = whole(c, c[3]) & 0xFF_FFFF | @as(u32, @intFromFloat(alpha + 0.5)) << 24;
        } else p.* = whole(c, c[3]);
        c = @bitCast(p.*);
    }
}

/// Luz y dos valores de color.
fn parts(c: [4]u8) [3]f32 {
    const r = @as(f32, @floatFromInt(c[0])) / 255;
    const g = @as(f32, @floatFromInt(c[1])) / 255;
    const b = @as(f32, @floatFromInt(c[2])) / 255;
    const light = 0.299 * r + 0.587 * g + 0.114 * b;
    return .{ light, b - light, r - light };
}

/// B, G, R y opacidad a partir de R, G, B, multiplicados por `alpha`.
fn whole(c: [4]u8, alpha: u8) u32 {
    const a: u32 = alpha;
    const by = struct {
        fn by(x: u8, y: u32) u32 {
            return (x * y + 127) / 255;
        }
    }.by;
    return by(c[2], a) | by(c[1], a) << 8 | by(c[0], a) << 16 | a << 24;
}

pub fn present(a: Allocator, image: Image, out: *picture.Opened) Allocator.Error!void {
    out.mean = @splat(0);
    var level = image;
    while (true) {
        out.levels[out.count] = .{ .pixels = level.pixels.ptr, .width = @intCast(level.width), .height = @intCast(level.height) };
        out.count += 1;
        if (level.width * level.height == 1) return;
        level = try picture.half(a, level);
    }
}

fn openLayer(a: Allocator, data: []const u8, key: f32, out: *picture.Opened, report: *Report) Failure!void {
    const image = try picture.read(a, try withTables(a, data), true, report);
    mixable(image, key);
    try present(a, image, out);
}

fn openTitle(a: Allocator, face: []const u8, height: usize, text: []const u8, color: [3]f32, out: *picture.Opened, report: *Report) Failure!void {
    const line = font.line(a, face, height, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else report.say("no se puede usar esa letra");
    const pixels = try a.alloc(u32, line.pixels.len);
    var c: [4]u8 = @splat(255);
    for (c[0..3], color) |*o, x| o.* = @intFromFloat(std.math.clamp(x, 0, 1) * 255 + 0.5);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*o, i| o.* = whole(c, @intCast(i));
    for (pixels, line.pixels) |*o, p| o.* = table[p];
    try present(a, .{ .width = line.width, .height = height, .pixels = pixels }, out);
}

/// Los JPEG de muchos vídeos no traen las tablas de Huffman, porque son siempre las mismas:
/// se le ponen.
fn withTables(a: Allocator, data: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, data, &.{ 0xFF, 0xD8 })) return data;
    var at: usize = 2;
    while (at + 4 <= data.len and data[at] == 0xFF) {
        const kind = data[at + 1];
        if (kind == 0xC4) return data;
        if (kind == 0xDA) break;
        at += 2 + @as(usize, std.mem.readInt(u16, data[at + 2 ..][0..2], .big));
    }
    var out: List(u8) = .empty;
    try out.appendSlice(a, data[0..2]);
    for (movie.tables, [4]u8{ 0x00, 0x10, 0x01, 0x11 }) |t, id| {
        const size: u16 = @intCast(19 + t.symbols.len);
        try out.appendSlice(a, &.{ 0xFF, 0xC4, @truncate(size >> 8), @truncate(size), id });
        try out.appendSlice(a, &t.counts);
        try out.appendSlice(a, t.symbols);
    }
    try out.appendSlice(a, data[2..]);
    return out.items;
}

// ------------------------------------------------------------------ vídeos

const Part = extern struct { from: usize, len: usize };

/// Dónde está cada cosa en un vídeo.
const Reel = extern struct {
    frames: [*]const Part = undefined,
    frame_count: usize = 0,
    /// El sonido, a trozos, y su cabecera, como la de un WAV.
    sound: [*]const Part = undefined,
    sound_count: usize = 0,
    format: Part = .{ .from = 0, .len = 0 },
    /// Fotogramas por segundo.
    rate: f32 = 0,
    /// Los fotogramas dependen unos de otros: hay que pedírselos a `edilpir_film_open`.
    woven: bool = false,
    message: [*]const u8 = undefined,
    message_size: usize = 0,
};

/// Dos horas a 60 por segundo.
pub const most_frames = 2 * 3600 * 60;

const Walk = struct {
    a: Allocator,
    data: []const u8,
    report: *Report,
    out: *Reel,
    frames: List(Part) = .empty,
    sound: List(Part) = .empty,
    /// Pistas que ya se han visto en la cabecera, y cuáles son la imagen y el sonido.
    tracks: u32 = 0,
    kind: enum { other, image, sound } = .other,
    image: ?u32 = null,
    noise: ?u32 = null,

    fn word(w: *const Walk, at: usize) u32 {
        return std.mem.readInt(u32, w.data[at..][0..4], .little);
    }

    /// Recorre los trozos que hay de `from` a `to`.
    fn list(w: *Walk, from: usize, to: usize, depth: usize) Failure!void {
        var at = from;
        while (to - at >= 8) {
            const tag = w.data[at..][0..4];
            const size: usize = w.word(at + 4);
            at += 8;
            // Un vídeo que se dejó a medias dice más de lo que hay.
            const own: Part = .{ .from = at, .len = @min(size, to - at) };
            if ((std.mem.eql(u8, tag, "LIST") or std.mem.eql(u8, tag, "RIFF")) and own.len >= 4) {
                if (depth < 6) try w.list(at + 4, at + own.len, depth + 1);
            } else try w.chunk(tag, own);
            at += @min(own.len + own.len % 2, to - at);
        }
    }

    fn chunk(w: *Walk, tag: *const [4]u8, own: Part) Failure!void {
        const eql = std.mem.eql;
        if (eql(u8, tag, "strh") and own.len >= 32) {
            const kind = w.data[own.from..][0..4];
            w.kind = .other;
            if (eql(u8, kind, "vids") and w.image == null) {
                w.kind = .image;
                w.image = w.tracks;
                const scale: f32 = @floatFromInt(@max(w.word(own.from + 20), 1));
                w.out.rate = @as(f32, @floatFromInt(w.word(own.from + 24))) / scale;
            } else if (eql(u8, kind, "auds") and w.noise == null) {
                w.kind = .sound;
                w.noise = w.tracks;
            }
            w.tracks += 1;
        } else if (eql(u8, tag, "strf")) {
            if (w.kind == .sound and own.len >= 16) w.out.format = own;
        } else if (std.ascii.isDigit(tag[0]) and std.ascii.isDigit(tag[1])) {
            const track: u32 = (tag[0] - '0') * 10 + (tag[1] - '0');
            if (track == w.image and (eql(u8, tag[2..], "dc") or eql(u8, tag[2..], "db"))) {
                if (w.frames.items.len >= most_frames) return w.report.say("el vídeo es demasiado largo");
                // Uno vacío repite el anterior.
                if (own.len > 0) try w.frames.append(w.a, own) else if (w.frames.getLastOrNull()) |last| try w.frames.append(w.a, last);
            } else if (track == w.noise and eql(u8, tag[2..], "wb")) try w.sound.append(w.a, own);
        }
    }
};

/// Un `.mp4` o un `.mov`.
fn openBoxes(a: Allocator, data: []const u8, out: *Reel, report: *Report) Failure!void {
    var all = try mp4.read(a, data);
    const t = all.first(.image) orelse return report.say(if (all.first(.sound) != null) "ese archivo solo tiene sonido" else "el vídeo está vacío o dañado");
    const is = struct {
        fn is(code: [4]u8, names: []const *const [4]u8) bool {
            for (names) |n| if (std.mem.eql(u8, &code, n)) return true;
            return false;
        }
    }.is;
    out.woven = is(t.code, &.{ "avc1", "avc3" }) or film.isNew(t.code) or is(t.code, &.{"vp09"});
    if (is(t.code, &.{ "av01", "vp08" })) return report.say("este vídeo es AV1 o VP8, que aún no se admiten: guárdalo como H.264 o VP9");
    if (!out.woven and !is(t.code, &.{ "jpeg", "mjpa", "mjpg", "MJPG" })) {
        for (&t.code) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
            c.* = '?';
        };
        return report.print("este vídeo es de una clase que no se admite ({s}): guárdalo como H.264", .{t.code});
    }
    const p = try film.plan(a, t);
    const frames = try a.alloc(Part, p.shown.len);
    for (frames, p.shown) |*o, tag| {
        const s = p.samples[p.places[tag]];
        o.* = .{ .from = s.from, .len = s.len };
    }
    out.rate = p.rate;
    out.frames = frames.ptr;
    out.frame_count = frames.len;
}

fn openReel(a: Allocator, data: []const u8, out: *Reel, report: *Report) Failure!void {
    if (mp4.isOne(data)) return openBoxes(a, data, out, report);
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "AVI ")) return report.say("no es un vídeo MP4, MOV, WebM, MKV ni AVI");
    var w: Walk = .{ .a = a, .data = data, .report = report, .out = out };
    try w.list(0, data.len, 0);
    if (w.frames.items.len == 0) return report.say("el vídeo está vacío o dañado");
    const first = w.frames.items[0];
    if (!std.mem.startsWith(u8, data[first.from..][0..first.len], &.{ 0xFF, 0xD8 })) return report.say("solo se pueden leer vídeos AVI de tipo Motion JPEG");
    if (!(out.rate >= 0.1 and out.rate <= 1000)) out.rate = 25;
    out.frames = w.frames.items.ptr;
    out.frame_count = w.frames.items.len;
    if (out.format.len > 0) {
        out.sound = w.sound.items.ptr;
        out.sound_count = w.sound.items.len;
    }
}

// ---------------------------------------------------------------- frontera

/// Una imagen, o un fotograma, con sus reducciones. Nulo si no hay memoria.
export fn edilpir_layer_open(data: [*]const u8, size: usize, key: f32, out: *picture.Opened) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    out.count = 0;
    var report: Report = .{};
    openLayer(own.allocator(), data[0..size], key, out, &report) catch fail(own, out, &report);
    return own;
}

/// Una línea de texto de la altura que se pide.
export fn edilpir_title_open(face: [*]const u8, size: usize, height: usize, text: [*]const u8, len: usize, color: *const [3]f32, out: *picture.Opened) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    out.count = 0;
    var report: Report = .{};
    openTitle(own.allocator(), face[0..size], height, text[0..len], color.*, out, &report) catch fail(own, out, &report);
    return own;
}

export fn edilpir_reel_open(data: [*]const u8, size: usize, out: *Reel) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    out.* = .{};
    var report: Report = .{};
    openReel(own.allocator(), data[0..size], out, &report) catch {
        out.frame_count = 0;
        const text = own.allocator().dupe(u8, report.text) catch "";
        out.message = text.ptr;
        out.message_size = text.len;
    };
    return own;
}

pub fn fail(own: *picture.Arena, out: *picture.Opened, report: *const Report) void {
    out.count = 0;
    const text = own.allocator().dupe(u8, report.text) catch "";
    out.message = text.ptr;
    out.message_size = text.len;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "la transparencia multiplica el color y un fondo liso se quita" {
    var pixels = [4]u32{ 0xFF_20_E0_10, 0xFF_24_D8_14, 0x80_00_00_FF, 0xFF_30_40_F0 };
    var plain = pixels;
    mixable(.{ .width = 4, .height = 1, .pixels = &plain }, 0);
    try testing.expectEqual(0x80_80_00_00, plain[2]);
    try testing.expectEqual(0xFF_10_E0_20, plain[0]);
    mixable(.{ .width = 4, .height = 1, .pixels = &pixels }, 0.3);
    try testing.expectEqual(0, pixels[0]);
    try testing.expectEqual(0, pixels[1]);
    try testing.expectEqual(0xFF_F0_40_30, pixels[3]);
}

test "vídeos cortados y cambiados al azar dan error y no se lee fuera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    var good: [200]u8 = @splat(0);
    const put = struct {
        fn put(to: []u8, at: *usize, bytes: []const u8, size: u32) void {
            @memcpy(to[at.*..][0..bytes.len], bytes);
            std.mem.writeInt(u32, to[at.* + 4 ..][0..4], size, .little);
            at.* += @max(bytes.len, 8);
        }
    }.put;
    var at: usize = 0;
    put(&good, &at, "RIFF____AVI ", 192);
    put(&good, &at, "LIST____hdrl", 80);
    put(&good, &at, "strh____vids", 56);
    std.mem.writeInt(u32, good[at + 16 ..][0..4], 1, .little);
    std.mem.writeInt(u32, good[at + 20 ..][0..4], 30, .little);
    at += 52;
    at = 12 + 8 + 80;
    put(&good, &at, "LIST____movi", 40);
    put(&good, &at, "00dc____\xFF\xD8", 6);
    at += 4;
    put(&good, &at, "00dc____", 0);
    var report: Report = .{};
    var out: Reel = .{};
    try openReel(arena.allocator(), &good, &out, &report);
    try testing.expectEqual(2, out.frame_count);
    try testing.expectEqual(30, out.rate);
    try testing.expectEqual(out.frames[0], out.frames[1]);
    for (0..20_000) |_| {
        var bad = good;
        for (0..r.uintLessThan(usize, 5) + 1) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        const size = if (r.boolean()) bad.len else r.uintLessThan(usize, bad.len);
        out = .{};
        if (openReel(arena.allocator(), bad[0..size], &out, &report)) |_| {
            for (out.frames[0..out.frame_count]) |f| try testing.expect(f.from + f.len <= size);
        } else |_| {}
        _ = arena.reset(.retain_capacity);
    }
}
