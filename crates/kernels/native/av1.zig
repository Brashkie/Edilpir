//! El lector de vídeo AV1, el que usan ahora casi todas las páginas de vídeos.
//!
//! Lo que dice cada bloque se lee seguido, un trozo de la imagen por procesador. Mientras se
//! lee, los demás van pintando por filas lo ya leído, cada una un poco por detrás de la de
//! arriba, y por detrás vienen los filtros. Las cabeceras están en `heads1.zig`, los bloques
//! en `blocks1.zig`, lo que se pinta en `paint1.zig` y los filtros en `clean1.zig`.

const std = @import("std");
const codes = @import("codes1.zig");
const heads = @import("heads1.zig");
const blocks = @import("blocks1.zig");
const warps = @import("warps1.zig");
const guess = @import("guess1.zig");
const clean = @import("clean1.zig");
const crew = @import("crew.zig");
const far = @import("far1.zig");
const memory = @import("memory.zig");
const Paint = @import("paint1.zig").Paint;
const Picture = @import("sheet1.zig").Picture;
const Trail = @import("sheet1.zig").Trail;
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;
const Atomic = crew.Atomic;
const band = clean.band;

pub const Failure = heads.Failure;

pub const Decoder = struct {
    a: Allocator = memory.a,
    /// Cuántas de las ya vistas se guardan, como mucho.
    keep: usize = 1,

    why: []const u8 = "el vídeo está dañado",
    transfer: u32 = 2,
    matrix: u32 = 2,
    full: bool = false,

    s: ?heads.Sequence = null,
    pool: List(*Picture) = .empty,
    slots: [8]?*Picture = @splat(null),
    seen: List(struct { tag: u32, picture: *Picture }) = .empty,
    last: ?*Picture = null,

    /// La imagen que se está juntando y los trozos que ya han llegado.
    head: ?heads.Head = null,
    pieces: List([]const u8) = .empty,

    f: blocks.Frame = .{},
    /// Para cuántos cuadros hay sitio.
    held: usize = 0,
    held_cdef: usize = 0,
    held_units: [3]usize = @splat(0),
    tiles: List(blocks.Tile) = .empty,
    strips: List(blocks.Strip) = .empty,

    pub fn deinit(d: *Decoder) void {
        d.drop();
        for (&d.f.units, &d.held_units) |*u, *n| {
            d.a.free(u.ptr[0..n.*]);
            n.* = 0;
        }
        for (d.tiles.items) |*t| t.deinit();
        d.tiles.deinit(d.a);
        for (d.strips.items) |*s| s.deinit(d.a);
        d.strips.deinit(d.a);
        d.pieces.deinit(d.a);
        d.seen.deinit(d.a);
        for (d.pool.items) |p| p.free(d.a);
        d.pool.deinit(d.a);
    }

    fn drop(d: *Decoder) void {
        const f = &d.f;
        d.a.free(f.blocks.ptr[0..d.held]);
        d.a.free(f.who.ptr[0..d.held]);
        d.a.free(f.tx.ptr[0..d.held]);
        d.a.free(f.field.ptr[0 .. d.held / 4]);
        d.a.free(f.cdef.ptr[0..d.held_cdef]);
        f.blocks = &.{};
        f.who = &.{};
        f.tx = &.{};
        f.field = &.{};
        f.cdef = &.{};
        d.held = 0;
        d.held_cdef = 0;
    }

    /// `data` es la caja `av1C`, que lleva la forma del vídeo, o nada.
    pub fn setup(d: *Decoder, data: []const u8) Failure!void {
        if (data.len > 4) _ = try d.pass(data[4..]);
    }

    /// Antes de saltar a una imagen que no depende de otras.
    pub fn restart(d: *Decoder) void {
        for (&d.slots) |*s| {
            if (s.*) |p| p.users -= 1;
            s.* = null;
        }
        d.head = null;
    }

    pub fn find(d: *const Decoder, tag: u32) ?*const Picture {
        for (d.seen.items) |s| if (s.tag == tag) return s.picture;
        return null;
    }

    fn no(d: *Decoder, why: []const u8) Failure {
        d.why = why;
        return error.Unsupported;
    }

    /// Lo que guarda el archivo para un instante.
    pub fn decode(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        d.head = null;
        var bad = false;
        const shown = d.pass(data) catch |e| switch (e) {
            error.Damaged => blk: {
                bad = true;
                break :blk null;
            },
            else => return e,
        };
        // Si no sale nada nuevo se sigue viendo la de antes.
        const p = shown orelse d.last orelse return error.Damaged;
        try d.show(p, tag);
        if (bad) return error.Damaged;
    }

    /// Recorre las partes de `data`. Devuelve la última imagen que haya que enseñar.
    fn pass(d: *Decoder, data: []const u8) Failure!?*Picture {
        var shown: ?*Picture = null;
        var left = data;
        while (left.len > 0) {
            const first = left[0];
            left = left[1..];
            const kind = first >> 3 & 15;
            var layer: [2]u32 = .{ 0, 0 };
            const layered = first & 4 != 0;
            if (layered) {
                if (left.len == 0) return error.Damaged;
                layer = .{ left[0] >> 5, left[0] >> 3 & 3 };
                left = left[1..];
            }
            var size = left.len;
            if (first & 2 != 0) {
                size = 0;
                for (0..8) |i| {
                    if (left.len == 0) return error.Damaged;
                    const v = left[0];
                    left = left[1..];
                    size |= @as(usize, v & 127) << @intCast(7 * i);
                    if (v < 128) break;
                }
            }
            if (size > left.len) return error.Damaged;
            const own = left[0..size];
            left = left[size..];
            if (kind == 1) {
                try d.sequence(own);
                continue;
            }
            const s = &(d.s orelse continue);
            const l = s.layers[0];
            if (layered and l != 0 and (l >> @intCast(layer[0]) & 1 == 0 or l >> @intCast(layer[1] + 8) & 1 == 0)) continue;
            switch (kind) {
                3, 6 => {
                    // La cabecera puede venir repetida.
                    if (d.head != null) continue;
                    var bits: heads.Bits = .{ .data = own };
                    if (try d.begin(&bits, layer)) |p| shown = p;
                    if (kind == 6 and d.head != null) {
                        if (try d.group(own[@min((bits.at + 7) >> 3, own.len)..])) |p| shown = p;
                    }
                },
                4 => if (d.head != null) {
                    if (try d.group(own)) |p| shown = p;
                },
                else => {},
            }
        }
        return shown;
    }

    fn sequence(d: *Decoder, data: []const u8) Failure!void {
        const s = heads.Sequence.read(data) orelse return error.Damaged;
        if (s.deep > 10) return d.no("este vídeo es de doce bits, y aún no se admite");
        if (!s.half_x or !s.half_y) return d.no("este vídeo guarda el color de una forma que aún no se admite (4:2:2 o 4:4:4)");
        if (@popCount(s.layers[0] >> 8) > 1) return d.no("este vídeo lleva varios tamaños a la vez, y aún no se admite");
        d.s = s;
        d.transfer = s.transfer;
        d.matrix = s.matrix;
        d.full = s.full;
    }

    // ---------------------------------------------------------- imágenes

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

    fn room(d: *Decoder, width: usize, height: usize, ten: bool) Allocator.Error!*Picture {
        var i: usize = 0;
        while (i < d.pool.items.len) {
            const p = d.pool.items[i];
            if (p.users == 0 and p != d.last) {
                if (p.width == width and p.height == height and p.ten == ten) return p;
                p.free(d.a);
                _ = d.pool.swapRemove(i);
            } else i += 1;
        }
        const p = try Picture.make(d.a, width, height, ten);
        errdefer p.free(d.a);
        try d.pool.append(d.a, p);
        return p;
    }

    /// La que se enseña, con su grano si lo lleva.
    fn finished(d: *Decoder, p: *Picture) Allocator.Error!*Picture {
        const g = &p.head.grain;
        if (!g.on) return p;
        p.users += 1;
        defer p.users -= 1;
        const out = try d.room(p.width, p.height, p.ten);
        const Grainy = struct {
            grain: clean.Grain,
            from: *const Picture,
            to: *Picture,
            planes: usize,
            identity: bool,
            fn one(w: *const @This(), i: usize) void {
                if (w.from.ten) w.grain.add(10, w.from, w.to, w.planes, w.identity, i) else w.grain.add(8, w.from, w.to, w.planes, w.identity, i);
            }
        };
        const planes: usize = if (d.s.?.gray) 1 else 3;
        const w: Grainy = .{ .grain = .make(g, if (p.ten) 10 else 8, planes), .from = p, .to = out, .planes = planes, .identity = d.matrix == 0 };
        crew.run((p.height + 31) / 32, &w, Grainy.one);
        return out;
    }

    /// Lee la cabecera de una imagen. Devuelve la que haya que enseñar, si ya estaba.
    fn begin(d: *Decoder, bits: *heads.Bits, layer: [2]u32) Failure!?*Picture {
        const s = &d.s.?;
        var refs: heads.Refs = @splat(null);
        for (&refs, d.slots) |*to, p| if (p) |own| {
            to.* = &own.head;
        };
        const h = try heads.read(bits, s, &refs, layer);
        if (h.again) |i| {
            const p = d.slots[i] orelse return error.Damaged;
            const out = try d.finished(p);
            // Una suelta que se enseña ahora vale como si empezara de nuevo.
            if (p.head.kind == .key) for (0..8) |k| d.place(k, p);
            return out;
        }
        if (h.wide > 4096 or h.height > 2304) return d.no("este vídeo es más grande de lo que se admite (4096 x 2304)");
        if (!h.alone()) for (h.refs) |i| {
            const p = d.slots[i] orelse return error.Damaged;
            if (p.ten != (s.deep > 8)) return error.Damaged;
            if (2 * h.width < p.width or 2 * h.height < p.height or h.width > 16 * p.width or h.height > 16 * p.height) return error.Damaged;
        };
        d.pieces.clearRetainingCapacity();
        d.head = h;
        return null;
    }

    fn place(d: *Decoder, i: usize, p: *Picture) void {
        p.users += 1;
        if (d.slots[i]) |old| old.users -= 1;
        d.slots[i] = p;
    }

    /// Unos cuantos trozos de la imagen. Cuando están todos se hace.
    fn group(d: *Decoder, data: []const u8) Failure!?*Picture {
        const h = &d.head.?;
        const all = h.tile_cols * h.tile_rows;
        var b: heads.Bits = .{ .data = data };
        var first: usize = 0;
        var last = all - 1;
        if (all > 1 and b.flag()) {
            first = b.get(h.tile_bits);
            last = b.get(h.tile_bits);
        }
        if (first != d.pieces.items.len or last < first or last >= all) {
            d.head = null;
            return error.Damaged;
        }
        errdefer d.head = null;
        var left = data[@min((b.at + 7) >> 3, data.len)..];
        for (first..last + 1) |i| {
            var size = left.len;
            if (i < last) {
                if (left.len < h.size_bytes) return error.Damaged;
                size = 1;
                for (left[0..h.size_bytes], 0..) |v, k| size += @as(usize, v) << @intCast(8 * k);
                left = left[h.size_bytes..];
            }
            if (size > left.len or size == 0) return error.Damaged;
            try d.pieces.append(d.a, left[0..size]);
            left = left[size..];
        }
        if (last + 1 < all) return null;
        defer d.head = null;
        const p = try d.make();
        return if (h.show) try d.finished(p) else null;
    }

    fn fit(d: *Decoder, comptime T: type, to: *[]T, held: usize, n: usize) Allocator.Error!void {
        if (held < n) {
            const new = try d.a.alloc(T, n);
            d.a.free(to.ptr[0..held]);
            to.* = new;
        }
        to.len = n;
    }

    /// Hace la imagen entera y la deja donde digan que se guarde.
    fn make(d: *Decoder) Failure!*Picture {
        const f = &d.f;
        const h = &d.head.?;
        const s = &d.s.?;
        const ten = s.deep > 8;
        f.s = s.*;
        f.h = h.*;
        f.cols = h.cols;
        f.rows = h.rows;
        const n = f.cols * f.rows;
        if (d.held < n) {
            d.drop();
            errdefer d.drop();
            f.blocks = &.{};
            const more = d.a;
            const own_blocks = try more.alloc(blocks.Block, n);
            errdefer more.free(own_blocks);
            const own_who = try more.alloc(u32, n);
            errdefer more.free(own_who);
            const own_tx = try more.alloc(u8, n);
            errdefer more.free(own_tx);
            f.field = try more.alloc(blocks.Trace, n / 4);
            f.blocks = own_blocks;
            f.who = own_who;
            f.tx = own_tx;
            d.held = n;
        }
        f.cdef_cols = (f.cols + 15) / 16 + 2;
        const cdefs = f.cdef_cols * ((f.rows + 15) / 16 + 2);
        try d.fit(i8, &f.cdef, d.held_cdef, cdefs);
        d.held_cdef = @max(d.held_cdef, cdefs);
        @memset(f.who, blocks.none);
        @memset(f.cdef, -1);
        if (h.restores) for (0..f.planes()) |plane| {
            const by: u5 = @intFromBool(plane > 0);
            const unit = @as(usize, 1) << h.unit[plane];
            f.unit_cols[plane] = @max((((h.wide + by) >> by) + unit / 2) / unit, 1);
            f.unit_rows[plane] = @max((((h.height + by) >> by) + unit / 2) / unit, 1);
            const many = f.unit_cols[plane] * f.unit_rows[plane];
            try d.fit(blocks.Unit, &f.units[plane], d.held_units[plane], many);
            d.held_units[plane] = @max(d.held_units[plane], many);
            @memset(f.units[plane], .{});
        };

        const p = try d.room(h.width, h.height, ten);
        try p.grow(d.a, f.cols, f.rows);
        p.users += 1;
        defer p.users -= 1;
        f.parts = p.parts;
        f.parts_before = null;
        @memset(p.parts, 0);
        var refs: [8]?*const Picture = @splat(null);
        f.scaled = @splat(false);
        if (!h.alone()) for (h.refs, 1..) |i, k| {
            const o = d.slots[i].?;
            refs[k] = o;
            f.scaled[k] = o.width != h.width or o.height != h.height;
        };
        var modes: *const codes.Modes = &.{};
        var levels: *const codes.Levels = &codes.levels[if (h.q <= 20) 0 else if (h.q <= 60) 1 else if (h.q <= 120) 2 else 3];
        if (h.first != 7) {
            const o = d.slots[h.refs[h.first]].?;
            modes = &o.modes;
            levels = &o.levels;
            if (h.parts and o.head.cols == h.cols and o.head.rows == h.rows) f.parts_before = o.parts;
        }
        if (h.ref_moves) d.project(&refs);

        // Puede hacer falta otra para cada filtro, porque leen de la anterior.
        const cleaned = if (h.cdef_on) try d.room(h.width, h.height, ten) else p;
        cleaned.users += 1;
        defer cleaned.users -= 1;
        const wider = h.wide != h.width;
        var last = cleaned;
        var raw = p;
        if (wider) {
            raw = try d.room(h.wide, h.height, ten);
            raw.users += 1;
        }
        defer if (wider) {
            raw.users -= 1;
        };
        const before = if (!wider) cleaned else if (cleaned == p) raw else try d.room(h.wide, h.height, ten);
        before.users += 1;
        defer before.users -= 1;
        last = before;
        if (h.restores) last = try d.room(h.wide, h.height, ten);
        last.users += 1;
        defer last.users -= 1;

        const sheets: Sheets = .{ .p = p, .cleaned = cleaned, .raw = raw, .before = before, .last = last };
        if (ten) try Work(10).run(d, &sheets, &refs, modes, levels) else try Work(8).run(d, &sheets, &refs, modes, levels);

        if (last != p) {
            try last.grow(d.a, f.cols, f.rows);
            std.mem.swap([]Trail, &last.trail, &p.trail);
            std.mem.swap([]u8, &last.parts, &p.parts);
        }
        if (h.parts and !h.parts_map) {
            if (f.parts_before) |old| @memcpy(last.parts, old) else @memset(last.parts, 0);
        }
        last.head = h.*;
        if (h.freeze) {
            last.modes = modes.*;
            last.levels = levels.*;
        } else {
            const t = &d.tiles.items[h.keeper];
            last.modes = t.modes;
            last.levels = t.levels;
            forget(codes.Modes, &last.modes);
            forget(codes.Levels, &last.levels);
        }
        for (0..8) |i| if (h.fresh >> @intCast(i) & 1 == 1) d.place(i, last);
        return last;
    }

    /// Olvida cuántas veces se ha usado cada cosa, que va detrás de lo probable que es.
    fn forget(comptime T: type, v: *T) void {
        switch (@typeInfo(T)) {
            .@"struct" => |s| inline for (s.fields) |own| forget(own.type, &@field(v, own.name)),
            .array => |s| if (s.child == u16) {
                v[s.len - 1] = 0;
            } else for (v) |*own| forget(s.child, own),
            else => @compileError("no es una tabla"),
        }
    }

    // ------------------------------------------- por dónde pasó cada cosa

    const Source = struct { from: *const Picture, ref: usize, sign: i32 };

    /// Lleva los movimientos de las imágenes de alrededor a donde caerían en esta.
    fn project(d: *Decoder, refs: *const [8]?*const Picture) void {
        const f = &d.f;
        const h = &f.h;
        const Look = struct {
            f: *const blocks.Frame,
            list: [5]Source = undefined,
            many: usize = 0,
            fn add(l: *@This(), all: *const [8]?*const Picture, ref: usize, sign: i32) bool {
                const o = all[ref].?;
                if (o.head.cols != l.f.cols or o.head.rows != l.f.rows or o.head.alone()) return false;
                l.list[l.many] = .{ .from = o, .ref = ref, .sign = sign };
                l.many += 1;
                return true;
            }
            fn one(l: *const @This(), i: usize) void {
                rows(l.f, l.list[0..l.many], i * 8);
            }
        };
        var l: Look = .{ .f = f };
        if (refs[1].?.head.orders[7] != h.orders[4]) _ = l.add(refs, 1, -1);
        var left: i32 = 1;
        for ([3]usize{ 5, 6, 7 }) |k| {
            if (h.behind[k] and (k < 7 or left >= 0) and l.add(refs, k, 1)) left -= 1;
        }
        if (left >= 0) _ = l.add(refs, 2, -1);
        crew.run((f.rows / 2 + 7) / 8, &l, Look.one);
    }

    fn rows(f: *const blocks.Frame, list: []const Source, from: usize) void {
        const w = f.cols / 2;
        const end = @min(from + 8, f.rows / 2);
        @memset(f.field[from * w .. end * w], .{});
        const s = &f.s;
        const h = &f.h;
        const Look = struct {
            fn step(v: i32) i32 {
                return if (v >= 0) v >> 6 else -((-v) >> 6);
            }
        };
        for (list) |own| {
            const now = h.orders[own.ref];
            const to_here = s.distance(now, h.order);
            if (@abs(to_here) > 31) continue;
            var spans: [8]i32 = @splat(0);
            for (spans[1..], own.from.head.orders[1..]) |*v, o| v.* = s.distance(now, o);
            for (from..end) |y| for (own.from.trail[y * w ..][0..w], 0..) |t, x| {
                if (t.ref == 0) continue;
                const span = spans[t.ref];
                if (span <= 0 or span > 31) continue;
                const m = warps.project(t.move, to_here * own.sign, @intCast(span));
                const to_y = @as(i32, @intCast(y)) + own.sign * Look.step(m[0]);
                const to_x = @as(i32, @intCast(x)) + own.sign * Look.step(m[1]);
                const base: i32 = @intCast(x & ~@as(usize, 7));
                if (to_y < from or to_y >= end or to_x < @max(base - 8, 0) or to_x >= @min(base + 16, @as(i32, @intCast(w)))) continue;
                f.field[@as(usize, @intCast(to_y)) * w + @as(usize, @intCast(to_x))] = .{ .move = t.move, .span = @intCast(span) };
            };
        }
    }
};

