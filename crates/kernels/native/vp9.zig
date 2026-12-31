//! El lector de vídeo VP9, que es el que suelen llevar los `.webm`.
//!
//! Cada imagen se parte en columnas que no dependen unas de otras, y cada procesador se lleva
//! una. Cuando están todas se suavizan las junturas por filas, cada una un poco por detrás de
//! la de arriba. Lo que se aprende de una imagen, qué sale más y qué menos, sirve para leer la
//! siguiente. Las tablas están en `codes9.zig` y las cuentas con los puntos en `pixels9.zig`.

const std = @import("std");
const codes = @import("codes9.zig");
const pixels = @import("pixels9.zig");
const crew = @import("crew.zig");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;

pub const Failure = error{ OutOfMemory, Damaged, Unsupported };

/// Fila y columna, en octavos de punto.
const Move = [2]i16;
const still: Move = .{ 0, 0 };

// -------------------------------------------------------------- imágenes

pub const Picture = struct {
    data: []align(64) u8,
    width: usize,
    height: usize,
    ten: bool,
    /// Dónde empieza cada plano y lo que mide su fila, en puntos.
    from: [3]usize,
    stride: [3]usize,
    /// Cuántos la necesitan todavía.
    users: usize = 0,

    fn make(a: Allocator, width: usize, height: usize, ten: bool) Allocator.Error!*Picture {
        const w = std.mem.alignForward(usize, width, 64) + 64;
        const h = std.mem.alignForward(usize, height, 64);
        const n = w * h;
        const p = try a.create(Picture);
        errdefer a.destroy(p);
        const data = try a.alignedAlloc(u8, 64, n * 3 / 2 * @as(usize, if (ten) 2 else 1));
        // Así nunca hay puntos que valgan más de lo que cabe.
        if (ten) @memset(std.mem.bytesAsSlice(u16, data), 512) else @memset(data, 128);
        p.* = .{ .data = data, .width = width, .height = height, .ten = ten, .from = .{ 0, n, n * 5 / 4 }, .stride = .{ w, w / 2, w / 2 } };
        return p;
    }
    fn free(p: *Picture, a: Allocator) void {
        a.free(p.data);
        a.destroy(p);
    }
    fn points(p: *const Picture, comptime T: type) []T {
        return @alignCast(std.mem.bytesAsSlice(T, p.data));
    }
};

// ------------------------------------------------------------ bits sueltos

pub const Bits = struct {
    data: []const u8,
    at: usize = 0,

    pub fn get(b: *Bits, n: usize) u32 {
        var out: u32 = 0;
        for (0..n) |_| {
            const i = b.at >> 3;
            const bit = if (i < b.data.len) b.data[i] >> @intCast(7 - (b.at & 7)) & 1 else 0;
            out = out << 1 | bit;
            b.at += 1;
        }
        return out;
    }
    pub fn flag(b: *Bits) bool {
        return b.get(1) == 1;
    }
    /// El signo va detrás.
    fn signed(b: *Bits, n: usize) i32 {
        const v: i32 = @intCast(b.get(n));
        return if (b.flag()) -v else v;
    }
};

/// Los bits que se guardan según lo probables que sean. Si se acaban, siguen ceros.
const Coder = struct {
    data: []const u8,
    at: usize = 0,
    value: u64 = 0,
    /// Cuántos de `value` son de verdad.
    many: u32 = 0,
    range: u32 = 255,

    fn init(data: []const u8) Coder {
        var c: Coder = .{ .data = data };
        _ = c.bit(128);
        return c;
    }

    fn fill(c: *Coder) void {
        if (c.at + 8 <= c.data.len) {
            c.value |= std.mem.readInt(u64, c.data[c.at..][0..8], .big) >> @intCast(c.many);
            const n = (64 - c.many) >> 3;
            c.at += n;
            c.many += n * 8;
            return;
        }
        while (c.many <= 56) {
            if (c.at < c.data.len) {
                c.value |= @as(u64, c.data[c.at]) << @intCast(56 - c.many);
                c.at += 1;
            }
            c.many += 8;
        }
    }

    inline fn bit(c: *Coder, odds: u8) u1 {
        @setRuntimeSafety(false);
        if (c.many < 16) c.fill();
        const split = 1 + (((c.range - 1) * odds) >> 8);
        const edge = @as(u64, split) << 56;
        const one = c.value >= edge;
        const range = if (one) c.range - split else split;
        if (one) c.value -= edge;
        const by: u5 = @intCast(@clz(@as(u8, @intCast(range))));
        c.range = range << by;
        c.value <<= by;
        c.many -= by;
        return @intFromBool(one);
    }
    fn number(c: *Coder, n: usize) u32 {
        var out: u32 = 0;
        for (0..n) |_| out = out << 1 | c.bit(128);
        return out;
    }
    /// Baja por un árbol: los que no son mayores que cero son hojas.
    inline fn leaf(c: *Coder, comptime tree: []const i8, odds: []const u8) u8 {
        var n: usize = 0;
        while (true) {
            const to = tree[n + c.bit(odds[n >> 1])];
            if (to <= 0) return @intCast(-to);
            n = @intCast(to);
        }
    }
};

// --------------------------------------------------------- lo que se aprende

const mode_tree = [_]i8{ 0, 2, -9, 4, -1, 6, 8, 12, -2, 10, -4, -5, -3, 14, -8, 16, -6, -7 };
const cut_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };
const size_trees = [4][]const i8{ &.{}, &.{ 0, -1 }, &.{ 0, 2, -1, -2 }, &.{ 0, 2, -1, 4, -2, -3 } };
const kind_tree = [_]i8{ -2, 2, 0, 4, -1, -3 };
const filter_tree = [_]i8{ 0, 2, -1, -2 };
const joint_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };
const class_tree = [_]i8{ 0, 2, -1, 4, 6, 8, -2, -3, 10, 12, -4, -5, -6, 14, 16, 18, -7, -8, -9, -10 };
const quarter_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };

/// Lo probable que es cada cosa.
const Odds = struct {
    sizes: [4][2][3]u8 = codes.sizes,
    coefs: [4][2][2][6][6][3]u8 = codes.coefs,
    skips: [3]u8 = codes.skips,
    kinds: [7][3]u8 = codes.kinds,
    filters: [4][2]u8 = codes.filters,
    moved: [4]u8 = codes.moved,
    pairs: [5]u8 = codes.pairs,
    refs: [5][2]u8 = codes.refs,
    mates: [5]u8 = codes.mates,
    modes: [4][9]u8 = codes.modes,
    tones: [10][9]u8 = codes.tones,
    cuts: [16][3]u8 = codes.cuts,
    joints: [3]u8 = codes.joints,
    signs: [2]u8 = codes.signs,
    classes: [2][10]u8 = codes.classes,
    first: [2]u8 = codes.first,
    bits: [2][10]u8 = codes.bits,
    first_quarters: [2][2][3]u8 = codes.first_quarters,
    quarters: [2][3]u8 = codes.quarters,
    first_eighth: [2]u8 = codes.first_eighth,
    eighth: [2]u8 = codes.eighth,
};

/// Cuántas veces ha salido.
const Counts = struct {
    sizes: [4][2][4]u32,
    /// Cero, uno, más de uno, y que ya no hay más.
    coefs: [4][2][2][6][6][4]u32,
    /// Las veces que se preguntó si había más.
    asked: [4][2][2][6][6]u32,
    skips: [3][2]u32,
    kinds: [7][4]u32,
    filters: [4][3]u32,
    moved: [4][2]u32,
    pairs: [5][2]u32,
    refs: [5][2][2]u32,
    mates: [5][2]u32,
    modes: [4][10]u32,
    tones: [10][10]u32,
    cuts: [16][4]u32,
    joints: [4]u32,
    signs: [2][2]u32,
    classes: [2][11]u32,
    first: [2][2]u32,
    bits: [2][10][2]u32,
    first_quarters: [2][2][4]u32,
    quarters: [2][4]u32,
    first_eighth: [2][2]u32,
    eighth: [2][2]u32,

    fn sum(c: *Counts, other: *const Counts) void {
        for (std.mem.bytesAsSlice(u32, std.mem.asBytes(c)), std.mem.bytesAsSlice(u32, std.mem.asBytes(other))) |*o, v| o.* +%= v;
    }
};

/// Acerca lo que se creía a lo que ha salido.
fn learn(before: u8, seen: [2]u32, most: u32, pace: u32) u8 {
    const all = seen[0] +% seen[1];
    if (all == 0) return before;
    const now: u32 = @intCast(std.math.clamp((@as(u64, seen[0]) * 256 + (all >> 1)) / all, 1, 255));
    const by = pace * @min(all, most) / most;
    return @intCast((before * (256 - by) + now * by + 128) >> 8);
}
fn learnTree(comptime tree: []const i8, comptime n: usize, odds: []u8, before: []const u8, seen: []const u32) u32 {
    var both: [2]u32 = undefined;
    inline for (&both, 0..) |*o, i| {
        const to = tree[n + i];
        o.* = if (to <= 0) seen[@intCast(-to)] else learnTree(tree, @intCast(to), odds, before, seen);
    }
    odds[n >> 1] = learn(before[n >> 1], both, 20, 128);
    return both[0] +% both[1];
}

const Head = struct {
    key: bool,
    show: bool,
    careful: bool,
    /// Ningún bloque sale de otra imagen.
    alone: bool,
    fresh_slots: u8,
    refs: [3]usize = @splat(0),
    /// De las que vienen después en el tiempo.
    ahead: [4]bool = @splat(false),
    fine: bool = false,
    /// 4 es que se dice en cada bloque.
    filter: u8 = 0,
    keep_odds: bool = false,
    steady: bool = true,
    context: usize = 0,
    level: u8 = 0,
    sharp: u8 = 0,
    quality: i32 = 0,
    /// Lo que cambia para las medias de la luz, las del color y el resto del color.
    apart: [3]i32 = @splat(0),
    exact: bool = false,
    columns: u3 = 0,
    rows: u3 = 0,
    size: usize = 0,
    /// 4 es que se dice en cada bloque.
    sizes: u8 = 0,
    /// 0 de una, 1 de dos y 2 se dice en cada bloque.
    pairs: u8 = 0,
    fixed: u8 = 0,
    loose: [2]u8 = @splat(0),
};

const Parts = struct {
    on: bool = false,
    fresh: bool = false,
    follow: bool = false,
    absolute: bool = false,
    tree: [7]u8 = @splat(255),
    guess: [3]u8 = @splat(255),
    /// Calidad, suavizado, de qué imagen y si no lleva nada.
    has: [8][4]bool = @splat(@splat(false)),
    is: [8][4]i32 = @splat(@splat(0)),
};

