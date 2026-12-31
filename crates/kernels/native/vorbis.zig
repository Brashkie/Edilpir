//! El sonido Vorbis, el de los `.webm` de antes y los `.ogg`.
//!
//! Cada trozo va en tonos. De cada canal se guarda la silueta —una línea quebrada— y aparte el
//! detalle, que se saca de unos libros de códigos que trae el propio archivo en la cabecera.

const std = @import("std");
const Tones = @import("tones.zig").Tones;

const Broken = error{ Broken, OutOfMemory };

/// Bits del más bajo al más alto. Pasado el final, ceros, y se apunta.
const Bits = struct {
    data: []const u8,
    at: usize = 0,

    fn peek(b: *const Bits) u32 {
        const byte = b.at >> 3;
        var room: [8]u8 = @splat(0);
        const word = if (byte + 8 <= b.data.len) b.data[byte..][0..8] else blk: {
            if (byte < b.data.len) @memcpy(room[0 .. b.data.len - byte], b.data[byte..]);
            break :blk &room;
        };
        return @truncate(std.mem.readInt(u64, word, .little) >> @intCast(b.at & 7));
    }

    fn get(b: *Bits, n: u6) u32 {
        const v: u64 = b.peek();
        b.at += n;
        return @truncate(v & (@as(u64, 1) << n) - 1);
    }

    fn flag(b: *Bits) bool {
        return b.get(1) == 1;
    }

    fn over(b: *const Bits) bool {
        return b.at > b.data.len * 8;
    }
};

/// Cuántos bits hacen falta para escribir `v`.
fn width(v: usize) u6 {
    return @intCast(@bitSizeOf(usize) - @clz(v));
}

