//! Descifrar sonido AAC (perfil LC), el de casi todos los vídeos `.mp4` y los `.m4a`.
//!
//! Cada trozo son 1024 líneas de frecuencia por canal, o ocho veces 128 si hay un golpe. Se
//! leen por bandas, se les da su escala, se deshacen los apaños entre canales, se moldean en
//! el tiempo y una transformada las pasa a sonido, solapando cada trozo con el siguiente.
//!
//! Del que añade agudos aparte (HE-AAC) se oye la base, sin esos agudos.

const std = @import("std");
const memory = @import("memory.zig");
const codes = @import("codesaac.zig");
const mp4 = @import("mp4.zig");
const Clip = @import("mp3.zig").Clip;
const a = memory.a;
const must = memory.must;
const Damaged = error{Damaged};

const Bits = struct {
    data: []const u8,
    at: usize = 0,

    /// Pasado el final, ceros.
    fn peek(b: *const Bits) u32 {
        const byte = b.at >> 3;
        var room: [8]u8 = @splat(0);
        const word = if (byte + 8 <= b.data.len) b.data[byte..][0..8] else blk: {
            if (byte < b.data.len) @memcpy(room[0 .. b.data.len - byte], b.data[byte..]);
            break :blk &room;
        };
        return @truncate(std.mem.readInt(u64, word, .big) << @intCast(b.at & 7) >> 32);
    }

    fn get(b: *Bits, n: u5) u32 {
        if (n == 0) return 0;
        const v = b.peek() >> @intCast(32 - @as(u6, n));
        b.at += n;
        return v;
    }

    fn flag(b: *Bits) bool {
        return b.get(1) == 1;
    }
};

// ---------------------------------------------------------------- códigos

/// Un libro, para buscar por los primeros bits: los códigos en orden y desde dónde mirar.
const Book = struct {
    const near = 9;
    fast: [1 << near]u16,
    starts: [289]u32,
    sizes: [289]u8,
    values: [289]u16,
    count: usize,

    fn init(k: *Book, sizes: []const u8, bits: anytype) void {
        k.count = sizes.len;
        for (sizes, bits, 0..) |size, code, i| {
            // Se colocan en orden según llegan.
            const start = @as(u32, code) << @intCast(32 - @as(u6, @intCast(size)));
            var at = i;
            while (at > 0 and k.starts[at - 1] > start) : (at -= 1) {
                k.starts[at] = k.starts[at - 1];
                k.sizes[at] = k.sizes[at - 1];
                k.values[at] = k.values[at - 1];
            }
            k.starts[at] = start;
            k.sizes[at] = size;
            k.values[at] = @intCast(i);
        }
        var leaf: usize = 0;
        for (&k.fast, 0..) |*f, i| {
            const first = @as(u32, @intCast(i)) << (32 - near);
            while (leaf + 1 < k.count and k.starts[leaf + 1] <= first) leaf += 1;
            f.* = @intCast(leaf);
        }
    }

    fn read(k: *const Book, b: *Bits) usize {
        const next = b.peek();
        var i: usize = k.fast[next >> (32 - near)];
        while (i + 1 < k.count and k.starts[i + 1] <= next) i += 1;
        b.at += k.sizes[i];
        return k.values[i];
    }
};

pub const Tables = struct {
    steps: Book,
    books: [11]Book,
    /// Las ventanas que suben: suave o más picuda, larga y corta.
    long: [2][1024]f32,
    short: [2][128]f32,
    wide: Turn(1024),
    narrow: Turn(128),
    /// Cada valor, elevado a 4/3.
    powers: [8192]f32,

    pub fn init(t: *Tables) void {
        t.steps.init(&codes.step_sizes, &codes.step_bits);
        for (&t.books, codes.books) |*k, own| k.init(own.sizes, own.bits);
        rise(&t.long, 4);
        rise(&t.short, 6);
        t.wide.init();
        t.narrow.init();
        for (&t.powers, 0..) |*p, i| p.* = std.math.pow(f32, @floatFromInt(i), 4.0 / 3.0);
    }
};

