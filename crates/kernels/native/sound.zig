//! Sonidos: leer un archivo y mezclar los de una escena.

const std = @import("std");
const memory = @import("memory.zig");
const mp3 = @import("mp3.zig");
const flac = @import("flac.zig");
const mp4 = @import("mp4.zig");
const listen = @import("listen.zig");
const ogg = @import("ogg.zig");

/// Muestras por segundo de la mezcla, que siempre tiene dos canales.
pub const rate = 44_100;

/// Dónde están las muestras de un WAV y cómo son.
const Layout = extern struct {
    from: usize = 0,
    /// Instantes; en cada uno hay una muestra por canal.
    count: usize = 0,
    channels: u32 = 0,
    rate: u32 = 0,
    bits: u32 = 0,
    real: bool = false,
};

/// Lo que ha ido mal, o `ok`.
const Result = enum(u32) { ok, not_wav, unknown, broken, long };

fn word(data: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

fn half(data: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

fn look(data: []const u8, out: *Layout) Result {
    out.* = .{};
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) return .not_wav;
    var at: usize = 12;
    var frame: usize = 0;
    while (data.len - at >= 8) {
        const tag = data[at..][0..4];
        const size: usize = word(data, at + 4);
        at += 8;
        // Un archivo que se dejó a medias dice más de lo que hay.
        const own = data[at..][0..@min(size, data.len - at)];
        if (std.mem.eql(u8, tag, "fmt ")) {
            if (own.len < 16) return .broken;
            var kind = half(own, 0);
            // El formato ampliado lleva el de verdad más adelante.
            if (kind == 0xFFFE and own.len >= 26) kind = half(own, 24);
            out.channels = half(own, 2);
            out.rate = word(own, 4);
            out.bits = half(own, 14);
            out.real = kind == 3;
            const known = switch (out.bits) {
                8, 16, 24 => kind == 1,
                32 => kind == 1 or kind == 3,
                else => false,
            };
            if (!known) return .unknown;
            if (out.channels == 0 or out.channels > 64 or out.rate < 1000 or out.rate > 768_000) return .broken;
            frame = out.channels * out.bits / 8;
        } else if (std.mem.eql(u8, tag, "data")) {
            if (frame == 0) return .broken;
            out.from = at;
            out.count = own.len / frame;
            return if (out.count == 0) .broken else .ok;
        }
        if (own.len < size) break;
        at += @min(own.len + own.len % 2, data.len - at);
    }
    return .broken;
}

/// Lee un WAV, un MP3, un FLAC, un OGG o el sonido de un vídeo, de hasta `most` muestras entre todos los canales. Las deja
/// en `samples`, que hay que soltar con `edilpir_sound_free`.
export fn edilpir_sound_read(data: [*]const u8, size: usize, most: usize, out: *Layout, samples: *?[*]i16) Result {
    const all = data[0..size];
    samples.* = null;
    const own = all[mp3.tags(all)..];
    const packed_ = flac.isOne(own);
    const boxed = mp4.isOne(all);
    const paged = ogg.isOne(all);
    if (!packed_ and !boxed and !paged and (size >= 4 and std.mem.eql(u8, all[0..4], "RIFF") or !mp3.isOne(all))) {
        const result = look(all, out);
        if (result != .ok) return result;
        out.channels = @min(out.channels, 2);
        if (out.count > most / out.channels) return .long;
        var whole_: Layout = undefined;
        _ = look(all, &whole_);
        const list = memory.must(memory.a.alloc(i16, out.count * out.channels));
        edilpir_sound_load(data, size, &whole_, list.ptr);
        samples.* = list.ptr;
        return .ok;
    }
    // Una más de las que caben, para saber si se pasa.
    var clip = if (packed_) flac.read(own, most) else if (boxed) fromFilm(all, most) else if (paged) ogg.read(all, most) else mp3.read(all, most);
    const list = memory.must(clip.samples.toOwnedSlice(memory.a));
    if (list.len == 0 or list.len > most) {
        memory.a.free(list);
        return if (list.len == 0) .broken else .long;
    }
    out.* = .{ .count = list.len / clip.channels, .channels = clip.channels, .rate = clip.rate, .bits = 16 };
    samples.* = list.ptr;
    return .ok;
}

/// El sonido de un vídeo, o de un archivo que por dentro es como un vídeo.
fn fromFilm(data: []const u8, most: usize) mp3.Clip {
    var arena = std.heap.ArenaAllocator.init(memory.a);
    defer arena.deinit();
    var all = memory.must(mp4.read(arena.allocator(), data));
    return if (all.first(.sound)) |t| listen.read(data, t, most) else .{};
}

export fn edilpir_sound_free(samples: [*]i16, count: usize) void {
    memory.a.free(samples[0..count]);
}

/// Pasa las muestras a 16 bits. De más de dos canales se queda con los dos primeros.
fn edilpir_sound_load(data: [*]const u8, size: usize, l: *const Layout, out: [*]i16) void {
    const wide = l.bits / 8;
    const all = data[0..size][l.from..][0 .. l.count * l.channels * wide];
    const kept = @min(l.channels, 2);
    for (0..l.count) |i| for (0..kept) |c| {
        const p = all[(i * l.channels + c) * wide ..][0..wide];
        out[i * kept + c] = switch (wide) {
            1 => (@as(i16, p[0]) - 128) * 256,
            2 => @bitCast(half(p, 0)),
            3 => @bitCast(half(p, 1)),
            else => if (l.real) whole(@as(f32, @bitCast(word(p, 0))) * 32767) else @bitCast(half(p, 2)),
        };
    };
}

fn whole(x: f32) i16 {
    return if (x != x) 0 else @intFromFloat(@round(std.math.clamp(x, -32768, 32767)));
}

const Voice = extern struct {
    samples: [*]const i16,
    /// Instantes.
    count: usize,
    channels: u32,
    rate: u32,
    /// Cuándo empieza, en segundos.
    start: f64,
    volume: f32,
    /// Lo que tarda en subir y en apagarse, en segundos.
    rise: f32 = 0,
    fall: f32 = 0,

    fn gain(v: *const Voice, at: f64) f32 {
        const speed: f64 = @floatFromInt(v.rate);
        const now: f32 = @floatCast(at / speed);
        const left: f32 = @floatCast((@as(f64, @floatFromInt(v.count)) - at) / speed);
        const up = if (v.rise > 0) @min(now / v.rise, 1) else 1;
        const down = if (v.fall > 0) @min(left / v.fall, 1) else 1;
        return v.volume * up * down;
    }
};

/// Suma lo que suena desde el instante `from` de la mezcla: `count` parejas en `out`.
export fn edilpir_sound_mix(voices: [*]const Voice, voice_count: usize, from: u64, count: usize, out: [*][2]i16) void {
    var room: [1024][2]f32 = undefined;
    var done: usize = 0;
    while (done < count) {
        const n = @min(room.len, count - done);
        @memset(room[0..n], .{ 0, 0 });
        for (voices[0..voice_count]) |v| {
            if (v.count == 0) continue;
            const step = @as(f64, @floatFromInt(v.rate)) / rate;
            // El pellizco evita que, por el redondeo, se pierda un instante entre dos que van seguidos.
            var at = (@as(f64, @floatFromInt(from + done)) / rate - v.start) * @as(f64, @floatFromInt(v.rate)) + 1e-6;
            for (room[0..n]) |*o| {
                defer at += step;
                if (at < 0 or at >= @as(f64, @floatFromInt(v.count))) continue;
                const i: usize = @intFromFloat(at);
                const j = @min(i + 1, v.count - 1);
                const t: f32 = @floatCast(at - @floor(at));
                const gain = v.gain(at);
                for (o, 0..) |*side, c| {
                    const k = @min(c, v.channels - 1);
                    const a: f32 = @floatFromInt(v.samples[i * v.channels + k]);
                    const b: f32 = @floatFromInt(v.samples[j * v.channels + k]);
                    side.* += (a + (b - a) * t) * gain;
                }
            }
        }
        for (room[0..n], out[done..][0..n]) |s, *o| o.* = .{ whole(s[0]), whole(s[1]) };
        done += n;
    }
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

test "se leen todos los formatos, y lo dañado no hace daño" {
    var out: Layout = undefined;
    var file: [44 + 24]u8 = undefined;
    inline for (.{ .{ 8, 1 }, .{ 16, 1 }, .{ 24, 1 }, .{ 32, 1 }, .{ 32, 3 } }) |f| {
        @memcpy(file[0..44], "RIFF\x3c\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x44\xac\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00data\x18\x00\x00\x00");
        file[20] = f[1];
        file[34] = f[0];
        // La mitad del máximo, en cada formato.
        const wide = f[0] / 8;
        const half_up: [4]u8 = if (f[1] == 3) @bitCast(@as(f32, 0.5)) else if (f[0] == 8) .{ 192, 0, 0, 0 } else blk: {
            var b = [4]u8{ 0, 0, 0, 0 };
            b[wide - 1] = 0x40;
            break :blk b;
        };
        for (file[44..], 0..) |*b, i| b.* = half_up[i % wide];
        try testing.expectEqual(Result.ok, look(&file, &out));
        try testing.expectEqual(24 / wide, out.count);
        var samples: [24]i16 = undefined;
        edilpir_sound_load(&file, file.len, &out, &samples);
        for (samples[0..out.count]) |s| try testing.expect(@abs(@as(i32, s) - 16384) <= 1);
    }
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (0..20_000) |_| {
        var bad = file;
        for (0..1 + r.uintLessThan(usize, 5)) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        const size = r.uintAtMost(usize, bad.len);
        if (look(bad[0..size], &out) != .ok) continue;
        const samples = try testing.allocator.alloc(i16, out.count * @min(out.channels, 2));
        defer testing.allocator.free(samples);
        edilpir_sound_load(&bad, size, &out, samples.ptr);
    }
}

test "se sabe qué es cada archivo" {
    var out: Layout = undefined;
    var samples: ?[*]i16 = null;
    var file: [60]u8 = ("RIFF\x3c\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x02\x00\x44\xac\x00\x00\x00\x00\x00\x00\x00\x00\x10\x00data\x10\x00\x00\x00" ++ "\x01\x00\x02\x00" ** 4).*;
    try testing.expectEqual(Result.ok, edilpir_sound_read(&file, file.len, 100, &out, &samples));
    try testing.expectEqualSlices(i16, &([2]i16{ 1, 2 } ** 4), samples.?[0 .. out.count * out.channels]);
    edilpir_sound_free(samples.?, out.count * out.channels);
    try testing.expectEqual(Result.long, edilpir_sound_read(&file, file.len, 7, &out, &samples));
    try testing.expectEqual(Result.not_wav, edilpir_sound_read("AIFF" ** 9, 36, 100, &out, &samples));
    try testing.expectEqual(Result.broken, edilpir_sound_read("fLaC" ** 9, 36, 100, &out, &samples));
}

test "la mezcla pone cada sonido en su momento, y a otra velocidad si hace falta" {
    var slow: [100]i16 = undefined;
    for (&slow, 0..) |*s, i| s.* = @intCast(i * 100);
    const loud = [_]i16{ 30_000, -30_000 } ** 50;
    const voices = [_]Voice{
        .{ .samples = &slow, .count = 100, .channels = 1, .rate = rate / 2, .start = 10.0 / @as(f64, rate), .volume = 1 },
        .{ .samples = &loud, .count = 50, .channels = 2, .rate = rate, .start = 300.0 / @as(f64, rate), .volume = 2 },
    };
    var out: [400][2]i16 = undefined;
    edilpir_sound_mix(&voices, 2, 0, 400, &out);
    try testing.expectEqual([2]i16{ 0, 0 }, out[5]);
    for (0..190) |i| try testing.expect(@abs(@as(i32, out[10 + i][0]) - @as(i32, @intCast(i * 50))) <= 1);
    // Lo que se pasa se recorta.
    try testing.expectEqual([2]i16{ 32767, -32768 }, out[320]);
    try testing.expectEqual([2]i16{ 0, 0 }, out[360]);
    // Sube, se mantiene y se apaga.
    const flat = [_]i16{10_000} ** 300;
    const faded = [_]Voice{.{ .samples = &flat, .count = 300, .channels = 1, .rate = rate, .start = 0, .volume = 1, .rise = 100.0 / @as(f32, rate), .fall = 50.0 / @as(f32, rate) }};
    var soft: [300][2]i16 = undefined;
    edilpir_sound_mix(&faded, 1, 0, 300, &soft);
    try testing.expect(soft[0][0] == 0 and @abs(@as(i32, soft[50][0]) - 5000) <= 1 and soft[150][0] == 10_000 and @abs(@as(i32, soft[275][0]) - 5000) <= 1);
    // Por partes sale lo mismo.
    var part: [100][2]i16 = undefined;
    edilpir_sound_mix(&voices, 2, 150, 100, &part);
    try testing.expectEqualSlices([2]i16, out[150..250], &part);
}