const Book = struct {
    size: usize,
    /// Los códigos cortos, de una vez: el valor y cuántos bits ocupa.
    quick: []Quick = &.{},
    quick_bits: u5 = 0,
    /// Los largos, en orden.
    long: []Long = &.{},
    /// Lo que vale cada código, si es un vector.
    values: []f32 = &.{},

    const Quick = packed struct { value: u24, len: u8 };
    const Long = struct { code: u32, value: u24, len: u8 };

    fn read(gpa: std.mem.Allocator, b: *Bits) Broken!Book {
        if (b.get(24) != 0x564342) return error.Broken;
        const size = b.get(16);
        const count = b.get(24);
        // Cada código gasta al menos un bit de la cabecera, salvo si van en orden.
        if (size == 0 or count == 0 or count > 1 << 20) return error.Broken;
        const lens = try gpa.alloc(u8, count);
        if (!b.flag()) {
            const gaps = b.flag();
            for (lens) |*l| l.* = if (gaps and !b.flag()) 0 else @intCast(b.get(5) + 1);
        } else {
            var len = b.get(5) + 1;
            var at: usize = 0;
            while (at < count) : (len += 1) {
                const n = b.get(width(count - at));
                if (n > count - at or len > 32) return error.Broken;
                @memset(lens[at..][0..n], @intCast(len));
                at += n;
            }
        }
        if (b.over()) return error.Broken;
        var k: Book = .{ .size = size };
        try k.order(gpa, lens);

        const kind = b.get(4);
        if (kind > 2) return error.Broken;
        if (kind > 0) {
            const least = real(b.get(32));
            const step = real(b.get(32));
            const bits: u6 = @intCast(b.get(4) + 1);
            const summed = b.flag();
            const all = std.math.mul(usize, count, size) catch return error.Broken;
            if (all > 1 << 22) return error.Broken;
            var each: usize = all;
            if (kind == 1) {
                each = 1;
                while (fits(each + 1, size, count)) each += 1;
            }
            if (each * bits > b.data.len * 8) return error.Broken;
            const parts = try gpa.alloc(f32, each);
            for (parts) |*p| p.* = @floatFromInt(b.get(bits));
            k.values = try gpa.alloc(f32, all);
            for (0..count) |i| {
                var last: f32 = 0;
                var rest = i;
                for (k.values[i * size ..][0..size], 0..) |*v, d| {
                    const p = if (kind == 1) parts[rest % each] else parts[i * size + d];
                    rest /= each;
                    v.* = p * step + least + last;
                    if (summed) last = v.*;
                }
            }
        }
        if (b.over()) return error.Broken;
        return k;
    }

    fn fits(base: usize, size: usize, count: usize) bool {
        var v: usize = 1;
        for (0..size) |_| {
            v *= base;
            if (v > count) return false;
        }
        return true;
    }

    fn real(v: u32) f32 {
        const part: f32 = @floatFromInt(v & 0x1FFFFF);
        const by = std.math.ldexp(part, @as(i32, @intCast(v >> 21 & 0x3FF)) - 788);
        return if (v >> 31 == 1) -by else by;
    }

    /// Reparte los códigos: a cada uno, el primero libre de su largo.
    fn order(k: *Book, gpa: std.mem.Allocator, lens: []const u8) Broken!void {
        var top: u8 = 0;
        var used: usize = 0;
        var many: usize = 0;
        for (lens) |l| {
            top = @max(top, l);
            used += @intFromBool(l > 0);
            many += @intFromBool(l > 10);
        }
        if (used == 0) return;
        k.quick_bits = @intCast(@min(top, 10));
        k.quick = try gpa.alloc(Quick, @as(usize, 1) << k.quick_bits);
        @memset(k.quick, .{ .value = 0, .len = 0 });
        k.long = try gpa.alloc(Long, many);
        var free: [33]u64 = @splat(0);
        var at: usize = 0;
        var first = true;
        for (lens, 0..) |l, i| {
            if (l == 0) continue;
            var code: u64 = 0;
            if (first) {
                first = false;
                for (1..@as(usize, l) + 1) |n| free[n] = @as(u64, 1) << @intCast(32 - n);
            } else {
                // `free[n]` es el hueco libre de largo `n`; cero, que no hay.
                var n: usize = l;
                while (n > 0 and free[n] == 0) n -= 1;
                if (n == 0) return error.Broken;
                code = free[n];
                free[n] = 0;
                for (n + 1..@as(usize, l) + 1) |m| free[m] = code + (@as(u64, 1) << @intCast(32 - m));
            }
            const own: u32 = @intCast(code);
            if (l > 10) {
                k.long[at] = .{ .code = own, .value = @intCast(i), .len = l };
                at += 1;
            } else {
                var to: usize = @bitReverse(own);
                while (to < k.quick.len) : (to += @as(usize, 1) << @intCast(l)) k.quick[to] = .{ .value = @intCast(i), .len = l };
            }
        }
        // Un libro de un solo código vale con cualquier bit.
        if (used == 1 and top == 1) k.quick[1] = k.quick[0];
        std.mem.sort(Long, k.long, {}, struct {
            fn less(_: void, x: Long, y: Long) bool {
                return x.code < y.code;
            }
        }.less);
    }

    fn next(k: *const Book, b: *Bits) ?usize {
        if (k.quick.len == 0) return null;
        const word = b.peek();
        const q = k.quick[word & (k.quick.len - 1)];
        if (q.len > 0) {
            b.at += q.len;
            return if (b.over()) null else q.value;
        }
        const code = @bitReverse(word);
        var from: usize = 0;
        var to = k.long.len;
        while (from < to) {
            const middle = (from + to) / 2;
            if (k.long[middle].code <= code) from = middle + 1 else to = middle;
        }
        if (from == 0) return null;
        const l = k.long[from - 1];
        if (code - l.code >= @as(u64, 1) << @intCast(32 - @as(u6, @intCast(l.len)))) return null;
        b.at += l.len;
        return if (b.over()) null else l.value;
    }

    fn vector(k: *const Book, b: *Bits) ?[]const f32 {
        const i = k.next(b) orelse return null;
        return k.values[i * k.size ..][0..k.size];
    }
};

