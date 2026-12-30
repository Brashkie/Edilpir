//! Leer un FLAC y pasarlo a muestras de 16 bits.
//!
//! Cada trozo predice cada muestra con las anteriores y guarda solo lo que falta.

const std = @import("std");
const memory = @import("memory.zig");
const Clip = @import("mp3.zig").Clip;
const a = memory.a;
const must = memory.must;

/// Muestras de un trozo, como mucho.
const largest = 65536;

const Bad = error{Bad};

const Bits = struct {
    data: []const u8,
    /// En bits.
    at: usize = 0,

    fn peek(b: *const Bits) u64 {
        const from = b.at >> 3;
        const left = b.data.len - @min(from, b.data.len);
        if (left >= 8) return std.mem.readInt(u64, b.data[from..][0..8], .big) << @intCast(b.at & 7);
        var last: [8]u8 = @splat(0);
        @memcpy(last[0..left], b.data[b.data.len - left ..]);
        return std.mem.readInt(u64, &last, .big) << @intCast(b.at & 7);
    }

    fn take(b: *Bits, n: u6) Bad!u64 {
        std.debug.assert(n <= 56);
        if (n == 0) return 0;
        if (b.at + n > b.data.len * 8) return error.Bad;
        const x = b.peek() >> @intCast(64 - @as(u7, n));
        b.at += n;
        return x;
    }

    fn signed(b: *Bits, n: u6) Bad!i64 {
        if (n == 0) return 0;
        const up: u6 = @intCast(64 - @as(u7, n));
        return @as(i64, @bitCast(try b.take(n) << up)) >> up;
    }

    /// Ceros hasta el siguiente uno, que también se lee.
    fn zeros(b: *Bits) Bad!u32 {
        var count: u32 = 0;
        while (true) {
            const next = b.peek();
            const here: u32 = @clz(next);
            if (next != 0 and here < 56) {
                b.at += here + 1;
                if (b.at > b.data.len * 8) return error.Bad;
                return count + here;
            }
            b.at += 56;
            count += 56;
            if (b.at >= b.data.len * 8) return error.Bad;
        }
    }

    fn align8(b: *Bits) void {
        b.at = (b.at + 7) & ~@as(usize, 7);
    }
};

const Info = struct { rate: u32, channels: u32, bits: u6, from: usize };

pub fn isOne(data: []const u8) bool {
    return data.len > 4 and std.mem.eql(u8, data[0..4], "fLaC");
}

fn look(data: []const u8) Bad!Info {
    if (!isOne(data)) return error.Bad;
    var at: usize = 4;
    var info: ?Info = null;
    while (true) {
        if (data.len - at < 4) return error.Bad;
        const kind = data[at];
        const size: usize = std.mem.readInt(u24, data[at + 1 ..][0..3], .big);
        at += 4;
        if (size > data.len - at) return error.Bad;
        if (kind & 127 == 0 and size >= 34) {
            const x = std.mem.readInt(u64, data[at + 10 ..][0..8], .big);
            info = .{ .rate = @intCast(x >> 44), .channels = @intCast((x >> 41 & 7) + 1), .bits = @intCast((x >> 36 & 31) + 1), .from = 0 };
        }
        at += size;
        if (kind & 128 != 0) break;
    }
    var i = info orelse return error.Bad;
    if (i.rate < 1000 or i.bits < 4) return error.Bad;
    i.from = at;
    return i;
}

/// Lee el sonido entero, hasta `most` muestras por canal. De más de dos canales se queda con
/// los dos primeros. Un trozo dañado se queda en silencio. Vacío si no hay nada que leer.
pub fn read(data: []const u8, most: usize) Clip {
    var clip: Clip = .{};
    const info = look(data) catch return clip;
    clip.channels = @min(info.channels, 2);
    clip.rate = info.rate;
    const room = must(a.alloc([largest]i64, 8));
    defer a.free(room);
    var b: Bits = .{ .data = data, .at = info.from * 8 };
    while (b.at + 16 <= data.len * 8 and clip.samples.items.len / clip.channels <= most) {
        const from = b.at / 8;
        const n = frame(&b, &info, room) catch {
            // Se busca dónde empieza el siguiente.
            b.at = 8 * (follow(data, from + 1) orelse break);
            continue;
        };
        const kept = must(clip.samples.addManyAsSlice(a, n * clip.channels));
        for (0..clip.channels) |c| for (room[c][0..n], 0..) |x, i| {
            const own = if (info.bits > 16) x >> @intCast(info.bits - 16) else x << @intCast(16 - info.bits);
            kept[i * clip.channels + c] = std.math.lossyCast(i16, own);
        };
    }
    return clip;
}

