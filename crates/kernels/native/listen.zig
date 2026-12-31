//! El sonido de una pista de vídeo: elige quién lo descifra, junta los canales en uno o dos y
//! quita lo que sobra por los lados.

const std = @import("std");
const memory = @import("memory.zig");
const aac = @import("aac.zig");
const mp3 = @import("mp3.zig");
const mp4 = @import("mp4.zig");
const Opus = @import("opus.zig").Opus;
const Vorbis = @import("vorbis.zig").Vorbis;
const Clip = mp3.Clip;
const a = memory.a;
const must = memory.must;

/// Lo que va de un canal a cada lado.
pub const Side = [2]f32;
/// Los de detrás y el del centro, a media fuerza.
pub const less = 0.7071;

/// El sonido de una pista, hasta `most` muestras por canal. Vacío si no se puede leer.
pub fn read(data: []const u8, t: *const mp4.Track, most: usize) Clip {
    if (mp4.isPlain(t.code)) return plain(data, t, most);
    const packets = must(a.alloc([]const u8, t.samples.items.len));
    defer a.free(packets);
    for (packets, t.samples.items) |*p, s| p.* = data[s.from..][0..s.len];

    var clip: Clip = .{};
    var ahead: ?usize = null;
    if (is(t, "mp4a")) {
        const kind, const own = aac.describe(t.head);
        clip = if (kind == 0x69 or kind == 0x6B) layerThree(packets, most) else aac.read(packets, own, most +| cut(t, 96_000)[0]);
    } else if (is(t, "Opus")) {
        const h = Head.read(t.head) orelse return .{};
        clip = opus(packets, h, most +| h.skip);
        if (t.start == 0) ahead = h.skip;
    } else if (is(t, "vorb")) {
        clip = vorbis(packets, laced(t.head) orelse return .{}, most);
        // Lo que dicen que sobra delante es el primer trozo, que ya no suena.
        ahead = 0;
    }
    if (clip.channels != 0) trim(&clip, t, ahead);
    return clip;
}

fn is(t: *const mp4.Track, code: []const u8) bool {
    return std.mem.eql(u8, &t.code, code);
}

/// Pasa a uno o dos canales los que haya, sin pasarse del total. `by` los sube a 16 bits.
pub fn blend(all: []const []const f32, sides: []const Side, by: f32, channels: usize, out: []i16) void {
    var total: Side = .{ 0, 0 };
    for (sides[0..all.len]) |s| {
        total[0] += s[0];
        total[1] += s[1];
    }
    for (0..channels) |c| {
        const down = by / @max(1, total[c]);
        var used: [8]struct { []const f32, f32 } = undefined;
        var n: usize = 0;
        for (all, sides[0..all.len]) |x, s| if (s[c] != 0) {
            used[n] = .{ x, s[c] * down };
            n += 1;
        };
        for (0..out.len / channels) |i| {
            var sum: f32 = 0;
            for (used[0..n]) |u| sum += u[0][i] * u[1];
            out[i * channels + c] = whole(sum);
        }
    }
}

fn whole(x: f32) i16 {
    return if (x != x) 0 else @intFromFloat(@round(std.math.clamp(x, -32768, 32767)));
}

/// Dónde va cada canal en Opus y en Vorbis, según cuántos haya.
fn seats(n: usize) [8]Side {
    const l: Side = .{ 1, 0 };
    const r: Side = .{ 0, 1 };
    const m: Side = .{ less, less };
    const bl: Side = .{ less, 0 };
    const br: Side = .{ 0, less };
    const no: Side = .{ 0, 0 };
    return switch (n) {
        1 => .{ .{ 1, 1 }, no, no, no, no, no, no, no },
        2 => .{ l, r, no, no, no, no, no, no },
        3 => .{ l, m, r, no, no, no, no, no },
        4 => .{ l, r, bl, br, no, no, no, no },
        5, 6 => .{ l, m, r, bl, br, no, no, no },
        7 => .{ l, m, r, bl, br, m, no, no },
        else => .{ l, m, r, bl, br, bl, br, no },
    };
}

// -------------------------------------------------------------------- Opus

