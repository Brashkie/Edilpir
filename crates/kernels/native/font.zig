//! Letra de la interfaz a partir de una fuente TrueType, para los sistemas que no la
//! dibujan ellos: lee los contornos y calcula qué parte de cada píxel cubren.
//!
//! El archivo viene de fuera: cada lectura se comprueba, y uno dañado da un error.

const std = @import("std");
const picture = @import("picture.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ Bad, OutOfMemory };

/// Caracteres 32 a 255, como `Font` en `crates/platform`.
const first = 32;
const count = 256 - first;

/// Una fuente dañada no puede pedir más trabajo que esto.
const most_points = 1 << 14;
const most_parts = 64;
const most_height = 1024;

/// Archivo con números en orden de mayor a menor peso.
const Reader = struct {
    data: []const u8,

    fn at(r: Reader, comptime T: type, place: usize) Error!T {
        const size = @sizeOf(T);
        if (place > r.data.len or r.data.len - place < size) return error.Bad;
        return std.mem.readInt(T, r.data[place..][0..size], .big);
    }

    /// Desde `place` hasta `size` bytes después.
    fn part(r: Reader, place: usize, size: usize) Error!Reader {
        if (place > r.data.len or r.data.len - place < size) return error.Bad;
        return .{ .data = r.data[place..][0..size] };
    }

    fn rest(r: Reader, place: usize) Error!Reader {
        if (place > r.data.len) return error.Bad;
        return .{ .data = r.data[place..] };
    }
};

pub const Face = struct {
    glyf: Reader,
    loca: Reader,
    long_loca: bool,
    hmtx: Reader,
    /// Cuántas letras tienen anchura propia; las siguientes repiten la última.
    metrics: usize,
    glyphs: usize,
    /// Unidades por encima y por debajo de la línea de base.
    above: f32,
    below: f32,
    /// Unidades que mide el tamaño de la letra.
    unit: f32,
    map: Reader,

    pub fn open(data: []const u8) Error!Face {
        const file: Reader = .{ .data = data };
        // En una colección, la primera.
        const start = if (try file.at(u32, 0) == 0x74746366) try file.at(u32, 12) else 0;
        const kind = try file.at(u32, start);
        if (kind != 0x00010000 and kind != 0x74727565) return error.Bad;
        const head = try table(file, start, "head");
        const hhea = try table(file, start, "hhea");
        const maxp = try table(file, start, "maxp");
        var above: f32 = @floatFromInt(try hhea.at(i16, 4));
        var below: f32 = -@as(f32, @floatFromInt(try hhea.at(i16, 6)));
        // La altura de línea que usa Windows, si la dice.
        if (table(file, start, "OS/2")) |os2| {
            const up = os2.at(u16, 74) catch 0;
            const down = os2.at(u16, 76) catch 0;
            if (up > 0) {
                above = @floatFromInt(up);
                below = @floatFromInt(down);
            }
        } else |_| {}
        if (!(above + below > 0)) return error.Bad;
        const metrics = try hhea.at(u16, 34);
        if (metrics == 0) return error.Bad;
        return .{
            .glyf = try table(file, start, "glyf"),
            .loca = try table(file, start, "loca"),
            .long_loca = try head.at(i16, 50) != 0,
            .hmtx = try table(file, start, "hmtx"),
            .metrics = metrics,
            .glyphs = try maxp.at(u16, 4),
            .above = above,
            .below = below,
            .unit = @floatFromInt(@max(try head.at(u16, 18), 16)),
            .map = try letters(try table(file, start, "cmap")),
        };
    }

    fn table(file: Reader, start: usize, name: *const [4]u8) Error!Reader {
        for (0..try file.at(u16, start + 4)) |i| {
            const entry = try file.part(start + 12 + 16 * i, 16);
            if (std.mem.eql(u8, entry.data[0..4], name)) return file.part(try entry.at(u32, 8), try entry.at(u32, 12));
        }
        return error.Bad;
    }

    /// La tabla que lleva de Unicode a letras.
    fn letters(cmap: Reader) Error!Reader {
        for (0..try cmap.at(u16, 2)) |i| {
            const platform = try cmap.at(u16, 4 + 8 * i);
            const encoding = try cmap.at(u16, 6 + 8 * i);
            const unicode = platform == 0 or platform == 3 and (encoding == 1 or encoding == 10);
            if (!unicode) continue;
            const own = try cmap.rest(try cmap.at(u32, 8 + 8 * i));
            switch (try own.at(u16, 0)) {
                4, 12 => return own,
                else => {},
            }
        }
        return error.Bad;
    }

    /// El número de la letra, o 0 si la fuente no la tiene.
    pub fn glyph(f: *const Face, letter: u32) Error!usize {
        const t = f.map;
        if (try t.at(u16, 0) == 12) {
            for (0..try t.at(u32, 12)) |i| {
                const from = try t.at(u32, 16 + 12 * i);
                if (letter < from) return 0;
                if (letter <= try t.at(u32, 20 + 12 * i)) return @as(usize, try t.at(u32, 24 + 12 * i)) + letter - from;
            }
            return 0;
        }
        const twice: usize = try t.at(u16, 6);
        for (0..twice / 2) |i| {
            if (letter > try t.at(u16, 14 + 2 * i)) continue;
            const from = try t.at(u16, 16 + twice + 2 * i);
            if (letter < from) return 0;
            const delta = try t.at(u16, 16 + 2 * twice + 2 * i);
            const place = 16 + 3 * twice + 2 * i;
            const jump: usize = try t.at(u16, place);
            if (jump == 0) return @as(u16, @truncate(letter)) +% delta;
            const own = try t.at(u16, place + jump + 2 * (letter - from));
            return if (own == 0) 0 else own +% delta;
        }
        return 0;
    }

    pub fn advance(f: *const Face, g: usize) Error!f32 {
        return @floatFromInt(try f.hmtx.at(u16, 4 * @min(g, f.metrics - 1)));
    }

    /// Los datos del contorno; vacío en un espacio.
    fn outline(f: *const Face, g: usize) Error!Reader {
        if (g >= f.glyphs) return error.Bad;
        const from: usize, const to: usize = if (f.long_loca)
            .{ try f.loca.at(u32, 4 * g), try f.loca.at(u32, 4 * g + 4) }
        else
            .{ 2 * @as(usize, try f.loca.at(u16, 2 * g)), 2 * @as(usize, try f.loca.at(u16, 2 * g + 2)) };
        if (to < from) return error.Bad;
        return f.glyf.part(from, to - from);
    }
};

/// Dónde acaba un punto de la fuente: x' = a·x + c·y + e, y' = b·x + d·y + f.
const Place = struct {
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    e: f32,
    f: f32,

    fn put(p: Place, x: f32, y: f32) [2]f32 {
        return .{ p.a * x + p.c * y + p.e, p.b * x + p.d * y + p.f };
    }

    /// Primero `inner` y luego `p`.
    fn after(p: Place, inner: Place) Place {
        const x = p.put(inner.e, inner.f);
        return .{
            .a = p.a * inner.a + p.c * inner.b,
            .b = p.b * inner.a + p.d * inner.b,
            .c = p.a * inner.c + p.c * inner.d,
            .d = p.b * inner.c + p.d * inner.d,
            .e = x[0],
            .f = x[1],
        };
    }
};

/// Lienzo en el que cada lado apunta cuánto cambia lo cubierto en cada píxel. Al sumar la
/// fila de izquierda a derecha sale la parte exacta de cada uno.
const Cover = struct {
    width: usize,
    height: usize,
    /// Una columna de más por la derecha, para lo que se sale.
    change: []f32,

    pub fn begin(_: *Cover, _: [2]f32) void {}

    pub fn line(c: *Cover, from: [2]f32, to: [2]f32) void {
        for ([4]f32{ from[0], from[1], to[0], to[1] }) |v| if (!std.math.isFinite(v)) return;
        if (from[1] == to[1]) return;
        // Lo que se sale por un lado se parte justo en él.
        for ([2]f32{ 0, @floatFromInt(c.width) }) |x| {
            if ((from[0] - x) * (to[0] - x) >= 0) continue;
            const cut: [2]f32 = .{ x, from[1] + (to[1] - from[1]) * (x - from[0]) / (to[0] - from[0]) };
            c.line(from, cut);
            return c.line(cut, to);
        }
        const down = from[1] < to[1];
        const top, const bottom = if (down) .{ from, to } else .{ to, from };
        const sign: f32 = if (down) 1 else -1;
        const slope = (bottom[0] - top[0]) / (bottom[1] - top[1]);
        const limit: f32 = @floatFromInt(c.height);
        const wide: f32 = @floatFromInt(c.width);
        const start = @max(top[1], 0);
        const end = @min(bottom[1], limit);
        if (!(start < end)) return;
        var y: usize = @intFromFloat(@min(start, limit - 1));
        while (y < c.height and @as(f32, @floatFromInt(y)) < end) : (y += 1) {
            const row: f32 = @floatFromInt(y);
            const y0 = @max(start, row);
            const y1 = @min(end, row + 1);
            if (!(y1 > y0)) continue;
            const high = (y1 - y0) * sign;
            const xa = std.math.clamp(top[0] + (y0 - top[1]) * slope, 0, wide);
            const xb = std.math.clamp(top[0] + (y1 - top[1]) * slope, 0, wide);
            const left = @min(xa, xb);
            const right = @max(xa, xb);
            const cells = c.change[y * (c.width + 2) ..][0 .. c.width + 2];
            const l: usize = @intFromFloat(left);
            const r: usize = @intFromFloat(right);
            if (l == r) {
                // Todo el tramo en un píxel: cubre lo que queda a su derecha.
                const middle = (left + right) / 2 - @as(f32, @floatFromInt(l));
                cells[l] += high * (1 - middle);
                cells[l + 1] += high * middle;
                continue;
            }
            // Reparte la altura entre los píxeles que cruza.
            const each = high / (right - left);
            var x = l;
            while (x <= r) : (x += 1) {
                const pixel: f32 = @floatFromInt(x);
                const x0 = @max(left, pixel);
                const x1 = @min(right, pixel + 1);
                if (!(x1 > x0)) continue;
                const own = each * (x1 - x0);
                const middle = (x0 + x1) / 2 - pixel;
                cells[x] += own * (1 - middle);
                cells[x + 1] += own * middle;
            }
        }
    }

    /// Curva de segundo grado, en tramos rectos.
    pub fn curve(c: *Cover, a: [2]f32, b: [2]f32, d: [2]f32) void {
        const bend = @abs(a[0] - 2 * b[0] + d[0]) + @abs(a[1] - 2 * b[1] + d[1]);
        // Con n tramos el error es bend / (4 n²): aquí, menos de 1/40 de píxel.
        const n: usize = @intFromFloat(@min(@ceil(@sqrt(@max(bend, 0) * 10)) + 1, 64));
        var last = a;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const s = 1 - t;
            const next: [2]f32 = if (i == n) d else .{
                s * s * a[0] + 2 * s * t * b[0] + t * t * d[0],
                s * s * a[1] + 2 * s * t * b[1] + t * t * d[1],
            };
            c.line(last, next);
            last = next;
        }
    }

    fn finish(c: *const Cover, out: []u8) void {
        for (0..c.height) |y| {
            var sum: f32 = 0;
            for (c.change[y * (c.width + 2) ..][0..c.width], out[y * c.width ..][0..c.width]) |v, *o| {
                sum += v;
                o.* = @intFromFloat(@round(@min(@abs(sum), 1) * 255));
            }
        }
    }
};

