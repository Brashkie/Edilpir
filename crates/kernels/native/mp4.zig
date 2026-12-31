//! Lo que hay dentro de un `.mp4`, un `.mov` o un `.m4a`: dónde está cada imagen y cada trozo
//! de sonido, y cuándo toca. Aquí no se descifra nada.
//!
//! El archivo son cajas dentro de cajas, cada una con su largo y su nombre. Los datos vienen
//! de fuera: todo lo que dicen se comprueba antes de usarlo.

const std = @import("std");
const webm = @import("webm.zig");
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;

pub const Sample = struct {
    from: usize,
    len: usize,
    /// Cuándo se enseña, en las unidades de la pista.
    when: i64,
    /// Si se puede empezar por ella.
    key: bool,
};

pub const Track = struct {
    id: u32 = 0,
    kind: enum { other, image, sound } = .other,
    /// Cómo va: `avc1`, `mp4a`...
    code: [4]u8 = @splat(0),
    /// La cabecera de lo que lo descifra.
    head: []const u8 = &.{},
    /// Partes por segundo.
    scale: u32 = 0,
    samples: List(Sample) = .empty,
    /// Donde empieza y acaba lo que se usa, en esas partes, y lo que se espera antes.
    start: i64 = 0,
    end: i64 = std.math.maxInt(i64),
    wait: f64 = 0,
    /// Lo que sobra al final, en esas partes.
    spare: u32 = 0,
    /// Cuartos de vuelta a la derecha con los que se grabó.
    turns: u2 = 0,
    channels: u32 = 0,
    rate: u32 = 0,
    bits: u32 = 0,

    // Lo que dicen las tablas, hasta juntarlas.
    sizes: []const u8 = &.{},
    chunks: []const u8 = &.{},
    wide_chunks: []const u8 = &.{},
    shares: []const u8 = &.{},
    times: []const u8 = &.{},
    shifts: []const u8 = &.{},
    keys: ?[]const u8 = null,
    edits: []const u8 = &.{},
    /// Lo que vale en un archivo a trozos para lo que no se dice.
    usual: [3]u32 = @splat(0),
    clock: i64 = 0,
};

pub const Film = struct {
    tracks: List(Track) = .empty,
    /// Partes por segundo del conjunto.
    scale: u32 = 1000,

    pub fn first(f: *Film, kind: @FieldType(Track, "kind")) ?*Track {
        for (f.tracks.items) |*t| if (t.kind == kind and t.samples.items.len > 0) return t;
        return null;
    }
};

/// Dos horas a 60 por segundo; el sonido lleva menos trozos que eso.
const most = 2 * 3600 * 60;

fn word(p: []const u8, at: usize) u32 {
    return if (at + 4 <= p.len) std.mem.readInt(u32, p[at..][0..4], .big) else 0;
}
fn half(p: []const u8, at: usize) u16 {
    return if (at + 2 <= p.len) std.mem.readInt(u16, p[at..][0..2], .big) else 0;
}
fn long(p: []const u8, at: usize) u64 {
    return @as(u64, word(p, at)) << 32 | word(p, at + 4);
}

pub fn isOne(data: []const u8) bool {
    if (data.len < 16) return false;
    if (webm.isOne(data)) return true;
    for ([_]*const [4]u8{ "ftyp", "moov", "mdat", "wide", "free", "skip" }) |n| {
        if (std.mem.eql(u8, data[4..8], n)) return true;
    }
    return false;
}

const Box = struct { name: [4]u8, body: []const u8 };

/// Las cajas de una tira, una tras otra.
const Boxes = struct {
    data: []const u8,
    at: usize = 0,

    fn next(b: *Boxes) ?Box {
        const p = b.data[b.at..];
        if (p.len < 8) return null;
        var size: u64 = word(p, 0);
        var head: usize = 8;
        if (size == 1) {
            if (p.len < 16) return null;
            size = long(p, 8);
            head = 16;
        }
        if (size == 0) size = p.len;
        if (size < head) return null;
        // Un vídeo que se dejó a medias dice más de lo que hay.
        const own: usize = @intCast(@min(size, p.len));
        b.at += own;
        return .{ .name = p[4..8].*, .body = p[head..own] };
    }
};

