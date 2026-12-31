//! El sonido Opus, el de casi todos los `.webm`: parte los paquetes en trozos y junta la mitad
//! de la voz con la de la música.

const std = @import("std");
const Range = @import("range.zig").Range;
const Tones = @import("tones.zig").Tones;
const Voice = @import("voice.zig").Voice;
const celt = @import("celt.zig");
const Celt = celt.Celt;

/// Lo más largo que puede ser un paquete: 120 milisegundos.
pub const most = 5760;
/// Cinco milisegundos, lo que dura el paso de una mitad a otra.
const short = 240;
const half = short / 2;

const Mode = enum { none, voice, both, music };

const Kind = struct {
    mode: Mode,
    /// Muestras de cada trozo.
    size: usize,
    khz: usize,
    end: usize,
    channels: usize,

    fn read(top: u8) Kind {
        const n = top >> 3;
        const channels: usize = 1 + (top >> 2 & 1);
        if (n < 12) {
            const i = n >> 2;
            return .{ .mode = .voice, .size = ([4]usize{ 480, 960, 1920, 2880 })[n & 3], .khz = 8 + 4 * @as(usize, i), .end = if (i == 0) 13 else 17, .channels = channels };
        }
        if (n < 16) return .{ .mode = .both, .size = @as(usize, 480) << @intCast(n & 1), .khz = 16, .end = if (n < 14) 19 else 21, .channels = channels };
        return .{ .mode = .music, .size = @as(usize, 120) << @intCast(n & 3), .khz = 0, .end = ([4]usize{ 13, 17, 19, 21 })[(n - 16) >> 2], .channels = channels };
    }
};

