//! Las cabeceras de AV1: qué forma tiene el vídeo y con qué se ha hecho cada imagen.

const std = @import("std");
const codes = @import("codes1.zig");
pub const Bits = @import("vp9.zig").Bits;
const recenter = @import("coder1.zig").recenter;

pub const Failure = error{ OutOfMemory, Damaged, Unsupported };

/// La forma del vídeo entero.
pub const Sequence = struct {
    profile: u32 = 0,
    still: bool = false,
    reduced: bool = false,
    /// Hay que saltarse estos bits de las horas en cada imagen.
    timed: bool = false,
    clock_bits: usize = 0,
    remove_bits: usize = 0,
    points: usize = 1,
    layers: [32]u32 = @splat(0),
    modelled: [32]bool = @splat(false),
    wide_bits: usize = 0,
    tall_bits: usize = 0,
    wide: u32 = 0,
    tall: u32 = 0,
    /// Cuántos bits lleva el número de cada imagen, si lo lleva.
    id_bits: usize = 0,
    id_step_bits: usize = 0,
    large: bool = false,
    filter_intra: bool = false,
    edge_filter: bool = false,
    interintra: bool = false,
    masked: bool = false,
    warped: bool = false,
    dual: bool = false,
    ordered: bool = false,
    joint: bool = false,
    ref_moves: bool = false,
    /// 2 es que lo dice cada imagen.
    screen: u32 = 2,
    whole: u32 = 2,
    order_bits: u5 = 0,
    superres: bool = false,
    cdef: bool = false,
    restore: bool = false,
    deep: u32 = 8,
    gray: bool = false,
    transfer: u32 = 2,
    matrix: u32 = 2,
    full: bool = false,
    /// Si el color va a la mitad de ancho y de alto.
    half_x: bool = true,
    half_y: bool = true,
    split_uv: bool = false,
    grain: bool = false,

    /// Lo lejos que están dos imágenes, contando que el número da la vuelta.
    pub fn distance(s: *const Sequence, a: u32, b: u32) i32 {
        if (!s.ordered) return 0;
        const diff = @as(i32, @intCast(a)) - @as(i32, @intCast(b));
        const m = @as(i32, 1) << (s.order_bits - 1);
        return (diff & (m - 1)) - (diff & m);
    }

    pub fn read(data: []const u8) ?Sequence {
        var bits: Bits = .{ .data = data };
        const b = &bits;
        var s: Sequence = .{};
        s.profile = b.get(3);
        s.still = b.flag();
        s.reduced = b.flag();
        if (s.reduced) {
            b.at += 5;
        } else {
            var model = false;
            var delay: usize = 0;
            if (b.flag()) {
                b.at += 64;
                const even = b.flag();
                if (even) _ = uvlc(b);
                model = b.flag();
                if (model) {
                    delay = b.get(5) + 1;
                    b.at += 32;
                    s.remove_bits = b.get(5) + 1;
                    s.clock_bits = b.get(5) + 1;
                    s.timed = !even;
                }
            }
            const wait = b.flag();
            s.points = b.get(5) + 1;
            for (0..s.points) |i| {
                s.layers[i] = b.get(12);
                if (b.get(5) > 7) b.at += 1;
                if (model) {
                    s.modelled[i] = b.flag();
                    if (s.modelled[i]) b.at += 2 * delay + 1;
                }
                if (wait and b.flag()) b.at += 4;
            }
        }
        s.wide_bits = b.get(4) + 1;
        s.tall_bits = b.get(4) + 1;
        s.wide = b.get(s.wide_bits) + 1;
        s.tall = b.get(s.tall_bits) + 1;
        if (!s.reduced and b.flag()) {
            s.id_step_bits = b.get(4) + 2;
            s.id_bits = b.get(3) + 1 + s.id_step_bits;
        }
        s.large = b.flag();
        s.filter_intra = b.flag();
        s.edge_filter = b.flag();
        if (!s.reduced) {
            s.interintra = b.flag();
            s.masked = b.flag();
            s.warped = b.flag();
            s.dual = b.flag();
            s.ordered = b.flag();
            if (s.ordered) {
                s.joint = b.flag();
                s.ref_moves = b.flag();
            }
            if (!b.flag()) s.screen = b.get(1);
            if (s.screen > 0 and !b.flag()) s.whole = b.get(1);
            if (s.ordered) s.order_bits = @intCast(b.get(3) + 1);
        }
        s.superres = b.flag();
        s.cdef = b.flag();
        s.restore = b.flag();
        s.colors(b);
        s.grain = b.flag();
        if (b.at > data.len * 8 or s.profile > 2) return null;
        return s;
    }

    fn colors(s: *Sequence, b: *Bits) void {
        const high = b.flag();
        s.deep = if (s.profile == 2 and high) (if (b.flag()) 12 else 10) else if (high) 10 else 8;
        s.gray = s.profile != 1 and b.flag();
        var primaries: u32 = 2;
        if (b.flag()) {
            primaries = b.get(8);
            s.transfer = b.get(8);
            s.matrix = b.get(8);
        }
        if (s.gray) {
            s.full = b.flag();
            return;
        }
        if (primaries == 1 and s.transfer == 13 and s.matrix == 0) {
            s.full = true;
            s.half_x = false;
            s.half_y = false;
        } else {
            s.full = b.flag();
            if (s.profile == 1) {
                s.half_x = false;
                s.half_y = false;
            } else if (s.profile == 2) {
                s.half_x = s.deep < 12 or b.flag();
                s.half_y = s.deep == 12 and s.half_x and b.flag();
            }
            if (s.half_x and s.half_y) b.at += 2;
        }
        s.split_uv = b.flag();
    }
};

