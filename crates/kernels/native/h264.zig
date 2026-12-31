//! Descifrar vídeo H.264, el de casi todos los `.mp4`: móviles, cámaras y capturas.
//!
//! Se admite lo que ellos usan: color de 4:2:0, con ocho o diez bits. Cada imagen va en
//! cuadros de 16x16; cada cuadro se adivina por lo que lo rodea o por otras imágenes, y del
//! archivo solo sale cuánto falló. Al acabar la imagen se suavizan las junturas.
//!
//! Las cámaras antiguas y la televisión graban por campos: primero las filas pares y un
//! momento después las impares. Un campo puede venir suelto, como una imagen de media altura,
//! o mezclado: por parejas de cuadros, unas por campos y otras no.
//!
//! Los datos vienen de fuera y pueden estar dañados: todo índice que salga de ellos se
//! comprueba, y lo que falte se rellena con la imagen anterior.

const std = @import("std");
const memory = @import("memory.zig");
const entropy = @import("entropy264.zig");
const pixels = @import("pixels264.zig");
const crew = @import("crew.zig");
const codes = @import("codes264.zig");
const Allocator = std.mem.Allocator;
const Bits = entropy.Bits;
const Counter = entropy.Counter;
const Values = entropy.Values;
const Plane = pixels.Plane;
const Pixels = pixels.Pixels;
const List = std.ArrayListUnmanaged;

pub const Failure = error{ Damaged, Unsupported, OutOfMemory };

pub const Move = [2]i16;
pub const still: Move = .{ 0, 0 };

// -------------------------------------------------------------- imágenes

/// Una imagen entera, o uno de sus dos campos: 1 es el de las filas pares y 2 el otro.
const Ref = struct {
    p: *Picture,
    side: u2 = 0,

    fn bits(r: Ref) u2 {
        return if (r.side == 0) 3 else r.side;
    }
    fn long(r: Ref) bool {
        return r.p.long & r.bits() != 0;
    }
    /// En qué momento va.
    fn time(r: Ref) i32 {
        return if (r.side == 0) r.p.order else r.p.times[r.side - 1];
    }
    /// Un número que no se repite.
    fn id(r: Ref) i32 {
        return r.p.serial << 2 | r.bits();
    }
    fn same(r: Ref, other: Ref) bool {
        return r.p == other.p and r.side == other.side;
    }
};

pub const Picture = struct {
    /// En bytes; con más de ocho bits, cada punto son dos.
    planes: [3]Plane(u8),
    data: []align(64) u8,
    /// Hacia dónde se movió cada 4x4 y de qué imagen salió cada 8x8, para las que vengan.
    moves: [2][]Move,
    refs: [2][]i8,
    /// La imagen de la que salió, por su `Ref.id`; -1 si ninguna.
    ids: [2][]i32,
    /// Qué cuadros llevan filas alternas, si van mezclados.
    woven: []bool,
    /// Vino en dos campos: los cuadros del segundo van en la mitad de abajo de las listas.
    fields: bool = false,
    /// Qué campos han llegado.
    have: u2 = 3,
    serial: i32 = 0,
    /// Quién la pidió. Si cada campo vino por su lado, son dos.
    tag: u32 = 0,
    other: u32 = 0,
    /// Si se puede enseñar.
    ready: bool = false,
    /// Qué campos se guardan, por poco tiempo o hasta que se diga.
    short: u2 = 0,
    long: u2 = 0,
    /// No venía en el archivo: se hizo para tapar un hueco.
    gap: bool = false,
    frame: i32 = 0,
    place: i32 = 0,
    number: i32 = 0,
    times: [2]i32 = @splat(0),
    /// El primero de los dos.
    order: i32 = 0,

    fn kept(p: *const Picture) bool {
        return p.short | p.long != 0;
    }

    /// Un campo de un plano: una de cada dos filas.
    fn field(comptime T: type, plane: Plane(T), side: u2) Plane(T) {
        if (side == 0) return plane;
        return .{ .data = plane.data[(side - 1) * plane.stride ..], .stride = plane.stride * 2, .width = plane.width, .height = plane.height / 2 };
    }

    /// Los planos, en puntos.
    inline fn of(p: *const Picture, comptime T: type) [3]Plane(T) {
        if (T == u8) return p.planes;
        var out: [3]Plane(T) = undefined;
        for (&out, &p.planes) |*o, *plane| o.* = .{
            .data = @alignCast(std.mem.bytesAsSlice(T, plane.data)),
            .stride = plane.stride / 2,
            .width = plane.width,
            .height = plane.height,
        };
        return out;
    }

    /// Todo gris: así nunca hay puntos que valgan más de lo que cabe.
    fn grey(p: *Picture, ten: bool) void {
        if (ten) @memset(std.mem.bytesAsSlice(u16, p.data), 512) else @memset(p.data, 128);
    }

    fn free(p: *Picture, a: Allocator) void {
        a.free(p.data);
        for (0..2) |i| {
            a.free(p.moves[i]);
            a.free(p.refs[i]);
            a.free(p.ids[i]);
        }
        a.free(p.woven);
        a.destroy(p);
    }
};

// -------------------------------------------------------------- cabeceras

const Scale4 = [6][16]u8;
const Scale8 = [2][64]u8;

const Series = struct {
    order_kind: u32 = 0,
    frame_bits: u5 = 4,
    order_bits: u5 = 4,
    always_zero: bool = false,
    other_offset: i32 = 0,
    low_offset: i32 = 0,
    cycle: [255]i32 = undefined,
    cycles: usize = 0,
    most_refs: usize = 1,
    gaps: bool = false,
    wide: usize = 0,
    tall: usize = 0,
    whole: bool = true,
    /// Cada pareja de cuadros puede ir por campos o no.
    mixed: bool = false,
    corners: bool = true,
    crop: [4]usize = @splat(0),
    /// Listas propias; si no, todo a 16.
    scaled: bool = false,
    scale4: Scale4 = @splat(@splat(16)),
    scale8: Scale8 = @splat(@splat(16)),
    /// Cómo se pasa a rojo, verde y azul.
    full: bool = false,
    matrix: u32 = 2,
    transfer: u32 = 2,
    /// Diez bits por punto.
    ten: bool = false,
    /// Con la calidad en lo más alto no hay transformada: nada se pierde.
    exact: bool = false,

    /// Lo que la calidad puede bajar del cero.
    fn more(s: *const Series) i32 {
        return if (s.ten) 12 else 0;
    }
};

const Look = struct {
    series: usize = 0,
    counter: bool = false,
    low_order: bool = false,
    refs: [2]usize = .{ 1, 1 },
    weighed: bool = false,
    weighed_both: u32 = 0,
    quality: i32 = 26,
    color: [2]i32 = @splat(0),
    softness: bool = false,
    closed: bool = false,
    spares: bool = false,
    wide_turn: bool = false,
    /// Cuánto vale cada valor según la calidad. Por filas.
    scale4: [6][64][16]i32 = undefined,
    scale8: [2][64][64]i32 = undefined,
};

pub const zigzag4 = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
const zigzag8 = blk: {
    var out: [64]u8 = undefined;
    var x: i32 = 0;
    var y: i32 = 0;
    var up = true;
    for (&out) |*o| {
        o.* = @intCast(y * 8 + x);
        if (up) {
            if (x == 7) {
                y += 1;
                up = false;
            } else if (y == 0) {
                x += 1;
                up = false;
            } else {
                x += 1;
                y -= 1;
            }
        } else if (y == 7) {
            x += 1;
            up = true;
        } else if (x == 0) {
            y += 1;
            up = true;
        } else {
            x -= 1;
            y += 1;
        }
    }
    break :blk out;
};

/// En los campos va antes lo de abajo, que es donde más cambia. Fila a fila.
const fielded4 = [16]u8{ 0, 4, 1, 8, 12, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15 };
const fielded8 = [64]u8{
    0,  8,  16, 1,  9,  24, 32, 17, 2,  25, 40, 48, 56, 33, 10, 3,  18, 41, 49, 57, 26, 11, 4,  19, 34, 42, 50, 58, 27, 12, 5,  20,
    35, 43, 51, 59, 28, 13, 6,  21, 36, 44, 52, 60, 29, 14, 22, 37, 45, 53, 61, 30, 7,  15, 38, 46, 54, 62, 23, 31, 39, 47, 55, 63,
};
const orders4 = [2]*const [16]u8{ &zigzag4, &fielded4 };
const orders8 = [2]*const [64]u8{ &zigzag8, &fielded8 };

const usual4 = [2][16]u8{
    .{ 6, 13, 13, 20, 20, 20, 28, 28, 28, 28, 32, 32, 32, 37, 37, 42 },
    .{ 10, 14, 14, 20, 20, 20, 24, 24, 24, 24, 27, 27, 27, 30, 30, 34 },
};
const usual8 = [2][64]u8{
    .{
        6,  10, 10, 13, 11, 13, 16, 16, 16, 16, 18, 18, 18, 18, 18, 23, 23, 23, 23, 23, 23, 25, 25, 25, 25, 25, 25, 25, 27, 27, 27, 27,
        27, 27, 27, 27, 29, 29, 29, 29, 29, 29, 29, 31, 31, 31, 31, 31, 31, 33, 33, 33, 33, 33, 36, 36, 36, 36, 38, 38, 38, 40, 40, 42,
    },
    .{
        9,  13, 13, 15, 13, 15, 17, 17, 17, 17, 19, 19, 19, 19, 19, 21, 21, 21, 21, 21, 21, 22, 22, 22, 22, 22, 22, 22, 24, 24, 24, 24,
        24, 24, 24, 24, 25, 25, 25, 25, 25, 25, 25, 27, 27, 27, 27, 27, 27, 28, 28, 28, 28, 28, 30, 30, 30, 30, 32, 32, 32, 33, 33, 35,
    },
};
pub const steps4 = [6][3]i32{ .{ 10, 16, 13 }, .{ 11, 18, 14 }, .{ 13, 20, 16 }, .{ 14, 23, 18 }, .{ 16, 25, 20 }, .{ 18, 29, 23 } };
const steps8 = [6][6]i32{ .{ 20, 18, 32, 19, 25, 24 }, .{ 22, 19, 35, 21, 28, 26 }, .{ 26, 23, 42, 24, 33, 31 }, .{ 28, 25, 45, 26, 35, 33 }, .{ 32, 28, 51, 30, 40, 38 }, .{ 36, 32, 58, 34, 46, 43 } };

/// `more` es lo que se le sumó a la calidad para que no baje de cero.
pub fn colorQuality(q: i32, more: i32) i32 {
    const table = [_]u8{ 29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37, 37, 38, 38, 38, 39, 39, 39, 39 };
    const v = std.math.clamp(q, 0, 51 + more) - more;
    return more + if (v < 30) v else table[@intCast(v - 30)];
}

/// Una lista de escalas. Si no trae la suya se queda con `other`.
fn scales(comptime n: usize, b: *Bits, other: *const [n]u8, usual: *const [n]u8) [n]u8 {
    if (!b.flag()) return other.*;
    var out: [n]u8 = undefined;
    var last: i32 = 8;
    var next: i32 = 8;
    for (&out, 0..) |*o, i| {
        if (next != 0) {
            next = @mod(last +% b.signed(), 256);
            if (i == 0 and next == 0) return usual.*;
        }
        if (next != 0) last = next;
        o.* = @intCast(last);
    }
    return out;
}

fn allScales(b: *Bits, four: *Scale4, eight: *Scale8, wide: bool, series: ?*const Series) void {
    for (0..6) |i| {
        const other = if (i % 3 != 0) &four[i - 1] else if (series) |s| &s.scale4[i] else &usual4[i / 3];
        four[i] = scales(16, b, other, &usual4[i / 3]);
    }
    for (0..2) |i| {
        const other = if (series) |s| &s.scale8[i] else &usual8[i];
        eight[i] = if (wide) scales(64, b, other, &usual8[i]) else other.*;
    }
}

const Slice = struct {
    kind: enum { p, b, i } = .i,
    /// Qué campo es, o cero si es la imagen entera; y si los cuadros van mezclados.
    side: u2 = 0,
    mixed: bool = false,
    look: *const Look = undefined,
    series: *const Series = undefined,
    bits: Bits = undefined,
    counter: Counter = undefined,
    counts: [2]usize = .{ 0, 0 },
    lists: [2][32]Ref = undefined,
    spatial: bool = false,
    quality: i32 = 0,
    /// Cuánto pesa cada imagen: luz y los dos colores.
    weighed: enum { no, given, by_time } = .no,
    shift: [2]u5 = @splat(0),
    weights: [2][32][3]pixels.Weight = undefined,
    /// Reparto según lo lejos que está cada una en el tiempo. Si van mezclados, el primero es
    /// para los cuadros normales y los otros para los de cada campo.
    shares: [3][32][32]i32 = undefined,
    /// Cuánto del movimiento toca hasta cada una de la primera lista.
    parts: [3][32]?i32 = undefined,
    number: u16 = 0,

    /// La imagen `i` de la lista. Para un cuadro de campos (`side`) cada una son dos: antes
    /// el campo como el suyo.
    fn ref(s: *const Slice, side: u2, l: usize, i: usize) Ref {
        if (side == 0) return s.lists[l][i];
        const own = s.lists[l][i >> 1];
        return .{ .p = own.p, .side = if (i & 1 == 0) side else 3 - side };
    }
};

/// Lo que hace falta saber de cada trozo para suavizar las junturas.
const Soft = struct { off: u8, plus: [2]i32, color: [2]i32 };

const Sort = enum(u8) { small, eight, whole, raw, moved, skipped, direct };

const none = std.math.maxInt(u16);

/// Un cuadro de 16x16.
const Block = struct {
    slice: u16 = none,
    sort: Sort = .small,
    quality: u8 = 0,
    wide_turn: bool = false,
    /// Qué cuartos llevan valores, y si el color los lleva: 0, 1 medias o 2 todo.
    luma: u8 = 0,
    chroma: u8 = 0,
    /// Si llevan medias la luz y cada color.
    means: u8 = 0,
    color_mode: u8 = 0,
    /// Qué 4x4 llevan algo.
    coded: u16 = 0,

    fn still(b: *const Block) bool {
        return @intFromEnum(b.sort) < @intFromEnum(Sort.moved);
    }
};

/// Dónde está cada 4x4 en el orden en que vienen.
pub const spots = blk: {
    var out: [16][2]u8 = undefined;
    for (&out, 0..) |*o, i| o.* = .{ (i & 1) | (i >> 1 & 2), (i >> 1 & 1) | (i >> 2 & 2) };
    break :blk out;
};

/// Si el de arriba a la derecha de cada uno, dentro del cuadro, viene antes que él.
pub const early = blk: {
    var out: [16]bool = @splat(false);
    for (&out, spots, 0..) |*o, s, k| {
        for (spots[0..k]) |t| o.* = o.* or (t[0] == s[0] + 1 and t[1] + 1 == s[1]);
    }
    break :blk out;
};

