//! Lo que dice AV1 de cada bloque: cómo se parte, de dónde se copia y qué le falta.
//!
//! Aquí solo se lee; pintar se hace aparte, porque leer va seguido y pintar se reparte.

const std = @import("std");
const codes = @import("codes1.zig");
const heads = @import("heads1.zig");
const warps = @import("warps1.zig");
const Coder = @import("coder1.zig").Coder;
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;
const Failure = heads.Failure;

/// Fila y columna, en octavos de punto.
pub const Move = [2]i16;
pub const none: u32 = std.math.maxInt(u32);

pub const Mode = struct {
    pub const dc = 0;
    pub const v = 1;
    pub const h = 2;
    pub const d67 = 8;
    pub const smooth = 9;
    pub const paeth = 12;
    pub const cfl = 13;
    pub const nearest = 14;
    pub const near = 15;
    pub const global = 16;
    pub const new = 17;
    pub const nearest_nearest = 18;
    pub const near_near = 19;
    pub const nearest_new = 20;
    pub const new_nearest = 21;
    pub const near_new = 22;
    pub const new_near = 23;
    pub const global_global = 24;
    pub const new_new = 25;
};

pub const Motion = enum(u8) { simple, overlap, warp };
pub const Blend = enum(u8) { wedge, difference, average, intra, distance };

pub const Block = struct {
    size: u8 = 0,
    mode: u8 = 0,
    uv: u8 = 0,
    tx: u8 = 0,
    /// 0 es de la propia imagen y -1 que no hay.
    refs: [2]i8 = .{ 0, -1 },
    moves: [2]Move = @splat(.{ 0, 0 }),
    inter: bool = false,
    /// Copia de otra parte de la misma imagen.
    copy: bool = false,
    skip: bool = false,
    skip_mode: bool = false,
    lossless: bool = false,
    chroma: bool = false,
    /// Hay algo encima y a la izquierda, para la luz y para el color.
    up: [2]bool = @splat(false),
    left: [2]bool = @splat(false),
    part: u8 = 0,
    /// Para lo alto y para lo ancho.
    filters: [2]u8 = @splat(0),
    group: u8 = 0,
    joint: u8 = 1,
    motion: Motion = .simple,
    blend: Blend = .average,
    ii_mode: u8 = 0,
    wedge: u8 = 0,
    /// La cuña o la diferencia, del revés.
    turned: bool = false,
    angle: [2]i8 = @splat(0),
    /// 255 es que no.
    recursive: u8 = 255,
    cfl: [2]i8 = @splat(0),
    colors: [2]u8 = @splat(0),
    soft: [4]i8 = @splat(0),
    /// En qué puesto de la tira están sus colores o su deformación.
    extra: u32 = 0,

    pub fn mixed(b: *const Block) bool {
        return b.inter and !b.copy and b.refs[1] == 0;
    }
    pub fn pair(b: *const Block) bool {
        return b.refs[1] > 0;
    }
};

const Palette = struct {
    colors: [3][8]u16,
    /// Dónde empieza en la tira qué color toca en cada punto.
    maps: [2]u32,
};

/// Lo leído de una fila de cuadros grandes de un trozo.
pub const Strip = struct {
    blocks: List(u32) = .empty,
    /// Cuántos bloques hay hasta el final de cada cuadro.
    ends: List(u32) = .empty,
    /// Para cada pieza, cuántos valores y de qué tipo; y luego sitio y valor de cada uno.
    words: List(u32) = .empty,
    palettes: List(Palette) = .empty,
    maps: List(u8) = .empty,
    shapes: List(heads.Warp) = .empty,

    pub fn deinit(s: *Strip, a: Allocator) void {
        s.blocks.deinit(a);
        s.ends.deinit(a);
        s.words.deinit(a);
        s.palettes.deinit(a);
        s.maps.deinit(a);
        s.shapes.deinit(a);
    }
    pub fn clear(s: *Strip) void {
        s.blocks.clearRetainingCapacity();
        s.ends.clearRetainingCapacity();
        s.words.clearRetainingCapacity();
        s.palettes.clearRetainingCapacity();
        s.maps.clearRetainingCapacity();
        s.shapes.clearRetainingCapacity();
    }
};

/// Cómo se restaura un trozo.
pub const Unit = struct {
    kind: heads.Restore = .none,
    taps: [2][3]i8 = @splat(@splat(0)),
    set: u8 = 0,
    x: [2]i8 = @splat(0),
};

/// Por dónde pasó algo de una imagen anterior, y en cuántas imágenes. Cero es que no se sabe.
pub const Trace = struct {
    move: Move = .{ 0, 0 },
    span: u8 = 0,
};

/// Lo que comparten todos los trozos de una imagen.
pub const Frame = struct {
    s: heads.Sequence = .{},
    h: heads.Head = .{},
    cols: usize = 0,
    rows: usize = 0,
    /// Uno por cuadro de 4, aunque solo se usan los de las esquinas.
    blocks: []Block = &.{},
    who: []u32 = &.{},
    tx: []u8 = &.{},
    cdef: []i8 = &.{},
    cdef_cols: usize = 0,
    units: [3][]Unit = @splat(&.{}),
    unit_cols: [3]usize = @splat(0),
    unit_rows: [3]usize = @splat(0),
    parts: []u8 = &.{},
    parts_before: ?[]const u8 = null,
    field: []Trace = &.{},
    /// Las que no miden lo mismo que esta.
    scaled: [8]bool = @splat(false),

    pub fn at(f: *const Frame, row: usize, col: usize) *Block {
        return &f.blocks[f.who[row * f.cols + col]];
    }
    pub fn planes(f: *const Frame) usize {
        return if (f.s.gray) 1 else 3;
    }
};

// ------------------------------------------------------------- medidas

/// Lo ancho y lo alto de cada tamaño de bloque, en potencias de dos de 4 puntos.
pub const wide_log = [22]u3{ 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 0, 2, 1, 3, 2, 4 };
pub const tall_log = [22]u3{ 0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4, 5, 4, 5, 2, 0, 3, 1, 4, 2 };
pub const tx_wide = [19]u3{ 0, 1, 2, 3, 4, 0, 1, 1, 2, 2, 3, 3, 4, 0, 2, 1, 3, 2, 4 };
pub const tx_tall = [19]u3{ 0, 1, 2, 3, 4, 1, 0, 2, 1, 3, 2, 4, 3, 2, 0, 3, 1, 4, 2 };
const tx_of: [5][5]u8 = blk: {
    var out: [5][5]u8 = @splat(@splat(0));
    for (tx_wide, tx_tall, 0..) |w, h, i| out[w][h] = i;
    break :blk out;
};

pub fn wide(size: u8) usize {
    return @as(usize, 1) << wide_log[size];
}
pub fn tall(size: u8) usize {
    return @as(usize, 1) << tall_log[size];
}
pub fn chromaSize(size: u8) u8 {
    return codes.subsampled_size[size][1][1];
}
pub fn chromaTx(b: *const Block) u8 {
    if (b.lossless) return 0;
    const t = codes.max_tx_size_rect[chromaSize(b.size)];
    return tx_of[@min(tx_wide[t], 3)][@min(tx_tall[t], 3)];
}

/// Recorre las piezas de un bloque en el orden en que van: `to.piece(b, plano, fila, columna,
/// tamaño)`, con fila y columna en cuadros de 4 del plano.
pub fn walk(f: *const Frame, b: *Block, row: usize, col: usize, to: anytype) !void {
    const w = wide(b.size);
    const h = tall(b.size);
    const big = w > 16 or h > 16;
    const planes: usize = if (b.chroma) 3 else 1;
    var y: usize = 0;
    while (y < h) : (y += 16) {
        var x: usize = 0;
        while (x < w) : (x += 16) {
            for (0..planes) |plane| {
                const s: u1 = @intFromBool(plane > 0);
                const size: u8 = if (big) 12 else b.size;
                const own = if (plane > 0) chromaSize(size) else size;
                const r = (row >> s) + (y >> s);
                const c = (col >> s) + (x >> s);
                const rows = f.rows >> s;
                const cols = f.cols >> s;
                if (r >= rows or c >= cols) continue;
                if (b.inter and !b.lossless and plane == 0) {
                    try tree(f, b, r, c, wide_log[own], tall_log[own], to);
                    continue;
                }
                const t = if (plane > 0) chromaTx(b) else b.tx;
                const step_x = @as(usize, 1) << tx_wide[t];
                const step_y = @as(usize, 1) << tx_tall[t];
                var j: usize = 0;
                while (j < tall(own) and r + j < rows) : (j += step_y) {
                    var i: usize = 0;
                    while (i < wide(own) and c + i < cols) : (i += step_x) try to.piece(b, plane, r + j, c + i, t);
                }
            }
        }
    }
}

fn tree(f: *const Frame, b: *Block, r: usize, c: usize, w: u3, h: u3, to: anytype) !void {
    if (r >= f.rows or c >= f.cols) return;
    const t = f.tx[r * f.cols + c];
    if (w <= tx_wide[t] and h <= tx_tall[t]) return to.piece(b, 0, r, c, tx_of[w][h]);
    const half_w = if (w >= h) w - 1 else w;
    const half_h = if (h >= w) h - 1 else h;
    const dx = @as(usize, 1) << half_w;
    const dy = @as(usize, 1) << half_h;
    try tree(f, b, r, c, half_w, half_h, to);
    if (w >= h) try tree(f, b, r, c + dx, half_w, half_h, to);
    if (h >= w) try tree(f, b, r + dy, c, half_w, half_h, to);
    if (w == h) try tree(f, b, r + dy, c + dx, half_w, half_h, to);
}

// ------------------------------------------------------- orden de los valores

/// En qué orden van los valores de una pieza: en diagonal, por filas o por columnas.
const scans = blk: {
    @setEvalBranchQuota(400000);
    var out: [6][6][]const u16 = undefined;
    for (2..6) |w| for (2..6) |h| {
        const step = if (w > h) w - h else h - w;
        out[w][h] = if (step > 2) &.{} else &diagonal(1 << w, 1 << h);
    };
    break :blk out;
};

fn diagonal(comptime w: usize, comptime h: usize) [w * h]u16 {
    var out: [w * h]u16 = undefined;
    var n: usize = 0;
    for (0..w + h - 1) |d| {
        // Las cuadradas van y vienen; las demás siempre hacia el lado corto.
        const down = if (w == h) d % 2 == 1 else h > w;
        const first: usize = if (d >= w) d - w + 1 else 0;
        const last: usize = @min(d, h - 1);
        for (first..last + 1) |k| {
            const r = if (down) k else first + last - k;
            out[n] = r * w + d - r;
            n += 1;
        }
    }
    return out;
}

const matrices = @embedFile("matrix1.bin");
/// Cuánto se corrige el paso de un valor según su sitio.
fn weight(level: u8, plane: usize, t: u8, pos: usize) u32 {
    const from = matrices[(@as(usize, level) * 2 + @intFromBool(plane > 0)) * 1520 ..][0..1520];
    const w: usize = @min(tx_wide[t], 3);
    const h: usize = @min(tx_tall[t], 3);
    const c = pos & ((@as(usize, 4) << @intCast(w)) - 1);
    const r = pos >> @intCast(w + 2);
    if (w == h) {
        // Todas las cuadradas salen de la grande.
        const step: u2 = @intCast(3 - w);
        const skip: usize = ([4]usize{ 3, 1, 0, 0 })[w];
        const a = (r << step) + skip;
        const b = (c << step) + skip;
        const hi = @max(a, b);
        return from[hi * (hi + 1) / 2 + @min(a, b)];
    }
    // De las alargadas solo se guardan las altas; las anchas son iguales tumbadas.
    const thin = @min(w, h);
    const base: usize = if (@max(w, h) - thin == 1) ([3]usize{ 528, 560, 688 })[thin] else ([2]usize{ 1200, 1264 })[thin];
    const long = if (w > h) c else r;
    const short = if (w > h) r else c;
    return from[base + long * (@as(usize, 4) << @intCast(thin)) + short];
}