// ------------------------------------------------------------------ bloques

/// Las clases de bloque, de 4x4 a 64x64: ancho y alto en cuadros de 8, y en potencias de dos
/// de 4 puntos.
const wide8 = [13]u8{ 1, 1, 1, 1, 1, 2, 2, 2, 4, 4, 4, 8, 8 };
const tall8 = [13]u8{ 1, 1, 1, 1, 2, 1, 2, 4, 2, 4, 8, 4, 8 };
const wide_log = [13]u3{ 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4 };
const tall_log = [13]u3{ 0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4 };
const largest = [13]u8{ 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3 };
const size_group = [13]u8{ 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3 };
const small: u8 = 3;

/// Los modos con movimiento, detrás de los diez que no lo tienen.
const nearest = 10;
const close = 11;
const zero = 12;
const new = 13;

const Block = struct {
    size: u8 = small,
    skip: bool = false,
    turn: u8 = 0,
    mode: u8 = 0,
    filter: u8 = 3,
    part: u8 = 0,
    level: u8 = 0,
    /// De qué imágenes sale: 0 es de ninguna.
    refs: [2]u8 = .{ 0, 0 },
    modes: [4]u8 = @splat(0),
    moves: [2][4]Move = @splat(@splat(still)),

    fn inter(b: *const Block) bool {
        return b.refs[0] != 0;
    }
    fn one(b: *const Block) bool {
        return b.refs[1] == 0;
    }
    fn has(b: *const Block, ref: u8) bool {
        return b.refs[0] == ref or b.refs[1] == ref;
    }
};
const nobody: Block = .{};

/// El orden de los valores, con filas y columnas cambiadas, y los dos vecinos de cada uno.
const Order = struct {
    at: []const u16,
    near: []const [2]u16,

    fn of(comptime scan: anytype, comptime way: pixels.Way) Order {
        const n = scan.len;
        const side = std.math.sqrt(n);
        const made = comptime blk: {
            @setEvalBranchQuota(100_000);
            var at: [n]u16 = undefined;
            var near: [n + 1][2]u16 = undefined;
            for (scan, 0..) |p, c| {
                const i = p / side;
                const j = p % side;
                at[c] = j * side + i;
                const above = if (i > 0) j * side + i - 1 else 0;
                const left = if (j > 0) (j - 1) * side + i else 0;
                near[c] = if (c == 0) .{ 0, 0 } else if (i > 0 and j > 0) switch (way) {
                    .sine_across => .{ above, above },
                    .sine_down => .{ left, left },
                    else => .{ above, left },
                } else if (i > 0) .{ above, above } else .{ left, left };
            }
            near[n] = .{ 0, 0 };
            break :blk .{ at, near };
        };
        const held = struct {
            const at = made[0];
            const near = made[1];
        };
        return .{ .at = &held.at, .near = &held.near };
    }
};
const orders = [4][4]Order{
    three(codes.plain4, codes.across4, codes.down4),
    three(codes.plain8, codes.across8, codes.down8),
    three(codes.plain16, codes.across16, codes.down16),
    @splat(.of(codes.plain32, .both)),
};
fn three(comptime plain: anytype, comptime across: anytype, comptime down: anytype) [4]Order {
    return .{ .of(plain, .both), .of(across, .sine_down), .of(down, .sine_across), .of(plain, .sine_both) };
}
const bands = [2][32]u8{
    .{ 0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4 } ++ .{5} ** 19,
    .{ 0, 1, 1, 2, 2, 2, 3, 3, 3, 3 } ++ .{4} ** 11 ++ .{5} ** 11,
};
const ways = [14]pixels.Way{ .both, .sine_down, .sine_across, .both, .sine_both, .sine_down, .sine_across, .sine_across, .sine_down, .sine_both, .both, .both, .both, .both };

/// Las ramas de los valores grandes, para cada probabilidad.
const tails = blk: {
    @setEvalBranchQuota(10_000);
    var out: [256][8]u8 = undefined;
    out[0] = @splat(0);
    for (1..256) |p| {
        const x = (p - 1) / 2;
        for (0..8) |k| out[p][k] = if (p & 1 == 1) codes.tail[x][k] else (@as(u16, codes.tail[x][k]) + codes.tail[x + 1][k]) >> 1;
    }
    break :blk out;
};
const extras = [6][]const u8{ &.{159}, &.{ 165, 145 }, &.{ 173, 148, 140 }, &.{ 176, 155, 140, 135 }, &.{ 180, 157, 141, 134, 130 }, &.{ 254, 254, 254, 252, 249, 243, 230, 196, 177, 153, 140, 133, 130, 129 } };
const bases = [6]i32{ 5, 7, 11, 19, 35, 67 };

// ------------------------------------------------------------------ lector