/// Cómo se mueve una imagen entera respecto a otra.
pub const Warp = struct {
    /// 0 nada, 1 se desplaza, 2 gira y se acerca, 3 también se inclina.
    kind: u8 = 0,
    m: [6]i32 = .{ 0, 0, 1 << 16, 0, 0, 1 << 16 },
};

/// El grano de película que se añade al enseñarla.
pub const Grain = struct {
    on: bool = false,
    seed: u32 = 0,
    many: [3]usize = @splat(0),
    /// Para cada plano, en qué valor y cuánto.
    points: [3][16][2]u8 = @splat(@splat(.{ 0, 0 })),
    from_luma: bool = false,
    shift: u5 = 0,
    lag: usize = 0,
    near: [3][25]i32 = @splat(@splat(0)),
    near_shift: u5 = 6,
    scale_shift: u5 = 0,
    mult: [3]i32 = @splat(0),
    luma_mult: [3]i32 = @splat(0),
    offset: [3]i32 = @splat(0),
    overlap: bool = false,
    clip: bool = false,
};

pub const Restore = enum(u8) { none, wiener, guided, any };

const still_moves: [8]Warp = @splat(.{});
const plain_refs: [8]i32 = .{ 1, 0, 0, 0, -1, 0, -1, -1 };

/// Lo que dice cada imagen de sí misma. Se guarda con ella, porque las siguientes lo miran.
pub const Head = struct {
    /// Cuál de las guardadas hay que enseñar, si no viene ninguna nueva.
    again: ?usize = null,
    kind: enum(u2) { key, inter, intra, jump } = .key,
    show: bool = true,
    showable: bool = false,
    careful: bool = true,
    fixed: bool = false,
    screen: bool = false,
    whole: bool = false,
    id: u32 = 0,
    order: u32 = 0,
    /// 7 es ninguna.
    first: u32 = 7,
    fresh: u32 = 0xFF,
    copies: bool = false,
    refs: [7]usize = @splat(0),
    orders: [8]u32 = @splat(0),
    behind: [8]bool = @splat(false),
    /// `width` es lo que se guarda y `wide` lo que se ve cuando se ensancha.
    width: u32 = 0,
    wide: u32 = 0,
    height: u32 = 0,
    shown: [2]u32 = .{ 0, 0 },
    stretch: u32 = 8,
    cols: u32 = 0,
    rows: u32 = 0,
    fine: bool = false,
    /// 4 es que lo dice cada bloque.
    filter: u8 = 0,
    switchable: bool = false,
    ref_moves: bool = false,
    freeze: bool = true,
    /// En cuadros de 4.
    col_from: [65]u32 = undefined,
    row_from: [65]u32 = undefined,
    tile_cols: usize = 1,
    tile_rows: usize = 1,
    tile_bits: usize = 0,
    keeper: usize = 0,
    size_bytes: usize = 1,
    q: i32 = 0,
    dc: [3]i32 = @splat(0),
    ac: [3]i32 = @splat(0),
    matrices: bool = false,
    weight: [3]u8 = @splat(15),
    parts: bool = false,
    parts_map: bool = false,
    parts_time: bool = false,
    has: [8][8]bool = @splat(@splat(false)),
    value: [8][8]i32 = @splat(@splat(0)),
    parts_first: bool = false,
    parts_last: u32 = 0,
    delta_q: bool = false,
    delta_q_by: u5 = 0,
    delta_soft: bool = false,
    delta_soft_by: u5 = 0,
    delta_soft_many: bool = false,
    lossless: [8]bool = @splat(false),
    exact: bool = false,
    soft: [4]i32 = @splat(0),
    sharp: u32 = 0,
    soft_varies: bool = true,
    soft_refs: [8]i32 = plain_refs,
    soft_modes: [2]i32 = @splat(0),
    damping: i32 = 3,
    cdef_bits: usize = 0,
    /// Fuerte y suave, para la luz y para el color.
    cdef: [8][4]u8 = @splat(@splat(0)),
    cdef_on: bool = false,
    restore: [3]Restore = @splat(.none),
    restores: bool = false,
    /// Lo que mide cada trozo que se restaura, en potencias de dos.
    unit: [3]u5 = @splat(6),
    tx_select: bool = false,
    pairs: bool = false,
    skip_refs: ?[2]u8 = null,
    warps: bool = false,
    few_tx: bool = false,
    moves: [8]Warp = @splat(.{}),
    grain: Grain = .{},

    pub fn alone(h: *const Head) bool {
        return h.kind == .key or h.kind == .intra;
    }

    pub fn quality(h: *const Head, part: usize, base: i32) i32 {
        if (h.parts and h.has[part][0]) return std.math.clamp(base + h.value[part][0], 0, 255);
        return base;
    }
};