/// Los movimientos de un cuadro y los de alrededor: ocho por fila, desde la esquina.
pub const Near = struct {
    refs: [2][40]i8 = @splat(@splat(-2)),
    moves: [2][40]Move = @splat(@splat(still)),
    /// Las filas de la izquierda no casan con las de este cuadro: el de arriba a la izquierda
    /// de cada fila se guarda aparte, en `slant`.
    odd: bool = false,

    pub fn at(x: usize, y: usize) usize {
        return (y + 1) * 8 + x + 1;
    }

    pub fn set(n: *Near, l: usize, part: Part, ref: i8, move: Move) void {
        for (part.y..part.y + part.h) |y| {
            const from = at(part.x, y);
            @memset(n.refs[l][from..][0..part.w], ref);
            @memset(n.moves[l][from..][0..part.w], move);
        }
    }

    /// Dónde va, al final de su fila, el de arriba a la izquierda de la fila `y`.
    fn slant(y: usize) usize {
        return at(0, y) + 5;
    }

    /// El vecino de arriba a la derecha o, si no está, el de arriba a la izquierda.
    fn third(n: *const Near, l: usize, from: usize, wide: usize) usize {
        const c = from - 8 + wide;
        if (n.refs[l][c] != -2) return c;
        return if (n.odd and from & 7 == 1 and from > 16) from + 5 else from - 9;
    }

    /// Hacia dónde se movería lo que hay en `(x, y)`, por lo que hicieron sus vecinos.
    pub fn expect(n: *const Near, l: usize, x: usize, y: usize, size: usize, ref: i8) Move {
        const refs = &n.refs[l];
        const moves = &n.moves[l];
        const from = at(x, y);
        const three = [3]usize{ from - 1, from - 8, n.third(l, from, size) };
        var same: usize = 0;
        var which: usize = 0;
        for (three) |q| if (refs[q] == ref) {
            same += 1;
            which = q;
        };
        if (same == 1) return moves[which];
        if (same == 0 and refs[three[1]] == -2 and refs[three[2]] == -2 and refs[three[0]] != -2) return moves[three[0]];
        const a = moves[three[0]];
        const b = moves[three[1]];
        const c = moves[three[2]];
        return .{ middle(a[0], b[0], c[0]), middle(a[1], b[1], c[1]) };
    }

    /// Lo mismo para la parte `k` de un cuadro partido en dos: las mitades se fijan antes en
    /// el vecino que tienen al lado.
    pub fn aim(n: *const Near, l: usize, part: Part, k: usize, ref: i8) Move {
        const from = at(part.x, part.y);
        const near = if (part.w == part.h) from else if (part.w == 4) (if (k == 0) from - 8 else from - 1) else if (k == 0) from - 1 else n.third(l, from, 2);
        return if (near != from and n.refs[l][near] == ref) n.moves[l][near] else n.expect(l, part.x, part.y, part.w, ref);
    }

    /// Y para un cuadro del que no viene nada.
    pub fn drift(n: *const Near) Move {
        for ([2]usize{ at(0, 0) - 1, at(0, 0) - 8 }) |q| {
            if (n.refs[0][q] == -2 or n.refs[0][q] == 0 and n.moves[0][q][0] == 0 and n.moves[0][q][1] == 0) return still;
        }
        return n.expect(0, 0, 0, 4, 0);
    }
};