pub const Head = struct {
    channels: usize,
    /// Lo que se tira al principio.
    skip: usize,
    gain: f32,
    /// Cuántos sonidos van juntos en cada paquete, y cuántos de ellos llevan dos canales.
    streams: usize = 1,
    pairs: usize = 0,
    map: [8]u8 = .{ 0, 1, 0, 0, 0, 0, 0, 0 },

    /// Como va en los `.webm` y los `.ogg`, o como va en los `.mp4`, que cambia el orden.
    pub fn read(data: []const u8) ?Head {
        const own = std.mem.startsWith(u8, data, "OpusHead");
        const p = if (own) data[8..] else data;
        const order: std.builtin.Endian = if (own) .little else .big;
        if (p.len < 11 or p[1] == 0 or p[1] > 8) return null;
        const volume: f32 = @floatFromInt(std.mem.readInt(i16, p[8..10], order));
        var h: Head = .{
            .channels = p[1],
            .skip = std.mem.readInt(u16, p[2..4], order),
            .gain = @exp(volume / 256 / 20 * std.math.ln10),
        };
        if (p[10] == 0) {
            if (h.channels > 2) return null;
            h.pairs = h.channels - 1;
            return h;
        }
        if (p.len < 13 + h.channels) return null;
        h.streams = p[11];
        h.pairs = p[12];
        if (h.streams == 0 or h.streams > 8 or h.pairs > h.streams) return null;
        for (h.map[0..h.channels], p[13..][0..h.channels]) |*m, v| {
            if (v != 255 and v >= h.streams + h.pairs) return null;
            m.* = v;
        }
        return h;
    }
};

pub fn opus(packets: []const []const u8, h: Head, most: usize) Clip {
    const top = @import("opus.zig").most;
    const each = must(a.alloc(Opus, h.streams));
    defer a.free(each);
    for (each) |*o| o.* = must(Opus.init(a));
    defer for (each) |*o| o.deinit(a);
    const room = must(a.alloc([2][top]f32, h.streams));
    defer a.free(room);
    var clip: Clip = .{ .rate = 48_000, .channels = @intCast(@min(h.channels, 2)) };

    const quiet = must(a.create([top]f32));
    defer a.destroy(quiet);
    quiet.* = @splat(0);
    // Un sonido de un canal sale repetido en los dos; uno de dos que se pide en uno, se junta.
    var all: [8][]const f32 = undefined;
    for (all[0..h.channels], h.map[0..h.channels]) |*o, m| {
        const two = 2 * h.pairs;
        o.* = if (m == 255) quiet else if (m < two) &room[m / 2][m & 1] else &room[m - h.pairs][0];
    }
    var sides = seats(h.channels);
    if (h.channels == 1 and h.pairs == 0) {
        all[1] = &room[h.map[0]][1];
        sides = @splat(.{ 0.5, 0.5 });
    }
    const count = if (h.channels == 1 and h.pairs == 0) 2 else h.channels;

    var last: usize = 960;
    for (packets) |packet| {
        var rest = packet;
        var made: usize = 0;
        for (each, room, 0..) |*o, *to, i| {
            const n = o.part(&rest, i + 1 == h.streams, to) catch {
                made = 0;
                break;
            };
            if (i > 0 and n != made) {
                made = 0;
                break;
            }
            made = n;
        }
        if (made == 0) {
            // Dañado: se rellena con lo último, que se va apagando.
            made = last;
            for (each, room) |*o, *to| o.conceal(&.{ to[0][0..made], to[1][0..made] });
        }
        last = made;
        blend(all[0..count], &sides, h.gain, clip.channels, must(clip.samples.addManyAsSlice(a, made * clip.channels)));
        if (clip.samples.items.len / clip.channels > most) break;
    }
    return clip;
}

// ------------------------------------------------------------------- Vorbis

