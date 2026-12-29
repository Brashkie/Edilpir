//! Lectura y escritura de la geometría de los archivos OBJ, por trozos y en paralelo.
//!
//! Al leer, cada trozo acaba en un final de línea y no sabe cuántos vértices hay antes:
//! los índices que cuentan hacia atrás se guardan respecto a él, y se resuelven después.

const std = @import("std");
const builtin = @import("builtin");
const picture = @import("picture.zig");

const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const List = std.ArrayListUnmanaged;
const Error = error{ OutOfMemory, Failed };
const none: u32 = std.math.maxInt(u32);
const P = [3]f32;
const Uv = [2]f32;

const Task = *const fn (*const anyopaque, usize) callconv(.c) void;
extern fn edilpir_pool_shared() *anyopaque;
extern fn edilpir_pool_run(pool: *anyopaque, count: usize, context: *const anyopaque, task: Task) void;

/// Los hilos están en la otra parte del núcleo, que en las pruebas no se enlaza.
fn run(count: usize, context: *const anyopaque, task: Task) void {
    if (!builtin.is_test and count > 1) return edilpir_pool_run(edilpir_pool_shared(), count, context, task);
    for (0..count) |i| task(context, i);
}

fn Slice(comptime T: type) type {
    return extern struct {
        ptr: [*]const T,
        len: usize,

        fn of(items: []const T) @This() {
            return .{ .ptr = items.ptr, .len = items.len };
        }
        fn get(s: @This()) []const T {
            return s.ptr[0..s.len];
        }
    };
}

// ------------------------------------------------------------------- números

fn isSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

/// Un número decimal, redondeado al más cercano. Nulo si no lo es o no cabe.
fn number(word: []const u8) ?f32 {
    var i: usize = 0;
    const negative = word.len > 0 and word[0] == '-';
    if (word.len > 0 and (word[0] == '-' or word[0] == '+')) i = 1;
    var digits: u64 = 0;
    var kept: usize = 0;
    var seen = false;
    var exponent: i64 = 0;
    var point = false;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '.') {
            if (point) return null;
            point = true;
            continue;
        }
        if (c < '0' or c > '9') break;
        seen = true;
        // Los ceros de delante no cuentan.
        if (kept < 19) {
            digits = digits * 10 + (c - '0');
            if (digits > 0) kept += 1;
            if (point) exponent -= 1;
        } else {
            kept += 1;
            if (!point) exponent += 1;
        }
    }
    if (!seen) return null;
    if (i < word.len) {
        if (word[i] != 'e' and word[i] != 'E') return null;
        i += 1;
        const below = i < word.len and word[i] == '-';
        if (i < word.len and (word[i] == '-' or word[i] == '+')) i += 1;
        if (i == word.len) return null;
        var own: i64 = 0;
        for (word[i..]) |c| {
            if (c < '0' or c > '9') return null;
            own = @min(own * 10 + (c - '0'), 100_000);
        }
        exponent += if (below) -own else own;
    }
    // Con estos tamaños la cuenta en doble precisión solo redondea una vez. La segunda, al
    // pasar a simple, solo puede fallar justo en la mitad entre dos.
    if (kept <= 19 and digits < 1 << 53 and exponent >= -22 and exponent <= 22) {
        const whole: f64 = @floatFromInt(digits);
        const ten = powers[@abs(exponent)];
        const exact = if (exponent < 0) whole / ten else whole * ten;
        const bits: u64 = @bitCast(exact);
        if (bits & 0x1FFF_FFFF != 0x1000_0000) {
            const value: f32 = @floatCast(exact);
            return if (negative) -value else value;
        }
    }
    const value = std.fmt.parseFloat(f32, word) catch return null;
    return if (std.math.isFinite(value)) value else null;
}

const powers = blk: {
    var p: [23]f64 = undefined;
    p[0] = 1;
    for (p[1..], p[0..22]) |*x, last| x.* = last * 10;
    break :blk p;
};

// ------------------------------------------------------------------- lectura

/// Índices de una esquina. Con el bit más alto son respecto al principio del trozo, más
/// `middle` porque pueden caer antes.
const Corner = struct { v: u32, uv: u32 };
const relative: u32 = 1 << 31;
const middle: u32 = 1 << 30;