pub const Decoder = struct {
    a: Allocator = memory.a,
    /// Por qué no se puede leer.
    why: []const u8 = "el vídeo está dañado",
    series: [32]?*Series = @splat(null),
    looks: [256]?*Look = @splat(null),
    current: ?Series = null,
    /// Bytes que ocupa el largo de cada pieza.
    prefix: usize = 4,
    pool: List(*Picture) = .empty,
    /// Cuántas imágenes se guardan sin que nadie las necesite para descifrar.
    keep: usize = 1,
    /// La primera que todavía puede hacer falta enseñar.
    wanted: u32 = 0,
    wide: usize = 0,
    tall: usize = 0,
    blocks: []Block = &.{},
    counts: [][24]u8 = &.{},
    modes: [][16]u8 = &.{},
    steps: [2][][2]u8 = .{ &.{}, &.{} },
    big: [2][]u8 = .{ &.{}, &.{} },
    softs: List(Soft) = .empty,
    /// Hasta dónde van las junturas de cada fila de cuadros.
    rows: []crew.Atomic = &.{},
    clean: List(u8) = .empty,
    picture: ?*Picture = null,
    last: ?*Picture = null,
    /// La que espera su segundo campo.
    half: ?*Picture = null,
    /// Qué campo se está leyendo, dónde empiezan sus cuadros y cuántos son.
    side: u2 = 0,
    base: usize = 0,
    many: usize = 0,
    serial: i32 = 0,
    before: struct { frame: i32 = 0, high: i32 = 0, low: i32 = 0, offset: i32 = 0, number: i32 = 0, cleared: bool = false } = .{},
    /// Lo que hay que hacer con las guardadas al acabar la imagen.
    orders: [66][3]u32 = undefined,
    order_count: usize = 0,
    sliding: bool = true,
    used: bool = false,
    fresh: bool = false,
    for_long: bool = false,
    frame: i32 = 0,
    done: usize = 0,

    pub fn deinit(d: *Decoder) void {
        for (d.series) |s| if (s) |p| d.a.destroy(p);
        for (d.looks) |s| if (s) |p| d.a.destroy(p);
        d.drop();
        d.pool.deinit(d.a);
        d.softs.deinit(d.a);
        d.clean.deinit(d.a);
        d.* = undefined;
    }

    fn drop(d: *Decoder) void {
        for (d.pool.items) |p| p.free(d.a);
        d.pool.clearRetainingCapacity();
        d.picture = null;
        d.last = null;
        d.half = null;
        d.a.free(d.blocks);
        d.a.free(d.counts);
        d.a.free(d.modes);
        d.a.free(d.rows);
        d.rows = &.{};
        d.blocks = &.{};
        d.counts = &.{};
        d.modes = &.{};
        for (0..2) |i| {
            d.a.free(d.steps[i]);
            d.a.free(d.big[i]);
            d.steps[i] = &.{};
            d.big[i] = &.{};
        }
        d.wide = 0;
        d.tall = 0;
    }

    /// La cabecera de la pista, que trae cómo se leen las imágenes (`avcC`).
    pub fn setup(d: *Decoder, head: []const u8) Failure!void {
        if (head.len < 7) return error.Damaged;
        d.prefix = @as(usize, head[4] & 3) + 1;
        var at: usize = 6;
        for (0..2) |turn| {
            const n = if (turn == 0) head[5] & 31 else blk: {
                if (at >= head.len) return error.Damaged;
                at += 1;
                break :blk head[at - 1];
            };
            for (0..n) |_| {
                if (at + 2 > head.len) return error.Damaged;
                const size = std.mem.readInt(u16, head[at..][0..2], .big);
                at += 2;
                if (at + size > head.len) return error.Damaged;
                try d.piece(head[at..][0..size], 0);
                at += size;
            }
        }
    }

    /// Antes de saltar a una imagen que no depende de otras.
    pub fn restart(d: *Decoder) void {
        d.forget();
        d.half = null;
        d.before = .{};
    }

    fn forget(d: *Decoder) void {
        for (d.pool.items) |p| {
            p.short = 0;
            p.long = 0;
        }
    }

    /// La que se pidió con ese número, si todavía se guarda.
    pub fn find(d: *const Decoder, tag: u32) ?*const Picture {
        for (d.pool.items) |p| if (p.ready and (p.tag == tag or p.other == tag)) return p;
        return null;
    }

    /// Una imagen entera, tal como va en el archivo.
    pub fn decode(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        d.picture = null;
        var bad = false;
        var at: usize = 0;
        while (at + d.prefix <= data.len) {
            var size: usize = 0;
            for (data[at..][0..d.prefix]) |c| size = size << 8 | c;
            at += d.prefix;
            const have = @min(size, data.len - at);
            d.piece(data[at..][0..have], tag) catch |e| switch (e) {
                // Un trozo dañado no estropea los demás.
                error.Damaged => bad = true,
                else => return e,
            };
            at += have;
        }
        if (d.picture == null) return error.Damaged;
        try d.finish();
        // De momento solo hay medio: las otras filas se copian de las suyas.
        if (d.half) |p| for (&p.planes) |*plane| {
            for (0..plane.height / 2) |y| {
                const lines = plane.data[2 * y * plane.stride ..][0 .. 2 * plane.stride];
                const one, const two = .{ lines[0..plane.stride], lines[plane.stride..] };
                if (p.have == 1) @memcpy(two, one) else @memcpy(one, two);
            }
        };
    }

    fn plain(d: *Decoder, data: []const u8) Allocator.Error![]const u8 {
        return entropy.plain(&d.clean, d.a, data);
    }

    fn piece(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        if (data.len < 2) return;
        const kind = data[0] & 31;
        const used = data[0] >> 5 & 3 != 0;
        switch (kind) {
            1, 5 => try d.slice(try d.plain(data[1..]), kind == 5, used, tag),
            2, 3, 4 => return d.no("este vídeo va en partes separadas y aún no se admite"),
            7 => try d.readSeries(try d.plain(data[1..])),
            8 => try d.readLook(try d.plain(data[1..])),
            else => {},
        }
    }

    fn no(d: *Decoder, why: []const u8) Failure {
        d.why = why;
        return error.Unsupported;
    }

    fn readSeries(d: *Decoder, data: []const u8) Failure!void {
        var bits = Bits.init(data);
        const b = &bits;
        var s: Series = .{};
        const profile = b.get(8);
        b.skip(16);
        const id = try b.below(31);
        switch (profile) {
            100, 110, 122, 244, 44, 83, 86, 118, 128, 138 => {
                const chroma = b.number();
                if (chroma != 1) return d.no("este vídeo guarda el color de una forma que aún no se admite (4:2:2, 4:4:4 o gris)");
                const more = b.number();
                if (b.number() != more or more != 0 and more != 2) return d.no("este vídeo no es de ocho ni de diez bits, y aún no se admite");
                s.ten = more == 2;
                s.exact = b.flag();
                if (b.flag()) {
                    s.scaled = true;
                    allScales(b, &s.scale4, &s.scale8, true, null);
                }
            },
            else => {},
        }
        s.frame_bits = @intCast(try b.below(12) + 4);
        s.order_kind = try b.below(2);
        if (s.order_kind == 0) {
            s.order_bits = @intCast(try b.below(12) + 4);
        } else if (s.order_kind == 1) {
            s.always_zero = b.flag();
            s.other_offset = b.signed();
            s.low_offset = b.signed();
            s.cycles = try b.below(255);
            for (s.cycle[0..s.cycles]) |*o| o.* = b.signed();
        }
        s.most_refs = @max(1, try b.below(16));
        s.gaps = b.flag();
        s.wide = try b.below(1023) + 1;
        s.tall = try b.below(1023) + 1;
        s.whole = b.flag();
        if (!s.whole) {
            s.tall *= 2;
            s.mixed = b.flag();
        }
        if (s.wide * s.tall > 4096 * 2304 / 256) return d.no("este vídeo es más grande de lo que se admite (4096 x 2304)");
        s.corners = b.flag();
        if (b.flag()) {
            const by: usize = if (s.whole) 2 else 4;
            s.crop = .{ try b.below(4096) * 2, try b.below(4096) * 2, try b.below(4096) * by, try b.below(4096) * by };
            if (s.crop[0] + s.crop[1] >= s.wide * 16 or s.crop[2] + s.crop[3] >= s.tall * 16) return error.Damaged;
        }
        if (b.flag()) {
            if (b.flag() and b.get(8) == 255) b.skip(32);
            if (b.flag()) b.skip(1);
            if (b.flag()) {
                b.skip(3);
                s.full = b.flag();
                if (b.flag()) {
                    b.skip(8);
                    s.transfer = b.get(8);
                    s.matrix = b.get(8);
                }
            }
        }
        if (b.at > b.end + 8) return error.Damaged;
        if (d.series[id] == null) d.series[id] = try d.a.create(Series);
        d.series[id].?.* = s;
    }

    fn readLook(d: *Decoder, data: []const u8) Failure!void {
        var bits = Bits.init(data);
        const b = &bits;
        const id = try b.below(255);
        const series = try b.below(31);
        const s = d.series[series] orelse return error.Damaged;
        if (d.looks[id] == null) {
            d.looks[id] = try d.a.create(Look);
            d.looks[id].?.* = .{};
        }
        const l = d.looks[id].?;
        l.series = series;
        l.counter = b.flag();
        l.low_order = b.flag();
        if (b.number() != 0) return d.no("este vídeo reparte los cuadros en grupos, y aún no se admite");
        for (&l.refs) |*n| n.* = try b.below(31) + 1;
        l.weighed = b.flag();
        l.weighed_both = b.get(2);
        l.quality = 26 +% b.signed();
        _ = b.signed();
        l.color[0] = std.math.clamp(b.signed(), -12, 12);
        l.color[1] = l.color[0];
        l.softness = b.flag();
        l.closed = b.flag();
        l.spares = b.flag();
        l.wide_turn = false;
        var four = s.scale4;
        var eight = s.scale8;
        if (b.more()) {
            l.wide_turn = b.flag();
            if (b.flag()) allScales(b, &four, &eight, l.wide_turn, if (s.scaled) s else null);
            l.color[1] = std.math.clamp(b.signed(), -12, 12);
        }
        for (&l.scale4, four) |*out, list| for (out, 0..) |*row, q| {
            for (zigzag4, list) |at, v| {
                const x = at & 3;
                const y = at >> 2;
                const which: usize = if (x & 1 == 0 and y & 1 == 0) 0 else if (x & 1 == 1 and y & 1 == 1) 1 else 2;
                row[at] = (v * steps4[q % 6][which]) << @intCast(q / 6);
            }
        };
        for (&l.scale8, eight) |*out, list| for (out, 0..) |*row, q| {
            for (zigzag8, list) |at, v| {
                const x = at & 7;
                const y = at >> 3;
                const which: usize = if (x % 4 == 0 and y % 4 == 0) 0 else if (x & 1 == 1 and y & 1 == 1) 1 else if (x % 4 == 2 and y % 4 == 2) 2 else if (x & 1 == 1 and y % 4 == 0 or x % 4 == 0 and y & 1 == 1) 3 else if (x & 1 == 0 and y & 1 == 0) 4 else 5;
                row[at] = (v * steps8[q % 6][which]) << @intCast(q / 6);
            }
        };
    }

    // ---------------------------------------------------- una imagen nueva

    fn resize(d: *Decoder, s: *const Series) Allocator.Error!void {
        const ten = if (d.current) |c| c.ten else s.ten;
        d.current = s.*;
        if (d.wide == s.wide and d.tall == s.tall and ten == s.ten) return;
        d.drop();
        const n = s.wide * s.tall;
        d.blocks = try d.a.alloc(Block, n);
        d.counts = try d.a.alloc([24]u8, n);
        d.modes = try d.a.alloc([16]u8, n);
        d.rows = try d.a.alloc(crew.Atomic, s.tall);
        for (0..2) |i| {
            d.steps[i] = try d.a.alloc([2]u8, n * 16);
            d.big[i] = try d.a.alloc(u8, n * 4);
        }
        d.wide = s.wide;
        d.tall = s.tall;
    }

    /// Un sitio para otra imagen: uno que ya no use nadie, o uno nuevo.
    fn room(d: *Decoder) Allocator.Error!*Picture {
        const w = d.wide * 16;
        const h = d.tall * 16;
        const ten = d.current.?.ten;
        const grain: usize = if (ten) 2 else 1;
        const n = w * h * grain;
        // Las que ya se han visto sirven para ir hacia atrás: se guardan unas pocas.
        const seen = std.math.clamp((40 << 20) / (w * h * grain * 2), 1, d.keep);
        var counts = [2]usize{ 0, 0 };
        var spare: [2]?*Picture = .{ null, null };
        for (d.pool.items) |p| {
            if (p.kept() or p == d.last or p == d.picture) continue;
            if (!p.ready) return p;
            // De las vistas sobra la más antigua, y de las que faltan, la que más tardará.
            const later = @max(p.tag, p.other) >= d.wanted;
            const i = @intFromBool(later);
            counts[i] += 1;
            if (spare[i] == null or (p.tag > spare[i].?.tag) == later) spare[i] = p;
        }
        if (counts[0] >= seen) return spare[0].?;
        if (counts[1] >= d.keep) return spare[1].?;
        const p = try d.a.create(Picture);
        errdefer d.a.destroy(p);
        const data = try d.a.alignedAlloc(u8, 64, n * 3 / 2);
        errdefer d.a.free(data);
        var moves: [2][]Move = .{ &.{}, &.{} };
        var refs: [2][]i8 = .{ &.{}, &.{} };
        var ids: [2][]i32 = .{ &.{}, &.{} };
        errdefer for (0..2) |i| {
            d.a.free(moves[i]);
            d.a.free(refs[i]);
            d.a.free(ids[i]);
        };
        for (0..2) |i| {
            moves[i] = try d.a.alloc(Move, d.blocks.len * 16);
            refs[i] = try d.a.alloc(i8, d.blocks.len * 4);
            ids[i] = try d.a.alloc(i32, d.blocks.len * 4);
        }
        const woven = try d.a.alloc(bool, d.blocks.len);
        errdefer d.a.free(woven);
        try d.pool.append(d.a, p);
        p.* = .{
            .data = data,
            .planes = .{
                .{ .data = data[0..n], .stride = w * grain, .width = w, .height = h },
                .{ .data = data[n..][0 .. n / 4], .stride = w / 2 * grain, .width = w / 2, .height = h / 2 },
                .{ .data = data[n * 5 / 4 ..], .stride = w / 2 * grain, .width = w / 2, .height = h / 2 },
            },
            .moves = moves,
            .refs = refs,
            .ids = ids,
            .woven = woven,
        };
        p.grey(ten);
        return p;
    }

    fn blank(d: *Decoder) Allocator.Error!*Picture {
        const p = try d.room();
        for (0..2) |i| {
            @memset(p.moves[i], still);
            @memset(p.refs[i], -1);
            @memset(p.ids[i], -1);
        }
        @memset(p.woven, false);
        d.serial +%= 1;
        p.serial = d.serial & 0x0FFF_FFFF;
        p.ready = false;
        p.gap = false;
        p.short = 0;
        p.long = 0;
        p.fields = false;
        p.have = 3;
        return p;
    }

    fn copyLast(d: *Decoder, p: *Picture) void {
        if (d.last) |l| @memcpy(p.data, l.data) else p.grey(d.current.?.ten);
    }

    fn slice(d: *Decoder, data: []const u8, fresh: bool, used: bool, tag: u32) Failure!void {
        var s: Slice = undefined;
        s.bits = Bits.init(data);
        const b = &s.bits;
        var first: usize = b.number();
        s.kind = switch (try b.below(9) % 5) {
            0 => .p,
            1 => .b,
            2 => .i,
            else => return d.no("este vídeo usa saltos entre versiones, y aún no se admite"),
        };
        const look = d.looks[try b.below(255)] orelse return error.Damaged;
        const from = d.series[look.series] orelse return error.Damaged;
        const frame: i32 = @intCast(b.some(from.frame_bits));
        const side: u2 = if (from.whole or !b.flag()) 0 else if (b.flag()) 2 else 1;
        const mixed = from.mixed and side == 0;
        if (mixed) first *|= 2;
        if (fresh) _ = b.number();
        var given: [2]i32 = @splat(0);
        if (from.order_kind == 0) {
            given[0] = @intCast(b.some(from.order_bits));
            if (look.low_order and side == 0) given[1] = b.signed();
        } else if (from.order_kind == 1 and !from.always_zero) {
            given[0] = b.signed();
            if (look.low_order and side == 0) given[1] = b.signed();
        }
        if (look.spares and b.number() != 0) return;
        // El otro campo, en el mismo dato.
        if (d.picture != null and d.side != side) try d.finish();
        if (d.picture == null) try d.begin(from, side, fresh, used, frame, given, tag);
        const picture = d.picture.?;
        s.side = side;
        s.mixed = mixed;
        s.look = look;
        s.series = &d.current.?;
        if (first >= d.many or d.softs.items.len >= none) return error.Damaged;

        if (s.kind == .b) s.spatial = b.flag();
        s.counts = .{ 0, 0 };
        if (s.kind != .i) {
            s.counts = look.refs;
            if (b.flag()) {
                s.counts[0] = try b.below(31) + 1;
                if (s.kind == .b) s.counts[1] = try b.below(31) + 1;
            }
            if (s.kind == .p) s.counts[1] = 0;
            try d.choose(&s, picture);
        }
        s.weighed = .no;
        if (s.kind == .p and look.weighed or s.kind == .b and look.weighed_both == 1) {
            s.weighed = .given;
            s.shift[0] = @intCast(try b.below(7));
            s.shift[1] = @intCast(try b.below(7));
            for (0..2) |l| for (s.weights[l][0..s.counts[l]]) |*w| {
                w.* = .{ .{ .by = @as(i32, 1) << s.shift[0] }, .{ .by = @as(i32, 1) << s.shift[1] }, .{ .by = @as(i32, 1) << s.shift[1] } };
                if (b.flag()) w[0] = try weight(b);
                if (b.flag()) for (w[1..]) |*o| {
                    o.* = try weight(b);
                };
            };
        } else if (s.kind == .b and look.weighed_both == 2) s.weighed = .by_time;
        if (s.kind == .b) times(&s, picture);

        if (used) {
            d.order_count = 0;
            if (fresh) {
                b.skip(1);
                d.for_long = b.flag();
            } else {
                d.sliding = !b.flag();
                if (!d.sliding) while (true) {
                    const what = try b.below(6);
                    if (what == 0) break;
                    if (d.order_count == d.orders.len) return error.Damaged;
                    var order = [3]u32{ what, 0, 0 };
                    if (what != 5) order[1] = b.number();
                    if (what == 3) order[2] = b.number();
                    if (order[1] > 1 << 20 or order[2] > 1 << 20) return error.Damaged;
                    d.orders[d.order_count] = order;
                    d.order_count += 1;
                };
            }
        }
        const start = if (look.counter and s.kind != .i) try b.below(2) + 1 else 0;
        const more = s.series.more();
        s.quality = look.quality +% b.signed() +% more;
        if (s.quality < 0 or s.quality > 51 + more) return error.Damaged;
        var soft: Soft = .{ .off = 0, .plus = @splat(0), .color = look.color };
        if (look.softness) {
            soft.off = @intCast(try b.below(2));
            if (soft.off != 1) for (&soft.plus) |*p| {
                p.* = std.math.clamp(b.signed(), -6, 6) * 2;
            };
        }
        s.number = @intCast(d.softs.items.len);
        try d.softs.append(d.a, soft);
        if (look.counter) {
            s.counter.start(b.data, (b.at + 7) / 8);
            s.counter.states = entropy.begin(start, @max(0, s.quality - more));
        }
        switch (s.series.ten) {
            inline else => |ten| switch (look.counter) {
                inline else => |counted| {
                    var w = Work(counted, if (ten) 10 else 8).init(d, &s, picture);
                    try w.run(first);
                },
            },
        }
    }

    fn weight(b: *Bits) Failure!pixels.Weight {
        const out: pixels.Weight = .{ .by = b.signed(), .plus = b.signed() };
        if (@abs(out.by) > 128 or @abs(out.plus) > 128) return error.Damaged;
        return out;
    }

    fn begin(d: *Decoder, series: *const Series, side: u2, fresh: bool, used: bool, frame: i32, given: [2]i32, tag: u32) Failure!void {
        try d.resize(series);
        const s = &d.current.?;
        const many = @as(i32, 1) << s.frame_bits;
        const waiting = d.half;
        d.half = null;
        d.side = side;
        d.many = if (side == 0) d.blocks.len else d.blocks.len / 2;
        d.base = if (side == 2) d.many else 0;
        d.fresh = fresh;
        d.used = used;
        d.order_count = 0;
        d.sliding = true;
        d.for_long = false;
        d.done = 0;
        if (waiting) |p| if (side != 0 and p.have == 3 - side and p.frame == frame and !fresh) {
            d.frame = frame;
            p.times[side - 1] = d.time(s, fresh, used, frame, given)[side - 1];
            p.other = tag;
            d.picture = p;
            d.clear();
            return;
        };
        if (fresh) {
            d.forget();
            d.before = .{};
        } else if (frame != d.before.frame and frame != @mod(d.before.frame + 1, many)) {
            // Faltan imágenes: a propósito, o porque se perdieron.
            var next = @mod(d.before.frame + 1, many);
            const missing = @mod(frame - next, many);
            if (missing > s.most_refs) next = @mod(frame - @as(i32, @intCast(s.most_refs)), many);
            while (next != frame) : (next = @mod(next + 1, many)) {
                const p = try d.blank();
                d.copyLast(p);
                p.gap = true;
                p.frame = next;
                p.order = d.before.high;
                p.times = @splat(p.order);
                d.frame = next;
                d.slide();
                p.short = 3;
                d.before.frame = next;
            }
            if (s.order_kind != 0 and frame < d.before.number) d.before.offset += many;
            d.before.number = frame;
        }
        d.frame = frame;
        const p = try d.blank();
        p.tag = tag;
        p.other = tag;
        p.frame = frame;
        p.times = d.time(s, fresh, used, frame, given);
        p.order = if (side == 0) @min(p.times[0], p.times[1]) else p.times[side - 1];
        p.fields = side != 0;
        p.have = if (side == 0) 3 else side;
        d.picture = p;
        d.softs.clearRetainingCapacity();
        d.clear();
    }

    /// Deja a cero lo que se apunta de cada cuadro de esta imagen o de este campo.
    fn clear(d: *Decoder) void {
        const to = d.base + d.many;
        @memset(d.blocks[d.base..to], .{});
        for (d.steps) |g| @memset(g[d.base * 16 .. to * 16], .{ 0, 0 });
        for (d.big) |g| @memset(g[d.base * 4 .. to * 4], 0);
    }

    /// En qué momento va la imagen: arriba y abajo.
    fn time(d: *Decoder, s: *const Series, fresh: bool, used: bool, frame: i32, given: [2]i32) [2]i32 {
        const w = &d.before;
        if (s.order_kind == 0) {
            const many = @as(i32, 1) << s.order_bits;
            const low = given[0];
            const high = if (low < w.low and w.low - low >= @divTrunc(many, 2)) w.high +% many else if (low > w.low and low - w.low > @divTrunc(many, 2)) w.high -% many else w.high;
            if (used) {
                w.high = high;
                w.low = low;
            }
            return .{ high +% low, high +% low +% given[1] };
        }
        if (fresh) w.offset = 0 else if (w.number > frame) w.offset +%= @as(i32, 1) << s.frame_bits;
        w.number = frame;
        const all = w.offset +% frame;
        if (s.order_kind == 2) {
            const v = if (fresh) 0 else 2 *% all -% @intFromBool(!used);
            return .{ v, v };
        }
        var n = if (s.cycles > 0) all else 0;
        if (!used and n > 0) n -= 1;
        var v: i32 = 0;
        if (n > 0) {
            const cycles: i32 = @intCast(s.cycles);
            var sum: i32 = 0;
            for (s.cycle[0..s.cycles]) |o| sum +%= o;
            v = @divTrunc(n - 1, cycles) *% sum;
            for (s.cycle[0..@intCast(@mod(n - 1, cycles) + 1)]) |o| v +%= o;
        }
        if (!used) v +%= s.other_offset;
        const top = v +% given[0];
        return .{ top, top +% s.low_offset +% given[1] };
    }

    // ------------------------------------------ las imágenes que se guardan

    fn numbers(d: *Decoder, frame: i32) void {
        const many = @as(i32, 1) << d.current.?.frame_bits;
        for (d.pool.items) |p| p.number = if (p.frame > frame) p.frame - many else p.frame;
    }

    /// Las que se guardan, en el orden `how`. Si se lee un campo salen campos: uno como él y
    /// uno del otro lado, mientras haya de los dos.
    fn line(d: *Decoder, s: *const Slice, picture: *Picture, how: enum { recent, before, after }, out: *[64]Ref) usize {
        const now = (Ref{ .p = picture, .side = s.side }).time();
        var n: usize = 0;
        for ([2]bool{ false, true }) |long| {
            var all: [64]*Picture = undefined;
            var count: usize = 0;
            for (d.pool.items) |p| {
                const mask = if (long) p.long else p.short;
                if (count == all.len or if (s.side == 0) mask != 3 or p == picture else mask == 0) continue;
                if (s.kind == .b and p.gap and d.current.?.order_kind == 0) continue;
                all[count] = p;
                count += 1;
            }
            const When = struct { now: i32, after: bool };
            const by = struct {
                fn place(_: void, x: *Picture, y: *Picture) bool {
                    return x.place < y.place;
                }
                fn recent(_: void, x: *Picture, y: *Picture) bool {
                    return x.number > y.number;
                }
                /// Primero las de un lado de `now`, de cerca a lejos, y luego las del otro.
                fn time(c: When, x: *Picture, y: *Picture) bool {
                    const late = [2]bool{ x.order > c.now, y.order > c.now };
                    if (late[0] != late[1]) return late[0] == c.after;
                    return if (late[0]) x.order < y.order else x.order > y.order;
                }
            };
            const some = all[0..count];
            if (long) std.sort.insertion(*Picture, some, {}, by.place) else if (how == .recent) std.sort.insertion(*Picture, some, {}, by.recent) else std.sort.insertion(*Picture, some, When{ .now = now, .after = how == .after }, by.time);
            if (s.side == 0) {
                for (some) |p| if (n < out.len) {
                    out[n] = .{ .p = p };
                    n += 1;
                };
                continue;
            }
            var at: [2]usize = @splat(0);
            var side = s.side;
            var alone = false;
            while (n < out.len) {
                const i = &at[side - 1];
                while (i.* < count and (if (long) some[i.*].long else some[i.*].short) & side == 0) i.* += 1;
                if (i.* == count) {
                    if (alone) break;
                    alone = true;
                    side = 3 - side;
                    continue;
                }
                out[n] = .{ .p = some[i.*], .side = side };
                n += 1;
                i.* += 1;
                if (!alone) side = 3 - side;
            }
        }
        return n;
    }

    /// Las dos listas de imágenes de las que puede salir algo.
    fn choose(d: *Decoder, s: *Slice, picture: *Picture) Failure!void {
        d.numbers(d.frame);
        const lists: usize = if (s.kind == .b) 2 else 1;
        var all: [2][64]Ref = undefined;
        for (0..lists) |l| {
            const own = &all[l];
            const n = d.line(s, picture, if (s.kind == .p) .recent else if (l == 0) .before else .after, own);
            // Si las dos salen iguales, en la segunda se cambian las primeras.
            if (l == 1 and n > 1) {
                for (all[0][0..n], own[0..n]) |x, y| {
                    if (!x.same(y)) break;
                } else std.mem.swap(Ref, &own[0], &own[1]);
            }
            const other: Ref = .{ .p = d.last orelse picture, .side = s.side };
            for (&s.lists[l], 0..) |*o, i| o.* = if (i < n) own[i] else if (n > 0) own[0] else other;
        }
        // Y los cambios que pide el trozo. Los campos se cuentan de dos en dos.
        const b = &s.bits;
        const twice: u1 = @intFromBool(s.side != 0);
        const many = @as(i32, 1) << d.current.?.frame_bits << twice;
        const now = d.frame << twice | twice;
        for (0..lists) |l| {
            if (!b.flag()) continue;
            var guess = now;
            var at: usize = 0;
            while (true) {
                const what = try b.below(3);
                if (what == 3) break;
                if (at >= s.counts[l]) return error.Damaged;
                const n = b.number();
                var number: i32 = @intCast(n);
                if (what < 2) {
                    const step: i32 = @intCast(@min(n, @as(u32, @intCast(many)) - 1) + 1);
                    guess = @mod(if (what == 0) guess - step else guess + step, many);
                    number = if (guess > now) guess - many else guess;
                }
                const own = d.named(s.side, number, what == 2) orelse {
                    // No está: se queda la que hubiera.
                    at += 1;
                    continue;
                };
                const list = &s.lists[l];
                var hand = own;
                for (at..s.counts[l]) |i| {
                    std.mem.swap(Ref, &hand, &list[i]);
                    if (hand.same(own)) break;
                }
                at += 1;
            }
        }
    }

    /// La que tiene ese número. En los campos, el último bit dice si es del mismo lado.
    fn named(d: *Decoder, side: u2, number: i32, long: bool) ?Ref {
        const which: u2 = if (side == 0) 0 else if (number & 1 == 1) side else 3 - side;
        const own = if (side == 0) number else number >> 1;
        for (d.pool.items) |p| {
            const mask = if (long) p.long else p.short;
            if ((if (long) p.place else p.number) != own or p == d.picture and which == side) continue;
            if (if (side == 0) mask == 3 else mask & which != 0) return .{ .p = p, .side = which };
        }
        return null;
    }

    /// Cuánto toca a cada imagen según lo lejos que está en el tiempo.
    fn times(s: *Slice, picture: *Picture) void {
        for (0..if (s.mixed) @as(usize, 3) else 1) |k| {
            const side: u2 = @intCast(k);
            const now = (Ref{ .p = picture, .side = if (k == 0) s.side else side }).time();
            const twice: u1 = @intFromBool(k > 0);
            for (0..@min(s.counts[0] << twice, 32)) |i| {
                const one = s.ref(side, 0, i);
                for (0..@min(s.counts[1] << twice, 32)) |j| {
                    const two = s.ref(side, 1, j);
                    const part = share(now, one, two);
                    if (j == 0) s.parts[k][i] = part;
                    const by = if (part) |p| p >> 2 else 32;
                    s.shares[k][i][j] = if (one.long() or two.long() or by < -64 or by > 128) 32 else by;
                }
            }
        }
    }

    fn share(now: i32, one: Ref, two: Ref) ?i32 {
        const all = std.math.clamp(two.time() -% one.time(), -128, 127);
        if (all == 0 or one.long()) return null;
        const own = std.math.clamp(now -% one.time(), -128, 127);
        const half: i32 = @intCast(@abs(@divTrunc(all, 2)));
        const each = @divTrunc(16384 + half, all);
        return std.math.clamp((own * each + 32) >> 6, -1024, 1023);
    }

    fn slide(d: *Decoder) void {
        d.numbers(d.frame);
        const most = d.current.?.most_refs;
        while (true) {
            var n: usize = 0;
            var oldest: ?*Picture = null;
            for (d.pool.items) |p| {
                if (!p.kept()) continue;
                n += 1;
                if (p.short != 0 and (oldest == null or p.number < oldest.?.number)) oldest = p;
            }
            if (n < most) return;
            if (oldest) |p| p.short = 0 else return d.forget();
        }
    }

    /// Guarda un campo, o los dos, en el puesto `index`. Quien lo tuviera lo pierde.
    fn hold(d: *Decoder, r: Ref, index: i32) void {
        for (d.pool.items) |p| if (p != r.p and p.place == index) {
            p.long = 0;
        };
        if (r.p.place != index) r.p.long = 0;
        r.p.place = index;
        r.p.short &= ~r.bits();
        r.p.long |= r.bits();
    }

    /// Tapa lo que falte, suaviza y decide cuáles se guardan.
    fn finish(d: *Decoder) Failure!void {
        const p = d.picture.?;
        if (d.done < d.many) d.patch(p);
        if (d.current.?.ten) soften(10, d, p) else soften(8, d, p);
        if (d.used) {
            d.before.frame = d.frame;
            d.mark(p);
        }
        p.ready = true;
        if (d.side != 0) {
            p.have |= d.side;
            p.order = if (p.have == 3) @min(p.times[0], p.times[1]) else p.times[d.side - 1];
        }
        d.last = p;
        d.half = if (p.have == 3) null else p;
        d.picture = null;
    }

    fn mark(d: *Decoder, p: *Picture) void {
        const own: Ref = .{ .p = p, .side = d.side };
        if (d.fresh) {
            if (d.for_long) d.hold(own, 0) else p.short = own.bits();
            return;
        }
        if (d.sliding) {
            // El segundo campo va con el primero.
            if (p.short == 0) d.slide();
            p.short |= own.bits();
            return;
        }
        d.numbers(d.frame);
        const twice: u1 = @intFromBool(d.side != 0);
        const now = d.frame << twice | twice;
        var holds = false;
        for (d.orders[0..d.order_count]) |o| {
            const index: i32 = @intCast(o[1]);
            switch (o[0]) {
                1, 3 => {
                    const which = d.named(d.side, now -% index -% 1, false) orelse continue;
                    which.p.short &= ~which.bits();
                    if (o[0] == 3) d.hold(which, @intCast(o[2]));
                },
                2 => if (d.named(d.side, index, true)) |which| {
                    which.p.long &= ~which.bits();
                },
                4 => for (d.pool.items) |q| if (q.place >= index) {
                    q.long = 0;
                },
                5 => {
                    d.forget();
                    const from = own.time();
                    for (&p.times) |*t| t.* -%= from;
                    p.order = 0;
                    p.frame = 0;
                    d.before = .{ .low = if (d.side == 2) 0 else p.times[0] };
                },
                else => {
                    d.hold(own, index);
                    holds = true;
                },
            }
        }
        if (!holds) p.short |= own.bits();
        // Un archivo dañado podría guardarlas todas.
        var n: usize = 0;
        for (d.pool.items) |q| n += @intFromBool(q.kept());
        if (n > d.current.?.most_refs) {
            const saved = [2]u2{ p.short, p.long };
            p.short = 0;
            p.long = 0;
            d.slide();
            p.short, p.long = saved;
        }
    }

    fn patch(d: *Decoder, p: *Picture) void {
        const grain: usize = if (d.current.?.ten) 2 else 1;
        const from = if (d.last) |l| (if (l == p) null else l) else null;
        for (d.blocks[d.base..][0..d.many], 0..) |*b, i| {
            if (b.slice != none) continue;
            const x = i % d.wide;
            const y = i / d.wide;
            for (&p.planes, 0..) |*all, k| {
                const plane = &Picture.field(u8, all.*, d.side);
                const n: usize = if (k == 0) 16 else 8;
                for (0..n) |j| {
                    const at = (y * n + j) * plane.stride + x * n * grain;
                    // La hoja ya está en gris; si es usada, queda lo que hubiera.
                    if (from) |l| @memcpy(plane.data[at..][0 .. n * grain], Picture.field(u8, l.planes[k], d.side).data[at..][0 .. n * grain]);
                }
            }
        }
    }
};