/// Por dónde pasa una imagen: recién pintada, sin reflejos, las dos ya ensanchadas, y la última.
const Sheets = struct { p: *Picture, cleaned: *Picture, raw: *Picture, before: *Picture, last: *Picture };

// --------------------------------------------------------------- el reparto

fn Work(comptime depth: comptime_int) type {
    return struct {
        const W = @This();
        const Clean = clean.Clean(depth);
        const Job = struct {
            what: enum { read, paint, soften, dering, restore },
            at: usize,
            col: usize = 0,
        };
        threadlocal var painter: Paint(depth) = undefined;

        d: *Decoder,
        f: *blocks.Frame,
        sheets: *const Sheets,
        refs: *const [8]?*const Picture,
        softness: clean.Softness,
        jobs: []Job,
        /// Lo que mide un cuadro grande, y cuántas filas de ellos hay.
        big: usize,
        lines: usize,
        bands: usize,
        /// Por dónde va cada cosa: leer, pintar, las junturas de pie, las tumbadas y los reflejos.
        read: []Atomic,
        painted: []Atomic,
        sides: []Atomic,
        soft: []Atomic,
        cleaned: []Atomic,
        out_of_memory: Atomic = .init(0),
        bad: Atomic = .init(0),

        fn run(d: *Decoder, sheets: *const Sheets, refs: *const [8]?*const Picture, modes: *const codes.Modes, levels: *const codes.Levels) Failure!void {
            const f = &d.f;
            const h = &f.h;
            guess.Wedges.prepare();
            var arena = std.heap.ArenaAllocator.init(d.a);
            defer arena.deinit();
            const own = arena.allocator();
            const big: usize = if (f.s.large) 32 else 16;
            const lines = (f.rows + big - 1) / big;
            const bands = (f.rows + band - 1) / band;
            const tiles = h.tile_cols * h.tile_rows;
            while (d.tiles.items.len < tiles) try d.tiles.append(d.a, .{ .a = d.a });
            while (d.strips.items.len < lines * h.tile_cols) try d.strips.append(d.a, .{});
            for (d.pieces.items, 0..) |data, i| try d.tiles.items[i].start(f, data, i / h.tile_cols, i % h.tile_cols, modes, levels);
            const counts = try own.alloc(Atomic, tiles + lines * h.tile_cols + 3 * bands);
            for (counts) |*v| v.* = .init(0);
            const a1 = tiles;
            const a2 = a1 + lines * h.tile_cols;
            var w: W = .{
                .d = d,
                .f = f,
                .sheets = sheets,
                .refs = refs,
                .softness = .make(h),
                .jobs = undefined,
                .big = big,
                .lines = lines,
                .bands = bands,
                .read = counts[0..a1],
                .painted = counts[a1..a2],
                .sides = counts[a2..][0..bands],
                .soft = counts[a2 + bands ..][0..bands],
                .cleaned = counts[a2 + 2 * bands ..][0..bands],
            };
            // Cada tarea solo espera a otras que van antes, así que nunca se quedan todas parados.
            var jobs: List(Job) = .empty;
            for (0..tiles) |i| try jobs.append(own, .{ .what = .read, .at = i });
            const wider = h.wide != h.width;
            const restores = if (h.restores and !wider) (h.height + 8 + 63) / 64 else 0;
            var softs: usize = 0;
            var derings: usize = 0;
            var others: usize = 0;
            for (0..lines) |r| {
                for (0..h.tile_cols) |c| try jobs.append(own, .{ .what = .paint, .at = r, .col = c });
                while (softs < bands and @min(softs + 1, bands - 1) * band / big <= r) : (softs += 1) try jobs.append(own, .{ .what = .soften, .at = softs });
                while (derings < bands and @min(derings + 1, bands - 1) < softs) : (derings += 1) try jobs.append(own, .{ .what = .dering, .at = derings });
                while (others < restores and @min(others, bands - 1) < derings) : (others += 1) try jobs.append(own, .{ .what = .restore, .at = others });
            }
            w.jobs = jobs.items;
            crew.run(w.jobs.len, &w, one);
            if (w.out_of_memory.load(.monotonic) != 0) return error.OutOfMemory;
            if (w.bad.load(.monotonic) != 0) return error.Damaged;
            if (!wider) return;
            crew.run(bands, &w, struct {
                fn one(v: *const W, i: usize) void {
                    Clean.stretch(v.f, v.sheets.p, v.sheets.raw, i);
                    if (v.sheets.before != v.sheets.raw) Clean.stretch(v.f, v.sheets.cleaned, v.sheets.before, i);
                }
            }.one);
            if (h.restores) crew.run((h.height + 8 + 63) / 64, &w, struct {
                fn one(v: *const W, i: usize) void {
                    Clean.restore(v.f, v.sheets.raw, v.sheets.before, v.sheets.last, i);
                }
            }.one);
        }

        fn mark(v: *Atomic, n: usize) void {
            v.store(@intCast(n), .release);
            std.Thread.Futex.wake(v, std.math.maxInt(u32));
        }
        /// Ya no va a avanzar más: quien lo espere que no espere.
        fn close(v: *Atomic) void {
            _ = v.fetchOr(crew.closed_bit, .release);
            std.Thread.Futex.wake(v, std.math.maxInt(u32));
        }

        fn one(w: *W, i: usize) void {
            const j = w.jobs[i];
            switch (j.what) {
                .read => w.reading(j.at),
                .paint => {
                    const v = &w.painted[j.at * w.f.h.tile_cols + j.col];
                    if (!w.painting(j.at, j.col, v)) close(v);
                },
                .soften => if (!w.softening(j.at)) {
                    close(&w.sides[j.at]);
                    close(&w.soft[j.at]);
                },
                .dering => {
                    const v = &w.cleaned[j.at];
                    if (!w.around(w.soft, j.at)) return close(v);
                    if (w.sheets.cleaned != w.sheets.p) Clean.dering(w.f, w.sheets.p, w.sheets.cleaned, j.at);
                    mark(v, 1);
                },
                .restore => {
                    if (!w.around(w.cleaned, j.at)) return;
                    Clean.restore(w.f, w.sheets.p, w.sheets.cleaned, w.sheets.last, j.at);
                },
            }
        }

        /// Espera a una franja y a las dos de al lado, si van antes en la lista.
        fn around(w: *const W, all: []const Atomic, at: usize) bool {
            if (at > 0 and !crew.past(&all[at - 1], 0)) return false;
            if (at < w.bands and !crew.past(&all[at], 0)) return false;
            if (all.ptr == w.soft.ptr and at + 1 < w.bands and !crew.past(&all[at + 1], 0)) return false;
            return true;
        }

        fn reading(w: *W, i: usize) void {
            const t = &w.d.tiles.items[i];
            const cols = w.f.h.tile_cols;
            var row = t.row_from;
            var n: usize = 0;
            while (row < t.row_to) : (row += w.big) {
                t.line(row, &w.d.strips.items[row / w.big * cols + i % cols]) catch |e| {
                    (if (e == error.OutOfMemory) &w.out_of_memory else &w.bad).store(1, .monotonic);
                    return close(&w.read[i]);
                };
                n += 1;
                mark(&w.read[i], n);
            }
        }

        fn painting(w: *W, line: usize, col: usize, v: *Atomic) bool {
            const f = w.f;
            const h = &f.h;
            const row = line * w.big;
            var tile: usize = 0;
            while (h.row_from[tile + 1] <= row) tile += 1;
            const first = h.row_from[tile];
            const from = h.col_from[col];
            const to = h.col_from[col + 1];
            if (!crew.past(&w.read[tile * h.tile_cols + col], (row - first) / w.big)) return false;
            const p = &painter;
            p.start(f, w.refs, w.sheets.p, &w.d.strips.items[line * h.tile_cols + col], .{ .row_to = h.row_from[tile + 1], .col_from = from, .col_to = to });
            const many = (to - from + w.big - 1) / w.big;
            // Al copiar de la propia imagen se puede ir más a la derecha.
            const lag: usize = if (h.copies) 6 else 1;
            for (0..many) |k| {
                if (row > first and !crew.past(&w.painted[(line - 1) * h.tile_cols + col], @min(k + lag, many - 1))) return false;
                p.square(k, row, from + k * w.big);
                mark(v, k + 1);
            }
            return true;
        }

        fn softening(w: *W, at: usize) bool {
            const f = w.f;
            const h = &f.h;
            // La fila de abajo se adivina con esta antes de suavizarla.
            for ([2]usize{ at, @min(at + 1, w.bands - 1) }) |k| {
                for (0..h.tile_cols) |c| {
                    const many = (h.col_from[c + 1] - h.col_from[c] + w.big - 1) / w.big;
                    if (!crew.past(&w.painted[k * band / w.big * h.tile_cols + c], many - 1)) return false;
                }
            }
            const on = h.soft[0] != 0 or h.soft[1] != 0;
            if (on) Clean.soften(f, &w.softness, w.sheets.p, at, false);
            mark(&w.sides[at], 1);
            if (at > 0 and !crew.past(&w.sides[at - 1], 0)) return false;
            if (on) Clean.soften(f, &w.softness, w.sheets.p, at, true);
            w.remember(at);
            mark(&w.soft[at], 1);
            return true;
        }

        /// Guarda cómo se movió cada cuadro de 8, para las siguientes.
        fn remember(w: *W, at: usize) void {
            const f = w.f;
            const h = &f.h;
            const half = f.cols / 2;
            var row = at * band;
            while (row < @min((at + 1) * band, f.rows)) : (row += 2) {
                const line = w.sheets.p.trail[row / 2 * half ..][0..half];
                if (h.alone()) {
                    @memset(line, .{});
                    continue;
                }
                for (line, 0..) |*to, x| {
                    const b = f.at(row + 1, 2 * x + 1);
                    to.* = .{};
                    for (b.refs, b.moves) |ref, m| {
                        if (ref <= 0 or f.s.distance(h.orders[@intCast(ref)], h.order) >= 0) continue;
                        if (@abs(m[0]) <= 4095 and @abs(m[1]) <= 4095) to.* = .{ .move = m, .ref = @intCast(ref) };
                    }
                }
            }
        }
    };
}

