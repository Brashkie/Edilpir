//! Descifrar vídeo H.265 (HEVC), el que graban muchos móviles.
//!
//! Se admite lo que ellos usan: imágenes completas, color de 4:2:0 y ocho o diez bits. Cada
//! imagen va en cuadros de hasta 64x64 que se parten en cuatro cuantas veces haga falta;
//! cada parte se adivina por lo que la rodea o por otras imágenes, y del archivo solo sale
//! cuánto falló. Al acabar se suavizan las junturas y se corrige lo que quede.
//!
//! Los datos vienen de fuera y pueden estar dañados: todo índice que salga de ellos se
//! comprueba, y lo que falte se rellena con la imagen anterior.

const std = @import("std");
const memory = @import("memory.zig");
const entropy = @import("entropy264.zig");
const codes = @import("codes265.zig");
const crew = @import("crew.zig");
const h264 = @import("h264.zig");
const Pixels = @import("pixels265.zig").Pixels;
const line = @import("pixels265.zig").line;
const Allocator = std.mem.Allocator;
const Bits = entropy.Bits;
const Counter = entropy.Counter;
const Spot = codes.Spot;
const List = std.ArrayListUnmanaged;

pub const Failure = h264.Failure;
const Move = h264.Move;
const still = h264.still;
const nobody = std.math.maxInt(u16);

// -------------------------------------------------------------- imágenes

/// De dónde sale un trozo. Sin ninguna de las dos, se adivina por dentro.
const Motion = struct {
    moves: [2]Move = .{ still, still },
    refs: [2]i8 = .{ -1, -1 },

    fn same(x: *const Motion, y: *const Motion) bool {
        return std.meta.eql(x.*, y.*);
    }
};

/// Las imágenes a las que apuntaba un trozo, por su momento.
const Aims = struct { when: [2][16]i32 = @splat(@splat(0)), long: [2][16]bool = @splat(@splat(false)) };

const Kind = enum { none, short, long };

pub const Picture = struct {
    /// Luz y los dos colores, uno tras otro: un byte por punto, o dos si `wide`.
    data: []align(64) u8,
    motions: []Motion,
    /// A qué trozo del archivo pertenece cada cuadro grande.
    pieces: []u16,
    aims: List(Aims) = .empty,
    order: i32 = 0,
    kind: Kind = .none,
    tag: u32 = 0,
    ready: bool = false,
    /// Cuántas de las que están a medias la usan.
    held: u32 = 0,
    /// Cuántos cuadros grandes seguidos se saben ya.
    heard: Atomic = .init(0),

    fn free(p: *Picture, a: Allocator) void {
        a.free(p.data);
        a.free(p.motions);
        a.free(p.pieces);
        p.aims.deinit(a);
        a.destroy(p);
    }
};

// -------------------------------------------------------------- cabeceras

/// Imágenes que hacen falta, según lo lejos que están de la actual.
const Needs = struct {
    /// Las de antes, de la más cercana a la más lejana, y luego las de después.
    by: [16]i32 = undefined,
    used: [16]bool = undefined,
    before: usize = 0,
    count: usize = 0,
};

const Scales = struct {
    /// Por tamaño, y por si es de dentro o de fuera y de qué color.
    four: [6][16]u8 = @splat(@splat(16)),
    rest: [3][6][64]u8 = blk: {
        var out: [3][6][64]u8 = undefined;
        for (&out) |*size| for (size, 0..) |*o, k| {
            o.* = codes.scales[k / 3];
        };
        break :blk out;
    },
    first: [3][6]u8 = @splat(@splat(16)),

    /// Vienen en diagonal, y se usan por filas.
    fn laid(s: *const Scales) Scales {
        var out = s.*;
        for (&out.four, &s.four) |*o, *from| for (diagonal4[0], from) |at, v| {
            o[at] = v;
        };
        for (&out.rest, &s.rest) |*all, *others| for (all, others) |*o, *from| for (diagonal8[0], from) |at, v| {
            o[at] = v;
        };
        return out;
    }
};

pub const Series = struct {
    ten: bool = false,
    width: usize = 0,
    height: usize = 0,
    crop: [4]usize = @splat(0),
    order_bits: u5 = 4,
    /// Potencias de dos: el cuadro grande, el más pequeño, y los bloques de lo que falta.
    cube: u5 = 0,
    least: u5 = 0,
    turn: [2]u5 = .{ 0, 0 },
    cuts: [2]usize = .{ 0, 0 },
    most_kept: usize = 1,
    scaled: bool = false,
    scales: Scales = .{},
    uneven: bool = false,
    tidy: bool = false,
    raw: ?struct { depth: [2]u5, least: u5, most: u5, keep: bool } = null,
    needs: []Needs = &.{},
    distant: bool = false,
    far: [33]u32 = undefined,
    far_used: [33]bool = undefined,
    far_count: usize = 0,
    old_moves: bool = false,
    strong: bool = false,
    full: bool = false,
    matrix: u32 = 2,
    transfer: u32 = 2,
};

const Tiles = struct {
    columns: [21]u16 = @splat(0),
    rows: [23]u16 = @splat(0),
    wide: usize,
    tall: usize,
    even: bool,

    fn same(x: *const Tiles, y: *const Tiles) bool {
        return x.wide == y.wide and x.tall == y.tall and x.even == y.even and (x.even or
            std.mem.eql(u16, x.columns[0..x.wide], y.columns[0..x.wide]) and std.mem.eql(u16, x.rows[0..x.tall], y.rows[0..x.tall]));
    }
};

const Look = struct {
    series: usize = 0,
    follow: bool = false,
    output: bool = false,
    extra: usize = 0,
    hidden: bool = false,
    other_start: bool = false,
    refs: [2]usize = .{ 1, 1 },
    quality: i32 = 26,
    closed: bool = false,
    flat: bool = false,
    /// Hasta qué tamaño puede cambiar la calidad, en partes del cuadro grande.
    quality_cuts: ?u5 = null,
    color: [2]i32 = @splat(0),
    color_each: bool = false,
    weighed: [2]bool = @splat(false),
    pass: bool = false,
    rows: bool = false,
    /// En cuántas columnas y filas de cuadros grandes se parte, si se parte.
    tiles: ?Tiles = null,
    across_tiles: bool = true,
    across: bool = false,
    soft_each: bool = false,
    hard: bool = false,
    plus: [2]i32 = @splat(0),
    scales: ?Scales = null,
    listed: bool = false,
    merge: u5 = 2,
    more: bool = false,
};

const Slice = struct {
    /// Donde empieza el trozo del que depende.
    owner: u32 = 0,
    kind: enum { b, p, i } = .i,
    old_moves: bool = false,
    tidy: [2]bool = @splat(false),
    counts: [2]usize = @splat(0),
    lists: [2][16]*Picture = undefined,
    /// Cuáles son de hace mucho; se guarda porque puede cambiar mientras se lee.
    long: [2][16]bool = @splat(@splat(false)),
    zero_other: bool = false,
    other_start: bool = false,
    source: ?*const Picture = null,
    from_first: bool = true,
    /// Ninguna de las imágenes de las que sale es posterior.
    onward: bool = false,
    weighed: bool = false,
    shift: [2]u5 = @splat(0),
    weights: [2][16][3][2]i32 = undefined,
    merges: usize = 5,
    quality: i32 = 26,
    color: [2]i32 = @splat(0),
    across: bool = false,
    hard: bool = false,
    plus: [2]i32 = @splat(0),
};

/// Lo que hace falta de cada trozo al acabar la imagen.
const Soft = struct { portion: usize, owner: u32, plus: [2]i32, across: bool };

/// De cada 4x4.
const Unit = packed struct(u32) {
    kind: enum(u2) { none, inner, moved } = .none,
    skip: bool = false,
    /// No se retoca.
    keep: bool = false,
    filled: bool = false,
    depth: u2 = 0,
    _: u1 = 0,
    mode: u8 = 1,
    quality: i8 = 0,
    /// Si empieza un bloque a la izquierda o arriba: de lo que falta (1, 2) o de los que se
    /// mueven (4, 8).
    edges: u8 = 0,
};

const Tidy = struct {
    kind: [3]u8 = @splat(0),
    /// Primer tono, o dirección.
    first: [3]u8 = @splat(0),
    plus: [3][4]i16 = @splat(@splat(0)),
};

const Atomic = crew.Atomic;
const past = crew.past;
const tell = crew.tell;
const closed_bit = crew.closed_bit;
/// Donde se apunta lo que hay que dibujar.
const Sheet = [1 << 16]u32;
/// Lo más que puede pedir un cuadro grande, con margen: 21 palabras por cada bloque de 4x4.
const sheet_room = 12 * 1024;

/// Lo que se apunta: qué es y con qué.
const Order = packed struct(u32) {
    what: enum(u2) { stop, guess, rest, move },
    plane: u2 = 0,
    log: u3 = 0,
    mode: u6 = 0,
    flat: bool = false,
    pass: bool = false,
    small: bool = false,
    wide: u5 = 0,
    tall: u5 = 0,
    _: u6 = 0,
};

const diagonal2 = codes.orders(2);
const diagonal4 = codes.orders(4);
const diagonal8 = codes.orders(8);

/// Un trozo del archivo, con su cabecera ya leída.
const Portion = struct {
    slice: Slice,
    data: []const u8,
    /// Por dónde empieza lo suyo, y en qué cuadro grande.
    at: usize,
    start: usize,
    follow: bool,
    piece: u16,
};

/// Una imagen a medio hacer. Se leen varias a la vez, cada una por un hilo, y se dibujan de
/// una en una entre todos.
const Frame = struct {
    d: *Decoder,
    tag: u32 = 0,
    failed: ?Failure = null,
    picture: ?*Picture = null,
    now: Series = .{},
    look: Look = .{},
    scales: Scales = .{},
    units: []Unit = &.{},
    tidies: []Tidy = &.{},
    softs: List(Soft) = .empty,
    portions: List(Portion) = .empty,
    /// Las que le hacen falta: no se pueden volver a usar hasta que acabe.
    held: List(*Picture) = .empty,
    clean: std.heap.ArenaAllocator,
    tidied: bool = false,
    /// Lo leído que falta por dibujar: por cuadro grande, dónde empieza.
    plans: [][*]const u32 = &.{},
    sheets: List(*Sheet) = .empty,
    /// Cuántos cuadros grandes van leídos y dibujados en cada fila.
    read: []Atomic = &.{},
    drawn: []Atomic = &.{},
    carried: Carried = .{},
    /// Por dónde va la lectura: el trozo, y el cuadro grande siguiente.
    portion: usize = 0,
    next: usize = 0,
    going: enum { new, follow, going, closed } = .closed,
    done: usize = 0,
    work: union(enum) { none, eight: Work(8), ten: Work(10) } = .none,

    fn free(f: *Frame) void {
        const a = f.d.a;
        f.clear();
        f.fit(0, 0, 0) catch unreachable;
        f.softs.deinit(a);
        f.portions.deinit(a);
        f.held.deinit(a);
        f.clean.deinit();
        for (f.sheets.items) |s| a.destroy(s);
        f.sheets.deinit(a);
        a.destroy(f);
    }

    /// Suelta lo que usaba, para servir para otra.
    fn clear(f: *Frame) void {
        for (f.held.items) |p| p.held -= 1;
        f.held.clearRetainingCapacity();
        // Aunque no se haya leído entera, nadie debe esperarla.
        if (f.picture) |p| p.heard.store(std.math.maxInt(u32), .release);
        f.softs.clearRetainingCapacity();
        f.portions.clearRetainingCapacity();
        _ = f.clean.reset(.retain_capacity);
        f.picture = null;
        f.failed = null;
        f.tidied = false;
        f.portion = 0;
        f.next = 0;
        f.going = .closed;
        f.done = 0;
        f.work = .none;
    }

    fn hold(f: *Frame, p: *Picture) Failure!void {
        try f.held.append(f.d.a, p);
        p.held += 1;
    }

    fn fit(f: *Frame, n4: usize, n: usize, tall: usize) Failure!void {
        if (f.units.len == n4 and f.plans.len == n and f.read.len == tall) return;
        const a = f.d.a;
        inline for (.{ "units", "tidies", "plans", "read", "drawn" }) |name| {
            a.free(@field(f, name));
            @field(f, name) = &.{};
        }
        if (n == 0) return;
        f.units = try a.alloc(Unit, n4);
        f.tidies = try a.alloc(Tidy, n);
        f.plans = try a.alloc([*]const u32, n);
        f.read = try a.alloc(Atomic, tall);
        f.drawn = try a.alloc(Atomic, tall);
    }

    /// Lee hasta el cuadro grande número `most`, o hasta que falte algo de otra imagen.
    fn parse(f: *Frame, most: usize) void {
        if (f.picture == null) return;
        switch (f.work) {
            .none => {},
            inline else => |*w| w.parse(most),
        }
        if (f.portion < f.portions.items.len) return;
        // No falta nada por leer: que nadie espere más.
        f.picture.?.heard.store(std.math.maxInt(u32), .release);
        for (f.read) |*v| {
            _ = v.fetchOr(closed_bit, .release);
            std.Thread.Futex.wake(v, 1);
        }
    }

    fn whole(f: *const Frame) bool {
        return f.portion >= f.portions.items.len;
    }
};

/// Cuántas imágenes se van leyendo además de la que se está acabando.
/// Con más, las completas, que son las que más cuestan, se notan menos; pero cada una pide su
/// memoria.
pub const ahead = 5;