/// Las tres cabeceras de un `.webm`, que van pegadas con sus medidas delante.
fn laced(data: []const u8) ?[3][]const u8 {
    if (data.len < 3 or data[0] != 2) return null;
    var at: usize = 1;
    var sizes: [2]usize = .{ 0, 0 };
    for (&sizes) |*s| while (true) {
        if (at >= data.len) return null;
        s.* += data[at];
        at += 1;
        if (data[at - 1] != 255) break;
    };
    if (sizes[0] + sizes[1] > data.len - at) return null;
    const rest = data[at + sizes[0] ..];
    return .{ data[at..][0..sizes[0]], rest[0..sizes[1]], rest[sizes[1]..] };
}

pub fn vorbis(packets: []const []const u8, heads: [3][]const u8, most: usize) Clip {
    var v = Vorbis.init(a, heads) catch |e| switch (e) {
        error.Broken => return .{},
        error.OutOfMemory => @panic("sin memoria"),
    };
    defer v.deinit();
    const top = v.most();
    const room = must(a.alloc(f32, top * v.channels));
    defer a.free(room);
    var out: [8][]f32 = undefined;
    for (out[0..v.channels], 0..) |*o, c| o.* = room[c * top ..][0..top];
    var clip: Clip = .{ .rate = v.rate, .channels = @intCast(@min(v.channels, 2)) };
    const sides = seats(v.channels);
    for (packets) |p| {
        const n = v.decode(p, out[0..v.channels]) catch |e| switch (e) {
            error.Broken => continue,
            error.OutOfMemory => @panic("sin memoria"),
        };
        var all: [8][]const f32 = undefined;
        for (all[0..v.channels], out[0..v.channels]) |*x, o| x.* = o[0..n];
        blend(all[0..v.channels], &sides, 32768, clip.channels, must(clip.samples.addManyAsSlice(a, n * clip.channels)));
        if (clip.samples.items.len / clip.channels > most) break;
    }
    return clip;
}

// ------------------------------------------------------------------ los demás

/// Lo que sobra delante y hasta dónde se llega, en muestras.
fn cut(t: *const mp4.Track, rate: u32) [2]usize {
    const by = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(@max(t.scale, 1)));
    const start = std.math.clamp(@as(f64, @floatFromInt(t.start)) * by, 0, 1e9);
    const end = std.math.clamp(@as(f64, @floatFromInt(t.end)) * by, 0, 1e12);
    return .{ @intFromFloat(@round(start)), @intFromFloat(@round(end)) };
}

fn trim(clip: *Clip, t: *const mp4.Track, ahead: ?usize) void {
    const n = clip.samples.items.len / clip.channels;
    const start, const end = cut(t, clip.rate);
    const from = @min(ahead orelse start, n);
    const spare: usize = @intCast((@as(u64, t.spare) * clip.rate + t.scale / 2) / @max(t.scale, 1));
    const to = @max(from, @min(end, n -| spare));
    const wait: usize = @intFromFloat(@round(@min(t.wait, 600) * @as(f64, @floatFromInt(clip.rate))));
    const c = clip.channels;
    std.mem.copyForwards(i16, clip.samples.items, clip.samples.items[from * c .. to * c]);
    clip.samples.shrinkRetainingCapacity((to - from) * c);
    if (wait > 0) @memset(must(clip.samples.addManyAt(a, 0, wait * c)), 0);
}

/// Muestras sin comprimir, como las guardan algunas cámaras.
fn plain(data: []const u8, t: *const mp4.Track, most: usize) Clip {
    var clip: Clip = .{ .rate = t.rate, .channels = @min(t.channels, 2) };
    if (t.bits != 16 or clip.channels == 0 or t.rate == 0) return .{};
    const big = is(t, "twos");
    const frame = t.channels * 2;
    for (t.samples.items) |s| {
        const own = data[s.from..][0..s.len];
        for (0..own.len / frame) |i| {
            if (clip.samples.items.len / clip.channels > most) break;
            for (0..clip.channels) |c| must(clip.samples.append(a, std.mem.readInt(i16, own[i * frame + c * 2 ..][0..2], if (big) .big else .little)));
        }
    }
    trim(&clip, t, null);
    return clip;
}

/// Un MP3 dentro del vídeo: se juntan sus trozos.
fn layerThree(packets: []const []const u8, most: usize) Clip {
    const all = must(std.mem.concat(a, u8, packets));
    defer a.free(all);
    return mp3.read(all, most);
}