fn follow(data: []const u8, from: usize) ?usize {
    var at = from;
    while (at + 5 < data.len) : (at += 1) {
        at += std.mem.indexOfScalar(u8, data[at..], 0xFF) orelse return null;
        if (at + 1 < data.len and data[at + 1] & 0xFE == 0xF8) return at;
    }
    return null;
}

/// Un trozo: deja cada canal en `room` y devuelve cuántas muestras tiene.
fn frame(b: *Bits, info: *const Info, room: [][largest]i64) Bad!usize {
    const from = b.at / 8;
    if (try b.take(15) != 0x7FFC) return error.Bad;
    _ = try b.take(1);
    const size = try b.take(4);
    const speed = try b.take(4);
    const layout: u32 = @intCast(try b.take(4));
    _ = try b.take(4);
    // El número del trozo: tantos bytes más como unos lleve delante, menos uno.
    const lead: u8 = @intCast(try b.take(8));
    const more = @clz(~lead);
    if (more == 1 or more > 7) return error.Bad;
    if (more > 1) b.at += 8 * @as(usize, more - 1);
    const n: usize = switch (size) {
        0 => return error.Bad,
        1 => 192,
        2...5 => @as(usize, 576) << @intCast(size - 2),
        6 => try b.take(8) + 1,
        7 => try b.take(16) + 1,
        else => @as(usize, 256) << @intCast(size - 8),
    };
    switch (speed) {
        12 => _ = try b.take(8),
        13, 14 => _ = try b.take(16),
        15 => return error.Bad,
        else => {},
    }
    if (b.at / 8 >= b.data.len or sum(b.data[from .. b.at / 8]) != try b.take(8)) return error.Bad;
    const count = if (layout < 8) layout + 1 else 2;
    if (layout > 10 or count != info.channels) return error.Bad;
    for (0..count) |c| {
        // La diferencia entre los dos canales necesita un bit más.
        const wider = layout == 8 and c == 1 or layout == 9 and c == 0 or layout == 10 and c == 1;
        try part(b, info.bits + @intFromBool(wider), room[c][0..n]);
    }
    b.align8();
    _ = try b.take(16);
    if (layout >= 8) for (room[0][0..n], room[1][0..n]) |*l, *r| switch (layout) {
        8 => r.* = l.* -% r.*,
        9 => l.* = l.* +% r.*,
        else => {
            const middle = l.* *% 2 | (r.* & 1);
            const side = r.*;
            l.* = (middle +% side) >> 1;
            r.* = (middle -% side) >> 1;
        },
    };
    return n;
}

/// Un canal.
fn part(b: *Bits, whole_bits: u6, out: []i64) Bad!void {
    if (try b.take(1) != 0) return error.Bad;
    const kind: u32 = @intCast(try b.take(6));
    // Bits de abajo que siempre son cero.
    const lost = if (try b.take(1) != 0) try b.zeros() + 1 else 0;
    if (lost >= whole_bits) return error.Bad;
    const bits: u6 = @intCast(whole_bits - lost);
    switch (kind) {
        0 => @memset(out, try b.signed(bits)),
        1 => for (out) |*o| {
            o.* = try b.signed(bits);
        },
        8...12 => {
            const order = kind - 8;
            if (order > out.len) return error.Bad;
            for (out[0..order]) |*o| o.* = try b.signed(bits);
            try rest(b, order, out);
            const known = [5][4]i64{ .{ 0, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 2, -1, 0, 0 }, .{ 3, -3, 1, 0 }, .{ 4, -6, 4, -1 } };
            predict(out, known[order][0..order], 0);
        },
        32...63 => {
            const order = kind - 31;
            if (order > out.len) return error.Bad;
            for (out[0..order]) |*o| o.* = try b.signed(bits);
            const exact: u6 = @intCast(try b.take(4) + 1);
            const down = try b.signed(5);
            if (exact == 16 or down < 0) return error.Bad;
            var weights: [32]i64 = undefined;
            for (weights[0..order]) |*w| w.* = try b.signed(exact);
            try rest(b, order, out);
            predict(out, weights[0..order], @intCast(down));
        },
        else => return error.Bad,
    }
    if (lost > 0) for (out) |*o| {
        o.* <<= @intCast(lost);
    };
}