pub const Decoder = struct {
    a: Allocator = memory.a,
    /// Cuántas de las ya vistas se guardan, como mucho.
    keep: usize = 1,
    /// La que se busca: las que quedan más atrás sobran antes.
    wanted: u32 = 0,
    why: []const u8 = "el vídeo está dañado",
    transfer: u32 = 2,
    matrix: u32 = 2,
    full: bool = false,
    ten: bool = false,

    pool: List(*Picture) = .empty,
    slots: [8]?*Picture = @splat(null),
    seen: List(struct { tag: u32, picture: *Picture }) = .empty,
    last: ?*Picture = null,

    odds: Odds = .{},
    saved: [4]Odds = @splat(.{}),
    parts: Parts = .{},
    /// Cuánto cambia el suavizado según de qué imagen sale y cómo.
    soft: bool = false,
    ref_soft: [4]i32 = @splat(0),
    mode_soft: [2]i32 = @splat(0),

    head: Head = undefined,
    picture: ?*Picture = null,
    width: usize = 0,
    height: usize = 0,
    /// En cuadros de 8.
    wide: usize = 0,
    tall: usize = 0,
    /// Se puede mirar cómo se movió la anterior.
    before: bool = false,
    was_shown: bool = false,
    was_key: bool = false,
    blocks: [2][]Block = .{ &.{}, &.{} },
    /// En qué cuadro está el bloque de cada uno.
    who: [2][]u32 = .{ &.{}, &.{} },
    marks: [2][]u8 = .{ &.{}, &.{} },
    above: [3][]u8 = @splat(&.{}),
    above_cut: []u8 = &.{},
    above_guess: []u8 = &.{},
    done: []crew.Atomic = &.{},

    pub fn deinit(d: *Decoder) void {
        d.drop();
        d.seen.deinit(d.a);
        for (d.pool.items) |p| p.free(d.a);
        d.pool.deinit(d.a);
    }

    fn drop(d: *Decoder) void {
        for (0..2) |i| {
            d.a.free(d.blocks[i]);
            d.a.free(d.who[i]);
            d.a.free(d.marks[i]);
            d.blocks[i] = &.{};
            d.who[i] = &.{};
            d.marks[i] = &.{};
        }
        for (&d.above) |*v| {
            d.a.free(v.*);
            v.* = &.{};
        }
        d.a.free(d.above_cut);
        d.a.free(d.above_guess);
        d.a.free(d.done);
        d.above_cut = &.{};
        d.above_guess = &.{};
        d.done = &.{};
        d.wide = 0;
        d.tall = 0;
    }

    /// `data` es la caja `vpcC` de los `.mp4`, o nada.
    pub fn setup(d: *Decoder, data: []const u8) Failure!void {
        if (data.len < 10) return;
        d.transfer = data[8];
        d.matrix = data[9];
    }

    /// Antes de saltar a una imagen que no depende de otras.
    pub fn restart(d: *Decoder) void {
        for (&d.slots) |*s| {
            if (s.*) |p| p.users -= 1;
            s.* = null;
        }
        d.was_shown = false;
    }

    pub fn find(d: *const Decoder, tag: u32) ?*const Picture {
        for (d.seen.items) |s| if (s.tag == tag) return s.picture;
        return null;
    }

    fn no(d: *Decoder, why: []const u8) Failure {
        d.why = why;
        return error.Unsupported;
    }

    /// Lo que guarda el archivo para una imagen, que pueden ser varias pegadas.
    pub fn decode(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        var shown: ?*Picture = null;
        var bad = false;
        var from: usize = 0;
        var sizes: [8]usize = undefined;
        const n = pieces(data, &sizes);
        for (sizes[0..n]) |size| {
            const own = data[from..][0..size];
            from += size;
            if (own.len == 0) continue;
            if (d.one(own) catch |e| switch (e) {
                error.Damaged => blk: {
                    bad = true;
                    break :blk null;
                },
                else => return e,
            }) |p| shown = p;
        }
        // Si no sale nada nuevo se sigue viendo la de antes.
        const p = shown orelse d.last orelse return error.Damaged;
        try d.show(p, tag);
        if (bad) return error.Damaged;
    }

    /// Cuánto mide cada una de las pegadas.
    fn pieces(data: []const u8, sizes: *[8]usize) usize {
        sizes[0] = data.len;
        if (data.len == 0) return 1;
        const end = data[data.len - 1];
        if (end & 0xE0 != 0xC0) return 1;
        const n: usize = (end & 7) + 1;
        const wide: usize = (end >> 3 & 3) + 1;
        const all = 2 + n * wide;
        if (data.len < all or data[data.len - all] != end) return 1;
        var at = data.len - all + 1;
        var left = data.len - all;
        for (sizes[0..n]) |*s| {
            var size: usize = 0;
            for (0..wide) |k| size |= @as(usize, data[at + k]) << @intCast(8 * k);
            at += wide;
            s.* = @min(size, left);
            left -= s.*;
        }
        return n;
    }

    fn show(d: *Decoder, p: *Picture, tag: u32) Allocator.Error!void {
        d.last = p;
        const most = std.math.clamp((40 << 20) / p.data.len, 1, @max(d.keep, 1));
        while (d.seen.items.len >= most) {
            // Sobra la más antigua.
            d.seen.items[0].picture.users -= 1;
            _ = d.seen.orderedRemove(0);
        }
        try d.seen.append(d.a, .{ .tag = tag, .picture = p });
        p.users += 1;
    }

    fn room(d: *Decoder) Allocator.Error!*Picture {
        var i: usize = 0;
        while (i < d.pool.items.len) {
            const p = d.pool.items[i];
            if (p.users == 0 and p != d.last) {
                if (p.width == d.width and p.height == d.height and p.ten == d.ten) return p;
                p.free(d.a);
                _ = d.pool.swapRemove(i);
            } else i += 1;
        }
        const p = try Picture.make(d.a, d.width, d.height, d.ten);
        errdefer p.free(d.a);
        try d.pool.append(d.a, p);
        return p;
    }

    // ------------------------------------------------------- la cabecera

    /// Lee una imagen. Devuelve la que haya que enseñar.
    fn one(d: *Decoder, data: []const u8) Failure!?*Picture {
        var bits: Bits = .{ .data = data };
        const b = &bits;
        if (b.get(2) != 2) return error.Damaged;
        const profile = b.get(1) | b.get(1) << 1;
        if (profile == 3) b.at += 1;
        if (profile & 1 == 1) return d.no("este vídeo guarda el color de una forma que aún no se admite (4:2:2, 4:4:4 o 4:4:0)");
        if (b.flag()) {
            // Una que ya estaba.
            return d.slots[b.get(3)] orelse error.Damaged;
        }
        const key = !b.flag();
        const h = &d.head;
        h.* = .{ .key = key, .show = b.flag(), .careful = b.flag(), .alone = key, .fresh_slots = 0xFF };
        var reset: u32 = 0;
        var pick: usize = 0;
        var sizes: [2]usize = undefined;
        if (key) {
            if (b.get(24) != 0x498342) return error.Damaged;
            try d.colors(b, profile);
        } else {
            h.alone = if (h.show) false else b.flag();
            reset = if (h.careful) 0 else b.get(2);
            if (h.alone) {
                if (b.get(24) != 0x498342) return error.Damaged;
                if (profile > 0) try d.colors(b, profile) else {
                    d.ten = false;
                    if (d.matrix == 2) d.matrix = 6;
                }
                h.fresh_slots = @intCast(b.get(8));
            } else {
                h.fresh_slots = @intCast(b.get(8));
                for (&h.refs, 1..) |*r, i| {
                    r.* = b.get(3);
                    h.ahead[i] = b.flag();
                }
                pick = for (0..3) |i| {
                    if (b.flag()) break i + 1;
                } else 0;
            }
        }
        if (pick > 0) {
            const p = d.slots[h.refs[pick - 1]] orelse return error.Damaged;
            sizes = .{ p.width, p.height };
        } else sizes = .{ b.get(16) + 1, b.get(16) + 1 };
        if (b.flag()) b.at += 32;
        if (sizes[0] * sizes[1] > 4096 * 2304) return d.no("este vídeo es más grande de lo que se admite (4096 x 2304)");
        try d.resize(sizes[0], sizes[1]);
        if (!h.alone) {
            h.fine = b.flag();
            h.filter = if (b.flag()) 4 else ([4]u8{ 1, 0, 2, 3 })[b.get(2)];
            try d.usable();
        }
        if (!h.careful) {
            h.keep_odds = b.flag();
            h.steady = b.flag();
        }
        h.context = b.get(2);
        if (h.alone or h.careful) {
            d.forget();
            if (key or h.careful or reset == 3) {
                d.saved = @splat(d.odds);
            } else if (reset == 2) d.saved[h.context] = d.odds;
            h.context = 0;
        }
        h.level = @intCast(b.get(6));
        h.sharp = @intCast(b.get(3));
        d.soft = b.flag();
        if (d.soft and b.flag()) {
            for (&d.ref_soft) |*v| if (b.flag()) {
                v.* = b.signed(6);
            };
            for (&d.mode_soft) |*v| if (b.flag()) {
                v.* = b.signed(6);
            };
        }
        h.quality = @intCast(b.get(8));
        for (&h.apart) |*v| v.* = if (b.flag()) b.signed(4) else 0;
        h.exact = h.quality == 0 and h.apart[0] == 0 and h.apart[1] == 0 and h.apart[2] == 0;
        d.readParts(b);
        const wide64 = (d.wide + 7) >> 3;
        while (@as(usize, 64) << h.columns < wide64) h.columns += 1;
        while (wide64 >> (h.columns + 1) >= 4 and b.flag()) h.columns += 1;
        if (b.flag()) h.rows = @intCast(1 + b.get(1));
        h.size = b.get(16);
        const at = (b.at + 7) >> 3;
        if (h.size == 0 or at + h.size > data.len) return error.Damaged;

        d.odds = d.saved[h.context];
        var coder = Coder.init(data[at..][0..h.size]);
        d.readOdds(&coder);

        const p = try d.room();
        d.picture = p;
        defer d.picture = null;
        // Mientras se hace no la puede coger nadie.
        p.users += 1;
        defer p.users -= 1;
        try d.tiles(data[at + h.size ..]);
        for (&d.slots, 0..) |*s, i| if (h.fresh_slots >> @intCast(i) & 1 == 1) {
            if (s.*) |old| old.users -= 1;
            s.* = p;
            p.users += 1;
        };
        std.mem.swap([]Block, &d.blocks[0], &d.blocks[1]);
        std.mem.swap([]u32, &d.who[0], &d.who[1]);
        if (d.parts.on and d.parts.fresh) std.mem.swap([]u8, &d.marks[0], &d.marks[1]);
        d.was_shown = h.show;
        d.was_key = key;
        return if (h.show) p else null;
    }

    fn colors(d: *Decoder, b: *Bits, profile: u32) Failure!void {
        d.ten = profile >= 2;
        if (d.ten and b.flag()) return d.no("este vídeo es de doce bits, y aún no se admite");
        const space = b.get(3);
        if (space == 7) return d.no("este vídeo guarda el color de una forma que aún no se admite (rojo, verde y azul)");
        // Los números son los que usan los demás formatos.
        const names = [7]u32{ 2, 6, 1, 6, 7, 9, 2 };
        if (names[space] != 2) d.matrix = names[space];
        d.full = b.flag();
    }

    fn resize(d: *Decoder, width: usize, height: usize) Failure!void {
        const same = d.wide > 0 and width == d.width and height == d.height;
        d.before = same and d.was_shown and !d.head.careful and !d.head.alone;
        if (same) return;
        d.width = width;
        d.height = height;
        const wide = (width + 7) >> 3;
        const tall = (height + 7) >> 3;
        if (wide == d.wide and tall == d.tall) {
            @memset(d.marks[1], 0);
            return;
        }
        d.drop();
        errdefer d.drop();
        const n = wide * tall;
        for (0..2) |i| {
            d.blocks[i] = try d.a.alloc(Block, n);
            d.who[i] = try d.a.alloc(u32, n);
            d.marks[i] = try d.a.alloc(u8, n);
            @memset(d.blocks[i], .{});
            @memset(d.who[i], 0);
            @memset(d.marks[i], 0);
        }
        const wide64 = (wide + 7) >> 3;
        for (&d.above, 0..) |*v, k| v.* = try d.a.alloc(u8, wide64 * @as(usize, if (k == 0) 16 else 8));
        d.above_cut = try d.a.alloc(u8, wide64 * 8);
        d.above_guess = try d.a.alloc(u8, wide64 * 8);
        d.done = try d.a.alloc(crew.Atomic, (tall + 7) >> 3);
        d.wide = wide;
        d.tall = tall;
    }

    /// Mira que las imágenes de las que va a salir sirvan.
    fn usable(d: *Decoder) Failure!void {
        var good: ?usize = null;
        for (d.head.refs) |r| {
            const p = d.slots[r] orelse return error.Damaged;
            if (p.ten != d.ten) return error.Damaged;
            if (d.fits(p)) good = r;
        }
        const any = good orelse return error.Damaged;
        for (&d.head.refs) |*r| if (!d.fits(d.slots[r.*].?)) {
            r.* = any;
        };
    }
    fn fits(d: *const Decoder, p: *const Picture) bool {
        return 2 * d.width >= p.width and 2 * d.height >= p.height and d.width <= 16 * p.width and d.height <= 16 * p.height;
    }

    /// Vuelve a como estaba al principio.
    fn forget(d: *Decoder) void {
        d.parts.has = @splat(@splat(false));
        d.parts.is = @splat(@splat(0));
        d.parts.absolute = false;
        @memset(d.marks[1], 0);
        d.soft = true;
        d.ref_soft = .{ 1, 0, -1, -1 };
        d.mode_soft = @splat(0);
        d.odds = .{};
    }

    fn readParts(d: *Decoder, b: *Bits) void {
        const s = &d.parts;
        s.on = b.flag();
        s.fresh = false;
        s.follow = false;
        if (!s.on) return;
        s.fresh = b.flag();
        if (s.fresh) {
            for (&s.tree) |*v| v.* = if (b.flag()) @intCast(b.get(8)) else 255;
            s.follow = b.flag();
            for (&s.guess) |*v| v.* = if (s.follow and b.flag()) @intCast(b.get(8)) else 255;
        }
        if (!b.flag()) return;
        s.absolute = b.flag();
        for (&s.has, &s.is) |*has, *is| for (has, is, [4]u8{ 8, 6, 2, 0 }, 0..) |*h, *v, n, k| {
            h.* = b.flag();
            v.* = 0;
            if (!h.*) continue;
            v.* = if (k < 2) b.signed(n) else @intCast(b.get(n));
        };
    }

    // ------------------------------------------------- lo que cambia de lo aprendido

    fn readOdds(d: *Decoder, c: *Coder) void {
        const h = &d.head;
        const o = &d.odds;
        if (h.exact) h.sizes = 0 else {
            h.sizes = @intCast(c.number(2));
            if (h.sizes == 3) h.sizes += @intCast(c.number(1));
        }
        if (h.sizes == 4) for (1..4) |i| for (&o.sizes[i]) |*r| {
            for (r[0..i]) |*v| nudge(c, v);
        };
        for (0..@min(h.sizes, 3) + @as(usize, 1)) |t| {
            if (c.number(1) == 0) continue;
            for (&o.coefs[t]) |*x| for (x) |*y| for (y, 0..) |*z, k| {
                for (z[0..if (k == 0) 3 else 6]) |*l| for (l) |*v| nudge(c, v);
            };
        }
        for (&o.skips) |*v| nudge(c, v);
        if (h.alone) return;
        for (&o.kinds) |*r| for (r) |*v| nudge(c, v);
        if (h.filter == 4) for (&o.filters) |*r| for (r) |*v| nudge(c, v);
        for (&o.moved) |*v| nudge(c, v);
        if (h.ahead[2] != h.ahead[1] or h.ahead[3] != h.ahead[1]) {
            if (c.number(1) == 1) h.pairs = @intCast(1 + c.number(1));
            // Una va siempre, y la otra se elige entre las dos que quedan.
            if (h.ahead[1] == h.ahead[2]) {
                h.fixed = 3;
                h.loose = .{ 1, 2 };
            } else if (h.ahead[1] == h.ahead[3]) {
                h.fixed = 2;
                h.loose = .{ 1, 3 };
            } else {
                h.fixed = 1;
                h.loose = .{ 2, 3 };
            }
        }
        if (h.pairs == 2) for (&o.pairs) |*v| nudge(c, v);
        if (h.pairs != 1) for (&o.refs) |*r| for (r) |*v| nudge(c, v);
        if (h.pairs != 0) for (&o.mates) |*v| nudge(c, v);
        for (&o.modes) |*r| for (r) |*v| nudge(c, v);
        for (&o.cuts) |*r| for (r) |*v| nudge(c, v);
        for (&o.joints) |*v| replace(c, v);
        for (0..2) |i| {
            replace(c, &o.signs[i]);
            for (&o.classes[i]) |*v| replace(c, v);
            replace(c, &o.first[i]);
            for (&o.bits[i]) |*v| replace(c, v);
        }
        for (0..2) |i| {
            for (&o.first_quarters[i]) |*r| for (r) |*v| replace(c, v);
            for (&o.quarters[i]) |*v| replace(c, v);
        }
        if (h.fine) for (0..2) |i| {
            replace(c, &o.first_eighth[i]);
            replace(c, &o.eighth[i]);
        };
    }

    fn replace(c: *Coder, v: *u8) void {
        if (c.bit(252) == 1) v.* = @intCast(c.number(7) << 1 | 1);
    }
    fn nudge(c: *Coder, v: *u8) void {
        if (c.bit(252) == 0) return;
        const by: u32 = if (c.number(1) == 0) c.number(4) else if (c.number(1) == 0) c.number(4) + 16 else if (c.number(1) == 0) c.number(5) + 32 else blk: {
            const x = c.number(7);
            break :blk if (x < 65) x + 64 else (x << 1) - 1 + c.number(1);
        };
        const jump: i32 = codes.jumps[@min(by, codes.jumps.len - 1)];
        const m = @as(i32, v.*) - 1;
        const around = struct {
            fn around(x: i32, middle: i32) i32 {
                if (x > 2 * middle) return x;
                return if (x & 1 == 1) middle - ((x + 1) >> 1) else middle + (x >> 1);
            }
        }.around;
        const out = if (m << 1 <= 255) 1 + around(jump, m) else 255 - around(jump, 254 - m);
        v.* = @intCast(std.math.clamp(out, 1, 255));
    }

    // ------------------------------------------------------- las columnas

    fn tiles(d: *Decoder, data: []const u8) Failure!void {
        const h = &d.head;
        const columns = @as(usize, 1) << h.columns;
        const rows = @as(usize, 1) << h.rows;
        var arena = std.heap.ArenaAllocator.init(d.a);
        defer arena.deinit();
        const own = arena.allocator();
        const all = try own.alloc([]const u8, columns * rows);
        var left = data;
        for (all, 0..) |*o, i| {
            var size = left.len;
            if (i + 1 < all.len) {
                if (left.len < 4) return error.Damaged;
                size = std.mem.readInt(u32, left[0..4], .big);
                left = left[4..];
            }
            if (size > left.len or size == 0) return error.Damaged;
            o.* = left[0..size];
            left = left[size..];
        }
        for (d.above) |v| @memset(v, 0);
        @memset(d.above_cut, 0);
        @memset(d.above_guess, 0);
        const counts = try own.alloc(Counts, columns);
        if (d.ten) try d.draw(10, own, all, counts) else try d.draw(8, own, all, counts);
        if (!h.careful and !h.steady) {
            for (counts[1..]) |*c| counts[0].sum(c);
            d.adapt(&counts[0]);
        }
        if (h.keep_odds) d.saved[h.context] = d.odds;
    }

    fn draw(d: *Decoder, comptime depth: comptime_int, own: Allocator, all: []const []const u8, counts: []Counts) Allocator.Error!void {
        const W = Work(depth);
        const works = try own.alignedAlloc(W, 64, counts.len);
        for (works, counts, 0..) |*w, *c, i| {
            c.* = std.mem.zeroes(Counts);
            w.start(d, c, i, all[i..]);
        }
        crew.run(works.len, works.ptr, struct {
            fn one(w: [*]align(64) W, i: usize) void {
                w[i].run();
            }
        }.one);
        if (d.head.level == 0) return;
        for (d.done) |*v| v.* = .init(0);
        crew.run(d.done.len, d, Soften(depth).row);
    }

    fn adapt(d: *Decoder, c: *const Counts) void {
        const h = &d.head;
        const o = &d.odds;
        const old = &d.saved[h.context];
        const pace: u32 = if (!h.alone and d.was_key) 128 else 112;
        for (0..4) |t| for (0..2) |i| for (0..2) |j| for (0..6) |k| for (0..if (k == 0) 3 else 6) |l| {
            const n = &c.coefs[t][i][j][k][l];
            const asked = c.asked[t][i][j][k][l];
            const seen = [3][2]u32{ .{ n[3], asked -% n[3] }, .{ n[0], n[1] +% n[2] }, .{ n[1], n[2] } };
            for (&o.coefs[t][i][j][k][l], old.coefs[t][i][j][k][l], seen) |*v, before, s| v.* = learn(before, s, 24, pace);
        };
        if (h.alone) return;
        const flat = struct {
            fn flat(to: []u8, before: []const u8, seen: []const [2]u32) void {
                for (to, before, seen) |*v, b, s| v.* = learn(b, s, 20, 128);
            }
        }.flat;
        flat(&o.moved, &old.moved, &c.moved);
        flat(&o.pairs, &old.pairs, &c.pairs);
        flat(&o.mates, &old.mates, &c.mates);
        for (0..5) |i| flat(&o.refs[i], &old.refs[i], &c.refs[i]);
        for (0..7) |i| _ = learnTree(&kind_tree, 0, &o.kinds[i], &old.kinds[i], &c.kinds[i]);
        for (0..4) |i| _ = learnTree(&mode_tree, 0, &o.modes[i], &old.modes[i], &c.modes[i]);
        for (0..10) |i| _ = learnTree(&mode_tree, 0, &o.tones[i], &old.tones[i], &c.tones[i]);
        for (0..16) |i| _ = learnTree(&cut_tree, 0, &o.cuts[i], &old.cuts[i], &c.cuts[i]);
        flat(&o.skips, &old.skips, &c.skips);
        if (h.filter == 4) for (0..4) |i| {
            _ = learnTree(&filter_tree, 0, &o.filters[i], &old.filters[i], &c.filters[i]);
        };
        if (h.sizes == 4) inline for (1..4) |t| for (0..2) |i| {
            _ = learnTree(size_trees[t], 0, &o.sizes[t][i], &old.sizes[t][i], &c.sizes[t][i]);
        };
        _ = learnTree(&joint_tree, 0, &o.joints, &old.joints, &c.joints);
        flat(&o.signs, &old.signs, &c.signs);
        flat(&o.first, &old.first, &c.first);
        for (0..2) |i| {
            _ = learnTree(&class_tree, 0, &o.classes[i], &old.classes[i], &c.classes[i]);
            flat(&o.bits[i], &old.bits[i], &c.bits[i]);
            for (0..2) |j| _ = learnTree(&quarter_tree, 0, &o.first_quarters[i][j], &old.first_quarters[i][j], &c.first_quarters[i][j]);
            _ = learnTree(&quarter_tree, 0, &o.quarters[i], &old.quarters[i], &c.quarters[i]);
        }
        if (h.fine) {
            flat(&o.first_eighth, &old.first_eighth, &c.first_eighth);
            flat(&o.eighth, &old.eighth, &c.eighth);
        }
    }
};

