//! Escribir sonido AAC, el de los vídeos `.mp4`.
//!
//! De cada 1024 muestras se sacan otras tantas líneas de frecuencia. Lo que suena fuerte tapa
//! lo que hay cerca, así que en cada banda se redondea tanto como eso permite y no más. Donde
//! hay un golpe se parte en ocho trozos cortos, para que el error no se oiga antes que él.
//!
//! No se ajusta a un tamaño fijo: cada trozo gasta lo que necesita.

const std = @import("std");
const memory = @import("memory.zig");
const aac = @import("aac.zig");
const codes = @import("codesaac.zig");
const Bits = @import("print264.zig").Bits;
const a = memory.a;
const must = memory.must;
const List = std.ArrayListUnmanaged;

/// El único ritmo que se escribe: el del programa.
pub const rate = 44100;
/// Muestras de un trozo, que son también las que sobran delante.
pub const block = 1024;
/// La cabecera: el perfil, el ritmo y dos canales.
pub const head = [2]u8{ 0x12, 0x10 };

const long = codes.long_bands[2];
const short = codes.short_bands[1];
/// Las bandas de más arriba no las oye casi nadie.
const most_long = 47;
const most_short = 13;
/// Lo más que admite un trozo, en bits.
const limit = 2 * 6144;

/// Cuántos decibelios por debajo de un ruido, y de una nota, tiene que quedar el error: en lo
/// más grave y en lo más agudo. En los graves se nota mucho antes.
const under_noise = [2]f32{ 28, 8 };
const under_tone = [2]f32{ 50, 26 };
/// Lo que no se oye aunque no haya nada más, por línea.
const silence = 2048.0 * 0.1;

const Shape = aac.Shape;

const Channel = struct {
    /// Líneas; con trozos cortos, ocho veces 128.
    x: [1024]f32 = undefined,
    /// Lo que se puede errar en cada banda.
    room: [8][64]f32 = undefined,
    scales: [8][64]i32 = undefined,
    q: [1024]i32 = undefined,
    books: [8][64]u8 = undefined,
};

