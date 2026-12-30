//! Escribir vídeo H.264, el que abren los móviles, los navegadores y cualquier reproductor.
//!
//! Cada imagen va en cuadros de 16x16. De cada uno se busca de dónde sale, entre lo que ya
//! está escrito de la misma imagen y lo que se movió desde la anterior, y se guarda solo lo
//! que falta, redondeado según la calidad. Los números se escriben con el contador
//! aritmético, que gasta menos de un bit cuando acierta lo que viene.
//!
//! La imagen de la que sale la siguiente la da el propio descifrador: lo que se escribe es
//! siempre lo que se verá, y si algo estuviera mal escrito se sabría al momento.

const std = @import("std");
const memory = @import("memory.zig");
const entropy = @import("entropy264.zig");
const pixels = @import("pixels264.zig");
const codes = @import("codes264.zig");
const crew = @import("crew.zig");
const h264 = @import("h264.zig");
const a = memory.a;
const must = memory.must;
const List = std.ArrayListUnmanaged;
const Plane = pixels.Plane(u8);
const P = pixels.Pixels(8);
const Move = h264.Move;
const Near = h264.Near;
const Part = h264.Part;
const still = h264.still;
const spots = h264.spots;
const halves = h264.halves;

/// Trozos en los que se parte una imagen, para hacerlos a la vez.
const most_slices = 8;
/// Lo más que puede ocupar un cuadro, con mucho margen.
const cube_room = 8192;

// ----------------------------------------------------------- bits sueltos

pub const Bits = struct {
    out: *List(u8),
    hold: u64 = 0,
    have: u6 = 0,

    pub fn put(b: *Bits, n: u6, v: u32) void {
        b.hold = b.hold << n | v;
        b.have += n;
        while (b.have >= 8) {
            b.have -= 8;
            must(b.out.append(a, @truncate(b.hold >> b.have)));
        }
    }

    fn number(b: *Bits, v: u32) void {
        const n: u6 = @intCast(32 - @clz(v + 1));
        b.put(n - 1, 0);
        b.put(n, v + 1);
    }

    fn signed(b: *Bits, v: i32) void {
        b.number(if (v > 0) @intCast(2 * v - 1) else @intCast(-2 * v));
    }

    /// Un uno y ceros hasta el byte.
    fn close(b: *Bits) void {
        b.put(1, 1);
        if (b.have > 0) b.put(8 - b.have, 0);
    }
};

/// Una pieza del vídeo, con su largo delante si `prefix`. Se añade un tres donde los datos
/// parecerían el comienzo de otra.
fn wrap(out: *List(u8), head: u8, data: []const u8, prefix: usize) void {
    const at = out.items.len;
    must(out.ensureUnusedCapacity(a, prefix + 1 + data.len * 3 / 2 + 1));
    out.appendNTimesAssumeCapacity(0, prefix);
    out.appendAssumeCapacity(head);
    var zeros: usize = 0;
    for (data) |c| {
        if (zeros == 2 and c <= 3) {
            out.appendAssumeCapacity(3);
            zeros = 0;
        }
        out.appendAssumeCapacity(c);
        zeros = if (c == 0) zeros + 1 else 0;
    }
    var size = out.items.len - at - prefix;
    var i = prefix;
    while (i > 0) : (size >>= 8) {
        i -= 1;
        out.items[at + i] = @truncate(size);
    }
}

// ---------------------------------------------------- contador aritmético

const Writer = struct {
    out: []u8 = &.{},
    n: usize = 0,
    low: u32 = 0,
    range: u32 = 510,
    /// Bits que faltan para completar un byte, en negativo.
    queue: i32 = -9,
    /// Bytes que esperan a saber si se les suma uno.
    waiting: usize = 0,
    states: entropy.States = undefined,

    inline fn shift(w: *Writer, by: u5) void {
        w.low <<= by;
        w.queue += by;
        if (w.queue >= 0) w.flush();
    }

    fn flush(w: *Writer) void {
        @setRuntimeSafety(false);
        const n: u5 = @intCast(w.queue + 10);
        const byte = w.low >> n;
        w.low &= (@as(u32, 1) << n) - 1;
        w.queue -= 8;
        if (byte & 0xFF == 0xFF) {
            w.waiting += 1;
            return;
        }
        const carry = byte >> 8;
        if (carry != 0) w.out[w.n - 1] += 1;
        for (0..w.waiting) |_| {
            w.out[w.n] = if (carry != 0) 0 else 0xFF;
            w.n += 1;
        }
        w.waiting = 0;
        w.out[w.n] = @truncate(byte);
        w.n += 1;
    }

    inline fn bit(w: *Writer, which: usize, v: bool) void {
        @setRuntimeSafety(false);
        const s = w.states[which];
        const small: u32 = codes.least[s >> 1][w.range >> 6 & 3];
        w.range -= small;
        if (@intFromBool(v) == s & 1) {
            w.states[which] = entropy.next_most[s];
            if (w.range >= 256) return;
        } else {
            w.low += w.range;
            w.range = small;
            w.states[which] = entropy.next_least[s];
        }
        const by: u5 = @intCast(@clz(w.range) - 23);
        w.range <<= by;
        w.shift(by);
    }

    inline fn even(w: *Writer, v: bool) void {
        w.low <<= 1;
        if (v) w.low += w.range;
        w.queue += 1;
        if (w.queue >= 0) w.flush();
    }

    /// Que no se acaba todavía.
    fn goOn(w: *Writer) void {
        w.range -= 2;
        if (w.range < 256) {
            w.range <<= 1;
            w.shift(1);
        }
    }

    fn end(w: *Writer) void {
        // El último bit es el uno con el que acaba la pieza.
        w.low = (w.low + w.range - 2) | 1;
        w.low <<= 10;
        w.queue += 10;
        while (w.queue >= 0) w.flush();
        if (w.queue > -8) {
            w.low <<= @intCast(-w.queue);
            w.queue = 0;
            w.flush();
        }
        for (0..w.waiting) |_| {
            w.out[w.n] = 0xFF;
            w.n += 1;
        }
        w.waiting = 0;
    }

    /// Lo que pasa de un tope, en pasos cada vez mayores.
    fn far(w: *Writer, value: u32, first: u5) void {
        var rest = value;
        var k = first;
        while (rest >= @as(u32, 1) << k) : (k += 1) {
            w.even(true);
            rest -= @as(u32, 1) << k;
        }
        w.even(false);
        while (k > 0) {
            k -= 1;
            w.even(rest >> k & 1 == 1);
        }
    }

    /// Los valores de un bloque, en el orden en que van. Alguno no es cero.
    fn block(w: *Writer, comptime kind: usize, values: []const i32) void {
        @setRuntimeSafety(false);
        const p = comptime entropy.Places.of(kind);
        var last = p.most - 1;
        while (values[last] == 0) last -= 1;
        for (values[0..@min(last + 1, p.most - 1)], 0..) |v, i| {
            const by = if (kind == 3) @min(i, 2) else i;
            w.bit(p.seen + by, v != 0);
            if (v != 0) w.bit(p.end + by, i == last);
        }
        var ones: usize = 1;
        var large: usize = 0;
        var i = last + 1;
        while (i > 0) {
            i -= 1;
            const value = values[i];
            if (value == 0) continue;
            const size: u32 = @abs(value);
            w.bit(p.size + if (large > 0) 0 else @min(4, ones), size > 1);
            if (size == 1) ones += 1 else {
                const rest = p.size + 5 + @min(if (kind == 3) @as(usize, 3) else 4, large);
                var n: u32 = 2;
                while (n < 15) : (n += 1) {
                    w.bit(rest, size > n);
                    if (size == n) break;
                } else w.far(size - 15, 0);
                large += 1;
            }
            w.even(value < 0);
        }
    }
};

// ---------------------------------------------------------- las cuentas