// ------------------------------------------------------------ cada columna

fn Work(comptime depth: comptime_int) type {
    return struct {
        const P = pixels.Pixels(depth);
        const T = P.T;
        const W = @This();
        const Room = [(5 * 64 + 16) * (5 * 64 + 16)]T;

        coefs: [32 * 32]i32 align(64),
        d: *Decoder,
        /// Los trozos de esta columna, uno cada tantos.
        data: []const []const u8,
        c: Coder,
        counts: *Counts,
        planes: [3][*]T,
        strides: [3]usize,
        from: usize,
        to: usize,
        /// El bloque: dónde está, cuál es y los de al lado.
        x: usize,
        y: usize,
        b: *Block,
        left: ?*const Block,
        up: ?*const Block,
        tone: u8,
        beside: [3][16]u8,
        beside_cut: [8]u8,
        beside_guess: [8]u8,
        near: [2][2]Move,
        crowd: u8,
        /// El paso de las medias y de lo demás, en luz y en color, de cada parte.
        steps: [8][2][2]i32,
        levels: [8][4][2]u8,
        /// De dónde salen las tres, y lo que avanza cada punto si son de otro tamaño.
        others: [3]struct { points: [3][*]const T, width: usize, height: usize, strides: [3]usize, scale: ?[2]usize },
        cache: [32 * 32]u8,
        second: [64 * 64]T align(64),
        room: Room,

        fn start(w: *W, d: *Decoder, counts: *Counts, column: usize, data: []const []const u8) void {
            const h = &d.head;
            w.d = d;
            w.data = data;
            w.counts = counts;
            w.coefs = @splat(0);
            const p = d.picture.?;
            for (0..3) |k| {
                w.planes[k] = p.points(T)[p.from[k]..].ptr;
                w.strides[k] = p.stride[k];
            }
            w.from = edge(column, d.wide, h.columns);
            w.to = edge(column + 1, d.wide, h.columns);
            if (!h.alone) for (&w.others, h.refs) |*o, r| {
                const q = d.slots[r].?;
                for (0..3) |k| o.points[k] = q.points(T)[q.from[k]..].ptr;
                o.width = q.width;
                o.height = q.height;
                o.strides = q.stride;
                o.scale = if (q.width == d.width and q.height == d.height) null else .{ (q.width << 14) / d.width, (q.height << 14) / d.height };
            };
            const s = &d.parts;
            for (0..8) |i| {
                var q = h.quality;
                if (s.on and s.has[i][0]) q = std.math.clamp(if (s.absolute) s.is[i][0] else q + s.is[i][0], 0, 255);
                const of = struct {
                    fn of(table: *const [3][256]i32, at: i32) i32 {
                        return table[(depth - 8) / 2][@intCast(std.math.clamp(at, 0, 255))];
                    }
                }.of;
                w.steps[i] = .{ .{ of(&codes.means, q + h.apart[0]), of(&codes.rests, q) }, .{ of(&codes.means, q + h.apart[1]), of(&codes.rests, q + h.apart[2]) } };
                var level: i32 = h.level;
                if (s.on and s.has[i][1]) level = std.math.clamp(if (s.absolute) s.is[i][1] else level + s.is[i][1], 0, 63);
                const by: u5 = @intCast(h.level >> 5);
                for (0..4) |r| for (0..2) |m| {
                    var v = level;
                    if (d.soft) {
                        v += d.ref_soft[r] * (@as(i32, 1) << by);
                        if (r > 0) v += d.mode_soft[m] * (@as(i32, 1) << by);
                    }
                    w.levels[i][r][m] = @intCast(std.math.clamp(v, 0, 63));
                };
            }
        }

        fn edge(n: usize, all: usize, log: u3) usize {
            return @min((n * ((all + 7) >> 3) >> log) << 3, all);
        }

        fn run(w: *W) void {
            const h = &w.d.head;
            for (0..@as(usize, 1) << h.rows) |r| {
                w.c = .init(w.data[r << h.columns]);
                var y = edge(r, w.d.tall, h.rows);
                const end = edge(r + 1, w.d.tall, h.rows);
                while (y < end) : (y += 8) {
                    w.beside = @splat(@splat(0));
                    w.beside_cut = @splat(0);
                    w.beside_guess = @splat(0);
                    var x = w.from;
                    while (x < w.to) : (x += 8) w.split(x, y, 12);
                }
            }
        }

        fn split(w: *W, x: usize, y: usize, size: u8) void {
            const d = w.d;
            if (x >= d.wide or y >= d.tall) return;
            const n: usize = wide8[size];
            const half = n >> 1;
            const low = y + half < d.tall;
            const right = x + half < d.wide;
            const log: u2 = @intCast(wide_log[size] - 1);
            var above: u8 = 0;
            var left: u8 = 0;
            for (d.above_cut[x..][0..n], w.beside_cut[y & 7 ..][0..n]) |u, l| {
                above |= u;
                left |= l;
            }
            const bit = 3 - log;
            const ctx = @as(usize, log) * 4 + @as(usize, left >> bit & 1) * 2 + (above >> bit & 1);
            const odds = if (d.head.alone) &codes.still_cuts[ctx] else &d.odds.cuts[ctx];
            const how: u8 = if (low and right) w.c.leaf(&cut_tree, odds) else if (right) (if (w.c.bit(odds[1]) == 1) 3 else 1) else if (low) (if (w.c.bit(odds[2]) == 1) 3 else 2) else 3;
            w.counts.cuts[ctx][how] += 1;
            const own = size - how;
            if (own < small or how == 0) {
                w.block(x, y, own);
            } else switch (how) {
                1 => {
                    w.block(x, y, own);
                    if (low) w.block(x, y + half, own);
                },
                2 => {
                    w.block(x, y, own);
                    if (right) w.block(x + half, y, own);
                },
                else => {
                    w.split(x, y, own);
                    w.split(x + half, y, own);
                    w.split(x, y + half, own);
                    w.split(x + half, y + half, own);
                },
            }
            if (size == small or how != 3) {
                @memset(d.above_cut[x..][0..n], @as(u8, 15) >> wide_log[own]);
                @memset(w.beside_cut[y & 7 ..][0..n], @as(u8, 15) >> tall_log[own]);
            }
        }

        fn block(w: *W, x: usize, y: usize, size: u8) void {
            const d = w.d;
            w.x = x;
            w.y = y;
            const at = y * d.wide + x;
            const who = d.who[0];
            w.b = &d.blocks[0][at];
            w.up = if (y > 0) &d.blocks[0][who[at - d.wide]] else null;
            w.left = if (x > w.from) &d.blocks[0][who[at - 1]] else null;
            const b = w.b;
            b.* = .{ .size = size };
            const across = @min(wide8[size], d.wide - x);
            const down = @min(tall8[size], d.tall - y);
            for (0..down) |j| @memset(who[at + j * d.wide ..][0..across], @intCast(at));
            if (d.head.alone) w.stillInfo() else w.info();
            if (d.parts.on and d.parts.fresh) for (0..down) |j| @memset(d.marks[0][at + j * d.wide ..][0..across], b.part);
            b.level = w.levels[b.part][b.refs[0]][@intFromBool(b.mode >= nearest and b.mode != zero)];
            w.rest();
        }

        // --------------------------------------------- qué clase de bloque

        inline fn has(w: *const W, k: usize) bool {
            return w.d.parts.on and w.d.parts.has[w.b.part][k];
        }

        fn readPart(w: *W) u8 {
            const t = &w.d.parts.tree;
            var n: usize = w.c.bit(t[0]);
            n = n * 2 + w.c.bit(t[1 + n]);
            return @intCast(n * 2 + w.c.bit(t[3 + n]));
        }

        fn readSkip(w: *W) void {
            if (w.has(3)) {
                w.b.skip = true;
                return;
            }
            var ctx: usize = 0;
            if (w.up) |u| ctx += @intFromBool(u.skip);
            if (w.left) |l| ctx += @intFromBool(l.skip);
            const v = w.c.bit(w.d.odds.skips[ctx]);
            w.counts.skips[ctx][v] += 1;
            w.b.skip = v == 1;
        }

        fn readTurn(w: *W, free: bool) void {
            const most = largest[w.b.size];
            const sizes = w.d.head.sizes;
            if (!free or sizes != 4 or w.b.size < small) {
                w.b.turn = @min(most, sizes, 3);
                return;
            }
            var above = most;
            var left = most;
            if (w.up) |u| if (!u.skip) {
                above = u.turn;
            };
            if (w.left) |l| if (!l.skip) {
                left = l.turn;
            };
            if (w.left == null) left = above;
            if (w.up == null) above = left;
            const ctx = @intFromBool(above + left > most);
            const odds = &w.d.odds.sizes[most][ctx];
            var v: u8 = w.c.bit(odds[0]);
            if (v == 1 and most > 1) v += w.c.bit(odds[1]);
            if (v == 2 and most > 2) v += w.c.bit(odds[2]);
            w.counts.sizes[most][ctx][v] += 1;
            w.b.turn = v;
        }

        /// Pone un modo en cada cuarto; en los pequeños cada uno puede tener el suyo.
        fn eachMode(w: *W, comptime read: fn (*W, usize) u8) void {
            const b = w.b;
            if (b.size >= small) {
                b.modes = @splat(read(w, 4));
            } else {
                const across = @as(usize, 1) << wide_log[b.size];
                const down = @as(usize, 1) << tall_log[b.size];
                var y: usize = 0;
                while (y < 2) : (y += down) {
                    var x: usize = 0;
                    while (x < 2) : (x += across) {
                        const v = read(w, y * 2 + x);
                        for (0..down) |j| @memset(b.modes[(y + j) * 2 + x ..][0..across], v);
                    }
                }
            }
            b.mode = b.modes[3];
        }

        fn stillInfo(w: *W) void {
            const b = w.b;
            if (w.d.parts.on and w.d.parts.fresh) b.part = w.readPart();
            w.readSkip();
            w.readTurn(true);
            w.eachMode(struct {
                fn read(o: *W, k: usize) u8 {
                    const m = &o.b.modes;
                    const at = if (k == 4) 0 else k;
                    const above = if (at >= 2) m[at - 2] else if (o.up) |u| u.modes[at + 2] else 0;
                    const left = if (at & 1 == 1) m[at - 1] else if (o.left) |l| l.modes[at + 1] else 0;
                    return o.c.leaf(&mode_tree, &codes.still_modes[above][left]);
                }
            }.read);
            w.tone = w.c.leaf(&mode_tree, &codes.still_tones[b.mode]);
        }

        fn info(w: *W) void {
            const b = w.b;
            const d = w.d;
            const o = &d.odds;
            const s = &d.parts;
            if (s.on) {
                if (!s.fresh or s.follow) {
                    const at = w.y * d.wide + w.x;
                    b.part = 7;
                    for (0..@min(tall8[b.size], d.tall - w.y)) |j| {
                        for (d.marks[1][at + j * d.wide ..][0..@min(wide8[b.size], d.wide - w.x)]) |v| b.part = @min(b.part, v);
                    }
                }
                if (s.fresh) {
                    if (s.follow) {
                        const ctx = w.beside_guess[w.y & 7] + d.above_guess[w.x];
                        const right = w.c.bit(s.guess[ctx]);
                        if (right == 0) b.part = w.readPart();
                        @memset(d.above_guess[w.x..][0..wide8[b.size]], right);
                        @memset(w.beside_guess[w.y & 7 ..][0..tall8[b.size]], right);
                    } else b.part = w.readPart();
                }
            }
            w.readSkip();
            const u = w.up orelse &nobody;
            const l = w.left orelse &nobody;
            var inter: bool = undefined;
            if (w.has(2)) inter = s.is[b.part][2] != 0 else {
                const ctx: usize = if (w.up != null and w.left != null) (if (!l.inter() and !u.inter()) 3 else @intFromBool(!l.inter() or !u.inter())) else if (w.up != null) 2 * @as(usize, @intFromBool(!u.inter())) else if (w.left != null) 2 * @as(usize, @intFromBool(!l.inter())) else 0;
                const v = w.c.bit(o.moved[ctx]);
                w.counts.moved[ctx][v] += 1;
                inter = v == 1;
            }
            w.readTurn(!b.skip or !inter);
            if (inter) return w.moving(u, l);
            w.eachMode(struct {
                fn read(q: *W, k: usize) u8 {
                    const ctx = if (k == 4) size_group[q.b.size] else 0;
                    const v = q.c.leaf(&mode_tree, &q.d.odds.modes[ctx]);
                    q.counts.modes[ctx][v] += 1;
                    return v;
                }
            }.read);
            w.tone = w.c.leaf(&mode_tree, &o.tones[b.mode]);
            w.counts.tones[b.mode][w.tone] += 1;
        }

        fn moving(w: *W, u: *const Block, l: *const Block) void {
            const b = w.b;
            const h = &w.d.head;
            const o = &w.d.odds;
            w.readRefs(u, l);
            const many: usize = if (b.one()) 1 else 2;
            var best: [2]Move = undefined;
            for (0..many) |i| {
                w.near[i] = w.search(b.refs[i], null, i == 0);
                for (&w.near[i]) |*m| m.* = w.settle(m.*);
                best[i] = w.near[i][0];
            }
            const crowd = w.crowd;
            const pick = struct {
                fn pick(q: *W, ctx: usize) u8 {
                    const v = q.c.leaf(&kind_tree, &q.d.odds.kinds[ctx]);
                    q.counts.kinds[ctx][v] += 1;
                    return nearest + v;
                }
            }.pick;
            if (w.has(3)) b.mode = zero else if (b.size >= small) b.mode = pick(w, crowd);
            if (h.filter == 4) {
                const left: u8 = if (l.inter()) l.filter else 3;
                const above: u8 = if (u.inter()) u.filter else 3;
                const ctx = if (left == above) left else if (left == 3) above else if (above == 3) left else 3;
                b.filter = w.c.leaf(&filter_tree, &o.filters[ctx]);
                w.counts.filters[ctx][b.filter] += 1;
            } else b.filter = h.filter;
            if (b.size >= small) {
                for (0..many) |i| b.moves[i] = @splat(w.choose(i, best[i]));
                return;
            }
            const across = @as(usize, 1) << wide_log[b.size];
            const down = @as(usize, 1) << tall_log[b.size];
            var y: usize = 0;
            while (y < 2) : (y += down) {
                var x: usize = 0;
                while (x < 2) : (x += across) {
                    const k = y * 2 + x;
                    b.mode = pick(w, crowd);
                    if (b.mode == nearest or b.mode == close) for (0..many) |i| w.nearSmall(i, k);
                    for (0..many) |i| {
                        const m = w.choose(i, best[i]);
                        for (0..down) |j| @memset(b.moves[i][k + j * 2 ..][0..across], m);
                    }
                }
            }
        }

        fn choose(w: *W, i: usize, best: Move) Move {
            return switch (w.b.mode) {
                nearest => w.near[i][0],
                close => w.near[i][1],
                new => w.readMove(best),
                else => still,
            };
        }

        fn readRefs(w: *W, u: *const Block, l: *const Block) void {
            const b = w.b;
            const h = &w.d.head;
            const o = &w.d.odds;
            if (w.has(2)) {
                b.refs = .{ @intCast(w.d.parts.is[b.part][2]), 0 };
                return;
            }
            const has_u = w.up != null;
            const has_l = w.left != null;
            var pair = h.pairs == 1;
            if (h.pairs == 2) {
                const f = h.fixed;
                const ctx: usize = if (has_u and has_l) blk: {
                    if (u.one() and l.one()) break :blk @intFromBool(u.refs[0] == f) ^ @intFromBool(l.refs[0] == f);
                    if (u.one()) break :blk 2 + @as(usize, @intFromBool(u.refs[0] == f or !u.inter()));
                    if (l.one()) break :blk 2 + @as(usize, @intFromBool(l.refs[0] == f or !l.inter()));
                    break :blk 4;
                } else if (has_u or has_l) blk: {
                    const q = if (has_u) u else l;
                    break :blk if (q.one()) @intFromBool(q.refs[0] == f) else 3;
                } else 1;
                const v = w.c.bit(o.pairs[ctx]);
                w.counts.pairs[ctx][v] += 1;
                pair = v == 1;
            }
            if (pair) {
                const at: usize = @intFromBool(h.ahead[h.fixed]);
                const ctx = w.mateContext(u, l, 1 - at);
                const v = w.c.bit(o.mates[ctx]);
                w.counts.mates[ctx][v] += 1;
                b.refs[at] = h.fixed;
                b.refs[1 - at] = h.loose[v];
                return;
            }
            const one = w.firstContext(u, l);
            const v = w.c.bit(o.refs[one][0]);
            w.counts.refs[one][0][v] += 1;
            if (v == 0) {
                b.refs = .{ 1, 0 };
                return;
            }
            const two = w.secondContext(u, l);
            const x = w.c.bit(o.refs[two][1]);
            w.counts.refs[two][1][x] += 1;
            b.refs = .{ @as(u8, 2) + x, 0 };
        }

        fn mateContext(w: *const W, u: *const Block, l: *const Block, loose: usize) usize {
            const h = &w.d.head;
            const v = h.loose;
            const of = struct {
                fn of(q: *const Block, at: usize) u8 {
                    return if (q.one()) q.refs[0] else q.refs[at];
                }
            }.of;
            const a = of(u, loose);
            const c = of(l, loose);
            if (w.up != null and w.left != null) {
                if (!u.inter() and !l.inter()) return 2;
                if (!l.inter()) return 1 + 2 * @as(usize, @intFromBool(a != v[1]));
                if (!u.inter()) return 1 + 2 * @as(usize, @intFromBool(c != v[1]));
                if (a == c and v[1] == a) return 0;
                if (l.one() and u.one()) {
                    if (a == h.fixed and c == v[0] or c == h.fixed and a == v[0]) return 4;
                    return if (a == c) 3 else 1;
                }
                if (l.one() or u.one()) {
                    const double = if (l.one()) a else c;
                    const single = if (u.one()) a else c;
                    if (double == v[1] and single != v[1]) return 1;
                    if (single == v[1] and double != v[1]) return 2;
                    return 4;
                }
                return if (a == c) 4 else 2;
            }
            if (w.up == null and w.left == null) return 2;
            const q = if (w.up != null) u else l;
            if (!q.inter()) return 2;
            return @as(usize, if (q.one()) 3 else 4) * @intFromBool(of(q, loose) != v[1]);
        }

        fn firstContext(w: *const W, u: *const Block, l: *const Block) usize {
            const alone = struct {
                fn alone(q: *const Block) usize {
                    if (q.one()) return 4 * @as(usize, @intFromBool(q.refs[0] == 1));
                    return 1 + @as(usize, @intFromBool(q.has(1)));
                }
            }.alone;
            if (w.up != null and w.left != null) {
                if (!u.inter() and !l.inter()) return 2;
                if (!l.inter()) return alone(u);
                if (!u.inter()) return alone(l);
                if (u.one() and l.one()) return 2 * @as(usize, @intFromBool(u.refs[0] == 1)) + 2 * @as(usize, @intFromBool(l.refs[0] == 1));
                if (!u.one() and !l.one()) return 1 + @as(usize, @intFromBool(u.has(1) or l.has(1)));
                const single = if (u.one()) u else l;
                const double = if (u.one()) l else u;
                return (if (single.refs[0] == 1) @as(usize, 3) else 0) + @intFromBool(double.has(1));
            }
            if (w.up == null and w.left == null) return 2;
            const q = if (w.up != null) u else l;
            return if (q.inter()) alone(q) else 2;
        }

        fn secondContext(w: *const W, u: *const Block, l: *const Block) usize {
            const alone = struct {
                fn alone(q: *const Block) usize {
                    if (!q.one()) return 1 + 2 * @as(usize, @intFromBool(q.has(2)));
                    return if (q.refs[0] == 1) 3 else 4 * @as(usize, @intFromBool(q.refs[0] == 2));
                }
            }.alone;
            const gold = struct {
                fn gold(q: *const Block) usize {
                    return @intFromBool(q.refs[0] == 2);
                }
            }.gold;
            if (w.up != null and w.left != null) {
                if (!u.inter() and !l.inter()) return 2;
                if (!l.inter()) return alone(u);
                if (!u.inter()) return alone(l);
                if (u.one() and l.one()) {
                    if (u.refs[0] == 1 and l.refs[0] == 1) return 3;
                    if (u.refs[0] == 1) return 4 * gold(l);
                    if (l.refs[0] == 1) return 4 * gold(u);
                    return 2 * gold(u) + 2 * gold(l);
                }
                if (!u.one() and !l.one()) return if (std.mem.eql(u8, &u.refs, &l.refs)) 3 * @as(usize, @intFromBool(u.has(2))) else 2;
                const single = if (u.one()) u else l;
                const double = if (u.one()) l else u;
                const any: usize = @intFromBool(double.has(2));
                return switch (single.refs[0]) {
                    2 => 3 + any,
                    3 => any,
                    else => 1 + 2 * any,
                };
            }
            if (w.up == null and w.left == null) return 2;
            const q = if (w.up != null) u else l;
            if (!q.inter() or q.refs[0] == 1 and q.one()) return 2;
            return if (q.one()) 4 * gold(q) else 3 * @as(usize, @intFromBool(q.has(2)));
        }

        // ---------------------------------------------------- movimientos

        fn clampMove(w: *const W, m: Move, border: i32) Move {
            const d = w.d;
            const x: i32 = @intCast(w.x);
            const y: i32 = @intCast(w.y);
            const right = (@as(i32, @intCast(d.wide)) - wide8[w.b.size] - x) * 64;
            const low = (@as(i32, @intCast(d.tall)) - tall8[w.b.size] - y) * 64;
            return .{ @intCast(std.math.clamp(@as(i32, m[0]), -y * 64 - border, low + border)), @intCast(std.math.clamp(@as(i32, m[1]), -x * 64 - border, right + border)) };
        }

        fn tiny(m: Move) bool {
            return @abs(@as(i32, m[0])) >> 3 < 8 and @abs(@as(i32, m[1])) >> 3 < 8;
        }

        /// Le quita los octavos si no toca tenerlos.
        fn settle(w: *const W, m: Move) Move {
            var out = m;
            if (!w.d.head.fine or !tiny(m)) for (&out) |*v| {
                if (v.* & 1 == 1) v.* += if (v.* > 0) -1 else 1;
            };
            return w.clampMove(out, (160 - 4) << 3);
        }

        const Found = struct {
            all: [2]Move = @splat(still),
            n: usize = 0,

            fn add(f: *Found, m: Move) void {
                if (f.n >= 2 or f.n == 1 and same(m, f.all[0])) return;
                f.all[f.n] = m;
                f.n += 1;
            }
        };
        fn same(a: Move, b: Move) bool {
            return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
        }

        /// Los dos movimientos más repetidos de alrededor. `k` es el cuarto, en los pequeños.
        fn search(w: *W, ref: u8, k: ?usize, count: bool) [2]Move {
            const d = w.d;
            var f: Found = .{};
            var crowd: usize = 0;
            var others: [8]*const Block = undefined;
            var n: usize = 0;
            for (codes.around[w.b.size], 0..) |spot, i| {
                const y = @as(isize, @intCast(w.y)) + spot[0];
                const x = @as(isize, @intCast(w.x)) + spot[1];
                if (y < 0 or y >= d.tall or x < w.from or x >= w.to) continue;
                const q = &d.blocks[0][d.who[0][@as(usize, @intCast(y)) * d.wide + @as(usize, @intCast(x))]];
                others[n] = q;
                n += 1;
                if (i < 2) {
                    crowd += ([14]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 0, 0, 3, 1 })[q.mode];
                    // De los de al lado se mira el cuarto que toca.
                    const at: usize = if (k) |own| ([4][2]u8{ .{ 1, 2 }, .{ 1, 3 }, .{ 3, 2 }, .{ 3, 3 } })[own][@intFromBool(spot[1] == 0)] else 3;
                    if (q.refs[0] == ref) f.add(q.moves[0][at]) else if (q.refs[1] == ref) f.add(q.moves[1][at]);
                } else if (q.refs[0] == ref) f.add(q.moves[0][3]) else if (q.refs[1] == ref) f.add(q.moves[1][3]);
            }
            if (count) w.crowd = ([19]u8{ 2, 3, 4, 1, 3, 0, 0, 0, 0, 5, 5, 0, 5, 0, 0, 0, 0, 0, 6 })[crowd];
            if (f.n < 2) {
                const at = w.y * d.wide + w.x;
                const old: ?*const Block = if (d.before) &d.blocks[1][d.who[1][at]] else null;
                if (old) |q| if (q.refs[0] == ref) f.add(q.moves[0][3]) else if (q.refs[1] == ref) f.add(q.moves[1][3]);
                for (others[0..n]) |q| w.different(&f, q, ref);
                if (old) |q| w.different(&f, q, ref);
            }
            for (&f.all) |*m| m.* = w.clampMove(m.*, 128);
            return f.all;
        }

        /// Uno de otra imagen también da una idea; si va al revés en el tiempo, al revés.
        fn different(w: *const W, f: *Found, q: *const Block, ref: u8) void {
            const ahead = &w.d.head.ahead;
            const flip = struct {
                fn flip(m: Move, yes: bool) Move {
                    return if (yes) .{ -%m[0], -%m[1] } else m;
                }
            }.flip;
            const equal = same(q.moves[0][3], q.moves[1][3]);
            if (q.refs[0] != 0 and q.refs[0] != ref) f.add(flip(q.moves[0][3], ahead[q.refs[0]] != ahead[ref]));
            if (q.refs[1] != 0 and q.refs[1] != ref and !equal) f.add(flip(q.moves[1][3], ahead[q.refs[1]] != ahead[ref]));
        }

        fn nearSmall(w: *W, i: usize, k: usize) void {
            const m = &w.b.moves[i];
            const list = w.search(w.b.refs[i], k, false);
            var f: Found = .{};
            switch (k) {
                0 => {
                    w.near[i] = list;
                    return;
                },
                1, 2 => f.add(m[0]),
                else => {
                    f.add(m[2]);
                    f.add(m[1]);
                    f.add(m[0]);
                },
            }
            for (list) |v| f.add(v);
            w.near[i] = f.all;
        }

        fn readMove(w: *W, best: Move) Move {
            const fine = w.d.head.fine and tiny(best);
            const joint = w.c.leaf(&joint_tree, &w.d.odds.joints);
            w.counts.joints[joint] += 1;
            var out = best;
            if (joint >= 2) out[0] = @truncate(@as(i32, out[0]) + w.readPiece(0, fine));
            if (joint & 1 == 1) out[1] = @truncate(@as(i32, out[1]) + w.readPiece(1, fine));
            return out;
        }

        fn readPiece(w: *W, i: usize, fine: bool) i32 {
            const c = &w.c;
            const o = &w.d.odds;
            const n = w.counts;
            const sign = c.bit(o.signs[i]);
            n.signs[i][sign] += 1;
            const class = c.leaf(&class_tree, &o.classes[i]);
            n.classes[i][class] += 1;
            var size: i32 = undefined;
            if (class == 0) {
                const whole = c.bit(o.first[i]);
                n.first[i][whole] += 1;
                const part = c.leaf(&quarter_tree, &o.first_quarters[i][whole]);
                n.first_quarters[i][whole][part] += 1;
                const last = if (fine) c.bit(o.first_eighth[i]) else 1;
                n.first_eighth[i][last] += 1;
                size = (@as(i32, whole) << 3 | @as(i32, part) << 1 | last) + 1;
            } else {
                var whole: i32 = 0;
                for (0..class) |k| {
                    const v = c.bit(o.bits[i][k]);
                    n.bits[i][k][v] += 1;
                    whole |= @as(i32, v) << @intCast(k);
                }
                const part = c.leaf(&quarter_tree, &o.quarters[i]);
                n.quarters[i][part] += 1;
                const last = if (fine) c.bit(o.eighth[i]) else 1;
                n.eighth[i][last] += 1;
                size = (@as(i32, 2) << @intCast(class + 2)) + (whole << 3 | @as(i32, part) << 1 | last) + 1;
            }
            return if (sign == 1) -size else size;
        }

        // ------------------------------------------------------ los puntos

        fn rest(w: *W) void {
            const b = w.b;
            const d = w.d;
            const inter = b.inter();
            if (inter) w.bring();
            // En cuadros de 4.
            const across = @as(usize, wide8[b.size]) * 2;
            const down = @as(usize, tall8[b.size]) * 2;
            if (b.skip) {
                for (0..3) |k| {
                    const half: u1 = @intFromBool(k > 0);
                    @memset(d.above[k][w.x * 2 >> half ..][0 .. across >> half], 0);
                    @memset(w.beside[k][(w.y & 7) * 2 >> half ..][0 .. down >> half], 0);
                }
                if (inter) return;
            }
            var any = false;
            for (0..3) |k| {
                const half: u1 = @intFromBool(k > 0);
                const turn: u2 = @intCast(if (k == 0) b.turn else if (b.size < small) 0 else @min(b.turn, largest[b.size - 3]));
                const step = @as(usize, 1) << turn;
                const wide = across >> half;
                const tall = down >> half;
                const x0 = w.x * 2 >> half;
                const y0 = w.y * 2 >> half;
                const right = d.wide * 2 >> half;
                const low = d.tall * 2 >> half;
                const above = d.above[k][x0..];
                const beside = w.beside[k][(w.y & 7) * 2 >> half ..];
                var n: usize = 0;
                var y: usize = 0;
                while (y < tall) : (y += step) {
                    var x: usize = 0;
                    while (x < wide) : ({
                        x += step;
                        n += 1;
                    }) {
                        if (x0 + x >= right or y0 + y >= low) {
                            if (!b.skip) {
                                @memset(above[x..][0..step], 0);
                                @memset(beside[y..][0..step], 0);
                            }
                            continue;
                        }
                        const out = w.planes[k] + (y0 + y) * 4 * w.strides[k] + (x0 + x) * 4;
                        const mode = if (k > 0) w.tone else if (b.size < small) b.modes[n] else b.mode;
                        if (!inter) w.guess(k, turn, mode, x0 + x, y0 + y, .{ x > 0 or w.left != null, y > 0 or w.up != null }, turn == 0 and x + 1 < wide, .{ right, low }, out);
                        if (b.skip) continue;
                        var ctx: usize = 0;
                        for (above[x..][0..step]) |v| ctx |= v;
                        var other: usize = 0;
                        for (beside[y..][0..step]) |v| other |= v;
                        const way: pixels.Way = if (k > 0 or turn == 3 or inter or d.head.exact) .both else ways[mode];
                        const some = w.values(k, turn, way, ctx + other, out);
                        any = any or some;
                        // Lo que se sale de la imagen cuenta como que no tiene nada.
                        const v: u8 = @intFromBool(some);
                        for (above[x..][0..step], x0 + x..) |*o, at| o.* = if (at < right) v else 0;
                        for (beside[y..][0..step], y0 + y..) |*o, at| o.* = if (at < low) v else 0;
                    }
                }
            }
            if (inter and b.size >= small and !any) b.skip = true;
        }

        /// Lee los valores de un bloque y los suma. Si no hay ninguno, no.
        fn values(w: *W, k: usize, turn: u2, way: pixels.Way, first: usize, out: [*]T) bool {
            const b = w.b;
            const color: usize = @intFromBool(k > 0);
            const moved: usize = @intFromBool(b.inter());
            const odds = &w.d.odds.coefs[turn][color][moved];
            const counts = &w.counts.coefs[turn][color][moved];
            const asked = &w.counts.asked[turn][color][moved];
            const order = &orders[turn][@intFromEnum(way)];
            const table = &bands[@intFromBool(turn > 0)];
            const all = @as(usize, 16) << (2 * @as(u3, turn));
            const steps = &w.steps[b.part][color];
            var ctx = first;
            var c: usize = 0;
            var spots: usize = 0;
            var total: u32 = 0;
            const cache = &w.cache;
            // Se trabaja con una copia para que no vaya y venga de la memoria.
            var coder = w.c;
            {
                @setRuntimeSafety(false);
                while (c < all) {
                    var band: usize = if (c < 32) table[c] else 5;
                    asked[band][ctx] += 1;
                    if (coder.bit(odds[band][ctx][0]) == 0) {
                        counts[band][ctx][3] += 1;
                        break;
                    }
                    while (coder.bit(odds[band][ctx][1]) == 0) {
                        counts[band][ctx][0] += 1;
                        cache[order.at[c]] = 0;
                        c += 1;
                        if (c >= all) break;
                        const near = order.near[c];
                        ctx = (1 + @as(usize, cache[near[0]]) + cache[near[1]]) >> 1;
                        band = if (c < 32) table[c] else 5;
                    }
                    if (c >= all) break;
                    const at = order.at[c];
                    var v: i32 = 1;
                    if (coder.bit(odds[band][ctx][2]) == 0) {
                        counts[band][ctx][1] += 1;
                        cache[at] = 1;
                    } else {
                        counts[band][ctx][2] += 1;
                        const t = &tails[odds[band][ctx][2]];
                        if (coder.bit(t[0]) == 0) {
                            v = 2;
                            cache[at] = 2;
                            if (coder.bit(t[1]) == 1) {
                                v = 3 + @as(i32, coder.bit(t[2]));
                                cache[at] = 3;
                            }
                        } else {
                            var class: usize = undefined;
                            if (coder.bit(t[3]) == 0) {
                                class = coder.bit(t[4]);
                                cache[at] = 4;
                            } else {
                                class = if (coder.bit(t[5]) == 0) 2 + @as(usize, coder.bit(t[6])) else 4 + @as(usize, coder.bit(t[7]));
                                cache[at] = 5;
                            }
                            v = 0;
                            if (class == 5) for (0..depth - 8) |_| {
                                v = v << 1 | coder.bit(255);
                            };
                            for (extras[class]) |p| v = v << 1 | coder.bit(p);
                            v += bases[class];
                        }
                    }
                    v *%= steps[@intFromBool(c > 0)];
                    if (turn == 3) v = @divTrunc(v, 2);
                    total +|= @bitCast(v);
                    w.coefs[at] = if (coder.bit(128) == 1) -%v else v;
                    spots |= at;
                    c += 1;
                    if (c >= all) break;
                    const near = order.near[c];
                    ctx = (1 + @as(usize, cache[near[0]]) + cache[near[1]]) >> 1;
                }
            }
            w.c = coder;
            if (c == 0) return false;
            const stride = w.strides[k];
            if (w.d.head.exact) {
                P.addExact(w.coefs[0..16], out, stride);
                w.coefs[0..16].* = @splat(0);
                return true;
            }
            switch (turn) {
                inline else => |t| {
                    const log = @as(comptime_int, t) + 2;
                    const n = 1 << log;
                    if (c == 1 and way == .both) {
                        P.addFlat(log, w.coefs[0], out, stride);
                        w.coefs[0] = 0;
                        return true;
                    }
                    const rows = spots & (n - 1);
                    const columns = spots >> log;
                    P.add(log, way, w.coefs[0 .. n * n], rows, columns, total > 32000, out, stride);
                    @memset(w.coefs[0 .. (columns + 1) * n], 0);
                },
            }
            return true;
        }

        /// Adivina un bloque por sus vecinos. `x` e `y` van en cuadros de 4.
        fn guess(w: *W, k: usize, turn: u2, mode: u8, x: usize, y: usize, around: [2]bool, more: bool, end: [2]usize, out: [*]T) void {
            const n = @as(usize, 4) << turn;
            const stride = w.strides[k];
            const half: T = 1 << (depth - 1);
            var e: pixels.Edge(T) = undefined;
            const up = e.up[1..];
            if (around[1]) {
                const from = out - stride;
                const have = @min((end[0] - x) * 4, if (more) 2 * n else n);
                @memcpy(up[0..have], from[0..have]);
                @memset(up[have .. 2 * n], up[have - 1]);
                e.up[0] = if (around[0]) (from - 1)[0] else half + 1;
            } else @memset(e.up[0 .. 2 * n + 1], half - 1);
            if (around[0]) {
                const have = @min((end[1] - y) * 4, n);
                for (e.left[0..have], 0..) |*o, i| o.* = (out + i * stride - 1)[0];
                @memset(e.left[have..n], e.left[have - 1]);
            } else @memset(e.left[0..n], half + 1);
            switch (turn) {
                inline else => |t| P.guess(4 << @as(comptime_int, t), mode, around, &e, out, stride),
            }
        }

        // --------------------------------------------------- de otra imagen

        fn bring(w: *W) void {
            const b = w.b;
            for (0..if (b.one()) @as(usize, 1) else 2) |i| for (0..3) |k| {
                const m = &b.moves[i];
                if (b.size >= small) {
                    w.fetch(k, i, m[0], 0, 0, @as(usize, wide8[b.size]) * 8, @as(usize, tall8[b.size]) * 8);
                } else if (k == 0) {
                    for (0..4) |j| w.fetch(k, i, m[j], (j & 1) * 4, (j >> 1) * 4, 4, 4);
                } else {
                    var mean: Move = undefined;
                    for (&mean, 0..) |*o, j| {
                        const sum = @as(i32, m[0][j]) + m[1][j] + m[2][j] + m[3][j];
                        o.* = @intCast(@divTrunc(if (sum < 0) sum - 2 else sum + 2, 4));
                    }
                    w.fetch(k, i, mean, 0, 0, 8, 8);
                }
            };
        }

        /// Trae un trozo. El sitio y el tamaño van en puntos de luz.
        fn fetch(w: *W, k: usize, i: usize, m: Move, dx: usize, dy: usize, wide: usize, tall: usize) void {
            const b = w.b;
            const d = w.d;
            const half: u1 = @intFromBool(k > 0);
            const o = &w.others[b.refs[i] - 1];
            const x = (w.x * 8 + dx) >> half;
            const y = (w.y * 8 + dy) >> half;
            const across = wide >> half;
            const down = tall >> half;
            // Muy fuera ya no cambia nada.
            var to: [2]i32 = undefined;
            for (&to, m, [2]usize{ w.y, w.x }, [2]usize{ d.tall, d.wide }, [2]u8{ tall8[b.size], wide8[b.size] }) |*v, own, at, all, size| {
                const from = -@as(i32, @intCast(at * 128)) >> half;
                const last = (@as(i32, @intCast(all)) - size - @as(i32, @intCast(at))) * 128 >> half;
                const reach = (4 + (@as(i32, size) * 8 >> half)) << 4;
                v.* = std.math.clamp(@as(i32, own) * 2 >> half, from - reach, last + reach - 16);
            }
            const second = i == 1;
            const out = if (second) &w.second else w.planes[k] + y * w.strides[k] + x;
            const stride = if (second) 64 else w.strides[k];
            const right = @as(isize, @intCast((o.width + half) >> half)) - 1;
            const low = @as(isize, @intCast((o.height + half) >> half)) - 1;
            if (o.scale) |by| {
                const place = struct {
                    fn place(at: usize, luma: usize, scale: usize, move: i32) i64 {
                        const base = (at * scale) >> 14;
                        const part = (16 * luma * scale >> 14) & 15;
                        return @as(i64, @intCast(base * 16 + part)) + (@as(i64, move) * @as(i64, @intCast(scale)) >> 14);
                    }
                }.place;
                const u = place(x, x << half, by[0], to[1]);
                const v = place(y, y << half, by[1], to[0]);
                const step = [2]usize{ 16 * by[0] >> 14, 16 * by[1] >> 14 };
                const fx: usize = @intCast(u & 15);
                const fy: usize = @intCast(v & 15);
                const n = ((across - 1) * step[0] + fx >> 4) + 8;
                const r = ((down - 1) * step[1] + fy >> 4) + 8;
                const from, const pace = w.window(o.points[k], o.strides[k], right, low, @intCast((u >> 4) - 3), @intCast((v >> 4) - 3), n, r);
                P.scale(from + 3 * pace + 3, pace, b.filter, fx, fy, step, across, down, out, stride);
            } else {
                const u = @as(isize, @intCast(x * 16)) + to[1];
                const v = @as(isize, @intCast(y * 16)) + to[0];
                const from, const pace = w.window(o.points[k], o.strides[k], right, low, (u >> 4) - 3, (v >> 4) - 3, across + 7, down + 7);
                P.move(from + 3 * pace + 3, pace, b.filter, @intCast(u & 15), @intCast(v & 15), across, down, out, stride);
            }
            if (second) P.mix(w.planes[k] + y * w.strides[k] + x, w.strides[k], &w.second, 64, across, down);
        }

        /// Los puntos desde `(x, y)`; si se sale, se repite el borde.
        fn window(w: *W, points: [*]const T, stride: usize, right: isize, low: isize, x: isize, y: isize, n: usize, r: usize) struct { [*]const T, usize } {
            if (x >= 0 and y >= 0 and x + @as(isize, @intCast(n)) <= right + 1 and y + @as(isize, @intCast(r)) <= low + 1) return .{ points + @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x)), stride };
            const pace = 5 * 64 + 16;
            for (0..r) |j| {
                const row = points + @as(usize, @intCast(std.math.clamp(y + @as(isize, @intCast(j)), 0, low))) * stride;
                const out = w.room[j * pace ..][0..n];
                // Lo que falta por la izquierda, lo que hay y lo que falta por la derecha.
                const before: usize = @intCast(std.math.clamp(-x, 0, @as(isize, @intCast(n))));
                const end: usize = @intCast(std.math.clamp(right + 1 - x, 0, @as(isize, @intCast(n))));
                if (before > 0) @memset(out[0..before], row[0]);
                if (end > before) @memcpy(out[before..end], (row + @as(usize, @intCast(x + @as(isize, @intCast(before)))))[0 .. end - before]);
                if (end < n) @memset(out[@max(end, before)..], row[@intCast(right)]);
            }
            return .{ &w.room, pace };
        }
    };
}