// ---------------------------------------------------------------- frontera

/// Se compila aparte de los otros lectores, que juntos tardan mucho. Quien lo usa está en
/// `film.zig`.
export fn edilpir_av1_open(keep: usize) ?*Decoder {
    const d = memory.a.create(Decoder) catch return null;
    d.* = .{ .keep = keep };
    return d;
}

export fn edilpir_av1_close(d: *Decoder) void {
    d.deinit();
    memory.a.destroy(d);
}

export fn edilpir_av1_restart(d: *Decoder) void {
    d.restart();
}

fn told(result: Failure!void) far.Told {
    return if (result) .fine else |e| switch (e) {
        error.OutOfMemory => .full,
        error.Unsupported => .unsupported,
        error.Damaged => .damaged,
    };
}

export fn edilpir_av1_setup(d: *Decoder, head: [*]const u8, size: usize) far.Told {
    return told(d.setup(head[0..size]));
}

export fn edilpir_av1_decode(d: *Decoder, data: [*]const u8, size: usize, tag: u32) far.Told {
    return told(d.decode(data[0..size], tag));
}

export fn edilpir_av1_why(d: *const Decoder, size: *usize) [*]const u8 {
    size.* = d.why.len;
    return d.why.ptr;
}

/// La imagen `tag` o, si no está y vale otra, la última. Falso si no hay ninguna.
export fn edilpir_av1_look(d: *const Decoder, tag: u32, any: bool, out: *far.Seen) bool {
    const p = d.find(tag) orelse (if (any) d.last else null) orelse return false;
    out.* = .{ .width = p.width, .height = p.height, .full = d.full, .ten = p.ten, .matrix = d.matrix, .transfer = d.transfer };
    for (&out.planes, p.from, p.stride) |*o, from, stride| {
        const grain: usize = if (p.ten) 2 else 1;
        o.* = .{ .data = p.data.ptr + from * grain, .size = p.data.len - from * grain, .stride = stride * grain };
    }
    return true;
}