fn rise(out: anytype, sharp: f64) void {
    const n = out[0].len;
    const size: f64 = @floatFromInt(n);
    for (&out[0], 0..) |*w, i| w.* = @floatCast(@sin(std.math.pi / (4 * size) * (2 * @as(f64, @floatFromInt(i)) + 1)));
    // La de Kaiser y Bessel: la raíz de lo acumulado hasta cada punto.
    const bell = struct {
        fn bell(i: usize, half: f64, by: f64) f64 {
            const x = (@as(f64, @floatFromInt(i)) - half) / half;
            const y = std.math.pi * by * @sqrt(@max(0, 1 - x * x)) / 2;
            var sum: f64 = 1;
            var term: f64 = 1;
            for (1..60) |k| {
                term *= y / @as(f64, @floatFromInt(k));
                sum += term * term;
            }
            return sum;
        }
    }.bell;
    var all: f64 = 0;
    for (0..n + 1) |i| all += bell(i, size / 2, sharp);
    var sum: f64 = 0;
    for (&out[1], 0..) |*w, i| {
        sum += bell(i, size / 2, sharp);
        w.* = @floatCast(@sqrt(sum / all));
    }
}

/// La transformada de `n` líneas a `2 n` puntos.
fn Turn(comptime n: usize) type {
    const half = n / 2;
    return struct {
        twist: [half][2]f32,
        roots: [half / 2][2]f32,

        fn init(t: *@This()) void {
            for (&t.twist, 0..) |*w, i| {
                const angle = -std.math.pi * (8 * @as(f64, @floatFromInt(i)) + 1) / (8 * @as(f64, @floatFromInt(n)));
                w.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            }
            for (&t.roots, 0..) |*w, i| {
                const angle = -2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(half));
                w.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            }
        }

        fn by(x: [2]f32, y: [2]f32) [2]f32 {
            return .{ x[0] * y[0] - x[1] * y[1], x[0] * y[1] + x[1] * y[0] };
        }

        /// De `n` puntos a `n` líneas o al revés: es la misma, y dos veces multiplica por
        /// `n / 2`.
        fn cross(t: *const @This(), x: *const [n]f32) [n]f32 {
            @setRuntimeSafety(false);
            var z: [half][2]f32 = undefined;
            const bits = @ctz(@as(usize, half));
            for (0..half) |i| {
                const to = @bitReverse(i) >> @intCast(@bitSizeOf(usize) - bits);
                z[to] = by(.{ x[2 * i], x[n - 1 - 2 * i] }, t.twist[i]);
            }
            var size: usize = 1;
            while (size < half) : (size *= 2) {
                const step = half / (2 * size);
                var at: usize = 0;
                while (at < half) : (at += 2 * size) for (0..size) |i| {
                    const u = z[at + i];
                    const v = by(z[at + size + i], t.roots[i * step]);
                    z[at + i] = .{ u[0] + v[0], u[1] + v[1] };
                    z[at + size + i] = .{ u[0] - v[0], u[1] - v[1] };
                };
            }
            var u: [n]f32 = undefined;
            for (0..half) |i| {
                const v = by(z[i], t.twist[i]);
                u[2 * i] = v[0];
                u[n - 1 - 2 * i] = -v[1];
            }
            return u;
        }

        /// Al revés que `run`: de los puntos, ya con su ventana, a las líneas.
        pub fn back(t: *const @This(), in: *const [2 * n]f32) [n]f32 {
            var u: [n]f32 = undefined;
            for (0..half) |i| {
                u[i] = -2 * (in[n + half - 1 - i] + in[n + half + i]);
                u[half + i] = 2 * (in[i] - in[n - 1 - i]);
            }
            return t.cross(&u);
        }

        fn run(t: *const @This(), x: *const [n]f32, out: *[2 * n]f32) void {
            const u = t.cross(x);
            const scale = 1.0 / @as(f32, @floatFromInt(n));
            for (0..half) |i| {
                out[i] = u[half + i] * scale;
                out[half + i] = -u[n - 1 - i] * scale;
                out[n + i] = -u[half - 1 - i] * scale;
                out[n + half + i] = -u[i] * scale;
            }
        }
    };
}

// ------------------------------------------------------------- un canal

/// Cuántos valores distintos tiene cada libro. Los de 1, 2, 5 y 6 llevan el signo dentro.
pub const bases = [11]u8{ 3, 3, 3, 3, 9, 9, 8, 8, 13, 13, 17 };

const noise = 13;
const against = 14;
const along = 15;