/// La silueta hecha de rectas.
const Line = struct {
    groups: []u8,
    kinds: [16]Kind,
    step: u5,
    x: []u16,
    /// Los puntos por orden, y los vecinos de cada uno entre los anteriores.
    sorted: []u8,
    beside: [][2]u8,

    const Kind = struct { size: u8 = 0, bits: u3 = 0, main: u8 = 0, books: [8]?u8 = @splat(null) };

    fn read(gpa: std.mem.Allocator, b: *Bits, books: usize) Broken!Line {
        var l: Line = undefined;
        l.kinds = @splat(.{});
        l.groups = try gpa.alloc(u8, b.get(5));
        var kinds: usize = 0;
        for (l.groups) |*g| {
            g.* = @intCast(b.get(4));
            kinds = @max(kinds, @as(usize, g.*) + 1);
        }
        for (l.kinds[0..kinds]) |*k| {
            k.size = @intCast(b.get(3) + 1);
            k.bits = @intCast(b.get(2));
            if (k.bits > 0) {
                k.main = @intCast(b.get(8));
                if (k.main >= books) return error.Broken;
            }
            for (k.books[0 .. @as(usize, 1) << k.bits]) |*o| {
                const v = b.get(8);
                if (v > books) return error.Broken;
                o.* = if (v == 0) null else @intCast(v - 1);
            }
        }
        l.step = @intCast(b.get(2) + 1);
        const bits: u6 = @intCast(b.get(4));
        var count: usize = 2;
        for (l.groups) |g| count += l.kinds[g].size;
        if (count > 65) return error.Broken;
        l.x = try gpa.alloc(u16, count);
        l.x[0] = 0;
        l.x[1] = @as(u16, 1) << @intCast(bits);
        for (l.x[2..]) |*x| x.* = @intCast(b.get(bits));
        l.sorted = try gpa.alloc(u8, count);
        for (l.sorted, 0..) |*s, i| s.* = @intCast(i);
        std.mem.sort(u8, l.sorted, l.x, struct {
            fn less(x: []u16, i: u8, j: u8) bool {
                return x[i] < x[j];
            }
        }.less);
        for (l.sorted[1..], l.sorted[0 .. count - 1]) |i, j| if (l.x[i] == l.x[j]) return error.Broken;
        l.beside = try gpa.alloc([2]u8, count);
        for (2..count) |i| {
            var low: usize = 0;
            var high: usize = 1;
            for (0..i) |j| {
                if (l.x[j] < l.x[i] and l.x[j] > l.x[low]) low = j;
                if (l.x[j] > l.x[i] and l.x[j] < l.x[high]) high = j;
            }
            l.beside[i] = .{ @intCast(low), @intCast(high) };
        }
        return l;
    }

    fn at(x0: i32, y0: i32, x1: i32, y1: i32, x: i32) i32 {
        return y0 + @divTrunc((y1 - y0) * (x - x0), x1 - x0);
    }

    /// Falso si el canal va callado.
    fn decode(l: *const Line, b: *Bits, books: []const Book, out: []f32) bool {
        if (!b.flag()) return false;
        const range = ([4]i32{ 256, 128, 86, 64 })[l.step - 1];
        var y: [65]i32 = @splat(0);
        const bits = width(@intCast(range - 1));
        y[0] = @intCast(b.get(bits));
        y[1] = @intCast(b.get(bits));
        var i: usize = 2;
        for (l.groups) |g| {
            const k = &l.kinds[g];
            var which = if (k.bits > 0) books[k.main].next(b) orelse return false else 0;
            for (0..k.size) |_| {
                if (k.books[which & (@as(usize, 1) << k.bits) - 1]) |own| y[i] = @intCast(books[own].next(b) orelse return false);
                which >>= k.bits;
                i += 1;
            }
        }
        if (b.over()) return false;
        var used: [65]bool = @splat(false);
        used[0] = true;
        used[1] = true;
        for (2..l.x.len) |n| {
            const low, const high = l.beside[n];
            const guess = at(l.x[low], y[low], l.x[high], y[high], l.x[n]);
            const v = y[n];
            const up = range - guess;
            y[n] = guess;
            if (v == 0) continue;
            used[low] = true;
            used[high] = true;
            used[n] = true;
            y[n] = if (v >= 2 * @min(up, guess))
                (if (up > guess) v else range - v - 1)
            else if (v & 1 == 1) guess - @divTrunc(v + 1, 2) else guess + @divTrunc(v, 2);
            y[n] = std.math.clamp(y[n], 0, range - 1);
        }
        var x0: usize = 0;
        var y0: i32 = y[0] * l.step;
        for (l.sorted[1..]) |n| if (used[n]) {
            const x1 = l.x[n];
            const y1 = y[n] * l.step;
            draw(out, x0, y0, x1, y1);
            x0 = x1;
            y0 = y1;
        };
        if (x0 < out.len) for (out[x0..]) |*o| {
            o.* *= loud[@intCast(std.math.clamp(y0, 0, 255))];
        };
        return true;
    }

    /// Una recta en enteros, sin dividir en cada paso.
    fn draw(out: []f32, x0: usize, y0: i32, x1: usize, y1: i32) void {
        const long: i32 = @intCast(x1 - x0);
        const base = @divTrunc(y1 - y0, long);
        const rest: i32 = @intCast(@abs(y1 - y0) - @abs(base) * @as(u32, @intCast(long)));
        const way: i32 = if (y1 < y0) -1 else 1;
        var y = y0;
        var err: i32 = 0;
        for (out[@min(x0, out.len)..@min(x1, out.len)]) |*o| {
            o.* *= loud[@intCast(std.math.clamp(y, 0, 255))];
            y += base;
            err += rest;
            if (err >= long) {
                err -= long;
                y += way;
            }
        }
    }
};