const Point = struct { at: [2]f32, on: bool };

/// Recorre letras de una en una y pasa sus líneas y curvas a `Sheet`.
pub fn Pen(comptime Sheet: type) type {
    return struct {
        const Self = @This();
        a: Allocator,
        face: *const Face,
        cover: *Sheet,
        points: std.ArrayListUnmanaged(Point) = .empty,
        /// Piezas que le quedan a la letra.
        left: usize = most_parts,

        pub fn draw(p: *Self, g: usize, place: Place) Error!void {
            if (p.left == 0) return error.Bad;
            p.left -= 1;
            const data = try p.face.outline(g);
            if (data.data.len == 0) return;
            const contours = try data.at(i16, 0);
            if (contours < 0) return p.composite(data, place);
            const n: usize = @intCast(contours);
            if (n == 0) return;
            const total = @as(usize, try data.at(u16, 8 + 2 * n)) + 1;
            if (total > most_points) return error.Bad;
            try p.points.resize(p.a, total);
            const points = p.points.items;
            // Primero los avisos, que se repiten; luego todas las X y todas las Y.
            const flags = try p.a.alloc(u8, total);
            defer p.a.free(flags);
            var at = 12 + 2 * n + try data.at(u16, 10 + 2 * n);
            var i: usize = 0;
            while (i < total) {
                const flag = try data.at(u8, at);
                at += 1;
                var times: usize = 1;
                if (flag & 8 != 0) {
                    times += try data.at(u8, at);
                    at += 1;
                }
                if (times > total - i) return error.Bad;
                @memset(flags[i..][0..times], flag);
                i += times;
            }
            for ([2]u8{ 2, 4 }, [2]u8{ 16, 32 }, 0..) |short, same, axis| {
                var value: i32 = 0;
                for (points, flags) |*o, flag| {
                    if (flag & short != 0) {
                        const step: i32 = try data.at(u8, at);
                        at += 1;
                        value += if (flag & same != 0) step else -step;
                    } else if (flag & same == 0) {
                        value += try data.at(i16, at);
                        at += 2;
                    }
                    o.at[axis] = @floatFromInt(value);
                }
            }
            for (points, flags) |*o, flag| {
                o.at = place.put(o.at[0], o.at[1]);
                o.on = flag & 1 != 0;
            }
            var start: usize = 0;
            for (0..n) |k| {
                const end = @as(usize, try data.at(u16, 10 + 2 * k)) + 1;
                if (end < start or end > total) return error.Bad;
                p.contour(points[start..end]);
                start = end;
            }
        }

        /// Entre dos puntos de control seguidos hay uno del contorno, justo en medio.
        fn contour(p: *Self, points: []const Point) void {
            if (points.len < 2) return;
            const last = points[points.len - 1];
            const begin = if (points[0].on) points[0].at else if (last.on) last.at else middle(points[0].at, last.at);
            p.cover.begin(begin);
            var from = begin;
            var control: ?[2]f32 = null;
            for (points) |q| {
                if (q.on) {
                    if (control) |c| p.cover.curve(from, c, q.at) else p.cover.line(from, q.at);
                    from = q.at;
                    control = null;
                } else {
                    if (control) |c| {
                        const to = middle(c, q.at);
                        p.cover.curve(from, c, to);
                        from = to;
                    }
                    control = q.at;
                }
            }
            if (control) |c| p.cover.curve(from, c, begin) else p.cover.line(from, begin);
        }

        fn middle(a: [2]f32, b: [2]f32) [2]f32 {
            return .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
        }

        /// Letra hecha de otras, como las que llevan acento.
        fn composite(p: *Self, data: Reader, place: Place) Error!void {
            var at: usize = 10;
            while (true) {
                const flags = try data.at(u16, at);
                const g = try data.at(u16, at + 2);
                at += 4;
                var own: Place = .{ .a = 1, .b = 0, .c = 0, .d = 1, .e = 0, .f = 0 };
                const words = flags & 1 != 0;
                // Si no son una distancia, son dos puntos que casar: ya nadie lo usa.
                if (flags & 2 != 0) {
                    own.e = @floatFromInt(if (words) try data.at(i16, at) else @as(i16, try data.at(i8, at)));
                    own.f = @floatFromInt(if (words) try data.at(i16, at + 2) else @as(i16, try data.at(i8, at + 1)));
                }
                at += if (words) 4 else 2;
                if (flags & 0x8 != 0) {
                    own.a = try fraction(data, at);
                    own.d = own.a;
                    at += 2;
                } else if (flags & 0x40 != 0) {
                    own.a = try fraction(data, at);
                    own.d = try fraction(data, at + 2);
                    at += 4;
                } else if (flags & 0x80 != 0) {
                    own.a = try fraction(data, at);
                    own.b = try fraction(data, at + 2);
                    own.c = try fraction(data, at + 4);
                    own.d = try fraction(data, at + 6);
                    at += 8;
                }
                try p.draw(g, place.after(own));
                if (flags & 0x20 == 0) return;
            }
        }

        fn fraction(data: Reader, at: usize) Error!f32 {
            return @as(f32, @floatFromInt(try data.at(i16, at))) / 16384;
        }
    };
}