pub const Shape = struct {
    /// 0 entero, 1 antes de los cortos, 2 ocho cortos, 3 después de ellos.
    kind: u2 = 0,
    window: u1 = 0,
    bands: usize = 0,
    groups: usize = 1,
    /// Cuántos trozos cortos van en cada grupo.
    many: [8]usize = @splat(1),
};

const Channel = struct {
    shape: Shape = .{},
    books: [8][64]u8 = undefined,
    scales: [8][64]f32 = undefined,
    x: [1024]f32 = undefined,
    /// Lo que queda por sumar al siguiente.
    tail: [1024]f32 = @splat(0),
    last: u1 = 0,
    out: [1024]f32 = undefined,
    tns: [8]struct { count: usize, filters: [4]Filter } = undefined,
};

const Filter = struct { length: usize, order: usize, back: bool, by: [32]f32 };

const Decoder = struct {
    t: Tables,
    pace: codes.Pace,
    all: [8]Channel,
    /// Para el ruido.
    seed: u32,

    fn bands(d: *const Decoder, s: *const Shape) []const u16 {
        return if (s.kind == 2) codes.short_bands[d.pace.short] else codes.long_bands[d.pace.long];
    }

    fn readShape(d: *Decoder, b: *Bits) Damaged!Shape {
        var s: Shape = .{};
        _ = b.get(1);
        s.kind = @intCast(b.get(2));
        s.window = @intCast(b.get(1));
        if (s.kind == 2) {
            s.bands = b.get(4);
            for (0..7) |_| {
                if (b.flag()) s.many[s.groups - 1] += 1 else s.groups += 1;
            }
        } else {
            s.bands = b.get(6);
            // Adivinar por lo anterior es de otros perfiles.
            if (b.flag()) return error.Damaged;
        }
        return if (s.bands >= d.bands(&s).len) error.Damaged else s;
    }

    fn readChannel(d: *Decoder, b: *Bits, c: *Channel, shared: ?Shape) Damaged!void {
        const gain: i32 = @intCast(b.get(8));
        c.shape = shared orelse try d.readShape(b);
        const s = &c.shape;
        const short = s.kind == 2;
        const lines = d.bands(s);
        // Qué libro usa cada banda.
        const wide: u5 = if (short) 3 else 5;
        const more = (@as(u32, 1) << wide) - 1;
        for (0..s.groups) |g| {
            var k: usize = 0;
            while (k < s.bands) {
                const book: u8 = @intCast(b.get(4));
                if (book == 12) return error.Damaged;
                var n: usize = 0;
                while (true) {
                    const v = b.get(wide);
                    n += v;
                    if (v != more or n > 64) break;
                }
                if (n == 0 or k + n > s.bands) return error.Damaged;
                @memset(c.books[g][k..][0..n], book);
                k += n;
            }
        }
        // Y su escala, que va de una a otra.
        var level = gain;
        var side: i32 = 0;
        var hiss = gain - 90;
        var first = true;
        for (0..s.groups) |g| for (0..s.bands) |k| {
            const out = &c.scales[g][k];
            switch (c.books[g][k]) {
                0 => out.* = 0,
                against, along => {
                    side += @as(i32, @intCast(d.t.steps.read(b))) - 60;
                    out.* = quarters(-std.math.clamp(side, -155, 100));
                },
                noise => {
                    hiss += if (first) @as(i32, @intCast(b.get(9))) - 256 else @as(i32, @intCast(d.t.steps.read(b))) - 60;
                    first = false;
                    out.* = quarters(std.math.clamp(hiss, -100, 155));
                },
                else => {
                    level += @as(i32, @intCast(d.t.steps.read(b))) - 60;
                    if (level < 0 or level > 255) return error.Damaged;
                    out.* = quarters(level - 100);
                },
            }
        };
        // Golpes sueltos que se suman a lo leído.
        var pulses: [4][2]usize = undefined;
        var pulse_count: usize = 0;
        if (b.flag()) {
            if (short) return error.Damaged;
            pulse_count = b.get(2) + 1;
            const start = b.get(6);
            if (start >= lines.len) return error.Damaged;
            var at: usize = lines[start];
            for (pulses[0..pulse_count]) |*p| {
                at += b.get(5);
                if (at >= 1024) return error.Damaged;
                p.* = .{ at, b.get(4) };
            }
        }
        for (&c.tns) |*n| n.count = 0;
        if (b.flag()) for (c.tns[0..if (short) 8 else 1]) |*n| {
            n.count = b.get(if (short) 1 else 2);
            if (n.count == 0) continue;
            const fine: u5 = @intCast(b.get(1) + 3);
            for (n.filters[0..n.count]) |*f| {
                f.length = b.get(if (short) 4 else 6);
                f.order = b.get(if (short) 3 else 5);
                if (f.order > 12) return error.Damaged;
                if (f.order == 0) continue;
                f.back = b.flag();
                const size: u5 = fine - @as(u5, @intCast(b.get(1)));
                const half = @as(f32, @floatFromInt(@as(u32, 1) << (fine - 1)));
                f.by = @splat(0);
                for (0..f.order) |m| {
                    var v: i32 = @intCast(b.get(size));
                    if (v >> (size - 1) != 0) v -= @as(i32, 1) << size;
                    const x: f32 = @floatFromInt(v);
                    const r = @sin(x * (std.math.pi / 2.0) / (if (v >= 0) half - 0.5 else half + 0.5));
                    // De reflejos a pesos.
                    const old = f.by;
                    for (0..m) |i| f.by[i] = old[i] + r * old[m - 1 - i];
                    f.by[m] = r;
                }
            }
        };
        if (b.flag()) return error.Damaged;
        try d.readLines(b, c, lines, pulses[0..pulse_count]);
    }

    fn readLines(d: *Decoder, b: *Bits, c: *Channel, lines: []const u16, pulses: []const [2]usize) Damaged!void {
        const s = &c.shape;
        c.x = @splat(0);
        var window: usize = 0;
        for (0..s.groups) |g| {
            for (0..s.bands) |k| {
                const book = c.books[g][k];
                if (book == 0 or book >= noise) continue;
                const own = &d.t.books[book - 1];
                const scale = c.scales[g][k];
                for (window..window + s.many[g]) |w| {
                    var at = w * 128 + lines[k];
                    const end = w * 128 + lines[k + 1];
                    while (at < end) {
                        var v = own.read(b);
                        var q: [4]i32 = undefined;
                        const n: usize = if (book <= 4) 4 else 2;
                        const base = bases[book - 1];
                        var i = n;
                        while (i > 0) {
                            i -= 1;
                            q[i] = @intCast(v % base);
                            v /= base;
                        }
                        if (book == 1 or book == 2 or book == 5 or book == 6) {
                            for (q[0..n]) |*x| x.* -= @intCast(base / 2);
                        } else {
                            var minus: [4]bool = @splat(false);
                            for (q[0..n], minus[0..n]) |x, *m| {
                                if (x != 0) m.* = b.flag();
                            }
                            for (q[0..n], minus[0..n]) |*x, m| {
                                if (book == 11 and x.* == 16) {
                                    var size: u5 = 4;
                                    while (b.flag()) {
                                        size += 1;
                                        if (size > 12) return error.Damaged;
                                    }
                                    x.* = @intCast((@as(u32, 1) << size) + b.get(size));
                                }
                                if (m) x.* = -x.*;
                            }
                        }
                        for (q[0..n], c.x[at..][0..n]) |x, *o| {
                            const size = d.t.powers[@abs(x)] * scale;
                            o.* = if (x < 0) -size else size;
                        }
                        at += n;
                    }
                }
            }
            window += s.many[g];
        }
        for (pulses) |p| {
            const k = std.sort.upperBound(u16, lines, @as(u16, @intCast(p[0])), struct {
                fn order(x: u16, y: u16) std.math.Order {
                    return std.math.order(x, y);
                }
            }.order) - 1;
            if (k >= s.bands or c.books[0][k] == 0 or c.books[0][k] >= noise) continue;
            const scale = c.scales[0][k];
            const old = c.x[p[0]];
            const size = std.math.pow(f32, @abs(old) / scale, 0.75) + @as(f32, @floatFromInt(p[1]));
            const now = std.math.pow(f32, @round(size), 4.0 / 3.0) * scale;
            c.x[p[0]] = if (old > 0) now else -now;
        }
        // El ruido no se guarda: solo cuánto hay.
        window = 0;
        for (0..s.groups) |g| {
            for (0..s.bands) |k| if (c.books[g][k] == noise) {
                for (window..window + s.many[g]) |w| {
                    const own = c.x[w * 128 + lines[k] .. w * 128 + lines[k + 1]];
                    var sum: f32 = 0;
                    for (own) |*x| {
                        d.seed = d.seed *% 1664525 +% 1013904223;
                        x.* = @floatFromInt(@as(i32, @bitCast(d.seed)) >> 8);
                        sum += x.* * x.*;
                    }
                    const by = c.scales[g][k] / @sqrt(@max(sum, 1));
                    for (own) |*x| x.* *= by;
                }
            };
            window += s.many[g];
        }
    }

    /// Dos canales que se guardaron como su suma y su diferencia, o como uno y hacia dónde.
    fn pair(d: *Decoder, l: *Channel, r: *Channel, together: bool, mask: u32, used: *const [8][64]bool) void {
        const s = &r.shape;
        const lines = d.bands(s);
        var window: usize = 0;
        for (0..s.groups) |g| {
            for (0..s.bands) |k| {
                const both = together and used[g][k];
                const books = [2]u8{ if (together) l.books[g][k] else 0, r.books[g][k] };
                for (window..window + s.many[g]) |w| {
                    const x = l.x[w * 128 + lines[k] .. w * 128 + lines[k + 1]];
                    const y = r.x[w * 128 + lines[k] .. w * 128 + lines[k + 1]];
                    if (books[1] >= against) {
                        var by = r.scales[g][k];
                        if (books[1] == against) by = -by;
                        if (mask == 1 and both) by = -by;
                        for (x, y) |u, *v| v.* = u * by;
                    } else if (both and books[0] < noise and books[1] < noise) for (x, y) |*u, *v| {
                        const m = u.*;
                        u.* = m + v.*;
                        v.* = m - v.*;
                    };
                }
            }
            window += s.many[g];
        }
    }

    /// Moldea el ruido en el tiempo.
    fn mold(d: *Decoder, c: *Channel) void {
        const s = &c.shape;
        const short = s.kind == 2;
        const lines = d.bands(s);
        const most = @min(if (short) d.pace.most_short else d.pace.most_long, s.bands);
        for (c.tns[0..if (short) 8 else 1], 0..) |*n, w| {
            var low = lines.len - 1;
            for (n.filters[0..n.count]) |*f| {
                const top = low;
                low = top -| f.length;
                if (f.order == 0) continue;
                const from: usize = lines[@min(low, most)];
                const to: usize = lines[@min(top, most)];
                if (to <= from) continue;
                const x = c.x[w * 128 + from .. w * 128 + to];
                for (0..x.len) |i| {
                    const at = if (f.back) x.len - 1 - i else i;
                    var v = x[at];
                    for (f.by[0..@min(f.order, i)], 1..) |by, k| v -= by * x[if (f.back) at + k else at - k];
                    // Un archivo dañado podría dispararse.
                    x[at] = std.math.clamp(v, -1e9, 1e9);
                }
            }
        }
    }

    fn wave(d: *Decoder, c: *Channel) void {
        d.mold(c);
        const t = &d.t;
        const kind = c.shape.kind;
        const now = c.shape.window;
        var all: [2048]f32 = undefined;
        if (kind == 2) {
            all = @splat(0);
            for (0..8) |w| {
                var one: [256]f32 = undefined;
                t.narrow.run(c.x[w * 128 ..][0..128], &one);
                const up = &t.short[if (w == 0) c.last else now];
                const down = &t.short[now];
                const to = all[448 + w * 128 ..][0..256];
                for (0..128) |i| {
                    to[i] += one[i] * up[i];
                    to[128 + i] += one[128 + i] * down[127 - i];
                }
            }
        } else {
            t.wide.run(&c.x, &all);
            if (kind == 3) {
                @memset(all[0..448], 0);
                for (all[448..576], t.short[c.last]) |*x, w| x.* *= w;
            } else for (all[0..1024], t.long[c.last]) |*x, w| {
                x.* *= w;
            }
            if (kind == 1) {
                for (0..128) |i| all[1024 + 448 + i] *= t.short[now][127 - i];
                @memset(all[1024 + 576 ..], 0);
            } else for (0..1024) |i| {
                all[1024 + i] *= t.long[now][1023 - i];
            }
        }
        for (&c.out, all[0..1024], c.tail) |*o, x, y| o.* = x + y;
        c.tail = all[1024..].*;
        c.last = now;
    }

    /// Un trozo. Devuelve cuántos canales trae y cuáles son de graves o de atrás.
    fn block(d: *Decoder, data: []const u8, kinds: *[8]Role) Damaged!usize {
        var b: Bits = .{ .data = data };
        var n: usize = 0;
        while (b.at < data.len * 8) switch (b.get(3)) {
            0, 3 => |kind| {
                if (n >= 8) return error.Damaged;
                _ = b.get(4);
                try d.readChannel(&b, &d.all[n], null);
                kinds[n] = if (kind == 3) .deep else .middle;
                n += 1;
            },
            1 => {
                if (n >= 7) return error.Damaged;
                _ = b.get(4);
                const l = &d.all[n];
                const r = &d.all[n + 1];
                const together = b.flag();
                var shape: ?Shape = null;
                var mask: u32 = 0;
                var used: [8][64]bool = @splat(@splat(false));
                if (together) {
                    shape = try d.readShape(&b);
                    mask = b.get(2);
                    for (0..shape.?.groups) |g| for (used[g][0..shape.?.bands]) |*u| {
                        u.* = if (mask == 1) b.flag() else mask == 2;
                    };
                }
                try d.readChannel(&b, l, shape);
                try d.readChannel(&b, r, shape);
                if (together or l.shape.kind == r.shape.kind) d.pair(l, r, together, mask, &used);
                kinds[n] = .left;
                kinds[n + 1] = .right;
                n += 2;
            },
            4 => {
                _ = b.get(4);
                const even = b.flag();
                var size: usize = b.get(8);
                if (size == 255) size += b.get(8);
                if (even) b.at = (b.at + 7) / 8 * 8;
                b.at += size * 8;
            },
            5 => _ = layout(&b),
            6 => {
                var size: usize = b.get(4);
                if (size == 15) size = 14 + b.get(8);
                b.at += size * 8;
            },
            7 => break,
            else => return error.Damaged,
        };
        for (d.all[0..n]) |*c| d.wave(c);
        return n;
    }
};