pub const Refs = [8]?*const Head;

fn uvlc(b: *Bits) u32 {
    var zeros: usize = 0;
    while (zeros < 32 and !b.flag()) zeros += 1;
    if (zeros >= 32) return 0;
    return b.get(zeros) + (@as(u32, 1) << @intCast(zeros)) - 1;
}

/// Con signo, en complemento a dos.
fn signed(b: *Bits, n: u5) i32 {
    const v: i32 = @intCast(b.get(n));
    return if (v >> (n - 1) != 0) v - (@as(i32, 1) << n) else v;
}

/// Un número menor que `n`, con los bits justos.
fn below(b: *Bits, n: u32) u32 {
    const w: u5 = @intCast(32 - @clz(n));
    const m = (@as(u32, 1) << w) - n;
    const v = b.get(w - 1);
    return if (v < m) v else (v << 1) - m + b.get(1);
}

fn log2(size: u32, target: u32) u32 {
    var k: u5 = 0;
    while (size << k < target) k += 1;
    return k;
}

const Reader = struct {
    b: *Bits,
    s: *const Sequence,
    h: *Head,
    refs: *const Refs,

    fn ref(r: *const Reader, i: usize) Failure!*const Head {
        return r.refs[i] orelse error.Damaged;
    }

    fn size(r: *Reader, own: bool) void {
        const h = r.h;
        if (own) {
            h.wide = r.b.get(r.s.wide_bits) + 1;
            h.height = r.b.get(r.s.tall_bits) + 1;
        } else {
            h.wide = r.s.wide;
            h.height = r.s.tall;
        }
        r.superres();
        h.shown = .{ h.wide, h.height };
        if (r.b.flag()) {
            h.shown[0] = r.b.get(16) + 1;
            h.shown[1] = r.b.get(16) + 1;
        }
    }

    fn superres(r: *Reader) void {
        const h = r.h;
        h.stretch = if (r.s.superres and r.b.flag()) r.b.get(3) + 9 else 8;
        h.width = (h.wide * 8 + h.stretch / 2) / h.stretch;
        h.cols = 2 * ((h.width + 7) >> 3);
        h.rows = 2 * ((h.height + 7) >> 3);
    }

    fn sizeLike(r: *Reader) Failure!void {
        const h = r.h;
        for (h.refs) |i| {
            if (r.b.flag()) {
                const o = try r.ref(i);
                h.wide = o.wide;
                h.height = o.height;
                r.superres();
                h.shown = o.shown;
                return;
            }
        }
        r.size(true);
    }

    /// Solo se dicen dos y las demás salen de lo cerca que están.
    fn guessRefs(r: *Reader, last: usize, gold: usize) Failure!void {
        const h = r.h;
        var out: [7]?usize = @splat(null);
        var used: [8]bool = @splat(false);
        var hints: [8]i32 = undefined;
        for (&hints, 0..) |*v, i| v.* = r.s.distance((try r.ref(i)).order, h.order);
        out[0] = last;
        out[3] = gold;
        used[last] = true;
        used[gold] = true;
        const Look = struct {
            fn best(at: *const [8]i32, taken: *[8]bool, ahead: bool, latest: bool) ?usize {
                var found: ?usize = null;
                for (at, 0..) |v, i| {
                    if (taken[i] or (v >= 0) != ahead) continue;
                    if (found == null or (if (latest) v >= at[found.?] else v < at[found.?])) found = i;
                }
                if (found) |i| taken[i] = true;
                return found;
            }
        };
        out[6] = Look.best(&hints, &used, true, true);
        out[4] = Look.best(&hints, &used, true, false);
        out[5] = Look.best(&hints, &used, true, false);
        for ([_]usize{ 1, 2, 4, 5, 6 }) |i| {
            if (out[i] == null) out[i] = Look.best(&hints, &used, false, true);
        }
        var oldest: usize = 0;
        for (hints, 0..) |v, i| if (v < hints[oldest]) {
            oldest = i;
        };
        for (&h.refs, out) |*to, v| to.* = v orelse oldest;
    }

    fn tiles(r: *Reader) Failure!void {
        const b = r.b;
        const h = r.h;
        const shift: u5 = if (r.s.large) 5 else 4;
        const one = (@as(u32, 1) << shift) - 1;
        const cols = (h.cols + one) >> shift;
        const rows = (h.rows + one) >> shift;
        const widest = @as(u32, 4096) >> (shift + 2);
        var area = @as(u32, 4096 * 2304) >> (2 * (shift + 2));
        const least_cols = log2(widest, cols);
        const least = @max(least_cols, log2(area, rows * cols));
        var cl: u32 = undefined;
        var rl: u32 = undefined;
        if (b.flag()) {
            cl = least_cols;
            const most_cols = log2(1, @min(cols, 64));
            while (cl < most_cols and b.flag()) cl += 1;
            const w = (cols + (@as(u32, 1) << @intCast(cl)) - 1) >> @intCast(cl);
            h.tile_cols = share(&h.col_from, cols, w, shift, h.cols);
            rl = least -| cl;
            const most_rows = log2(1, @min(rows, 64));
            while (rl < most_rows and b.flag()) rl += 1;
            const t = (rows + (@as(u32, 1) << @intCast(rl)) - 1) >> @intCast(rl);
            h.tile_rows = share(&h.row_from, rows, t, shift, h.rows);
        } else {
            var fat: u32 = 0;
            var at: u32 = 0;
            var n: usize = 0;
            while (at < cols) : (n += 1) {
                if (n == 64) return error.Damaged;
                h.col_from[n] = at << shift;
                const w = below(b, @min(cols - at, widest)) + 1;
                fat = @max(fat, w);
                at += w;
            }
            h.col_from[n] = h.cols;
            h.tile_cols = n;
            cl = log2(1, @intCast(n));
            area = rows * cols;
            if (least > 0) area >>= @intCast(least + 1);
            const tallest = @max(area / fat, 1);
            at = 0;
            n = 0;
            while (at < rows) : (n += 1) {
                if (n == 64) return error.Damaged;
                h.row_from[n] = at << shift;
                at += below(b, @min(rows - at, tallest)) + 1;
            }
            h.row_from[n] = h.rows;
            h.tile_rows = n;
            rl = log2(1, @intCast(n));
        }
        h.tile_bits = cl + rl;
        if (h.tile_bits > 0) {
            h.keeper = b.get(h.tile_bits);
            h.size_bytes = b.get(2) + 1;
            if (h.keeper >= h.tile_cols * h.tile_rows) return error.Damaged;
        }
    }

    fn share(from: *[65]u32, all: u32, by: u32, shift: u5, end: u32) usize {
        var n: usize = 0;
        var at: u32 = 0;
        while (at < all and n < 64) : (at += by) {
            from[n] = at << shift;
            n += 1;
        }
        from[n] = end;
        return n;
    }

    fn deltaQ(r: *Reader) i32 {
        return if (r.b.flag()) signed(r.b, 7) else 0;
    }

    fn quants(r: *Reader) void {
        const b = r.b;
        const h = r.h;
        h.q = @intCast(b.get(8));
        h.dc[0] = r.deltaQ();
        if (!r.s.gray) {
            const apart = r.s.split_uv and b.flag();
            h.dc[1] = r.deltaQ();
            h.ac[1] = r.deltaQ();
            h.dc[2] = if (apart) r.deltaQ() else h.dc[1];
            h.ac[2] = if (apart) r.deltaQ() else h.ac[1];
        }
        h.matrices = b.flag();
        if (h.matrices) {
            h.weight[0] = @intCast(b.get(4));
            h.weight[1] = @intCast(b.get(4));
            h.weight[2] = if (r.s.split_uv) @intCast(b.get(4)) else h.weight[1];
        }
    }

    fn segments(r: *Reader) void {
        const b = r.b;
        const h = r.h;
        h.parts = b.flag();
        if (h.parts) {
            var renew = true;
            h.parts_map = true;
            if (h.first != 7) {
                h.parts_map = b.flag();
                if (h.parts_map) h.parts_time = b.flag();
                renew = b.flag();
            }
            if (renew) for (&h.has, &h.value) |*has, *value| {
                for (has, value, 0..) |*on, *v, j| {
                    on.* = b.flag();
                    v.* = 0;
                    if (!on.*) continue;
                    const n: u5 = @intCast(codes.segmentation_feature_bits[j]);
                    const most: i32 = codes.segmentation_feature_max[j];
                    v.* = if (codes.segmentation_feature_signed[j] == 1)
                        std.math.clamp(signed(b, 1 + n), -most, most)
                    else
                        @min(@as(i32, @intCast(b.get(n))), most);
                }
            };
        } else {
            h.has = @splat(@splat(false));
            h.value = @splat(@splat(0));
        }
        for (h.has, 0..) |has, i| for (has, 0..) |on, j| {
            if (!on) continue;
            h.parts_last = @intCast(i);
            if (j >= 5) h.parts_first = true;
        };
    }

    fn softness(r: *Reader) void {
        const b = r.b;
        const h = r.h;
        if (h.exact or h.copies) {
            h.soft_refs = plain_refs;
            h.soft_modes = @splat(0);
            return;
        }
        h.soft[0] = @intCast(b.get(6));
        h.soft[1] = @intCast(b.get(6));
        if (!r.s.gray and (h.soft[0] != 0 or h.soft[1] != 0)) {
            h.soft[2] = @intCast(b.get(6));
            h.soft[3] = @intCast(b.get(6));
        }
        h.sharp = b.get(3);
        h.soft_varies = b.flag();
        if (h.soft_varies and b.flag()) {
            for (&h.soft_refs) |*v| if (b.flag()) {
                v.* = signed(b, 7);
            };
            for (&h.soft_modes) |*v| if (b.flag()) {
                v.* = signed(b, 7);
            };
        }
    }

    fn cdef(r: *Reader) void {
        const b = r.b;
        const h = r.h;
        if (h.exact or h.copies or !r.s.cdef) return;
        h.damping = @intCast(b.get(2) + 3);
        h.cdef_bits = b.get(2);
        for (h.cdef[0 .. @as(usize, 1) << @intCast(h.cdef_bits)]) |*v| {
            for (0..if (r.s.gray) @as(usize, 1) else 2) |k| {
                v[k * 2] = @intCast(b.get(4));
                v[k * 2 + 1] = @intCast(b.get(2));
                if (v[k * 2 + 1] == 3) v[k * 2 + 1] = 4;
            }
            for (v) |x| if (x != 0) {
                h.cdef_on = true;
            };
        }
    }

    fn restoring(r: *Reader) void {
        const b = r.b;
        const h = r.h;
        if ((h.exact and h.width == h.wide) or h.copies or !r.s.restore) return;
        for (h.restore[0..if (r.s.gray) 1 else 3]) |*v| {
            v.* = ([4]Restore{ .none, .any, .wiener, .guided })[b.get(2)];
            if (v.* != .none) h.restores = true;
        }
        if (!h.restores) return;
        var shift = b.get(1);
        if (r.s.large) shift += 1 else if (shift == 1) shift += b.get(1);
        const small = r.s.half_x and r.s.half_y and (h.restore[1] != .none or h.restore[2] != .none) and b.flag();
        h.unit[0] = @intCast(6 + shift);
        h.unit[1] = h.unit[0] - @intFromBool(small);
        h.unit[2] = h.unit[1];
    }

    /// Cuáles son las dos por defecto: la de antes y la de después más cercanas.
    fn skipping(r: *Reader) Failure!void {
        const h = r.h;
        if (h.alone() or !h.pairs or !r.s.ordered) return;
        var fore: ?usize = null;
        var back: ?usize = null;
        for (1..8) |i| {
            const d = r.s.distance(h.orders[i], h.order);
            if (d < 0) {
                if (fore == null or r.s.distance(h.orders[i], h.orders[fore.?]) > 0) fore = i;
            } else if (d > 0) {
                if (back == null or r.s.distance(h.orders[i], h.orders[back.?]) < 0) back = i;
            }
        }
        const f = fore orelse return;
        if (back == null) for (1..8) |i| {
            if (r.s.distance(h.orders[i], h.orders[f]) < 0) {
                if (back == null or r.s.distance(h.orders[i], h.orders[back.?]) > 0) back = i;
            }
        };
        const g = back orelse return;
        if (r.b.flag()) h.skip_refs = .{ @intCast(@min(f, g)), @intCast(@max(f, g)) };
    }

    fn global(r: *Reader, before: *const [8]Warp) void {
        const h = r.h;
        if (h.alone()) return;
        for (h.moves[1..], before[1..]) |*w, *old| {
            if (!r.b.flag()) continue;
            w.kind = if (r.b.flag()) 2 else if (r.b.flag()) 1 else 3;
            if (w.kind >= 2) {
                r.param(w, old, 2);
                r.param(w, old, 3);
                if (w.kind == 3) {
                    r.param(w, old, 4);
                    r.param(w, old, 5);
                } else {
                    w.m[4] = -w.m[3];
                    w.m[5] = w.m[2];
                }
            }
            r.param(w, old, 0);
            r.param(w, old, 1);
        }
    }

    fn param(r: *Reader, w: *Warp, old: *const Warp, i: usize) void {
        var most: u5 = 12;
        var fine: u5 = 15;
        if (i < 2) {
            fine = 6;
            if (w.kind == 1) {
                most = if (r.h.fine) 9 else 8;
                fine = if (r.h.fine) 3 else 2;
            }
        }
        const by: u5 = 16 - fine;
        const unit = i == 2 or i == 5;
        const mx = @as(i32, 1) << most;
        const near = (old.m[i] >> by) - (if (unit) @as(i32, 1) << fine else 0);
        // Lejos de lo que cabe no llega ningún vídeo bien hecho.
        const all = 2 * mx + 1;
        const at = std.math.clamp(near + mx, 0, all - 1);
        const v: i32 = @intCast(r.subexp(@intCast(all)));
        const x = if (at << 1 <= all) recenter(at, v) else all - 1 - recenter(all - 1 - at, v);
        w.m[i] = ((x - mx) << by) + (if (unit) @as(i32, 1 << 16) else 0);
    }

    fn subexp(r: *Reader, all: u32) u32 {
        var i: u5 = 0;
        var mk: u32 = 0;
        while (true) {
            const n: u5 = if (i > 0) 3 + i - 1 else 3;
            const a = @as(u32, 1) << n;
            if (all <= mk + 3 * a) return below(r.b, all - mk) + mk;
            if (!r.b.flag()) return r.b.get(n) + mk;
            i += 1;
            mk += a;
        }
    }

    fn graining(r: *Reader) Failure!void {
        const b = r.b;
        const h = r.h;
        const g = &h.grain;
        if (!r.s.grain or (!h.show and !h.showable)) return;
        if (!b.flag()) return;
        const seed = b.get(16);
        if (h.kind == .inter and !b.flag()) {
            g.* = (try r.ref(b.get(3))).grain;
            g.seed = seed;
            return;
        }
        g.* = .{ .on = true, .seed = seed };
        g.many[0] = b.get(4);
        if (g.many[0] > 14) return error.Damaged;
        for (g.points[0][0..g.many[0]]) |*p| p.* = .{ @intCast(b.get(8)), @intCast(b.get(8)) };
        g.from_luma = !r.s.gray and b.flag();
        if (!(r.s.gray or g.from_luma or (r.s.half_x and r.s.half_y and g.many[0] == 0))) {
            for (1..3) |k| {
                g.many[k] = b.get(4);
                if (g.many[k] > 10) return error.Damaged;
                for (g.points[k][0..g.many[k]]) |*p| p.* = .{ @intCast(b.get(8)), @intCast(b.get(8)) };
            }
        }
        g.shift = @intCast(b.get(2) + 8);
        g.lag = b.get(2);
        const n = 2 * g.lag * (g.lag + 1);
        for (0..3) |k| {
            const on = g.many[k] > 0 or (k > 0 and g.from_luma);
            const m = if (k == 0) n else n + @intFromBool(g.many[0] > 0);
            if (on) for (g.near[k][0..m]) |*v| {
                v.* = @as(i32, @intCast(b.get(8))) - 128;
            };
        }
        g.near_shift = @intCast(b.get(2) + 6);
        g.scale_shift = @intCast(b.get(2));
        for (1..3) |k| if (g.many[k] > 0) {
            g.mult[k] = @intCast(b.get(8));
            g.luma_mult[k] = @intCast(b.get(8));
            g.offset[k] = @intCast(b.get(9));
        };
        g.overlap = b.flag();
        g.clip = b.flag();
    }
};