/// Por cuánto se multiplica cada valor para dividirlo por su paso, según la calidad.
const shares = blk: {
    const three = [6][3]i32{ .{ 13107, 5243, 8066 }, .{ 11916, 4660, 7490 }, .{ 10082, 4194, 6554 }, .{ 9362, 3647, 5825 }, .{ 8192, 3355, 5243 }, .{ 7282, 2893, 4559 } };
    break :blk spread(three);
};
const steps = spread(h264.steps4);

fn spread(three: [6][3]i32) [6][16]i32 {
    var out: [6][16]i32 = undefined;
    for (&out, three) |*row, own| for (row, 0..) |*o, i| {
        const odd = (i & 1) + (i >> 2 & 1);
        o.* = own[if (odd == 0) 0 else if (odd == 2) 1 else 2];
    };
    return out;
}

/// La diferencia entre dos bloques de 4x4, en ondas.
fn turn(x: [*]const u8, xs: usize, y: [*]const u8, ys: usize) [16]i32 {
    @setRuntimeSafety(false);
    const V = @Vector(4, i32);
    const two: @Vector(4, u5) = @splat(1);
    var r: [4]V = undefined;
    for (&r, 0..) |*o, i| {
        const p: @Vector(4, u8) = x[i * xs ..][0..4].*;
        const q: @Vector(4, u8) = y[i * ys ..][0..4].*;
        o.* = @as(V, p) - @as(V, q);
    }
    inline for (0..2) |_| {
        r = pixels.turn4(r);
        const s = r[0] + r[3];
        const t = r[1] + r[2];
        const u = r[1] - r[2];
        const v = r[0] - r[3];
        r = .{ s + t, (v << two) + u, s - t, v - (u << two) };
    }
    return @bitCast(@as([4][4]i32, .{ r[0], r[1], r[2], r[3] }));
}

/// Cómo se redondea: la calidad, y entre cuánto se parte lo que se suma antes de cortar. Con 3
/// hace falta algo más de medio paso para que cuente, y con 6, casi uno entero.
const Round = struct { quality: usize, part: i32 };

/// Redondea a pasos enteros. En `c` quedan los valores como los tendrá quien lo lea, y en
/// `out`, cuántos pasos, en su orden. Devuelve cuántos no son cero.
fn measure(c: *[16]i32, out: *[16]i32, how: Round) u8 {
    @setRuntimeSafety(false);
    const V = @Vector(16, i32);
    const by: u5 = @intCast(15 + how.quality / 6);
    const v: V = c.*;
    const add: V = @splat(@divTrunc(@as(i32, 1) << by, how.part));
    const size = (@as(V, @intCast(@abs(v))) * @as(V, shares[how.quality % 6]) + add) >> @splat(by);
    const zero: V = @splat(0);
    const count = std.simd.countTrues(size != zero);
    if (count == 0) {
        c.* = @splat(0);
        out.* = @splat(0);
        return 0;
    }
    const level = @select(i32, v < zero, -size, size);
    c.* = (level * @as(V, steps[how.quality % 6])) << @splat(@intCast(how.quality / 6));
    out.* = @shuffle(i32, level, undefined, @as(@Vector(16, i32), h264.zigzag4));
    return count;
}

/// Las medias, que ya vienen sumadas, van aparte y con el doble de paso.
fn measureMean(v: i32, how: Round) i32 {
    const by: u5 = @intCast(16 + how.quality / 6);
    const add = @divTrunc(@as(i32, 1) << by, how.part);
    const size = (@as(i32, @intCast(@abs(v))) * shares[how.quality % 6][0] + add) >> by;
    return if (v < 0) -size else size;
}

fn meanScale(quality: usize) i32 {
    return steps[quality % 6][0] << @intCast(quality / 6);
}

/// Lo que se parecen dos bloques: la suma de lo que se aparta cada punto.
fn apart(comptime n: usize, x: [*]const u8, xs: usize, y: [*]const u8, ys: usize, h: usize) u32 {
    @setRuntimeSafety(false);
    const V = @Vector(n, u8);
    var sum: @Vector(n, u16) = @splat(0);
    for (0..h) |i| {
        const p: V = x[i * xs ..][0..n].*;
        const q: V = y[i * ys ..][0..n].*;
        sum += @max(p, q) - @min(p, q);
    }
    return @reduce(.Add, sum);
}

/// Lo mismo contando en ondas, que se acerca más a lo que costará escribirlo.
fn rough(comptime n: usize, x: [*]const u8, xs: usize, y: [*]const u8, ys: usize, h: usize) u32 {
    @setRuntimeSafety(false);
    const V = @Vector(n, i16);
    const half = n / 2;
    const even = comptime blk: {
        var out: [2][half]i32 = undefined;
        for (0..half) |i| {
            out[0][i] = i * 2;
            out[1][i] = i * 2 + 1;
        }
        break :blk out;
    };
    // De las dos últimas sumas y restas basta la mayor: |p + q| + |p - q| es su doble.
    const pick = comptime blk: {
        var out: [2][half]i32 = undefined;
        for (0..half / 2) |i| for (0..2) |k| {
            out[0][i * 2 + k] = if (k == 0) i * 2 else ~@as(i32, i * 2);
            out[1][i * 2 + k] = if (k == 0) i * 2 + 1 else ~@as(i32, i * 2 + 1);
        };
        break :blk out;
    };
    var all: u32 = 0;
    var i: usize = 0;
    while (i < h) : (i += 4) {
        var d: [4]V = undefined;
        inline for (0..4) |k| {
            const p: @Vector(n, u8) = x[(i + k) * xs ..][0..n].*;
            const q: @Vector(n, u8) = y[(i + k) * ys ..][0..n].*;
            d[k] = @as(V, p) - @as(V, q);
        }
        const s = [4]V{ d[0] + d[1], d[0] - d[1], d[2] + d[3], d[2] - d[3] };
        const t = [4]V{ s[0] + s[2], s[1] + s[3], s[0] - s[2], s[1] - s[3] };
        var sum: @Vector(half, u16) = @splat(0);
        inline for (t) |row| {
            const p = @shuffle(i16, row, undefined, even[0]);
            const q = @shuffle(i16, row, undefined, even[1]);
            const u = @abs(p + q);
            const v = @abs(p - q);
            sum += @max(@shuffle(u16, u, v, pick[0]), @shuffle(u16, u, v, pick[1]));
        }
        all += @reduce(.Add, @as(@Vector(half, u32), sum));
    }
    return all;
}

/// Lo que cuesta más o menos escribir un movimiento, en bits.
inline fn weigh(m: Move, guess: Move) u32 {
    var out: u32 = 0;
    inline for (0..2) |i| {
        const d = @abs(@as(i32, m[i]) - guess[i]);
        out += 2 * (32 - @as(u32, @clz(d))) + 1;
    }
    return out;
}

/// Si lo que hay en un bloque es tan poco que no merece la pena: unos sueltos entre ceros.
fn worth(values: *const [16]i32) u32 {
    var out: u32 = 0;
    var gap: usize = 0;
    for (values) |v| {
        if (v == 0) {
            gap += 1;
            continue;
        }
        if (@abs(v) > 1) return 99;
        out += ([_]u32{ 3, 2, 2, 1, 1, 1 } ++ .{0} ** 10)[gap];
        gap = 0;
    }
    return out;
}

// ------------------------------------------------------- cuadro a cuadro

const Sort = enum { small, whole, moved, skipped };

/// Lo que se recuerda de un cuadro para los de al lado.
const Cube = struct {
    sort: Sort = .small,
    luma: u8 = 0,
    chroma: u8 = 0,
    means: u8 = 0,
    color_mode: u8 = 0,
    counts: [24]u8 = @splat(0),
    modes: [16]u8 = @splat(2),
    moves: [16]Move = @splat(still),
    steps: [16][2]u8 = @splat(.{ 0, 0 }),

    fn isStill(c: *const Cube) bool {
        return c.sort == .small or c.sort == .whole;
    }
};