pub const Decoder = struct {
    a: Allocator = memory.a,
    /// Las que están a medias, en el orden del archivo, y las que sobran.
    frames: List(*Frame) = .empty,
    spare: List(*Frame) = .empty,
    /// Por qué no se puede leer.
    why: []const u8 = "el vídeo está dañado",
    series: [16]?*Series = @splat(null),
    looks: [64]?*Look = @splat(null),
    /// La que se está usando, y su copia: la original puede cambiar.
    current: ?Series = null,
    look: Look = .{},
    scales: Scales = .{},
    prefix: usize = 4,
    pool: List(*Picture) = .empty,
    /// Cuántas imágenes se guardan sin que nadie las necesite para descifrar.
    keep: usize = 1,
    /// La primera que todavía puede hacer falta enseñar.
    wanted: u32 = 0,
    /// En cuadros grandes, y en cuadros de cuatro.
    wide: usize = 0,
    tall: usize = 0,
    wide4: usize = 0,
    tall4: usize = 0,
    stride: usize = 0,
    /// El turno de cada cuadro de cuatro: lo que tiene uno menor ya se ha descifrado.
    turns: []u32 = &.{},
    /// El cuadro grande de cada turno, al revés, y en qué parte de la imagen está.
    places: []u32 = &.{},
    puts: []u32 = &.{},
    tiles: []u16 = &.{},
    copy: []align(64) u8 = &.{},
    /// Cómo se reparte la imagen en `places`.
    laid: ?Tiles = null,
    clean: List(u8) = .empty,
    last: ?*Picture = null,
    /// Momento de la última que no depende de otras más finas.
    before: i32 = 0,
    /// Aún no ha llegado ninguna, o se ha saltado: las que dependen de antes no valen.
    begun: bool = false,
    orphans: bool = false,

    pub fn deinit(d: *Decoder) void {
        for (d.series) |s| if (s) |p| {
            d.a.free(p.needs);
            d.a.destroy(p);
        };
        for (d.looks) |s| if (s) |p| d.a.destroy(p);
        d.drop();
        d.pool.deinit(d.a);
        d.frames.deinit(d.a);
        for (d.spare.items) |f| f.free();
        d.spare.deinit(d.a);
        d.clean.deinit(d.a);
        d.* = undefined;
    }

    /// Deja lo que esté a medias.
    fn quit(d: *Decoder) void {
        while (d.frames.items.len > 0) d.retire();
    }

    /// La primera ya no hace falta.
    fn retire(d: *Decoder) void {
        const f = d.frames.orderedRemove(0);
        f.clear();
        d.spare.appendAssumeCapacity(f);
    }

    fn drop(d: *Decoder) void {
        d.quit();
        for (d.pool.items) |p| p.free(d.a);
        d.pool.clearRetainingCapacity();
        d.last = null;
        d.laid = null;
        inline for (.{ "turns", "places", "puts", "tiles", "copy" }) |f| {
            d.a.free(@field(d, f));
            @field(d, f) = &.{};
        }
        d.wide = 0;
        d.tall = 0;
        d.current = null;
    }

    fn no(d: *Decoder, why: []const u8) Failure {
        d.why = why;
        return error.Unsupported;
    }

    /// La cabecera de la pista (`hvcC`).
    pub fn setup(d: *Decoder, head: []const u8) Failure!void {
        if (head.len < 23) return error.Damaged;
        d.prefix = @as(usize, head[21] & 3) + 1;
        var at: usize = 23;
        for (0..head[22]) |_| {
            if (at + 3 > head.len) return error.Damaged;
            const n = std.mem.readInt(u16, head[at + 1 ..][0..2], .big);
            at += 3;
            for (0..n) |_| {
                if (at + 2 > head.len) return error.Damaged;
                const size = std.mem.readInt(u16, head[at..][0..2], .big);
                at += 2;
                if (at + size > head.len) return error.Damaged;
                d.piece(head[at..][0..size], null) catch |e| switch (e) {
                    error.Later => unreachable,
                    else => |own| return own,
                };
                at += size;
            }
        }
    }

    /// Antes de saltar a una imagen que no depende de otras.
    pub fn restart(d: *Decoder) void {
        d.quit();
        for (d.pool.items) |p| p.kind = .none;
        d.begun = false;
    }

    /// La que se pidió con ese número, si todavía se guarda.
    pub fn find(d: *const Decoder, tag: u32) ?*const Picture {
        for (d.pool.items) |p| if (p.ready and p.tag == tag) return p;
        return null;
    }

    /// Una imagen entera, tal como va en el archivo.
    pub fn decode(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        d.quit();
        _ = try d.feed(data, tag);
        try d.advance();
    }

    /// Apunta la siguiente imagen del archivo y lee sus cabeceras. Si es falso, no se puede
    /// hasta acabar las que hay.
    pub fn feed(d: *Decoder, data: []const u8, tag: u32) Failure!bool {
        try d.frames.ensureUnusedCapacity(d.a, 1);
        try d.spare.ensureUnusedCapacity(d.a, d.frames.items.len + 1);
        const f = d.spare.pop() orelse blk: {
            const f = try d.a.create(Frame);
            f.* = .{ .d = d, .clean = .init(d.a) };
            break :blk f;
        };
        f.tag = tag;
        d.frames.appendAssumeCapacity(f);
        d.readHeads(f, data) catch |e| switch (e) {
            error.Later => {
                _ = d.frames.pop();
                f.clear();
                d.spare.appendAssumeCapacity(f);
                return false;
            },
            // Se dirá cuando le toque.
            error.Damaged => f.failed = error.Damaged,
            error.Unsupported => f.failed = error.Unsupported,
            error.OutOfMemory => f.failed = error.OutOfMemory,
        };
        return true;
    }

    fn readHeads(d: *Decoder, f: *Frame, data: []const u8) (Failure || error{Later})!void {
        var at: usize = 0;
        while (at + d.prefix <= data.len) {
            var size: usize = 0;
            for (data[at..][0..d.prefix]) |c| size = size << 8 | c;
            at += d.prefix;
            const have = @min(size, data.len - at);
            d.piece(data[at..][0..have], f) catch |e| switch (e) {
                // Un trozo dañado no estropea los demás.
                error.Damaged => {},
                else => return e,
            };
            at += have;
        }
        if (f.picture == null) return error.Damaged;
        if (f.now.ten) f.work = .{ .ten = .init(f) } else f.work = .{ .eight = .init(f) };
    }

    /// Acaba la primera de las apuntadas, y de paso va leyendo las siguientes.
    pub fn advance(d: *Decoder) Failure!void {
        const f = d.frames.items[0];
        defer d.retire();
        // Lo demás sigue siendo de quien la pidió: una que falla se queda sin enseñar.
        if (f.failed) |e| return e;
        const p = f.picture.?;
        crew.run(d.frames.items.len + d.tall, d, Decoder.share);
        if (f.failed) |e| return e;
        if (f.done < d.wide * d.tall) d.patch(p);
        if (f.now.ten) Finish(10).run(f) else Finish(8).run(f);
        p.ready = true;
        d.last = p;
    }

    /// Lo que hace cada hilo: leer una imagen, o dibujar una fila de la primera.
    fn share(d: *Decoder, i: usize) void {
        const all = d.frames.items;
        const total = d.wide * d.tall;
        if (i < all.len) return all[i].parse(if (i == 0) total else total * (all.len - i) / all.len);
        const f = all[0];
        switch (f.work) {
            .none => {},
            inline else => |*w| w.draw(i - all.len),
        }
    }

    fn piece(d: *Decoder, data: []const u8, frame: ?*Frame) (Failure || error{Later})!void {
        if (data.len < 2) return;
        const kind = data[0] >> 1 & 63;
        // Aquí acaba una serie: lo que venga no depende de lo anterior.
        if (kind == 36 or kind == 37) d.begun = false;
        if (data.len < 3) return;
        // Las capas de más son para otras formas de verlo.
        if (data[0] & 1 != 0 or data[1] >> 3 != 0) return;
        switch (kind) {
            0...9, 16...21 => if (frame) |f| {
                // Se lee más tarde, así que cada trozo necesita su sitio.
                var own: List(u8) = .empty;
                try d.readSlice(f, try entropy.plain(&own, f.clean.allocator(), data[2..]), kind, data[1] & 7);
            },
            33 => try d.readSeries(try entropy.plain(&d.clean, d.a, data[2..])),
            34 => try d.readLook(try entropy.plain(&d.clean, d.a, data[2..])),
            else => {},
        }
    }

    // ---------------------------------------------------- lo que dicen ellas

    fn readScales(b: *Bits, s: *Scales) Failure!void {
        for (0..4) |size| {
            var k: usize = 0;
            while (k < 6) : (k += if (size == 3) 3 else 1) {
                const n: usize = if (size == 0) 16 else 64;
                const own: []u8 = if (size == 0) &s.four[k] else &s.rest[size - 1][k];
                if (!b.flag()) {
                    const back = try b.below(5) * @as(u32, if (size == 3) 3 else 1);
                    if (back > k) return error.Damaged;
                    if (back == 0) {
                        if (size == 0) @memset(own, 16) else @memcpy(own, &codes.scales[k / 3]);
                        if (size > 1) s.first[size - 1][k] = 16;
                    } else {
                        @memcpy(own, if (size == 0) &s.four[k - back] else &s.rest[size - 1][k - back]);
                        if (size > 1) s.first[size - 1][k] = s.first[size - 1][k - back];
                    }
                    continue;
                }
                var next: i32 = 8;
                if (size > 1) {
                    next = 8 +% b.signed();
                    s.first[size - 1][k] = @intCast(@mod(next, 256));
                }
                for (own[0..n]) |*o| {
                    next = @mod(next +% b.signed(), 256);
                    o.* = @intCast(next);
                }
            }
        }
    }

    fn readNeeds(b: *Bits, all: []const Needs, own: bool) Failure!Needs {
        const index = all.len;
        var out: Needs = .{};
        if (index > 0 and b.flag()) {
            const back = if (own) try b.below(@intCast(index - 1)) + 1 else 1;
            const from = &all[index - back];
            const less = b.flag();
            const size: i32 = @intCast(try b.below(32767) + 1);
            const by = if (less) -size else size;
            var used: [17]bool = undefined;
            var keep: [17]bool = undefined;
            for (0..from.count + 1) |j| {
                used[j] = b.flag();
                keep[j] = used[j] or b.flag();
            }
            var all_by: [17]i32 = undefined;
            @memcpy(all_by[0..from.count], from.by[0..from.count]);
            for (all_by[0..from.count]) |*x| x.* += by;
            all_by[from.count] = by;
            // Las de antes van de la más cercana a la más lejana, y las de después igual.
            for ([_]bool{ true, false }) |early| {
                var order: [17]usize = undefined;
                var n: usize = 0;
                const first = if (early) from.before else 0;
                const last = if (early) from.count else from.before;
                var j = last;
                while (j > first) {
                    j -= 1;
                    order[n] = j;
                    n += 1;
                }
                order[n] = from.count;
                n += 1;
                for (if (early) 0 else from.before..if (early) from.before else from.count) |i| {
                    order[n] = i;
                    n += 1;
                }
                for (order[0..n]) |i| {
                    if (!keep[i] or (if (early) all_by[i] >= 0 else all_by[i] <= 0)) continue;
                    if (out.count == 16) return error.Damaged;
                    out.by[out.count] = all_by[i];
                    out.used[out.count] = used[i];
                    out.count += 1;
                }
                if (early) out.before = out.count;
            }
            return out;
        }
        out.before = try b.below(16);
        out.count = out.before + try b.below(16);
        if (out.count > 16) return error.Damaged;
        var by: i32 = 0;
        for (0..out.count) |i| {
            if (i == out.before) by = 0;
            const step: i32 = @intCast(try b.below(32767) + 1);
            by += if (i < out.before) -step else step;
            out.by[i] = by;
            out.used[i] = b.flag();
        }
        return out;
    }

    fn readSeries(d: *Decoder, data: []const u8) Failure!void {
        var bits = Bits.init(data);
        const b = &bits;
        var s: Series = .{};
        b.skip(4);
        const layers = b.get(3);
        b.skip(1 + 88 + 8);
        var has: [7]u32 = undefined;
        for (has[0..layers]) |*h| h.* = b.get(2);
        if (layers > 0) b.skip(2 * (8 - layers));
        for (has[0..layers]) |h| b.skip(@as(usize, if (h & 2 != 0) 88 else 0) + @as(usize, if (h & 1 != 0) 8 else 0));
        const id = try b.below(15);
        if (b.number() != 1) return d.no("este vídeo guarda el color de una forma que aún no se admite (4:2:2, 4:4:4 o gris)");
        s.width = try b.below(16384);
        s.height = try b.below(16384);
        if (s.width == 0 or s.height == 0) return error.Damaged;
        if (s.width * s.height > 4096 * 2304) return d.no("este vídeo es más grande de lo que se admite (4096 x 2304)");
        if (b.flag()) for (&s.crop) |*c| {
            c.* = try b.below(4096) * 2;
        };
        if (s.crop[0] + s.crop[1] >= s.width or s.crop[2] + s.crop[3] >= s.height) return error.Damaged;
        const depth = b.number();
        if (b.number() != depth or depth != 0 and depth != 2) return d.no("este vídeo no es de ocho ni de diez bits, y aún no se admite");
        s.ten = depth == 2;
        s.order_bits = @intCast(try b.below(12) + 4);
        for (if (b.flag()) 0 else layers..layers + 1) |_| {
            s.most_kept = try b.below(15) + 1;
            _ = b.number();
            _ = b.number();
        }
        s.least = @intCast(try b.below(3) + 3);
        s.cube = s.least + @as(u5, @intCast(try b.below(3)));
        s.turn[0] = @intCast(try b.below(3) + 2);
        s.turn[1] = s.turn[0] + @as(u5, @intCast(try b.below(3)));
        if (s.cube < 4 or s.cube > 6 or s.turn[0] >= s.least or s.turn[1] > 5 or s.turn[1] > s.cube) return error.Damaged;
        if ((s.width | s.height) & ((@as(usize, 1) << s.least) - 1) != 0) return error.Damaged;
        s.cuts = .{ try b.below(4), try b.below(4) };
        s.scaled = b.flag();
        if (s.scaled and b.flag()) try readScales(b, &s.scales);
        s.uneven = b.flag();
        s.tidy = b.flag();
        if (b.flag()) {
            const light: u5 = @intCast(b.get(4) + 1);
            const color: u5 = @intCast(b.get(4) + 1);
            const least: u5 = @intCast(try b.below(2) + 3);
            const most = least + @as(u5, @intCast(try b.below(2)));
            const real: u5 = if (s.ten) 10 else 8;
            if (light > real or color > real or most > 5) return error.Damaged;
            s.raw = .{ .depth = .{ light, color }, .least = least, .most = most, .keep = b.flag() };
        }
        const sets = try b.below(64);
        const needs = try d.a.alloc(Needs, sets);
        errdefer d.a.free(needs);
        for (needs, 0..) |*n, i| n.* = try readNeeds(b, needs[0..i], false);
        s.needs = needs;
        s.distant = b.flag();
        if (s.distant) {
            s.far_count = try b.below(32);
            for (0..s.far_count) |i| {
                s.far[i] = b.some(s.order_bits);
                s.far_used[i] = b.flag();
            }
        }
        s.old_moves = b.flag();
        s.strong = b.flag();
        var skipped = false;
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
            if (b.flag()) for (0..2) |_| {
                _ = b.number();
            };
            b.skip(1);
            if (b.flag()) return d.no("este vídeo es entrelazado, y aún no se admite");
            b.skip(1);
            if (b.flag()) for (0..4) |_| {
                _ = b.number();
            };
            if (b.flag()) {
                b.skip(64);
                if (b.flag()) _ = b.number();
                // Lo que sigue es largo y solo sirve para emitirlo.
                skipped = b.flag();
            }
            if (!skipped and b.flag()) {
                b.skip(3);
                for (0..5) |_| _ = b.number();
            }
        }
        if (b.at > b.end + 8) return error.Damaged;
        if (!skipped and b.flag() and b.get(8) & 0xB0 != 0) return d.no("este vídeo usa ampliaciones de H.265 que aún no se admiten");
        if (d.series[id] == null) d.series[id] = try d.a.create(Series) else d.a.free(d.series[id].?.needs);
        d.series[id].?.* = s;
    }

    fn readLook(d: *Decoder, data: []const u8) Failure!void {
        var bits = Bits.init(data);
        const b = &bits;
        var l: Look = .{};
        const id = try b.below(63);
        l.series = try b.below(15);
        l.follow = b.flag();
        l.output = b.flag();
        l.extra = b.get(3);
        l.hidden = b.flag();
        l.other_start = b.flag();
        for (&l.refs) |*n| n.* = try b.below(14) + 1;
        l.quality = 26 +% b.signed();
        l.closed = b.flag();
        l.flat = b.flag();
        if (b.flag()) l.quality_cuts = @intCast(try b.below(3));
        for (&l.color) |*c| c.* = std.math.clamp(b.signed(), -12, 12);
        l.color_each = b.flag();
        for (&l.weighed) |*w| w.* = b.flag();
        l.pass = b.flag();
        const tiled = b.flag();
        l.rows = b.flag();
        if (tiled) {
            l.tiles = .{ .wide = try b.below(19) + 1, .tall = try b.below(21) + 1, .even = undefined };
            const t = &l.tiles.?;
            t.even = b.flag();
            if (!t.even) {
                for (t.columns[0 .. t.wide - 1]) |*c| c.* = @intCast(try b.below(1024) + 1);
                for (t.rows[0 .. t.tall - 1]) |*c| c.* = @intCast(try b.below(1024) + 1);
            }
            l.across_tiles = b.flag();
        }
        l.across = b.flag();
        if (b.flag()) {
            l.soft_each = b.flag();
            l.hard = b.flag();
            if (!l.hard) for (&l.plus) |*p| {
                p.* = std.math.clamp(b.signed(), -6, 6) * 2;
            };
        }
        if (b.flag()) {
            l.scales = .{};
            try readScales(b, &l.scales.?);
        }
        l.listed = b.flag();
        l.merge = @intCast(try b.below(4) + 2);
        l.more = b.flag();
        if (b.at > b.end + 8) return error.Damaged;
        if (b.flag() and b.get(8) & 0xB0 != 0) return d.no("este vídeo usa ampliaciones de H.265 que aún no se admiten");
        if (d.looks[id] == null) d.looks[id] = try d.a.create(Look);
        d.looks[id].?.* = l;
    }

    // --------------------------------------------------------- las imágenes

    /// Bytes de cada punto.
    fn grain(d: *const Decoder) usize {
        return if (d.current.?.ten) 2 else 1;
    }

    /// Un plano: dónde empieza, en puntos, y lo que mide cada fila.
    pub fn plane(d: *const Decoder, k: usize) struct { from: usize, stride: usize } {
        const rows = d.tall4 * 4;
        return switch (k) {
            0 => .{ .from = 0, .stride = d.stride },
            1 => .{ .from = d.stride * rows, .stride = d.stride / 2 },
            else => .{ .from = d.stride * rows + d.stride / 2 * (rows / 2), .stride = d.stride / 2 },
        };
    }

    fn resize(d: *Decoder, s: *const Series) (Failure || error{Later})!void {
        const alone = d.frames.items.len == 1;
        const old = d.current;
        const cube = @as(usize, 1) << s.cube;
        const wide = (s.width + cube - 1) / cube;
        const tall = (s.height + cube - 1) / cube;
        if (old == null or old.?.width != s.width or old.?.height != s.height or old.?.cube != s.cube or old.?.ten != s.ten) {
            if (!alone) return error.Later;
            // La que se está empezando no se toca.
            const own = d.frames.pop().?;
            d.drop();
            d.frames.appendAssumeCapacity(own);
            d.current = s.*;
            errdefer d.current = null;
            const n = wide * tall;
            d.wide4 = wide * cube / 4;
            d.tall4 = tall * cube / 4;
            d.stride = d.wide4 * 4 + 64;
            const n4 = d.wide4 * d.tall4;
            d.turns = try d.a.alloc(u32, n4);
            d.places = try d.a.alloc(u32, n);
            d.puts = try d.a.alloc(u32, n);
            d.tiles = try d.a.alloc(u16, n);
            d.copy = try d.a.alignedAlloc(u8, 64, d.stride * d.tall4 * 6 * d.grain() + 64);
            d.fog(d.copy);
            d.wide = wide;
            d.tall = tall;
        }
        d.current = s.*;
        // La original se puede cambiar antes de acabar la imagen.
        d.current.?.needs = &.{};
    }

    /// En qué orden van los cuadros grandes, que cambia si la imagen va partida.
    fn arrange(d: *Decoder, l: *const Look) (Failure || error{Later})!void {
        const wanted = l.tiles orelse Tiles{ .wide = 1, .tall = 1, .even = true };
        if (d.laid) |*o| if (o.same(&wanted)) return;
        if (d.frames.items.len > 1) return error.Later;
        d.laid = null;
        var columns: [22]usize = undefined;
        var rows: [24]usize = undefined;
        var wide: usize = 1;
        var tall: usize = 1;
        columns[0] = 0;
        rows[0] = 0;
        columns[1] = d.wide;
        rows[1] = d.tall;
        if (l.tiles) |*t| {
            wide = t.wide;
            tall = t.tall;
            if (wide > d.wide or tall > d.tall) return error.Damaged;
            for (0..wide) |i| columns[i + 1] = if (t.even) (i + 1) * d.wide / wide else if (i + 1 == wide) d.wide else columns[i] + t.columns[i];
            for (0..tall) |i| rows[i + 1] = if (t.even) (i + 1) * d.tall / tall else if (i + 1 == tall) d.tall else rows[i] + t.rows[i];
            for (0..wide) |i| if (columns[i + 1] <= columns[i] or columns[i + 1] > d.wide) return error.Damaged;
            for (0..tall) |i| if (rows[i + 1] <= rows[i] or rows[i + 1] > d.tall) return error.Damaged;
        }
        var n: u32 = 0;
        for (0..tall) |r| for (0..wide) |c| for (rows[r]..rows[r + 1]) |y| for (columns[c]..columns[c + 1]) |x| {
            const at = y * d.wide + x;
            d.places[n] = @intCast(at);
            d.puts[at] = n;
            d.tiles[at] = @intCast(r * wide + c);
            n += 1;
        };
        const cube = d.current.?.cube - 2;
        const mask = (@as(usize, 1) << cube) - 1;
        for (0..d.tall4) |y| for (0..d.wide4) |x| {
            var turn: u32 = d.puts[(y >> cube) * d.wide + (x >> cube)] << (2 * cube);
            for (0..cube) |k| {
                const bit: u5 = @intCast(k);
                turn |= @as(u32, @intCast((x & mask) >> bit & 1)) << (2 * bit) | @as(u32, @intCast((y & mask) >> bit & 1)) << (2 * bit + 1);
            }
            d.turns[y * d.wide4 + x] = turn;
        };
        d.laid = wanted;
    }

    /// Un sitio para otra imagen: uno que ya no use nadie, o uno nuevo.
    fn room(d: *Decoder) Failure!*Picture {
        const size = d.stride * d.tall4 * 6 * d.grain() + 64;
        // Las que ya se han visto sirven para ir hacia atrás: se guardan unas pocas.
        const seen = std.math.clamp((60 << 20) / size, 1, d.keep);
        var counts = [2]usize{ 0, 0 };
        var spare: [2]?*Picture = .{ null, null };
        for (d.pool.items) |p| {
            if (p.kind != .none or p == d.last or p.held > 0) continue;
            if (!p.ready) return p;
            // De las vistas sobra la más antigua, y de las que faltan, la que más tardará.
            const later = p.tag >= d.wanted;
            const i = @intFromBool(later);
            counts[i] += 1;
            if (spare[i] == null or (p.tag > spare[i].?.tag) == later) spare[i] = p;
        }
        if (counts[0] >= seen) return spare[0].?;
        if (counts[1] >= d.keep) return spare[1].?;
        const p = try d.a.create(Picture);
        errdefer d.a.destroy(p);
        const data = try d.a.alignedAlloc(u8, 64, size);
        errdefer d.a.free(data);
        // En un archivo dañado puede quedar un cuadro sin descifrar: que se vea gris y no lo que hubiera.
        d.fog(data);
        const motions = try d.a.alloc(Motion, d.wide4 * d.tall4);
        errdefer d.a.free(motions);
        const pieces = try d.a.alloc(u16, d.wide * d.tall);
        errdefer d.a.free(pieces);
        p.* = .{ .data = data, .motions = motions, .pieces = pieces };
        try d.pool.append(d.a, p);
        return p;
    }

    fn blank(d: *Decoder, order: i32) Failure!*Picture {
        const p = try d.room();
        @memset(p.motions, .{});
        @memset(p.pieces, nobody);
        p.aims.clearRetainingCapacity();
        p.ready = false;
        p.kind = .none;
        p.order = order;
        p.heard = .init(0);
        return p;
    }

    /// Una que falta: se tapa con la última.
    fn stand(d: *Decoder, order: i32) (Failure || error{Later})!*Picture {
        // Se tapa con la última acabada, así que no puede haber otras a medias.
        if (d.frames.items.len > 1) return error.Later;
        const p = try d.blank(order);
        p.heard = .init(std.math.maxInt(u32));
        if (d.last) |l| @memcpy(p.data, l.data) else d.fog(p.data);
        return p;
    }

    fn fog(d: *const Decoder, data: []align(64) u8) void {
        if (d.current.?.ten) @memset(std.mem.bytesAsSlice(u16, data), 512) else @memset(data, 128);
    }

    fn readSlice(d: *Decoder, f_: *Frame, data: []const u8, nal: u32, layer: u32) (Failure || error{Later})!void {
        var bits = Bits.init(data);
        const b = &bits;
        const first = b.flag();
        const alone = nal >= 16;
        if (alone) b.skip(1);
        const look = d.looks[try b.below(63)] orelse return error.Damaged;
        const from = d.series[look.series] orelse return error.Damaged;
        if (first == (f_.picture != null)) return error.Damaged;
        if (first) {
            if (nal == 8 or nal == 9) if (d.orphans) return error.Damaged;
            if (!alone and !d.begun) return error.Damaged;
            try d.resize(from);
            try d.arrange(look);
            f_.now = d.current.?;
            f_.look = look.*;
            f_.scales = (if (look.scales) |*s| s else &from.scales).laid();
            try f_.fit(d.wide4 * d.tall4, d.wide * d.tall, d.tall);
        }
        const l = &f_.look;
        const now = &f_.now;
        const total = d.wide * d.tall;
        var follow = false;
        var start: usize = 0;
        if (!first) {
            if (l.follow) follow = b.flag();
            start = b.some(sizeOf(total));
            if (start >= total) return error.Damaged;
        }
        if (follow and f_.softs.items.len == 0) return error.Damaged;
        var s: Slice = undefined;
        if (!follow) {
            s = .{ .owner = @intCast(start) };
            b.skip(l.extra);
            s.kind = @enumFromInt(try b.below(2));
            if (l.output) b.skip(1);
            var order: i32 = 0;
            var needs: Needs = .{};
            var far: [33]struct { order: i32, whole: bool, used: bool } = undefined;
            var fars: usize = 0;
            if (nal != 19 and nal != 20) {
                const many = @as(i32, 1) << now.order_bits;
                const low: i32 = @intCast(b.some(now.order_bits));
                var high: i32 = 0;
                if (!(alone and !d.begun)) {
                    const old = d.before & (many - 1);
                    high = d.before - old;
                    if (low < old and old - low >= many >> 1) high +%= many else if (low > old and low - old > many >> 1) high -%= many;
                }
                order = high +% low;
                if (!b.flag()) needs = try readNeeds(b, from.needs, true) else {
                    const n = from.needs.len;
                    if (n == 0) return error.Damaged;
                    const which = if (n > 1) b.some(sizeOf(n)) else 0;
                    if (which >= n) return error.Damaged;
                    needs = from.needs[which];
                }
                if (now.distant) {
                    const known = if (now.far_count > 0) try b.below(32) else 0;
                    fars = known + try b.below(32);
                    if (fars > 16) return error.Damaged;
                    var cycle: i32 = 0;
                    for (far[0..fars], 0..) |*f, i| {
                        if (i < known) {
                            const which = if (now.far_count > 1) b.some(sizeOf(now.far_count)) else 0;
                            if (which >= now.far_count) return error.Damaged;
                            f.order = @intCast(now.far[which]);
                            f.used = now.far_used[which];
                        } else {
                            f.order = @intCast(b.some(now.order_bits));
                            f.used = b.flag();
                        }
                        f.whole = b.flag();
                        if (i == 0 or i == known) cycle = 0;
                        if (f.whole) {
                            cycle +%= @intCast(b.number());
                            f.order +%= order -% cycle *% many -% (order & (many - 1));
                        }
                    }
                }
                if (now.old_moves) s.old_moves = b.flag();
            }
            if (first) {
                if (alone) {
                    d.orphans = !d.begun or nal <= 20;
                    if (d.orphans) for (d.pool.items) |p| {
                        p.kind = .none;
                    };
                    d.begun = true;
                }
                if (layer == 1 and (alone or nal < 6 and nal & 1 == 1)) d.before = order;
            } else if (f_.picture.?.order != order) return error.Damaged;

            // Las que hacen falta: antes, después y de hace mucho.
            var sets: [3][16]*Picture = undefined;
            var sizes: [3]usize = @splat(0);
            if (first) for (d.pool.items) |p| {
                p.ready = p.ready and p.tag != f_.tag;
            };
            const own = f_.picture;
            for (d.pool.items) |p| if (p != own and first) {
                const wanted = for (needs.by[0..needs.count]) |x| {
                    if (p.kind == .short and p.order == order +% x) break true;
                } else for (far[0..fars]) |f| {
                    if (p.kind != .none and (if (f.whole) p.order else p.order & ((@as(i32, 1) << now.order_bits) - 1)) == f.order) {
                        break true;
                    }
                } else false;
                if (!wanted) p.kind = .none;
            };
            for (far[0..fars]) |f| {
                const mask = (@as(i32, 1) << now.order_bits) - 1;
                const p = for (d.pool.items) |p| {
                    if (p.kind != .none and p != own and (if (f.whole) p.order else p.order & mask) == f.order) break p;
                } else if (f.used) try d.stand(f.order) else continue;
                p.kind = .long;
                if (!f.used) continue;
                if (sizes[2] == 16) return error.Damaged;
                sets[2][sizes[2]] = p;
                sizes[2] += 1;
            }
            for (needs.by[0..needs.count], needs.used[0..needs.count], 0..) |x, used, i| {
                const p = for (d.pool.items) |p| {
                    if (p.kind == .short and p != own and p.order == order +% x) break p;
                } else if (used) try d.stand(order +% x) else continue;
                p.kind = .short;
                if (!used) continue;
                const k = @intFromBool(i >= needs.before);
                sets[k][sizes[k]] = p;
                sizes[k] += 1;
            }
            if (first) {
                const p = try d.blank(order);
                try f_.hold(p);
                f_.picture = p;
                p.tag = f_.tag;
                p.kind = .short;
                @memset(f_.units, .{});
                @memset(f_.tidies, .{});
                for (f_.read, f_.drawn) |*v, *o| {
                    v.* = .init(0);
                    o.* = .init(0);
                }
            }
            const picture = f_.picture.?;
            for (&sets, sizes) |*set, n| for (set[0..n]) |p| if (std.mem.indexOfScalar(*Picture, f_.held.items, p) == null) try f_.hold(p);

            if (now.tidy) s.tidy = .{ b.flag(), b.flag() };
            var aims: Aims = .{};
            if (s.kind != .i) {
                s.counts = l.refs;
                if (b.flag()) {
                    s.counts[0] = try b.below(14) + 1;
                    if (s.kind == .b) s.counts[1] = try b.below(14) + 1;
                }
                if (s.kind == .p) s.counts[1] = 0;
                const all = sizes[0] + sizes[1] + sizes[2];
                if (all == 0 or all > 16) return error.Damaged;
                const lists: usize = if (s.kind == .b) 2 else 1;
                var asked: [2][16]u32 = undefined;
                var listed: [2]bool = @splat(false);
                if (l.listed and all > 1) for (0..lists) |k| {
                    listed[k] = b.flag();
                    if (listed[k]) for (asked[k][0..s.counts[k]]) |*x| {
                        x.* = b.some(sizeOf(all));
                        if (x.* >= all) return error.Damaged;
                    };
                };
                s.onward = true;
                for (0..lists) |k| {
                    var line_: [16]*Picture = undefined;
                    var n: usize = 0;
                    for (if (k == 0) [3]usize{ 0, 1, 2 } else [3]usize{ 1, 0, 2 }) |set| for (sets[set][0..sizes[set]]) |p| {
                        line_[n] = p;
                        n += 1;
                    };
                    for (0..s.counts[k]) |i| {
                        const p = line_[if (listed[k]) asked[k][i] else i % all];
                        s.lists[k][i] = p;
                        aims.when[k][i] = p.order;
                        aims.long[k][i] = p.kind == .long;
                        s.onward = s.onward and p.order <= order;
                    }
                }
                if (s.kind == .b) s.zero_other = b.flag();
                if (l.other_start) s.other_start = b.flag();
                if (s.old_moves) {
                    if (s.kind == .b) s.from_first = b.flag();
                    const k: usize = @intFromBool(!s.from_first);
                    const which = if (s.counts[k] > 1) try b.below(@intCast(s.counts[k] - 1)) else 0;
                    s.source = s.lists[k][which];
                }
                s.weighed = l.weighed[@intFromBool(s.kind == .b)];
                if (s.weighed) try readWeights(b, &s, now.ten);
                s.merges = 5 - try b.below(4);
            }
            s.quality = l.quality +% b.signed();
            if (s.quality > 51 or s.quality < if (now.ten) @as(i32, -12) else 0) return error.Damaged;
            s.color = l.color;
            if (l.color_each) for (&s.color) |*c| {
                c.* += std.math.clamp(b.signed(), -12, 12);
            };
            s.hard = l.hard;
            s.plus = l.plus;
            if (l.soft_each and b.flag()) {
                s.hard = b.flag();
                if (!s.hard) for (&s.plus) |*p| {
                    p.* = std.math.clamp(b.signed(), -6, 6) * 2;
                };
            }
            s.across = l.across;
            if (l.across and (s.tidy[0] or s.tidy[1] or !s.hard)) s.across = b.flag();
            f_.tidied = f_.tidied or s.tidy[0] or s.tidy[1];
            if (f_.softs.items.len >= nobody) return error.Damaged;
            s.long = aims.long;
            try picture.aims.append(d.a, aims);
            try f_.softs.append(d.a, .{ .portion = f_.portions.items.len, .owner = s.owner, .plus = s.plus, .across = s.across });
        } else s = f_.portions.getLast().slice;
        if (l.tiles != null or l.rows) {
            const n = try b.below(@intCast(total));
            if (n > 0) {
                const size = try b.below(31) + 1;
                b.skip(n * size);
            }
        }
        if (l.more) b.skip(8 * try b.below(256));
        if (!b.flag()) return error.Damaged;
        const at = (b.at + 7) / 8;
        if (at >= data.len - entropy.spare) return error.Damaged;
        try f_.portions.append(d.a, .{ .slice = s, .data = data, .at = at, .start = start, .follow = follow, .piece = @intCast(f_.softs.items.len - 1) });
    }

    fn readWeights(b: *Bits, s: *Slice, ten: bool) Failure!void {
        const light = try b.below(7);
        const color = @as(i32, @intCast(light)) + b.signed();
        if (color < 0 or color > 7) return error.Damaged;
        s.shift = .{ @intCast(light), @intCast(color) };
        const grow: i32 = if (ten) 4 else 1;
        for (0..if (s.kind == .b) @as(usize, 2) else 1) |k| {
            const n = s.counts[k];
            var has: [2][16]bool = undefined;
            for (&has) |*h| for (h[0..n]) |*x| {
                x.* = b.flag();
            };
            for (s.weights[k][0..n], 0..) |*w, i| {
                const one = [2]i32{ @as(i32, 1) << s.shift[0], @as(i32, 1) << s.shift[1] };
                w.* = .{ .{ one[0], 0 }, .{ one[1], 0 }, .{ one[1], 0 } };
                if (has[0][i]) {
                    w[0][0] += std.math.clamp(b.signed(), -128, 127);
                    w[0][1] = std.math.clamp(b.signed(), -128, 127) * grow;
                }
                if (has[1][i]) for (w[1..]) |*c| {
                    c[0] += std.math.clamp(b.signed(), -128, 127);
                    const plus = std.math.clamp(b.signed(), -512, 511);
                    c[1] = std.math.clamp(128 + plus - ((128 * c[0]) >> s.shift[1]), -128, 127) * grow;
                };
            }
        }
    }

    // --------------------------------------------------------- al terminar

    /// Los cuadros que no han llegado se copian de la anterior.
    fn patch(d: *Decoder, p: *Picture) void {
        const grain_ = d.grain();
        const cube = @as(usize, 1) << d.current.?.cube;
        for (p.pieces, 0..) |own, i| {
            if (own != nobody) continue;
            for (0..3) |k| {
                const at = d.plane(k);
                const n = if (k == 0) cube else cube / 2;
                for (0..n) |y| {
                    const from = (at.from + (i / d.wide * n + y) * at.stride + i % d.wide * n) * grain_;
                    const out = p.data[from..][0 .. n * grain_];
                    if (d.last) |l| @memcpy(out, l.data[from..][0..out.len]) else if (grain_ == 2) @memset(std.mem.bytesAsSlice(u16, @as([]align(2) u8, @alignCast(out))), 512) else @memset(out, 128);
                }
            }
        }
    }
};