fn find(data: []const u8, name: *const [4]u8) ?[]const u8 {
    var all: Boxes = .{ .data = data };
    while (all.next()) |b| if (std.mem.eql(u8, &b.name, name)) return b.body;
    return null;
}

pub fn read(a: Allocator, data: []const u8) Allocator.Error!Film {
    if (webm.isOne(data)) return webm.read(a, data);
    var f: Film = .{};
    var all: Boxes = .{ .data = data };
    while (all.next()) |b| {
        const from = @intFromPtr(b.body.ptr) - @intFromPtr(data.ptr);
        if (std.mem.eql(u8, &b.name, "moov")) {
            if (f.tracks.items.len > 0) continue;
            try readMovie(a, &f, b.body, data);
        } else if (std.mem.eql(u8, &b.name, "moof")) {
            // El sitio se cuenta desde el principio de esta caja.
            try readPiece(a, &f, b.body, from - 8, data);
        }
    }
    return f;
}

fn readMovie(a: Allocator, f: *Film, body: []const u8, data: []const u8) Allocator.Error!void {
    if (find(body, "mvhd")) |h| f.scale = @max(1, word(h, if (h.len > 0 and h[0] == 1) 20 else 12));
    var all: Boxes = .{ .data = body };
    while (all.next()) |b| {
        if (!std.mem.eql(u8, &b.name, "trak") or f.tracks.items.len == 32) continue;
        var t: Track = .{};
        readTrack(&t, b.body);
        if (t.scale == 0) continue;
        edit(&t, f.scale);
        try gather(a, &t, data);
        try f.tracks.append(a, t);
    }
    const more = find(body, "mvex") orelse return;
    all = .{ .data = more };
    while (all.next()) |b| if (std.mem.eql(u8, &b.name, "trex")) {
        for (f.tracks.items) |*t| if (t.id == word(b.body, 4)) {
            t.usual = .{ word(b.body, 12), word(b.body, 16), word(b.body, 20) };
        };
    };
}

fn readTrack(t: *Track, body: []const u8) void {
    if (find(body, "tkhd")) |h| {
        const by: usize = if (h.len > 0 and h[0] == 1) 12 else 0;
        t.id = word(h, 12 + by * 2 / 3);
        const m = 40 + by;
        const x: i32 = @bitCast(word(h, m));
        const y: i32 = @bitCast(word(h, m + 4));
        t.turns = if (x > 0 and @abs(x) >= @abs(y)) 0 else if (y > 0 and @abs(y) > @abs(x)) 1 else if (x < 0 and @abs(x) >= @abs(y)) 2 else if (y < 0) 3 else 0;
    }
    if (find(body, "edts")) |e| t.edits = find(e, "elst") orelse &.{};
    const media = find(body, "mdia") orelse return;
    const clock = find(media, "mdhd") orelse return;
    t.scale = word(clock, if (clock.len > 0 and clock[0] == 1) 20 else 12);
    const who = find(media, "hdlr") orelse return;
    if (who.len < 12) return;
    t.kind = if (std.mem.eql(u8, who[8..12], "vide")) .image else if (std.mem.eql(u8, who[8..12], "soun")) .sound else .other;
    const table = find(find(media, "minf") orelse return, "stbl") orelse return;
    var all: Boxes = .{ .data = table };
    while (all.next()) |b| {
        const eql = std.mem.eql;
        if (b.body.len < 8) continue;
        if (eql(u8, &b.name, "stsd")) readKind(t, b.body[8..]);
        if (eql(u8, &b.name, "stsz")) t.sizes = b.body[4..];
        if (eql(u8, &b.name, "stco")) t.chunks = b.body[8..];
        if (eql(u8, &b.name, "co64")) t.wide_chunks = b.body[8..];
        if (eql(u8, &b.name, "stsc")) t.shares = b.body[8..];
        if (eql(u8, &b.name, "stts")) t.times = b.body[8..];
        if (eql(u8, &b.name, "ctts")) t.shifts = b.body[8..];
        if (eql(u8, &b.name, "stss")) t.keys = b.body[8..];
    }
}