const Kind = enum(u32) { object, material, smooth, library };
/// Algo que cambia a partir de una cara del trozo.
const Change = struct { face: u32, kind: Kind, text: []const u8 };

const Chunk = struct {
    text: []const u8,
    arena: Arena,
    positions: List(P) = .empty,
    uvs: List(Uv) = .empty,
    corners: List(Corner) = .empty,
    ends: List(u32) = .empty,
    changes: List(Change) = .empty,
    lines: usize = 0,
    message: []const u8 = "",
    /// Vértices y UV que hay en los anteriores.
    first: u32 = 0,
    first_uv: u32 = 0,
    bad: ?usize = null,

    /// La línea siguiente, sin comentario ni espacios en los extremos. Una barra invertida
    /// al final la une con la que sigue.
    fn line(c: *Chunk, at: *usize) ?[]const u8 {
        if (at.* >= c.text.len) return null;
        const rest = c.text[at.*..];
        var end: usize = 0;
        while (true) {
            end = std.mem.indexOfScalarPos(u8, rest, end, '\n') orelse rest.len;
            c.lines += 1;
            if (end == rest.len or !continues(rest[0..end])) break;
            end += 1;
        }
        at.* += end + 1;
        const own = rest[0..end];
        return trim(own[0 .. std.mem.indexOfScalar(u8, own, '#') orelse own.len]);
    }

    fn parse(raw: *const anyopaque, i: usize) callconv(.c) void {
        const chunks: [*]Chunk = @constCast(@ptrCast(@alignCast(raw)));
        const c = &chunks[i];
        c.read() catch |e| {
            if (e == error.OutOfMemory) c.message = "no hay memoria suficiente";
        };
    }

    fn fail(c: *Chunk, message: []const u8) Error {
        c.message = message;
        return error.Failed;
    }

    fn read(c: *Chunk) Error!void {
        const a = c.arena.allocator();
        var at: usize = 0;
        while (c.line(&at)) |own| {
            var words: Words = .{ .rest = own };
            const word = words.next() orelse continue;
            if (std.mem.eql(u8, word, "v")) {
                var p: P = undefined;
                for (&p) |*x| x.* = try c.coordinate(&words);
                try c.positions.append(a, p);
            } else if (std.mem.eql(u8, word, "vt")) {
                const u = try c.coordinate(&words);
                try c.uvs.append(a, .{ u, if (words.next()) |w| number(w) orelse 0 else 0 });
            } else if (std.mem.eql(u8, word, "f")) {
                const before = c.corners.items.len;
                while (words.next()) |w| {
                    const cut = std.mem.indexOfScalar(u8, w, '/');
                    const v = index(w[0 .. cut orelse w.len], c.positions.items.len) orelse return c.fail("índice no válido");
                    // Sin UV, o con una que no se entiende, la cara se queda sin imagen.
                    const uv = if (cut) |k| blk: {
                        const tail = w[k + 1 ..];
                        const text = tail[0 .. std.mem.indexOfScalar(u8, tail, '/') orelse tail.len];
                        break :blk index(text, c.uvs.items.len) orelse none;
                    } else none;
                    try c.corners.append(a, .{ .v = v, .uv = uv });
                }
                if (c.corners.items.len - before < 3) return c.fail("una cara necesita al menos 3 vértices");
                try c.ends.append(a, @intCast(c.corners.items.len));
            } else {
                const names = .{ .{ "o", Kind.object }, .{ "g", Kind.object }, .{ "usemtl", Kind.material }, .{ "s", Kind.smooth }, .{ "mtllib", Kind.library } };
                inline for (names) |n| if (std.mem.eql(u8, word, n[0])) {
                    const text = trim(words.rest);
                    if (n[1] != .object or text.len > 0) {
                        try c.changes.append(a, .{ .face = @intCast(c.ends.items.len), .kind = n[1], .text = text });
                    }
                };
            }
        }
    }

    fn coordinate(c: *Chunk, words: *Words) Error!f32 {
        const word = words.next() orelse return c.fail("faltan coordenadas");
        return number(word) orelse c.fail("coordenada no válida");
    }

    /// Los positivos empiezan en 1; los negativos cuentan desde el último.
    fn index(word: []const u8, count: usize) ?u32 {
        const back = word.len > 0 and word[0] == '-';
        const digits = if (back or (word.len > 0 and word[0] == '+')) word[1..] else word;
        if (digits.len == 0) return null;
        var value: u32 = 0;
        for (digits) |c| {
            if (c < '0' or c > '9') return null;
            value = value * 10 + (c - '0');
            if (value >= middle) return outside;
        }
        if (value == 0 or count >= middle) return outside;
        return if (back) relative | (middle + @as(u32, @intCast(count)) - value) else value - 1;
    }
    /// Bien escrito, pero no lo hay.
    const outside: u32 = relative - 1;

    /// Ya se sabe cuántos hay antes: pasa los índices a definitivos.
    fn resolve(raw: *const anyopaque, i: usize) callconv(.c) void {
        const all: *const Reader = @ptrCast(@alignCast(raw));
        const c = &all.chunks[i];
        for (c.corners.items, 0..) |*k, at| {
            k.v = absolute(k.v, c.first, all.points);
            if (k.uv != none) k.uv = absolute(k.uv, c.first_uv, all.uvs);
            if (k.v == none and c.bad == null) c.bad = at;
        }
    }
    fn absolute(value: u32, first: u32, count: u32) u32 {
        const own = if (value & relative == 0) value else blk: {
            const sum = @as(u64, value & ~relative) + first;
            break :blk if (sum < middle) none else @as(u32, @intCast(@min(sum - middle, none)));
        };
        return if (own < count) own else none;
    }

    /// En qué línea del trozo está la cara de una esquina.
    fn lineOf(c: *Chunk, corner: usize) usize {
        var face: usize = 0;
        while (c.ends.items[face] <= corner) face += 1;
        c.lines = 0;
        var at: usize = 0;
        while (c.line(&at)) |own| {
            var words: Words = .{ .rest = own };
            if (!std.mem.eql(u8, words.next() orelse "", "f")) continue;
            if (face == 0) break;
            face -= 1;
        }
        return c.lines;
    }
};