/// Lo fuerte que suena cada altura de la silueta: 140 decibelios en 256 pasos.
const loud: [256]f32 = blk: {
    @setEvalBranchQuota(100000);
    var t: [256]f32 = undefined;
    for (&t, 0..) |*v, i| v.* = @floatCast(@exp((@as(f64, @floatFromInt(i)) - 255) * 0.546875 / 20 * std.math.ln10));
    break :blk t;
};

/// La silueta de los archivos más antiguos: una curva con pocos números.
const Curve = struct {
    order: usize,
    rate: f64,
    map: usize,
    bits: u6,
    offset: f64,
    books: []u8,

    fn read(gpa: std.mem.Allocator, b: *Bits, books: []const Book) Broken!Curve {
        var c: Curve = undefined;
        c.order = b.get(8);
        c.rate = @floatFromInt(b.get(16));
        c.map = b.get(16);
        c.bits = @intCast(b.get(6));
        c.offset = @floatFromInt(b.get(8));
        c.books = try gpa.alloc(u8, b.get(4) + 1);
        for (c.books) |*k| {
            k.* = @intCast(b.get(8));
            if (k.* >= books.len or books[k.*].values.len == 0) return error.Broken;
        }
        if (c.order == 0 or c.rate == 0 or c.map == 0 or c.bits > 32) return error.Broken;
        return c;
    }

    fn bark(x: f64) f64 {
        return 13.1 * std.math.atan(0.00074 * x) + 2.24 * std.math.atan(0.0000000185 * x * x) + 0.0001 * x;
    }

    fn decode(c: *const Curve, b: *Bits, books: []const Book, out: []f32) bool {
        const force = b.get(c.bits);
        if (force == 0) return false;
        const which = b.get(width(c.books.len));
        if (which >= c.books.len) return false;
        const book = &books[c.books[which]];
        var points: [256]f64 = undefined;
        var n: usize = 0;
        var last: f64 = 0;
        while (n < c.order) {
            const v = book.vector(b) orelse return false;
            const from = last;
            for (v) |x| {
                last = from + x;
                if (n < c.order) points[n] = 2 * @cos(last);
                n += 1;
            }
        }
        const map: f64 = @floatFromInt(c.map);
        const size: f64 = @floatFromInt(out.len);
        const top: f64 = @floatFromInt((@as(u64, 1) << c.bits) - 1);
        const odd = c.order & 1 == 1;
        var before: f64 = -1;
        var by: f32 = 0;
        for (out, 0..) |*o, i| {
            const at = @min(map - 1, @floor(bark(c.rate * @as(f64, @floatFromInt(i)) / (2 * size)) * map / bark(c.rate / 2)));
            if (at != before) {
                before = at;
                const w = 2 * @cos(std.math.pi * at / map);
                var p: f64 = 0.5;
                var q: f64 = 0.5;
                for (points[0..c.order], 0..) |x, j| if (j & 1 == 1) {
                    p *= x - w;
                } else {
                    q *= x - w;
                };
                p *= p * if (odd) 4 - w * w else 2 - w;
                q *= q * if (odd) 1 else 2 + w;
                const f: f64 = @floatFromInt(force);
                by = @floatCast(@exp(0.11512925 * (f * c.offset / (top * @sqrt(@max(p + q, 1e-30))) - c.offset)));
            }
            o.* *= by;
        }
        return true;
    }
};

const Floor = union(enum) { curve: Curve, line: Line };