const Found = struct { move: Move, cost: u32 };

const Coder = struct {
    p: *Print,
    w: Writer = .{},
    first: usize,
    end: usize,
    x: usize = 0,
    y: usize = 0,
    i: usize = 0,
    c: *Cube = undefined,
    left: ?*const Cube = null,
    up: ?*const Cube = null,
    has: pixels.Around = undefined,
    near: Near = .{},
    /// Los valores en su orden: dieciséis de luz y ocho de color.
    levels: [24][16]i32 = undefined,
    /// Y como los tendrá quien lo lea.
    turns: [24][16]i32 align(64) = undefined,
    full: [24]bool = @splat(false),
    means: [16]i32 = undefined,
    tones: [2][4]i32 = undefined,

    fn run(k: *Coder) void {
        const p = k.p;
        k.w.states = entropy.begin(@intFromBool(p.moving), @intCast(p.quality()));
        for (k.first..k.end) |y| for (0..p.wide) |x| {
            k.place(x, y);
            if (!(p.moving and k.change())) k.stay();
            if (y + 1 == k.end and x + 1 == p.wide) k.w.end() else k.w.goOn();
        };
    }

    fn place(k: *Coder, x: usize, y: usize) void {
        const p = k.p;
        k.x = x;
        k.y = y;
        k.i = y * p.wide + x;
        k.c = &p.cubes[k.i];
        k.c.* = .{};
        k.left = if (x > 0) &p.cubes[k.i - 1] else null;
        k.up = if (y > k.first) &p.cubes[k.i - p.wide] else null;
        k.has = .{ .left = k.left != null, .up = k.up != null, .corner = x > 0 and k.up != null, .right = k.up != null and x + 1 < p.wide };
    }

    const Spot = struct { from: [*]const u8, step: usize, to: [*]u8, stride: usize };

    /// El original y donde se va haciendo, en el punto `(x, y)` del cuadro.
    inline fn spot(k: *const Coder, plane: usize, x: usize, y: usize) Spot {
        const n: usize = if (plane == 0) 16 else 8;
        const from = &k.p.source[plane];
        const to = &k.p.made[plane];
        return .{ .from = from.at(k.x * n + x, k.y * n + y), .step = from.stride, .to = to.at(k.x * n + x, k.y * n + y), .stride = to.stride };
    }

    // ------------------------------------------ cuadros que no se mueven

    fn stay(k: *Coder) void {
        const mode, const cost = k.bestWhole();
        if (k.small(cost)) k.writeSmall() else k.whole(mode);
    }

    fn bestWhole(k: *Coder) struct { u8, u32 } {
        const s = k.spot(0, 0, 0);
        var best: u32 = std.math.maxInt(u32);
        var which: u8 = 2;
        for ([4]u8{ 2, 0, 1, 3 }) |mode| {
            if (mode == 0 and !k.has.up or mode == 1 and !k.has.left or mode == 3 and !k.has.corner) continue;
            P.guess16(s.to, s.stride, mode, k.has);
            const cost = rough(16, s.from, s.step, s.to, s.stride, 16) + k.p.price * 4;
            if (cost < best) {
                best = cost;
                which = mode;
            }
        }
        return .{ which, best };
    }

    /// Los vecinos de cada trozo de 4x4.
    fn around(k: *const Coder, n: usize) pixels.Around {
        const x, const y = spots[n];
        const h = &k.has;
        return .{
            .left = x > 0 or h.left,
            .up = y > 0 or h.up,
            .corner = if (x > 0 and y > 0) true else if (x > 0) h.up else if (y > 0) h.left else h.corner,
            .right = if (y == 0) (if (x < 3) h.up else h.right) else h264.early[n],
        };
    }

    /// La manera que se espera para un trozo, por los de al lado.
    fn usualMode(k: *const Coder, x: usize, y: usize) u8 {
        const l = if (x > 0) k.c.modes[y * 4 + x - 1] else if (k.left) |q| q.modes[y * 4 + 3] else return 2;
        const u = if (y > 0) k.c.modes[y * 4 + x - 4] else if (k.up) |q| q.modes[12 + x] else return 2;
        return @min(l, u);
    }

    /// Cada 4x4 por su lado. Falso si no mejora a `limit`; si no, queda hecho.
    fn small(k: *Coder, limit: u32) bool {
        const p = k.p;
        const c = k.c;
        var all = p.price * 24;
        c.luma = 0;
        for (0..16) |n| {
            const x: usize = spots[n][0];
            const y: usize = spots[n][1];
            const s = k.spot(0, x * 4, y * 4);
            const has = k.around(n);
            const usual = k.usualMode(x, y);
            var best: u32 = std.math.maxInt(u32);
            var which: u8 = 2;
            for (0..9) |i| {
                const mode: u8 = @intCast(i);
                switch (mode) {
                    0, 3, 7 => if (!has.up) continue,
                    1, 8 => if (!has.left) continue,
                    2 => {},
                    else => if (!(has.up and has.left and has.corner)) continue,
                }
                P.guess4(s.to, s.stride, mode, has);
                const cost = rough(4, s.from, s.step, s.to, s.stride, 4) + p.price * @as(u32, if (mode == usual) 1 else 4);
                if (cost < best) {
                    best = cost;
                    which = mode;
                }
            }
            all += best;
            if (all >= limit) {
                c.modes = @splat(2);
                c.counts = @splat(0);
                c.luma = 0;
                return false;
            }
            c.modes[y * 4 + x] = which;
            P.guess4(s.to, s.stride, which, has);
            k.turns[n] = turn(s.from, s.step, s.to, s.stride);
            const count = measure(&k.turns[n], &k.levels[n], .{ .quality = p.quality(), .part = 3 });
            c.counts[y * 4 + x] = count;
            if (count == 0) continue;
            c.luma |= @as(u8, 1) << @intCast(n / 4);
            P.add4(s.to, s.stride, &k.turns[n]);
        }
        c.sort = .small;
        return true;
    }

    fn writeSmall(k: *Coder) void {
        const w = &k.w;
        const c = k.c;
        if (k.p.moving) {
            w.bit(14, true);
            w.bit(17, false);
        } else w.bit(3 + k.firstKind(), false);
        for (spots) |s| {
            const usual = k.usualMode(s[0], s[1]);
            const mode = c.modes[@as(usize, s[1]) * 4 + s[0]];
            w.bit(68, mode == usual);
            if (mode == usual) continue;
            const v = if (mode > usual) mode - 1 else mode;
            for (0..3) |i| w.bit(69, v >> @intCast(i) & 1 == 1);
        }
        k.stillColor();
        k.writeColorMode();
        k.pattern();
        k.rest();
    }

    fn firstKind(k: *const Coder) usize {
        var by: usize = 0;
        if (k.left) |l| by += @intFromBool(l.sort != .small);
        if (k.up) |u| by += @intFromBool(u.sort != .small);
        return by;
    }

    /// El cuadro entero de una vez, con las dieciséis medias aparte.
    fn whole(k: *Coder, mode: u8) void {
        const p = k.p;
        const c = k.c;
        const w = &k.w;
        c.sort = .whole;
        const s = k.spot(0, 0, 0);
        P.guess16(s.to, s.stride, mode, k.has);
        const how: Round = .{ .quality = p.quality(), .part = 3 };
        var means: [16]i32 = undefined;
        c.luma = 0;
        for (spots, 0..) |at, n| {
            const o = k.spot(0, @as(usize, at[0]) * 4, @as(usize, at[1]) * 4);
            const t = &k.turns[n];
            const j = @as(usize, at[1]) * 4 + at[0];
            t.* = turn(o.from, o.step, o.to, o.stride);
            means[j] = t[0];
            t[0] = 0;
            c.counts[j] = measure(t, &k.levels[n], how);
            if (c.counts[j] > 0) c.luma = 15;
        }
        pixels.sums(&means);
        for (&k.means, h264.zigzag4) |*o, j| {
            means[j] = measureMean((means[j] + 1) >> 1, how);
            o.* = means[j];
            if (o.* != 0) c.means |= 1;
        }
        pixels.sums(&means);
        const scale = meanScale(p.quality());
        for (spots, 0..) |at, n| {
            const o = k.spot(0, @as(usize, at[0]) * 4, @as(usize, at[1]) * 4);
            k.turns[n][0] = (means[@as(usize, at[1]) * 4 + at[0]] * scale + 2) >> 2;
            P.add4(o.to, o.stride, &k.turns[n]);
        }

        k.stillColor();
        const kind: [5]usize = if (p.moving) .{ 18, 19, 19, 20, 20 } else .{ 6, 7, 8, 9, 10 };
        if (p.moving) w.bit(14, true);
        w.bit(if (p.moving) 17 else 3 + k.firstKind(), true);
        w.goOn();
        w.bit(kind[0], c.luma != 0);
        w.bit(kind[1], c.chroma != 0);
        if (c.chroma != 0) w.bit(kind[2], c.chroma == 2);
        w.bit(kind[3], mode >> 1 == 1);
        w.bit(kind[4], mode & 1 == 1);
        k.writeColorMode();
        k.rest();
    }

    fn stillColor(k: *Coder) void {
        var best: u32 = std.math.maxInt(u32);
        const b = k.spot(1, 0, 0);
        const r = k.spot(2, 0, 0);
        for (0..4) |i| {
            const mode: u8 = @intCast(i);
            if (mode == 1 and !k.has.left or mode == 2 and !k.has.up or mode == 3 and !k.has.corner) continue;
            var cost = k.p.price * @as(u32, if (mode == 0) 1 else 3);
            for ([2]Spot{ b, r }) |s| {
                P.guessColor(s.to, s.stride, mode, k.has);
                cost += rough(8, s.from, s.step, s.to, s.stride, 8);
            }
            if (cost < best) {
                best = cost;
                k.c.color_mode = mode;
            }
        }
        for ([2]Spot{ b, r }) |s| P.guessColor(s.to, s.stride, k.c.color_mode, k.has);
        _ = k.color(true);
        k.addColor();
    }

    fn writeColorMode(k: *Coder) void {
        var by: usize = 64;
        if (k.left) |l| by += @intFromBool(l.color_mode != 0);
        if (k.up) |u| by += @intFromBool(u.color_mode != 0);
        const mode = k.c.color_mode;
        k.w.bit(by, mode != 0);
        if (mode == 0) return;
        k.w.bit(67, mode > 1);
        if (mode > 1) k.w.bit(67, mode > 2);
    }

    // ---------------------------------------------------- lo que falta

    /// Lo que falta del color. Devuelve si falta algo.
    fn color(k: *Coder, third: bool) bool {
        const c = k.c;
        const how: Round = .{ .quality = k.p.colorQuality(), .part = if (third) 3 else 6 };
        const scale = meanScale(how.quality);
        c.chroma = 0;
        for (0..2) |plane| {
            var m: [4]i32 = undefined;
            var score: u32 = 0;
            for (0..4) |i| {
                const s = k.spot(1 + plane, (i & 1) * 4, (i >> 1) * 4);
                const n = 16 + plane * 4 + i;
                const t = &k.turns[n];
                t.* = turn(s.from, s.step, s.to, s.stride);
                m[i] = t[0];
                t[0] = 0;
                c.counts[n] = measure(t, &k.levels[n], how);
                if (c.counts[n] > 0) score += if (third) 99 else worth(&k.levels[n]);
            }
            if (score >= 7) c.chroma = 2 else for (0..4) |i| {
                const n = 16 + plane * 4 + i;
                c.counts[n] = 0;
                k.turns[n] = @splat(0);
            }
            var any = false;
            for (&k.tones[plane], pixels.sums2(m)) |*o, v| {
                o.* = measureMean(v, how);
                any = any or o.* != 0;
            }
            if (any) c.means |= @as(u8, 2) << @intCast(plane) else c.means &= ~(@as(u8, 2) << @intCast(plane));
            for (pixels.sums2(k.tones[plane]), 0..) |v, i| {
                const n = 16 + plane * 4 + i;
                k.turns[n][0] = (v * scale) >> 1;
                k.full[n] = c.counts[n] > 0 or v != 0;
            }
        }
        if (c.chroma == 0 and c.means & 6 != 0) c.chroma = 1;
        return c.chroma != 0;
    }

    fn addColor(k: *Coder) void {
        for (0..2) |plane| for (0..4) |i| {
            const n = 16 + plane * 4 + i;
            if (!k.full[n]) continue;
            const s = k.spot(1 + plane, (i & 1) * 4, (i >> 1) * 4);
            P.add4(s.to, s.stride, &k.turns[n]);
        };
    }

    fn pattern(k: *Coder) void {
        const c = k.c;
        const l: u8 = if (k.left) |q| q.luma else 15;
        const u: u8 = if (k.up) |q| q.luma else 15;
        for (0..4) |i| {
            const beside = if (i & 1 == 1) c.luma >> @intCast(i - 1) & 1 else l >> @intCast(i + 1) & 1;
            const above = if (i & 2 == 2) c.luma >> @intCast(i - 2) & 1 else u >> @intCast(i + 2) & 1;
            k.w.bit(73 + @as(usize, 1 - beside) + 2 * @as(usize, 1 - above), c.luma >> @intCast(i) & 1 == 1);
        }
        const near = [2]u8{ if (k.left) |q| q.chroma else 0, if (k.up) |q| q.chroma else 0 };
        k.w.bit(77 + @as(usize, @intFromBool(near[0] != 0)) + 2 * @as(usize, @intFromBool(near[1] != 0)), c.chroma != 0);
        if (c.chroma != 0) k.w.bit(81 + @as(usize, @intFromBool(near[0] == 2)) + 2 * @as(usize, @intFromBool(near[1] == 2)), c.chroma == 2);
    }

    /// Si los de al lado llevan algo, para elegir el contador.
    fn filled(k: *const Coder, at: usize) usize {
        const outside: u8 = @intFromBool(k.c.isStill());
        const own = &k.c.counts;
        const row: usize, const base: usize = if (at < 16) .{ 4, 0 } else .{ 2, at & ~@as(usize, 3) };
        const x = (at - base) % row;
        const y = (at - base) / row;
        const beside = if (x > 0) own[at - 1] else if (k.left) |q| q.counts[at + row - 1] else outside;
        const above = if (y > 0) own[at - row] else if (k.up) |q| q.counts[at + row * (row - 1)] else outside;
        return @as(usize, @intFromBool(beside != 0)) + 2 * @as(usize, @intFromBool(above != 0));
    }

    fn mean(k: *const Coder, which: u3) usize {
        const outside: u8 = if (k.c.isStill()) 7 else 0;
        const l = if (k.left) |q| q.means else outside;
        const u = if (k.up) |q| q.means else outside;
        return @as(usize, l >> which & 1) + 2 * @as(usize, u >> which & 1);
    }

    /// Escribe lo que falta de todo el cuadro.
    fn rest(k: *Coder) void {
        const w = &k.w;
        const c = k.c;
        if (c.luma == 0 and c.chroma == 0 and c.sort != .whole) return;
        // La calidad no cambia de un cuadro a otro.
        w.bit(60, false);
        if (c.sort == .whole) {
            const any = c.means & 1 == 1;
            w.bit(85 + k.mean(0), any);
            if (any) w.block(0, &k.means);
        }
        for (spots, 0..) |s, n| {
            if (c.luma >> @intCast(n / 4) & 1 == 0) continue;
            const at = @as(usize, s[1]) * 4 + s[0];
            const any = c.counts[at] > 0;
            w.bit(@as(usize, if (c.sort == .whole) 89 else 93) + k.filled(at), any);
            if (!any) continue;
            if (c.sort == .whole) w.block(1, k.levels[n][1..]) else w.block(2, &k.levels[n]);
        }
        if (c.chroma == 0) return;
        for (0..2) |plane| {
            const any = c.means >> @intCast(1 + plane) & 1 == 1;
            w.bit(97 + k.mean(@intCast(1 + plane)), any);
            if (any) w.block(3, &k.tones[plane]);
        }
        if (c.chroma == 2) for (16..24) |n| {
            const any = c.counts[n] > 0;
            w.bit(101 + k.filled(n), any);
            if (any) w.block(4, k.levels[n][1..]);
        };
    }

    // ---------------------------------------------------------- movimiento

    /// Un cuadro que sale de la imagen anterior. Falso si sale mejor de sí mismo.
    fn change(k: *Coder) bool {
        const p = k.p;
        const c = k.c;
        k.surround();
        const calm = k.near.drift();
        k.fetch(halves[0][0], calm);
        c.sort = .moved;
        if (!k.missing()) {
            c.sort = .skipped;
            c.moves = @splat(calm);
            k.writeSkip(true);
            return true;
        }

        const plan, const moves, const cost = k.seek();
        // Donde aparece algo nuevo es mejor no buscarlo en la anterior.
        if (cost > p.price * 60) {
            c.sort = .whole;
            const mode, const own = k.bestWhole();
            if (own < cost or own < cost * 2 and own > p.price * 200) {
                if (k.small(@min(own, cost))) {
                    k.writeSkip(false);
                    k.writeSmall();
                    return true;
                }
                if (own < cost) {
                    k.writeSkip(false);
                    k.whole(mode);
                    return true;
                }
            }
            c.sort = .moved;
        }

        const parts: []const Part = if (plan < 3) halves[plan] else &four;
        for (parts, moves[0..parts.len]) |part, move| k.fetch(part, move);
        _ = k.missing();
        k.writeSkip(false);
        const w = &k.w;
        w.bit(14, false);
        w.bit(15, plan == 1 or plan == 2);
        if (plan == 1 or plan == 2) w.bit(17, plan == 1) else w.bit(16, plan == 3);
        if (plan == 3) for (0..4) |_| w.bit(21, true);
        for (parts, moves[0..parts.len], 0..) |part, move, n| {
            k.step(part, move, k.near.aim(0, part, n, 0));
            k.near.set(0, part, 0, move);
        }
        for (0..4) |y| c.moves[y * 4 ..][0..4].* = k.near.moves[0][Near.at(0, y)..][0..4].*;
        k.pattern();
        k.rest();
        for (spots, 0..) |at, n| {
            if (!k.full[n]) continue;
            const s = k.spot(0, @as(usize, at[0]) * 4, @as(usize, at[1]) * 4);
            P.add4(s.to, s.stride, &k.turns[n]);
        }
        k.addColor();
        return true;
    }

    fn writeSkip(k: *Coder, skipped: bool) void {
        var by: usize = 11;
        if (k.left) |l| by += @intFromBool(l.sort != .skipped);
        if (k.up) |u| by += @intFromBool(u.sort != .skipped);
        k.w.bit(by, skipped);
    }

    /// Trae los movimientos de los vecinos.
    fn surround(k: *Coder) void {
        const refs = &k.near.refs[0];
        const moves = &k.near.moves[0];
        refs.* = @splat(-2);
        moves.* = @splat(still);
        const set = struct {
            fn set(n: *Near, at: usize, c: *const Cube, from: usize) void {
                n.refs[0][at] = if (c.isStill()) -1 else 0;
                n.moves[0][at] = c.moves[from];
            }
        }.set;
        if (k.left) |l| for (0..4) |j| set(&k.near, Near.at(0, j) - 1, l, j * 4 + 3);
        if (k.up) |u| for (0..4) |i| set(&k.near, Near.at(i, 0) - 8, u, 12 + i);
        const before = k.p.cubes[k.i -| k.p.wide..];
        if (k.has.right) set(&k.near, Near.at(4, 0) - 8, &before[1], 12);
        if (k.has.corner) set(&k.near, 0, &k.p.cubes[k.i - k.p.wide - 1], 15);
    }

    /// Trae de la imagen anterior una parte, luz y color, movida.
    fn fetch(k: *Coder, part: Part, move: Move) void {
        const px = k.x * 16 + @as(usize, part.x) * 4;
        const py = k.y * 16 + @as(usize, part.y) * 4;
        const w = @as(usize, part.w) * 4;
        const h = @as(usize, part.h) * 4;
        for (k.p.before, &k.p.made, 0..) |*from, *to, n| {
            const x = @as(i32, @intCast(px * 4)) + move[0];
            const y = @as(i32, @intCast(py * 4)) + move[1];
            if (n == 0) P.moveLight(from, x, y, w, h, to.at(px, py), to.stride) else P.moveColor(from, x, y, w / 2, h / 2, to.at(px / 2, py / 2), to.stride);
        }
    }

    /// Lo que falta tras traer un cuadro de la imagen anterior. Falso si no falta nada.
    fn missing(k: *Coder) bool {
        const c = k.c;
        const how: Round = .{ .quality = k.p.quality(), .part = 6 };
        c.luma = 0;
        var all: u32 = 0;
        var scores: [4]u32 = @splat(0);
        for (spots, 0..) |at, n| {
            const s = k.spot(0, @as(usize, at[0]) * 4, @as(usize, at[1]) * 4);
            k.turns[n] = turn(s.from, s.step, s.to, s.stride);
            const count = measure(&k.turns[n], &k.levels[n], how);
            c.counts[@as(usize, at[1]) * 4 + at[0]] = count;
            k.full[n] = count > 0;
            if (count > 0) scores[n / 4] += worth(&k.levels[n]);
        }
        for (&scores) |*s| {
            if (s.* < 4) s.* = 0;
            all += s.*;
        }
        for (scores, 0..) |s, q| {
            if (s > 0 and all >= 6) {
                c.luma |= @as(u8, 1) << @intCast(q);
                continue;
            }
            for (q * 4..q * 4 + 4) |n| {
                k.full[n] = false;
                c.counts[@as(usize, spots[n][1]) * 4 + spots[n][0]] = 0;
            }
        }
        return k.color(false) or c.luma != 0;
    }

    /// Escribe cuánto se aparta un movimiento de lo esperado.
    fn step(k: *Coder, part: Part, move: Move, guess: Move) void {
        const own = &k.c.steps;
        const at = @as(usize, part.y) * 4 + part.x;
        const l: [2]u8 = if (part.x > 0) own[at - 1] else if (k.left) |q| q.steps[at + 3] else .{ 0, 0 };
        const u: [2]u8 = if (part.y > 0) own[at - 4] else if (k.up) |q| q.steps[at + 12] else .{ 0, 0 };
        var size: [2]u8 = undefined;
        const w = &k.w;
        for (0..2) |i| {
            const d = @as(i32, move[i]) - guess[i];
            const n = @abs(d);
            size[i] = @intCast(@min(n, 100));
            const near = @as(u32, l[i]) + u[i];
            const base = 40 + 7 * i;
            w.bit(base + @as(usize, @intFromBool(near > 2)) + @intFromBool(near > 32), n > 0);
            if (n == 0) continue;
            var which: usize = 3;
            var v: u32 = 1;
            while (v < 9) : (v += 1) {
                w.bit(base + which, n > v);
                if (n == v) break;
                if (which < 6) which += 1;
            } else w.far(n - 9, 3);
            w.even(d < 0);
        }
        for (part.y..part.y + part.h) |y| @memset(own[y * 4 + part.x ..][0..part.w], size);
    }

    /// Busca de dónde sale el cuadro: cómo partirlo (entero, en filas, en columnas o en
    /// cuatro), los movimientos y lo que cuesta.
    fn seek(k: *Coder) struct { usize, [4]Move, u32 } {
        const p = k.p;
        const fresh = k.near;
        const n = &fresh.moves[0];
        const zero = Near.at(0, 0);
        const old = p.moves;
        const starts = [8]Move{
            fresh.expect(0, 0, 0, 4, 0),                   still,                                              n[zero - 1], n[zero - 8], n[zero - 4], old[k.i],
            if (k.x + 1 < p.wide) old[k.i + 1] else still, if (k.y + 1 < p.tall) old[k.i + p.wide] else still,
        };
        const one = k.search(halves[0][0], starts[0], &starts, true);
        var best: struct { usize, [4]Move, u32 } = .{ 0, @splat(one.move), one.cost + p.price };
        if (one.cost < p.price * 48) return best;

        defer k.near = fresh;
        var moves: [4]Move = undefined;
        var sum = p.price * 7;
        for (four, &moves, 0..) |part, *m, i| {
            const f = k.search(part, k.near.aim(0, part, i, 0), &.{ one.move, if (i > 0) moves[i - 1] else one.move, if (i == 3) moves[1] else one.move }, false);
            m.* = f.move;
            sum += f.cost;
            k.near.set(0, part, 0, f.move);
        }
        if (sum < best[2]) best = .{ 3, moves, sum };
        // Partirlo en dos solo merece la pena si en cuatro ya iba casi igual de bien.
        if (sum < one.cost + one.cost / 8) for (1..3) |plan| {
            k.near = fresh;
            var two: [4]Move = undefined;
            var cost = p.price * 3;
            for (halves[plan], two[0..2], 0..) |part, *m, i| {
                const pair: [2]Move = if (plan == 1) .{ moves[i * 2], moves[i * 2 + 1] } else .{ moves[i], moves[i + 2] };
                const f = k.search(part, k.near.aim(0, part, i, 0), &.{ pair[0], pair[1], one.move }, false);
                m.* = f.move;
                cost += f.cost;
                k.near.set(0, part, 0, f.move);
            }
            if (cost < best[2]) best = .{ plan, two, cost };
        };
        return best;
    }

    fn search(k: *const Coder, part: Part, guess: Move, starts: []const Move, wide: bool) Found {
        return switch (part.w) {
            inline 2, 4 => |n| k.searchSize(@as(usize, n) * 4, part, guess, starts, wide),
            else => unreachable,
        };
    }

    fn searchSize(k: *const Coder, comptime w: usize, part: Part, guess: Move, starts: []const Move, wide: bool) Found {
        @setRuntimeSafety(false);
        const p = k.p;
        const from = &p.source[0];
        const to = &p.before[0];
        const h = @as(usize, part.h) * 4;
        const px: i32 = @intCast(k.x * 16 + @as(usize, part.x) * 4);
        const py: i32 = @intCast(k.y * 16 + @as(usize, part.y) * 4);
        const own = from.at(@intCast(px), @intCast(py));
        const V = @Vector(2, i32);
        const size: V = .{ @intCast(to.width), @intCast(to.height) };
        const box: V = .{ w, @intCast(h) };
        const at: V = .{ px, py };
        // Hasta dónde se puede ir, contando con lo que admite el formato.
        const low = @max(-at - @as(V, @splat(24)), V{ -2000, -500 });
        const high = @min(size - at + @as(V, @splat(8)), V{ 2000, 500 });
        const price = p.price;

        const Look = struct {
            fn whole(o: anytype, m: V) u32 {
                const q = o.at + m;
                const bits = o.price * weigh(.{ @intCast(m[0] * 4), @intCast(m[1] * 4) }, o.guess);
                if (@reduce(.And, q >= @as(V, @splat(0))) and @reduce(.And, q + o.box <= o.size)) {
                    return apart(w, o.own, o.stride, o.to.at(@intCast(q[0]), @intCast(q[1])), o.to.stride, o.h) + bits;
                }
                var room: [256]u8 align(16) = undefined;
                P.moveLight(o.to, q[0] * 4, q[1] * 4, w, o.h, &room, w);
                return apart(w, o.own, o.stride, &room, w, o.h) + bits;
            }
            fn fine(o: anytype, m: V) u32 {
                var room: [256]u8 align(16) = undefined;
                const q = o.at * @as(V, @splat(4)) + m;
                P.moveLight(o.to, q[0], q[1], w, o.h, &room, w);
                return rough(w, o.own, o.stride, &room, w, o.h) + o.price * weigh(.{ @intCast(m[0]), @intCast(m[1]) }, o.guess);
            }
        };
        const o = .{ .at = at, .box = box, .size = size, .own = own, .stride = from.stride, .to = to, .h = h, .price = price, .guess = guess };

        var best: V = @splat(0);
        var cost: u32 = std.math.maxInt(u32);
        for (starts, 0..) |s, i| {
            const m = std.math.clamp((@as(V, .{ s[0], s[1] }) + @as(V, @splat(2))) >> @splat(2), low, high);
            const repeated = for (starts[0..i]) |t| {
                if (t[0] == s[0] and t[1] == s[1]) break true;
            } else false;
            if (repeated) continue;
            const v = Look.whole(o, m);
            if (v < cost) {
                cost = v;
                best = m;
            }
        }
        // Se prueba alrededor, de lejos solo si lo que hay no se parece.
        const area: u32 = @intCast(w * h);
        var by: i32 = if (wide and cost > area * 6) 16 else if (wide and cost > area * 2) 4 else 2;
        var turns_: usize = 0;
        while (by > 0) {
            const center = best;
            for (cross[0..4]) |d| {
                const m = std.math.clamp(center + @as(V, d) * @as(V, @splat(by)), low, high);
                const v = Look.whole(o, m);
                if (v < cost) {
                    cost = v;
                    best = m;
                }
            }
            turns_ += 1;
            if (@reduce(.And, best == center) or turns_ > 24) by >>= 1;
        }
        // Y entre un punto y el siguiente.
        best *= @splat(4);
        cost = Look.fine(o, best);
        const around_: []const [2]i32 = if (wide) &cross else cross[0..4];
        for ([2]i32{ 2, 1 }) |fine| {
            const center = best;
            for (around_) |d| {
                const m = center + @as(V, d) * @as(V, @splat(fine));
                const v = Look.fine(o, m);
                if (v < cost) {
                    cost = v;
                    best = m;
                }
            }
        }
        return .{ .move = .{ @intCast(best[0]), @intCast(best[1]) }, .cost = cost };
    }
};