const Role = enum { middle, left, right, deep };

/// Un cuarto de seis decibelios por cada uno.
fn quarters(n: i32) f32 {
    return @exp2(@as(f32, @floatFromInt(n)) * 0.25);
}

/// La lista de canales, cuando no es una de las de siempre.
fn layout(b: *Bits) void {
    _ = b.get(10);
    const sides = [3]usize{ b.get(4), b.get(4), b.get(4) };
    const deep: usize = b.get(2);
    const notes: usize = b.get(3);
    const joints: usize = b.get(4);
    if (b.flag()) _ = b.get(4);
    if (b.flag()) _ = b.get(4);
    if (b.flag()) _ = b.get(3);
    b.at += (sides[0] + sides[1] + sides[2]) * 5 + (deep + notes) * 4 + joints * 5;
    b.at = (b.at + 7) / 8 * 8;
    b.at += b.get(8) * 8;
}

/// Lo que dice la cabecera: el ritmo, o nada si no se puede leer.
fn head(data: []const u8) ?codes.Pace {
    var b: Bits = .{ .data = data };
    const kind = struct {
        fn kind(bits: *Bits) u32 {
            const v = bits.get(5);
            return if (v == 31) 32 + bits.get(6) else v;
        }
        fn rate(bits: *Bits) u32 {
            const v = bits.get(4);
            if (v == 15) return bits.get(24);
            return if (v < codes.paces.len) codes.paces[v].rate else 0;
        }
    };
    var which = kind.kind(&b);
    const rate = kind.rate(&b);
    _ = b.get(4);
    if (which == 5 or which == 29) {
        _ = kind.rate(&b);
        which = kind.kind(&b);
    }
    // Los trozos de 960 son de la radio.
    if (which != 2 or b.flag() or rate < 7000 or rate > 100_000) return null;
    var best = codes.paces[0];
    for (codes.paces) |p| {
        if (@abs(@as(i64, p.rate) - rate) < @abs(@as(i64, best.rate) - rate)) best = p;
    }
    best.rate = rate;
    return best;
}

