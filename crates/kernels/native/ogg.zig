//! Los archivos `.ogg` y `.opus`: páginas con trozos de sonido Vorbis u Opus.

const std = @import("std");
const memory = @import("memory.zig");
const listen = @import("listen.zig");
const Clip = @import("mp3.zig").Clip;
const a = memory.a;
const must = memory.must;

pub fn isOne(data: []const u8) bool {
    return std.mem.startsWith(u8, data, "OggS");
}

/// El primer sonido del archivo, hasta `most` muestras por canal. Vacío si no se puede leer.
pub fn read(data: []const u8, most: usize) Clip {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const r = arena.allocator();
    var packets: std.ArrayListUnmanaged([]const u8) = .empty;
    var open: std.ArrayListUnmanaged(u8) = .empty;
    var own: ?u32 = null;
    var end: ?u64 = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, data, at, "OggS")) |from| {
        at = from + 4;
        const p = data[from..];
        if (p.len < 27 or p[4] != 0) continue;
        const count: usize = p[26];
        if (p.len < 27 + count) break;
        const sizes = p[27..][0..count];
        var body = p[27 + count ..];
        const id = std.mem.readInt(u32, p[14..18], .little);
        const flags = p[5];
        if (own == null and flags & 2 != 0) {
            if (std.mem.startsWith(u8, body, "OpusHead") or std.mem.startsWith(u8, body, "\x01vorbis")) own = id;
        } else if (flags & 2 != 0 and packets.items.len > 3) break;
        const mine = own == id;
        // Si no sigue al trozo que estaba a medias, ese se perdió.
        if (mine and flags & 1 == 0) open.clearRetainingCapacity();
        for (sizes) |s| {
            const n = @min(s, body.len);
            if (mine) {
                must(open.appendSlice(r, body[0..n]));
                if (s < 255) {
                    must(packets.append(r, must(r.dupe(u8, open.items))));
                    open.clearRetainingCapacity();
                }
            }
            body = body[n..];
        }
        at = data.len - body.len;
        const now = std.mem.readInt(u64, p[6..14], .little);
        if (mine and now != std.math.maxInt(u64)) end = now;
        if (mine and flags & 4 != 0) break;
    }
    const all = packets.items;
    if (all.len < 3) return .{};
    var skip: usize = 0;
    var clip = if (listen.Head.read(all[0])) |h| blk: {
        if (!std.mem.startsWith(u8, all[0], "OpusHead")) break :blk Clip{};
        skip = h.skip;
        break :blk listen.opus(all[2..], h, most +| h.skip);
    } else listen.vorbis(all[3..], all[0..3].*, most);
    if (clip.channels == 0) return clip;
    // La última página dice cuántas muestras hay: las de más son relleno.
    const n = clip.samples.items.len / clip.channels;
    const to = if (end) |e| @min(n, e) else n;
    const from = @min(skip, to);
    std.mem.copyForwards(i16, clip.samples.items, clip.samples.items[from * clip.channels .. to * clip.channels]);
    clip.samples.shrinkRetainingCapacity((to - from) * clip.channels);
    return clip;
}

const testing = std.testing;

test "una nota en Opus y en Vorbis suena a lo que es, y dañada no se sale" {
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for ([_][]const u8{ @embedFile("voice.opus"), @embedFile("tone.opus"), @embedFile("tone.ogg") }, [_]u32{ 48_000, 48_000, 22_050 }) |data, rate| {
        var clip = read(data, 1 << 20);
        defer clip.samples.deinit(a);
        const all = clip.samples.items;
        try testing.expectEqual([3]usize{ 1, rate, rate * 48 / 100 }, [3]usize{ clip.channels, clip.rate, all.len });
        // Una nota de 440: cruza por cero dos veces cada vez.
        var crossings: usize = 0;
        var loud: f64 = 0;
        for (all[0 .. all.len - 1], all[1..]) |x, y| {
            crossings += @intFromBool((x < 0) != (y < 0));
            loud += @as(f64, @floatFromInt(x)) * @as(f64, @floatFromInt(x));
        }
        try testing.expectApproxEqAbs(0.48 * 880, @as(f64, @floatFromInt(crossings)), 8);
        try testing.expectApproxEqRel(4096.0 / @sqrt(2.0), @sqrt(loud / @as(f64, @floatFromInt(all.len))), 0.1);
        for (0..150) |_| {
            const bad = try testing.allocator.dupe(u8, data);
            defer testing.allocator.free(bad);
            for (0..r.uintLessThan(usize, 12) + 1) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
            var other = read(bad, 1 << 20);
            other.samples.deinit(a);
        }
    }
}