const cross = [8][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 1, 1 }, .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 } };
const four = [4]Part{ .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .{ .x = 2, .y = 0, .w = 2, .h = 2 }, .{ .x = 0, .y = 2, .w = 2, .h = 2 }, .{ .x = 2, .y = 2, .w = 2, .h = 2 } };

// ------------------------------------------------------------- el vídeo

pub const Failure = error{Failed};

pub const Print = struct {
    /// En puntos, y en cuadros de 16x16.
    width: usize,
    height: usize,
    wide: usize,
    tall: usize,
    fps: u32,
    /// De 0 a 51: cuanto más, peor y más pequeño.
    level: usize,
    image: []const u32 = &.{},
    source: [3]Plane = undefined,
    made: [3]Plane = undefined,
    /// La anterior, ya terminada.
    before: *const [3]Plane = undefined,
    cubes: []Cube,
    /// Hacia dónde se movió cada cuadro en la anterior.
    moves: []Move,
    decoder: h264.Decoder = .{},
    moving: bool = false,
    price: u32 = 0,
    /// Las que van desde la última que no depende de otras.
    since: usize = 0,
    keys: u32 = 0,
    /// Suavizar las junturas. Solo se quita en las pruebas.
    soft: bool = true,
    /// Los trozos y la imagen entera, según van en el archivo.
    slices: [most_slices][]u8 = @splat(&.{}),
    ends: [most_slices]usize = undefined,
    out: List(u8) = .empty,
    scrap: List(u8) = .empty,
    head: List(u8) = .empty,

    pub fn open(width: usize, height: usize, fps: u32, level: usize) *Print {
        const wide = (width + 15) / 16;
        const tall = (height + 15) / 16;
        const p = memory.create(Print);
        p.* = .{
            .width = width,
            .height = height,
            .wide = wide,
            .tall = tall,
            .fps = fps,
            .level = level,
            .cubes = must(a.alloc(Cube, wide * tall)),
            .moves = must(a.alloc(Move, wide * tall)),
        };
        @memset(p.moves, still);
        for ([2]*[3]Plane{ &p.source, &p.made }) |planes| for (planes, 0..) |*o, i| {
            const n: usize = if (i == 0) 16 else 8;
            const data = must(a.alignedAlloc(u8, 64, wide * tall * n * n));
            o.* = .{ .data = data, .stride = wide * n, .width = wide * n, .height = tall * n };
        };
        p.describe();
        return p;
    }

    pub fn close(p: *Print) void {
        for ([2]*[3]Plane{ &p.source, &p.made }) |planes| for (planes) |o| a.free(@as([]align(64) u8, @alignCast(o.data)));
        for (p.slices) |s| a.free(s);
        p.decoder.deinit();
        p.out.deinit(a);
        p.scrap.deinit(a);
        p.head.deinit(a);
        a.free(p.cubes);
        a.free(p.moves);
        a.destroy(p);
    }

    /// Lo que cambia de una imagen a la siguiente se ve menos.
    fn quality(p: *const Print) usize {
        return @min(p.level + @intFromBool(p.moving), 51);
    }

    fn colorQuality(p: *const Print) usize {
        return @intCast(h264.colorQuality(@intCast(p.quality()), 0));
    }

    fn pieces(p: *const Print) usize {
        return std.math.clamp(p.tall / 8, 1, most_slices);
    }

    /// La cabecera de la pista (`avcC`): cómo son las imágenes.
    fn describe(p: *Print) void {
        const cubes = p.wide * p.tall;
        const speed = cubes * p.fps;
        const limits = [_][3]usize{ .{ 30, 1620, 40500 }, .{ 31, 3600, 108000 }, .{ 32, 5120, 216000 }, .{ 40, 8192, 245760 }, .{ 42, 8704, 522240 }, .{ 50, 22080, 589824 }, .{ 51, 36864, 983040 } };
        const which: u8 = for (limits) |l| {
            if (cubes <= l[1] and speed <= l[2]) break @intCast(l[0]);
        } else 52;
        var series: List(u8) = .empty;
        defer series.deinit(a);
        var b: Bits = .{ .out = &series };
        b.put(8, 77);
        b.put(8, 0);
        b.put(8, which);
        b.number(0);
        b.number(0); // cuatro bits para el número de cada imagen
        b.number(2); // se enseñan según llegan
        b.number(1); // cada una depende solo de la anterior
        b.put(1, 0);
        b.number(@intCast(p.wide - 1));
        b.number(@intCast(p.tall - 1));
        b.put(2, 3);
        const spare = [2]usize{ p.wide * 16 - p.width, p.tall * 16 - p.height };
        // Con el color a la mitad, los bordes sobran de dos en dos.
        const cut = spare[0] / 2 + spare[1] / 2 > 0;
        b.put(1, @intFromBool(cut));
        if (cut) for ([4]usize{ 0, spare[0] / 2, 0, spare[1] / 2 }) |v| b.number(@intCast(v));
        b.put(1, 1);
        b.put(2, 0);
        // Los colores son los de una pantalla de alta definición.
        b.put(1, 1);
        b.put(3, 5);
        b.put(2, 1);
        for (0..3) |_| b.put(8, 1);
        b.put(1, 0);
        b.put(1, 1);
        b.put(32, 1);
        b.put(32, p.fps * 2);
        b.put(1, 1);
        b.put(3, 0);
        // Ninguna espera a otra para enseñarse.
        b.put(1, 1);
        b.put(1, 1);
        for ([6]u32{ 0, 0, 13, 11, 0, 1 }) |v| b.number(v);
        b.close();

        var look: List(u8) = .empty;
        defer look.deinit(a);
        b = .{ .out = &look };
        b.number(0);
        b.number(0);
        b.put(2, 2);
        for (0..3) |_| b.number(0);
        b.put(3, 0);
        for (0..3) |_| b.signed(0);
        b.put(3, 4);
        b.close();

        const h = &p.head;
        must(h.appendSlice(a, &.{ 1, 77, 0, which, 0xFF, 0xE1 }));
        for ([2]*List(u8){ &series, &look }, [2]u8{ 0x67, 0x68 }, 0..) |own, kind, i| {
            if (i == 1) must(h.append(a, 1));
            wrap(h, kind, own.items, 2);
        }
        p.decoder.setup(h.items) catch unreachable;
    }

    pub const Sample = struct { data: []const u8, key: bool };

    /// Una imagen más, de puntos `0x00RRGGBB`. Lo que devuelve vale hasta la siguiente.
    pub fn add(p: *Print, image: []const u32) Failure!Sample {
        p.image = image;
        crew.run(p.tall, p, Ink.run);
        const key = p.since == 0 or p.since >= p.fps * 2 or p.isOther();
        if (key) {
            p.since = 0;
            p.keys +%= 1;
        }
        p.moving = !key;
        p.price = @intFromFloat(@max(1, @round(@exp2(@as(f32, @floatFromInt(p.quality())) / 6 - 2))));

        const n = p.pieces();
        crew.run(n, p, slice);

        p.out.clearRetainingCapacity();
        for (p.slices[0..n], p.ends[0..n], 0..) |data, end, i| {
            p.scrap.clearRetainingCapacity();
            p.start(i * p.tall / n);
            must(p.scrap.appendSlice(a, data[0..end]));
            wrap(&p.out, if (key) 0x65 else 0x41, p.scrap.items, 4);
        }
        p.decoder.decode(p.out.items, @truncate(p.since)) catch return error.Failed;
        const last = p.decoder.last orelse return error.Failed;
        p.before = &last.planes;
        for (p.moves, p.cubes) |*m, c| m.* = c.moves[5];
        p.since += 1;
        return .{ .data = p.out.items, .key = key };
    }

    /// Si no se parece en nada a la anterior: ha cambiado el plano.
    fn isOther(p: *const Print) bool {
        const now = &p.source[0];
        const old = &p.before[0];
        var sum: usize = 0;
        var y: usize = 0;
        while (y < now.height) : (y += 4) {
            var x: usize = 0;
            while (x < now.width) : (x += 16) sum += apart(16, now.at(x, y), 0, old.at(x, y), 0, 1);
        }
        return sum > now.width * (now.height / 4) * 28;
    }

    /// Lo que va delante de un trozo.
    fn start(p: *Print, row: usize) void {
        var b: Bits = .{ .out = &p.scrap };
        b.number(@intCast(row * p.wide));
        b.number(if (p.moving) 5 else 7);
        b.number(0);
        b.put(4, @intCast(p.since & 15));
        // Dos seguidas que no dependen de otras tienen que llevar distinto número.
        if (!p.moving) b.number(p.keys & 1);
        b.put(if (p.moving) 3 else 2, 0);
        if (p.moving) b.number(0);
        b.signed(@as(i32, @intCast(p.quality())) - 26);
        b.number(@intFromBool(!p.soft));
        if (p.soft) for (0..2) |_| b.signed(0);
        while (b.have > 0) b.put(1, 1);
    }

    fn slice(p: *Print, i: usize) void {
        const n = p.pieces();
        const first = i * p.tall / n;
        const end = (i + 1) * p.tall / n;
        const room = (end - first) * p.wide * cube_room / 8 + cube_room;
        if (p.slices[i].len < room) {
            a.free(p.slices[i]);
            p.slices[i] = must(a.alloc(u8, room));
        }
        var k: Coder = .{ .p = p, .first = first, .end = end };
        k.w.out = p.slices[i];
        k.run();
        p.ends[i] = k.w.n;
    }
};