// ------------------------------------------------------------- junturas

fn Finish(comptime depth: comptime_int) type {
    return struct {
        const P = Pixels(depth);
        const T = P.T;

        fn run(f: *Frame) void {
            crew.run(f.d.tall, f, sides);
            crew.run(f.d.tall, f, tops);
            if (!f.tidied) return;
            crew.run(f.d.tall, f, copy);
            crew.run(f.d.tall, f, tidy);
        }

        fn sides(f: *Frame, row: usize) void {
            soften(f, row, false);
        }
        fn tops(f: *Frame, row: usize) void {
            soften(f, row, true);
        }

        fn points(data: []align(64) u8) [*]T {
            return @ptrCast(data.ptr);
        }

        fn soften(f: *Frame, row: usize, comptime flat: bool) void {
            @setRuntimeSafety(false);
            const p = f.picture.?;
            const s = &f.now;
            const cube = s.cube - 2;
            const all = points(p.data);
            const bits: [2]u8 = if (flat) .{ 2, 8 } else .{ 1, 4 };
            const back = if (flat) f.d.wide4 else 1;
            const one: usize = if (flat) 1 else f.d.stride;
            const over: usize = if (flat) f.d.stride else 1;
            var y = row << cube;
            while (y < @min((row + 1) << cube, s.height / 4)) : (y += if (flat) 2 else 1) {
                var x: usize = 0;
                while (x < s.width / 4) : (x += if (flat) 1 else 2) {
                    const at = y * f.d.wide4 + x;
                    const u = f.units[at];
                    if (u.edges & (bits[0] | bits[1]) == 0) continue;
                    const o = f.units[at - back];
                    var force: i32 = 0;
                    if (u.kind == .inner or o.kind == .inner) force = 2 else if (u.edges & bits[0] != 0 and (u.filled or o.filled)) force = 1 else {
                        const mine = &p.aims.items[p.pieces[(y >> cube) * f.d.wide + (x >> cube)]];
                        const px = if (flat) x else x - 1;
                        const py = if (flat) y - 1 else y;
                        const other = &p.aims.items[p.pieces[(py >> cube) * f.d.wide + (px >> cube)]];
                        force = @intFromBool(differ(&p.motions[at], mine, &p.motions[at - back], other));
                    }
                    if (force == 0) continue;
                    const soft = &f.softs.items[p.pieces[(y >> cube) * f.d.wide + (x >> cube)]];
                    const keep = [2]bool{ o.keep, u.keep };
                    const mean = (@as(i32, u.quality) + o.quality + 1) >> 1;
                    const scale = 1 << (depth - 8);
                    const most = codes.edge_most[@intCast(std.math.clamp(mean + soft.plus[0], 0, 51))];
                    const step = codes.edge_step[@intCast(std.math.clamp(mean + 2 * (force - 1) + soft.plus[1], 0, 53))];
                    P.soften(all + y * 4 * f.d.stride + x * 4, one, over, @as(i32, most) * scale, @as(i32, step) * scale, keep);
                    // El color, cada dieciséis puntos y solo entre los que se adivinan por dentro.
                    if (force < 2 or (if (flat) y else x) & 3 != 0) continue;
                    for (1..3) |k| {
                        const to = f.d.plane(k);
                        const q = colorQuality(mean + f.look.color[k - 1]);
                        const c = codes.edge_step[@intCast(std.math.clamp(q + 2 + soft.plus[1], 0, 53))];
                        const at_c = all + to.from + y * 2 * to.stride + x * 2;
                        P.softenColor(at_c, if (flat) 1 else to.stride, if (flat) to.stride else 1, @as(i32, c) * scale, keep);
                    }
                }
            }
        }

        fn copy(f: *Frame, row: usize) void {
            const n = f.d.tall4 * 4 / f.d.tall;
            for (0..3) |k| {
                const at = f.d.plane(k);
                const h = if (k == 0) n else n / 2;
                const from = (at.from + row * h * at.stride) * @sizeOf(T);
                const size = h * at.stride * @sizeOf(T);
                @memcpy(f.d.copy[from..][0..size], f.picture.?.data[from..][0..size]);
            }
        }

        fn tidy(f: *Frame, row: usize) void {
            const p = f.picture.?;
            const s = &f.now;
            for (0..f.d.wide) |column| {
                const i = row * f.d.wide + column;
                const t = &f.tidies[i];
                for (0..3) |k| {
                    if (t.kind[k] == 0) continue;
                    const half: u5 = @intFromBool(k > 0);
                    const n = @as(usize, 1) << (s.cube - half);
                    const at = f.d.plane(k);
                    const x = column * n;
                    const y = row * n;
                    var w = @min(n, (s.width >> half) - x);
                    var h = @min(n, (s.height >> half) - y);
                    const from = at.from + y * at.stride + x;
                    var out = points(p.data) + from;
                    var in: [*]const T = points(f.d.copy) + from;
                    if (t.kind[k] == 1) {
                        P.byTone(out, in, at.stride, w, h, t.first[k], &t.plus[k]);
                    } else {
                        const steps = [4]usize{ 1, at.stride, at.stride + 1, at.stride - 1 };
                        const step = steps[t.first[k]];
                        // Por fuera de la imagen no hay con quién comparar, ni a veces en otro trozo.
                        var open: [3][3]bool = undefined;
                        for (0..3) |j| for (0..3) |m| {
                            open[j][m] = reach(f, column, row, m, j);
                        };
                        const across = t.first[k] != 1;
                        const down = t.first[k] != 0;
                        // Lo de dentro de una vez, y los bordes punto a punto.
                        rim(out, in, at.stride, w, h, step, &t.plus[k], &open, across, down);
                        const left: usize = @intFromBool(across);
                        const top: usize = @intFromBool(down);
                        if (w > 2 * left and h > 2 * top) {
                            out += top * at.stride + left;
                            in += top * at.stride + left;
                            w -= 2 * left;
                            h -= 2 * top;
                            P.byShape(out, in, at.stride, w, h, step, &t.plus[k]);
                        }
                    }
                    if (s.raw != null and s.raw.?.keep or f.look.pass) restore(f, i, k);
                }
            }
        }

        /// Los bordes de un cuadro.
        fn rim(out: [*]T, in: [*]const T, stride: usize, w: usize, h: usize, step: usize, plus: *const [4]i16, open: *const [3][3]bool, across: bool, down: bool) void {
            const dx: isize = if (!across) 0 else if (step == stride - 1) 1 else -1;
            const dy: isize = if (down) -1 else 0;
            for (0..h) |y| {
                const edge = down and (y == 0 or y == h - 1);
                var x: usize = 0;
                while (x < w) : (x += if (edge or x == w - 1 or w == 1) 1 else w - 1) {
                    if (!edge and !across) break;
                    const free = for ([2]isize{ 1, -1 }) |sign| {
                        const u = @as(isize, @intCast(x)) + dx * sign;
                        const v = @as(isize, @intCast(y)) + dy * sign;
                        const m: usize = if (u < 0) 0 else if (u >= w) 2 else 1;
                        const j: usize = if (v < 0) 0 else if (v >= h) 2 else 1;
                        if (!open[j][m]) break false;
                    } else true;
                    if (free) P.byShape(out + y * stride + x, in + y * stride + x, stride, 1, 1, step, plus);
                }
            }
        }

        /// Si desde un cuadro se puede mirar al de al lado; el 1 es el mismo.
        fn reach(f: *const Frame, column: usize, row: usize, m: usize, j: usize) bool {
            if (m == 1 and j == 1) return true;
            const x = column + m;
            const y = row + j;
            if (x == 0 or y == 0 or x > f.d.wide or y > f.d.tall) return false;
            const p = f.picture.?;
            const own = row * f.d.wide + column;
            const other = (y - 1) * f.d.wide + x - 1;
            if (p.pieces[own] == nobody or p.pieces[other] == nobody) return false;
            const a = &f.softs.items[p.pieces[own]];
            const b = &f.softs.items[p.pieces[other]];
            if (a.owner != b.owner and !(if (f.d.puts[own] > f.d.puts[other]) a else b).across) return false;
            return f.look.across_tiles or f.d.tiles[own] == f.d.tiles[other];
        }

        /// Lo que va sin pérdida se deja como estaba.
        fn restore(f: *Frame, i: usize, k: usize) void {
            const cube = f.now.cube - 2;
            const n = @as(usize, 1) << cube;
            const at = f.d.plane(k);
            const size: usize = if (k == 0) 4 else 2;
            for (0..n) |v| for (0..n) |u| {
                const x = (i % f.d.wide << cube) + u;
                const y = (i / f.d.wide << cube) + v;
                if (!f.units[y * f.d.wide4 + x].keep) continue;
                for (0..size) |j| {
                    const from = at.from + (y * size + j) * at.stride + x * size;
                    @memcpy((points(f.picture.?.data) + from)[0..size], (points(f.d.copy) + from)[0..size]);
                }
            };
        }

        /// Si dos trozos que se tocan vienen de sitios distintos.
        fn differ(a: *const Motion, aims: *const Aims, b: *const Motion, other: *const Aims) bool {
            const none = std.math.minInt(i32);
            var x: [2]i32 = undefined;
            var y: [2]i32 = undefined;
            for (0..2) |k| {
                x[k] = if (a.refs[k] >= 0) aims.when[k][@intCast(a.refs[k])] else none;
                y[k] = if (b.refs[k] >= 0) other.when[k][@intCast(b.refs[k])] else none;
            }
            const straight = x[0] == y[0] and x[1] == y[1];
            const crossed = x[0] == y[1] and x[1] == y[0];
            if (!straight and !crossed) return true;
            const s = (x[0] == none or !far(a.moves[0], b.moves[0])) and (x[1] == none or !far(a.moves[1], b.moves[1]));
            const c = (x[0] == none or !far(a.moves[0], b.moves[1])) and (x[1] == none or !far(a.moves[1], b.moves[0]));
            return !(straight and s or crossed and c);
        }

        fn far(a: Move, b: Move) bool {
            return @abs(@as(i32, a[0]) - b[0]) >= 4 or @abs(@as(i32, a[1]) - b[1]) >= 4;
        }
    };
}