/// Lee la cabecera de una imagen. `refs` son las cabeceras de las ocho guardadas.
pub fn read(b: *Bits, s: *const Sequence, refs: *const Refs, layer: [2]u32) Failure!Head {
    var h: Head = .{};
    var r: Reader = .{ .b = b, .s = s, .h = &h, .refs = refs };
    if (!s.reduced) {
        if (b.flag()) {
            h.again = b.get(3);
            if (s.timed) b.at += s.clock_bits;
            b.at += s.id_bits;
            return h;
        }
        h.kind = @enumFromInt(b.get(2));
        h.show = b.flag();
        if (h.show and s.timed) b.at += s.clock_bits;
        h.showable = if (h.show) h.kind != .key else b.flag();
        h.careful = h.kind == .jump or (h.kind == .key and h.show) or b.flag();
    }
    h.fixed = b.flag();
    h.screen = if (s.screen == 2) b.flag() else s.screen == 1;
    if (h.screen) h.whole = if (s.whole == 2) b.flag() else s.whole == 1;
    if (h.alone()) h.whole = true;
    if (s.id_bits > 0) h.id = b.get(s.id_bits);
    const own_size = h.kind == .jump or (!s.reduced and b.flag());
    h.order = b.get(s.order_bits);
    if (!h.alone() and !h.careful) h.first = b.get(3);
    if (s.remove_bits > 0 and b.flag()) {
        for (0..s.points) |i| {
            if (!s.modelled[i]) continue;
            const l = s.layers[i];
            if (l == 0 or (l >> @intCast(layer[0]) & 1 == 1 and l >> @intCast(layer[1] + 8) & 1 == 1)) b.at += s.remove_bits;
        }
    }
    if (h.kind != .jump and !(h.kind == .key and h.show)) h.fresh = b.get(8);
    if ((!h.alone() or h.fresh != 0xFF) and h.careful and s.ordered) b.at += 8 * @as(usize, s.order_bits);
    if (h.alone()) {
        r.size(own_size);
        if (h.screen and h.wide == h.width) h.copies = b.flag();
    } else {
        const brief = s.ordered and b.flag();
        if (brief) {
            const last = b.get(3);
            try r.guessRefs(last, b.get(3));
        }
        for (&h.refs) |*i| {
            if (!brief) i.* = b.get(3);
            if (s.id_bits > 0) b.at += s.id_step_bits;
            _ = try r.ref(i.*);
        }
        if (own_size and !h.careful) try r.sizeLike() else r.size(own_size);
        if (!h.whole) h.fine = b.flag();
        h.filter = if (b.flag()) 4 else @intCast(b.get(2));
        h.switchable = b.flag();
        h.ref_moves = !h.careful and s.ref_moves and b.flag();
        for (h.refs, h.orders[1..], h.behind[1..]) |i, *order, *behind| {
            order.* = (try r.ref(i)).order;
            behind.* = s.distance(order.*, h.order) > 0;
        }
    }
    h.freeze = s.reduced or h.fixed or b.flag();
    var before: *const [8]Warp = &still_moves;
    if (h.first != 7) {
        const o = try r.ref(h.refs[h.first]);
        before = &o.moves;
        h.soft_refs = o.soft_refs;
        h.soft_modes = o.soft_modes;
        h.has = o.has;
        h.value = o.value;
    }
    try r.tiles();
    r.quants();
    r.segments();
    h.delta_q = h.q > 0 and b.flag();
    if (h.delta_q) {
        h.delta_q_by = @intCast(b.get(2));
        h.delta_soft = !h.copies and b.flag();
        if (h.delta_soft) {
            h.delta_soft_by = @intCast(b.get(2));
            h.delta_soft_many = b.flag();
        }
    }
    h.exact = true;
    for (&h.lossless, 0..) |*v, i| {
        v.* = h.quality(i, h.q) == 0;
        for (h.dc, h.ac) |dc, ac| if (dc != 0 or ac != 0) {
            v.* = false;
        };
        if (!v.*) h.exact = false;
    }
    r.softness();
    r.cdef();
    r.restoring();
    if (!h.exact) h.tx_select = b.flag();
    h.pairs = !h.alone() and b.flag();
    try r.skipping();
    h.warps = !h.alone() and !h.careful and s.warped and b.flag();
    h.few_tx = b.flag();
    r.global(before);
    try r.graining();
    if (b.at > b.data.len * 8) return error.Damaged;
    return h;
}