/// Pasa de rojo, verde y azul a luz y dos colores, estos a la mitad de tamaño.
const Ink = struct {
    p: *const Print,

    const kr = 0.2126;
    const kb = 0.0722;
    fn fixed(x: f64) i32 {
        return @intFromFloat(@round(x * (1 << 16)));
    }
    const light = [3]i32{ fixed(kr * 219.0 / 255.0), fixed((1 - kr - kb) * 219.0 / 255.0), fixed(kb * 219.0 / 255.0) };
    const blue = [3]i32{ fixed(-kr / (2 * (1 - kb)) * 224.0 / 255.0), fixed(-(1 - kr - kb) / (2 * (1 - kb)) * 224.0 / 255.0), fixed(112.0 / 255.0) };
    const red = [3]i32{ fixed(112.0 / 255.0), fixed(-(1 - kr - kb) / (2 * (1 - kr)) * 224.0 / 255.0), fixed(-kb / (2 * (1 - kr)) * 224.0 / 255.0) };

    /// Una fila de cuadros.
    fn run(p: *Print, i: usize) void {
        const k: Ink = .{ .p = p };
        for (i * 16..i * 16 + 16) |y| k.shine(y);
        for (i * 8..i * 8 + 8) |y| k.tint(y);
    }

    fn row(k: Ink, y: usize) []const u32 {
        return k.p.image[@min(y, k.p.height - 1) * k.p.width ..][0..k.p.width];
    }

    fn shine(k: Ink, y: usize) void {
        @setRuntimeSafety(false);
        const from = k.row(y);
        const plane = &k.p.source[0];
        const to = plane.at(0, y);
        const n = 8;
        const V = @Vector(n, i32);
        var x: usize = 0;
        while (x < plane.width) : (x += n) {
            var c: @Vector(n, u32) = undefined;
            if (x + n <= from.len) c = from[x..][0..n].* else for (0..n) |i| {
                c[i] = from[@min(x + i, from.len - 1)];
            }
            var sum: V = @splat((16 << 16) + (1 << 15));
            inline for (light, .{ 16, 8, 0 }) |by, at| sum += @as(V, @intCast(c >> @splat(at) & @as(@Vector(n, u32), @splat(255)))) * @as(V, @splat(by));
            to[x..][0..n].* = @as(@Vector(n, u8), @intCast(sum >> @splat(16)));
        }
    }

    fn tint(k: Ink, y: usize) void {
        @setRuntimeSafety(false);
        const rows = [2][]const u32{ k.row(y * 2), k.row(y * 2 + 1) };
        const last = rows[0].len - 1;
        const cb = k.p.source[1].at(0, y);
        const cr = k.p.source[2].at(0, y);
        // Cada color cae sobre un punto par: pesa el doble que los de sus lados.
        const mask = 0xFF00FF;
        for (0..k.p.source[1].width) |x| {
            const at = @min(x * 2, last);
            var two: u32 = 0;
            var one: u32 = 0;
            for (rows) |r| for ([4]u32{ r[at -| 1], r[at], r[at], r[@min(at + 1, last)] }) |c| {
                two += c & mask;
                one += c >> 8 & 255;
            };
            const c = [3]i32{ @intCast(two >> 16), @intCast(one), @intCast(two & 0xFFFF) };
            var sums = [2]i32{ (128 << 19) + (1 << 18), (128 << 19) + (1 << 18) };
            inline for (0..3) |i| {
                sums[0] += c[i] * blue[i];
                sums[1] += c[i] * red[i];
            }
            cb[x] = @intCast(sums[0] >> 19);
            cr[x] = @intCast(sums[1] >> 19);
        }
    }
};

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Una escena con degradados, ruido y cosas que se mueven, giran y cambian de golpe.
fn scene(image: []u32, w: usize, t: usize) void {
    const s: f32 = @floatFromInt(t);
    for (image, 0..) |*o, i| {
        const x: f32 = @floatFromInt(i % w);
        const y: f32 = @floatFromInt(i / w);
        var c = [3]f32{ 90 + 60 * @sin((x + s * 1.3) * 0.05), 120 + 50 * @cos(y * 0.07 - s * 0.1), 140 + x * 0.2 };
        const dx = x - 40 - s * 3.25;
        const dy = y - 50 - 10 * @sin(s * 0.3);
        if (dx * dx + dy * dy < 500) c = .{ 230, 60 + dx * 3, 40 + dy * 3 };
        if (x > 80 and x < 120 and y > 60 and y < 90) c = @splat(if ((@as(usize, @intFromFloat(x + s)) ^ @as(usize, @intFromFloat(y))) & 4 == 0) 20 else 235);
        const noise: f32 = @floatFromInt((i *% 2654435761 +% t *% 40503) >> 13 & 7);
        o.* = 0;
        for (c) |v| o.* = o.* << 8 | @as(u32, @intFromFloat(std.math.clamp(v + noise, 0, 255)));
    }
}