const bolder: [256]u8 = table: {
    @setEvalBranchQuota(100_000);
    var t: [256]u8 = undefined;
    for (&t, 0..) |*o, i| {
        const v = @as(f64, @floatFromInt(i)) / 255;
        o.* = @intFromFloat(@round(@sqrt(v * (0.6 + 0.4 * v)) * 0.6 * 255 + v * 0.4 * 255));
    }
    break :table t;
};

/// Una línea de texto, a una altura: lo opaco que es cada píxel. Lo que no es UTF-8 y las
/// letras que faltan se saltan.
pub fn line(a: Allocator, data: []const u8, height: usize, text: []const u8) Error!struct { width: usize, pixels: []u8 } {
    if (height == 0 or height > 4096) return error.Bad;
    const face = try Face.open(data);
    const scale = @as(f32, @floatFromInt(height)) / (face.above + face.below);
    const limit: f32 = @floatFromInt(height * 256);
    var letters: std.ArrayListUnmanaged(struct { glyph: usize, at: f32 }) = .empty;
    var end: f32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        defer i += len;
        if (i + len > text.len) break;
        const code = std.unicode.utf8Decode(text[i..][0..len]) catch continue;
        const g = face.glyph(code) catch 0;
        if (g == 0) continue;
        try letters.append(a, .{ .glyph = g, .at = end });
        end += std.math.clamp(try face.advance(g) * scale, 0, @as(f32, @floatFromInt(height)) * 4);
        if (end > limit) break;
    }
    // Las cursivas se salen un poco de su sitio.
    const margin = @max(height / 8, 1);
    const width = @as(usize, @intFromFloat(@ceil(end))) + margin * 2;
    if (width * height > picture.max_pixels) return error.Bad;
    const pixels = try a.alloc(u8, width * height);
    var cover: Cover = .{ .width = width, .height = height, .change = try a.alloc(f32, (width + 2) * height) };
    @memset(cover.change, 0);
    for (letters.items) |l| {
        var pen: Pen(Cover) = .{ .a = a, .face = &face, .cover = &cover };
        const place: Place = .{ .a = scale, .b = 0, .c = 0, .d = -scale, .e = l.at + @as(f32, @floatFromInt(margin)), .f = @round(face.above * scale) };
        pen.draw(l.glyph, place) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }
    cover.finish(pixels);
    return .{ .width = width, .pixels = pixels };
}