/// Lo que va detrás de cada seña de la cabecera de sonido (`esds`): la clase y sus datos.
fn describe(data: []const u8) struct { u8, []const u8 } {
    var at: usize = 4;
    var kind: u8 = 0x40;
    while (at + 2 <= data.len) {
        const tag = data[at];
        at += 1;
        var size: usize = 0;
        for (0..4) |_| {
            if (at >= data.len) break;
            size = size << 7 | (data[at] & 127);
            at += 1;
            if (data[at - 1] & 128 == 0) break;
        }
        switch (tag) {
            3 => at += 3,
            4 => {
                if (at < data.len) kind = data[at];
                at += 13;
            },
            5 => return .{ kind, data[@min(at, data.len)..@min(at + size, data.len)] },
            else => at += size,
        }
    }
    return .{ kind, &.{} };
}

/// El sonido de una pista, hasta `most` muestras por canal. Vacío si no se puede leer.
pub fn read(data: []const u8, t: *const mp4.Track, most: usize) Clip {
    if (mp4.isPlain(t.code)) return plain(data, t, most);
    if (!std.mem.eql(u8, &t.code, "mp4a")) return .{};
    const kind, const own = describe(t.head);
    if (kind == 0x69 or kind == 0x6B) return layerThree(data, t, most);
    const pace = head(own) orelse return .{};
    const d = memory.create(Decoder);
    defer a.destroy(d);
    d.t.init();
    d.pace = pace;
    d.seed = 1;
    d.all = @splat(.{});
    var clip: Clip = .{ .rate = pace.rate };
    const limit = most +| cut(t, pace.rate)[0];
    for (t.samples.items) |s| {
        var roles: [8]Role = undefined;
        const n = d.block(data[s.from..][0..s.len], &roles) catch 0;
        if (clip.channels == 0) {
            if (n == 0) continue;
            clip.channels = if (n == 1) 1 else 2;
        }
        must(clip.samples.ensureUnusedCapacity(a, 1024 * clip.channels));
        const to = clip.samples.addManyAsSliceAssumeCapacity(1024 * clip.channels);
        if (n == 0) {
            // El trozo está dañado: silencio.
            @memset(to, 0);
            for (&d.all) |*c| c.tail = @splat(0);
        } else mix(d.all[0..n], roles[0..n], clip.channels, to);
        if (clip.samples.items.len / clip.channels > limit) break;
    }
    if (clip.channels != 0) trim(&clip, t);
    return clip;
}