/// En un comentario la barra no cuenta: suele ser el final de una ruta de Windows.
fn continues(text: []const u8) bool {
    const own = if (text.len > 0 and text[text.len - 1] == '\r') text[0 .. text.len - 1] else text;
    if (own.len == 0 or own[own.len - 1] != '\\') return false;
    const start = if (std.mem.lastIndexOfScalar(u8, own, '\n')) |i| i + 1 else 0;
    return std.mem.indexOfScalarPos(u8, own, start, '#') == null;
}

fn trim(text: []const u8) []const u8 {
    var own = text;
    while (own.len > 0 and isSpace(own[0])) own = own[1..];
    while (own.len > 0 and isSpace(own[own.len - 1])) own.len -= 1;
    return own;
}

const Words = struct {
    rest: []const u8,

    fn next(w: *Words) ?[]const u8 {
        var from: usize = 0;
        const t = w.rest;
        while (from < t.len and (isSpace(t[from]) or (t[from] == '\\' and joins(t[from + 1 ..])))) from += 1;
        if (from == t.len) return null;
        var end = from;
        while (end < t.len and !isSpace(t[end]) and !(t[end] == '\\' and joins(t[end + 1 ..]))) end += 1;
        w.rest = t[end..];
        return t[from..end];
    }
    fn joins(rest: []const u8) bool {
        return std.mem.startsWith(u8, rest, "\n") or std.mem.startsWith(u8, rest, "\r\n");
    }
};

/// Caras con el mismo objeto y material, y solo los vértices que usan.
pub const Group = extern struct {
    name: Slice(u8),
    material: Slice(u8),
    positions: Slice(P),
    corners: Slice(u32),
    ends: Slice(u32),
    /// Por esquina, o vacío.
    uvs: Slice(Uv),
    smooth: u32,
};

const Read = extern struct {
    groups: Slice(Group),
    /// Archivos de materiales, separados por saltos de línea.
    libraries: Slice(u8),
    /// Vacío si todo ha ido bien.
    message: Slice(u8),
    line: usize,
};