fn readKind(t: *Track, body: []const u8) void {
    var all: Boxes = .{ .data = body };
    const own = all.next() orelse return;
    t.code = own.name;
    if (t.kind == .image) {
        if (own.body.len > 78) t.head = find(own.body[78..], "avcC") orelse find(own.body[78..], "hvcC") orelse find(own.body[78..], "vpcC") orelse find(own.body[78..], "av1C") orelse &.{};
        return;
    }
    if (t.kind != .sound or own.body.len < 28) return;
    t.channels = half(own.body, 16);
    t.bits = half(own.body, 18);
    t.rate = word(own.body, 24) >> 16;
    // Los de la casa de la manzana traen más datos antes de las cajas.
    var skip: usize = switch (half(own.body, 8)) {
        1 => 44,
        2 => 64,
        else => 28,
    };
    if (skip == 64 and own.body.len >= 64) {
        const real: f64 = @bitCast(long(own.body, 32));
        if (real >= 1 and real <= 768_000) t.rate = @intFromFloat(real);
        t.channels = word(own.body, 40);
        t.bits = word(own.body, 48);
    }
    skip = @min(skip, own.body.len);
    const inside = own.body[skip..];
    t.head = find(inside, "esds") orelse find(inside, "dOps") orelse if (find(inside, "wave")) |w| find(w, "esds") orelse &.{} else &.{};
}

/// Lo que se recortó sin borrar del archivo.
fn edit(t: *Track, scale: u32) void {
    const e = t.edits;
    if (e.len < 8) return;
    const wide = e[0] == 1;
    const n = @min(word(e, 4), 1000);
    const size: usize = if (wide) 20 else 12;
    for (0..n) |i| {
        const at = 8 + i * size;
        if (at + size > e.len) return;
        const long_: i64 = if (wide) @bitCast(long(e, at)) else word(e, at);
        const from: i64 = if (wide) @bitCast(long(e, at + 8)) else @as(i32, @bitCast(word(e, at + 4)));
        const seconds = @as(f64, @floatFromInt(long_)) / @as(f64, @floatFromInt(scale));
        if (from < 0) {
            t.wait += std.math.clamp(seconds, 0, 86400);
            continue;
        }
        t.start = @min(from, std.math.maxInt(i64) / 4);
        // Con varios recortes se usa hasta donde llega el primero.
        if (seconds > 0 and seconds < 1e6) t.end = t.start + @as(i64, @intFromFloat(@ceil(seconds * @as(f64, @floatFromInt(t.scale)))));
        return;
    }
}

/// Las tablas dicen cuántas van en cada montón y dónde está cada montón.
fn gather(a: Allocator, t: *Track, data: []const u8) Allocator.Error!void {
    const same = word(t.sizes, 0);
    const total: usize = @min(word(t.sizes, 4), most * 4);
    const wide = t.wide_chunks.len > 0;
    const chunks: usize = if (wide) t.wide_chunks.len / 8 else t.chunks.len / 4;
    var time: struct { row: usize = 0, left: u32 = 0, by: u32 = 0 } = .{};
    var shift: struct { row: usize = 0, left: u32 = 0, by: i32 = 0 } = .{};
    var clock: i64 = 0;
    var row: usize = 0;
    var n: usize = 0;
    var next_key: usize = 0;
    // El sonido sin comprimir viene muestra a muestra: así saldrían demasiadas.
    const plain = t.kind == .sound and same > 0 and same < 64 and isPlain(t.code);
    for (0..chunks) |c| {
        while (row + 1 < t.shares.len / 12 and word(t.shares, (row + 1) * 12) <= c + 1) row += 1;
        var at: usize = std.math.cast(usize, if (wide) long(t.wide_chunks, c * 8) else word(t.chunks, c * 4)) orelse return;
        const many = word(t.shares, row * 12 + 4);
        if (plain) {
            const frame = @max(1, t.channels * t.bits / 8);
            const count: usize = @min(many, total - n);
            if (count == 0 or at >= data.len) return;
            try t.samples.append(a, .{ .from = at, .len = @min(count * frame, data.len - at), .when = @intCast(n), .key = true });
            n += count;
            continue;
        }
        for (0..@min(many, total - n)) |_| {
            const size: usize = if (same != 0) same else word(t.sizes, 8 + n * 4);
            while (time.left == 0 and time.row < t.times.len / 8) : (time.row += 1) {
                time.left = word(t.times, time.row * 8);
                time.by = word(t.times, time.row * 8 + 4);
            }
            while (shift.left == 0 and shift.row < t.shifts.len / 8) : (shift.row += 1) {
                shift.left = word(t.shifts, shift.row * 8);
                shift.by = @bitCast(word(t.shifts, shift.row * 8 + 4));
            }
            // Lo que no ha llegado a grabarse no está.
            if (at >= data.len) return;
            var key = true;
            if (t.keys) |k| {
                while (next_key < k.len / 4 and word(k, next_key * 4) < n + 1) next_key += 1;
                key = next_key < k.len / 4 and word(k, next_key * 4) == n + 1;
            }
            try t.samples.append(a, .{ .from = at, .len = @min(size, data.len - at), .when = clock + shift.by, .key = key });
            clock += time.by;
            time.left -|= 1;
            if (shift.left > 0) shift.left -= 1;
            if (shift.left == 0 and shift.row >= t.shifts.len / 8) shift.by = 0;
            at += size;
            n += 1;
        }
        if (n >= total) return;
    }
}

