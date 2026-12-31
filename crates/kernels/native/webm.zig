//! Lee la estructura de un `.webm` o un `.mkv`: qué pistas tiene, dónde está cada imagen y
//! cuándo se ve. Lo que sale es lo mismo que de un `.mp4`, y desde ahí todo es igual.

const std = @import("std");
const mp4 = @import("mp4.zig");
const Allocator = std.mem.Allocator;
const Film = mp4.Film;
const Track = mp4.Track;

/// Con más es que está dañado.
const most = 2 * 3600 * 60;

pub fn isOne(data: []const u8) bool {
    return data.len >= 16 and std.mem.eql(u8, data[0..4], &.{ 0x1A, 0x45, 0xDF, 0xA3 });
}

const Part = struct { id: u32, body: []const u8, endless: bool };

/// Las partes de una tira, una tras otra.
const Parts = struct {
    data: []const u8,
    at: usize = 0,

    fn next(p: *Parts) ?Part {
        const left = p.data[p.at..];
        if (left.len < 2 or left[0] == 0) return null;
        const id_size: usize = @clz(left[0]) + @as(usize, 1);
        if (id_size > 4 or id_size >= left.len) return null;
        var id: u32 = 0;
        for (left[0..id_size]) |b| id = id << 8 | b;
        var at = id_size;
        const size = number(left, &at) orelse return null;
        const endless = size == std.math.maxInt(u64);
        // Lo que se grabó sobre la marcha no dice cuánto mide.
        const body = left[at..][0..@intCast(@min(size, left.len - at))];
        p.at += at + body.len;
        return .{ .id = id, .body = body, .endless = endless };
    }
};

/// Un número que dice él mismo cuánto ocupa. Todo unos es que no se sabe.
fn number(data: []const u8, at: *usize) ?u64 {
    if (at.* >= data.len or data[at.*] == 0) return null;
    const n: usize = @clz(data[at.*]) + @as(usize, 1);
    if (at.* + n > data.len) return null;
    var out: u64 = data[at.*] & (@as(u8, 0xFF) >> @intCast(n - 1) >> 1);
    for (data[at.* + 1 ..][0 .. n - 1]) |b| out = out << 8 | b;
    at.* += n;
    return if (out == (@as(u64, 1) << @intCast(7 * n)) - 1) std.math.maxInt(u64) else out;
}

fn whole(body: []const u8) u64 {
    var out: u64 = 0;
    for (body[0..@min(body.len, 8)]) |b| out = out << 8 | b;
    return out;
}
fn real(body: []const u8) f64 {
    return switch (body.len) {
        4 => @as(f32, @bitCast(@as(u32, @intCast(whole(body))))),
        8 => @bitCast(whole(body)),
        else => 0,
    };
}