const Drawn = extern struct {
    widths: [count]u32,
    /// Los `width * height` píxeles de cada letra, seguidos.
    coverage: [*]const u8,
    size: usize,
};

fn draw(a: Allocator, data: []const u8, height: usize, out: *Drawn) Error!void {
    if (height == 0 or height > most_height) return error.Bad;
    const face = try Face.open(data);
    // Sin letras no sirve, y una de símbolos tampoco.
    const x_glyph = try face.glyph('x');
    if (x_glyph == 0 or try face.glyph('A') == 0) return error.Bad;
    const tall: f32 = @floatFromInt(height);
    const scale = tall / (face.above + face.below);
    // La altura de la «x» se ajusta a píxeles enteros: a este tamaño, es lo que más se
    // nota. La línea de base, también.
    const x_box = try face.outline(x_glyph);
    const x_height = @as(f32, @floatFromInt(try x_box.at(i16, 8))) * scale;
    const stretch = if (x_height >= 1) @round(x_height) / x_height else 1;
    const base = @round(face.above * scale);

    var all: std.ArrayListUnmanaged(u8) = .empty;
    for (&out.widths, first..) |*w, letter| {
        // Las que faltan y los caracteres de control quedan en blanco.
        const known = letter < 127 or letter >= 160;
        const g = if (known) face.glyph(@intCast(letter)) catch 0 else 0;
        const wide = @min(try face.advance(g) * scale, tall * 4);
        const width: usize = @intFromFloat(@round(wide));
        w.* = @intCast(width);
        const pixels = try all.addManyAsSlice(a, width * height);
        @memset(pixels, 0);
        if (g == 0 or width == 0) continue;
        var cover: Cover = .{ .width = width, .height = height, .change = try a.alloc(f32, (width + 2) * height) };
        defer a.free(cover.change);
        @memset(cover.change, 0);
        var pen: Pen(Cover) = .{ .a = a, .face = &face, .cover = &cover };
        defer pen.points.deinit(a);
        const place: Place = .{
            .a = scale,
            .b = 0,
            .c = 0,
            .d = -scale * stretch,
            .e = (@as(f32, @floatFromInt(width)) - wide) / 2,
            .f = base,
        };
        // Una letra dañada se queda como esté: las demás pueden valer.
        pen.draw(g, place) catch |e| if (e == error.OutOfMemory) return e;
        cover.finish(pixels);
        // Clara sobre oscuro, una letra tan fina se ve más delgada de lo que es.
        for (pixels) |*p| p.* = bolder[p.*];
    }
    out.coverage = all.items.ptr;
    out.size = all.items.len;
}