/// El detalle.
const Rest = struct {
    kind: u2,
    from: usize,
    to: usize,
    each: usize,
    main: *const Book,
    books: [][8]?u8,

    fn read(gpa: std.mem.Allocator, b: *Bits, books: []const Book) Broken!Rest {
        const kind = b.get(16);
        if (kind > 2) return error.Broken;
        var r: Rest = undefined;
        r.kind = @intCast(kind);
        r.from = b.get(24);
        r.to = b.get(24);
        r.each = b.get(24) + 1;
        r.books = try gpa.alloc([8]?u8, b.get(6) + 1);
        const main = b.get(8);
        if (main >= books.len or r.to < r.from) return error.Broken;
        r.main = &books[main];
        var marks: [64]u32 = undefined;
        for (marks[0..r.books.len]) |*m| {
            m.* = b.get(3);
            if (b.flag()) m.* |= b.get(5) << 3;
        }
        for (r.books, marks[0..r.books.len]) |*own, m| for (own, 0..) |*o, i| {
            o.* = null;
            if (m >> @intCast(i) & 1 == 0) continue;
            const v = b.get(8);
            if (v >= books.len or books[v].values.len == 0) return error.Broken;
            o.* = @intCast(v);
        };
        return r;
    }

    fn decode(r: *const Rest, gpa: std.mem.Allocator, b: *Bits, books: []const Book, all: []const []f32, silent: []const bool) !void {
        const n = all[0].len;
        // En el tipo 2 los canales van entrelazados, como si fueran uno.
        const mixed = r.kind == 2;
        if (mixed and std.mem.allEqual(bool, silent, true)) return;
        const rows = if (mixed) 1 else all.len;
        const size = if (mixed) n * all.len else n;
        const from = @min(r.from, size);
        const parts = (@min(r.to, size) - from) / r.each;
        if (parts == 0) return;
        const step = r.main.size;
        const marks = try gpa.alloc(u8, rows * (parts + step));
        defer gpa.free(marks);
        for (0..8) |pass| {
            var at: usize = 0;
            while (at < parts) : (at += step) {
                if (pass == 0) for (0..rows) |j| if (mixed or !silent[j]) {
                    var v = r.main.next(b) orelse return;
                    for (0..step) |i| {
                        marks[j * (parts + step) + at + step - 1 - i] = @intCast(v % r.books.len);
                        v /= r.books.len;
                    }
                };
                for (at..@min(at + step, parts)) |p| for (0..rows) |j| if (mixed or !silent[j]) {
                    const own = r.books[marks[j * (parts + step) + p]][pass] orelse continue;
                    const book = &books[own];
                    const to = from + p * r.each;
                    if (mixed) {
                        if (!many(book, b, all, to, r.each)) return;
                    } else if (!single(book, b, all[j][to..][0..r.each], r.kind == 0)) return;
                };
            }
        }
    }

    fn single(book: *const Book, b: *Bits, out: []f32, apart: bool) bool {
        if (apart) {
            const step = out.len / book.size;
            for (0..step) |i| {
                const v = book.vector(b) orelse return false;
                for (v, 0..) |x, d| out[i + d * step] += x;
            }
            return true;
        }
        var i: usize = 0;
        while (i < out.len) : (i += book.size) {
            const v = book.vector(b) orelse return false;
            const n = @min(v.len, out.len - i);
            for (out[i..][0..n], v[0..n]) |*o, x| o.* += x;
        }
        return true;
    }

    fn many(book: *const Book, b: *Bits, all: []const []f32, from: usize, count: usize) bool {
        var c = from % all.len;
        var i = from / all.len;
        var left = count;
        while (left > 0) {
            const v = book.vector(b) orelse return false;
            for (v[0..@min(v.len, left)]) |x| {
                all[c][i] += x;
                c += 1;
                if (c == all.len) {
                    c = 0;
                    i += 1;
                }
            }
            left -|= v.len;
        }
        return true;
    }
};

const Mapping = struct {
    pairs: [][2]u8,
    /// Qué reparto usa cada canal.
    share: []u8,
    floors: [16]u8 = @splat(0),
    rests: [16]u8 = @splat(0),
    count: usize = 1,
};