const Reader = struct {
    a: Allocator,
    data: []const u8,
    film: Film = .{ .scale = 1_000_000 },
    /// Lo que dura una unidad de tiempo, en milmillonésimas.
    tick: u64 = 1_000_000,
    now: i64 = 0,
    /// Lo que se quitó del principio de cada trozo, por pista. Solo hace falta para avisar.
    cut: bool = false,

    fn walk(r: *Reader, data: []const u8, deep: usize) Allocator.Error!void {
        var all: Parts = .{ .data = data };
        while (all.next()) |p| switch (p.id) {
            // Todo, y cada grupo de imágenes. Uno sin medida acaba donde empieza el siguiente,
            // así que lo que va dentro se lee como si fuera a continuación.
            0x18538067, 0x1F43B675 => {
                if (p.endless) all.at -= p.body.len else if (deep < 4) try r.walk(p.body, deep + 1);
            },
            0x1549A966 => {
                var in: Parts = .{ .data = p.body };
                while (in.next()) |q| if (q.id == 0x2AD7B1) {
                    r.tick = std.math.clamp(whole(q.body), 1, 1_000_000_000);
                };
            },
            0x1654AE6B => {
                if (r.film.tracks.items.len > 0) continue;
                var in: Parts = .{ .data = p.body };
                while (in.next()) |q| if (q.id == 0xAE and r.film.tracks.items.len < 64) {
                    try r.film.tracks.append(r.a, try r.track(q.body));
                };
            },
            0xE7 => r.now = @bitCast(whole(p.body) & std.math.maxInt(i64)),
            0xA3 => try r.block(p.body, null, 0),
            0xA0 => {
                // Aquí lo que es suelto se sabe porque no dice de quién depende.
                var in: Parts = .{ .data = p.body };
                var own: ?[]const u8 = null;
                var key = true;
                var spare: u64 = 0;
                while (in.next()) |q| switch (q.id) {
                    0xA1 => own = q.body,
                    0xFB => key = false,
                    0x75A2 => spare = whole(q.body),
                    else => {},
                };
                if (own) |o| try r.block(o, key, spare);
            },
            else => {},
        };
    }

    fn track(r: *Reader, body: []const u8) Allocator.Error!Track {
        var t: Track = .{ .scale = 1_000_000 };
        var name: []const u8 = "";
        var private: []const u8 = &.{};
        // Lo mismo que lleva un `.mp4`: aquí solo importan los tres últimos.
        var color = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 2, 2, 2 };
        var delay: u64 = 0;
        var in: Parts = .{ .data = body };
        while (in.next()) |p| switch (p.id) {
            0xD7 => t.id = @truncate(whole(p.body)),
            0x83 => t.kind = switch (whole(p.body)) {
                1 => .image,
                2 => .sound,
                else => .other,
            },
            0x86 => name = p.body,
            0x63A2 => private = p.body,
            0x56AA => delay = whole(p.body),
            0xE0 => {
                var video: Parts = .{ .data = p.body };
                while (video.next()) |q| if (q.id == 0x55B0) {
                    var c: Parts = .{ .data = q.body };
                    while (c.next()) |v| switch (v.id) {
                        0x55BB => color[7] = @truncate(whole(v.body)),
                        0x55BA => color[8] = @truncate(whole(v.body)),
                        0x55B1 => color[9] = @truncate(whole(v.body)),
                        else => {},
                    };
                };
            },
            0xE1 => {
                var sound: Parts = .{ .data = p.body };
                t.rate = 8000;
                t.channels = 1;
                while (sound.next()) |q| switch (q.id) {
                    0xB5 => {
                        const v = real(q.body);
                        if (v >= 1 and v <= 768_000) t.rate = @intFromFloat(v);
                    },
                    0x9F => t.channels = @truncate(whole(q.body)),
                    0x6264 => t.bits = @truncate(whole(q.body)),
                    else => {},
                };
            },
            // Comprimido o cifrado otra vez: no se lee.
            0x6D80 => r.cut = true,
            else => {},
        };
        while (std.mem.endsWith(u8, name, &.{0})) name.len -= 1;
        for (names) |n| if (std.mem.eql(u8, name, n[0])) {
            t.code = n[1][0..4].*;
        };
        if (std.mem.eql(u8, &t.code, "vp09")) t.head = try r.a.dupe(u8, &color) else if (std.mem.eql(u8, &t.code, "mp4a")) {
            // La misma ficha que en un `.mp4`, con lo justo: qué es y sus datos.
            const mp3 = std.mem.eql(u8, name, "A_MPEG/L3");
            const n: u8 = @intCast(@min(private.len, 100));
            const start = [_]u8{ 0, 0, 0, 0, 3, 20 + n, 0, 0, 0, 4, 15 + n, if (mp3) 0x6B else 0x40, 0x15 } ++ [_]u8{0} ** 11 ++ [_]u8{ 5, n };
            t.head = try std.mem.concat(r.a, u8, &.{ &start, private[0..n] });
        } else t.head = private;
        if (r.cut) t.code = "?zip".*;
        r.cut = false;
        // Lo que hay que saltarse al principio del sonido.
        if (t.kind == .sound) t.start = @intCast(@min(delay / 1000, 1_000_000));
        return t;
    }

    /// Un trozo de una pista, que puede ser de varios pegados.
    fn block(r: *Reader, body: []const u8, key: ?bool, spare: u64) Allocator.Error!void {
        var at: usize = 0;
        const id = number(body, &at) orelse return;
        if (at + 3 > body.len) return;
        const t = for (r.film.tracks.items) |*t| {
            if (t.id == id) break t;
        } else return;
        if (t.kind == .other or t.samples.items.len >= most) return;
        t.spare = @intCast(@min(spare / 1000, 1_000_000));
        const later: i64 = std.mem.readInt(i16, body[at..][0..2], .big);
        const flags = body[at + 2];
        at += 3;
        const time = @as(i128, r.now +| later) * r.tick;
        // En millonésimas.
        const when: i64 = @intCast(std.math.clamp(@divFloor(time + 500, 1000), 0, std.math.maxInt(i64) / 4));
        const base = @intFromPtr(body.ptr) - @intFromPtr(r.data.ptr);
        const own = key orelse (flags & 0x80 != 0);
        const how = flags >> 1 & 3;
        if (how == 0) {
            try t.samples.append(r.a, .{ .from = base + at, .len = body.len - at, .when = when, .key = own });
            return;
        }
        if (at >= body.len) return;
        const n = @as(usize, body[at]) + 1;
        at += 1;
        var sizes: [256]usize = undefined;
        var total: usize = 0;
        for (sizes[0 .. n - 1], 0..) |*s, i| {
            s.* = 0;
            switch (how) {
                1 => while (at < body.len) {
                    const b = body[at];
                    at += 1;
                    s.* += b;
                    if (b != 255) break;
                },
                3 => {
                    const before = at;
                    const v = number(body, &at) orelse return;
                    const bits = 7 * (at - before);
                    // Desde el segundo se dice cuánto cambia.
                    const size: i64 = if (i == 0) @intCast(@min(v, body.len)) else @as(i64, @intCast(sizes[i - 1])) + (@as(i64, @intCast(@min(v, 1 << 56))) - ((@as(i64, 1) << @intCast(bits - 1)) - 1));
                    if (size < 0 or size > body.len) return;
                    s.* = @intCast(size);
                },
                else => s.* = (body.len -| at) / n,
            }
            total += s.*;
        }
        if (at + total > body.len) return;
        sizes[n - 1] = body.len - at - total;
        for (sizes[0..n]) |s| {
            try t.samples.append(r.a, .{ .from = base + at, .len = s, .when = when, .key = own });
            at += s;
        }
    }
};

const names = [_][2][]const u8{
    .{ "V_VP9", "vp09" },            .{ "V_VP8", "vp08" },
    .{ "V_AV1", "av01" },            .{ "V_MPEG4/ISO/AVC", "avc1" },
    .{ "V_MPEGH/ISO/HEVC", "hvc1" }, .{ "V_MJPEG", "jpeg" },
    .{ "A_AAC", "mp4a" },            .{ "A_MPEG/L3", "mp4a" },
    .{ "A_PCM/INT/LIT", "sowt" },    .{ "A_PCM/INT/BIG", "twos" },
    .{ "A_OPUS", "Opus" },           .{ "A_VORBIS", "vorb" },
};

pub fn read(a: Allocator, data: []const u8) Allocator.Error!Film {
    var r: Reader = .{ .a = a, .data = data };
    try r.walk(data, 0);
    return r.film;
}