const Reader = struct {
    chunks: []Chunk,
    points: u32 = 0,
    uvs: u32 = 0,

    /// Un tramo seguido de caras de un trozo.
    const Span = struct { chunk: u32, from: u32, to: u32 };
    const Rough = struct { name: []const u8, material: []const u8, smooth: bool, spans: List(Span) = .empty };

    fn read(a: Allocator, text: []const u8, name: []const u8, grain: usize, out: *Read) Error!void {
        const wanted = std.math.clamp(text.len / grain, 1, 64);
        var chunks: List(Chunk) = .empty;
        defer for (chunks.items) |*c| c.arena.deinit();
        var from: usize = 0;
        for (0..wanted) |i| {
            var to = @max(text.len * (i + 1) / wanted, from);
            while (to < text.len and (to == 0 or text[to - 1] != '\n' or continues(text[from .. to - 1]))) to += 1;
            if (to > from) try chunks.append(a, .{ .text = text[from..to], .arena = .init(std.heap.page_allocator) });
            from = to;
        }
        var r: Reader = .{ .chunks = chunks.items };
        run(r.chunks.len, r.chunks.ptr, Chunk.parse);
        var lines: usize = 0;
        var points: usize = 0;
        var uvs: usize = 0;
        for (r.chunks) |*c| {
            if (c.message.len > 0) {
                out.line = lines + c.lines;
                out.message = .of(c.message);
                return error.Failed;
            }
            lines += c.lines;
            c.first = @intCast(points);
            c.first_uv = @intCast(uvs);
            points += c.positions.items.len;
            uvs += c.uvs.items.len;
            if (points >= middle or uvs >= middle) {
                out.message = .of("demasiados vértices");
                return error.Failed;
            }
        }
        r.points = @intCast(points);
        r.uvs = @intCast(uvs);
        run(r.chunks.len, &r, Chunk.resolve);
        lines = 0;
        for (r.chunks) |*c| {
            const own = c.lines;
            if (c.bad) |bad| {
                out.line = lines + c.lineOf(bad);
                out.message = .of("índice fuera de rango");
                return error.Failed;
            }
            lines += own;
        }

        var rough: List(Rough) = .empty;
        var libraries: List(u8) = .empty;
        var known: std.StringHashMapUnmanaged(usize) = .empty;
        var object = name;
        var material: []const u8 = "";
        var smooth = false;
        var current: ?usize = null;
        for (r.chunks, 0..) |*c, i| {
            var face: u32 = 0;
            var next: usize = 0;
            while (true) {
                const change = if (next < c.changes.items.len) c.changes.items[next] else null;
                const to = if (change) |x| x.face else @as(u32, @intCast(c.ends.items.len));
                if (to > face) {
                    const slot = current orelse blk: {
                        const key = try std.mem.join(a, "\n", &.{ object, material });
                        const place = try known.getOrPut(a, key);
                        if (!place.found_existing) {
                            place.value_ptr.* = rough.items.len;
                            try rough.append(a, .{ .name = object, .material = material, .smooth = smooth });
                        }
                        break :blk place.value_ptr.*;
                    };
                    current = slot;
                    try rough.items[slot].spans.append(a, .{ .chunk = @intCast(i), .from = face, .to = to });
                    face = to;
                }
                const x = change orelse break;
                next += 1;
                switch (x.kind) {
                    .object => {
                        object = x.text;
                        current = null;
                    },
                    .material => {
                        material = x.text;
                        current = null;
                    },
                    .smooth => {
                        smooth = !std.mem.eql(u8, x.text, "off") and !std.mem.eql(u8, x.text, "0");
                        if (current) |slot| rough.items[slot].smooth = rough.items[slot].smooth or smooth;
                    },
                    .library => {
                        try libraries.appendSlice(a, x.text);
                        try libraries.append(a, '\n');
                    },
                }
            }
        }
        const groups = try a.alloc(Group, rough.items.len);
        const names = try a.alloc(u32, points);
        @memset(names, none);
        for (rough.items, groups) |own, *g| g.* = try r.gather(a, &own, names);
        out.groups = .of(groups);
        out.libraries = .of(libraries.items);
    }

    /// Junta las caras de un grupo. Deja `names` como estaba.
    fn gather(r: *const Reader, a: Allocator, own: *const Rough, names: []u32) Error!Group {
        var faces: usize = 0;
        var total: usize = 0;
        var mapped = false;
        for (own.spans.items) |s| {
            const corners, _ = r.of(s);
            faces += s.to - s.from;
            total += corners.len;
            // Basta con que una cara tenga todas las suyas.
            mapped = mapped or r.anyMapped(s);
        }
        const corners = try a.alloc(u32, total);
        const ends = try a.alloc(u32, faces);
        const uvs = try a.alloc(Uv, if (mapped) total else 0);
        var positions: List(P) = try .initCapacity(a, @min(total, names.len));
        var used: List(u32) = try .initCapacity(a, @min(total, names.len));
        var at: usize = 0;
        var face: usize = 0;
        for (own.spans.items) |s| {
            const from, const first = r.of(s);
            for (r.chunks[s.chunk].ends.items[s.from..s.to]) |end| {
                ends[face] = @intCast(at + end - first);
                face += 1;
            }
            for (from, corners[at..][0..from.len]) |k, *o| {
                if (names[k.v] == none) {
                    names[k.v] = @intCast(positions.items.len);
                    positions.appendAssumeCapacity(r.point(P, k.v));
                    used.appendAssumeCapacity(k.v);
                }
                o.* = names[k.v];
            }
            if (mapped) for (from, uvs[at..][0..from.len]) |k, *o| {
                o.* = if (k.uv == none) .{ 0, 0 } else r.point(Uv, k.uv);
            };
            at += from.len;
        }
        for (used.items) |v| names[v] = none;
        return .{
            .name = .of(try a.dupe(u8, own.name)),
            .material = .of(try a.dupe(u8, own.material)),
            .positions = .of(positions.items),
            .corners = .of(corners),
            .ends = .of(ends),
            .uvs = .of(uvs),
            .smooth = @intFromBool(own.smooth),
        };
    }

    fn firstOf(c: *const Chunk, face: u32) u32 {
        return if (face == 0) 0 else c.ends.items[face - 1];
    }

    /// Las esquinas de un tramo y dónde empiezan en su trozo.
    fn of(r: *const Reader, s: Span) struct { []const Corner, u32 } {
        const c = &r.chunks[s.chunk];
        const from = firstOf(c, s.from);
        return .{ c.corners.items[from..c.ends.items[s.to - 1]], from };
    }

    fn anyMapped(r: *const Reader, s: Span) bool {
        const c = &r.chunks[s.chunk];
        var from = firstOf(c, s.from);
        for (c.ends.items[s.from..s.to]) |end| {
            const whole = for (c.corners.items[from..end]) |k| {
                if (k.uv == none) break false;
            } else true;
            if (whole) return true;
            from = end;
        }
        return false;
    }

    /// Un vértice o una UV por su número en todo el archivo.
    fn point(r: *const Reader, comptime T: type, i: u32) T {
        var low: usize = 0;
        var high = r.chunks.len;
        while (high - low > 1) {
            const half = (low + high) / 2;
            const c = &r.chunks[half];
            if ((if (T == P) c.first else c.first_uv) <= i) low = half else high = half;
        }
        const c = &r.chunks[low];
        return if (T == P) c.positions.items[i - c.first] else c.uvs.items[i - c.first_uv];
    }
};