// ---------------------------------------------------------------- junturas

fn soften(comptime depth: comptime_int, d: *Decoder, p: *Picture) void {
    const S = Soften(depth);
    for (d.softs.items) |s| {
        if (s.off != 1) break;
    } else return;
    var w: S = .{ .d = d, .p = p, .more = d.current.?.more(), .wide = d.wide };
    for (&w.views, 0..) |*v, side| {
        v.* = p.of(S.T);
        for (v) |*plane| plane.* = Picture.field(S.T, plane.*, @intCast(side));
    }
    w.pairs = d.current.?.mixed and d.side == 0;
    const lines = d.many / d.wide >> @intFromBool(w.pairs);
    for (d.rows[0..lines]) |*r| r.* = .init(0);
    crew.run(lines, @as(*const S, &w), S.row);
}

fn Soften(comptime depth: comptime_int) type {
    return struct {
        d: *Decoder,
        p: *const Picture,
        more: i32,
        wide: usize,
        /// La imagen entera y cada campo.
        views: [3][3]Plane(T) = undefined,
        /// Los cuadros van por parejas.
        pairs: bool = false,

        const P = Pixels(depth);
        const T = P.T;
        const W = @This();

        /// Una fila de cuadros, o de parejas. Va detrás de la de encima, a la que le cambia
        /// los últimos puntos.
        fn row(w: *const W, y: usize) void {
            const d = w.d;
            for (0..w.wide) |x| {
                if (y > 0) _ = crew.past(&d.rows[y - 1], @min(x + 1, w.wide - 1));
                if (w.pairs) {
                    for ([2]usize{ 2 * y, 2 * y + 1 }) |own| {
                        const at = own * w.wide + x;
                        if (w.p.woven[at]) w.block(at, x, y, @intCast(1 + (own & 1))) else w.block(at, x, own, 0);
                    }
                } else w.block(d.base + y * w.wide + x, x, y, d.side);
                crew.tell(&d.rows[y], x + 1, w.wide);
            }
        }

        /// El cuadro `i`, que está en `(x, y)` de la imagen entera o de su campo.
        fn block(w: *const W, i: usize, x: usize, y: usize, side: u2) void {
            const d = w.d;
            const b = &d.blocks[i];
            if (b.slice == none) return;
            const soft = &d.softs.items[b.slice];
            if (soft.off == 1) return;
            const planes = &w.views[side];
            const mixed = d.current.?.mixed and d.side == 0;
            // Entre dos filas de un campo hay el doble de distancia.
            const reach: u32 = if (side == 0) 4 else 2;
            const calm = b.coded == 0;
            // De izquierda a derecha y luego de arriba abajo.
            for (0..2) |way| {
                for (0..4) |edge| {
                    if (edge & 1 == 1 and b.wide_turn) continue;
                    var forces: [4]u8 = undefined;
                    var from = i;
                    // Un lado va por campos y el otro no.
                    var unlike = false;
                    if (edge == 0) {
                        if (if (way == 0) x == 0 else y == 0) continue;
                        from = if (way == 0) i - 1 else i - w.wide;
                        if (mixed) {
                            const above = (i / w.wide & ~@as(usize, 1)) * w.wide + x;
                            unlike = w.p.woven[if (way == 0) from else if (side != 0 or i == above) above - w.wide else i] != (side != 0);
                            if (way == 1 and side != 0) from = if (unlike) above - w.wide else i - 2 * w.wide;
                        }
                        const q = &d.blocks[from];
                        if (q.slice == none or soft.off == 2 and q.slice != b.slice) continue;
                        if (unlike and way == 0) {
                            w.beside(i, x, y, side);
                            continue;
                        }
                        if (unlike and side == 0) {
                            // Encima hay dos campos: cada uno con sus filas.
                            for (0..2) |k| {
                                w.across(b, &d.blocks[i - (2 - k) * w.wide], &forces);
                                w.seams(b, d.blocks[i - (2 - k) * w.wide].quality, &forces, soft, .{
                                    w.views[0][0].at(x * 16, y * 16 + k),
                                    w.views[0][1].at(x * 8, y * 8 + k),
                                    w.views[0][2].at(x * 8, y * 8 + k),
                                }, 1, 2, true);
                            }
                            continue;
                        }
                    }
                    const q = &d.blocks[from];
                    if (unlike) {
                        w.across(b, q, &forces);
                    } else if (b.still() or q.still()) {
                        forces = @splat(if (edge == 0 and (way == 0 or side == 0)) 4 else 3);
                    } else {
                        if (edge > 0 and calm and w.whole(i)) break;
                        for (&forces, 0..) |*f, k| {
                            const at = if (way == 0) k * 4 + edge else edge * 4 + k;
                            const back = if (way == 0) (if (edge == 0) k * 4 + 3 else at - 1) else if (edge == 0) 12 + k else at - 4;
                            f.* = if (b.coded >> @intCast(at) & 1 == 1 or q.coded >> @intCast(back) & 1 == 1) 2 else @intFromBool(w.apart(i, at, from, back, reach));
                        }
                    }
                    const u = if (way == 0) edge * 4 else 0;
                    const v = if (way == 1) edge * 4 else 0;
                    w.seams(b, q.quality, &forces, soft, .{
                        planes[0].at(x * 16 + u, y * 16 + v),
                        planes[1].at(x * 8 + u / 2, y * 8 + v / 2),
                        planes[2].at(x * 8 + u / 2, y * 8 + v / 2),
                    }, way, if (side == 0) 1 else 2, edge & 1 == 0);
                }
            }
        }

        /// Las fuerzas entre dos cuadros, uno encima de otro, si solo uno va por campos.
        fn across(_: *const W, b: *const Block, q: *const Block, forces: *[4]u8) void {
            for (forces, 0..) |*f, k| {
                f.* = if (b.still() or q.still()) 3 else if (b.coded >> @intCast(k) & 1 == 1 or q.coded >> @intCast(12 + k) & 1 == 1) 2 else 1;
            }
        }

        /// Una juntura de lado a lado en la luz y, si toca, en el color. `lines` es cada cuántas
        /// filas va la siguiente.
        fn seams(w: *const W, b: *const Block, other: i32, forces: *const [4]u8, soft: *const Soft, at: [3][*]T, way: usize, lines: usize, color: bool) void {
            if (@as(u32, @bitCast(forces.*)) == 0) return;
            const all = &w.views[0];
            for (at, 0..) |to, k| {
                if (k > 0 and !color) return;
                const stride = all[k].stride * lines;
                P.seam(to, if (way == 0) 1 else stride, if (way == 0) stride else 1, if (k == 0) 4 else 2, forces, w.mean(b, other, soft, k), soft.plus, k > 0);
            }
        }

        fn mean(w: *const W, b: *const Block, other: i32, soft: *const Soft, k: usize) i32 {
            if (k == 0) return ((@as(i32, b.quality) + other + 1) >> 1) - w.more;
            const plus = soft.color[k - 1];
            return ((colorQuality(b.quality + plus, w.more) + colorQuality(other + plus, w.more) + 1) >> 1) - w.more;
        }

        /// La juntura de la izquierda cuando solo uno de los dos va por campos: cada fila toca
        /// a un cuadro distinto.
        fn beside(w: *const W, i: usize, x: usize, y: usize, side: u2) void {
            const d = w.d;
            const b = &d.blocks[i];
            const soft = &d.softs.items[b.slice];
            const from = i / w.wide;
            const pair = (from & ~@as(usize, 1)) * w.wide + x - 1;
            for (&w.views[side], 0..) |*plane, k| {
                const by: u1 = @intFromBool(k > 0);
                const tall = @as(usize, 16) >> by;
                const four: u2 = 2 - @as(u2, by);
                for (0..tall) |line| {
                    // Qué fila de la pareja es, y de quién es a la izquierda.
                    const at = if (side == 0) line + (from & 1) * tall else 2 * line + side - 1;
                    const low = if (side == 0) at & 1 else at / tall;
                    const back = (if (side == 0) at >> 1 else at % tall) >> four;
                    const q = &d.blocks[pair + low * w.wide];
                    var forces: [4]u8 = @splat(0);
                    forces[0] = if (b.still() or q.still()) 4 else if (b.coded >> @intCast((line >> four) * 4) & 1 == 1 or q.coded >> @intCast(back * 4 + 3) & 1 == 1) 2 else 1;
                    P.seam(plane.at(x * tall, y * tall + line), 1, plane.stride, 1, &forces, w.mean(b, q.quality, soft, k), soft.plus, k > 0);
                }
            }
        }

        /// Dónde empieza el cuadro `i` en las listas de `n` por cuadro y fila.
        fn start(w: *const W, i: usize, n: usize) usize {
            return i / w.wide * n * w.wide * n + i % w.wide * n;
        }

        /// Si todo el cuadro se movió a una. Los que se saltan casi siempre.
        fn whole(w: *const W, i: usize) bool {
            for (0..2) |l| {
                const moves = w.p.moves[l][w.start(i, 4)..];
                const ids = w.p.ids[l][w.start(i, 2)..];
                for (0..4) |j| for (0..4) |k| {
                    if (!std.mem.eql(i16, &moves[j * w.wide * 4 + k], &moves[0])) return false;
                };
                if (ids[1] != ids[0] or ids[w.wide * 2] != ids[0] or ids[w.wide * 2 + 1] != ids[0]) return false;
            }
            return true;
        }

        /// Si dos 4x4 salieron de imágenes distintas o se movieron distinto.
        fn apart(w: *const W, i: usize, x: usize, j: usize, y: usize, reach: u32) bool {
            const wide = w.wide;
            const at = [2]usize{ w.start(i, 4) + (x >> 2) * wide * 4 + (x & 3), w.start(j, 4) + (y >> 2) * wide * 4 + (y & 3) };
            const eight = [2]usize{ w.start(i, 2) + (x >> 3) * wide * 2 + (x >> 1 & 1), w.start(j, 2) + (y >> 3) * wide * 2 + (y >> 1 & 1) };
            const p = w.p;
            const a = [2]i32{ p.ids[0][eight[0]], p.ids[1][eight[0]] };
            const b = [2]i32{ p.ids[0][eight[1]], p.ids[1][eight[1]] };
            const straight = a[0] == b[0] and a[1] == b[1];
            const crossed = a[0] == b[1] and a[1] == b[0];
            if (!straight and !crossed) return true;
            const m = [2]Move{ p.moves[0][at[0]], p.moves[1][at[0]] };
            const n = [2]Move{ p.moves[0][at[1]], p.moves[1][at[1]] };
            if (straight and !far(m[0], n[0], reach) and !far(m[1], n[1], reach)) return false;
            if (crossed and !far(m[0], n[1], reach) and !far(m[1], n[0], reach)) return false;
            return true;
        }
    };
}