/// Dibuja las letras a la altura de línea indicada. Nulo si la fuente no sirve.
export fn edilpir_font_draw(data: [*]const u8, size: usize, height: usize, out: *Drawn) ?*std.heap.ArenaAllocator {
    const own = picture.arena() orelse return null;
    draw(own.allocator(), data[0..size], height, out) catch {
        picture.edilpir_files_release(own);
        return null;
    };
    return own;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "lo cubierto es el área exacta" {
    var change: [12 * 10]f32 = @splat(0);
    var cover: Cover = .{ .width = 10, .height = 10, .change = &change };
    // Un triángulo que además se sale por la izquierda: dentro queda un trapecio.
    const corners = [3][2]f32{ .{ -2, 1.25 }, .{ 7.5, 3.5 }, .{ 1.5, 8.75 } };
    for (0..3) |i| cover.line(corners[i], corners[(i + 1) % 3]);
    var out: [100]u8 = undefined;
    cover.finish(&out);
    var sum: f64 = 0;
    for (out) |v| sum += @as(f64, @floatFromInt(v)) / 255;
    // Área del triángulo menos la de fuera, por la fórmula de los cordones.
    const total = 0.5 * @abs((7.5 + 2.0) * (8.75 - 1.25) - (1.5 + 2.0) * (3.5 - 1.25));
    const y1 = 1.25 + 2.0 * (3.5 - 1.25) / 9.5;
    const y2 = 1.25 + 2.0 * (8.75 - 1.25) / 3.5;
    try testing.expectApproxEqAbs(total - 0.5 * 2.0 * (y2 - y1), sum, 0.05);
}

test "una curva es la suma de sus tramos y no se sale" {
    var change: [22 * 20]f32 = @splat(0);
    var cover: Cover = .{ .width = 20, .height = 20, .change = &change };
    // Un círculo con ocho curvas, a menos del 1 % de su área.
    const r = 8.0;
    for (0..8) |i| {
        const at = struct {
            fn at(k: usize, radius: f32) [2]f32 {
                const t = @as(f32, @floatFromInt(k)) * std.math.pi / 8.0;
                return .{ 10 + radius * @cos(t), 10 + radius * @sin(t) };
            }
        }.at;
        cover.curve(at(2 * i, r), at(2 * i + 1, r / @cos(std.math.pi / 8.0)), at(2 * i + 2, r));
    }
    var out: [400]u8 = undefined;
    cover.finish(&out);
    var sum: f64 = 0;
    for (out) |v| sum += @as(f64, @floatFromInt(v)) / 255;
    try testing.expectApproxEqRel(std.math.pi * r * r, sum, 0.01);
}

test "un archivo dañado da error y no se lee fuera" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var data: [400]u8 = undefined;
    var out: Drawn = undefined;
    for (0..20_000) |_| {
        r.bytes(&data);
        // Con el principio bueno llega más lejos.
        @memcpy(data[0..6], &[_]u8{ 0, 1, 0, 0, 0, 8 });
        for ([_]*const [4]u8{ "head", "hhea", "maxp", "glyf", "loca", "hmtx", "cmap", "OS/2" }, 0..) |name, i| {
            const entry = data[12 + 16 * i ..][0..16];
            @memcpy(entry[0..4], name);
            std.mem.writeInt(u32, entry[8..12], r.uintLessThan(u32, 300), .big);
            std.mem.writeInt(u32, entry[12..16], r.uintLessThan(u32, 200), .big);
        }
        if (draw(arena.allocator(), &data, 17, &out)) |_| {} else |_| {}
        _ = arena.reset(.retain_capacity);
    }
}