/// Pasa a uno o dos canales los que haya.
fn mix(all: []const Channel, roles: []const Role, channels: u32, out: []i16) void {
    const whole = struct {
        fn whole(x: f32) i16 {
            return if (x != x) 0 else @intFromFloat(@round(std.math.clamp(x, -32768, 32767)));
        }
    }.whole;
    if (channels == 1 or all.len == 2 and roles[0] == .left) {
        for (0..1024) |i| for (0..channels) |c| {
            out[i * channels + c] = whole(all[@min(c, all.len - 1)].out[i]);
        };
        return;
    }
    // Los de delante enteros y los demás a media fuerza, sin pasarse del total.
    var parts: [8][2]f32 = @splat(.{ 0, 0 });
    var total: f32 = 0;
    var first = true;
    for (roles, 0..) |r, i| switch (r) {
        .middle => {
            const by: f32 = if (all.len == 1) 1 else 0.7071;
            parts[i] = .{ by, by };
            total += by;
        },
        .left => {
            const by: f32 = if (first) 1 else 0.7071;
            first = false;
            parts[i][0] = by;
            parts[i + 1][1] = by;
            total += by;
        },
        .right, .deep => {},
    };
    for (0..1024) |i| {
        var sum = [2]f32{ 0, 0 };
        for (all, parts[0..all.len]) |*c, p| {
            sum[0] += c.out[i] * p[0];
            sum[1] += c.out[i] * p[1];
        }
        out[i * 2] = whole(sum[0] / @max(total, 1));
        out[i * 2 + 1] = whole(sum[1] / @max(total, 1));
    }
}