pub const Voice = struct {
    t: aac.Tables,
    sound: []const [2]i16,
    /// El trozo que toca.
    n: usize = 0,
    last: u2 = 0,
    c: [2]Channel,
    shape: Shape,
    middle: [8][64]bool,
    out: List(u8),

    pub fn open(sound: []const [2]i16) *Voice {
        const v = memory.create(Voice);
        v.t.init();
        v.sound = sound;
        v.n = 0;
        v.last = 0;
        v.out = .empty;
        return v;
    }

    pub fn close(v: *Voice) void {
        v.out.deinit(a);
        a.destroy(v);
    }

    /// Trozos que hacen falta para `n` muestras: el primero solo prepara al segundo.
    pub fn count(n: usize) usize {
        return if (n == 0) 0 else (n + block - 1) / block + 1;
    }

    fn sample(v: *const Voice, c: usize, at: isize) f32 {
        return if (at < 0 or at >= v.sound.len) 0 else @floatFromInt(v.sound[@intCast(at)][c]);
    }

    /// Si en el trozo `n` hay un golpe: de repente suena mucho más, sobre todo lo agudo.
    fn attack(v: *const Voice, n: usize) bool {
        const from = @as(isize, @intCast(n * block)) - block + 576;
        for (0..2) |c| {
            var before: f32 = 0;
            var last = [2]f32{ v.sample(c, from - 258), v.sample(c, from - 257) };
            for (0..10) |i| {
                var sum: f32 = 0;
                for (0..128) |k| {
                    const x = v.sample(c, from - 256 + @as(isize, @intCast(i * 128 + k)));
                    const sharp = x - 2 * last[1] + last[0];
                    last = .{ last[1], x };
                    sum += sharp * sharp;
                }
                if (i >= 2 and sum > 10 * before + 128 * 4000) return true;
                before = if (i == 0) sum else 0.6 * before + 0.4 * sum;
            }
        }
        return false;
    }

    /// El siguiente trozo. Vale hasta que se pide otro.
    pub fn next(v: *Voice) []const u8 {
        const n = v.n;
        v.n += 1;
        const later = v.attack(n + 1);
        const cut = v.last == 1 or v.last == 2;
        const kind: u2 = if (v.last == 1 or v.attack(n) or (cut and later)) 2 else if (cut) 3 else if (later) 1 else 0;
        v.last = kind;
        v.shape = .{ .kind = kind, .bands = if (kind == 2) most_short else most_long };

        for (&v.c, 0..) |*c, i| v.lines(c, i, @as(isize, @intCast(n * block)) - block);
        if (kind == 2) v.group();
        v.judge();
        while (true) {
            v.pack();
            if (v.out.items.len * 8 <= limit) return v.out.items;
            // No cabe: se afina menos en todo.
            for (&v.c) |*c| for (&c.room) |*g| for (g) |*r| {
                r.* *= 2;
            };
        }
    }

    fn lines(v: *const Voice, c: *Channel, which: usize, from: isize) void {
        var in: [2048]f32 = undefined;
        for (&in, 0..) |*o, i| o.* = v.sample(which, from + @as(isize, @intCast(i)));
        const t = &v.t;
        const small = &t.short[0];
        const large = &t.long[0];
        if (v.shape.kind == 2) {
            for (0..8) |w| {
                var one: [256]f32 = in[448 + w * 128 ..][0..256].*;
                for (0..128) |i| {
                    one[i] *= small[i];
                    one[255 - i] *= small[i];
                }
                c.x[w * 128 ..][0..128].* = t.narrow.back(&one);
            }
            return;
        }
        for (0..1024) |i| {
            in[i] *= if (v.shape.kind != 3) large[i] else if (i < 448) 0 else if (i < 576) small[i - 448] else 1;
            in[2047 - i] *= if (v.shape.kind != 1) large[i] else if (i < 448) 0 else if (i < 576) small[i - 448] else 1;
        }
        c.x = t.wide.back(&in);
    }

    /// Los cortos que se parecen van juntos: comparten escalas.
    fn group(v: *Voice) void {
        var sums: [8]f32 = @splat(1e4);
        for (&v.c) |*c| for (&sums, 0..) |*s, w| for (c.x[w * 128 + 4 ..][0..108]) |x| {
            s.* += x * x;
        };
        var first: usize = 0;
        v.shape.groups = 1;
        for (1..8) |w| {
            const by = sums[w] / sums[first];
            if (by > 3 or by < 0.33) {
                v.shape.groups += 1;
                first = w;
            } else v.shape.many[v.shape.groups - 1] += 1;
        }
    }

    fn bands(v: *const Voice) []const u16 {
        return if (v.shape.kind == 2) short else long;
    }

    /// Las líneas de una banda en cada trozo de su grupo.
    const Walk = struct {
        at: usize,
        end: usize,
        from: usize,
        size: usize,

        fn next(w: *Walk) ?usize {
            if (w.at == w.end) return null;
            defer w.at += 1;
            return w.at * 128 + w.from;
        }
    };
    fn walk(v: *const Voice, g: usize, k: usize) Walk {
        var first: usize = 0;
        for (v.shape.many[0..g]) |n| first += n;
        const l = v.bands();
        return .{ .at = first, .end = first + v.shape.many[g], .from = l[k], .size = l[k + 1] - l[k] };
    }

    /// Cuánto se puede errar en cada banda, y si conviene guardar los dos canales como lo que
    /// tienen en común y lo que no.
    fn judge(v: *Voice) void {
        const s = &v.shape;
        const l = v.bands();
        const per_line: f32 = @as(f32, rate) / 2 / @as(f32, if (s.kind == 2) 128 else 1024);
        for (0..s.groups) |g| {
            var power: [4][64]f32 = undefined;
            var room: [2][64]f32 = undefined;
            for (0..s.bands) |k| {
                var sums: [4]f32 = @splat(0);
                var logs: [2]f32 = @splat(0);
                var it = v.walk(g, k);
                const size: f32 = @floatFromInt(it.size * s.many[g]);
                while (it.next()) |at| for (v.c[0].x[at..][0..it.size], v.c[1].x[at..][0..it.size]) |x, y| {
                    const m = (x + y) / 2;
                    const d = (x - y) / 2;
                    inline for (.{ x, y, m, d }, 0..) |z, i| sums[i] += z * z;
                    logs[0] += @log2(x * x + 1);
                    logs[1] += @log2(y * y + 1);
                };
                for (0..4) |i| power[i][k] = sums[i];
                for (0..2) |c| {
                    // Si toda la fuerza está en pocas líneas es una nota.
                    const flat = logs[c] / size - @log2(sums[c] / size + 1);
                    const tone = std.math.clamp(-flat / 5 - 0.15, 0, 1);
                    const up = high(l[k], l[k + 1], per_line) / 24;
                    const under = [2]f32{ std.math.lerp(under_noise[0], under_noise[1], up), std.math.lerp(under_tone[0], under_tone[1], up) };
                    room[c][k] = sums[c] * std.math.pow(f32, 10, -std.math.lerp(under[0], under[1], tone) / 10);
                }
            }
            // Lo fuerte tapa también a los de al lado: más a los agudos que a los graves.
            for (0..2) |c| {
                var before: f32 = 0;
                for (1..s.bands) |k| {
                    const by = high(l[k], l[k + 1], per_line) - high(l[k - 1], l[k], per_line);
                    before = @max(before, room[c][k - 1]) * std.math.pow(f32, 10, -1.5 * by);
                    room[c][k] = @max(room[c][k], before);
                }
                var after: f32 = 0;
                var k = s.bands - 1;
                while (k > 0) : (k -= 1) {
                    const by = high(l[k], l[k + 1], per_line) - high(l[k - 1], l[k], per_line);
                    after = @max(after, room[c][k]) * std.math.pow(f32, 10, -3 * by);
                    room[c][k - 1] = @max(room[c][k - 1], after);
                }
                for (room[c][0..s.bands], 0..) |*r, i| {
                    r.* = @max(r.*, silence * @as(f32, @floatFromInt((l[i + 1] - l[i]) * s.many[g])) * (if (s.kind == 2) 0.125 else @as(f32, 1)));
                }
            }
            for (0..s.bands) |k| {
                const least = @min(room[0][k], room[1][k]) / 2;
                const apart = @log2(1 + power[0][k] / room[0][k]) + @log2(1 + power[1][k] / room[1][k]);
                const joint = @log2(1 + power[2][k] / least) + @log2(1 + power[3][k] / least);
                v.middle[g][k] = joint < apart;
                if (joint < apart) {
                    var it = v.walk(g, k);
                    while (it.next()) |at| for (v.c[0].x[at..][0..it.size], v.c[1].x[at..][0..it.size]) |*x, *y| {
                        const m = (x.* + y.*) / 2;
                        y.* = (x.* - y.*) / 2;
                        x.* = m;
                    };
                }
                for (&v.c, 0..) |*c, i| c.room[g][k] = if (joint < apart) least else room[i][k];
            }
        }
    }

    /// El tono de una banda, en la escala con la que se distinguen al oírlos.
    fn high(from: usize, end: usize, per_line: f32) f32 {
        const f = @as(f32, @floatFromInt(from + end)) / 2 * per_line;
        return 13 * std.math.atan(0.00076 * f) + 3.5 * std.math.atan((f / 7500) * (f / 7500));
    }

    fn pack(v: *Voice) void {
        const s = &v.shape;
        for (&v.c) |*c| {
            var last: ?i32 = null;
            for (0..s.groups) |g| {
                for (0..s.bands) |k| last = v.refine(c, g, k, last);
                v.choose(c, g);
            }
        }
        v.out.clearRetainingCapacity();
        var b: Bits = .{ .out = &v.out };
        b.put(3, 1);
        b.put(4, 0);
        b.put(1, 1);
        b.put(1, 0);
        b.put(2, s.kind);
        b.put(1, 0);
        if (s.kind == 2) {
            b.put(4, @intCast(s.bands));
            for (0..s.groups) |g| {
                for (1..s.many[g]) |_| b.put(1, 1);
                if (g + 1 < s.groups) b.put(1, 0);
            }
        } else {
            b.put(6, @intCast(s.bands));
            b.put(1, 0);
        }
        b.put(2, 1);
        for (0..s.groups) |g| for (v.middle[g][0..s.bands]) |m| b.put(1, @intFromBool(m));
        for (&v.c) |*c| v.write(c, &b);
        b.put(3, 7);
        if (b.have > 0) b.put(8 - b.have, 0);
    }

    /// Los pasos más grandes con los que una banda no yerra más de lo que se puede. Devuelve
    /// la última escala que va a escribirse, porque de una a otra no pueden saltar mucho.
    fn refine(v: *const Voice, c: *Channel, g: usize, k: usize, last: ?i32) ?i32 {
        const room = c.room[g][k];
        var it = v.walk(g, k);
        const from = it;
        var sum: f32 = 0;
        var roots: f32 = 0;
        var most: f32 = 0;
        while (it.next()) |at| for (c.x[at..][0..it.size]) |x| {
            sum += x * x;
            roots += @sqrt(@abs(x));
            most = @max(most, @abs(x));
        };
        const nothing = struct {
            fn nothing(o: *Channel, w: Walk, scale: *i32) void {
                var i = w;
                while (i.next()) |at| @memset(o.q[at..][0..i.size], 0);
                scale.* = none;
            }
        }.nothing;
        if (sum <= room) {
            nothing(c, from, &c.scales[g][k]);
            return last;
        }
        // Ningún valor puede pasar de 8191.
        const least: i32 = @intFromFloat(@ceil(100 + 4 * @log2(most) - 4.0 * 4.0 / 3.0 * 12.98));
        var level: i32 = @intFromFloat(@floor(100 + 8.0 / 3.0 * @log2(6.75 * room / roots)));
        const low = @max(0, least, if (last) |l| l - 60 else 0);
        const top = @min(255, if (last) |l| l + 60 else 255);
        level = std.math.clamp(level, @min(low, top), top);
        var up = false;
        while (true) {
            const wrong = v.round(c, from, level);
            if (wrong > room and level > low) {
                level -= 1;
                if (up) {
                    _ = v.round(c, from, level);
                    break;
                }
            } else if (wrong <= room * 0.9 and level < top and level + 1 > low) {
                // Aún cabe un paso más grande, si no se acaba de volver de él.
                if (!up and wrong > room * 0.5) break;
                up = true;
                level += 1;
            } else break;
        }
        it = from;
        var any = false;
        while (it.next()) |at| for (c.q[at..][0..it.size]) |q| {
            any = any or q != 0;
        };
        if (!any) {
            nothing(c, from, &c.scales[g][k]);
            return last;
        }
        c.scales[g][k] = level;
        return level;
    }

    /// Redondea una banda con esa escala y dice cuánto yerra.
    fn round(v: *const Voice, c: *Channel, from: Walk, level: i32) f32 {
        @setRuntimeSafety(false);
        const by = @exp2(-0.1875 * @as(f32, @floatFromInt(level - 100)));
        const step = @exp2(0.25 * @as(f32, @floatFromInt(level - 100)));
        var wrong: f32 = 0;
        var it = from;
        while (it.next()) |at| for (c.x[at..][0..it.size], c.q[at..][0..it.size]) |x, *q| {
            const size = @abs(x);
            const n: i32 = @intFromFloat(@min(@sqrt(size * @sqrt(size)) * by + 0.4054, 8191));
            q.* = if (x < 0) -n else n;
            const d = size - v.t.powers[@intCast(n)] * step;
            wrong += d * d;
        };
        return wrong;
    }

    const none = std.math.minInt(i32);

    /// Lo que ocupa una banda con un libro, o nada si no le cabe.
    fn weigh(c: *const Channel, w: Walk, book: usize) ?u32 {
        @setRuntimeSafety(false);
        const base = aac.bases[book - 1];
        const signed = book == 1 or book == 2 or book == 5 or book == 6;
        const n: usize = if (book <= 4) 4 else 2;
        const sizes = codes.books[book - 1].sizes;
        var sum: u32 = 0;
        var it = w;
        while (it.next()) |at| {
            var i = at;
            while (i < at + it.size) : (i += n) {
                var which: usize = 0;
                for (c.q[i..][0..n]) |q| {
                    const size = @abs(q);
                    if (signed) {
                        if (size > base / 2) return null;
                        which = which * base + @as(usize, @intCast(q + base / 2));
                        continue;
                    }
                    if (size >= base and book != 11) return null;
                    which = which * base + @min(size, 16);
                    if (size > 0) sum += 1;
                    if (book == 11 and size >= 16) sum += 2 * (31 - @as(u32, @clz(size))) - 3;
                }
                sum += sizes[which];
            }
        }
        return sum;
    }

    /// Qué libro usa cada banda, contando con que cambiar también ocupa.
    fn choose(v: *const Voice, c: *Channel, g: usize) void {
        const n = v.shape.bands;
        const change: u32 = if (v.shape.kind == 2) 7 else 9;
        const far = std.math.maxInt(u32) / 2;
        var cost: [12]u32 = @splat(0);
        var from: [64][12]u8 = undefined;
        for (0..n) |k| {
            const best = std.mem.indexOfMin(u32, &cost);
            const w = v.walk(g, k);
            const empty = c.scales[g][k] == none;
            var now: [12]u32 = undefined;
            for (&now, 0..) |*o, book| {
                const jump = cost[best] + change;
                const stays = k > 0 and cost[book] <= jump;
                from[k][book] = if (stays) @intCast(book) else @intCast(best);
                const fits = (book == 0) == empty;
                const own = if (!fits) far else if (empty) 0 else weigh(c, w, book) orelse far;
                o.* = @min(far, (if (stays) cost[book] else jump) + own);
            }
            cost = now;
        }
        var book: u8 = @intCast(std.mem.indexOfMin(u32, &cost));
        var k = n;
        while (k > 0) {
            k -= 1;
            c.books[g][k] = book;
            book = from[k][book];
        }
    }

    fn write(v: *const Voice, c: *const Channel, b: *Bits) void {
        const s = &v.shape;
        const wide: u6 = if (s.kind == 2) 3 else 5;
        const more = (@as(u32, 1) << @intCast(wide)) - 1;
        const gain = for (0..s.groups) |g| {
            const first = for (c.scales[g][0..s.bands]) |x| {
                if (x != none) break x;
            } else continue;
            break first;
        } else 100;
        b.put(8, @intCast(gain));
        for (0..s.groups) |g| {
            const books = c.books[g][0..s.bands];
            var k: usize = 0;
            while (k < books.len) {
                var n: u32 = 1;
                while (k + n < books.len and books[k + n] == books[k]) n += 1;
                b.put(4, books[k]);
                k += n;
                while (n >= more) : (n -= more) b.put(wide, more);
                b.put(wide, n);
            }
        }
        var last = gain;
        for (0..s.groups) |g| for (c.scales[g][0..s.bands]) |x| {
            if (x == none) continue;
            const by: usize = @intCast(x - last + 60);
            b.put(@intCast(codes.step_sizes[by]), codes.step_bits[by]);
            last = x;
        };
        // Ni golpes sueltos ni moldeado.
        b.put(3, 0);
        for (0..s.groups) |g| for (c.books[g][0..s.bands], 0..) |book, k| {
            if (book == 0) continue;
            var it = v.walk(g, k);
            while (it.next()) |at| spell(b, book, c.q[at..][0..it.size]);
        };
    }

    fn spell(b: *Bits, book: usize, all: []const i32) void {
        const base = aac.bases[book - 1];
        const signed = book == 1 or book == 2 or book == 5 or book == 6;
        const n: usize = if (book <= 4) 4 else 2;
        const own = codes.books[book - 1];
        var i: usize = 0;
        while (i < all.len) : (i += n) {
            const q = all[i..][0..n];
            var which: usize = 0;
            for (q) |x| which = which * base + if (signed) @as(usize, @intCast(x + base / 2)) else @min(@abs(x), 16);
            b.put(@intCast(own.sizes[which]), own.bits[which]);
            if (signed) continue;
            for (q) |x| if (x != 0) b.put(1, @intFromBool(x < 0));
            if (book == 11) for (q) |x| {
                const size = @abs(x);
                if (size < 16) continue;
                const bits: u5 = @intCast(31 - @clz(size));
                for (4..bits) |_| b.put(1, 1);
                b.put(1, 0);
                b.put(bits, size - (@as(u32, 1) << bits));
            };
        }
    }
};