pub const Opus = struct {
    tones: [4]Tones,
    voice: Voice = .{},
    music: Celt = .empty,
    last: Mode = .none,
    /// Si el trozo anterior ya traía hecho el paso a la música.
    bridged: bool = false,
    /// Cómo quedó el lector, para comprobar que se leyó todo bien.
    check: u32 = 0,
    heard: [2][heard_size]f32 = @splat(@splat(0)),
    lost: usize = 0,

    const heard_size = 1920;

    pub fn init(gpa: std.mem.Allocator) !Opus {
        var tones: [4]Tones = undefined;
        for (&tones, 0..) |*t, i| {
            errdefer for (tones[0..i]) |*old| old.deinit(gpa);
            t.* = try .init(gpa, @as(usize, 120) << @intCast(i));
        }
        return .{ .tones = tones };
    }

    pub fn deinit(o: *Opus, gpa: std.mem.Allocator) void {
        for (&o.tones) |*t| t.deinit(gpa);
    }

    /// Lee un paquete y devuelve cuántas muestras salieron de cada canal, entre ±32768.
    pub fn decode(o: *Opus, packet: []const u8, out: *[2][most]f32) error{Broken}!usize {
        var rest = packet;
        return o.part(&rest, true, out);
    }

    /// Un paquete que puede ir pegado a otros: si no es el último, dice lo que mide.
    pub fn part(o: *Opus, rest: *[]const u8, last: bool, out: *[2][most]f32) error{Broken}!usize {
        const packet = rest.*;
        if (packet.len == 0) return error.Broken;
        const kind = Kind.read(packet[0]);
        var sizes: [48]usize = undefined;
        var data = packet[1..];
        var fill: usize = 0;
        var count: usize = 1;
        var each = packet[0] & 3 == 2;
        switch (packet[0] & 3) {
            0 => {},
            1, 2 => count = 2,
            else => {
                if (data.len == 0) return error.Broken;
                const top = data[0];
                data = data[1..];
                count = top & 63;
                if (count == 0 or count * kind.size > most) return error.Broken;
                if (top & 64 != 0) {
                    while (true) {
                        if (data.len == 0) return error.Broken;
                        const v = data[0];
                        data = data[1..];
                        fill += if (v == 255) 254 else v;
                        if (v != 255) break;
                    }
                }
                each = top & 128 != 0;
            },
        }
        // Lo que mide cada trozo: el último se deduce, salvo que venga otro paquete detrás.
        var sum: usize = 0;
        if (each) for (sizes[0 .. count - 1]) |*s| {
            s.* = try readSize(&data);
            sum += s.*;
        };
        if (!last) sizes[count - 1] = try readSize(&data) else {
            if (sum + fill > data.len) return error.Broken;
            const left = data.len - sum - fill;
            if (!each and left % count != 0) return error.Broken;
            sizes[count - 1] = if (each) left else left / count;
        }
        if (!each) @memset(sizes[0..count], sizes[count - 1]);
        sum = fill;
        for (sizes[0..count]) |s| {
            if (s > 1275) return error.Broken;
            sum += s;
        }
        if (sum > data.len) return error.Broken;
        rest.* = data[sum..];
        for (0..count) |i| {
            const to = [2][]f32{ out[0][i * kind.size ..][0..kind.size], out[1][i * kind.size ..][0..kind.size] };
            o.frame(data[0..sizes[i]], kind, &to);
            data = data[sizes[i]..];
        }
        return count * kind.size;
    }

    fn readSize(data: *[]const u8) error{Broken}!usize {
        const d = data.*;
        if (d.len == 0) return error.Broken;
        if (d[0] < 252) {
            data.* = d[1..];
            return d[0];
        }
        if (d.len < 2) return error.Broken;
        data.* = d[2..];
        return d[0] + @as(usize, d[1]) * 4;
    }

    /// Rellena un trozo perdido.
    pub fn conceal(o: *Opus, out: *const [2][]f32) void {
        o.guess(out);
        o.lost += out[0].len;
        o.bridged = false;
        o.check = 0;
        o.remember(out);
    }

    fn frame(o: *Opus, data: []const u8, kind: Kind, out: *const [2][]f32) void {
        if (data.len <= 1) return o.conceal(out);
        defer o.remember(out);
        const mode = kind.mode;
        const size = kind.size;
        var r = Range.init(data);
        var end_check: u32 = 0;

        const changed = o.last != .none and if (mode == .music) o.last != .music and !o.bridged else o.last == .music;
        var old: [2][short]f32 = undefined;
        const over = [2][]f32{ old[0][0..@min(short, size)], old[1][0..@min(short, size)] };
        if (changed) o.guess(&over);
        o.lost = 0;

        var talk: [2][2880]i16 = undefined;
        if (mode != .music) {
            if (o.last == .music) o.voice.reset();
            var to = [2][]i16{ talk[0][0..size], talk[1][0..size] };
            o.voice.decode(&r, kind.khz, size / 48, kind.channels, &to);
        }

        // A veces va de regalo un trocito de música para que el cambio no se note.
        var extra: []const u8 = &.{};
        var first = false;
        if (mode != .music and r.told() + 17 + @as(i32, if (mode == .both) 20 else 0) <= 8 * data.len) {
            if (mode == .voice or r.flag(12)) {
                first = r.flag(1);
                const all = data.len;
                const n = if (mode == .both) r.even(256) + 2 else all - @as(usize, @intCast((r.told() + 7) >> 3));
                if (n <= all and (all - n) * 8 >= r.told()) {
                    extra = data[all - n ..];
                    r.data = data[0 .. all - n];
                } else r.data = data[0..0];
            }
        }
        const gift = extra.len > 0;
        var bridge: [2][short]f32 = undefined;
        const to_bridge = [2][]f32{ &bridge[0], &bridge[1] };
        if (gift and first) end_check = o.piece(extra, 1, kind, &to_bridge);

        if (mode != .voice) {
            if (mode != o.last and o.last != .none and !o.bridged) o.music = .empty;
            o.music.decode(&r, &o.tones, @intCast(std.math.log2_int(usize, size / 120)), kind.channels, if (mode == .both) 17 else 0, kind.end, out);
        } else {
            for (out) |x| @memset(x, 0);
            if (o.last == .both and !(gift and first and o.bridged)) _ = o.piece(&.{ 0xFF, 0xFF }, 0, kind, &.{ out[0][0..half], out[1][0..half] });
        }
        if (mode != .music) for (out, &talk) |x, *t| {
            for (x, t[0..size]) |*v, w| v.* += @floatFromInt(w);
        };

        if (gift and !first) {
            o.music = .empty;
            end_check = o.piece(extra, 1, kind, &to_bridge);
            for (out, &bridge) |x, *b| fade(x[size - half ..], b[half..], x[size - half ..]);
        }
        if (gift and first) for (out, &bridge) |x, *b| {
            @memcpy(x[0..half], b[0..half]);
            fade(b[half..], x[half..], x[half..]);
        };
        if (changed and !gift) for (out, &old) |x, *b| {
            if (size >= short) {
                @memcpy(x[0..half], b[0..half]);
                fade(b[half..], x[half..], x[half..]);
            } else fade(b, x, x);
        };
        o.check = r.wide ^ end_check;
        o.last = mode;
        o.bridged = gift and !first;
    }

    /// Un trozo suelto de música.
    fn piece(o: *Opus, data: []const u8, size: u5, kind: Kind, out: *const [2][]f32) u32 {
        var r = Range.init(data);
        o.music.decode(&r, &o.tones, size, kind.channels, 0, kind.end, out);
        return r.wide;
    }

    /// Pasa de `a` a `b` en dos milisegundos y medio.
    fn fade(a: []const f32, b: []const f32, out: []f32) void {
        for (out[0..half], a[0..half], b[0..half], celt.window) |*o, x, y, w| o.* = x + (y - x) * w * w;
    }

    fn remember(o: *Opus, out: *const [2][]f32) void {
        for (&o.heard, out) |*h, x| {
            const n = @min(x.len, heard_size);
            std.mem.copyForwards(f32, h[0 .. heard_size - n], h[n..]);
            @memcpy(h[heard_size - n ..], x[x.len - n ..]);
        }
    }

    /// Cuando falta un trozo se repite lo último, buscando cada cuánto se repetía, y se apaga.
    fn guess(o: *const Opus, out: *const [2][]f32) void {
        const h = &o.heard;
        const look = 480;
        const end = heard_size - look;
        var best: f32 = 0;
        var lag: usize = 960;
        var n: usize = 96;
        while (n <= 960) : (n += 1) {
            var cross: f32 = 0;
            var own: f32 = 1;
            var i: usize = 0;
            while (i < look) : (i += 4) {
                const a = h[0][end + i] + h[1][end + i];
                const b = h[0][end + i - n] + h[1][end + i - n];
                cross += a * b;
                own += b * b;
            }
            if (cross > 0 and cross * cross > best * own) {
                best = cross * cross / own;
                lag = n;
            }
        }
        for (out, h) |x, *from| {
            for (x, 0..) |*v, i| {
                const far = @as(f32, @floatFromInt(o.lost + i)) / 2400;
                v.* = from[heard_size - lag + i % lag] * @max(0, 1 - far);
            }
        }
    }
};