pub const Vorbis = struct {
    arena: std.heap.ArenaAllocator,
    channels: usize,
    rate: u32,
    sizes: [2]usize,
    books: []Book,
    floors: []Floor,
    rests: []Rest,
    maps: []Mapping,
    modes: []struct { long: bool, map: u8 },
    tones: [2]Tones,
    /// La mitad que suena de cada pendiente: corta y larga.
    slopes: [2][]f32,
    lines: [][]f32,
    tails: [][]f32,
    /// Lo que mide la mitad que quedó pendiente.
    pending: usize = 0,
    half: []f32,
    room: []f32,

    /// `heads` son las tres cabeceras.
    pub fn init(gpa: std.mem.Allocator, heads: [3][]const u8) Broken!Vorbis {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        for (heads, [3]u8{ 1, 3, 5 }) |h, k| {
            if (h.len < 7 or h[0] != k or !std.mem.eql(u8, h[1..7], "vorbis")) return error.Broken;
        }
        var v: Vorbis = undefined;
        v.pending = 0;
        {
            var b: Bits = .{ .data = heads[0][7..] };
            if (b.get(32) != 0) return error.Broken;
            v.channels = b.get(8);
            v.rate = b.get(32);
            b.at += 96;
            const small, const big = .{ b.get(4), b.get(4) };
            if (v.channels == 0 or v.channels > 8 or v.rate == 0 or small < 6 or big > 13 or small > big or !b.flag()) return error.Broken;
            v.sizes = .{ @as(usize, 1) << @intCast(small), @as(usize, 1) << @intCast(big) };
        }
        var b: Bits = .{ .data = heads[2][7..] };
        v.books = try a.alloc(Book, b.get(8) + 1);
        for (v.books) |*k| k.* = try .read(a, &b);
        for (0..b.get(6) + 1) |_| if (b.get(16) != 0) return error.Broken;
        v.floors = try a.alloc(Floor, b.get(6) + 1);
        for (v.floors) |*f| f.* = switch (b.get(16)) {
            0 => .{ .curve = try .read(a, &b, v.books) },
            1 => .{ .line = try .read(a, &b, v.books.len) },
            else => return error.Broken,
        };
        v.rests = try a.alloc(Rest, b.get(6) + 1);
        for (v.rests) |*r| r.* = try .read(a, &b, v.books);
        v.maps = try a.alloc(Mapping, b.get(6) + 1);
        for (v.maps) |*m| {
            if (b.get(16) != 0) return error.Broken;
            m.* = .{ .pairs = &.{}, .share = try a.alloc(u8, v.channels) };
            if (b.flag()) m.count = b.get(4) + 1;
            if (b.flag()) {
                m.pairs = try a.alloc([2]u8, b.get(8) + 1);
                const bits = width(v.channels - 1);
                for (m.pairs) |*p| {
                    p.* = .{ @intCast(b.get(bits)), @intCast(b.get(bits)) };
                    if (p[0] == p[1] or p[0] >= v.channels or p[1] >= v.channels) return error.Broken;
                }
            }
            if (b.get(2) != 0) return error.Broken;
            for (m.share) |*s| {
                s.* = if (m.count > 1) @intCast(b.get(4)) else 0;
                if (s.* >= m.count) return error.Broken;
            }
            for (m.floors[0..m.count], m.rests[0..m.count]) |*f, *r| {
                b.at += 8;
                f.* = @intCast(b.get(8));
                r.* = @intCast(b.get(8));
                if (f.* >= v.floors.len or r.* >= v.rests.len) return error.Broken;
            }
        }
        v.modes = try a.alloc(@TypeOf(v.modes[0]), b.get(6) + 1);
        for (v.modes) |*m| {
            m.long = b.flag();
            if (b.get(32) != 0) return error.Broken;
            m.map = @intCast(b.get(8));
            if (m.map >= v.maps.len) return error.Broken;
        }
        if (!b.flag() or b.over()) return error.Broken;

        for (&v.tones, &v.slopes, v.sizes) |*t, *s, n| {
            t.* = try .init(a, n / 2);
            s.* = try a.alloc(f32, n / 2);
            for (s.*, 0..) |*w, i| {
                const x = @sin((@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(n)) * std.math.pi);
                w.* = @floatCast(@sin(std.math.pi / 2.0 * x * x));
            }
        }
        const big = v.sizes[1] / 2;
        v.lines = try a.alloc([]f32, v.channels);
        v.tails = try a.alloc([]f32, v.channels);
        for (v.lines, v.tails) |*l, *t| {
            l.* = try a.alloc(f32, big);
            t.* = try a.alloc(f32, big);
        }
        v.half = try a.alloc(f32, big);
        v.room = try a.alloc(f32, 2 * big);
        v.arena = arena;
        return v;
    }

    pub fn deinit(v: *Vorbis) void {
        v.arena.deinit();
    }

    /// Lo más que puede salir de un paquete, por canal.
    pub fn most(v: *const Vorbis) usize {
        return v.sizes[1] / 2;
    }

    /// Lee un paquete y devuelve cuántas muestras salieron de cada canal, entre ±1. El primero no
    /// da ninguna: falta la mitad de antes.
    pub fn decode(v: *Vorbis, packet: []const u8, out: []const []f32) Broken!usize {
        var b: Bits = .{ .data = packet };
        if (packet.len == 0 or b.flag()) return error.Broken;
        const which = b.get(width(v.modes.len - 1));
        if (which >= v.modes.len) return error.Broken;
        const mode = v.modes[which];
        const n = v.sizes[@intFromBool(mode.long)] / 2;
        // Las pendientes van según lo que mida el trozo de al lado.
        var before = mode.long;
        if (mode.long) {
            before = b.flag();
            _ = b.flag();
        }
        const map = &v.maps[mode.map];

        // Primero la silueta, sobre unos, y después el detalle: se guardan aparte.
        var silent: [8]bool = undefined;
        var shape_at: [8]usize = undefined;
        for (0..v.channels) |c| {
            // Se lee dos veces: aquí solo para saber dónde acaba y si suena.
            shape_at[c] = b.at;
            silent[c] = !v.shape(map, c, &b, v.half[0..0]);
        }
        var quiet = silent;
        for (map.pairs) |p| if (!silent[p[0]] or !silent[p[1]]) {
            quiet[p[0]] = false;
            quiet[p[1]] = false;
        };
        for (v.lines) |l| @memset(l[0..n], 0);
        const gpa = v.arena.child_allocator;
        for (0..map.count) |i| {
            var own: [8][]f32 = undefined;
            var hush: [8]bool = undefined;
            var count: usize = 0;
            for (0..v.channels) |c| if (map.share[c] == i) {
                own[count] = v.lines[c][0..n];
                hush[count] = quiet[c];
                count += 1;
            };
            if (count > 0) try v.rests[map.rests[i]].decode(gpa, &b, v.books, own[0..count], hush[0..count]);
        }
        var i = map.pairs.len;
        while (i > 0) {
            i -= 1;
            const p = map.pairs[i];
            for (v.lines[p[0]][0..n], v.lines[p[1]][0..n]) |*x, *y| {
                const m, const a = .{ x.*, y.* };
                const other = if ((m > 0) == (a > 0)) m - a else m + a;
                if (a > 0) y.* = other else {
                    x.* = other;
                    y.* = m;
                }
            }
        }

        const join = @min(v.sizes[@intFromBool(before)] / 2, v.pending);
        const slope = v.slopes[@intFromBool(before)];
        const old = v.pending;
        const made = if (old == 0) 0 else old / 2 + n / 2;
        const flat = (old - join) / 2;
        for (0..v.channels) |c| {
            const line = v.lines[c][0..n];
            if (silent[c]) @memset(line, 0) else {
                var own: Bits = .{ .data = packet, .at = shape_at[c] };
                _ = v.shape(map, c, &own, line);
            }
            const half = v.half[0..n];
            v.tones[@intFromBool(mode.long)].run(line, 1, half, v.room);
            const tail = v.tails[c];
            if (old > 0) {
                const to = out[c][0..made];
                @memcpy(to[0..flat], tail[0..flat]);
                // La subida empieza en `n / 2 - join / 2` del trozo nuevo.
                const start = (n - join) / 2;
                const by = slope.len / join;
                for (0..join) |k| {
                    const w = slope[@min(k * by, slope.len - 1)];
                    const z = slope[slope.len - 1 - @min(k * by, slope.len - 1)];
                    to[flat + k] = tail[flat + k] * z + Tones.at(half, start + k) * w;
                }
                for (flat + join..made, start + join..) |k, from| to[k] = Tones.at(half, from);
            }
            for (tail[0..n], n..) |*t, k| t.* = Tones.at(half, k);
        }
        v.pending = n;
        return made;
    }

    fn shape(v: *const Vorbis, map: *const Mapping, c: usize, b: *Bits, out: []f32) bool {
        return switch (v.floors[map.floors[map.share[c]]]) {
            .line => |*l| l.decode(b, v.books, out),
            .curve => |*k| k.decode(b, v.books, out),
        };
    }
};