export fn edilpir_obj_read(text: Slice(u8), name: Slice(u8), out: *Read) ?*Arena {
    out.* = .{ .groups = .of(&.{}), .libraries = .of(&.{}), .message = .of(&.{}), .line = 0 };
    const own = picture.arena() orelse return null;
    Reader.read(own.allocator(), text.get(), name.get(), 1 << 17, out) catch |e| {
        if (e == error.OutOfMemory) out.message = .of("no hay memoria suficiente");
    };
    return own;
}

// ------------------------------------------------------------------ escritura

const Object = extern struct {
    positions: Slice(P),
    corners: Slice(u32),
    /// Vacío si todas las caras son triángulos.
    ends: Slice(u32),
    uvs: Slice(Uv),
    /// Columnas X, Y y Z, y traslación.
    matrix: [4]P,
    /// Lo que se escribe entre los vértices y las caras.
    middle: Slice(u8),
    /// Número del primer vértice y de la primera UV.
    first: usize,
    first_uv: usize,
    /// Si la colocación es un reflejo hay que darles la vuelta a las caras.
    mirrored: u32,

    const Part = struct { text: List(u8) = .empty, arena: Arena = .init(std.heap.page_allocator), full: bool = false };
    const Context = struct { o: *const Object, parts: []Part };
    const grain = 4096;

    fn faces(o: *const Object) usize {
        return if (o.ends.len > 0) o.ends.len else o.corners.len / 3;
    }

    fn write(raw: *const anyopaque, i: usize) callconv(.c) void {
        const x: *const Context = @ptrCast(@alignCast(raw));
        x.o.part(&x.parts[i], i, x.parts.len / 3) catch {
            x.parts[i].full = true;
        };
    }

    fn part(o: *const Object, p: *Part, i: usize, each: usize) !void {
        const a = p.arena.allocator();
        const k = i % each;
        const total = switch (i / each) {
            0 => o.positions.len,
            1 => o.uvs.len,
            else => o.faces(),
        };
        const from = total * k / each;
        const to = total * (k + 1) / each;
        try p.text.ensureTotalCapacity(a, (to - from) * 40);
        switch (i / each) {
            0 => for (o.positions.get()[from..to]) |v| {
                try p.text.append(a, 'v');
                for (0..3) |c| {
                    const m = &o.matrix;
                    try decimal(a, &p.text, m[0][c] * v[0] + m[1][c] * v[1] + m[2][c] * v[2] + m[3][c]);
                }
                try p.text.append(a, '\n');
            },
            1 => for (o.uvs.get()[from..to]) |uv| {
                try p.text.appendSlice(a, "vt");
                for (uv) |c| try decimal(a, &p.text, c);
                try p.text.append(a, '\n');
            },
            else => {
                if (k == 0) try p.text.appendSlice(a, o.middle.get());
                const ends = o.ends.get();
                for (from..to) |f| {
                    const start = if (ends.len == 0) f * 3 else if (f == 0) 0 else ends[f - 1];
                    const end = if (ends.len == 0) f * 3 + 3 else ends[f];
                    try p.text.append(a, 'f');
                    for (start..end) |n| {
                        const at = if (o.mirrored != 0) start + end - 1 - n else n;
                        try p.text.append(a, ' ');
                        try whole(a, &p.text, o.first + o.corners.get()[at]);
                        if (o.uvs.len == 0) continue;
                        try p.text.append(a, '/');
                        try whole(a, &p.text, o.first_uv + at);
                    }
                    try p.text.append(a, '\n');
                }
            },
        }
    }

    fn whole(a: Allocator, out: *List(u8), value: usize) !void {
        var room: [20]u8 = undefined;
        var at = room.len;
        var rest = value;
        while (true) {
            at -= 1;
            room[at] = '0' + @as(u8, @intCast(rest % 10));
            rest /= 10;
            if (rest == 0) break;
        }
        try out.appendSlice(a, room[at..]);
    }

    /// Un espacio y las cifras justas para que al leerlo salga el mismo número.
    fn decimal(a: Allocator, out: *List(u8), value: f32) !void {
        var room: [std.fmt.format_float.bufferSize(.decimal, f32)]u8 = undefined;
        try out.append(a, ' ');
        try out.appendSlice(a, std.fmt.formatFloat(&room, value, .{ .mode = .decimal }) catch unreachable);
    }

    fn all(o: *const Object, a: Allocator) ![]const u8 {
        const most = @max(o.positions.len, o.corners.len);
        const parts = try a.alloc(Part, 3 * std.math.clamp(most / grain, 1, 64));
        for (parts) |*p| p.* = .{};
        defer for (parts) |*p| p.arena.deinit();
        run(parts.len, &Context{ .o = o, .parts = parts }, write);
        var total: usize = 0;
        for (parts) |*p| {
            if (p.full) return error.OutOfMemory;
            total += p.text.items.len;
        }
        const text = try a.alloc(u8, total);
        total = 0;
        for (parts) |*p| {
            @memcpy(text[total..][0..p.text.items.len], p.text.items);
            total += p.text.items.len;
        }
        return text;
    }
};