/// Lo que sobra delante y hasta dónde se llega, en muestras.
fn cut(t: *const mp4.Track, rate: u32) [2]usize {
    const by = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(@max(t.scale, 1)));
    const start = std.math.clamp(@as(f64, @floatFromInt(t.start)) * by, 0, 1e9);
    const end = std.math.clamp(@as(f64, @floatFromInt(t.end)) * by, 0, 1e12);
    return .{ @intFromFloat(@round(start)), @intFromFloat(@round(end)) };
}

fn trim(clip: *Clip, t: *const mp4.Track) void {
    const n = clip.samples.items.len / clip.channels;
    const start, const end = cut(t, clip.rate);
    const from = @min(start, n);
    const to = @max(from, @min(end, n));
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
    const big = std.mem.eql(u8, &t.code, "twos");
    const frame = t.channels * 2;
    for (t.samples.items) |s| {
        const own = data[s.from..][0..s.len];
        for (0..own.len / frame) |i| {
            if (clip.samples.items.len / clip.channels > most) break;
            for (0..clip.channels) |c| must(clip.samples.append(a, std.mem.readInt(i16, own[i * frame + c * 2 ..][0..2], if (big) .big else .little)));
        }
    }
    trim(&clip, t);
    return clip;
}

/// Un MP3 dentro del vídeo: se juntan sus trozos.
fn layerThree(data: []const u8, t: *const mp4.Track, most: usize) Clip {
    var all: std.ArrayListUnmanaged(u8) = .empty;
    defer all.deinit(a);
    for (t.samples.items) |s| must(all.appendSlice(a, data[s.from..][0..s.len]));
    var clip = @import("mp3.zig").read(all.items, most);
    if (clip.channels != 0) trim(&clip, t);
    return clip;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "la transformada rápida da lo mismo que la fórmula" {
    const t = memory.create(Turn(128));
    defer a.destroy(t);
    t.init();
    var random = std.Random.DefaultPrng.init(3);
    var x: [128]f32 = undefined;
    for (&x) |*v| v.* = random.random().float(f32) - 0.5;
    var out: [256]f32 = undefined;
    t.run(&x, &out);
    for (out, 0..) |o, n| {
        var sum: f64 = 0;
        for (x, 0..) |v, k| {
            const angle = std.math.pi / 128.0 * (@as(f64, @floatFromInt(n)) + 0.5 + 64) * (@as(f64, @floatFromInt(k)) + 0.5);
            sum += v * @cos(angle);
        }
        try testing.expectApproxEqAbs(sum / 128, o, 1e-6);
    }
}

test "las dos ventanas suman siempre lo mismo" {
    var w: [2][128]f32 = undefined;
    rise(&w, 6);
    for (w) |one| for (0..128) |i| {
        try testing.expectApproxEqAbs(1, one[i] * one[i] + one[127 - i] * one[127 - i], 1e-6);
    };
}

test "el sonido de un vídeo es el que se grabó, y dañado no se sale" {
    const data = @embedFile("woven.mp4");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var film = try mp4.read(arena.allocator(), data);
    var clip = read(data, film.first(.sound).?, 1 << 20);
    defer clip.samples.deinit(a);
    try testing.expectEqual(.{ 1, 22050, 10584 }, .{ clip.channels, clip.rate, clip.samples.items.len });
    // Una nota de 440: cruza por cero dos veces cada vez.
    var crossings: usize = 0;
    var loud: f64 = 0;
    for (clip.samples.items[0 .. clip.samples.items.len - 1], clip.samples.items[1..]) |x, y| {
        crossings += @intFromBool((x < 0) != (y < 0));
        loud += @as(f64, @floatFromInt(x)) * @as(f64, @floatFromInt(x));
    }
    try testing.expectApproxEqAbs(0.48 * 880, @as(f64, @floatFromInt(crossings)), 6);
    try testing.expectApproxEqRel(4096.0 / @sqrt(2.0), @sqrt(loud / 10584), 0.05);
    var random = std.Random.DefaultPrng.init(2);
    const r = random.random();
    for (0..400) |_| {
        const bad = try testing.allocator.dupe(u8, data);
        defer testing.allocator.free(bad);
        for (0..r.uintLessThan(usize, 20) + 1) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        _ = arena.reset(.retain_capacity);
        film = try mp4.read(arena.allocator(), bad);
        const t = film.first(.sound) orelse continue;
        var other = read(bad, t, 1 << 20);
        other.samples.deinit(a);
    }
}