fn colorQuality(q: i32) i32 {
    return if (q < 30) q else if (q >= 43) q - 6 else codes.color_quality[@intCast(q - 30)];
}

// ---------------------------------------------------- lo que va en el archivo

const Shape = enum { whole, flat, tall, four, flat_up, flat_down, tall_left, tall_right };

/// Un trozo que se mueve, en puntos.
const Part = struct { x: usize, y: usize, w: usize, h: usize };

/// Con qué se mira cada valor de un grupo de 4x4 según los grupos que ya tienen algo.
const places4 = blk: {
    var out: [4][16]u8 = undefined;
    for (0..16) |i| {
        const x = i % 4;
        const y = i / 4;
        out[0][i] = if (x + y == 0) 2 else if (x + y < 3) 1 else 0;
        out[1][i] = if (y == 0) 2 else if (y == 1) 1 else 0;
        out[2][i] = if (x == 0) 2 else if (x == 1) 1 else 0;
        out[3][i] = 2;
    }
    break :blk out;
};
const small4 = [16]u8{ 0, 1, 4, 5, 2, 3, 4, 5, 6, 6, 8, 8, 7, 7, 8, 8 };

fn begin(kind: usize, quality: i32) entropy.States {
    var out: entropy.States = undefined;
    const q = std.math.clamp(quality, 0, 51);
    for (out[0..Spot.used], codes.starts[kind]) |*s, v| s.* = entropy.fresh((@as(i32, v >> 4) * 5 - 45), (@as(i32, v & 15) << 3) - 16, q);
    return out;
}