test "lo que se escribe es lo que se lee" {
    // Tamaños que llenan los cuadros y que no, y calidades de punta a punta.
    for ([_][3]usize{ .{ 176, 144, 20 }, .{ 131, 97, 0 }, .{ 200, 150, 51 }, .{ 16, 16, 30 }, .{ 1, 1, 20 }, .{ 48, 300, 10 } }) |c| {
        const w, const h, const level = c;
        const image = try testing.allocator.alloc(u32, w * h);
        defer testing.allocator.free(image);
        for ([2]bool{ false, true }) |soft| {
            const p = Print.open(w, h, 4, level);
            defer p.close();
            p.soft = soft;
            for (0..11) |t| {
                // A la mitad cambia el plano.
                if (t == 6) @memset(image, 0xE0E0E0) else scene(image, w, t);
                const s = try p.add(image);
                try testing.expect(s.data.len > 0);
                if (t == 0) try testing.expect(s.key);
                try testing.expectEqual(p.wide * p.tall, p.decoder.done);
                // Sin suavizar, los dos tienen que llegar a los mismos puntos.
                if (!soft) for (&p.made, p.before) |*x, *y| try testing.expectEqualSlices(u8, x.data, y.data);
            }
        }
    }
}

test "se parece al original, y más cuanta más calidad" {
    const w = 320;
    const h = 192;
    const image = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(image);
    var last: [2]f64 = .{ 1e9, 1e9 };
    for ([_]usize{ 10, 20, 32 }) |level| {
        const p = Print.open(w, h, 24, level);
        defer p.close();
        var sum: f64 = 0;
        var size: usize = 0;
        for (0..8) |t| {
            scene(image, w, t);
            size += (try p.add(image)).data.len;
            for (p.source[0].data, p.before[0].data) |x, y| sum += std.math.pow(f64, @as(f64, @floatFromInt(x)) - @as(f64, @floatFromInt(y)), 2);
        }
        const noise = 10 * @log10(255.0 * 255.0 / (sum / (8 * w * h)));
        const bytes: f64 = @floatFromInt(size);
        try testing.expect(noise < last[0] and bytes < last[1]);
        try testing.expect(noise > ([3]f64{ 49, 41, 32 })[(level - 10) / 10]);
        last = .{ noise, bytes };
    }
}