fn far(a: Move, b: Move, reach: u32) bool {
    return @abs(@as(i32, a[0]) - b[0]) >= 4 or @abs(@as(i32, a[1]) - b[1]) >= reach;
}

// ------------------------------------------------------- cuadro a cuadro

pub const Part = struct { x: u8, y: u8, w: u8, h: u8 };

/// Las tres maneras de partir un cuadro que no sea en cuartos: entero, en dos filas o en dos
/// columnas; y las cuatro de partir un cuarto.
pub const halves = [3][]const Part{
    &.{.{ .x = 0, .y = 0, .w = 4, .h = 4 }},
    &.{ .{ .x = 0, .y = 0, .w = 4, .h = 2 }, .{ .x = 0, .y = 2, .w = 4, .h = 2 } },
    &.{ .{ .x = 0, .y = 0, .w = 2, .h = 4 }, .{ .x = 2, .y = 0, .w = 2, .h = 4 } },
};
const quarters = [4][]const Part{
    &.{.{ .x = 0, .y = 0, .w = 2, .h = 2 }},
    &.{ .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .{ .x = 0, .y = 1, .w = 2, .h = 1 } },
    &.{ .{ .x = 0, .y = 0, .w = 1, .h = 2 }, .{ .x = 1, .y = 0, .w = 1, .h = 2 } },
    &.{ .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ .x = 1, .y = 0, .w = 1, .h = 1 }, .{ .x = 0, .y = 1, .w = 1, .h = 1 }, .{ .x = 1, .y = 1, .w = 1, .h = 1 } },
};
/// Cómo se parte cada clase de cuadro de dos listas, y de cuál sale cada parte.
const pairs = [22][3]u8{
    .{ 0, 0, 0 },
    .{ 0, 1, 0 },
    .{ 0, 2, 0 },
    .{ 0, 3, 0 },
    .{ 1, 1, 1 },
    .{ 2, 1, 1 },
    .{ 1, 2, 2 },
    .{ 2, 2, 2 },
    .{ 1, 1, 2 },
    .{ 2, 1, 2 },
    .{ 1, 2, 1 },
    .{ 2, 2, 1 },
    .{ 1, 1, 3 },
    .{ 2, 1, 3 },
    .{ 1, 2, 3 },
    .{ 2, 2, 3 },
    .{ 1, 3, 1 },
    .{ 2, 3, 1 },
    .{ 1, 3, 2 },
    .{ 2, 3, 2 },
    .{ 1, 3, 3 },
    .{ 2, 3, 3 },
};
const fourths = [13][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 1 }, .{ 2, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 1, 3 }, .{ 2, 3 }, .{ 3, 1 }, .{ 3, 2 }, .{ 3, 3 } };

fn middle(a: i16, b: i16, c: i16) i16 {
    return @max(@min(a, b), @min(@max(a, b), c));
}