/// El texto de un objeto: vértices, UV, `middle` y caras.
export fn edilpir_obj_write(o: *const Object, out: *Slice(u8)) ?*Arena {
    const own = picture.arena() orelse return null;
    out.* = .of(o.all(own.allocator()) catch {
        picture.edilpir_files_release(own);
        return null;
    });
    return own;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "los números se leen como en la biblioteca, y lo escrito vuelve igual" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    var room: [80]u8 = undefined;
    for (0..60_000) |i| {
        const value: f32 = @bitCast(r.int(u32));
        if (!std.math.isFinite(value)) continue;
        const text = switch (i % 4) {
            0 => std.fmt.bufPrint(&room, "{d}", .{value}),
            1 => std.fmt.bufPrint(&room, "{e}", .{value}),
            // Justo en mitad de dos, o casi.
            2 => std.fmt.bufPrint(&room, "{d}", .{@as(f64, 1 + @as(f64, @floatFromInt(r.uintLessThan(u32, 1 << 24))) / (1 << 24))}),
            else => std.fmt.bufPrint(&room, "{d}.{d}e{d}", .{ r.int(i32), r.int(u64), r.intRangeAtMost(i32, -30, 20) }),
        } catch unreachable;
        const expected = try std.fmt.parseFloat(f32, text);
        const read = number(text) orelse std.math.inf(f32);
        try testing.expectEqual(@as(u32, @bitCast(@abs(expected))), @as(u32, @bitCast(@abs(read))));
        if (i % 4 == 0) try testing.expectEqual(value, read);
    }
    for ([_][]const u8{ "", "-", ".", "x", "1x", "1e", "1e+", "1.2.3", "nan", "inf", "0x10", "1_0", "1e39", "--1" }) |bad| {
        try testing.expectEqual(null, number(bad));
    }
    for ([_][]const u8{ "+1", "1.", "01", "1e0", "10e-1", "1.00000000000000000000000" }) |one| {
        try testing.expectEqual(1, number(one).?);
    }
    try testing.expectEqual(0.5, number(".5").?);
}