// ---------------------------------------------------------------- junturas

fn Soften(comptime depth: comptime_int) type {
    return struct {
        const P = pixels.Pixels(depth);

        /// Una fila de cuadros de 64. Va siempre por detrás de la de arriba.
        fn row(d: *Decoder, r: usize) void {
            const n = (d.wide + 7) >> 3;
            const h = &d.head;
            var forces: [64]pixels.Force = undefined;
            for (&forces, 0..) |*f, level| {
                const by: u2 = if (h.sharp > 4) 2 else if (h.sharp > 0) 1 else 0;
                var limit: i16 = @intCast(level >> by);
                if (h.sharp > 0) limit = @min(limit, 9 - @as(i16, h.sharp));
                limit = @max(limit, 1);
                f.* = .{ .limit = limit, .both = 2 * (@as(i16, @intCast(level)) + 2) + limit, .high = @intCast(level >> 4) };
            }
            for (0..n) |c| {
                if (r > 0) _ = crew.past(&d.done[r - 1], @min(c + 1, n - 1));
                for (0..3) |k| {
                    square(d, &forces, k, false, c * 8, r * 8);
                    square(d, &forces, k, true, c * 8, r * 8);
                }
                crew.tell(&d.done[r], c + 1, n);
            }
        }

        fn square(d: *Decoder, forces: *const [64]pixels.Force, k: usize, comptime down: bool, x0: usize, y0: usize) void {
            const p = d.picture.?;
            const half: u1 = @intFromBool(k > 0);
            const step = @as(usize, 1) << half;
            const stride = p.stride[k];
            const points = p.points(P.T)[p.from[k]..].ptr;
            var y = y0;
            while (y < @min(y0 + 8, d.tall)) : (y += step) {
                var x = x0;
                while (x < @min(x0 + 8, d.wide)) : (x += step) {
                    const b = &d.blocks[0][d.who[0][y * d.wide + x]];
                    if (b.level == 0) continue;
                    const turn = if (k == 0) b.turn else if (b.size < small) 0 else @min(b.turn, largest[b.size - 3]);
                    const at = if (down) y else x;
                    const all = if (down) d.tall else d.wide;
                    const size = if (half == 1) @max(b.size, 6) else b.size;
                    const out = points + (y * 8 >> half) * stride + (x * 8 >> half);
                    for (0..2) |inner| {
                        // Lo que se cuenta desde el principio del cuadro grande, de 4 en 4.
                        const n = ((at & 7) >> half) * 2 + inner;
                        const here = at + inner * step / 2;
                        if (inner == 1 and half == 1 and at + 1 >= all) break;
                        if (inner == 0 and at == 0) continue;
                        const edge = inner == 0 and at & ((if (down) tall8[size] else wide8[size]) - 1) == 0;
                        var turns = n & ((@as(usize, 1) << @intCast(turn)) - 1) == 0;
                        if (down and half == 1 and inner == 1 and d.wide & 1 == 1 and x + 1 >= d.wide) turns = false;
                        if (!edge and !(turns and (!b.inter() or !b.skip))) continue;
                        var reach: u8 = @min(turn, 2);
                        if (reach == 0 and n & 7 == 0) reach = 1;
                        if (reach == 2 and half == 1 and here == all - 1) reach = 1;
                        const to = if (down) out + inner * 4 * stride else out + inner * 4;
                        const f = forces[b.level];
                        switch (reach) {
                            0 => P.seam(4, down, to, stride, f),
                            1 => P.seam(8, down, to, stride, f),
                            else => P.seam(16, down, to, stride, f),
                        }
                    }
                }
            }
        }
    };
}