// ------------------------------------------------------------- un trozo

/// Lo que hace falta para leer uno de los trozos en que se parte la imagen.
pub const Tile = struct {
    a: Allocator,
    f: *Frame = undefined,
    c: Coder = .{},
    modes: codes.Modes = .{},
    levels: codes.Levels = codes.levels[0],
    row_from: usize = 0,
    row_to: usize = 0,
    col_from: usize = 0,
    col_to: usize = 0,

    above_level: [3][]u8 = @splat(&.{}),
    above_sign: [3][]u8 = @splat(&.{}),
    above_guess: []u8 = &.{},
    room: []u8 = &.{},
    left_level: [3][64]u8 = undefined,
    left_sign: [3][64]u8 = undefined,
    left_guess: [64]u8 = undefined,
    types: [32][32]u8 = undefined,

    q: i32 = 0,
    soft: [4]i32 = @splat(0),
    deltas: bool = false,
    taps: [3][2][3]i32 = undefined,
    guided: [3][2]i32 = undefined,

    strip: *Strip = undefined,
    b: *Block = undefined,
    row: usize = 0,
    col: usize = 0,
    up: bool = false,
    left: bool = false,
    above: *const Block = undefined,
    beside: *const Block = undefined,
    // Para no buscarlos en cada valor.
    dc: [3]u32 = undefined,
    ac: [3]u32 = undefined,

    // Los movimientos de alrededor.
    stack: [9][2]Move = undefined,
    heft: [9]u32 = undefined,
    many: usize = 0,
    global: [2]Move = undefined,
    found: bool = false,
    news: usize = 0,
    new_context: usize = 0,
    ref_context: usize = 0,
    zero_context: usize = 0,
    samples: [8][4]i32 = undefined,
    sample_count: usize = 0,
    scanned: usize = 0,

    pub fn deinit(t: *Tile) void {
        t.a.free(t.room);
        t.room = &.{};
    }

    pub fn start(t: *Tile, f: *Frame, data: []const u8, row: usize, col: usize, modes: *const codes.Modes, levels: *const codes.Levels) Allocator.Error!void {
        t.f = f;
        t.c = Coder.init(data, !f.h.fixed);
        t.modes = modes.*;
        t.levels = levels.*;
        t.row_from = f.h.row_from[row];
        t.row_to = f.h.row_from[row + 1];
        t.col_from = f.h.col_from[col];
        t.col_to = f.h.col_from[col + 1];
        const n = t.col_to - t.col_from + 64;
        if (t.room.len < n * 7) {
            t.a.free(t.room);
            t.room = &.{};
            t.room = try t.a.alloc(u8, n * 7);
        }
        @memset(t.room, 0);
        for (0..3) |i| {
            t.above_level[i] = t.room[i * n ..][0..n];
            t.above_sign[i] = t.room[(3 + i) * n ..][0..n];
        }
        t.above_guess = t.room[6 * n ..][0..n];
        t.q = f.h.q;
        t.soft = @splat(0);
        for (0..3) |i| {
            t.guided[i] = .{ -32, 31 };
            t.taps[i] = @splat(.{ 3, -7, 15 });
        }
    }

    fn inside(t: *const Tile, row: isize, col: isize) bool {
        return col >= t.col_from and col < t.col_to and row >= t.row_from and row < t.row_to;
    }

    /// Lee una fila de cuadros grandes.
    pub fn line(t: *Tile, row: usize, strip: *Strip) Failure!void {
        const f = t.f;
        const size: u8 = if (f.s.large) 15 else 12;
        const n = wide(size);
        strip.clear();
        t.strip = strip;
        for (&t.left_level) |*v| @memset(v, 0);
        for (&t.left_sign) |*v| @memset(v, 0);
        @memset(&t.left_guess, 0);
        var col = t.col_from;
        while (col < t.col_to) : (col += n) {
            t.deltas = f.h.delta_q;
            for (0..n >> 4) |j| for (0..n >> 4) |i| {
                f.cdef[((row >> 4) + j) * f.cdef_cols + (col >> 4) + i] = -1;
            };
            t.units(row, col, n);
            try t.partition(row, col, size);
            try strip.ends.append(t.a, @intCast(strip.blocks.items.len));
        }
    }

    // ------------------------------------------------- cómo se restaura

    fn units(t: *Tile, row: usize, col: usize, n: usize) void {
        const f = t.f;
        if (!f.h.restores) return;
        for (0..f.planes()) |plane| {
            if (f.h.restore[plane] == .none) continue;
            const s: u1 = @intFromBool(plane > 0);
            const unit = @as(usize, 1) << f.h.unit[plane];
            const tall_by = @as(usize, 4) >> s;
            var num = tall_by;
            var den = unit;
            if (f.h.stretch != 8) {
                num *= f.h.stretch;
                den *= 8;
            }
            const r1 = @min(f.unit_rows[plane], ((row + n) * tall_by + unit - 1) / unit);
            const c1 = @min(f.unit_cols[plane], ((col + n) * num + den - 1) / den);
            for ((row * tall_by + unit - 1) / unit..@max(r1, (row * tall_by + unit - 1) / unit)) |r| {
                const c0 = (col * num + den - 1) / den;
                for (c0..@max(c0, c1)) |c| t.unitOf(plane, &f.units[plane][r * f.unit_cols[plane] + c]);
            }
        }
    }

    fn unitOf(t: *Tile, plane: usize, u: *Unit) void {
        const c = &t.c;
        u.* = .{ .kind = switch (t.f.h.restore[plane]) {
            .wiener => if (c.flag(&t.modes.use_wiener)) .wiener else .none,
            .guided => if (c.flag(&t.modes.use_sgrproj)) .guided else .none,
            else => @enumFromInt(c.pick(&t.modes.restoration_type)),
        } };
        if (u.kind == .wiener) {
            for (&t.taps[plane], &u.taps) |*ref, *own| {
                for (@intFromBool(plane > 0)..3) |j| {
                    ref[j] = c.near(codes.wiener_taps_min[j], @as(i32, codes.wiener_taps_max[j]) + 1, @intCast(codes.wiener_taps_k[j]), ref[j]);
                    own[j] = @intCast(ref[j]);
                }
            }
        } else if (u.kind == .guided) {
            u.set = @intCast(c.number(4));
            const ref = &t.guided[plane];
            for (0..2) |i| {
                const low: i32 = codes.sgrproj_xqd_min[i];
                const high: i32 = codes.sgrproj_xqd_max[i];
                ref[i] = if (codes.sgr_params[u.set][i * 2] != 0)
                    c.near(low, high + 1, 4, ref[i])
                else if (i == 1) std.math.clamp(128 - ref[0], low, high) else 0;
                u.x[i] = @intCast(ref[i]);
            }
        }
    }

    // ------------------------------------------------------ cómo se parte

    fn partition(t: *Tile, row: usize, col: usize, size: u8) Failure!void {
        const f = t.f;
        if (row >= f.rows or col >= f.cols) return;
        const n = wide(size);
        const half = n >> 1;
        const has_rows = row + half < f.rows;
        const has_cols = col + half < f.cols;
        var how: u32 = 0;
        if (size >= 3) {
            const log = wide_log[size];
            var context: usize = 0;
            if (row > t.row_from and wide_log[f.at(row - 1, col).size] < log) context = 1;
            if (col > t.col_from and tall_log[f.at(row, col - 1).size] < log) context += 2;
            if (has_rows and has_cols) {
                how = switch (log) {
                    1 => t.c.pick(&t.modes.partition_w8[context]),
                    5 => t.c.pick(&t.modes.partition_w128[context]),
                    else => t.c.pick(&t.modes.partition_mid[log - 2][context]),
                };
            } else if (has_rows or has_cols) {
                // Solo cabe partirlo o no partirlo: se suma lo que queda a cada lado.
                const odds: []const u16 = switch (log) {
                    1 => &t.modes.partition_w8[context],
                    5 => &t.modes.partition_w128[context],
                    else => &t.modes.partition_mid[log - 2][context],
                };
                var sum: u32 = 0;
                const some: []const u8 = if (log == 1) (if (has_cols) &.{ 2, 3 } else &.{ 1, 3 }) else if (has_cols) &.{ 2, 3, 4, 6, 7, 9 } else &.{ 1, 3, 4, 5, 6, 8 };
                for (some[0 .. some.len - @intFromBool(log == 5)]) |i| sum += odds[i] - odds[i - 1];
                const cut = t.c.chance(32768 - sum);
                how = if (cut) 3 else if (has_cols) 1 else 2;
            } else how = 3;
        }
        const own = codes.partition_subsize[how][size];
        const small = codes.partition_subsize[3][size];
        if (own >= 22) return error.Damaged;
        const r2 = row + half;
        const c2 = col + half;
        switch (how) {
            0 => try t.block(row, col, own),
            1 => {
                try t.block(row, col, own);
                if (has_rows) try t.block(r2, col, own);
            },
            2 => {
                try t.block(row, col, own);
                if (has_cols) try t.block(row, c2, own);
            },
            3 => {
                if (size == 3) {
                    try t.block(row, col, own);
                    try t.block(row, c2, own);
                    try t.block(r2, col, own);
                    try t.block(r2, c2, own);
                    return;
                }
                try t.partition(row, col, own);
                try t.partition(row, c2, own);
                try t.partition(r2, col, own);
                try t.partition(r2, c2, own);
            },
            4 => {
                try t.block(row, col, small);
                try t.block(row, c2, small);
                try t.block(r2, col, own);
            },
            5 => {
                try t.block(row, col, own);
                try t.block(r2, col, small);
                try t.block(r2, c2, small);
            },
            6 => {
                try t.block(row, col, small);
                try t.block(r2, col, small);
                try t.block(row, c2, own);
            },
            7 => {
                try t.block(row, col, own);
                try t.block(row, c2, small);
                try t.block(r2, c2, small);
            },
            8 => for (0..4) |i| {
                const r = row + (half >> 1) * i;
                if (i < 3 or r < f.rows) try t.block(r, col, own);
            },
            else => for (0..4) |i| {
                const c = col + (half >> 1) * i;
                if (i < 3 or c < f.cols) try t.block(row, c, own);
            },
        }
    }

    // --------------------------------------------------------- un bloque

    fn block(t: *Tile, row: usize, col: usize, size: u8) Failure!void {
        const f = t.f;
        const h = &f.h;
        if (row >= f.rows or col >= f.cols) return error.Damaged;
        const w4 = wide(size);
        const h4 = tall(size);
        const index: u32 = @intCast(row * f.cols + col);
        const b = &f.blocks[index];
        b.* = .{ .size = size };
        t.b = b;
        t.row = row;
        t.col = col;
        b.chroma = !f.s.gray and (h4 > 1 or row & 1 == 1) and (w4 > 1 or col & 1 == 1);
        t.up = row > t.row_from;
        t.left = col > t.col_from;
        b.up[0] = t.up;
        b.left[0] = t.left;
        if (b.chroma) {
            b.up[1] = if (h4 == 1) row >= t.row_from + 2 else t.up;
            b.left[1] = if (w4 == 1) col >= t.col_from + 2 else t.left;
        }
        if (t.up) t.above = f.at(row - 1, col);
        if (t.left) t.beside = f.at(row, col - 1);
        if (h.alone()) try t.intraInfo() else try t.interInfo();
        if (b.colors[0] > 0 or b.colors[1] > 0) try t.colorMaps();
        t.txSizes();
        if (b.skip) {
            for (0..if (b.chroma) @as(usize, 3) else 1) |plane| {
                const s: u1 = @intFromBool(plane > 0);
                const c = (col - t.col_from) >> s;
                @memset(t.above_level[plane][c..][0..@max(w4 >> s, 1)], 0);
                @memset(t.above_sign[plane][c..][0..@max(w4 >> s, 1)], 0);
                const r = (row & 31) >> s;
                @memset(t.left_level[plane][r..][0..@max(h4 >> s, 1)], 0);
                @memset(t.left_sign[plane][r..][0..@max(h4 >> s, 1)], 0);
            }
        }
        const cols = @min(w4, f.cols - col);
        for (row..@min(row + h4, f.rows)) |r| {
            @memset(f.who[r * f.cols + col ..][0..cols], index);
            if (h.parts) @memset(f.parts[r * f.cols + col ..][0..cols], b.part);
        }
        for (&b.soft, t.soft) |*to, v| to.* = @intCast(v);
        try t.strip.blocks.append(t.a, index);
        if (!b.skip) {
            const q = h.quality(b.part, if (h.delta_q) t.q else h.q);
            const deep = (f.s.deep - 8) >> 1;
            for (0..3) |i| {
                t.dc[i] = codes.dc_qlookup[deep][@intCast(std.math.clamp(q + h.dc[i], 0, 255))];
                t.ac[i] = codes.ac_qlookup[deep][@intCast(std.math.clamp(q + h.ac[i], 0, 255))];
            }
            try walk(f, b, row, col, t);
        }
    }

    fn feature(t: *const Tile, i: usize) bool {
        return t.f.h.parts and t.f.h.has[t.b.part][i];
    }

    fn intraInfo(t: *Tile) Failure!void {
        const h = &t.f.h;
        const b = t.b;
        if (h.parts_first) try t.segment();
        t.skipping();
        if (!h.parts_first) try t.segment();
        b.lossless = h.lossless[b.part];
        t.common();
        if (h.copies) b.copy = t.c.flag(&t.modes.intrabc);
        if (b.copy) {
            b.inter = true;
            b.filters = .{ 3, 3 };
            t.findMoves(false);
            return t.assign();
        }
        const above: usize = codes.intra_mode_context[if (t.up) t.above.mode else 0];
        const beside: usize = codes.intra_mode_context[if (t.left) t.beside.mode else 0];
        b.mode = @intCast(t.c.pick(&t.modes.intra_frame_y_mode[above][beside]));
        try t.intraRest();
    }

    fn turn(t: *Tile, mode: u8) i8 {
        if (t.b.size < 3 or mode < Mode.v or mode > Mode.d67) return 0;
        return @as(i8, @intCast(t.c.pick(&t.modes.angle_delta[mode - 1]))) - 3;
    }

    fn intraRest(t: *Tile) Failure!void {
        const b = t.b;
        const f = t.f;
        const c = &t.c;
        b.angle[0] = t.turn(b.mode);
        const w = wide(b.size);
        const h = tall(b.size);
        if (b.chroma) {
            const cfl = if (b.lossless) chromaSize(b.size) == 0 else @max(w, h) <= 8;
            b.uv = @intCast(if (cfl) c.pick(&t.modes.uv_mode_cfl_allowed[b.mode]) else c.pick(&t.modes.uv_mode_cfl_not_allowed[b.mode]));
            if (b.uv == Mode.cfl) {
                const signs = c.pick(&t.modes.cfl_sign) + 1;
                const u = signs / 3;
                const v = signs % 3;
                if (u != 0) {
                    const n: i8 = @intCast(1 + c.pick(&t.modes.cfl_alpha[(u - 1) * 3 + v]));
                    b.cfl[0] = if (u == 1) -n else n;
                }
                if (v != 0) {
                    const n: i8 = @intCast(1 + c.pick(&t.modes.cfl_alpha[(v - 1) * 3 + u]));
                    b.cfl[1] = if (v == 1) -n else n;
                }
            }
            b.angle[1] = t.turn(b.uv);
        }
        if (b.size >= 3 and w <= 16 and h <= 16 and f.h.screen) try t.palette();
        if (f.s.filter_intra and b.mode == 0 and b.colors[0] == 0 and @max(w, h) <= 8) {
            if (c.flag(&t.modes.filter_intra[b.size])) b.recursive = @intCast(c.pick(&t.modes.filter_intra_mode));
        }
    }

    // ------------------------------------------------- lo que va por partes

    fn segment(t: *Tile) Failure!void {
        if (t.f.h.parts) try t.readSegment();
    }

    fn readSegment(t: *Tile) Failure!void {
        const f = t.f;
        const corner: i32 = if (t.up and t.left) f.at(t.row - 1, t.col - 1).part else -1;
        const up: i32 = if (t.up) t.above.part else -1;
        const left: i32 = if (t.left) t.beside.part else -1;
        const ref = if (up < 0) @max(left, 0) else if (left < 0) up else if (corner == up) up else left;
        if (t.b.skip) {
            t.b.part = @intCast(ref);
            return;
        }
        const context: usize = if (corner < 0) 0 else if (corner == up and corner == left) 2 else if (corner == up or corner == left or up == left) 1 else 0;
        const diff: i32 = @intCast(t.c.pick(&t.modes.segment_id[context]));
        const most: i32 = @intCast(f.h.parts_last + 1);
        const v = blk: {
            if (ref == 0) break :blk diff;
            if (ref >= most - 1) break :blk most - diff - 1;
            const near = if (2 * ref < most) ref else most - ref - 1;
            if (diff <= 2 * near) break :blk if (diff & 1 == 1) ref + ((diff + 1) >> 1) else ref - (diff >> 1);
            break :blk if (2 * ref < most) diff else most - (diff + 1);
        };
        if (v < 0 or v > f.h.parts_last) return error.Damaged;
        t.b.part = @intCast(v);
    }

    fn guessed(t: *Tile, v: u8) void {
        @memset(t.above_guess[t.col - t.col_from ..][0..wide(t.b.size)], v);
        @memset(t.left_guess[t.row & 31 ..][0..tall(t.b.size)], v);
    }

    fn interSegment(t: *Tile, first: bool) Failure!void {
        const f = t.f;
        const h = &f.h;
        const b = t.b;
        if (!h.parts) return;
        var before: u8 = 0;
        if (f.parts_before) |all| {
            before = 7;
            const cols = @min(wide(b.size), f.cols - t.col);
            for (t.row..@min(t.row + tall(b.size), f.rows)) |r| {
                for (all[r * f.cols + t.col ..][0..cols]) |v| before = @min(before, v);
            }
        }
        if (!h.parts_map) {
            b.part = before;
            return;
        }
        if (first and !h.parts_first) return;
        if (!first and b.skip) {
            t.guessed(0);
            return t.readSegment();
        }
        if (h.parts_time) {
            const context = t.left_guess[t.row & 31] + t.above_guess[t.col - t.col_from];
            const kept = t.c.flag(&t.modes.segment_id_predicted[context]);
            if (kept) b.part = before else try t.readSegment();
            t.guessed(@intFromBool(kept));
        } else try t.readSegment();
    }

    fn skipping(t: *Tile) void {
        if (t.f.h.parts_first and t.feature(6)) {
            t.b.skip = true;
            return;
        }
        const context = @as(usize, @intFromBool(t.up and t.above.skip)) + @intFromBool(t.left and t.beside.skip);
        t.b.skip = t.c.flag(&t.modes.skip[context]);
    }

    /// Lo que cambia de vez en cuando: la limpieza, la calidad y el suavizado.
    fn common(t: *Tile) void {
        const f = t.f;
        const h = &f.h;
        const b = t.b;
        const c = &t.c;
        const w = wide(b.size);
        const n = tall(b.size);
        if (!b.skip and !h.exact and f.s.cdef and !h.copies) {
            const r = t.row >> 4;
            const k = t.col >> 4;
            if (f.cdef[r * f.cdef_cols + k] == -1) {
                const v: i8 = @intCast(c.number(h.cdef_bits));
                for (0..@max(1, n >> 4)) |j| for (0..@max(1, w >> 4)) |i| {
                    f.cdef[(r + j) * f.cdef_cols + k + i] = v;
                };
            }
        }
        if (b.size == @as(u8, if (f.s.large) 15 else 12) and b.skip) {
            t.deltas = false;
            return;
        }
        if (!t.deltas) return;
        t.deltas = false;
        const step = t.delta(&t.modes.delta_q);
        if (step != 0) t.q = std.math.clamp(t.q + (step << h.delta_q_by), 1, 255);
        if (!h.delta_soft) return;
        const many: usize = if (!h.delta_soft_many) 1 else if (f.s.gray) 2 else 4;
        for (0..many) |i| {
            const by = t.delta(if (h.delta_soft_many) &t.modes.delta_lf_multi[i] else &t.modes.delta_lf);
            t.soft[i] = std.math.clamp(t.soft[i] + (by << h.delta_soft_by), -63, 63);
        }
    }

    fn delta(t: *Tile, odds: *[5]u16) i32 {
        var v: i32 = @intCast(t.c.pick(odds));
        if (v == 3) {
            const n = t.c.number(3) + 1;
            v = @as(i32, @intCast(t.c.number(n))) + (@as(i32, 1) << @intCast(n)) + 1;
        }
        return if (v != 0 and t.c.bit() == 1) -v else v;
    }

    // ----------------------------------------------------------- colores

    fn cache(t: *Tile, plane: usize, out: *[16]u16) usize {
        var lists: [2][]const u16 = .{ &.{}, &.{} };
        if (t.up and t.row & 15 != 0 and t.above.colors[plane] > 0) lists[0] = t.strip.palettes.items[t.above.extra].colors[plane][0..t.above.colors[plane]];
        if (t.left and t.beside.colors[plane] > 0) lists[1] = t.strip.palettes.items[t.beside.extra].colors[plane][0..t.beside.colors[plane]];
        var n: usize = 0;
        while (lists[0].len + lists[1].len > 0) {
            const i: usize = if (lists[0].len == 0) 1 else if (lists[1].len == 0) 0 else @intFromBool(lists[1][0] < lists[0][0]);
            const v = lists[i][0];
            lists[i] = lists[i][1..];
            if (n == 0 or v != out[n - 1]) {
                out[n] = v;
                n += 1;
            }
        }
        return n;
    }

    fn colorList(t: *Tile, plane: usize, out: []u16) void {
        const c = &t.c;
        const deep = t.f.s.deep;
        const top = (@as(u32, 1) << @intCast(deep)) - 1;
        var old: [16]u16 = undefined;
        var n: usize = 0;
        for (old[0..t.cache(plane, &old)]) |v| {
            if (n == out.len) break;
            if (c.bit() == 1) {
                out[n] = v;
                n += 1;
            }
        }
        if (n < out.len) {
            out[n] = @intCast(c.number(deep));
            n += 1;
        }
        if (n < out.len) {
            var bits = deep - 3 + c.number(2);
            while (n < out.len) : (n += 1) {
                const step = c.number(bits) + @intFromBool(plane == 0);
                out[n] = @intCast(@min(out[n - 1] + step, top));
                const left = top + 1 - out[n] - @intFromBool(plane == 0);
                bits = @min(bits, if (left < 2) 0 else 32 - @clz(left - 1));
            }
        }
        std.mem.sort(u16, out, {}, std.sort.asc(u16));
    }

    fn palette(t: *Tile) Failure!void {
        const b = t.b;
        const c = &t.c;
        const deep = t.f.s.deep;
        const context = @as(usize, wide_log[b.size]) + tall_log[b.size] - 2;
        var p: Palette = undefined;
        if (b.mode == 0) {
            const near = @as(usize, @intFromBool(t.up and t.above.colors[0] > 0)) + @intFromBool(t.left and t.beside.colors[0] > 0);
            if (c.flag(&t.modes.palette_y_mode[context][near])) {
                b.colors[0] = @intCast(c.pick(&t.modes.palette_y_size[context]) + 2);
                t.colorList(0, p.colors[0][0..b.colors[0]]);
            }
        }
        if (b.chroma and b.uv == 0 and c.flag(&t.modes.palette_uv_mode[@intFromBool(b.colors[0] > 0)])) {
            const n = c.pick(&t.modes.palette_uv_size[context]) + 2;
            b.colors[1] = @intCast(n);
            t.colorList(1, p.colors[1][0..n]);
            const v = p.colors[2][0..n];
            if (c.bit() == 1) {
                const bits = deep - 4 + c.number(2);
                const all = @as(i32, 1) << @intCast(deep);
                v[0] = @intCast(c.number(deep));
                for (v[1..], v[0 .. n - 1]) |*to, last| {
                    var step: i32 = @intCast(c.number(bits));
                    if (step != 0 and c.bit() == 1) step = -step;
                    var x = @as(i32, last) + step;
                    if (x < 0) x += all;
                    if (x >= all) x -= all;
                    to.* = @intCast(std.math.clamp(x, 0, all - 1));
                }
            } else for (v) |*to| {
                to.* = @intCast(c.number(deep));
            }
        }
        if (b.colors[0] > 0 or b.colors[1] > 0) {
            b.extra = @intCast(t.strip.palettes.items.len);
            try t.strip.palettes.append(t.a, p);
        }
    }

    fn colorMaps(t: *Tile) Failure!void {
        const b = t.b;
        const f = t.f;
        const p = &t.strip.palettes.items[b.extra];
        for (0..2) |plane| {
            const n = b.colors[plane];
            if (n == 0) continue;
            var w = wide(b.size) * 4;
            var h = tall(b.size) * 4;
            var own_w = @min(w, (f.cols - t.col) * 4);
            var own_h = @min(h, (f.rows - t.row) * 4);
            if (plane == 1) {
                w >>= 1;
                h >>= 1;
                own_w >>= 1;
                own_h >>= 1;
                // El color de los más estrechos cubre también el de al lado.
                if (w < 4) {
                    w += 2;
                    own_w += 2;
                }
                if (h < 4) {
                    h += 2;
                    own_h += 2;
                }
            }
            p.maps[plane] = @intCast(t.strip.maps.items.len);
            const map = try t.strip.maps.addManyAsSlice(t.a, w * h);
            switch (n) {
                inline 2...8 => |k| {
                    const text = std.fmt.comptimePrint("{d}", .{k});
                    const odds = if (plane == 0) &@field(t.modes, "palette_size_" ++ text ++ "_y_color") else &@field(t.modes, "palette_size_" ++ text ++ "_uv_color");
                    map[0] = @intCast(t.c.below(k));
                    for (1..own_h + own_w - 1) |i| {
                        var j = @min(i, own_w - 1) + 1;
                        const last = (i + 1) -| own_h;
                        while (j > last) {
                            j -= 1;
                            t.color(map, w, i - j, j, k, odds);
                        }
                    }
                },
                else => unreachable,
            }
            for (0..own_h) |r| @memset(map[r * w ..][own_w..w], map[r * w + own_w - 1]);
            for (own_h..h) |r| @memcpy(map[r * w ..][0..w], map[(own_h - 1) * w ..][0..w]);
        }
    }

    fn color(t: *Tile, map: []u8, w: usize, r: usize, c: usize, comptime n: usize, odds: anytype) void {
        // Los de al lado, los más repetidos primero; y si empatan, el menor.
        var scores: [8]u8 = @splat(0);
        var order: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const at = r * w + c;
        if (c > 0) scores[map[at - 1]] += 2;
        if (c > 0 and r > 0) scores[map[at - w - 1]] += 1;
        if (r > 0) scores[map[at - w]] += 2;
        for (0..@min(3, n)) |i| {
            var best = i;
            for (i + 1..n) |j| if (scores[j] > scores[best]) {
                best = j;
            };
            const score = scores[best];
            const which = order[best];
            while (best > i) : (best -= 1) {
                scores[best] = scores[best - 1];
                order[best] = order[best - 1];
            }
            scores[i] = score;
            order[i] = which;
        }
        const context: usize = switch (scores[0] + 2 * scores[1] + 2 * scores[2]) {
            2 => 0,
            5 => 4,
            6 => 3,
            7 => 2,
            else => 1,
        };
        map[at] = order[t.c.pick(&odds[context])];
    }

    // ---------------------------------------------- tamaño de las piezas

    fn txSizes(t: *Tile) void {
        const b = t.b;
        const f = t.f;
        const most = codes.max_tx_size_rect[b.size];
        b.tx = if (b.lossless) 0 else most;
        if (f.h.tx_select and b.size > 0 and !b.lossless) {
            if (b.inter and !b.skip) {
                const w = wide(b.size);
                const h = tall(b.size);
                var r: usize = 0;
                while (r < h) : (r += @as(usize, 1) << tx_tall[most]) {
                    var c: usize = 0;
                    while (c < w) : (c += @as(usize, 1) << tx_wide[most]) t.split(t.row + r, t.col + c, most, 0);
                }
                return;
            }
            if (!b.inter) {
                const w: usize = if (!t.up) 0 else if (t.above.inter) wide(t.above.size) else t.wideAbove(t.row, t.col);
                const h: usize = if (!t.left) 0 else if (t.beside.inter) tall(t.beside.size) else t.tallBeside(t.row, t.col);
                const context = @as(usize, @intFromBool(w >= @as(usize, 1) << tx_wide[most])) + @intFromBool(h >= @as(usize, 1) << tx_tall[most]);
                const deep = codes.max_tx_depth[b.size];
                const n = if (deep >= 2) t.c.pick(&t.modes.tx_deep[deep - 2][context]) else t.c.pick(&t.modes.tx_8x8[context]);
                for (0..n) |_| b.tx = codes.split_tx_size[b.tx];
            }
        }
        t.fillTx(t.row, t.col, wide(b.size), tall(b.size), b.tx);
    }

    fn fillTx(t: *Tile, row: usize, col: usize, w: usize, h: usize, tx: u8) void {
        const f = t.f;
        const n = @min(w, f.cols - col);
        for (row..@min(row + h, f.rows)) |r| @memset(f.tx[r * f.cols + col ..][0..n], tx);
    }

    /// Lo que mide la pieza de encima, en cuadros de 4.
    fn wideAbove(t: *const Tile, row: usize, col: usize) usize {
        if (row == t.row) {
            if (!t.up) return 16;
            const o = t.f.at(row - 1, col);
            if (o.skip and o.inter) return wide(o.size);
        }
        return @as(usize, 1) << tx_wide[t.f.tx[(row - 1) * t.f.cols + col]];
    }
    fn tallBeside(t: *const Tile, row: usize, col: usize) usize {
        if (col == t.col) {
            if (!t.left) return 16;
            const o = t.f.at(row, col - 1);
            if (o.skip and o.inter) return tall(o.size);
        }
        return @as(usize, 1) << tx_tall[t.f.tx[row * t.f.cols + col - 1]];
    }

    fn split(t: *Tile, row: usize, col: usize, tx: u8, depth: usize) void {
        const f = t.f;
        if (row >= f.rows or col >= f.cols) return;
        const w = @as(usize, 1) << tx_wide[tx];
        const h = @as(usize, 1) << tx_tall[tx];
        if (tx != 0 and depth < 2) {
            const small = @as(usize, @intFromBool(t.wideAbove(row, col) < w)) + @intFromBool(t.tallBeside(row, col) < h);
            const most: usize = @min(4, @max(wide_log[t.b.size], tall_log[t.b.size]));
            const own: usize = @max(tx_wide[tx], tx_tall[tx]);
            const context = @as(usize, if (own != most) 3 else 0) + (4 - most) * 6 + small;
            if (t.c.flag(&t.modes.txfm_split[context])) {
                const sub = codes.split_tx_size[tx];
                var r: usize = 0;
                while (r < h) : (r += @as(usize, 1) << tx_tall[sub]) {
                    var c: usize = 0;
                    while (c < w) : (c += @as(usize, 1) << tx_wide[sub]) t.split(row + r, col + c, sub, depth + 1);
                }
                return;
            }
        }
        t.fillTx(row, col, w, h, tx);
        t.b.tx = tx;
    }

    // -------------------------------------------------- de otras imágenes

    fn interInfo(t: *Tile) Failure!void {
        const h = &t.f.h;
        const b = t.b;
        try t.interSegment(true);
        const small = wide(b.size) < 2 or tall(b.size) < 2;
        if (h.skip_refs != null and !small and !t.feature(6) and !t.feature(5) and !t.feature(7)) {
            const context = @as(usize, @intFromBool(t.up and t.above.skip_mode)) + @intFromBool(t.left and t.beside.skip_mode);
            b.skip_mode = t.c.flag(&t.modes.skip_mode[context]);
        }
        if (b.skip_mode) b.skip = true else t.skipping();
        if (!h.parts_first) try t.interSegment(false);
        b.lossless = h.lossless[b.part];
        t.common();
        if (b.skip_mode) {
            b.inter = true;
        } else if (t.feature(5)) {
            b.inter = h.value[b.part][5] != 0;
        } else if (t.feature(7)) {
            b.inter = true;
        } else {
            const up = t.up and t.above.refs[0] <= 0;
            const left = t.left and t.beside.refs[0] <= 0;
            const context: usize = if (t.up and t.left)
                (if (up and left) 3 else @intFromBool(up or left))
            else
                2 * @as(usize, @intFromBool(up or left));
            b.inter = t.c.flag(&t.modes.is_inter[context]);
        }
        if (b.inter) return t.interRest();
        b.mode = @intCast(t.c.pick(&t.modes.y_mode[codes.size_group[b.size]]));
        try t.intraRest();
    }

    fn count(t: *const Tile, ref: i8) u32 {
        var n: u32 = 0;
        if (t.up) for (t.above.refs) |r| {
            n += @intFromBool(r == ref);
        };
        if (t.left) for (t.beside.refs) |r| {
            n += @intFromBool(r == ref);
        };
        return n;
    }

    /// Qué sale más alrededor, si las de un grupo o las del otro.
    fn versus(t: *const Tile, one: []const i8, other: []const i8) usize {
        var a: u32 = 0;
        var b: u32 = 0;
        for (one) |r| a += t.count(r);
        for (other) |r| b += t.count(r);
        return if (a < b) 0 else if (a == b) 1 else 2;
    }

    fn readRefs(t: *Tile) void {
        const h = &t.f.h;
        const b = t.b;
        const c = &t.c;
        const m = &t.modes;
        b.refs = .{ 1, -1 };
        if (b.skip_mode) {
            const refs = h.skip_refs.?;
            b.refs = .{ @intCast(refs[0]), @intCast(refs[1]) };
            return;
        }
        if (t.feature(5)) {
            b.refs[0] = @intCast(h.value[b.part][5]);
            return;
        }
        if (t.feature(6) or t.feature(7)) return;
        const fore_back = t.versus(&.{ 1, 2, 3, 4 }, &.{ 5, 6, 7 });
        const last_gold = t.versus(&.{ 1, 2 }, &.{ 3, 4 });
        const last = t.versus(&.{1}, &.{2});
        const gold = t.versus(&.{3}, &.{4});
        const back = t.versus(&.{ 5, 6 }, &.{7});
        const back_two = t.versus(&.{5}, &.{6});
        const pairs = h.pairs and @min(wide(b.size), tall(b.size)) >= 2 and c.flag(&m.comp_mode[t.pairContext()]);
        if (pairs) {
            if (!c.flag(&m.comp_ref_type[t.sameContext()])) {
                // Las dos hacia el mismo lado.
                if (c.flag(&m.uni_comp_ref[fore_back][0])) {
                    b.refs = .{ 5, 7 };
                } else if (c.flag(&m.uni_comp_ref[t.versus(&.{2}, &.{ 3, 4 })][1])) {
                    b.refs = .{ 1, if (c.flag(&m.uni_comp_ref[gold][2])) 4 else 3 };
                } else b.refs = .{ 1, 2 };
                return;
            }
            b.refs[0] = if (!c.flag(&m.comp_ref[last_gold][0]))
                (if (c.flag(&m.comp_ref[last][1])) 2 else 1)
            else if (c.flag(&m.comp_ref[gold][2])) 4 else 3;
            b.refs[1] = if (c.flag(&m.comp_bwd_ref[back][0])) 7 else if (c.flag(&m.comp_bwd_ref[back_two][1])) 6 else 5;
            return;
        }
        b.refs[0] = if (c.flag(&m.single_ref[fore_back][0]))
            (if (c.flag(&m.single_ref[back][1])) 7 else if (c.flag(&m.single_ref[back_two][5])) 6 else 5)
        else if (c.flag(&m.single_ref[last_gold][2]))
            (if (c.flag(&m.single_ref[gold][4])) 4 else 3)
        else if (c.flag(&m.single_ref[last][3])) 2 else 1;
    }

    fn pairContext(t: *const Tile) usize {
        if (!t.up and !t.left) return 1;
        const a = t.above;
        const l = t.beside;
        if (t.up and t.left) {
            if (!a.pair() and !l.pair()) return @intFromBool((a.refs[0] >= 5) != (l.refs[0] >= 5));
            if (!a.pair()) return 2 + @as(usize, @intFromBool(a.refs[0] >= 5 or a.refs[0] <= 0));
            if (!l.pair()) return 2 + @as(usize, @intFromBool(l.refs[0] >= 5 or l.refs[0] <= 0));
            return 4;
        }
        const o = if (t.up) a else l;
        return if (o.pair()) 3 else @intFromBool(o.refs[0] >= 5);
    }

    fn sameContext(t: *const Tile) usize {
        const Look = struct {
            fn same(b: *const Block) bool {
                return b.pair() and (b.refs[0] >= 5) == (b.refs[1] >= 5);
            }
        };
        const a = t.above;
        const l = t.beside;
        const up_pair = t.up and a.pair();
        const left_pair = t.left and l.pair();
        const up_same = t.up and Look.same(a);
        const left_same = t.left and Look.same(l);
        if (t.up and t.left and a.refs[0] > 0 and l.refs[0] > 0) {
            const both = @as(usize, @intFromBool((a.refs[0] >= 5) == (l.refs[0] >= 5)));
            if (!up_pair and !left_pair) return 1 + 2 * both;
            if (!up_pair) return if (left_same) 3 + both else 1;
            if (!left_pair) return if (up_same) 3 + both else 1;
            if (!up_same and !left_same) return 0;
            if (!up_same or !left_same) return 2;
            return 3 + @as(usize, @intFromBool((a.refs[0] == 5) == (l.refs[0] == 5)));
        }
        if (t.up and t.left) {
            if (up_pair) return 1 + 2 * @as(usize, @intFromBool(up_same));
            if (left_pair) return 1 + 2 * @as(usize, @intFromBool(left_same));
            return 2;
        }
        if (up_pair) return 4 * @as(usize, @intFromBool(up_same));
        if (left_pair) return 4 * @as(usize, @intFromBool(left_same));
        return 2;
    }

    fn interRest(t: *Tile) Failure!void {
        const f = t.f;
        const h = &f.h;
        const b = t.b;
        const c = &t.c;
        const m = &t.modes;
        t.readRefs();
        const two = b.pair();
        t.findMoves(two);
        if (b.skip_mode) {
            b.mode = Mode.nearest_nearest;
        } else if (t.feature(6) or t.feature(7)) {
            b.mode = Mode.global;
        } else if (two) {
            const context = codes.compound_mode_ctx_map[t.ref_context >> 1][@min(t.new_context, 4)];
            b.mode = @intCast(Mode.nearest_nearest + c.pick(&m.compound_mode[context]));
        } else if (!c.flag(&m.new_mv[t.new_context])) {
            b.mode = Mode.new;
        } else if (!c.flag(&m.zero_mv[t.zero_context])) {
            b.mode = Mode.global;
        } else b.mode = if (c.flag(&m.ref_mv[t.ref_context])) Mode.near else Mode.nearest;
        var which: usize = 0;
        const near = switch (b.mode) {
            Mode.near, Mode.near_near, Mode.near_new, Mode.new_near => true,
            else => false,
        };
        if (near or b.mode == Mode.new or b.mode == Mode.new_new) {
            which = @intFromBool(near);
            for (which..which + 2) |i| {
                if (t.many <= i + 1) continue;
                if (!c.flag(&m.drl_mode[t.drl(i)])) {
                    which = i;
                    break;
                }
                which = i + 1;
            }
        }
        try t.assignInter(which);
        const w = wide(b.size);
        const n = tall(b.size);
        // Mitad de otra imagen y mitad de esta.
        var wedge = false;
        if (!b.skip_mode and f.s.interintra and !two and b.size >= 3 and b.size <= 9) {
            const context = codes.size_group[b.size] - 1;
            if (c.flag(&m.inter_intra[context])) {
                b.ii_mode = @intCast(c.pick(&m.inter_intra_mode[context]));
                b.refs[1] = 0;
                wedge = c.flag(&m.wedge_inter_intra[b.size]);
                if (wedge) b.wedge = @intCast(c.pick(&m.wedge_index[b.size]));
            }
        }
        try t.readMotion(two);
        if (b.skip_mode) {
            // Ya vale lo corriente.
        } else if (two) {
            if (f.s.masked) b.group = @intCast(c.pick(&m.comp_group_idx[t.groupContext()]));
            if (b.group == 0) {
                if (f.s.joint) {
                    b.joint = @intCast(c.pick(&m.compound_idx[t.jointContext()]));
                    b.blend = if (b.joint == 1) .average else .distance;
                }
            } else {
                b.blend = if (codes.wedge_bits[b.size] == 0) .difference else @enumFromInt(c.pick(&m.compound_type[b.size]));
                if (b.blend == .wedge) b.wedge = @intCast(c.pick(&m.wedge_index[b.size]));
                b.turned = c.bit() == 1;
            }
        } else if (b.refs[1] == 0) b.blend = if (wedge) .wedge else .intra;
        if (h.filter == 4) {
            const large = @min(w, n) >= 2;
            const asks = if (b.skip_mode or b.motion == .warp)
                false
            else if (large and b.mode == Mode.global)
                h.moves[@intCast(b.refs[0])].kind == 1
            else if (large and b.mode == Mode.global_global)
                h.moves[@intCast(b.refs[0])].kind == 1 or h.moves[@intCast(b.refs[1])].kind == 1
            else
                true;
            if (asks) for (0..if (f.s.dual) 2 else 1) |i| {
                b.filters[i] = @intCast(c.pick(&m.interp_filter[t.filterContext(i)]));
            };
            if (!f.s.dual) b.filters[1] = b.filters[0];
        } else b.filters = @splat(h.filter);
    }

    fn filterContext(t: *const Tile, i: usize) usize {
        const b = t.b;
        const base = (i * 2 + @intFromBool(b.pair())) * 4;
        var kinds: [2]usize = .{ 3, 3 };
        const Look = struct {
            fn has(o: *const Block, ref: i8) bool {
                return o.refs[0] == ref or o.refs[1] == ref;
            }
        };
        if (t.left and Look.has(t.beside, b.refs[0])) kinds[0] = t.beside.filters[i];
        if (t.up and Look.has(t.above, b.refs[0])) kinds[1] = t.above.filters[i];
        return base + if (kinds[0] == kinds[1]) kinds[0] else if (kinds[0] == 3) kinds[1] else if (kinds[1] == 3) kinds[0] else 3;
    }

    fn groupContext(t: *const Tile) usize {
        var n: usize = 0;
        for ([2]bool{ t.up, t.left }, [2]*const Block{ t.above, t.beside }) |on, o| {
            if (!on) continue;
            n += if (o.pair()) o.group else if (o.refs[0] == 7) 3 else 0;
        }
        return @min(n, 5);
    }

    fn jointContext(t: *const Tile) usize {
        const f = t.f;
        const fore = @abs(f.s.distance(f.h.orders[@intCast(t.b.refs[0])], f.h.order));
        const back = @abs(f.s.distance(f.h.orders[@intCast(t.b.refs[1])], f.h.order));
        var n: usize = if (fore == back) 3 else 0;
        for ([2]bool{ t.up, t.left }, [2]*const Block{ t.above, t.beside }) |on, o| {
            if (!on) continue;
            n += if (o.pair()) o.joint else @intFromBool(o.refs[0] == 7);
        }
        return n;
    }

    fn readMotion(t: *Tile, two: bool) Failure!void {
        const f = t.f;
        const h = &f.h;
        const b = t.b;
        if (b.skip_mode or !h.switchable or @min(wide(b.size), tall(b.size)) < 2) return;
        if (!h.whole and (b.mode == Mode.global or b.mode == Mode.global_global) and h.moves[@intCast(b.refs[0])].kind > 1) return;
        if (two or b.refs[1] == 0 or !t.neighbours()) return;
        t.findSamples();
        if (h.whole or t.sample_count == 0 or !h.warps or f.scaled[@intCast(b.refs[0])]) {
            if (t.c.flag(&t.modes.use_obmc[b.size])) b.motion = .overlap;
            return;
        }
        b.motion = @enumFromInt(t.c.pick(&t.modes.motion_mode[b.size]));
        if (b.motion == .warp) {
            b.extra = @intCast(t.strip.shapes.items.len);
            const mid_y: i32 = @intCast(t.row * 4 + tall(b.size) * 2 - 1);
            const mid_x: i32 = @intCast(t.col * 4 + wide(b.size) * 2 - 1);
            try t.strip.shapes.append(t.a, warps.fit(t.samples[0..t.sample_count], mid_y, mid_x, b.moves[0]));
        }
    }

    fn neighbours(t: *const Tile) bool {
        const f = t.f;
        if (t.up) {
            var c = t.col;
            while (c < @min(f.cols, t.col + wide(t.b.size))) : (c += 2) if (f.at(t.row - 1, c | 1).refs[0] > 0) return true;
        }
        if (t.left) {
            var r = t.row;
            while (r < @min(f.rows, t.row + tall(t.b.size))) : (r += 2) if (f.at(r | 1, t.col - 1).refs[0] > 0) return true;
        }
        return false;
    }

    fn findSamples(t: *Tile) void {
        const f = t.f;
        const w = wide(t.b.size);
        const h = tall(t.b.size);
        t.sample_count = 0;
        t.scanned = 0;
        var corner = true;
        var right = true;
        if (t.up) {
            const over = wide(t.above.size);
            if (w <= over) {
                const off = t.col & (over - 1);
                if (off > 0) corner = false;
                if (over - off > w) right = false;
                t.sample(-1, 0);
            } else {
                var i: usize = 0;
                while (i < @min(w, f.cols - t.col)) {
                    const step = @min(w, wide(f.at(t.row - 1, t.col + i).size));
                    t.sample(-1, @intCast(i));
                    i += step;
                }
            }
        }
        if (t.left) {
            const over = tall(t.beside.size);
            if (h <= over) {
                if (t.row & (over - 1) > 0) corner = false;
                t.sample(0, -1);
            } else {
                var i: usize = 0;
                while (i < @min(h, f.rows - t.row)) {
                    const step = @min(h, tall(f.at(t.row + i, t.col - 1).size));
                    t.sample(@intCast(i), -1);
                    i += step;
                }
            }
        }
        if (corner) t.sample(-1, -1);
        if (right and @max(w, h) <= 16) t.sample(-1, @intCast(w));
        if (t.sample_count == 0 and t.scanned > 0) t.sample_count = 1;
    }

    fn sample(t: *Tile, down: isize, over: isize) void {
        const f = t.f;
        const b = t.b;
        if (t.scanned >= 8) return;
        const row = @as(isize, @intCast(t.row)) + down;
        const col = @as(isize, @intCast(t.col)) + over;
        if (!t.inside(row, col)) return;
        const index = f.who[@as(usize, @intCast(row)) * f.cols + @as(usize, @intCast(col))];
        if (index == none) return;
        const o = &f.blocks[index];
        if (o.refs[0] != b.refs[0] or o.refs[1] != -1) return;
        const y: i32 = @intCast((index / f.cols) * 4 + tall(o.size) * 2 - 1);
        const x: i32 = @intCast((index % f.cols) * 4 + wide(o.size) * 2 - 1);
        const most: i32 = @intCast(std.math.clamp(@max(wide(b.size), tall(b.size)) * 4, 16, 112));
        const far = @abs(@as(i32, o.moves[0][0]) - b.moves[0][0]) + @abs(@as(i32, o.moves[0][1]) - b.moves[0][1]);
        const good = far <= most;
        t.scanned += 1;
        if (!good and t.scanned > 1) return;
        t.samples[t.sample_count] = .{ y * 8, x * 8, y * 8 + o.moves[0][0], x * 8 + o.moves[0][1] };
        if (good) t.sample_count += 1;
    }

    // ------------------------------------------------------ movimientos

    fn drl(t: *const Tile, i: usize) usize {
        if (i + 1 >= t.many) return 0;
        if (t.heft[i] < 640) return 2;
        return @intFromBool(t.heft[i + 1] < 640);
    }

    fn lower(t: *const Tile, m: Move) Move {
        const h = &t.f.h;
        if (h.fine) return m;
        var out = m;
        for (&out) |*v| {
            if (h.whole) {
                const a: i16 = @intCast((@abs(v.*) + 3) >> 3 << 3);
                v.* = if (v.* > 0) a else -a;
            } else if (v.* & 1 == 1) v.* += if (v.* > 0) -1 else 1;
        }
        return out;
    }

    fn globalMove(t: *const Tile, ref: i8) Move {
        if (ref <= 0) return .{ 0, 0 };
        const g = &t.f.h.moves[@intCast(ref)];
        var out: [2]i64 = .{ 0, 0 };
        if (g.kind == 1) {
            out = .{ g.m[0] >> 13, g.m[1] >> 13 };
        } else if (g.kind > 1) {
            const x: i64 = @intCast(t.col * 4 + wide(t.b.size) * 2 - 1);
            const y: i64 = @intCast(t.row * 4 + tall(t.b.size) * 2 - 1);
            const xc = (g.m[2] - (1 << 16)) * x + g.m[3] * y + g.m[0];
            const yc = g.m[4] * x + (g.m[5] - (1 << 16)) * y + g.m[1];
            out = if (t.f.h.fine)
                .{ warps.round(yc, 13), warps.round(xc, 13) }
            else
                .{ warps.round(yc, 14) * 2, warps.round(xc, 14) * 2 };
        }
        return t.lower(.{ clip(out[0]), clip(out[1]) });
    }

    fn clip(v: i64) i16 {
        return @intCast(std.math.clamp(v, -32767, 32767));
    }

    /// Las que ya usan los de alrededor, las que más pesan primero.
    fn findMoves(t: *Tile, two: bool) void {
        const b = t.b;
        const f = t.f;
        const w = wide(b.size);
        const h = tall(b.size);
        t.many = 0;
        t.news = 0;
        t.found = false;
        t.global = .{ t.globalMove(b.refs[0]), if (two) t.globalMove(b.refs[1]) else .{ 0, 0 } };
        t.scanRow(-1, two);
        var above = t.taken();
        t.scanCol(-1, two);
        var beside = t.taken();
        if (@max(w, h) <= 16) t.scanPoint(-1, @intCast(w), two);
        if (t.taken()) above = true;
        const close = @as(usize, @intFromBool(above)) + @intFromBool(beside);
        const nearest = t.many;
        const news: usize = @min(t.news, 1);
        for (t.heft[0..nearest]) |*v| v.* += 640;
        t.zero_context = 0;
        if (f.h.ref_moves) t.scanTime(two);
        t.scanPoint(-1, -1, two);
        if (t.taken()) above = true;
        t.scanRow(-3, two);
        if (t.taken()) above = true;
        t.scanCol(-3, two);
        if (t.taken()) beside = true;
        if (h > 1) t.scanRow(-5, two);
        if (t.taken()) above = true;
        if (w > 1) t.scanCol(-5, two);
        if (t.taken()) beside = true;
        const total = @as(usize, @intFromBool(above)) + @intFromBool(beside);
        t.sort(0, nearest);
        t.sort(nearest, t.many);
        if (t.many < 2) t.extra(two);
        const edge_y: i32 = @intCast(128 + h * 32);
        const edge_x: i32 = @intCast(128 + w * 32);
        const top = -@as(i32, @intCast(t.row * 32));
        const side = -@as(i32, @intCast(t.col * 32));
        const bottom = (@as(i32, @intCast(f.rows)) - @as(i32, @intCast(h + t.row))) * 32;
        const right = (@as(i32, @intCast(f.cols)) - @as(i32, @intCast(w + t.col))) * 32;
        for (t.stack[0..t.many]) |*pair| for (pair[0..if (two) 2 else 1]) |*m| {
            m[0] = @intCast(std.math.clamp(@as(i32, m[0]), top - edge_y, bottom + edge_y));
            m[1] = @intCast(std.math.clamp(@as(i32, m[1]), side - edge_x, right + edge_x));
        };
        switch (close) {
            0 => {
                t.new_context = @min(total, 1);
                t.ref_context = total;
            },
            1 => {
                t.new_context = 3 - news;
                t.ref_context = 2 + total;
            },
            else => {
                t.new_context = 5 - news;
                t.ref_context = 5;
            },
        }
    }

    fn taken(t: *Tile) bool {
        defer t.found = false;
        return t.found;
    }

    fn sort(t: *Tile, from: usize, to: usize) void {
        if (to - from < 2) return;
        for (from + 1..to) |i| {
            var k = i;
            while (k > from and t.heft[k - 1] < t.heft[k]) : (k -= 1) {
                std.mem.swap(u32, &t.heft[k - 1], &t.heft[k]);
                std.mem.swap([2]Move, &t.stack[k - 1], &t.stack[k]);
            }
        }
    }

    fn scanRow(t: *Tile, by: isize, two: bool) void {
        const f = t.f;
        const w = wide(t.b.size);
        const end = @min(w, f.cols - t.col, 16);
        var down = by;
        var over: isize = 0;
        if (by < -1) {
            down += @intCast(t.row & 1);
            over = 1 - @as(isize, @intCast(t.col & 1));
        }
        const row = @as(isize, @intCast(t.row)) + down;
        var i: usize = 0;
        while (i < end) {
            const col = @as(isize, @intCast(t.col + i)) + over;
            if (!t.inside(row, col)) break;
            const o = f.at(@intCast(row), @intCast(col));
            var n = @min(w, wide(o.size));
            if (by < -1) n = @max(2, n);
            if (w >= 16) n = @max(4, n);
            t.consider(o, two, @intCast(n * 2));
            i += n;
        }
    }

    fn scanCol(t: *Tile, by: isize, two: bool) void {
        const f = t.f;
        const h = tall(t.b.size);
        const end = @min(h, f.rows - t.row, 16);
        var over = by;
        var down: isize = 0;
        if (by < -1) {
            over += @intCast(t.col & 1);
            down = 1 - @as(isize, @intCast(t.row & 1));
        }
        const col = @as(isize, @intCast(t.col)) + over;
        var i: usize = 0;
        while (i < end) {
            const row = @as(isize, @intCast(t.row + i)) + down;
            if (!t.inside(row, col)) break;
            const o = f.at(@intCast(row), @intCast(col));
            var n = @min(h, tall(o.size));
            if (by < -1) n = @max(2, n);
            if (h >= 16) n = @max(4, n);
            t.consider(o, two, @intCast(n * 2));
            i += n;
        }
    }

    fn scanPoint(t: *Tile, down: isize, over: isize, two: bool) void {
        const row = @as(isize, @intCast(t.row)) + down;
        const col = @as(isize, @intCast(t.col)) + over;
        if (!t.inside(row, col)) return;
        const index = t.f.who[@as(usize, @intCast(row)) * t.f.cols + @as(usize, @intCast(col))];
        if (index != none) t.consider(&t.f.blocks[index], two, 4);
    }

    fn consider(t: *Tile, o: *const Block, two: bool, heft: u32) void {
        if (!o.inter) return;
        const b = t.b;
        const moves = &t.f.h.moves;
        const new = switch (o.mode) {
            Mode.new, Mode.new_new, Mode.near_new, Mode.new_near, Mode.nearest_new, Mode.new_nearest => true,
            else => false,
        };
        const still = o.mode == Mode.global or o.mode == Mode.global_global;
        if (two) {
            if (o.refs[0] != b.refs[0] or o.refs[1] != b.refs[1]) return;
            var m = o.moves;
            for (&m, b.refs, t.global) |*v, ref, g| {
                if (o.mode == Mode.global_global and moves[@intCast(ref)].kind > 1) v.* = g;
                v.* = t.lower(v.*);
            }
            t.push(m, two, heft);
            t.found = true;
            t.news += @intFromBool(new);
            return;
        }
        for (o.refs, o.moves) |ref, move| {
            if (ref != b.refs[0]) continue;
            const large = @min(wide(o.size), tall(o.size)) >= 2;
            const own = if (still and large and ref > 0 and moves[@intCast(ref)].kind > 1) t.global[0] else move;
            t.push(.{ t.lower(own), .{ 0, 0 } }, two, heft);
            t.found = true;
            t.news += @intFromBool(new);
        }
    }

    fn same(a: [2]Move, b: [2]Move, two: bool) bool {
        return a[0][0] == b[0][0] and a[0][1] == b[0][1] and (!two or (a[1][0] == b[1][0] and a[1][1] == b[1][1]));
    }

    fn push(t: *Tile, m: [2]Move, two: bool, heft: u32) void {
        for (t.stack[0..t.many], t.heft[0..t.many]) |o, *v| if (same(o, m, two)) {
            v.* += heft;
            return;
        };
        if (t.many >= 8) return;
        t.stack[t.many] = m;
        t.heft[t.many] = heft;
        t.many += 1;
    }

    fn scanTime(t: *Tile, two: bool) void {
        const w = wide(t.b.size);
        const h = tall(t.b.size);
        var r: usize = 0;
        while (r < @min(h, 16)) : (r += if (h >= 16) 4 else 2) {
            var c: usize = 0;
            while (c < @min(w, 16)) : (c += if (w >= 16) 4 else 2) t.past(@intCast(r), @intCast(c), two);
        }
        if (h < 2 or h >= 16 or w < 2 or w >= 16) return;
        const y: isize = @intCast(h);
        const x: isize = @intCast(w);
        for ([3][2]isize{ .{ y, -2 }, .{ y, x }, .{ y - 2, x } }) |p| {
            const row = @as(isize, @intCast(t.row & 15)) + p[0];
            const col = @as(isize, @intCast(t.col & 15)) + p[1];
            if (row >= 0 and row < 16 and col >= 0 and col < 16) t.past(p[0], p[1], two);
        }
    }

    fn past(t: *Tile, down: isize, over: isize, two: bool) void {
        const f = t.f;
        const row = (@as(isize, @intCast(t.row)) + down) | 1;
        const col = (@as(isize, @intCast(t.col)) + over) | 1;
        if (!t.inside(row, col)) return;
        const own = down == 0 and over == 0;
        if (own) t.zero_context = 1;
        const trace = f.field[@as(usize, @intCast(row >> 1)) * (f.cols >> 1) + @as(usize, @intCast(col >> 1))];
        if (trace.span == 0) return;
        var m: [2]Move = @splat(.{ 0, 0 });
        var far = false;
        for (0..if (two) 2 else 1) |i| {
            const ref: usize = @intCast(t.b.refs[i]);
            m[i] = t.lower(warps.project(trace.move, f.s.distance(f.h.order, f.h.orders[ref]), trace.span));
            for (m[i], t.global[i]) |a, g| if (@abs(@as(i32, a) - g) >= 16) {
                far = true;
            };
        }
        if (own) t.zero_context = @intFromBool(far);
        t.push(m, two, 2);
    }

    /// Cuando no hay bastantes valen también las de otras imágenes.
    fn extra(t: *Tile, two: bool) void {
        const f = t.f;
        const b = t.b;
        var alike: [2][2]Move = undefined;
        var other: [2][2]Move = undefined;
        var alike_n: [2]usize = @splat(0);
        var other_n: [2]usize = @splat(0);
        const w = @min(wide(b.size), f.cols - t.col, 16);
        const h = @min(tall(b.size), f.rows - t.row, 16);
        const n = @min(w, h);
        for (0..2) |pass| {
            var i: usize = 0;
            while (i < n and t.many < 2) {
                if (if (pass == 0) !t.up else !t.left) break;
                const o = if (pass == 0) f.at(t.row - 1, t.col + i) else f.at(t.row + i, t.col - 1);
                i += if (pass == 0) wide(o.size) else tall(o.size);
                for (o.refs, o.moves) |ref, move| {
                    if (ref <= 0) continue;
                    if (two) {
                        for (0..2) |k| {
                            if (ref == b.refs[k] and alike_n[k] < 2) {
                                alike[k][alike_n[k]] = move;
                                alike_n[k] += 1;
                            } else if (other_n[k] < 2) {
                                other[k][other_n[k]] = t.facing(move, ref, b.refs[k]);
                                other_n[k] += 1;
                            }
                        }
                        continue;
                    }
                    const m: [2]Move = .{ t.facing(move, ref, b.refs[0]), .{ 0, 0 } };
                    for (t.stack[0..t.many]) |old| {
                        if (same(old, m, false)) break;
                    } else {
                        t.stack[t.many] = m;
                        t.heft[t.many] = 2;
                        t.many += 1;
                    }
                }
            }
        }
        if (!two) {
            for (t.stack[t.many..@max(t.many, 2)]) |*m| m[0] = t.global[0];
            return;
        }
        var mix: [2][2]Move = undefined;
        for (0..2) |k| {
            var c: usize = 0;
            for (alike[k][0..alike_n[k]]) |m| {
                mix[c][k] = m;
                c += 1;
            }
            for (other[k][0..other_n[k]]) |m| {
                if (c >= 2) break;
                mix[c][k] = m;
                c += 1;
            }
            while (c < 2) : (c += 1) mix[c][k] = t.global[k];
        }
        if (t.many == 1) {
            t.stack[1] = if (same(mix[0], t.stack[0], true)) mix[1] else mix[0];
        } else {
            t.stack[0] = mix[0];
            t.stack[1] = mix[1];
            t.heft[0] = 2;
        }
        t.heft[1] = 2;
        t.many = 2;
    }

    fn facing(t: *const Tile, m: Move, from: i8, to: i8) Move {
        const behind = &t.f.h.behind;
        if (to > 0 and behind[@intCast(from)] != behind[@intCast(to)]) return .{ -m[0], -m[1] };
        return m;
    }

    fn assignInter(t: *Tile, which: usize) Failure!void {
        const b = t.b;
        const m = b.mode;
        const Kind = enum { nearest, near, global, new };
        const kinds: [2]Kind = switch (m) {
            Mode.nearest => .{ .nearest, .nearest },
            Mode.near => .{ .near, .near },
            Mode.global, Mode.global_global => .{ .global, .global },
            Mode.new, Mode.new_new => .{ .new, .new },
            Mode.nearest_nearest => .{ .nearest, .nearest },
            Mode.near_near => .{ .near, .near },
            Mode.nearest_new => .{ .nearest, .new },
            Mode.new_nearest => .{ .new, .nearest },
            Mode.near_new => .{ .near, .new },
            else => .{ .new, .near },
        };
        for (0..if (b.pair()) 2 else 1) |i| {
            const at = if (kinds[i] == .nearest or (kinds[i] == .new and t.many <= 1)) 0 else which;
            const guess = if (kinds[i] == .global) t.global[i] else t.stack[at][i];
            b.moves[i] = if (kinds[i] == .new) try t.readMove(guess, 0) else guess;
        }
    }

    /// De dónde se copia dentro de la misma imagen.
    fn assign(t: *Tile) Failure!void {
        const b = t.b;
        const f = t.f;
        const big: i32 = if (f.s.large) 32 else 16;
        var guess = t.stack[0][0];
        if (guess[0] == 0 and guess[1] == 0) guess = t.stack[1][0];
        if (guess[0] == 0 and guess[1] == 0) {
            if (@as(i32, @intCast(t.row)) - big < @as(i32, @intCast(t.row_from)))
                guess = .{ 0, @intCast(-(big * 4 + 256) * 8) }
            else
                guess = .{ @intCast(-big * 32), 0 };
        }
        const m = try t.readMove(guess, 1);
        b.moves[0] = m;
        // Tiene que caer en lo que ya está pintado.
        if (m[0] & 7 != 0 or m[1] & 7 != 0) return error.Damaged;
        const w: i32 = @intCast(wide(b.size) * 4);
        const h: i32 = @intCast(tall(b.size) * 4);
        var top = @as(i32, @intCast(t.row * 4)) + (m[0] >> 3);
        var left = @as(i32, @intCast(t.col * 4)) + (m[1] >> 3);
        const bottom = top + h;
        const right = left + w;
        if (b.chroma) {
            if (w < 8) left -= 4;
            if (h < 8) top -= 4;
        }
        if (top < t.row_from * 4 or left < t.col_from * 4 or bottom > t.row_to * 4 or right > t.col_to * 4) return error.Damaged;
        const line_now = @divFloor(@as(i32, @intCast(t.row)), big);
        const line_from = @divFloor(bottom - 1, big * 4);
        const now: i32 = @intCast(t.col >> 4);
        const from = (right - 1) >> 6;
        const all: i32 = @intCast(((t.col_to - t.col_from - 1) >> 4) + 1);
        if (line_from * all + from >= line_now * all + now - 4) return error.Damaged;
        const slope: i32 = if (f.s.large) 6 else 5;
        if (line_from > line_now or from >= now - 4 + slope * (line_now - line_from)) return error.Damaged;
    }

    fn readMove(t: *Tile, guess: Move, comptime which: usize) Failure!Move {
        const joint = t.c.pick(&t.modes.mv_joint[which]);
        var out = guess;
        for (&out, 0..) |*v, i| {
            if (if (i == 0) joint < 2 else joint & 1 == 0) continue;
            const x = @as(i32, v.*) + t.component(which, i);
            if (@abs(x) >= 1 << 14) return error.Damaged;
            v.* = @intCast(x);
        }
        if (@abs(out[0]) >= 1 << 14 or @abs(out[1]) >= 1 << 14) return error.Damaged;
        return out;
    }

    fn component(t: *Tile, which: usize, i: usize) i32 {
        const c = &t.c;
        const m = &t.modes;
        const h = &t.f.h;
        const minus = c.flag(&m.mv_sign[which][i]);
        const class = c.pick(&m.mv_class[which][i]);
        var whole: u32 = 0;
        var part: u32 = 3;
        var fine: u32 = 1;
        var base: u32 = 0;
        if (class == 0) {
            whole = c.pick(&m.mv_class0_bit[which][i]);
            if (!h.whole) part = c.pick(&m.mv_class0_fr[which][i][whole]);
            if (h.fine) fine = c.pick(&m.mv_class0_hp[which][i]);
        } else {
            for (0..class) |k| whole |= c.pick(&m.mv_bit[which][i][k]) << @intCast(k);
            base = @as(u32, 2) << @intCast(class + 2);
            if (!h.whole) part = c.pick(&m.mv_fr[which][i]);
            if (h.fine) fine = c.pick(&m.mv_hp[which][i]);
        }
        const v: i32 = @intCast(base + (whole << 3 | part << 1 | fine) + 1);
        return if (minus) -v else v;
    }

    // ---------------------------------------------------- lo que falta

    const v_types = 1 << 10 | 1 << 12 | 1 << 14;
    const h_types = 1 << 11 | 1 << 13 | 1 << 15;

    fn set(t: *const Tile, tx: u8) u8 {
        const low = @min(tx_wide[tx], tx_tall[tx]);
        const high = @max(tx_wide[tx], tx_tall[tx]);
        if (high > 3) return 0;
        if (t.b.inter) return if (t.f.h.few_tx or high == 3) 3 else if (low == 2) 2 else 1;
        return if (high == 3) 0 else if (t.f.h.few_tx or low == 2) 2 else 1;
    }

    /// Qué cuenta se hace con la pieza. La del color sale de la de la luz.
    fn typeOf(t: *Tile, plane: usize, r: usize, c: usize, tx: u8) u8 {
        const b = t.b;
        const s = t.set(tx);
        if (plane == 0) {
            var kind: u8 = 0;
            if (s > 0 and t.f.h.quality(b.part, t.f.h.q) > 0) kind = t.readType(s, tx);
            for (0..@as(usize, 1) << tx_tall[tx]) |j| @memset(t.types[(r & 31) + j ..][0][c & 31 ..][0 .. @as(usize, 1) << tx_wide[tx]], kind);
            return if (b.lossless or @max(tx_wide[tx], tx_tall[tx]) > 3) 0 else kind;
        }
        if (b.lossless or @max(tx_wide[tx], tx_tall[tx]) > 3) return 0;
        const kind = if (b.inter) t.types[@max(t.row, r << 1) & 31][@max(t.col, c << 1) & 31] else codes.mode_to_txfm[b.uv];
        const all: u32 = if (b.inter) ([4]u32{ 1, 0xFFFF, 0x0FFF, 0x0201 })[s] else ([3]u32{ 1, 0x0E0F, 0x020F })[s];
        return if (all >> @intCast(kind) & 1 == 1) kind else 0;
    }

    fn readType(t: *Tile, s: u8, tx: u8) u8 {
        const b = t.b;
        const m = &t.modes;
        const low = @min(tx_wide[tx], tx_tall[tx]);
        if (b.inter) return switch (s) {
            1 => codes.tx_type_inter_inv_set1[t.c.pick(&m.inter_tx_type_set1[low])],
            2 => codes.tx_type_inter_inv_set2[t.c.pick(&m.inter_tx_type_set2)],
            else => codes.tx_type_inter_inv_set3[t.c.pick(&m.inter_tx_type_set3[low])],
        };
        const mode = if (b.recursive != 255) codes.filter_intra_mode_to_intra_dir[b.recursive] else b.mode;
        if (s == 1) return codes.tx_type_intra_inv_set1[t.c.pick(&m.intra_tx_type_set1[low][mode])];
        return codes.tx_type_intra_inv_set2[t.c.pick(&m.intra_tx_type_set2[low][mode])];
    }

    /// Si la pieza lleva algo, según lo que llevaban las de alrededor.
    fn emptyContext(t: *const Tile, plane: usize, above: []const u8, beside: []const u8, above_sign: []const u8, beside_sign: []const u8, tx: u8) usize {
        const size = if (plane > 0) chromaSize(t.b.size) else t.b.size;
        const w = tx_wide[tx];
        const h = tx_tall[tx];
        if (plane > 0) {
            var a: u8 = 0;
            var l: u8 = 0;
            for (above, above_sign) |x, y| a |= x | y;
            for (beside, beside_sign) |x, y| l |= x | y;
            const more = wide_log[size] + @as(u8, tall_log[size]) > w + @as(u8, h);
            return 7 + @as(usize, @intFromBool(a != 0)) + @intFromBool(l != 0) + @as(usize, if (more) 3 else 0);
        }
        if (wide_log[size] == w and tall_log[size] == h) return 0;
        var a: u8 = 0;
        var l: u8 = 0;
        for (above) |v| a = @max(a, v);
        for (beside) |v| l = @max(l, v);
        const high = @max(a, l);
        const low = @min(a, l);
        if (high == 0) return 1;
        if (low == 0) return if (high > 3) 3 else 2;
        return if (high <= 3) 4 else if (low <= 3) 5 else 6;
    }

    pub fn piece(t: *Tile, b: *Block, plane: usize, r: usize, c: usize, tx: u8) Failure!void {
        const f = t.f;
        const s: u1 = @intFromBool(plane > 0);
        const w = @as(usize, 1) << tx_wide[tx];
        const h = @as(usize, 1) << tx_tall[tx];
        const c0 = c - (t.col_from >> s);
        const r0 = r & (@as(usize, 31) >> s);
        const above = t.above_level[plane][c0..][0..w];
        const above_sign = t.above_sign[plane][c0..][0..w];
        const beside = t.left_level[plane][r0..][0..h];
        const beside_sign = t.left_sign[plane][r0..][0..h];
        // Lo que se sale de la imagen no cuenta.
        const w_in = @min(w, (f.cols >> s) - c);
        const h_in = @min(h, (f.rows >> s) - r);
        const context = t.emptyContext(plane, above[0..w_in], beside[0..h_in], above_sign[0..w_in], beside_sign[0..h_in], tx);
        const size = (@as(usize, @min(tx_wide[tx], tx_tall[tx])) + @max(tx_wide[tx], tx_tall[tx]) + 1) >> 1;
        var level: u8 = 0;
        var sign: u8 = 0;
        if (t.c.flag(&t.levels.txb_skip[size][context])) {
            if (plane == 0) for (0..h) |j| @memset(t.types[(r & 31) + j ..][0][c & 31 ..][0..w], 0);
            try t.strip.words.append(t.a, 0);
        } else {
            const kind = t.typeOf(plane, r, c, tx);
            var sum: i32 = 0;
            for (above_sign[0..w_in]) |v| sum += ([3]i32{ 0, -1, 1 })[v];
            for (beside_sign[0..h_in]) |v| sum += ([3]i32{ 0, -1, 1 })[v];
            const dc_context: usize = if (sum < 0) 1 else if (sum > 0) 2 else 0;
            const one = @as(u32, 1) << @intCast(kind);
            const end = if (one & v_types != 0)
                try t.values(.tall, b, plane, tx, kind, size, dc_context)
            else if (one & h_types != 0)
                try t.values(.wide, b, plane, tx, kind, size, dc_context)
            else
                try t.values(.both, b, plane, tx, kind, size, dc_context);
            level = end[0];
            sign = end[1];
        }
        @memset(above, level);
        @memset(above_sign, sign);
        @memset(beside, level);
        @memset(beside_sign, sign);
    }

    const Class = enum { both, wide, tall };

    /// Los valores, del último al primero. Devuelve cuánto suman y el signo del primero.
    fn values(t: *Tile, comptime class: Class, b: *const Block, plane: usize, tx: u8, kind: u8, size: usize, dc_context: usize) Failure![2]u8 {
        const c = &t.c;
        const l = &t.levels;
        const p: usize = @intFromBool(plane > 0);
        const w_log: u3 = @as(u3, @min(tx_wide[tx], 3)) + 2;
        const h_log: u3 = @as(u3, @min(tx_tall[tx], 3)) + 2;
        const w = @as(usize, 1) << w_log;
        const h = @as(usize, 1) << h_log;
        const flat: usize = @intFromBool(class != .both);
        const how = @as(usize, w_log) + h_log - 4;
        const step: u32 = switch (how) {
            0 => c.pick(&l.eob_pt_16[p][flat]),
            1 => c.pick(&l.eob_pt_32[p][flat]),
            2 => c.pick(&l.eob_pt_64[p][flat]),
            3 => c.pick(&l.eob_pt_128[p][flat]),
            4 => c.pick(&l.eob_pt_256[p][flat]),
            5 => c.pick(&l.eob_pt_512[p]),
            else => c.pick(&l.eob_pt_1024[p]),
        };
        var end: usize = if (step == 0) 1 else (@as(usize, 1) << @intCast(step - 1)) + 1;
        if (step >= 2) {
            const bits: u5 = @intCast(step - 2);
            if (c.flag(&l.eob_extra[size][p][step - 2])) end += @as(usize, 1) << bits;
            end += c.number(bits);
        }

        // Antes de nada, para no dejar los valores a medias si no hay sitio.
        const words = &t.strip.words;
        const head = words.items.len;
        try words.ensureUnusedCapacity(t.a, end + 1);
        const near = t.nearby(class, tx, w_log, h_log, end, size, p);
        words.appendAssumeCapacity(0);
        const scan = scans[w_log][h_log];
        const shift: u5 = if (tx_wide[tx] + @as(u8, tx_tall[tx]) >= 7) 2 else if (tx_wide[tx] + @as(u8, tx_tall[tx]) >= 5) 1 else 0;
        const top = (@as(u32, 1) << @intCast(7 + t.f.s.deep)) - 1;
        const matrix = t.f.h.matrices and kind < 9 and !b.lossless and t.f.h.weight[plane] < 15;
        const stride = w + 4;
        var sum: u32 = 0;
        var sign: u8 = 0;
        for (0..end) |i| {
            const pos: usize = switch (class) {
                .both => scan[i],
                .tall => i,
                .wide => ((i & (h - 1)) << w_log) + (i >> h_log),
            };
            const own = &near[(pos >> w_log) * stride + (pos & (w - 1))];
            var v: u32 = own.*;
            if (v == 0) continue;
            own.* = 0;
            const minus = if (i == 0) c.flag(&l.dc_sign[p][dc_context]) else c.bit() == 1;
            if (v > 14) {
                var length: usize = 1;
                while (c.bit() == 0) {
                    length += 1;
                    if (length > 20) {
                        @memset(near, 0);
                        return error.Damaged;
                    }
                }
                v = ((@as(u32, 1) << @intCast(length - 1)) | c.number(length - 1)) + 14;
            }
            if (pos == 0) sign = if (minus) 1 else 2;
            v &= 0xFFFFF;
            sum +|= v;
            var q = if (pos == 0) t.dc[plane] else t.ac[plane];
            if (matrix) q = (q * weight(t.f.h.weight[plane], plane, tx, pos) + 16) >> 5;
            const full: u32 = @intCast((@as(u64, v) * q) & 0xFFFFFF);
            const x: u32 = @min(full >> shift, top + @intFromBool(minus));
            const signed: i32 = if (minus) -@as(i32, @intCast(x)) else @intCast(x);
            words.appendAssumeCapacity(@as(u32, @bitCast(signed << 10)) | @as(u32, @intCast(pos)));
        }
        words.items[head] = @as(u32, @intCast(words.items.len - head - 1)) | @as(u32, kind) << 16;
        return .{ @intCast(@min(sum, 63)), sign };
    }

    /// Entre una pieza y otra siempre queda a cero.
    threadlocal var around: [36 * 37]u8 = @splat(0);

    /// Lo grande que es cada valor, mirando los de abajo y a la derecha, que van antes.
    fn nearby(t: *Tile, comptime class: Class, tx: u8, w_log: u3, h_log: u3, end: usize, size: usize, p: usize) []u8 {
        @setRuntimeSafety(false);
        const c = &t.c;
        const w = @as(usize, 1) << w_log;
        const h = @as(usize, 1) << h_log;
        const stride = w + 4;
        const near = around[0 .. (h + 4) * stride];
        const scan = scans[w_log][h_log];
        const base = &t.levels.coeff_base[size][p];
        const more = &t.levels.coeff_br[@min(size, 3)][p];
        const offsets = &offset_tables[if (tx_wide[tx] == tx_tall[tx]) 0 else if (tx_wide[tx] > tx_tall[tx]) 2 else 1];
        var i = end;
        while (i > 0) {
            i -= 1;
            const pos: usize = switch (class) {
                .both => scan[i],
                .tall => i,
                .wide => ((i & (h - 1)) << w_log) + (i >> h_log),
            };
            const r = pos >> w_log;
            const k = pos & (w - 1);
            const at = r * stride + k;
            const n = near[at..];
            var v: u32 = undefined;
            if (i == end - 1) {
                const all = w * h;
                const context: usize = if (i == 0) 0 else if (i <= all / 8) 1 else if (i <= all / 4) 2 else 3;
                v = 1 + c.pick(&t.levels.coeff_base_eob[size][p][context]);
            } else {
                var m: u32 = @min(n[1], 3) + @as(u32, @min(n[stride], 3));
                m += switch (class) {
                    .both => @min(n[stride + 1], 3) + @as(u32, @min(n[2], 3)) + @min(n[2 * stride], 3),
                    .wide => @min(n[2], 3) + @as(u32, @min(n[3], 3)) + @min(n[4], 3),
                    .tall => @min(n[2 * stride], 3) + @as(u32, @min(n[3 * stride], 3)) + @min(n[4 * stride], 3),
                };
                const low: usize = @min((m + 1) >> 1, 4);
                const context: usize = switch (class) {
                    .both => if (pos == 0) 0 else low + offsets[@min(r, 4)][@min(k, 4)],
                    .wide => low + 26 + 5 * @as(usize, @min(k, 2)),
                    .tall => low + 26 + 5 * @as(usize, @min(r, 2)),
                };
                v = c.pick(&base[context]);
            }
            if (v > 2) {
                const m: u32 = n[1] + @as(u32, n[stride]) + switch (class) {
                    .both => n[stride + 1],
                    .wide => n[2],
                    .tall => n[2 * stride],
                };
                const low: usize = @min((m + 1) >> 1, 6);
                const first = switch (class) {
                    .both => r < 2 and k < 2,
                    .wide => k == 0,
                    .tall => r == 0,
                };
                const context = if (pos == 0) low else if (first) low + 7 else low + 14;
                for (0..4) |_| {
                    const x = c.pick(&more[context]);
                    v += x;
                    if (x < 3) break;
                }
            }
            n[0] = @intCast(v);
        }
        return near;
    }

    const offset_tables: [3][5][5]u8 = .{
        .{ .{ 0, 1, 6, 6, 21 }, .{ 1, 6, 6, 21, 21 }, .{ 6, 6, 21, 21, 21 }, .{ 6, 21, 21, 21, 21 }, .{ 21, 21, 21, 21, 21 } },
        .{ .{ 0, 11, 11, 11, 11 }, .{ 11, 11, 11, 11, 11 }, .{ 6, 6, 21, 21, 21 }, .{ 6, 21, 21, 21, 21 }, .{ 21, 21, 21, 21, 21 } },
        .{ .{ 0, 16, 6, 6, 21 }, .{ 16, 16, 6, 21, 21 }, .{ 16, 16, 21, 21, 21 }, .{ 16, 16, 21, 21, 21 }, .{ 16, 16, 21, 21, 21 } },
    };
};