test "el resultado no depende de por dónde se parta el archivo" {
    var arena: Arena = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: List(u8) = .empty;
    const w = text.writer(a);
    try w.writeAll("# C:\\cosas\\\nmtllib uno.mtl\r\nmtllib dos cosas.mtl # nota\n");
    for (0..300) |i| {
        try w.print("v {d} {d} -1.5\n", .{ i, i * i });
        if (i % 2 == 0) try w.print("vt 0.{d} 1\n", .{i});
        if (i % 50 == 40) try w.print("o cosa {d}\n", .{i % 100});
        if (i % 70 == 30) try w.print("usemtl m{d}\ns {d}\n", .{ i % 3, i % 2 });
        if (i % 5 == 4) try w.writeAll("f -1 -2 \\\n -3 1\r\nf -1/-1 -2/-2/9 -3/1\n");
    }
    var first: Read = undefined;
    try Reader.read(a, text.items, "x", 1 << 30, &first);
    try testing.expectEqualStrings("uno.mtl\ndos cosas.mtl\n", first.libraries.get());
    var faces: usize = 0;
    for (first.groups.get()) |g| faces += g.ends.len;
    try testing.expectEqual(120, faces);
    for ([_]usize{ 1, 90, 333, 1000 }) |grain| {
        var out: Read = undefined;
        try Reader.read(a, text.items, "x", grain, &out);
        try testing.expectEqualDeep(first.groups.len, out.groups.len);
        for (first.groups.get(), out.groups.get()) |g, o| {
            try testing.expectEqualStrings(g.name.get(), o.name.get());
            try testing.expectEqualStrings(g.material.get(), o.material.get());
            try testing.expectEqualSlices(P, g.positions.get(), o.positions.get());
            try testing.expectEqualSlices(u32, g.corners.get(), o.corners.get());
            try testing.expectEqualSlices(u32, g.ends.get(), o.ends.get());
            try testing.expectEqualSlices(Uv, g.uvs.get(), o.uvs.get());
            try testing.expectEqual(g.smooth, o.smooth);
        }
    }
    // El error dice la línea, esté en el trozo que esté.
    const good = text.items.len;
    const lines = std.mem.count(u8, text.items, "\n");
    for ([_][]const u8{ "v 1 2 x\n", "f 1 2 999\n", "f -1 -2 -301\n", "f 1 2\n", "f 0 1 2\n", "f a b c\n" }) |bad| {
        text.shrinkRetainingCapacity(good);
        try text.appendSlice(a, bad);
        try text.appendSlice(a, "f 1 2 3\n");
        for ([_]usize{ 1, 333, 1 << 30 }) |grain| {
            var out: Read = undefined;
            try testing.expectError(error.Failed, Reader.read(a, text.items, "x", grain, &out));
            try testing.expectEqual(lines + 1, out.line);
        }
    }
}