/// Lo que pasa de un trozo a otro que sigue con él.
const Carried = struct { states: entropy.States = undefined, row: entropy.States = undefined, quality: i32 = 0 };

fn Work(comptime depth: comptime_int) type {
    return struct {
        const P = Pixels(depth);
        const T = P.T;
        const W = @This();
        const more = 6 * (depth - 8);

        d: *Decoder,
        f: *Frame,
        s: *const Slice,
        now: *const Series,
        look: *const Look,
        p: *Picture,
        c: Counter,
        planes: [3][*]T,
        strides: [3]usize,
        piece: u16,
        /// En cuadros de cuatro.
        wide: usize,
        tall: usize,
        cube: u5,
        /// La calidad: la prevista, la que vale y la del último.
        expected: i32 = 0,
        quality: i32 = 0,
        last: i32 = 0,
        told: bool = false,
        // El cuadro que se está descifrando.
        inner: bool = false,
        pass: bool = false,
        color_mode: u8 = 1,
        coefs: [1024]i16 align(16) = @splat(0),
        // Dónde se va apuntando lo leído.
        sheet: []u32 = &.{},
        sheets: usize = 0,
        put: usize = 0,
        first: usize = 0,

        fn init(f: *Frame) W {
            const d = f.d;
            const p = f.picture.?;
            const all: [*]T = @ptrCast(p.data.ptr);
            var w: W = .{
                .d = d,
                .f = f,
                .s = undefined,
                .now = &f.now,
                .look = &f.look,
                .p = p,
                .c = undefined,
                .planes = undefined,
                .strides = undefined,
                .piece = 0,
                .wide = f.now.width / 4,
                .tall = f.now.height / 4,
                .cube = f.now.cube,
            };
            for (0..3) |k| {
                const own = d.plane(k);
                w.planes[k] = all + own.from;
                w.strides[k] = own.stride;
            }
            return w;
        }

        /// Una fila de cuadros grandes. Cada uno espera a los de arriba que mira.
        fn draw(from: *const W, y: usize) void {
            const f = from.f;
            const wide = from.d.wide;
            var w = init(f);
            for (0..wide) |x| {
                if (!past(&f.read[y], x)) break;
                const piece = w.p.pieces[y * wide + x];
                if (piece != nobody) {
                    const plan = f.plans[y * wide + x];
                    // Lo que viene de otras imágenes no mira a los vecinos.
                    if (y > 0 and plan[0] == 1) _ = past(&f.drawn[y - 1], @min(x + 1, wide - 1));
                    w.s = &f.portions.items[f.softs.items[piece].portion].slice;
                    w.carry(plan + 1);
                }
                tell(&f.drawn[y], x + 1, wide);
            }
            tell(&f.drawn[y], wide, wide);
        }

        fn parse(w: *W, most: usize) void {
            const f = w.f;
            while (f.portion < f.portions.items.len) {
                const o = &f.portions.items[f.portion];
                if (f.going == .closed) {
                    const n = w.d.puts[o.start];
                    // Los trozos van en orden: uno que vuelva atrás está dañado.
                    if (n < f.next) {
                        f.portion += 1;
                        continue;
                    }
                    f.next = n;
                    f.going = if (o.follow) .follow else .new;
                    w.s = &o.slice;
                    w.piece = o.piece;
                    w.c.start(o.data, o.at);
                }
                const finished = w.read(o.data, most) catch |e| blk: {
                    if (e != error.Damaged) f.failed = e;
                    break :blk true;
                };
                if (!finished) return;
                f.going = .closed;
                f.portion += 1;
            }
        }

        /// Si falso, se ha quedado a medias: ha llegado a `most` o falta algo de otra imagen.
        fn read(w: *W, data: []const u8, most: usize) Failure!bool {
            const d = w.d;
            const f = w.f;
            const p = w.p;
            const c = &w.c;
            while (true) {
                const n = f.next;
                if (n >= most) return false;
                const i = d.places[n];
                const x = i % d.wide;
                const y = i / d.wide;
                if (w.s.source) |o| {
                    // Mira lo que se movía en su fila, y nunca más abajo.
                    const need = if (w.look.tiles == null) (y + 1) * d.wide else d.places.len;
                    if (o.heard.load(.acquire) < need) return false;
                }
                const going = f.going;
                f.going = .going;
                f.next = n + 1;
                if (p.pieces[i] != nobody) return error.Damaged;
                const tile = d.tiles[i];
                const edge = x == 0 or d.tiles[i - 1] != tile;
                const fresh = n == 0 or d.tiles[d.places[n - 1]] != tile;
                p.pieces[i] = w.piece;
                f.done += 1;
                const above = w.look.rows and edge and x + 1 < d.wide and y > 0 and w.together(i, i - d.wide + 1);
                if (fresh or going == .new) {
                    c.states = w.starting();
                    w.last = w.s.quality;
                    // Un trozo que empieza fila también puede seguir a la de arriba.
                    if (above and !fresh) c.states = f.carried.row;
                } else if (w.look.rows and edge) {
                    // Cada fila sigue con lo aprendido en los dos primeros de la de arriba.
                    c.states = if (above) f.carried.row else w.starting();
                    w.last = w.s.quality;
                } else if (going == .follow) {
                    c.states = f.carried.states;
                    w.last = f.carried.quality;
                }

                try w.open(i);
                // Aunque se quede a medias, lo que haya se dibuja.
                defer {
                    w.sheet[w.put] = @bitCast(Order{ .what = .stop });
                    w.put += 1;
                    tell(&f.read[y], x + 1, d.wide);
                    p.heard.store(@intCast(n + 1), .release);
                }
                if (w.s.tidy[0] or w.s.tidy[1]) try w.readTidy(i, x, y);
                w.told = false;
                w.group(x << w.cube, y << w.cube);
                try w.split(x << w.cube, y << w.cube, w.cube, 0);
                if (w.look.rows and !edge and (x == 1 or d.tiles[i - 2] != tile)) f.carried.row = c.states;
                if (c.last()) {
                    f.carried.states = c.states;
                    f.carried.quality = w.last;
                    return true;
                }
                if (n + 1 >= d.places.len or c.over()) return error.Damaged;
                const next = d.places[n + 1];
                if (d.tiles[next] != tile or w.look.rows and (next % d.wide == 0 or d.tiles[next - 1] != tile)) {
                    if (!c.last()) return error.Damaged;
                    c.start(data, @min(c.place(), data.len - entropy.spare));
                }
            }
        }

        /// Deja sitio para lo que pida otro cuadro grande.
        fn open(w: *W, i: usize) Failure!void {
            const d = w.d;
            if (w.sheet.len - w.put < sheet_room) {
                if (w.sheets == w.f.sheets.items.len) {
                    try w.f.sheets.ensureUnusedCapacity(d.a, 1);
                    w.f.sheets.appendAssumeCapacity(try d.a.create(Sheet));
                }
                w.sheet = w.f.sheets.items[w.sheets];
                w.sheets += 1;
                w.put = 0;
            }
            w.f.plans[i] = w.sheet[w.put..].ptr;
            // Si hay algo que se adivina por los vecinos.
            w.sheet[w.put] = 0;
            w.first = w.put;
            w.put += 1;
        }

        fn note(w: *W, words: []const u32) void {
            @memcpy(w.sheet[w.put..][0..words.len], words);
            w.put += words.len;
        }

        /// Dibuja lo apuntado de un cuadro grande.
        fn carry(w: *W, plan: [*]const u32) void {
            var p = plan;
            while (true) {
                const o: Order = @bitCast(p[0]);
                const x: usize = p[1] & 0xFFFF;
                const y: usize = p[1] >> 16;
                switch (o.what) {
                    .stop => return,
                    .guess => {
                        w.guess(o.plane, x, y, o.log, o.mode);
                        p += 2;
                    },
                    .rest => {
                        w.finish(o, x, y, p[3..][0..p[2]]);
                        p += 3 + p[2];
                    },
                    .move => {
                        const each: [2]i8 = @bitCast(@as(u16, @truncate(p[2] >> 16)));
                        w.bring(.{ .x = x, .y = y, .w = p[2] & 0xFF, .h = p[2] >> 8 & 0xFF }, &.{ .moves = .{ @bitCast(p[3]), @bitCast(p[4]) }, .refs = each });
                        p += 5;
                    },
                }
            }
        }

        fn starting(w: *const W) entropy.States {
            const kind: usize = switch (w.s.kind) {
                .i => 0,
                .p => if (w.s.other_start) 2 else 1,
                .b => if (w.s.other_start) 1 else 2,
            };
            return begin(kind, w.s.quality);
        }

        /// Si dos cuadros grandes van en el mismo trozo y en la misma parte.
        fn together(w: *const W, i: usize, j: usize) bool {
            const d = w.d;
            const other = w.p.pieces[j];
            return other != nobody and w.f.softs.items[other].owner == w.f.softs.items[w.p.pieces[i]].owner and d.tiles[i] == d.tiles[j];
        }

        /// Si desde un cuadro de cuatro se puede mirar otro: que ya esté y vaya con él.
        fn known(w: *const W, x: usize, y: usize, u: usize, v: usize) bool {
            if (u >= w.wide or v >= w.tall) return false;
            const d = w.d;
            if (d.turns[v * d.wide4 + u] > d.turns[y * d.wide4 + x]) return false;
            const by = w.cube - 2;
            const i = (y >> by) * d.wide + (x >> by);
            const j = (v >> by) * d.wide + (u >> by);
            return i == j or w.together(i, j);
        }

        fn unit(w: *const W, x: usize, y: usize) *Unit {
            return &w.f.units[y * w.d.wide4 + x];
        }

        fn even(w: *W, n: usize) u32 {
            var v: u32 = 0;
            for (0..n) |_| v = v << 1 | w.c.even();
            return v;
        }

        fn readTidy(w: *W, i: usize, x: usize, y: usize) Failure!void {
            const d = w.d;
            const c = &w.c;
            const t = &w.f.tidies[i];
            if (x > 0 and w.together(i, i - 1) and c.bit(Spot.join) == 1) {
                t.* = w.f.tidies[i - 1];
                return;
            }
            if (y > 0 and w.together(i, i - d.wide) and c.bit(Spot.join) == 1) {
                t.* = w.f.tidies[i - d.wide];
                return;
            }
            for (0..3) |k| {
                if (!w.s.tidy[@min(k, 1)]) continue;
                if (k == 2) {
                    t.kind[2] = t.kind[1];
                    t.first[2] = t.first[1];
                } else t.kind[k] = if (c.bit(Spot.sharp) == 0) 0 else 1 + @as(u8, c.even());
                if (t.kind[k] == 0) continue;
                const most = (1 << (@min(depth, 10) - 5)) - 1;
                for (&t.plus[k]) |*o| {
                    o.* = 0;
                    while (o.* < most and c.even() == 1) o.* += 1;
                }
                if (t.kind[k] == 1) {
                    for (&t.plus[k]) |*o| if (o.* != 0 and c.even() == 1) {
                        o.* = -o.*;
                    };
                    t.first[k] = @intCast(w.even(5));
                } else {
                    for (t.plus[k][2..]) |*o| o.* = -o.*;
                    if (k < 2) t.first[k] = @intCast(w.even(2));
                }
            }
        }

        // ------------------------------------------------- partir los cuadros

        /// Aquí puede cambiar la calidad: la que se espera es la media de los vecinos.
        fn group(w: *W, x: usize, y: usize) void {
            const mask = (@as(usize, 1) << w.cube) - 1;
            const left = if (x & mask != 0) w.unit(x / 4 - 1, y / 4).quality else w.last;
            const up = if (y & mask != 0) w.unit(x / 4, y / 4 - 1).quality else w.last;
            w.told = false;
            w.expected = (@as(i32, @intCast(left)) + @as(i32, @intCast(up)) + 1) >> 1;
            w.quality = w.expected;
        }

        fn split(w: *W, x: usize, y: usize, log: u5, level: u2) Failure!void {
            const n = @as(usize, 1) << log;
            const inside = x + n <= w.now.width and y + n <= w.now.height;
            const cut = if (inside and log > w.now.least) blk: {
                var by: usize = 0;
                const u = x / 4;
                const v = y / 4;
                if (w.known(u, v, u -% 1, v) and w.unit(u - 1, v).depth > level) by += 1;
                if (w.known(u, v, u, v -% 1) and w.unit(u, v - 1).depth > level) by += 1;
                break :blk w.c.bit(Spot.split + by) == 1;
            } else log > w.now.least;
            if (w.look.quality_cuts) |q| if (log + q >= w.cube) w.group(x, y);
            if (!cut) return w.cell(x, y, log, level);
            const half = n / 2;
            for (0..4) |k| {
                const u = x + (k & 1) * half;
                const v = y + (k >> 1) * half;
                if (u < w.now.width and v < w.now.height) try w.split(u, v, log - 1, level + 1);
            }
            if (w.c.over()) return error.Damaged;
        }

        fn fill(w: *W, x: usize, y: usize, n: usize, v: Unit) void {
            for (y / 4..(y + n) / 4) |j| @memset(w.f.units[j * w.d.wide4 + x / 4 ..][0 .. n / 4], v);
        }

        /// Señala que ahí empieza un bloque. `bits`: a la izquierda y arriba.
        fn mark(w: *W, x: usize, y: usize, wide: usize, tall: usize, bits: [2]u8) void {
            if (w.s.hard) return;
            if (x & 7 == 0 and w.opened(x, y, x -% 1, y)) for (y / 4..(y + tall) / 4) |v| {
                w.unit(x / 4, v).edges |= bits[0];
            };
            if (y & 7 == 0 and w.opened(x, y, x, y -% 1)) for (x / 4..(x + wide) / 4) |u| {
                w.unit(u, y / 4).edges |= bits[1];
            };
        }

        /// Si la juntura con el vecino se suaviza.
        fn opened(w: *const W, x: usize, y: usize, u: usize, v: usize) bool {
            if (u >= w.now.width or v >= w.now.height) return false;
            const d = w.d;
            const i = (y >> w.cube) * d.wide + (x >> w.cube);
            const j = (v >> w.cube) * d.wide + (u >> w.cube);
            if (i == j) return true;
            if (w.p.pieces[j] == nobody) return false;
            if (!w.s.across and w.f.softs.items[w.p.pieces[j]].owner != w.s.owner) return false;
            return w.look.across_tiles or d.tiles[i] == d.tiles[j];
        }

        /// Un cuadro que ya no se parte más.
        fn cell(w: *W, x: usize, y: usize, log: u5, level: u2) Failure!void {
            const c = &w.c;
            const n = @as(usize, 1) << log;
            const u = x / 4;
            const v = y / 4;
            w.pass = w.look.pass and c.bit(Spot.pass) == 1;
            w.inner = true;
            var own: Unit = .{ .depth = level, .keep = w.pass, .kind = .inner };
            if (w.s.kind != .i) {
                var by: usize = 0;
                if (w.known(u, v, u -% 1, v) and w.unit(u - 1, v).skip) by += 1;
                if (w.known(u, v, u, v -% 1) and w.unit(u, v - 1).skip) by += 1;
                own.skip = c.bit(Spot.skip + by) == 1;
                if (own.skip or c.bit(Spot.kind) == 0) {
                    own.kind = .moved;
                    w.inner = false;
                }
            }
            w.fill(x, y, n, own);
            w.mark(x, y, n, n, .{ 1, 2 });
            var shape: Shape = .whole;
            if (own.skip) {
                _ = try w.moved(.{ .x = x, .y = y, .w = n, .h = n }, x, y, n, .whole, 0, true, level);
            } else {
                if (!w.inner or log == w.now.least) shape = w.readShape(log);
                var body = true;
                var modes: [4]u8 = undefined;
                if (w.inner) {
                    if (shape == .whole) if (w.now.raw) |r| if (log >= r.least and log <= r.most and c.last()) {
                        w.raw(x, y, n, r.depth);
                        if (r.keep) {
                            own.keep = true;
                            w.fill(x, y, n, own);
                            w.mark(x, y, n, n, .{ 1, 2 });
                        }
                        return w.end(x, y, n);
                    };
                    w.readModes(x, y, n, shape == .four, &modes);
                } else {
                    var parts: [4]Part = undefined;
                    var joined = false;
                    for (divide(x, y, n, shape, &parts), 0..) |part, k| {
                        joined = try w.moved(part, x, y, n, shape, k, false, level);
                        if (k > 0) w.mark(part.x, part.y, part.w, part.h, .{ if (part.x > x) 4 else 0, if (part.y > y) 8 else 0 });
                    }
                    // Si se une entero y no faltara nada, se habría dicho al principio.
                    if (shape != .whole or !joined) body = c.bit(Spot.filled) == 1;
                }
                if (body) {
                    const most = w.now.cuts[@intFromBool(w.inner)] + @intFromBool(w.inner and shape == .four);
                    const force = if (w.inner) shape == .four else w.now.cuts[0] == 0 and shape != .whole;
                    try w.tree(x, y, x, y, log, 0, 0, most, force, .{ true, true }, &modes);
                }
            }
            w.end(x, y, n);
        }

        fn end(w: *W, x: usize, y: usize, n: usize) void {
            w.last = w.quality;
            for (y / 4..(y + n) / 4) |j| for (w.f.units[j * w.d.wide4 + x / 4 ..][0 .. n / 4]) |*o| {
                o.quality = @intCast(w.quality);
            };
        }

        fn readShape(w: *W, log: u5) Shape {
            const c = &w.c;
            if (c.bit(Spot.part) == 1) return .whole;
            if (w.inner) return .four;
            if (log == w.now.least) {
                if (c.bit(Spot.part + 1) == 1) return .flat;
                if (log == 3) return .tall;
                return if (c.bit(Spot.part + 2) == 1) .tall else .four;
            }
            const flat = c.bit(Spot.part + 1) == 1;
            if (!w.now.uneven or c.bit(Spot.part + 3) == 1) return if (flat) .flat else .tall;
            const second = c.even() == 1;
            return if (flat) (if (second) .flat_down else .flat_up) else if (second) .tall_right else .tall_left;
        }

        fn divide(x: usize, y: usize, n: usize, shape: Shape, out: *[4]Part) []const Part {
            const cut: usize = switch (shape) {
                .whole => n,
                .flat, .tall, .four => n / 2,
                .flat_up, .tall_left => n / 4,
                .flat_down, .tall_right => n - n / 4,
            };
            out[0] = .{ .x = x, .y = y, .w = n, .h = n };
            switch (shape) {
                .whole => return out[0..1],
                .flat, .flat_up, .flat_down => {
                    out[0].h = cut;
                    out[1] = .{ .x = x, .y = y + cut, .w = n, .h = n - cut };
                    return out[0..2];
                },
                .tall, .tall_left, .tall_right => {
                    out[0].w = cut;
                    out[1] = .{ .x = x + cut, .y = y, .w = n - cut, .h = n };
                    return out[0..2];
                },
                .four => {
                    for (out, 0..) |*o, k| o.* = .{ .x = x + (k & 1) * cut, .y = y + (k >> 1) * cut, .w = cut, .h = cut };
                    return out;
                },
            }
        }

        /// Puntos que van tal cual.
        fn raw(w: *W, x: usize, y: usize, n: usize, bits: [2]u5) void {
            const c = &w.c;
            var b: Bits = .{ .data = c.data, .at = c.place() * 8, .end = 0 };
            for (0..3) |k| {
                const half: u5 = @intFromBool(k > 0);
                const size = bits[half];
                const out = w.planes[k] + (y >> half) * w.strides[k] + (x >> half);
                for (0..n >> half) |j| for (out[j * w.strides[k] ..][0 .. n >> half]) |*o| {
                    o.* = @intCast(b.some(size) << (depth - size));
                };
            }
            c.start(c.data, @min((b.at + 7) / 8, c.data.len - entropy.spare));
        }

        fn readModes(w: *W, x: usize, y: usize, n: usize, four: bool, out: *[4]u8) void {
            const c = &w.c;
            const many: usize = if (four) 4 else 1;
            const size = if (four) n / 2 else n;
            var same: [4]bool = undefined;
            for (same[0..many]) |*s| s.* = c.bit(Spot.same_mode) == 1;
            for (0..many) |k| {
                const u = (x + (k & 1) * size) / 4;
                const v = (y + (k >> 1) * size) / 4;
                const near = [2]u8{
                    if (w.known(u, v, u -% 1, v)) w.unit(u - 1, v).mode else 1,
                    if (v & (@as(usize, 1) << (w.cube - 2)) - 1 != 0 and w.known(u, v, u, v -% 1)) w.unit(u, v - 1).mode else 1,
                };
                var all: [3]u8 = undefined;
                if (near[0] == near[1]) {
                    all = if (near[0] < 2) .{ 0, 1, 26 } else .{ near[0], 2 + (near[0] + 29) % 32, 2 + (near[0] - 1) % 32 };
                } else {
                    all = .{ near[0], near[1], if (near[0] != 0 and near[1] != 0) 0 else if (near[0] != 1 and near[1] != 1) 1 else 26 };
                }
                if (same[k]) {
                    out[k] = all[if (c.even() == 0) 0 else 1 + @as(usize, c.even())];
                } else {
                    var mode: u8 = @intCast(w.even(5));
                    std.sort.insertion(u8, &all, {}, std.sort.asc(u8));
                    for (all) |other| mode += @intFromBool(mode >= other);
                    out[k] = mode;
                }
                for (v..v + @max(size / 4, 1)) |j| for (u..u + @max(size / 4, 1)) |i| {
                    w.unit(i, j).mode = out[k];
                };
            }
            if (c.bit(Spot.color_mode) == 0) {
                w.color_mode = out[0];
            } else {
                const mode = ([4]u8{ 0, 26, 10, 1 })[w.even(2)];
                w.color_mode = if (mode == out[0]) 34 else mode;
            }
        }

        // ------------------------------------------------------- lo que falta

        fn tree(w: *W, x: usize, y: usize, x0: usize, y0: usize, log: u5, level: usize, index: usize, most: usize, force: bool, before: [2]bool, modes: *const [4]u8) Failure!void {
            const c = &w.c;
            const turn = w.now.turn;
            const cut = if (log <= turn[1] and log > turn[0] and level < most and !(level == 0 and force and w.inner))
                (if (level == 0 and force) true else c.bit(@as(usize, Spot.cut + 5) - log) == 1)
            else
                log > turn[1] or level == 0 and force and log > turn[0];
            var color = before;
            if (log > 2) {
                for (&color) |*o| o.* = o.* and c.bit(Spot.color + level) == 1;
            } else if (level == 0) color = .{ false, false };
            if (cut) {
                const half = @as(usize, 1) << (log - 1);
                for (0..4) |k| {
                    var own = modes.*;
                    // Cada cuarto con su dirección.
                    if (level == 0 and force and w.inner) own = @splat(modes[k]);
                    try w.tree(x + (k & 1) * half, y + (k >> 1) * half, x, y, log - 1, level + 1, k, most, force, color, &own);
                }
                return;
            }
            const any = color[0] or color[1];
            const light = if (w.inner or level > 0 or any) c.bit(Spot.light + @as(usize, @intFromBool(level == 0))) == 1 else true;
            const n = @as(usize, 1) << log;
            if (level > 0) w.mark(x, y, n, n, .{ 1, 2 });
            if (light) for (y / 4..(y + n) / 4) |v| for (x / 4..(x + n) / 4) |u| {
                w.unit(u, v).filled = true;
            };
            if (light or any) if (w.look.quality_cuts != null and !w.told) try w.readQuality();
            const mode = modes[0];
            if (w.inner) w.noteGuess(0, x, y, log, mode);
            if (light) try w.rest(0, x, y, log, mode);
            // El color de cuatro bloques de 4x4 va junto, con el último.
            if (log == 2 and index != 3) return;
            const u = if (log == 2) x0 else x;
            const v = if (log == 2) y0 else y;
            const size = if (log == 2) 2 else log - 1;
            for (1..3) |k| {
                if (w.inner) w.noteGuess(k, u / 2, v / 2, size, w.color_mode);
                if (color[k - 1]) try w.rest(k, u / 2, v / 2, size, w.color_mode);
            }
        }

        fn readQuality(w: *W) Failure!void {
            const c = &w.c;
            var v: i32 = 0;
            while (v < 5 and c.bit(Spot.quality + @as(usize, @intFromBool(v > 0))) == 1) v += 1;
            if (v == 5) v += @intCast(try w.long(0));
            if (v != 0 and c.even() == 1) v = -v;
            if (@abs(v) > 26 + more / 2) return error.Damaged;
            w.told = true;
            w.quality = @mod(w.expected + v + 52 + 2 * more, 52 + more) - more;
        }

        /// Un número de largo libre, que empieza por `first` bits.
        fn long(w: *W, first: u5) Failure!u32 {
            var k = first;
            var v: u32 = 0;
            while (w.c.even() == 1) {
                v += @as(u32, 1) << k;
                k += 1;
                if (k > 24) return error.Damaged;
            }
            return v + w.even(k);
        }

        fn noteGuess(w: *W, k: usize, x: usize, y: usize, log: u5, mode: u8) void {
            w.sheet[w.first] = 1;
            w.note(&.{ @bitCast(Order{ .what = .guess, .plane = @intCast(k), .log = @intCast(log), .mode = @intCast(mode) }), spot32(x, y) });
        }

        fn spot32(x: usize, y: usize) u32 {
            return @intCast(x | y << 16);
        }

        /// Adivina un bloque por lo que lo rodea. Las medidas son del plano que toca.
        fn guess(w: *W, k: usize, x: usize, y: usize, log: u5, mode: u8) void {
            const half: u5 = @intFromBool(k > 0);
            const n = @as(usize, 1) << log;
            const step = @as(usize, 4) >> half;
            const stride = w.strides[k];
            const out = w.planes[k] + y * stride + x;
            const u = (x << half) / 4;
            const v = (y << half) / 4;
            const m = P.middle;
            var around: P.Around = undefined;
            var have = false;
            var at: usize = m - 2 * n;
            // De abajo a la izquierda hasta la esquina, y de ahí a la derecha.
            const many = 2 * n / step;
            for (0..2 * many + 1) |i| {
                const long_ = if (i == many) 1 else step;
                const a, const b = if (i < many) .{ u -% 1, v + (many - 1 - i) } else if (i == many) .{ u -% 1, v -% 1 } else .{ u + (i - many - 1), v -% 1 };
                if (w.known(u, v, a, b) and (!w.look.closed or w.unit(a, b).kind == .inner)) {
                    const own = around[at..][0..long_];
                    if (i < many) {
                        // Hacia atrás: el primero es el de más abajo.
                        for (own, 0..) |*o, j| o.* = (w.planes[k] + (y + (many - i) * step - 1 - j) * stride + x - 1)[0];
                    } else if (i == many) own[0] = (out - stride - 1)[0] else @memcpy(own, (out - stride + (i - many - 1) * step)[0..long_]);
                    if (!have) @memset(around[m - 2 * n .. at], own[0]);
                    have = true;
                } else if (have) @memset(around[at..][0..long_], around[at - 1]);
                at += long_;
            }
            if (!have) @memset(around[m - 2 * n .. m + 2 * n + 1], 1 << (depth - 1));
            if (k == 0 and mode != 1 and log > 2) {
                const away = @min(@abs(@as(i32, mode) - 26), @abs(@as(i32, mode) - 10));
                if (mode == 0 or away > ([4]u32{ 7, 1, 0, 0 })[log - 3]) P.smooth(&around, n, w.now.strong);
            }
            P.guess(out, stride, n, &around, mode, k == 0);
        }

        fn tail(c: *Counter, base: usize, k: usize, log: u5) u32 {
            const from: usize = if (k > 0) 15 else 3 * (@as(usize, log) - 2) + ((log - 1) >> 2);
            const by: u5 = if (k > 0) log - 2 else (log + 1) >> 2;
            const most = 2 * @as(u32, log) - 1;
            var v: u32 = 0;
            while (v < most and c.bit(base + from + (v >> by)) == 1) v += 1;
            return v;
        }

        /// Lee lo que falta de un bloque y lo apunta.
        fn rest(w: *W, k: usize, x: usize, y: usize, log: u5, mode: u8) Failure!void {
            const c = &w.c;
            const n = @as(usize, 1) << log;
            const flat = w.look.flat and !w.pass and log == 2 and c.bit(Spot.flat + @as(usize, @intFromBool(k > 0))) == 1;
            const first_x = tail(c, Spot.last_x, k, log);
            const first_y = tail(c, Spot.last_y, k, log);
            var last: [2]usize = .{ first_x, first_y };
            for (&last) |*v| if (v.* > 3) {
                const bits = (v.* >> 1) - 1;
                v.* = (@as(usize, 2 + (v.* & 1)) << @intCast(bits)) + w.even(bits);
            };
            var scan: usize = 0;
            if (w.inner and (log == 2 or log == 3 and k == 0)) {
                if (mode >= 6 and mode <= 14) scan = 2 else if (mode >= 22 and mode <= 30) scan = 1;
            }
            if (scan == 2) std.mem.swap(usize, &last[0], &last[1]);
            const inside = &diagonal4[scan];
            const groups: []const u8 = switch (log) {
                2 => &.{0},
                3 => &diagonal2[scan],
                4 => &diagonal4[scan],
                else => &diagonal8[scan],
            };
            const side = n / 4;
            const last_group = last[1] / 4 * side + last[0] / 4;
            const last_inside = last[1] % 4 * 4 + last[0] % 4;
            var i = std.mem.indexOfScalar(u8, groups, @intCast(last_group)).?;
            const top = i;
            const own_last = std.mem.indexOfScalar(u8, inside, @intCast(last_inside)).?;

            // Lo que vale cada escalón.
            const quality = if (k == 0) w.quality else colorQuality(std.math.clamp(w.quality + w.s.color[k - 1], -more, 57));
            const q: u32 = @intCast(quality + more);
            const step = @as(i64, codes.steps[q % 6]) << @intCast(q / 6);
            const shift: u6 = @intCast(depth + @as(u32, log) - 5);
            const which = @as(usize, if (w.inner) 0 else 3) + k;
            const scaled = w.now.scaled and !(flat and n > 4);
            const table: [*]const u8 = if (log == 2) &w.f.scales.four[which] else &w.f.scales.rest[log - 3][which];

            const list = w.sheet[w.put + 3 ..];
            var listed: usize = 0;
            const base = Spot.seen + @as(usize, if (k > 0) 27 else 0);
            var had: [8][8]bool = @splat(@splat(false));
            var wide: usize = 0;
            var tall: usize = 0;
            var tight: usize = 1;
            while (true) {
                const gx = groups[i] % side;
                const gy = groups[i] / side;
                const right = gx + 1 < side and had[gy][gx + 1];
                const under = gy + 1 < side and had[gy + 1][gx];
                var full = true;
                if (i < top and i > 0) full = c.bit(Spot.group + @as(usize, @intFromBool(right or under)) + @as(usize, if (k > 0) 2 else 0)) == 1;
                if (!full) {
                    i -= 1;
                    continue;
                }
                had[gy][gx] = true;
                // Dónde hay algo.
                var at: [16]u8 = undefined;
                var count: usize = 0;
                var from: usize = 16;
                if (i == top) {
                    at[0] = @intCast(own_last);
                    count = 1;
                    from = own_last;
                }
                var guessed = i < top and i > 0;
                const near = &places4[@as(usize, @intFromBool(right)) + 2 * @as(usize, @intFromBool(under))];
                const more_: usize = if (log == 2) 0 else if (k == 0) (@as(usize, if (i > 0) 3 else 0) + (if (log == 3) @as(usize, if (scan == 0) 9 else 15) else 21)) else if (log == 3) 9 else 12;
                while (from > 0) {
                    from -= 1;
                    const spot = inside[from];
                    if (from == 0 and guessed) {
                        // Si el grupo tenía algo y no ha salido, es este.
                    } else {
                        const by: usize = if (log == 2) small4[spot] else if (from == 0 and i == 0) 0 else near[spot] + more_;
                        if (c.bit(base + by) == 0) continue;
                    }
                    at[count] = @intCast(from);
                    count += 1;
                    guessed = false;
                }
                if (count == 0) {
                    if (i == 0) break;
                    i -= 1;
                    continue;
                }
                // Cuánto.
                var size: [16]i32 = undefined;
                var set: usize = if (i == 0 or k > 0) 0 else 2;
                if (i != top and tight == 0) set += 1;
                tight = 1;
                const color: usize = if (k > 0) 1 else 0;
                var second: ?usize = null;
                for (size[0..@min(count, 8)], 0..) |*v, j| {
                    const more_than = c.bit(Spot.one + set * 4 + tight + 16 * color);
                    v.* = 1 + @as(i32, more_than);
                    if (more_than == 1) {
                        tight = 0;
                        if (second == null) second = j;
                    } else if (tight > 0 and tight < 3) tight += 1;
                }
                if (second) |j| size[j] += c.bit(Spot.two + set + 4 * color);
                const hide = w.look.hidden and !w.pass and at[0] - at[count - 1] > 3;
                const signs = count - @intFromBool(hide);
                const minus = w.even(signs) << @intCast(16 - signs);
                var rice: u5 = 0;
                var sum: i32 = 0;
                for (0..count) |j| {
                    var v: i32 = 1;
                    if (j < 8) v = size[j];
                    const enough: i32 = if (j >= 8) 1 else if (second) |s| (if (j == s) 3 else if (j < s) 2 else 2) else 2;
                    if (v == enough) {
                        var ones: u5 = 0;
                        while (ones < 4 and c.even() == 1) ones += 1;
                        const extra: u32 = if (ones < 4) (@as(u32, ones) << rice) + w.even(rice) else (@as(u32, 4) << rice) + try w.long(rice + 1);
                        v += std.math.cast(i32, extra) orelse return error.Damaged;
                        if (v > @as(i32, 3) << rice) rice = @min(rice + 1, 4);
                    }
                    sum +%= v;
                    if (minus >> @intCast(15 - j) & 1 == 1) v = -v;
                    if (hide and j == count - 1 and sum & 1 == 1) v = -v;
                    const spot = inside[at[j]];
                    const px = gx * 4 + spot % 4;
                    const py = gy * 4 + spot / 4;
                    wide = @max(wide, px);
                    tall = @max(tall, py);
                    if (w.pass) {
                        list[listed] = value32(py * n + px, @truncate(v));
                        listed += 1;
                        continue;
                    }
                    var by: i64 = 16;
                    if (scaled) by = if (log == 2) table[py * 4 + px] else if (log > 3 and px + py == 0) w.f.scales.first[log - 3][which] else table[(py >> (log - 3)) * 8 + (px >> (log - 3))];
                    const real = (@as(i64, std.math.clamp(v, -32768, 32767)) * by * step + (@as(i64, 1) << (shift - 1))) >> shift;
                    list[listed] = value32(py * n + px, @intCast(std.math.clamp(real, -32768, 32767)));
                    listed += 1;
                }
                if (i == 0) break;
                i -= 1;
            }
            if (c.over()) return error.Damaged;
            w.note(&.{ @bitCast(Order{
                .what = .rest,
                .plane = @intCast(k),
                .log = @intCast(log),
                .flat = flat,
                .pass = w.pass,
                .small = log == 2 and k == 0 and w.inner,
                .wide = @intCast(wide),
                .tall = @intCast(tall),
            }), spot32(x, y), @intCast(listed) });
            w.put += listed;
        }

        fn value32(at: usize, v: i16) u32 {
            return @as(u32, @intCast(at)) | @as(u32, @as(u16, @bitCast(v))) << 16;
        }

        /// Suma a un bloque lo que faltaba.
        fn finish(w: *W, o: Order, x: usize, y: usize, list: []const u32) void {
            const k = o.plane;
            const stride = w.strides[k];
            const out = w.planes[k] + y * stride + x;
            for (list) |v| w.coefs[v & 1023] = @bitCast(@as(u16, @truncate(v >> 16)));
            switch (o.log) {
                inline 2...5 => |l| {
                    const size = 1 << l;
                    const own: *align(16) [size * size]i16 = w.coefs[0 .. size * size];
                    if (!o.pass) {
                        if (l == 2 and o.flat) P.undoFlat(@ptrCast(own)) else if (l == 2 and o.small) P.undoSmall(@ptrCast(own)) else P.undo(size, own, o.wide, o.tall);
                    }
                    P.add(size, out, stride, own);
                    @memset(own, 0);
                },
                else => unreachable,
            }
        }

        // ----------------------------------------------------- lo que se mueve

        /// Lee cómo se mueve un trozo y lo apunta.
        fn moved(w: *W, part: Part, x: usize, y: usize, n: usize, shape: Shape, index: usize, skip: bool, level: u2) Failure!bool {
            const c = &w.c;
            const s = w.s;
            const merged = skip or c.bit(Spot.merge) == 1;
            var out: Motion = .{};
            if (merged) {
                var which: usize = 0;
                if (s.merges > 1 and c.bit(Spot.merge_which) == 1) {
                    which = 1;
                    while (which < s.merges - 1 and c.even() == 1) which += 1;
                }
                out = w.join(part, x, y, n, shape, index, which);
                // Los más pequeños salen de una sola.
                if (part.w + part.h == 12 and out.refs[0] >= 0 and out.refs[1] >= 0) {
                    out.refs[1] = -1;
                    out.moves[1] = still;
                }
            } else {
                var lists: [2]bool = .{ true, false };
                if (s.kind == .b) {
                    if (part.w + part.h != 12 and c.bit(Spot.lists + @as(usize, level)) == 1) lists[1] = true else if (c.bit(Spot.lists + 4) == 1) lists = .{ false, true };
                }
                var steps: [2]Move = .{ still, still };
                var guesses: [2]u1 = .{ 0, 0 };
                for (0..2) |l| if (lists[l]) {
                    var ref: usize = 0;
                    while (ref + 1 < s.counts[l] and (if (ref < 2) c.bit(Spot.ref + ref) else c.even()) == 1) ref += 1;
                    out.refs[l] = @intCast(ref);
                    if (!(l == 1 and lists[0] and s.zero_other)) steps[l] = try w.readStep();
                    guesses[l] = c.bit(Spot.guess);
                };
                for (0..2) |l| if (lists[l]) {
                    const by = w.expect(part, x, y, n, shape, index, l, @intCast(out.refs[l]), guesses[l]);
                    out.moves[l] = .{ by[0] +% steps[l][0], by[1] +% steps[l][1] };
                };
            }
            for (part.y / 4..(part.y + part.h) / 4) |v| @memset(w.p.motions[v * w.d.wide4 + part.x / 4 ..][0 .. part.w / 4], out);
            w.note(&.{
                @bitCast(Order{ .what = .move }),
                spot32(part.x, part.y),
                @intCast(part.w | part.h << 8 | @as(usize, @as(u16, @bitCast(out.refs))) << 16),
                @bitCast(out.moves[0]),
                @bitCast(out.moves[1]),
            });
            return merged;
        }

        fn readStep(w: *W) Failure!Move {
            const c = &w.c;
            var some: [2]bool = undefined;
            var large: [2]bool = .{ false, false };
            for (&some) |*o| o.* = c.bit(Spot.drift) == 1;
            for (&large, some) |*o, yes| o.* = yes and c.bit(Spot.drift + 1) == 1;
            var out = still;
            for (&out, some, large) |*o, yes, much| if (yes) {
                var v: i32 = 1;
                if (much) v = 2 + @as(i32, @intCast(try w.long(1)));
                if (c.even() == 1) v = -v;
                o.* = @truncate(v);
            };
            return out;
        }

        /// Si un trozo puede fijarse en otro sitio, y de dónde sale lo de allí.
        fn beside(w: *const W, part: Part, x: usize, y: usize, n: usize, shape: Shape, index: usize, u: usize, v: usize) ?*const Motion {
            if (u >= w.now.width or v >= w.now.height) return null;
            if (u >= x and v >= y and u < x + n and v < y + n) {
                // El tercero de cuatro todavía no está cuando se hace el segundo.
                if (shape == .four and index == 1 and v >= y + part.h and u < x + part.w) return null;
            } else if (!w.known(part.x / 4, part.y / 4, u / 4, v / 4)) return null;
            const at = v / 4 * w.d.wide4 + u / 4;
            if (w.f.units[at].kind != .moved) return null;
            return &w.p.motions[at];
        }

        /// El movimiento de un vecino, o uno que sale de ellos.
        fn join(w: *const W, given: Part, x: usize, y: usize, n: usize, given_shape: Shape, given_index: usize, which: usize) Motion {
            const s = w.s;
            var part = given;
            var shape = given_shape;
            var index = given_index;
            const merge = w.look.merge;
            if (merge > 2 and n == 8) {
                part = .{ .x = x, .y = y, .w = n, .h = n };
                shape = .whole;
                index = 0;
            }
            const sides = [5][2]usize{
                .{ part.x -% 1, part.y + part.h - 1 },
                .{ part.x + part.w - 1, part.y -% 1 },
                .{ part.x + part.w, part.y -% 1 },
                .{ part.x -% 1, part.y + part.h },
                .{ part.x -% 1, part.y -% 1 },
            };
            // Con cuáles hay que compararlo para no repetir.
            const others = [5][2]usize{ .{ 9, 9 }, .{ 0, 9 }, .{ 1, 9 }, .{ 0, 9 }, .{ 0, 1 } };
            var near: [5]?*const Motion = @splat(null);
            var list: [5]Motion = undefined;
            var count: usize = 0;
            for (sides, others, 0..) |at, compare, k| {
                if (k == 4 and count == 4) break;
                if (part.x >> merge == at[0] >> merge and part.y >> merge == at[1] >> merge) continue;
                if (index == 1) switch (shape) {
                    .tall, .tall_left, .tall_right => if (k == 0) continue,
                    .flat, .flat_up, .flat_down => if (k == 1) continue,
                    else => {},
                };
                const o = w.beside(part, x, y, n, shape, index, at[0], at[1]) orelse continue;
                near[k] = o;
                const repeated = for (compare) |j| {
                    if (j < 5) if (near[j]) |m| if (o.same(m)) break true;
                } else false;
                if (repeated) continue;
                list[count] = o.*;
                if (count == which) return list[count];
                count += 1;
            }
            const lists: usize = if (s.kind == .b) 2 else 1;
            if (count < s.merges and s.old_moves) {
                var o: Motion = .{};
                for (0..lists) |l| if (w.old(part, l, 0)) |v| {
                    o.moves[l] = v;
                    o.refs[l] = 0;
                };
                if (o.refs[0] >= 0 or o.refs[1] >= 0) {
                    list[count] = o;
                    if (count == which) return o;
                    count += 1;
                }
            }
            // Mezclando la primera mitad de uno y la segunda de otro.
            if (s.kind == .b and count > 1 and count < s.merges) {
                const whole = count;
                for ([12][2]u8{ .{ 0, 1 }, .{ 1, 0 }, .{ 0, 2 }, .{ 2, 0 }, .{ 1, 2 }, .{ 2, 1 }, .{ 0, 3 }, .{ 3, 0 }, .{ 1, 3 }, .{ 3, 1 }, .{ 2, 3 }, .{ 3, 2 } }, 0..) |pair, k| {
                    if (k == whole * (whole - 1)) break;
                    const a = &list[pair[0]];
                    const b = &list[pair[1]];
                    if (a.refs[0] < 0 or b.refs[1] < 0) continue;
                    if (s.lists[0][@intCast(a.refs[0])] == s.lists[1][@intCast(b.refs[1])] and std.meta.eql(a.moves[0], b.moves[1])) continue;
                    list[count] = .{ .moves = .{ a.moves[0], b.moves[1] }, .refs = .{ a.refs[0], b.refs[1] } };
                    if (count == which) return list[count];
                    count += 1;
                    if (count == s.merges) break;
                }
            }
            const refs = if (lists == 2) @min(s.counts[0], s.counts[1]) else s.counts[0];
            const own: i8 = if (which - @min(which, count) < refs) @intCast(which - @min(which, count)) else 0;
            return .{ .refs = .{ own, if (lists == 2) own else -1 } };
        }

        /// Lo que se movía ahí en otra imagen, según lo lejos que está cada una.
        fn old(w: *const W, part: Part, l: usize, ref: usize) ?Move {
            const x = part.x + part.w;
            const y = part.y + part.h;
            if (part.y >> w.cube == y >> w.cube and x < w.now.width and y < w.now.height) {
                if (w.oldAt(x, y, l, ref)) |v| return v;
            }
            return w.oldAt(part.x + part.w / 2, part.y + part.h / 2, l, ref);
        }

        fn oldAt(w: *const W, x: usize, y: usize, l: usize, ref: usize) ?Move {
            const s = w.s;
            const from = s.source.?;
            const piece_ = from.pieces[(y >> w.cube) * w.d.wide + (x >> w.cube)];
            if (piece_ == nobody or piece_ >= from.aims.items.len) return null;
            const o = &from.motions[(y >> 4 << 2) * w.d.wide4 + (x >> 4 << 2)];
            const k: usize = if (o.refs[0] < 0) (if (o.refs[1] < 0) return null else 1) else if (o.refs[1] < 0) 0 else if (s.onward) l else @intFromBool(s.from_first);
            const aims = &from.aims.items[piece_];
            const i: usize = @intCast(o.refs[k]);
            const to = s.lists[l][ref];
            const long_ = s.long[l][ref];
            if (long_ != aims.long[k][i]) return null;
            const then = from.order -% aims.when[k][i];
            const now = w.p.order -% to.order;
            return if (long_ or then == now) o.moves[k] else stretch(o.moves[k], now, then);
        }

        fn stretch(v: Move, now: i32, then: i32) Move {
            const all = std.math.clamp(then, -128, 127);
            if (all == 0) return v;
            const own = std.math.clamp(now, -128, 127);
            const each = @divTrunc(16384 + @as(i32, @intCast(@abs(all) >> 1)), all);
            const by = std.math.clamp((own * each + 32) >> 6, -4096, 4095);
            var out: Move = undefined;
            for (&out, v) |*o, a| {
                const p = by * a;
                const size: i32 = @intCast((@abs(p) + 127) >> 8);
                o.* = @intCast(std.math.clamp(if (p < 0) -size else size, -32768, 32767));
            }
            return out;
        }

        /// Lo que se espera que se mueva hacia una imagen: el primero o el segundo que valga.
        fn expect(w: *const W, part: Part, x: usize, y: usize, n: usize, shape: Shape, index: usize, l: usize, ref: usize, which: u1) Move {
            const s = w.s;
            const left = [2]?*const Motion{
                w.beside(part, x, y, n, shape, index, part.x -% 1, part.y + part.h),
                w.beside(part, x, y, n, shape, index, part.x -% 1, part.y + part.h - 1),
            };
            const up = [3]?*const Motion{
                w.beside(part, x, y, n, shape, index, part.x + part.w, part.y -% 1),
                w.beside(part, x, y, n, shape, index, part.x + part.w - 1, part.y -% 1),
                w.beside(part, x, y, n, shape, index, part.x -% 1, part.y -% 1),
            };
            const beside_ = left[0] != null or left[1] != null;
            var a = w.pick(&left, l, ref, false) orelse w.pick(&left, l, ref, true);
            var b = w.pick(&up, l, ref, false);
            if (!beside_) {
                if (b != null) a = b;
                b = w.pick(&up, l, ref, true);
            }
            var list: [3]Move = undefined;
            var count: usize = 0;
            if (a) |v| {
                list[count] = v;
                count += 1;
            }
            if (b) |v| if (count == 0 or !std.meta.eql(list[0], v)) {
                list[count] = v;
                count += 1;
            };
            if (count < 2 and s.old_moves) if (w.old(part, l, ref)) |v| {
                list[count] = v;
                count += 1;
            };
            return if (which < count) list[which] else still;
        }

        /// El primero que vaya a esa imagen; con `any`, a cualquiera, ajustando la distancia.
        fn pick(w: *const W, near: []const ?*const Motion, l: usize, ref: usize, any: bool) ?Move {
            const s = w.s;
            const to = s.lists[l][ref];
            for (near) |maybe| if (maybe) |o| for ([2]usize{ l, 1 - l }) |k| {
                if (o.refs[k] < 0) continue;
                const p = s.lists[k][@intCast(o.refs[k])];
                if (!any) {
                    if (p.order == to.order) return o.moves[k];
                    continue;
                }
                const long_ = s.long[k][@intCast(o.refs[k])];
                if (long_ != s.long[l][ref]) continue;
                const then = w.p.order -% p.order;
                const now = w.p.order -% to.order;
                return if (long_ or then == now) o.moves[k] else stretch(o.moves[k], now, then);
            };
            return null;
        }

        /// Trae un trozo de otras imágenes, con la luz y el color.
        fn bring(w: *W, part: Part, o: *const Motion) void {
            const s = w.s;
            var room: [2][line * 64]i16 align(16) = undefined;
            for (0..3) |k| {
                const half: u5 = @intFromBool(k > 0);
                const x = part.x >> half;
                const y = part.y >> half;
                const wide = part.w >> half;
                const tall = part.h >> half;
                const stride = w.strides[k];
                const out = w.planes[k] + y * stride + x;
                for (0..2) |l| if (o.refs[l] >= 0) {
                    const all: [*]const T = @ptrCast(s.lists[l][@intCast(o.refs[l])].data.ptr);
                    const from = all + w.d.plane(k).from;
                    if (k == 0) w.fetch(8, &room[l], from, stride, x, y, wide, tall, o.moves[l], half) else w.fetch(4, &room[l], from, stride, x, y, wide, tall, o.moves[l], half);
                };
                const two = o.refs[0] >= 0 and o.refs[1] >= 0;
                const one: usize = if (o.refs[0] >= 0) 0 else 1;
                if (s.weighed) {
                    var by: [2]P.Weight = .{ .{}, .{} };
                    for (&by, 0..) |*b, l| if (o.refs[l] >= 0) {
                        const v = s.weights[l][@intCast(o.refs[l])][k];
                        b.* = .{ .by = v[0], .plus = v[1] };
                    };
                    P.weighed(out, stride, &room[one], if (two) &room[1] else null, wide, tall, s.shift[half] + 14 - depth, by[one], by[1]);
                } else if (two) P.both(out, stride, &room[0], &room[1], wide, tall) else P.single(out, stride, &room[one], wide, tall);
            }
        }

        fn fetch(w: *const W, comptime taps: comptime_int, out: *[line * 64]i16, from: [*]const T, stride: usize, x: usize, y: usize, wide: usize, tall: usize, by: Move, half: u5) void {
            const before: comptime_int = taps / 2 - 1;
            const bits: u5 = if (taps == 8) 2 else 3;
            const mask = (1 << bits) - 1;
            const u = @as(i32, @intCast(x)) + (@as(i32, by[0]) >> bits) - before;
            const v = @as(i32, @intCast(y)) + (@as(i32, by[1]) >> bits) - before;
            const table = if (taps == 8) &codes.light else &codes.color;
            const fx = &table[@intCast(by[0] & mask)];
            const fy = &table[@intCast(by[1] & mask)];
            const w_all: i32 = @intCast(w.now.width >> half);
            const h_all: i32 = @intCast(w.now.height >> half);
            const need_w = wide + taps - 1;
            const need_h = tall + taps - 1;
            if (u >= 0 and v >= 0 and u + @as(i32, @intCast(need_w)) <= w_all and v + @as(i32, @intCast(need_h)) <= h_all) {
                const at = from + (@as(usize, @intCast(v)) + before) * stride + @as(usize, @intCast(u)) + before;
                return P.move(taps, out, at, stride, wide, tall, fx, fy);
            }
            // Fuera de la imagen se repite el borde.
            const row = 88;
            var room: [row * (64 + 7)]T = undefined;
            for (0..need_h) |j| {
                const p = from + @as(usize, @intCast(std.math.clamp(v + @as(i32, @intCast(j)), 0, h_all - 1))) * stride;
                for (room[j * row ..][0..need_w], 0..) |*o, i| o.* = p[@intCast(std.math.clamp(u + @as(i32, @intCast(i)), 0, w_all - 1))];
            }
            P.move(taps, out, @as([*]const T, &room) + before * row + before, row, wide, tall, fx, fy);
        }
    };
}

/// Bits que hacen falta para elegir entre `n`.
fn sizeOf(n: usize) u5 {
    return @intCast(std.math.log2_int_ceil(usize, n));
}