fn Work(comptime counted: bool, comptime depth: comptime_int) type {
    return struct {
        const P = Pixels(depth);
        const T = P.T;
        const more = 6 * (depth - 8);

        d: *Decoder,
        s: *Slice,
        p: *Picture,
        /// La imagen entera y cada campo, y de ellos en cuál se pinta este cuadro.
        views: [3][3]Plane(T) = undefined,
        planes: [3]Plane(T) = undefined,
        /// Qué cuadro es, su fila en las listas y su fila en lo que se pinta.
        i: usize = 0,
        x: usize = 0,
        y: usize = 0,
        v: usize = 0,
        /// De qué campo es, si va por campos.
        side: u2 = 0,
        b: *Block = undefined,
        /// Los cuadros de alrededor que son del mismo trozo.
        left: ?*const Block = null,
        up: ?*const Block = null,
        right: ?*const Block = null,
        corner: ?*const Block = null,
        /// Dónde está lo de la izquierda de cada fila de 4x4, y lo de encima.
        beside: [4]Cell = undefined,
        above: usize = 0,
        across: usize = 0,
        diagonal: Cell = undefined,
        /// El último cambio de calidad no fue cero.
        changed: bool = false,
        near: Near = .{},
        values: Values = .{},
        turns: [24][16]i32 align(32) = @splat(@splat(0)),
        /// Este cuadro no lleva transformada.
        bare: bool = false,
        /// Hacia dónde se copió la luz, si se adivinó el cuadro entero.
        whole: pixels.Way = .none,
        /// Cuántos valores hay en cada bloque, contando la media.
        full: [24]u8 = @splat(0),

        const W = @This();
        const Bad = entropy.Damaged;
        /// Una fila de 4x4 de un cuadro.
        const Cell = struct { i: usize, row: usize };

        fn init(d: *Decoder, s: *Slice, p: *Picture) W {
            var w: W = .{ .d = d, .s = s, .p = p, .side = s.side };
            for (&w.views, 0..) |*v, side| {
                v.* = p.of(T);
                for (v) |*plane| plane.* = Picture.field(T, plane.*, @intCast(side));
            }
            return w;
        }

        /// Por parejas de cuadros, uno encima de otro, que van los dos por campos o ninguno.
        fn runPairs(w: *W, first: usize) Bad!void {
            const s = w.s;
            const b = &s.bits;
            const wide = w.d.wide;
            const moves = s.kind != .i;
            var skip: usize = 0;
            var known = false;
            var k = first / 2;
            while (true) : (k += 1) {
                if (k * 2 >= w.d.many) return error.Damaged;
                const top = k / wide * 2 * wide + k % wide;
                const low = top + wide;
                if (w.d.blocks[top].slice != none) return error.Damaged;
                w.d.done += 2;
                if (counted and s.counter.over()) return error.Damaged;
                // Si no se dice cómo va, va como la de al lado o la de encima.
                w.side = @intFromBool(w.like(top));
                var skipped: [2]bool = @splat(false);
                if (counted) {
                    if (moves) {
                        w.place(top);
                        skipped[0] = w.skipFlag();
                    }
                    if (skipped[0]) {
                        // Cómo va la pareja no se sabe hasta ver si el de abajo también se salta.
                        w.b.sort = .skipped;
                        w.place(low);
                        skipped[1] = w.skipFlag();
                        w.b.* = .{};
                    }
                    if (!skipped[1]) w.side = @intFromBool(w.fieldFlag(top));
                    w.place(top);
                    if (skipped[0]) try w.passed() else try w.block();
                    w.place(low);
                    if (moves and !skipped[0]) skipped[1] = w.skipFlag();
                    if (skipped[1]) try w.passed() else try w.block();
                    if (s.counter.last()) return;
                    continue;
                }
                for ([2]usize{ top, low }, 0..) |i, at| {
                    if (moves and !known) {
                        skip = b.number();
                        known = true;
                    }
                    if (skip > 0) {
                        skip -= 1;
                        if (at == 0 and skip == 0) w.side = @intFromBool(b.flag());
                        skipped[at] = true;
                        w.place(i);
                        try w.passed();
                        continue;
                    }
                    known = false;
                    if (at == 0) w.side = @intFromBool(b.flag());
                    w.place(i);
                    try w.block();
                    if (b.at > b.end + 8) return error.Damaged;
                }
                if (skip == 0 and !b.more()) return;
            }
        }

        /// Si la pareja `top` va por campos, por lo que hacen las de su trozo.
        fn like(w: *const W, top: usize) bool {
            const d = w.d;
            if (top % d.wide > 0 and d.blocks[top - 1].slice == w.s.number) return w.p.woven[top - 1];
            return top >= 2 * d.wide and d.blocks[top - 2 * d.wide].slice == w.s.number and w.p.woven[top - 2 * d.wide];
        }

        fn fieldFlag(w: *W, top: usize) bool {
            const d = w.d;
            var by: usize = 70;
            if (top % d.wide > 0 and d.blocks[top - 1].slice == w.s.number) by += @intFromBool(w.p.woven[top - 1]);
            if (top >= 2 * d.wide and d.blocks[top - 2 * d.wide].slice == w.s.number) by += @intFromBool(w.p.woven[top - 2 * d.wide]);
            return w.s.counter.bit(by) == 1;
        }

        fn run(w: *W, first: usize) Bad!void {
            if (w.s.mixed) return w.runPairs(first);
            const s = w.s;
            const b = &s.bits;
            var i = first;
            var skip: usize = 0;
            var known = false;
            while (true) : (i += 1) {
                if (i >= w.d.many) return error.Damaged;
                if (w.d.blocks[w.d.base + i].slice != none) return error.Damaged;
                w.place(w.d.base + i);
                w.d.done += 1;
                var end = false;
                if (counted) {
                    if (s.counter.over()) return error.Damaged;
                    if (s.kind != .i and w.skipFlag()) try w.passed() else try w.block();
                    end = s.counter.last();
                } else {
                    if (s.kind != .i and !known) {
                        skip = b.number();
                        known = true;
                    }
                    if (skip > 0) {
                        skip -= 1;
                        try w.passed();
                        if (skip == 0 and !b.more()) end = true;
                        // Tras el último saltado viene uno que no lo está.
                    } else {
                        known = false;
                        try w.block();
                        end = !b.more();
                        if (b.at > b.end + 8) return error.Damaged;
                    }
                }
                if (end) return;
            }
        }

        /// Se pone en el cuadro `i` y busca a sus vecinos.
        fn place(w: *W, i: usize) void {
            const d = w.d;
            const wide = d.wide;
            w.i = i;
            w.x = i % wide;
            w.y = i / wide;
            w.b = &d.blocks[i];
            const own = w.s.number;
            const same = struct {
                fn same(all: []const Block, at: usize, n: u16) ?*const Block {
                    return if (all[at].slice == n) &all[at] else null;
                }
            }.same;
            // Cuántas filas de cuadros hay hasta el de encima, y si lo hay.
            var over: usize = 1;
            var first = i < d.base + wide;
            var last = w.x + 1 == wide;
            w.near.odd = false;
            for (&w.beside, 0..) |*c, r| c.* = .{ .i = i -% 1, .row = r };
            if (w.s.mixed) {
                const low = w.y & 1;
                const field = w.side != 0;
                w.p.woven[i] = field;
                if (field) w.side = @intCast(1 + low);
                w.v = if (field) w.y >> 1 else w.y;
                first = w.y < 2 and (field or low == 0);
                if (!field and low == 1) last = true;
                // El de abajo mira al de abajo de la pareja de encima; el de arriba, si va por
                // campos, a su campo.
                if (field) over = if (low == 1 or !first and w.p.woven[i - 2 * wide]) 2 else 1;
            } else w.v = (i - d.base) / wide;
            w.planes = w.views[w.side];
            w.above = i -% over * wide;
            w.across = w.above +% 1;
            if (w.s.mixed and w.side == 1 and !first and !last) w.across = i + 1 - if (w.p.woven[i + 1 - 2 * wide]) 2 * wide else wide;
            w.diagonal = .{ .i = w.above -% 1, .row = 3 };
            if (w.s.mixed and w.x > 0) w.pairBeside(first);
            w.left = if (w.x > 0) same(d.blocks, w.beside[0].i, own) else null;
            w.up = if (!first) same(d.blocks, w.above, own) else null;
            w.right = if (!first and !last) same(d.blocks, w.across, own) else null;
            w.corner = if (w.x > 0 and !first) same(d.blocks, w.diagonal.i, own) else null;
            w.b.* = .{ .slice = own };
            d.counts[i] = @splat(0);
            d.modes[i] = @splat(2);
        }

        /// Lo que hay a la izquierda cuando los cuadros van mezclados: si uno de los dos va por
        /// campos y el otro no, sus filas no casan.
        fn pairBeside(w: *W, first: bool) void {
            const wide = w.d.wide;
            const low = w.y & 1;
            const pair = w.i - low * wide - 1;
            const field = w.side != 0;
            if (!first) {
                // El de la esquina puede ir distinto que el de encima.
                if (field) w.diagonal.i = if (low == 1 or !w.p.woven[pair - 2 * wide]) pair - wide else pair - 2 * wide;
            }
            if (w.p.woven[pair] == field) return;
            w.near.odd = true;
            for (&w.beside, 0..) |*c, r| {
                c.* = if (field) .{ .i = pair + (r >> 1) * wide, .row = (r & 1) * 2 } else .{ .i = pair, .row = low * 2 + (r >> 1) };
            }
            // En medio de la pareja, la esquina es de una fila impar.
            if (!field and low == 1) w.diagonal = .{ .i = pair + wide, .row = 1 };
        }

        /// Lo de arriba a la izquierda de la fila de 4x4 `r`, si no casan.
        fn slanted(w: *const W, r: usize) Cell {
            const pair = w.i - (w.y & 1) * w.d.wide - 1;
            const line = r * 4 - 1;
            if (w.side != 0) return .{ .i = pair + (line >> 3) * w.d.wide, .row = (line * 2 & 15) >> 2 };
            return .{ .i = pair + w.d.wide, .row = (line + (w.y & 1) * 16) >> 3 };
        }

        fn skipFlag(w: *W) bool {
            const base: usize = if (w.s.kind == .p) 11 else 24;
            var by: usize = 0;
            if (w.left) |l| by += @intFromBool(l.sort != .skipped);
            if (w.up) |u| by += @intFromBool(u.sort != .skipped);
            return w.s.counter.bit(base + by) == 1;
        }

        /// Un cuadro del que no viene nada.
        fn passed(w: *W) Bad!void {
            w.b.sort = .skipped;
            w.b.quality = @intCast(w.s.quality);
            w.changed = false;
            w.surround();
            if (w.s.kind == .p) {
                w.near.set(0, halves[0][0], 0, w.near.drift());
            } else w.direct(15);
            w.keep();
            w.compensate();
        }

        // -------------------------------------------- qué clase de cuadro

        fn block(w: *W) Bad!void {
            const s = w.s;
            const b = w.b;
            var kind: usize = undefined;
            if (counted) {
                kind = switch (s.kind) {
                    .i => blk: {
                        var by: usize = 0;
                        if (w.left) |l| by += @intFromBool(l.sort != .small and l.sort != .eight);
                        if (w.up) |u| by += @intFromBool(u.sort != .small and u.sort != .eight);
                        break :blk w.stillKind(3 + by, true);
                    },
                    .p => w.firstKind(),
                    .b => w.pairKind(),
                };
            } else kind = s.bits.number();
            const moving: usize = switch (s.kind) {
                .i => 0,
                .p => 5,
                .b => 23,
            };
            if (kind >= moving) {
                kind -= moving;
                if (kind == 25) return w.raw();
                if (kind > 25) return error.Damaged;
                return w.stay(kind);
            }
            var small = true;
            b.sort = .moved;
            w.surround();
            if (s.kind == .b and kind == 0) {
                b.sort = .direct;
                w.direct(15);
                small = s.series.corners;
            } else if (s.kind == .p and kind >= 3 or s.kind == .b and kind == 22) {
                small = try w.inFour(kind == 4);
            } else {
                const how: [3]u8 = if (s.kind == .p) .{ @intCast(kind), 1, 1 } else pairs[kind];
                try w.inTwo(halves[how[0]], how[1..3].*);
            }
            w.keep();
            const what = try w.pattern(false);
            b.luma = @intCast(what & 15);
            b.chroma = @intCast(what >> 4);
            if (b.luma != 0 and s.look.wide_turn and small) b.wide_turn = w.turnFlag();
            w.compensate();
            try w.rest();
        }

        fn stillKind(w: *W, first: usize, own: bool) usize {
            const c = &w.s.counter;
            // En las imágenes que dependen de otras hay menos contadores para esto.
            const at: [5]usize = if (own) .{ 6, 7, 8, 9, 10 } else .{ first + 1, first + 2, first + 2, first + 3, first + 3 };
            if (c.bit(first) == 0) return 0;
            if (c.last()) return 25;
            var kind: usize = 1;
            if (c.bit(at[0]) == 1) kind += 12;
            if (c.bit(at[1]) == 1) kind += 4 + 4 * @as(usize, c.bit(at[2]));
            kind += 2 * @as(usize, c.bit(at[3]));
            return kind + c.bit(at[4]);
        }

        fn firstKind(w: *W) usize {
            const c = &w.s.counter;
            if (c.bit(14) == 1) return 5 + w.stillKind(17, false);
            if (c.bit(15) == 0) return 3 * @as(usize, c.bit(16));
            return 2 - @as(usize, c.bit(17));
        }

        fn pairKind(w: *W) usize {
            const c = &w.s.counter;
            var by: usize = 0;
            if (w.left) |l| by += @intFromBool(l.sort != .skipped and l.sort != .direct);
            if (w.up) |u| by += @intFromBool(u.sort != .skipped and u.sort != .direct);
            if (c.bit(27 + by) == 0) return 0;
            if (c.bit(30) == 0) return 1 + @as(usize, c.bit(32));
            var v: usize = c.bit(31);
            for (0..3) |_| v = v << 1 | c.bit(32);
            return switch (v) {
                0...7 => v + 3,
                13 => 23 + w.stillKind(32, false),
                14 => 11,
                15 => 22,
                else => (v << 1 | c.bit(32)) - 4,
            };
        }

        fn turnFlag(w: *W) bool {
            if (!counted) return w.s.bits.flag();
            var by: usize = 399;
            if (w.left) |l| by += @intFromBool(l.wide_turn);
            if (w.up) |u| by += @intFromBool(u.wide_turn);
            return w.s.counter.bit(by) == 1;
        }

        fn pattern(w: *W, stays: bool) Bad!usize {
            if (!counted) return codes.patterns[@intFromBool(!stays)][try w.s.bits.below(47)];
            const c = &w.s.counter;
            const full: u8 = 15;
            var a: u8 = full;
            if (w.left != null) for ([2]u3{ 1, 3 }, [2]usize{ 0, 2 }) |to, r| {
                const side = w.beside[r];
                const one = w.d.blocks[side.i].luma >> @intCast((side.row >> 1) * 2 + 1) & 1;
                a = a & ~(@as(u8, 1) << to) | one << to;
            };
            const u = if (w.up) |u| u.luma else full;
            var out: usize = 0;
            for (0..4) |i| {
                const beside = if (i & 1 == 1) out >> @intCast(i - 1) & 1 else a >> @intCast(i + 1) & 1;
                const above = if (i & 2 == 2) out >> @intCast(i - 2) & 1 else u >> @intCast(i + 2) & 1;
                const by = 73 + (1 - beside) + 2 * (1 - above);
                out |= @as(usize, c.bit(by)) << @intCast(i);
            }
            const near = [2]u8{ if (w.left) |l| l.chroma else 0, if (w.up) |q| q.chroma else 0 };
            if (c.bit(77 + @as(usize, @intFromBool(near[0] != 0)) + 2 * @as(usize, @intFromBool(near[1] != 0))) == 0) return out;
            const two = c.bit(81 + @as(usize, @intFromBool(near[0] == 2)) + 2 * @as(usize, @intFromBool(near[1] == 2)));
            return out | (1 + @as(usize, two)) << 4;
        }

        fn change(w: *W) Bad!void {
            const s = w.s;
            var by: i32 = undefined;
            if (counted) {
                var n: i32 = 0;
                var at: usize = 60 + @as(usize, @intFromBool(w.changed));
                while (s.counter.bit(at) == 1) {
                    at = 62 + @as(usize, @intFromBool(n > 0));
                    n += 1;
                    if (n > 104) return error.Damaged;
                }
                by = if (n & 1 == 1) (n + 1) >> 1 else -(n >> 1);
            } else by = s.bits.signed();
            if (@abs(by) > 52) return error.Damaged;
            w.changed = by != 0;
            s.quality = @mod(s.quality + by + 52 + more, 52 + more);
        }

        // --------------------------------------- cuadros que no se mueven

        /// Los puntos, tal cual.
        fn raw(w: *W) Bad!void {
            const s = w.s;
            const data = s.bits.data;
            const at = if (counted) s.counter.place() else (s.bits.at + 7) / 8;
            const size = 384 * depth / 8;
            if (at + size > data.len - entropy.spare) return error.Damaged;
            var bits = Bits.init(data);
            bits.at = at * 8;
            for (&w.planes, 0..) |*plane, k| {
                const n: usize = if (k == 0) 16 else 8;
                for (0..n) |j| {
                    for (plane.at(w.x * n, w.v * n + j)[0..n]) |*o| o.* = @intCast(bits.get(depth));
                }
            }
            if (counted) s.counter.start(data, at + size) else s.bits.at = (at + size) * 8;
            w.b.sort = .raw;
            w.b.luma = 15;
            w.b.chroma = 2;
            w.b.means = 7;
            w.b.coded = 0xFFFF;
            w.b.quality = more;
            w.changed = false;
            w.d.counts[w.i] = @splat(16);
        }

        /// Un vecino del que se puede copiar.
        fn usable(w: *const W, q: ?*const Block) bool {
            const o = q orelse return false;
            return !w.s.look.closed or o.still();
        }

        fn stay(w: *W, kind: usize) Bad!void {
            const s = w.s;
            const b = w.b;
            // Media izquierda puede ser de un cuadro y media de otro.
            var sides: [2]bool = @splat(w.usable(w.left));
            if (w.near.odd and w.left != null and s.look.closed) {
                const pair = w.i - (w.y & 1) * w.d.wide - 1;
                sides = .{ w.usable(&w.d.blocks[pair]), w.usable(&w.d.blocks[pair + w.d.wide]) };
                if (w.side == 0) sides = @splat(sides[0] and sides[1]);
            }
            const has: pixels.Around = .{ .left = sides[0] and sides[1], .up = w.usable(w.up), .corner = w.usable(w.corner), .right = w.usable(w.right), .halves = sides };
            const modes = &w.d.modes[w.i];
            if (kind == 0) {
                b.sort = .small;
                if (s.look.wide_turn and w.turnFlag()) {
                    b.sort = .eight;
                    b.wide_turn = true;
                }
                const blind = w.unseen(w.up);
                const n: usize = if (b.wide_turn) 4 else 16;
                for (0..n) |k| {
                    const x, const y = spots[if (n == 4) k * 4 else k];
                    const side = w.beside[y];
                    const a: u8 = if (x > 0) modes[y * 4 + x - 1] else if (w.left == null or w.unseen(&w.d.blocks[side.i])) 9 else w.d.modes[side.i][side.row * 4 + 3];
                    const c: u8 = if (y > 0) modes[y * 4 + x - 4] else if (blind) 9 else w.d.modes[w.above][12 + x];
                    const guess: u8 = if (a == 9 or c == 9) 2 else @min(a, c);
                    var mode = guess;
                    if (counted) {
                        if (s.counter.bit(68) == 0) {
                            var v: u8 = s.counter.bit(69);
                            v |= @as(u8, s.counter.bit(69)) << 1;
                            v |= @as(u8, s.counter.bit(69)) << 2;
                            mode = v + @intFromBool(v >= guess);
                        }
                    } else if (!s.bits.flag()) {
                        const v: u8 = @intCast(s.bits.get(3));
                        mode = v + @intFromBool(v >= guess);
                    }
                    modes[y * 4 + x] = mode;
                    if (n == 4) {
                        modes[y * 4 + x + 1] = mode;
                        modes[y * 4 + x + 4] = mode;
                        modes[y * 4 + x + 5] = mode;
                    }
                }
            } else b.sort = .whole;
            if (counted) {
                var by: usize = 64;
                if (w.left) |l| by += @intFromBool(l.color_mode != 0);
                if (w.up) |u| by += @intFromBool(u.color_mode != 0);
                if (s.counter.bit(by) == 1) b.color_mode = if (s.counter.bit(67) == 0) 1 else if (s.counter.bit(67) == 0) 2 else 3;
            } else b.color_mode = @intCast(try s.bits.below(3));
            if (b.color_mode == 1 and !has.left or b.color_mode == 2 and !has.up) return error.Damaged;
            if (b.color_mode == 3 and !(has.left and has.up and has.corner)) return error.Damaged;
            if (kind == 0) {
                const what = try w.pattern(true);
                b.luma = @intCast(what & 15);
                b.chroma = @intCast(what >> 4);
            } else {
                b.luma = if (kind >= 13) 15 else 0;
                b.chroma = @intCast((kind - 1) / 4 % 3);
                const mode: u8 = @intCast((kind - 1) % 4);
                w.whole = .of(mode);
                if (mode == 0 and !has.up or mode == 1 and !has.left) return error.Damaged;
                if (mode == 3 and !(has.left and has.up and has.corner)) return error.Damaged;
                const plane = &w.planes[0];
                P.guess16(plane.at(w.x * 16, w.v * 16), plane.stride, mode, has);
            }
            for (w.planes[1..]) |*plane| P.guessColor(plane.at(w.x * 8, w.v * 8), plane.stride, b.color_mode, has);
            try w.rest();
            if (kind != 0) return;
            // Cada trozo necesita ya terminado el anterior.
            const plane = &w.planes[0];
            if (b.wide_turn) {
                for (0..4) |k| {
                    const x = k & 1;
                    const y = k >> 1;
                    const at = plane.at(w.x * 16 + x * 8, w.v * 16 + y * 8);
                    const side: pixels.Around = .{
                        .left = x > 0 or sides[y],
                        .up = y > 0 or has.up,
                        .corner = if (k == 0) has.corner else if (k == 1) has.up else if (k == 2) sides[0] else true,
                        .right = if (k == 0) has.up else if (k == 1) has.right else k == 2,
                    };
                    P.guess8(at, plane.stride, modes[y * 8 + x * 2], side);
                    w.addEight(k, at, plane.stride, .of(modes[y * 8 + x * 2]));
                }
            } else for (0..16) |k| {
                const x, const y = spots[k];
                const at = plane.at(w.x * 16 + @as(usize, x) * 4, w.v * 16 + @as(usize, y) * 4);
                const side: pixels.Around = .{
                    .left = x > 0 or sides[y >> 1],
                    .up = y > 0 or has.up,
                    .corner = if (x > 0 and y > 0) true else if (x > 0) has.up else if (y > 0) sides[(y - 1) >> 1] else has.corner,
                    .right = if (y == 0) (if (x < 3) has.up else has.right) else early[k],
                };
                P.guess4(at, plane.stride, modes[@as(usize, y) * 4 + x], side);
                w.addFour(k, at, plane.stride, .of(modes[@as(usize, y) * 4 + x]));
            }
        }

        fn unseen(w: *const W, q: ?*const Block) bool {
            const o = q orelse return true;
            return w.s.look.closed and !o.still();
        }

        // ---------------------------------------------------- lo que falta

        fn addFour(w: *W, k: usize, at: [*]T, stride: usize, way: pixels.Way) void {
            if (w.full[k] == 0 and !w.bare) return;
            const c = &w.turns[k];
            // Solo la media: no hace falta la transformada entera.
            if (w.bare) P.addBare(4, at, stride, c, way) else if (w.full[k] == 1 and c[0] != 0) P.addFlat(4, at, stride, c[0]) else P.add4(at, stride, c);
            c.* = @splat(0);
            w.full[k] = 0;
        }

        fn addEight(w: *W, k: usize, at: [*]T, stride: usize, way: pixels.Way) void {
            if (w.full[k * 4] == 0) return;
            const c: *[64]i32 = @ptrCast(&w.turns[k * 4]);
            if (w.bare) P.addBare(8, at, stride, c, way) else if (w.full[k * 4] == 1 and c[0] != 0) P.addFlat(8, at, stride, c[0]) else P.add8(at, stride, c);
            c.* = @splat(0);
            w.full[k * 4] = 0;
        }

        /// Cuántos valores llevan el de la izquierda y el de encima de un bloque.
        inline fn around(w: *const W, k: usize) [2]?u8 {
            const own = &w.d.counts[w.i];
            if (k < 16) {
                const x, const y = spots[k];
                const at = @as(usize, y) * 4 + x;
                const side = w.beside[y];
                return .{
                    if (x > 0) own[at - 1] else if (w.left != null) w.d.counts[side.i][side.row * 4 + 3] else null,
                    if (y > 0) own[at - 4] else if (w.up != null) w.d.counts[w.above][at + 12] else null,
                };
            }
            const side = w.beside[k & 2];
            return .{
                if (k & 1 == 1) own[k - 1] else if (w.left != null) w.d.counts[side.i][(k & ~@as(usize, 3)) + (side.row & 2) + 1] else null,
                if (k & 2 == 2) own[k - 2] else if (w.up != null) w.d.counts[w.above][k + 2] else null,
            };
        }

        /// Cuántos llevan los vecinos, para elegir los códigos.
        fn crowd(w: *const W, k: usize) i32 {
            const near = w.around(k);
            const a = near[0] orelse return near[1] orelse 0;
            const c = near[1] orelse return a;
            return (@as(i32, a) + c + 1) >> 1;
        }

        /// Lo mismo para el contador: si llevan alguno.
        fn filled(w: *const W, k: usize) usize {
            const outside: u8 = @intFromBool(w.b.still());
            const near = w.around(k);
            return @as(usize, @intFromBool((near[0] orelse outside) != 0)) + 2 * @as(usize, @intFromBool((near[1] orelse outside) != 0));
        }

        /// Y para las medias.
        fn mean(w: *const W, which: u3) usize {
            const outside: u8 = if (w.b.still()) 7 else 0;
            const a = if (w.left) |l| l.means else outside;
            const u = if (w.up) |u| u.means else outside;
            return @as(usize, a >> which & 1) + 2 * @as(usize, u >> which & 1);
        }

        /// Un bloque de los que llevan valores sueltos. `skip` es 1 si su media va aparte.
        fn few(w: *W, comptime kind: usize, k: usize, scale: *const [16]i32) Bad!void {
            const skip: usize = if (kind == 1 or kind == 4) 1 else 0;
            const v = &w.values;
            if (counted) {
                const base = ([5]usize{ 0, 89, 93, 0, 101 })[kind];
                if (w.s.counter.bit(base + w.filled(k)) == 0) return;
                try w.s.counter.block(kind, w.side != 0, v);
            } else {
                try entropy.block(&w.s.bits, w.crowd(k), 16 - skip, v);
                if (v.n == 0) return;
            }
            const at = if (k < 16) @as(usize, spots[k][1]) * 4 + spots[k][0] else k;
            w.d.counts[w.i][at] = @intCast(v.n);
            const c = &w.turns[k];
            const order = orders4[@intFromBool(w.side != 0)];
            for (v.at[0..v.n], v.is[0..v.n]) |i, value| {
                const to = order[i + skip];
                c[to] = if (w.bare) value else (value *% scale[to] +% 8) >> 4;
            }
            // Con uno solo que no sea la media hace falta la transformada: que no parezca que lo es.
            w.full[k] = @intCast(v.n + @intFromBool(skip == 1 or c[0] == 0));
        }

        fn rest(w: *W) Bad!void {
            const s = w.s;
            const b = w.b;
            const still_here = b.still();
            const coded = b.luma != 0 or b.chroma != 0 or b.sort == .whole;
            if (coded) try w.change() else w.changed = false;
            b.quality = @intCast(s.quality);
            w.bare = coded and s.series.exact and s.quality == 0;
            if (!coded) return;
            const q: usize = @intCast(s.quality);
            const v = &w.values;
            const luma = &w.planes[0];
            const four = &s.look.scale4[if (still_here) 0 else 3][q];
            if (b.sort == .whole) {
                // Las dieciséis medias van juntas.
                v.n = 0;
                if (counted) {
                    if (s.counter.bit(85 + w.mean(0)) == 1) try s.counter.block(0, w.side != 0, v);
                } else try entropy.block(&s.bits, w.crowd(0), 16, v);
                if (v.n > 0) {
                    b.means |= 1;
                    w.spread(four[0]);
                }
            }
            for (0..4) |k| {
                if (b.luma >> @intCast(k) & 1 == 0) continue;
                if (b.wide_turn) {
                    try w.eightOf(k, &s.look.scale8[@intFromBool(!still_here)][q]);
                } else for (k * 4..k * 4 + 4) |j| {
                    if (b.sort == .whole) try w.few(1, j, four) else try w.few(2, j, four);
                }
            }
            const own = &w.d.counts[w.i];
            for (own[0..16], 0..) |n, i| {
                if (n != 0) b.coded |= @as(u16, 1) << @intCast(i);
            }
            if (b.wide_turn) {
                // En los de 8x8 cuentan los cuatro a la vez.
                for ([4]u16{ 0x33, 0xCC, 0x3300, 0xCC00 }) |four_of| {
                    if (b.coded & four_of != 0) b.coded |= four_of;
                }
            }
            if (b.sort != .small and b.sort != .eight) {
                if (b.wide_turn) {
                    for (0..4) |k| w.addEight(k, luma.at(w.x * 16 + (k & 1) * 8, w.v * 16 + (k >> 1) * 8), luma.stride, .none);
                } else for (0..16) |k| {
                    const way: pixels.Way = if (b.sort == .whole) w.whole else .none;
                    w.addFour(k, luma.at(w.x * 16 + @as(usize, spots[k][0]) * 4, w.v * 16 + @as(usize, spots[k][1]) * 4), luma.stride, way);
                }
            }
            if (b.chroma == 0) return;
            for (0..2) |c| {
                v.n = 0;
                if (counted) {
                    if (s.counter.bit(97 + w.mean(@intCast(c + 1))) == 1) try s.counter.block(3, w.side != 0, v);
                } else try entropy.block(&s.bits, -1, 4, v);
                if (v.n == 0) continue;
                b.means |= @as(u8, 2) << @intCast(c);
                const scale = w.colorScale(c)[0];
                var m: [4]i32 = @splat(0);
                for (v.at[0..v.n], v.is[0..v.n]) |i, value| m[i] = value;
                for (if (w.bare) m else pixels.sums2(m), 0..) |sum, i| {
                    w.turns[16 + c * 4 + i][0] = if (w.bare) sum else (sum *% scale) >> 5;
                    w.full[16 + c * 4 + i] = 1;
                }
            }
            if (b.chroma == 2) for (0..2) |c| {
                for (0..4) |i| try w.few(4, 16 + c * 4 + i, w.colorScale(c));
            };
            // En el color, la izquierda es el 1 y arriba el 2.
            const way: pixels.Way = if (!still_here) .none else switch (b.color_mode) {
                1 => .across,
                2 => .down,
                else => .none,
            };
            for (w.planes[1..], 0..) |*plane, c| for (0..4) |i| {
                const k = 16 + c * 4 + i;
                w.addFour(k, plane.at(w.x * 8 + (i & 1) * 4, w.v * 8 + (i >> 1) * 4), plane.stride, way);
            };
        }

        fn colorScale(w: *const W, c: usize) *const [16]i32 {
            const q: usize = @intCast(colorQuality(w.s.quality + w.s.look.color[c], more));
            return &w.s.look.scale4[(if (w.b.still()) @as(usize, 1) else 4) + c][q];
        }

        /// Reparte las medias de un cuadro entero.
        fn spread(w: *W, scale: i32) void {
            var m: [16]i32 = @splat(0);
            const v = &w.values;
            const order = orders4[@intFromBool(w.side != 0)];
            for (v.at[0..v.n], v.is[0..v.n]) |i, value| m[order[i]] = value;
            if (!w.bare) pixels.sums(&m);
            for (spots, 0..) |to, k| {
                const own = m[@as(usize, to[1]) * 4 + to[0]];
                w.turns[k][0] = if (w.bare) own else (own *% scale +% 32) >> 6;
                w.full[k] = 1;
            }
        }

        fn eightOf(w: *W, k: usize, scale: *const [64]i32) Bad!void {
            const v = &w.values;
            const c: *[64]i32 = @ptrCast(&w.turns[k * 4]);
            const own = &w.d.counts[w.i];
            const at = (k >> 1) * 8 + (k & 1) * 2;
            var n: usize = 0;
            const order = orders8[@intFromBool(w.side != 0)];
            if (counted) {
                try w.s.counter.block(5, w.side != 0, v);
                for (v.at[0..v.n], v.is[0..v.n]) |i, value| {
                    const to = order[i];
                    c[to] = if (w.bare) value else (value *% scale[to] +% 32) >> 6;
                }
                n = v.n;
                for ([4]usize{ 0, 1, 4, 5 }) |o| own[at + o] = 1;
            } else for (0..4) |j| {
                // Van repartidos en cuatro, uno de cada cuatro.
                try entropy.block(&w.s.bits, w.crowd(k * 4 + j), 16, v);
                own[at + (j & 1) + (j >> 1) * 4] = @intCast(v.n);
                for (v.at[0..v.n], v.is[0..v.n]) |i, value| {
                    const to = order[@as(usize, i) * 4 + j];
                    c[to] = if (w.bare) value else (value *% scale[to] +% 32) >> 6;
                }
                n += v.n;
            }
            w.full[k * 4] = @intCast(n + @intFromBool(n > 0 and c[0] == 0));
        }

        // ------------------------------------------------------ movimiento

        fn lists(w: *const W) usize {
            return if (w.s.kind == .b) 2 else 1;
        }

        /// Dónde está el 4x4 `x` de una fila, en las listas de `n` por cuadro y fila.
        fn spot(w: *const W, c: Cell, x: usize, comptime n: usize) usize {
            const wide = w.d.wide;
            return (c.i / wide * n + c.row * n / 4) * wide * n + c.i % wide * n + x * n / 4;
        }

        /// Trae los movimientos de los vecinos.
        fn surround(w: *W) void {
            for (0..w.lists()) |l| {
                w.near.refs[l] = @splat(-2);
                const moves = &w.near.moves[l];
                for (0..4) |j| {
                    moves[Near.at(0, j) - 1] = still;
                    if (w.left != null) w.bring(l, Near.at(0, j) - 1, w.beside[j], 3, 1);
                    if (w.near.odd and j > 0) {
                        moves[Near.slant(j)] = still;
                        if (w.left != null) w.bring(l, Near.slant(j), w.slanted(j), 3, 1);
                    }
                }
                moves[0..6].* = @splat(still);
                if (w.up != null) w.bring(l, Near.at(0, 0) - 8, .{ .i = w.above, .row = 3 }, 0, 4);
                if (w.right != null) w.bring(l, Near.at(4, 0) - 8, .{ .i = w.across, .row = 3 }, 0, 1);
                if (w.corner != null) w.bring(l, 0, w.diagonal, 3, 1);
            }
        }

        /// Trae `n` seguidos. Si van por campos y este no, o al revés, los pasa a su medida.
        inline fn bring(w: *W, l: usize, to: usize, c: Cell, x: usize, comptime n: usize) void {
            const refs = w.near.refs[l][to..][0..n];
            const moves = w.near.moves[l][to..][0..n];
            const from = w.spot(c, x, 2);
            for (refs, 0..) |*r, k| r.* = w.p.refs[l][from + k / 2];
            moves.* = w.p.moves[l][w.spot(c, x, 4)..][0..n].*;
            if (!w.s.mixed or w.p.woven[c.i] == (w.side != 0)) return;
            for (refs, moves) |*r, *m| {
                if (r.* < 0) continue;
                r.* = if (w.side != 0) r.* *% 2 else r.* >> 1;
                m[1] = if (w.side != 0) @divTrunc(m[1], 2) else m[1] *% 2;
            }
        }

        /// Lo que se aparta de lo esperado, y apunta cuánto.
        fn step(w: *W, l: usize, part: Part, guess: Move) Bad!Move {
            var by: [2]i32 = undefined;
            if (counted) {
                const grid = w.d.steps[l];
                const wide4 = w.d.wide * 4;
                const at = (w.y * 4 + part.y) * wide4 + w.x * 4 + part.x;
                const a: [2]u8 = if (part.x > 0) grid[at - 1] else if (w.left != null) w.stepOf(l, w.beside[part.y], 3) else .{ 0, 0 };
                const u: [2]u8 = if (part.y > 0) grid[at - wide4] else if (w.up != null) w.stepOf(l, .{ .i = w.above, .row = 3 }, part.x) else .{ 0, 0 };
                var size: [2]u8 = undefined;
                for (0..2) |k| {
                    by[k] = try w.stepPart(40 + 7 * k, @as(u32, a[k]) + u[k]);
                    size[k] = @intCast(@min(@abs(by[k]), 100));
                }
                for (0..part.h) |j| @memset(grid[at + j * wide4 ..][0..part.w], size);
            } else by = .{ w.s.bits.signed(), w.s.bits.signed() };
            return .{ @truncate(guess[0] +% by[0]), @truncate(guess[1] +% by[1]) };
        }

        /// Lo que se apartó un vecino, en la medida de este cuadro.
        fn stepOf(w: *const W, l: usize, c: Cell, x: usize) [2]u8 {
            var out = w.d.steps[l][w.spot(c, x, 4)];
            if (w.s.mixed and w.p.woven[c.i] != (w.side != 0)) out[1] = if (w.side != 0) out[1] >> 1 else out[1] * 2;
            return out;
        }

        fn stepPart(w: *W, base: usize, near: u32) Bad!i32 {
            const c = &w.s.counter;
            if (c.bit(base + @as(usize, @intFromBool(near > 2)) + @intFromBool(near > 32)) == 0) return 0;
            var v: i32 = 1;
            var at: usize = 3;
            while (v < 9 and c.bit(base + at) == 1) {
                v += 1;
                if (at < 6) at += 1;
            }
            if (v == 9) {
                var k: u5 = 3;
                while (c.even() == 1) {
                    v += @as(i32, 1) << k;
                    k += 1;
                    if (k > 20) return error.Damaged;
                }
                while (k > 0) {
                    k -= 1;
                    v += @as(i32, c.even()) << k;
                }
            }
            return if (c.even() == 1) -v else v;
        }

        /// De qué imagen de la lista sale el cuarto `(x, y)` y los que cubra.
        fn pick(w: *W, l: usize, x: usize, y: usize, wide_: usize, tall: usize) Bad!i8 {
            // En un cuadro de campos cada imagen son dos.
            const most = w.s.counts[l] << @intFromBool(w.s.mixed and w.side != 0);
            var ref: u32 = 0;
            if (counted) {
                const grid = w.d.big[l];
                const wide2 = w.d.wide * 2;
                const at = (w.y * 2 + y) * wide2 + w.x * 2 + x;
                if (most > 1) {
                    var by: usize = 0;
                    if (x > 0) by += @intFromBool(grid[at - 1] > 0) else if (w.left != null) by += w.bigger(l, w.beside[y * 2], 3);
                    if (y > 0) by += 2 * @as(usize, @intFromBool(grid[at - wide2] > 0)) else if (w.up != null) by += 2 * w.bigger(l, .{ .i = w.above, .row = 3 }, x * 2);
                    while (w.s.counter.bit(54 + by) == 1) {
                        ref += 1;
                        by = (by >> 2) + 4;
                        if (ref >= 32) return error.Damaged;
                    }
                }
                for (0..tall) |j| @memset(grid[at + j * wide2 ..][0..wide_], @intCast(@min(ref, 2)));
            } else if (most == 2) {
                ref = 1 - w.s.bits.get(1);
            } else if (most > 2) ref = w.s.bits.number();
            return if (ref >= most) error.Damaged else @intCast(ref);
        }

        /// Si un vecino no salió de la primera imagen, contando como cuenta este cuadro.
        fn bigger(w: *const W, l: usize, c: Cell, x: usize) usize {
            const first: u8 = @intFromBool(w.s.mixed and w.side == 0 and w.p.woven[c.i]);
            return @intFromBool(w.d.big[l][w.spot(c, x, 2)] > first);
        }

        fn inTwo(w: *W, parts: []const Part, uses: [2]u8) Bad!void {
            var refs: [2][2]i8 = @splat(@splat(-1));
            const n = w.lists();
            for (0..n) |l| for (parts, 0..) |part, k| {
                if (uses[k] >> @intCast(l) & 1 == 1) refs[l][k] = try w.pick(l, part.x / 2, part.y / 2, part.w / 2, part.h / 2);
            };
            for (0..n) |l| for (parts, 0..) |part, k| {
                const ref = refs[l][k];
                if (ref < 0) {
                    w.near.set(l, part, -1, still);
                    continue;
                }
                w.near.set(l, part, ref, try w.step(l, part, w.near.aim(l, part, k, ref)));
            };
        }

        /// En cuatro. Devuelve si todos los trozos son de 8x8 o más.
        fn inFour(w: *W, first: bool) Bad!bool {
            const s = w.s;
            var how: [4][2]u8 = undefined;
            var directs: u4 = 0;
            var large = true;
            for (&how, 0..) |*h, k| {
                const kind = if (counted) w.fourth() else s.bits.number();
                if (s.kind == .p) {
                    if (kind > 3) return error.Damaged;
                    h.* = .{ @intCast(kind), 1 };
                    large = large and kind == 0;
                } else {
                    if (kind > 12) return error.Damaged;
                    h.* = fourths[kind];
                    if (kind == 0) {
                        directs |= @as(u4, 1) << @intCast(k);
                        large = large and s.series.corners;
                    } else large = large and h[0] == 0;
                }
            }
            const saved = w.near;
            var ready: Near = undefined;
            if (directs != 0) {
                w.direct(directs);
                ready = w.near;
                w.near = saved;
            }
            const n = w.lists();
            var refs: [2][4]i8 = @splat(@splat(-1));
            for (0..n) |l| for (0..4) |k| {
                if (how[k][1] >> @intCast(l) & 1 == 0) continue;
                refs[l][k] = if (first) 0 else try w.pick(l, k & 1, k >> 1, 1, 1);
            };
            for (0..n) |l| for (0..4) |k| {
                const x: u8 = @intCast((k & 1) * 2);
                const y: u8 = @intCast(k & 2);
                if (directs >> @intCast(k) & 1 == 1) {
                    for (0..2) |j| for (0..2) |i| {
                        const at = Near.at(x + i, y + j);
                        w.near.refs[l][at] = ready.refs[l][at];
                        w.near.moves[l][at] = ready.moves[l][at];
                    };
                    continue;
                }
                const ref = refs[l][k];
                if (ref < 0) {
                    w.near.set(l, .{ .x = x, .y = y, .w = 2, .h = 2 }, -1, still);
                    continue;
                }
                for (quarters[how[k][0]]) |q| {
                    const part: Part = .{ .x = x + q.x, .y = y + q.y, .w = q.w, .h = q.h };
                    w.near.set(l, part, ref, try w.step(l, part, w.near.expect(l, part.x, part.y, part.w, ref)));
                }
            };
            return large;
        }

        fn fourth(w: *W) usize {
            const c = &w.s.counter;
            if (w.s.kind == .p) {
                if (c.bit(21) == 1) return 0;
                if (c.bit(22) == 0) return 1;
                return if (c.bit(23) == 1) 2 else 3;
            }
            if (c.bit(36) == 0) return 0;
            if (c.bit(37) == 0) return 1 + @as(usize, c.bit(39));
            var v: usize = 3;
            if (c.bit(38) == 1) {
                if (c.bit(39) == 1) return 11 + @as(usize, c.bit(39));
                v = 7;
            }
            v += 2 * @as(usize, c.bit(39));
            return v + c.bit(39);
        }

        /// El movimiento que no viene: se saca de los vecinos o de la imagen siguiente. Solo
        /// los cuartos de `quarters_`.
        fn direct(w: *W, which_: u4) void {
            const s = w.s;
            const corners = s.series.corners;
            const mode: u2 = if (s.mixed) w.side else 0;
            const next = s.ref(mode, 1, 0);
            const col = next.p;
            const lasts = !next.long();
            var refs: [2]i8 = undefined;
            var moves: [2]Move = @splat(still);
            var nothing = false;
            if (s.spatial) {
                const at = Near.at(0, 0);
                for (0..2) |l| {
                    const near = &w.near.refs[l];
                    var best: i8 = -1;
                    for ([3]i8{ near[at - 1], near[at - 8], near[w.near.third(l, at, 4)] }) |r| {
                        if (r >= 0 and (best < 0 or r < best)) best = r;
                    }
                    refs[l] = best;
                    if (best >= 0) moves[l] = w.near.expect(l, 0, 0, 4, best);
                }
                if (refs[0] < 0 and refs[1] < 0) {
                    refs = .{ 0, 0 };
                    nothing = true;
                }
            }
            for (0..4) |k| {
                if (which_ >> @intCast(k) & 1 == 0) continue;
                const x = k & 1;
                const y = k >> 1;
                for (0..4) |j| {
                    if (corners and j > 0) break;
                    const u = x * 2 + if (corners) x else j & 1;
                    const v = y * 2 + if (corners) y else j >> 1;
                    const cell, const change_ = w.facing(next, v);
                    const eight = w.spot(cell, u, 2);
                    const l: usize = if (col.refs[0][eight] >= 0) 0 else 1;
                    const other = col.refs[l][eight];
                    const there = col.moves[l][w.spot(cell, u, 4)];
                    const part: Part = if (corners) .{ .x = @intCast(x * 2), .y = @intCast(y * 2), .w = 2, .h = 2 } else .{ .x = @intCast(u), .y = @intCast(v), .w = 1, .h = 1 };
                    if (s.spatial) {
                        const calm = lasts and other == 0 and @abs(@as(i32, there[0])) <= 1 and @abs(@as(i32, there[1])) <= 1;
                        for (0..2) |i| w.near.set(i, part, refs[i], if (nothing or refs[i] < 0 or refs[i] == 0 and calm) still else moves[i]);
                        continue;
                    }
                    var ref: usize = 0;
                    var move = still;
                    if (other >= 0) {
                        move = there;
                        var id = col.ids[l][eight];
                        switch (change_) {
                            .none => {},
                            .to_field => {
                                id = id & ~@as(i32, 3) | w.side;
                                move[1] = @divTrunc(move[1], 2);
                            },
                            .to_whole => {
                                id |= 3;
                                move[1] *%= 2;
                            },
                        }
                        const most = @min(s.counts[0] << @intFromBool(mode != 0), 32);
                        ref = for (0..most) |i| {
                            if (s.ref(mode, 0, i).id() == id) break i;
                        } else 0;
                    }
                    var one = move;
                    var two = still;
                    if (s.parts[mode][ref]) |by| for (0..2) |i| {
                        one[i] = @truncate((by * move[i] + 128) >> 8);
                        two[i] = one[i] -% move[i];
                    };
                    w.near.set(0, part, @intCast(ref), one);
                    w.near.set(1, part, 0, two);
                }
            }
        }

        /// Qué hay en la imagen siguiente en el sitio de la fila de 4x4 `r` de este cuadro, y si
        /// hay que pasarlo de campo a imagen entera o al revés.
        fn facing(w: *const W, next: Ref, r: usize) struct { Cell, enum { none, to_field, to_whole } } {
            const wide = w.d.wide;
            const col = next.p;
            const mixed = w.s.mixed;
            const half = w.d.blocks.len / 2;
            const low = r >> 1;
            // La fila de la pareja en la que está, y si es el cuadro de abajo.
            const row = if (w.s.side != 0) w.v else w.y >> 1;
            const under = if (w.s.side != 0) w.s.side - 1 else w.y & 1;
            const pair = row * 2 * wide + w.x;
            if (w.side != 0) {
                if (col.fields) {
                    const side = if (mixed) w.side else next.side;
                    return .{ .{ .i = row * wide + w.x + if (side == 2) half else 0, .row = r }, .none };
                }
                if (col.woven[pair]) return .{ .{ .i = pair + under * wide, .row = r }, .none };
                return .{ .{ .i = pair + low * wide, .row = r * 2 & 3 }, .to_field };
            }
            if (!col.fields and !col.woven[pair]) return .{ .{ .i = w.i, .row = r }, .none };
            // El campo que cae más cerca en el tiempo.
            const now = w.p.order;
            const second = @abs(col.times[0] -% now) >= @abs(col.times[1] -% now);
            const at = if (col.fields) row * wide + w.x + (if (second) half else 0) else pair + (if (second) wide else 0);
            return .{ .{ .i = at, .row = under * 2 + low }, .to_whole };
        }

        /// Guarda los movimientos en la imagen, para los que vengan.
        fn keep(w: *W) void {
            const wide4 = w.d.wide * 4;
            const wide2 = w.d.wide * 2;
            for (0..w.lists()) |l| {
                for (0..4) |j| w.p.moves[l][(w.y * 4 + j) * wide4 + w.x * 4 ..][0..4].* = w.near.moves[l][Near.at(0, j)..][0..4].*;
                for (0..4) |k| {
                    const at = (w.y * 2 + (k >> 1)) * wide2 + w.x * 2 + (k & 1);
                    const ref = w.near.refs[l][Near.at((k & 1) * 2, k & 2)];
                    w.p.refs[l][at] = ref;
                    w.p.ids[l][at] = if (ref >= 0) w.s.ref(if (w.s.mixed) w.side else 0, l, @intCast(ref)).id() else -1;
                }
            }
        }

        /// Trae los puntos de las otras imágenes, en trozos tan grandes como se pueda.
        fn compensate(w: *W) void {
            const n = w.lists();
            var one: [4]bool = undefined;
            var all = true;
            for (&one, 0..) |*o, k| {
                const at = Near.at((k & 1) * 2, k & 2);
                o.* = true;
                for (0..n) |l| {
                    const m = &w.near.moves[l];
                    const first: u32 = @bitCast(m[at]);
                    for ([3]usize{ 1, 8, 9 }) |by| o.* = o.* and @as(u32, @bitCast(m[at + by])) == first;
                    const zero = Near.at(0, 0);
                    all = all and first == @as(u32, @bitCast(m[zero])) and w.near.refs[l][at] == w.near.refs[l][zero];
                }
                all = all and o.*;
            }
            if (all) return w.fetch(0, 0, 4);
            for (one, 0..) |o, k| {
                const x = (k & 1) * 2;
                const y = k & 2;
                if (o) w.fetch(x, y, 2) else for (0..4) |j| w.fetch(x + (j & 1), y + (j >> 1), 1);
            }
        }

        fn fetch(w: *W, x: usize, y: usize, size: usize) void {
            const s = w.s;
            const at = Near.at(x, y);
            const refs = [2]i8{ w.near.refs[0][at], if (s.kind == .b) w.near.refs[1][at] else -1 };
            const px = w.x * 16 + x * 4;
            const py = w.v * 16 + y * 4;
            const both = refs[0] >= 0 and refs[1] >= 0;
            const mode: u2 = if (s.mixed) w.side else 0;
            var second: [3][256]T align(16) = undefined;
            for (refs, 0..) |ref, l| {
                if (ref < 0) continue;
                const from = s.ref(mode, l, @intCast(ref));
                const move = w.near.moves[l][at];
                // Entre un campo y el otro el color no cae a la misma altura.
                const drop = if (from.side == w.side) 0 else if (w.side == 2) @as(i32, 2) else -2;
                for (&w.planes, from.p.of(T), 0..) |*to, all, k| {
                    const plane = &Picture.field(T, all, from.side);
                    const apart_ = both and l == 1;
                    const by: usize = if (k == 0) 1 else 2;
                    const out = if (apart_) &second[k] else to.at(px / by, py / by);
                    const stride = if (apart_) 16 else to.stride;
                    if (k == 0) {
                        P.moveLight(plane, @as(i32, @intCast(px * 4)) + move[0], @as(i32, @intCast(py * 4)) + move[1], size * 4, size * 4, out, stride);
                    } else P.moveColor(plane, @as(i32, @intCast(px * 4)) + move[0], @as(i32, @intCast(py * 4)) + move[1] + drop, size * 2, size * 2, out, stride);
                }
            }
            const twice: u1 = @intFromBool(mode != 0);
            for (&w.planes, 0..) |*to, k| {
                const by: usize = if (k == 0) 1 else 2;
                const out = to.at(px / by, py / by);
                const n = size * 4 / by;
                const shift = s.shift[@min(k, 1)];
                if (both) {
                    const i: usize = @intCast(refs[0]);
                    const j: usize = @intCast(refs[1]);
                    const share = if (s.weighed == .by_time) s.shares[mode][i][j] else 32;
                    if (s.weighed == .given) {
                        P.weighBoth(out, to.stride, &second[k], 16, n, n, shift, .{ s.weights[0][i >> twice][k], s.weights[1][j >> twice][k] });
                    } else if (share != 32) {
                        P.weighBoth(out, to.stride, &second[k], 16, n, n, 5, .{ .{ .by = 64 - share }, .{ .by = share } });
                    } else switch (n) {
                        inline 2, 4, 8, 16 => |c| P.mix(c, out, to.stride, &second[k], 16, n),
                        else => unreachable,
                    }
                } else if (s.weighed == .given) {
                    const l: usize = if (refs[0] >= 0) 0 else 1;
                    const own = s.weights[l][@as(usize, @intCast(refs[l])) >> twice][k];
                    if (own.by != @as(i32, 1) << shift or own.plus != 0) P.weigh(out, to.stride, n, n, shift, own);
                }
            }
        }
    };
}