fn predict(out: []i64, weights: []const i64, down: u6) void {
    @setRuntimeSafety(false);
    for (weights.len..out.len) |i| {
        var total: i64 = 0;
        for (weights, 1..) |w, k| total +%= w *% out[i - k];
        // Con datos dañados podría crecer sin parar.
        out[i] = @as(i32, @truncate(out[i] +% (total >> down)));
    }
}

/// Lo que la predicción no acierta.
fn rest(b: *Bits, order: usize, out: []i64) Bad!void {
    const method = try b.take(2);
    if (method > 1) return error.Bad;
    const wide: u6 = if (method == 0) 4 else 5;
    const parts = @as(usize, 1) << @intCast(try b.take(4));
    if (out.len % parts != 0 or out.len / parts < order) return error.Bad;
    var i = order;
    for (0..parts) |p| {
        const end = out.len / parts * (p + 1);
        const low: u6 = @intCast(try b.take(wide));
        if (low == (@as(u6, 1) << @intCast(wide)) - 1) {
            const exact: u6 = @intCast(try b.take(5));
            while (i < end) : (i += 1) out[i] = try b.signed(exact);
        } else while (i < end) : (i += 1) {
            const x = @as(u64, try b.zeros()) << low | try b.take(low);
            out[i] = @as(i64, @intCast(x >> 1)) ^ -@as(i64, @intCast(x & 1));
        }
    }
}

/// Comprobación de la cabecera de un trozo.
fn sum(data: []const u8) u8 {
    var crc: u8 = 0;
    for (data) |byte| {
        crc ^= byte;
        for (0..8) |_| crc = crc << 1 ^ if (crc & 128 != 0) @as(u8, 7) else 0;
    }
    return crc;
}

// ------------------------------------------------------------------- pruebas

test "un FLAC hecho a mano" {
    // Mono, 16 bits, 8000 Hz: un trozo de 192 muestras iguales y otro con una recta.
    var data: std.ArrayListUnmanaged(u8) = .empty;
    defer data.deinit(a);
    must(data.appendSlice(a, "fLaC" ++ [_]u8{ 0x80, 0, 0, 34 } ++ [_]u8{0} ** 10));
    var word: [8]u8 = undefined;
    std.mem.writeInt(u64, &word, 8000 << 44 | 15 << 36 | 384, .big);
    must(data.appendSlice(a, &word));
    must(data.appendNTimes(a, 0, 16));
    for ([2][]const u8{
        // Todas valen 1000.
        &.{ 0x00, 0x03, 0xE8 },
        // Segundo grado: empieza en 0 y 5, y lo demás lo acierta: un solo grupo, todo unos.
        &([_]u8{ 0x14, 0, 0, 0, 5, 0x00, 0x3F } ++ [_]u8{0xFF} ** 23),
    }, 0..) |own, i| {
        const head = [5]u8{ 0xFF, 0xF8, 0x10, 0x08, @intCast(i) };
        must(data.appendSlice(a, &head));
        must(data.append(a, sum(&head)));
        must(data.appendSlice(a, own));
        must(data.appendSlice(a, &.{ 0, 0 }));
    }
    var clip = read(data.items, 1000);
    defer clip.samples.deinit(a);
    try std.testing.expectEqual(384, clip.samples.items.len);
    try std.testing.expect(clip.rate == 8000 and clip.channels == 1);
    for (clip.samples.items, 0..) |x, i| try std.testing.expectEqual(if (i < 192) 1000 else @as(i16, @intCast((i - 192) * 5)), x);
}

test "datos dañados no hacen daño" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    var data: [3000]u8 = undefined;
    for (0..300) |_| {
        r.bytes(&data);
        data[0..8].* = "fLaC".* ++ [_]u8{ 0x80, 0, 0, 34 };
        std.mem.writeInt(u64, data[18..26], 44100 << 44 | 1 << 41 | 15 << 36, .big);
        // Trozos con la cabecera bien, y lo demás como caiga.
        var at: usize = 42;
        while (at + 60 < data.len) : (at += 50) {
            data[at..][0..5].* = .{ 0xFF, 0xF8, 0x10 | r.uintLessThan(u8, 5) << 4, r.uintLessThan(u8, 3) + 8 << 4, 1 };
            data[at + 5] = sum(data[at..][0..5]);
            data[at + 6] = ([4]u8{ 0, 2, 0x14, 0x46 })[r.uintLessThan(usize, 4)];
        }
        var clip = read(&data, 1 << 16);
        clip.samples.deinit(a);
    }
}