pub fn isPlain(code: [4]u8) bool {
    for ([_]*const [4]u8{ "sowt", "twos", "lpcm" }) |c| if (std.mem.eql(u8, &code, c)) return true;
    return false;
}

/// Un trozo de los archivos que se graban a trozos.
fn readPiece(a: Allocator, f: *Film, body: []const u8, base: usize, data: []const u8) Allocator.Error!void {
    var all: Boxes = .{ .data = body };
    var last = base;
    while (all.next()) |b| {
        if (!std.mem.eql(u8, &b.name, "traf")) continue;
        const h = find(b.body, "tfhd") orelse continue;
        const t = for (f.tracks.items) |*t| {
            if (t.id == word(h, 4)) break t;
        } else continue;
        const flags = word(h, 0);
        var at: usize = 8;
        var from: usize = last;
        if (flags & 1 != 0) {
            from = std.math.cast(usize, long(h, at)) orelse continue;
            at += 8;
        } else if (flags & 0x20000 != 0) from = base;
        if (flags & 2 != 0) at += 4;
        var usual = t.usual;
        for (&usual, [3]u32{ 8, 0x10, 0x20 }) |*u, bit| if (flags & bit != 0) {
            u.* = word(h, at);
            at += 4;
        };
        if (find(b.body, "tfdt")) |c| t.clock = if (c.len > 0 and c[0] == 1) @bitCast(long(c, 4) & std.math.maxInt(i64) >> 1) else word(c, 4);
        var runs: Boxes = .{ .data = b.body };
        var to = from;
        while (runs.next()) |r| {
            if (!std.mem.eql(u8, &r.name, "trun")) continue;
            const has = word(r.body, 0);
            var p: usize = 8;
            if (has & 1 != 0) {
                const by: i32 = @bitCast(word(r.body, p));
                to = if (by < 0) from -| @abs(by) else from +| @abs(by);
                p += 4;
            }
            var first: ?u32 = null;
            if (has & 4 != 0) {
                first = word(r.body, p);
                p += 4;
            }
            for (0..word(r.body, 4)) |i| {
                if (t.samples.items.len >= most * 4) return;
                var own = [4]u32{ usual[0], usual[1], if (i == 0) first orelse usual[2] else usual[2], 0 };
                for (&own, [4]u32{ 0x100, 0x200, 0x400, 0x800 }) |*o, bit| if (has & bit != 0) {
                    if (p + 4 > r.body.len) return;
                    o.* = word(r.body, p);
                    p += 4;
                };
                if (to >= data.len) return;
                const shift: i32 = @bitCast(own[3]);
                try t.samples.append(a, .{ .from = to, .len = @min(own[1], data.len - to), .when = t.clock +| shift, .key = own[2] & 0x10000 == 0 });
                t.clock +|= own[0];
                to +|= own[1];
            }
        }
        last = to;
    }
}
