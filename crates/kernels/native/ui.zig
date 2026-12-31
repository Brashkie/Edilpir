//! Interfaz de modo inmediato: cada fotograma describe los controles y recibe en el
//! acto si se han usado. No hay árbol de controles que sincronizar.
//!
//! No reserva memoria. Las estructuras coinciden con las de `crates/ui`.

const std = @import("std");
const F2 = [2]f32;

const icons = @import("icons.zig");
pub const Icon = icons.Icon;

/// Los colores de la interfaz. Los cambia `edilpir_ui_theme`.
pub var text_color: u32 = themes[0].text;
pub var dim: u32 = themes[0].dim;
pub var accent: u32 = accents[0];
/// El mismo, apagado: lo que llena un deslizador, o lo elegido que no es lo último.
pub var tinted: u32 = themes[0].tinted(accents[0]);
/// Entre los paneles.
pub var window: u32 = themes[0].window;
pub var panel: u32 = themes[0].panel;
/// Detrás de lo que hay en las listas.
pub var back: u32 = themes[0].back;
/// Las filas alternas de una lista.
pub var stripe: u32 = themes[0].stripe;
pub var popup: u32 = themes[0].popup;
pub var outline: u32 = themes[0].outline;
pub var header: u32 = themes[0].header;
pub var control: u32 = themes[0].control;
pub var hovered: u32 = themes[0].hovered;
/// El borde de los controles y de los paneles.
pub var rim: u32 = themes[0].rim;
/// Encima del color que destaca.
pub const on_accent: u32 = 0xFFFFFF;

const Theme = struct {
    text: u32,
    dim: u32,
    window: u32,
    panel: u32,
    back: u32,
    stripe: u32,
    popup: u32,
    outline: u32,
    header: u32,
    control: u32,
    hovered: u32,
    rim: u32,

    fn tinted(t: Theme, color: u32) u32 {
        return blend(t.control, color, 150);
    }
};

/// Noche, grafito, medianoche y claro.
pub const themes = [_]Theme{
    .{ .text = 0xE2E4E9, .dim = 0x979DAA, .window = 0x131418, .panel = 0x24262C, .back = 0x1A1C20, .stripe = 0x1F2126, .popup = 0x202329, .outline = 0x0A0B0D, .header = 0x2E3139, .control = 0x363A44, .hovered = 0x474C59, .rim = 0x40444F },
    .{ .text = 0xE6E6E6, .dim = 0xA2A2A2, .window = 0x171717, .panel = 0x2D2D2D, .back = 0x212121, .stripe = 0x272727, .popup = 0x262626, .outline = 0x0D0D0D, .header = 0x393939, .control = 0x454545, .hovered = 0x575757, .rim = 0x505050 },
    .{ .text = 0xDFE7F3, .dim = 0x8896B0, .window = 0x090C13, .panel = 0x151B27, .back = 0x0E131C, .stripe = 0x121824, .popup = 0x131925, .outline = 0x04060A, .header = 0x1F2738, .control = 0x273145, .hovered = 0x37445D, .rim = 0x313D54 },
    .{ .text = 0x23262C, .dim = 0x606672, .window = 0xBCC0C7, .panel = 0xE8EAED, .back = 0xF7F8FA, .stripe = 0xEFF1F4, .popup = 0xF4F5F7, .outline = 0x9DA2AB, .header = 0xD9DCE1, .control = 0xD0D4DB, .hovered = 0xBEC4CE, .rim = 0xB2B7C1 },
};
pub const theme_names = [themes.len][]const u8{ "Noche", "Grafito", "Medianoche", "Claro" };
/// Los que se pueden elegir para destacar.
pub const accents = [_]u32{ 0x3D7BD9, 0x7C5CE6, 0x16938A, 0xD9782A, 0xD14A7C, 0x4F9A3C, 0x6B7686 };

/// Cambia los colores. Se llama desde el hilo que dibuja.
pub export fn edilpir_ui_theme(which: u32, tint: u32) void {
    const t = themes[@min(which, themes.len - 1)];
    accent = accents[@min(tint, accents.len - 1)];
    tinted = t.tinted(accent);
    text_color = t.text;
    inline for (.{ "dim", "window", "panel", "back", "stripe", "popup", "outline", "header", "control", "hovered", "rim" }) |name| @field(@This(), name) = @field(t, name);
}

/// De X, Y y Z.
pub const axis_colors = [3]u32{ 0xEB4655, 0x7CC850, 0x5C90F5 };

pub const Rect = extern struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(r: Rect, p: [2]i32) bool {
        return p[0] >= r.x and p[1] >= r.y and p[0] -| r.x < r.w and p[1] -| r.y < r.h;
    }

    /// Lo que tienen en común.
    pub fn cut(r: Rect, o: Rect) Rect {
        const x = @max(r.x, o.x);
        const y = @max(r.y, o.y);
        return .{ .x = x, .y = y, .w = @max(@min(r.x +| r.w, o.x +| o.w) -| x, 0), .h = @max(@min(r.y +| r.h, o.y +| o.h) -| y, 0) };
    }

    /// Con un margen por dentro.
    pub fn inset(r: Rect, by: i32) Rect {
        return .{ .x = r.x + by, .y = r.y + by, .w = @max(r.w - by * 2, 0), .h = @max(r.h - by * 2, 0) };
    }
};

// -------------------------------------------------------------------- dibujo

/// Superficie de dibujo `0x00RRGGBB`. Todo se recorta a `clip`, que siempre está dentro.
pub const Canvas = extern struct {
    pixels: [*]u32,
    width: usize,
    height: usize,
    clip: Rect,

    pub fn fill(c: Canvas, r: Rect, color: u32) void {
        const in = r.cut(c.clip);
        if (in.w == 0) return;
        const x: usize = @intCast(in.x);
        const y: usize = @intCast(in.y);
        for (y..y + @as(usize, @intCast(in.h))) |row| @memset(c.pixels[row * c.width + x ..][0..@intCast(in.w)], color);
    }

    /// Oscurece o tiñe lo que ya hay.
    pub fn shade(c: Canvas, r: Rect, color: u32, alpha: u32) void {
        const in = r.cut(c.clip);
        var y = in.y;
        while (y < in.y + in.h) : (y += 1) {
            var x = in.x;
            while (x < in.x + in.w) : (x += 1) c.mix(x, y, color, alpha);
        }
    }

    /// Rectángulo con las esquinas redondeadas.
    pub fn round(c: Canvas, r: Rect, radius: i32, color: u32) void {
        const k = @min(radius, @divTrunc(@min(r.w, r.h), 2));
        if (k <= 0) return c.fill(r, color);
        c.fill(.{ .x = r.x, .y = r.y + k, .w = r.w, .h = r.h - k * 2 }, color);
        c.fill(.{ .x = r.x + k, .y = r.y, .w = r.w - k * 2, .h = k }, color);
        c.fill(.{ .x = r.x + k, .y = r.y + r.h - k, .w = r.w - k * 2, .h = k }, color);
        const size: f32 = @floatFromInt(k);
        var dy: i32 = 0;
        while (dy < k) : (dy += 1) {
            var dx: i32 = 0;
            while (dx < k) : (dx += 1) {
                const away = std.math.hypot(size - @as(f32, @floatFromInt(dx)) - 0.5, size - @as(f32, @floatFromInt(dy)) - 0.5);
                const alpha = cover(size - away + 0.5);
                if (alpha == 0) continue;
                for ([2]i32{ r.x + dx, r.x + r.w - 1 - dx }) |x| for ([2]i32{ r.y + dy, r.y + r.h - 1 - dy }) |y| c.mix(x, y, color, alpha);
            }
        }
    }

    /// Lo mismo, con un borde de un píxel.
    pub fn card(c: Canvas, r: Rect, radius: i32, color: u32, border: u32) void {
        c.round(r, radius, border);
        c.round(r.inset(1), radius - 1, color);
    }

    /// Como `round`, dejando ver lo de debajo.
    pub fn veil(c: Canvas, r: Rect, radius: i32, color: u32, alpha: u32) void {
        const in = r.cut(c.clip);
        const k: f32 = @floatFromInt(@min(radius, @divTrunc(@min(r.w, r.h), 2)));
        var y = in.y;
        while (y < in.y + in.h) : (y += 1) {
            const dy = k - @as(f32, @floatFromInt(@min(y - r.y, r.y + r.h - 1 - y))) - 0.5;
            var x = in.x;
            while (x < in.x + in.w) : (x += 1) {
                const dx = k - @as(f32, @floatFromInt(@min(x - r.x, r.x + r.w - 1 - x))) - 0.5;
                const part = if (dx > 0 and dy > 0) cover(k - std.math.hypot(dx, dy) + 0.5) else 255;
                c.mix(x, y, color, part * alpha / 255);
            }
        }
    }

    /// Pinta lo que queda fuera de las esquinas redondeadas de un rectángulo.
    pub fn mask(c: Canvas, r: Rect, radius: i32, color: u32) void {
        const k = @min(radius, @divTrunc(@min(r.w, r.h), 2));
        if (k <= 0) return;
        const size: f32 = @floatFromInt(k);
        var dy: i32 = 0;
        while (dy < k) : (dy += 1) {
            var dx: i32 = 0;
            while (dx < k) : (dx += 1) {
                const away = std.math.hypot(size - @as(f32, @floatFromInt(dx)) - 0.5, size - @as(f32, @floatFromInt(dy)) - 0.5);
                const alpha = 255 - cover(size - away + 0.5);
                if (alpha == 0) continue;
                for ([2]i32{ r.x + dx, r.x + r.w - 1 - dx }) |x| for ([2]i32{ r.y + dy, r.y + r.h - 1 - dy }) |y| c.mix(x, y, color, alpha);
            }
        }
    }

    /// Una sombra que se va perdiendo alrededor de lo que se dibujará encima.
    pub fn shadow(c: Canvas, r: Rect, size: i32) void {
        const wide: f32 = @floatFromInt(size);
        const all = (Rect{ .x = r.x, .y = r.y + @divTrunc(size, 3), .w = r.w, .h = r.h }).inset(-size).cut(c.clip);
        var y = all.y;
        while (y < all.y + all.h) : (y += 1) {
            const dy: f32 = @floatFromInt(@max(@max(r.y + @divTrunc(size, 3) - y, y - (r.y + r.h + @divTrunc(size, 3) - 1)), 0));
            var x = all.x;
            while (x < all.x + all.w) : (x += 1) {
                // Lo que se va a tapar no hace falta.
                if (y >= r.y + 2 and y < r.y + r.h - 2 and x == r.x + 2 and r.w > 4) {
                    x = r.x + r.w - 3;
                    continue;
                }
                const dx: f32 = @floatFromInt(@max(@max(r.x - x, x - (r.x + r.w - 1)), 0));
                const near = 1 - std.math.hypot(dx, dy) / wide;
                if (near > 0) c.mix(x, y, 0, @intFromFloat(near * near * 110));
            }
        }
    }

    /// Línea con grosor y bordes suaves.
    pub fn stroke(c: Canvas, a: F2, b: F2, width: f32, color: u32) void {
        c.wash(a, b, width, color, 255);
    }

    /// Lo mismo, dejando ver lo de debajo.
    pub fn wash(c: Canvas, a: F2, b: F2, width: f32, color: u32, opacity: u32) void {
        for (a ++ b) |v| if (!(@abs(v) < 1e6)) return;
        const half = width * 0.5;
        const edge = c.clip;
        const long: usize = if (@abs(b[0] - a[0]) >= @abs(b[1] - a[1])) 0 else 1;
        const other = 1 - long;
        const low = [2]i32{ edge.x, edge.y };
        const high = [2]i32{ edge.x + edge.w, edge.y + edge.h };
        const way = b[long] - a[long];
        const slope = if (way == 0) 0 else (b[other] - a[other]) / way;
        const reach = half * @sqrt(1 + slope * slope) + 1;
        var i = @max(@as(i32, @intFromFloat(@floor(@min(a[long], b[long]) - half - 1))), low[long]);
        const last = @min(@as(i32, @intFromFloat(@ceil(@max(a[long], b[long]) + half + 1))), high[long]);
        while (i < last) : (i += 1) {
            const at = @as(f32, @floatFromInt(i)) + 0.5;
            const middle = a[other] + (std.math.clamp(at, @min(a[long], b[long]), @max(a[long], b[long])) - a[long]) * slope;
            var j = @max(@as(i32, @intFromFloat(@floor(middle - reach))), low[other]);
            const end = @min(@as(i32, @intFromFloat(@ceil(middle + reach))), high[other]);
            while (j < end) : (j += 1) {
                const across = @as(f32, @floatFromInt(j)) + 0.5;
                const p: F2 = if (long == 0) .{ at, across } else .{ across, at };
                const alpha = cover(half + 0.5 - segment(p, a, b)) * opacity / 255;
                if (alpha > 0) c.mix(@intFromFloat(@floor(p[0])), @intFromFloat(@floor(p[1])), color, alpha);
            }
        }
    }

    pub fn disc(c: Canvas, at: F2, radius: f32, color: u32) void {
        c.stroke(at, at, radius * 2, color);
    }

    pub fn icon(c: Canvas, which: Icon, r: Rect, color: u32) void {
        icons.draw(c, which, r, color);
    }

    pub fn mix(c: Canvas, x: i32, y: i32, color: u32, alpha: u32) void {
        if (!c.clip.contains(.{ x, y })) return;
        const p = &c.pixels[@as(usize, @intCast(y)) * c.width + @as(usize, @intCast(x))];
        p.* = blend(p.*, color, alpha);
    }

    /// Escribe hasta `limit` (coordenada X) y devuelve dónde ha terminado.
    pub fn write(c: Canvas, font: *const Font, x: i32, y: i32, limit: i32, words: []const u8, color: u32) i32 {
        var pen = x;
        var it: Letters = .{ .bytes = words };
        while (it.next()) |letter| {
            const g = font.glyph(letter) orelse continue;
            const width: i32 = @intCast(g.width);
            if (pen +| width > limit) break;
            const coverage = font.coverage[g.start..][0 .. g.width * font.height];
            for (0..font.height) |dy| for (coverage[dy * g.width ..][0..g.width], 0..) |alpha, dx| {
                if (alpha > 0) c.mix(pen + @as(i32, @intCast(dx)), y +| @as(i32, @intCast(dy)), color, alpha);
            };
            pen += width;
        }
        return pen;
    }

    /// Solo la parte que queda dentro de `r`.
    pub fn line(c: Canvas, r: Rect, from: F2, to: F2, color: u32) void {
        for (from ++ to) |v| if (!std.math.isFinite(v)) return;
        // Recorte de Liang-Barsky, en f64 porque los extremos pueden estar muy lejos.
        const a = [2]f64{ from[0], from[1] };
        const d = [2]f64{ to[0] - a[0], to[1] - a[1] };
        const low = [2]f64{ @floatFromInt(r.x), @floatFromInt(r.y) };
        const high = [2]f64{ low[0] + @as(f64, @floatFromInt(r.w)) - 1, low[1] + @as(f64, @floatFromInt(r.h)) - 1 };
        var t0: f64 = 0;
        var t1: f64 = 1;
        for (0..2) |k| for ([2][2]f64{ .{ -d[k], a[k] - low[k] }, .{ d[k], high[k] - a[k] } }) |side| {
            const p, const q = side;
            if (p == 0) {
                if (q < 0) return;
            } else if (p < 0) t0 = @max(t0, q / p) else t1 = @min(t1, q / p);
        };
        if (t0 > t1) return;
        const steps = @max(@ceil((t1 - t0) * @max(@abs(d[0]), @abs(d[1]))), 1);
        for (0..@as(usize, @intFromFloat(steps)) + 1) |i| {
            const t = t0 + (t1 - t0) * @as(f64, @floatFromInt(i)) / steps;
            c.mix(@intFromFloat(@round(a[0] + d[0] * t)), @intFromFloat(@round(a[1] + d[1] * t)), color, 220);
        }
    }
};

/// De la parte cubierta de un píxel a su opacidad.
pub fn cover(part: f32) u32 {
    return @intFromFloat(std.math.clamp(part, 0, 1) * 255);
}

/// Distancia de un punto a un segmento.
pub fn segment(p: F2, a: F2, b: F2) f32 {
    const d = F2{ b[0] - a[0], b[1] - a[1] };
    const square = d[0] * d[0] + d[1] * d[1];
    const t = if (square == 0) 0 else std.math.clamp(((p[0] - a[0]) * d[0] + (p[1] - a[1]) * d[1]) / square, 0, 1);
    return std.math.hypot(p[0] - a[0] - d[0] * t, p[1] - a[1] - d[1] * t);
}

fn blend(under: u32, over: u32, alpha: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const u = under >> shift & 255;
        const o = over >> shift & 255;
        out |= ((u * (255 - alpha) + o * alpha + 127) / 255) << shift;
    }
    return out;
}

/// Dónde empieza su dibujo en `Font.coverage` y su ancho.
const Glyph = extern struct { start: u32, width: u32 };

/// Letras desde el espacio, con `width * height` opacidades cada una.
pub const Font = extern struct {
    glyphs: [*]const Glyph,
    count: usize,
    coverage: [*]const u8,
    height: usize,

    /// Las que faltan se ven como un interrogante.
    fn glyph(f: *const Font, letter: u21) ?Glyph {
        if (letter >= 32 and letter - 32 < f.count) return f.glyphs[letter - 32];
        return if (f.count > '?' - 32) f.glyphs['?' - 32] else null;
    }

    pub fn width(f: *const Font, words: []const u8) i32 {
        var sum: i32 = 0;
        var it: Letters = .{ .bytes = words };
        while (it.next()) |letter| if (f.glyph(letter)) |g| {
            sum += @intCast(g.width);
        };
        return sum;
    }
};

/// Recorre un texto UTF-8. Un byte que no lo sea cuenta como una letra.
const Letters = struct {
    bytes: []const u8,

    fn next(l: *Letters) ?u21 {
        if (l.bytes.len == 0) return null;
        const size = std.unicode.utf8ByteSequenceLength(l.bytes[0]) catch 0;
        if (size > 0 and size <= l.bytes.len) if (std.unicode.utf8Decode(l.bytes[0..size])) |letter| {
            l.bytes = l.bytes[size..];
            return letter;
        } else |_| {};
        l.bytes = l.bytes[1..];
        return std.unicode.replacement_character;
    }
};

export fn edilpir_ui_window() u32 {
    return window;
}

export fn edilpir_ui_accent() u32 {
    return accent;
}

/// Redondea las esquinas de un panel ya dibujado.
export fn edilpir_ui_mask(c: *const Canvas, r: *const Rect, radius: i32) void {
    c.mask(r.*, radius, window);
}

export fn edilpir_ui_fill(c: *const Canvas, r: *const Rect, color: u32) void {
    c.fill(r.*, color);
}

export fn edilpir_ui_text(c: *const Canvas, font: *const Font, x: i32, y: i32, limit: i32, words: [*]const u8, len: usize, color: u32) i32 {
    return c.write(font, x, y, limit, words[0..len], color);
}

export fn edilpir_ui_width(font: *const Font, words: [*]const u8, len: usize) i32 {
    return font.width(words[0..len]);
}

pub export fn edilpir_ui_line(c: *const Canvas, r: *const Rect, a: *const F2, b: *const F2, color: u32) void {
    // Nunca fuera de la superficie, aunque `r` se salga.
    const inside = r.cut(c.clip);
    if (inside.w > 0 and inside.h > 0) c.line(inside, a.*, b.*, color);
}

// ------------------------------------------------------------------- entrada

/// Píxeles que hay que arrastrar para que no cuente como un clic.
const click = 3.0;

/// Ámbito y posición dentro de él, para que un control conserve su identidad
/// aunque aparezcan o desaparezcan otros.
const Id = extern struct {
    scope: u64 = 0,
    index: u32 = 0,

    fn is(a: Id, b: Id) bool {
        return a.scope == b.scope and a.index == b.index;
    }
};

/// Número que se está escribiendo.
const Digits = extern struct {
    text: [11]u8 = @splat(0),
    len: u8 = 0,

    /// Cifras que se pueden escribir. Evita valores que desborden los cálculos.
    const most = 8;

    fn slice(d: *const Digits) []const u8 {
        return d.text[0..d.len];
    }

    fn put(d: *Digits, letter: u8) void {
        d.text[d.len] = letter;
        d.len += 1;
    }

    /// Falso si la tecla no sirve para escribir un número.
    fn key(d: *Digits, k: u32) bool {
        const negative = d.len > 0 and d.text[0] == '-';
        switch (k) {
            '-' => if (negative) {
                std.mem.copyForwards(u8, d.text[0..10], d.text[1..11]);
                d.len -= 1;
            } else {
                std.mem.copyBackwards(u8, d.text[1..11], d.text[0..10]);
                d.text[0] = '-';
                d.len += 1;
            },
            '.' => if (std.mem.indexOfScalar(u8, d.slice(), '.') == null and d.len < most) d.put('.'),
            '0'...'9' => if (d.len < most) d.put(@intCast(k)),
            backspace => d.len -|= 1,
            else => return false,
        }
        return true;
    }
};

/// Teclas que no son una letra.
pub const backspace = 1 << 24;
pub const enter = backspace + 1;
pub const tab = backspace + 2;
pub const escape = backspace + 3;
/// Suprimir y cualquier otra.
pub const delete = backspace + 4;
pub const up = backspace + 5;
pub const down = backspace + 6;

/// Texto que se escribe: un nombre, o lo que se busca.
pub const Words = extern struct {
    text: [64]u8 = @splat(0),
    len: u32 = 0,

    pub fn slice(w: *const Words) []const u8 {
        return w.text[0..w.len];
    }

    /// Añade una letra, si cabe y se puede ver.
    fn add(w: *Words, letter: u32) void {
        if (letter < 32 or letter >= 127 and letter < 160) return;
        const code = std.math.cast(u21, letter) orelse return;
        var room: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &room) catch return;
        if (w.len + n > w.text.len) return;
        @memcpy(w.text[w.len..][0..n], room[0..n]);
        w.len += n;
    }

    /// Quita la última letra.
    fn erase(w: *Words) void {
        while (w.len > 0) {
            w.len -= 1;
            if (w.text[w.len] & 0xC0 != 0x80) return;
        }
    }
};

export fn edilpir_words_add(w: *Words, letter: u32) void {
    w.add(letter);
}

pub fn eraseWords(w: *Words) void {
    w.erase();
}

const Typing = extern struct {
    id: Id = .{},
    text: Digits = .{},
    on: bool = false,
    /// Aplicar en el próximo fotograma y, si `advance`, pasar al campo siguiente.
    commit: bool = false,
    advance: bool = false,
    /// El campo sigue en pantalla.
    alive: bool = false,
};

/// Estado del ratón, del teclado y del control que se está usando.
pub const Input = extern struct {
    mouse: [2]i32,
    /// Lo que se ha arrastrado desde el fotograma anterior.
    drag: F2,
    pressed: bool,
    released: bool,
    /// Con Mayús, los valores cambian más despacio.
    fine: bool,
    /// Lo pulsado es la segunda vez seguida.
    twice: bool,
    /// Hay un control en uso.
    busy: bool,
    moved: bool,
    active: Id,
    /// Arrastre todavía demasiado corto para distinguirlo de un clic.
    pending: f32,
    typing: Typing,

    fn using(i: *const Input, id: Id) bool {
        return i.busy and i.active.is(id);
    }
};

export fn edilpir_ui_digit(d: *Digits, key: u32) bool {
    return d.key(key);
}

/// Tecla para el campo en el que se escribe.
export fn edilpir_ui_key(i: *Input, key: u32) void {
    const t = &i.typing;
    if (!t.on) return;
    switch (key) {
        escape => t.on = false,
        enter, tab => {
            t.commit = true;
            t.advance = key == tab;
        },
        else => _ = t.text.key(key),
    }
}

/// Llamar tras cada fotograma.
export fn edilpir_ui_end(i: *Input) void {
    if (i.released) i.busy = false;
    i.typing.on = i.typing.on and i.typing.alive;
    i.typing.alive = false;
    i.pressed = false;
    i.released = false;
    i.twice = false;
    i.drag = .{ 0, 0 };
}

// ------------------------------------------------------- controles por su nombre

/// Dónde está cada control que se ha dibujado, para que las pruebas los usen como una
/// persona: por lo que pone en ellos. Normalmente está apagado.
const Spot = struct { name: [48]u8, len: usize, r: Rect };
threadlocal var spots: ?*[512]Spot = null;
threadlocal var spot_count: usize = 0;

fn remember(name: []const u8, r: Rect) void {
    const all = spots orelse return;
    if (spot_count == all.len) return;
    const s = &all[spot_count];
    s.len = @min(name.len, s.name.len);
    @memcpy(s.name[0..s.len], name[0..s.len]);
    s.r = r;
    spot_count += 1;
}

/// Empieza a apuntarlos en este hilo, olvidando los que haya.
export fn edilpir_ui_watch() void {
    if (spots == null) spots = std.heap.smp_allocator.create([512]Spot) catch return;
    spot_count = 0;
}

/// Los apuntados, en orden. Falso si no hay tantos con ese nombre; vacío vale cualquiera.
export fn edilpir_ui_spot(name: [*]const u8, len: usize, nth: usize, out: *Rect) bool {
    const all = spots orelse return false;
    var left = nth;
    for (all[0..spot_count]) |*s| {
        if (len > 0 and !std.mem.eql(u8, s.name[0..s.len], name[0..@min(len, s.name.len)])) continue;
        if (left == 0) {
            out.* = s.r;
            return true;
        }
        left -= 1;
    }
    return false;
}

// ----------------------------------------------------------------- controles

pub const Ui = extern struct {
    canvas: Canvas,
    font: Font,
    input: *Input,
    next: Id,

    fn id(u: *Ui) Id {
        defer u.next.index += 1;
        return u.next;
    }

    /// Apunta dónde está un control, si se ve.
    pub fn note(u: *const Ui, name: []const u8, r: Rect) void {
        const seen = r.cut(u.canvas.clip);
        if (seen.w > 0 and seen.h > 0) remember(name, seen);
    }

    /// Si el ratón está encima de algo que se ve.
    pub fn over(u: *const Ui, r: Rect) bool {
        return r.contains(u.input.mouse) and u.canvas.clip.contains(u.input.mouse);
    }

    /// Lo mismo, sin otro control en uso.
    pub fn hot(u: *const Ui, r: Rect) bool {
        return u.over(r) and !u.input.busy;
    }

    /// Radio de las esquinas.
    pub fn corner(u: *const Ui) i32 {
        return @max(@divTrunc(@as(i32, @intCast(u.font.height)), 4), 2);
    }

    /// Botón que solo es un dibujo. El nombre es para quien lo busque.
    pub fn picture(u: *Ui, r: Rect, which: Icon, name: []const u8, on: bool) bool {
        u.note(name, r);
        const hover = u.hot(r);
        if (on or hover) u.canvas.round(r, u.corner(), if (on) accent else hovered);
        const size = @min(@as(i32, @intCast(u.font.height)) + 2, @min(r.w, r.h));
        u.canvas.icon(which, .{ .x = r.x + @divTrunc(r.w - size, 2), .y = r.y + @divTrunc(r.h - size, 2), .w = size, .h = size }, if (on) on_accent else text_color);
        return hover and u.input.pressed;
    }

    pub fn label(u: *Ui, r: Rect, words: []const u8, color: u32) void {
        const y = r.y +| @divTrunc(r.h -| @as(i32, @intCast(u.font.height)), 2);
        _ = u.canvas.write(&u.font, r.x, y, r.x +| r.w, words, color);
    }

    /// El nombre a la izquierda y el valor a la derecha.
    fn pair(u: *Ui, r: Rect, name: []const u8, value: []const u8, colors: [2]u32) void {
        // Sin sitio no se ve: el valor, que va pegado a la derecha, se saldría.
        if (r.w <= 0) return;
        const w = u.font.width(value);
        u.label(.{ .x = r.x + 6, .y = r.y, .w = r.w - w - 16, .h = r.h }, name, colors[0]);
        u.label(.{ .x = r.x + r.w - w - 6, .y = r.y, .w = w + 6, .h = r.h }, value, colors[1]);
    }

    /// Un número que se arrastra o se escribe. Sin `speed` es un deslizador que recorre
    /// `range` de lado a lado; con ella cambia eso por cada píxel, sin salirse de `range`.
    pub fn number(u: *Ui, r: Rect, name: []const u8, value: *f32, speed: f32, range: ?F2, entire: bool) bool {
        const own = u.id();
        u.note(name, r);
        const i = u.input;
        const hover = u.over(r);
        const old = value.*;
        const slider = speed == 0;
        if (i.typing.on and i.typing.id.is(own)) {
            u.typed(r, name, value, range, hover);
            return value.* != old;
        }
        if (hover and i.pressed) {
            i.active = own;
            i.busy = true;
            i.pending = 0;
            i.moved = false;
        }
        const active = i.using(own);
        if (active) {
            i.pending += i.drag[0];
            i.moved = i.moved or @abs(i.pending) > click;
        }
        if (active and i.moved) {
            const rate = if (slider) (range.?[1] - range.?[0]) / @as(f32, @floatFromInt(r.w)) else speed;
            value.* += i.pending * rate * @as(f32, if (i.fine) 0.1 else 1);
            i.pending = 0;
            if (range) |s| value.* = std.math.clamp(value.*, s[0], s[1]);
        }
        if (active and i.released and !i.moved) i.typing = .{ .id = own, .on = true, .alive = true };
        const lit = active or (hover and !i.busy);
        u.canvas.card(r, u.corner(), if (lit) hovered else control, rim);
        if (slider) {
            const s = range.?;
            const part = std.math.clamp((value.* - s[0]) / (s[1] - s[0]), 0, 1);
            const w: i32 = if (part > 0) @intFromFloat(@as(f32, @floatFromInt(r.w)) * part) else 0;
            var part_of = u.canvas;
            part_of.clip = part_of.clip.cut(.{ .x = r.x, .y = r.y, .w = w, .h = r.h });
            part_of.round(r, u.corner(), if (lit) accent else tinted);
        }
        var room: [64]u8 = undefined;
        const written = if (entire)
            std.fmt.bufPrint(&room, "{d:.0}", .{value.*})
        else
            // Lo que se mueve muy despacio necesita más cifras.
            std.fmt.bufPrint(&room, "{d:.[1]}", .{ value.*, @as(usize, if (!slider and speed < 0.005) 3 else 2) });
        u.pair(r, name, written catch "...", .{ text_color, text_color });
        return value.* != old;
    }

    pub fn button(u: *Ui, r: Rect, name: []const u8, on: bool) bool {
        u.note(name, r);
        const hover = u.hot(r);
        if (on) u.canvas.round(r, u.corner(), accent) else u.canvas.card(r, u.corner(), if (hover) hovered else control, rim);
        const inset = @max(@divTrunc(r.w - u.font.width(name), 2), 4);
        u.label(.{ .x = r.x + inset, .y = r.y, .w = r.w - inset, .h = r.h }, name, if (on) on_accent else text_color);
        return hover and u.input.pressed;
    }

    /// Sitio en el que se está escribiendo.
    pub fn entry(u: *Ui, r: Rect, words: []const u8, empty: []const u8) void {
        u.canvas.round(r, u.corner(), accent);
        u.canvas.round(r.inset(1), u.corner() - 1, back);
        const inside: Rect = .{ .x = r.x + 6, .y = r.y, .w = r.w - 12, .h = r.h };
        u.label(inside, if (words.len == 0) empty else words, if (words.len == 0) dim else text_color);
        const text: i32 = @intCast(u.font.height);
        const at = @min(inside.x + u.font.width(words), inside.x + inside.w);
        u.canvas.fill(.{ .x = at, .y = r.y + @divTrunc(r.h - text, 2) + 1, .w = 1, .h = text - 2 }, text_color);
    }

    /// Barra para desplazar `all` líneas de las que se ven `seen`. Devuelve la primera.
    pub fn scroll(u: *Ui, r: Rect, first: f32, seen: f32, all: f32) f32 {
        const using = u.hold(r);
        const most = @max(all - seen, 0);
        if (most == 0) return 0;
        const tall: f32 = @floatFromInt(r.h);
        const size = @max(tall * seen / all, @as(f32, @floatFromInt(r.w)) * 2);
        const free = @max(tall - size, 1);
        const now = std.math.clamp(if (using) first + u.input.drag[1] * most / free else first, 0, most);
        const y = r.y + @as(i32, @intFromFloat(free * now / most));
        const bar: Rect = .{ .x = r.x + 1, .y = y, .w = r.w - 2, .h = @intFromFloat(size) };
        u.canvas.round(bar, r.w, if (using or u.hot(r)) dim else hovered);
        return now;
    }

    pub fn hold(u: *Ui, r: Rect) bool {
        const own = u.id();
        if (u.input.pressed and u.over(r)) {
            u.input.active = own;
            u.input.busy = true;
        }
        return u.input.using(own);
    }

    pub fn whole(u: *Ui, r: Rect, name: []const u8, value: *u32, range: [2]u32, speed: f32) bool {
        const old = value.*;
        const ends = F2{ @floatFromInt(range[0]), @floatFromInt(range[1]) };
        var exact: f32 = @floatFromInt(old);
        const changed = u.number(r, name, &exact, speed, if (speed == 0) ends else null, true);
        const near = std.math.clamp(@round(exact), ends[0], ends[1]);
        if (changed and u.input.busy) {
            // Lo que no llega a una unidad cuenta para el siguiente movimiento.
            const rate = if (speed == 0) (ends[1] - ends[0]) / @as(f32, @floatFromInt(r.w)) else speed;
            u.input.pending = (exact - near) / rate * @as(f32, if (u.input.fine) 10 else 1);
        }
        value.* = @intFromFloat(near);
        return value.* != old;
    }

    /// El campo en el que se está escribiendo.
    fn typed(u: *Ui, r: Rect, name: []const u8, value: *f32, range: ?F2, hover: bool) void {
        const i = u.input;
        const t = &i.typing;
        t.alive = true;
        t.commit = t.commit or (i.pressed and !hover);
        var shown: [12]u8 = undefined;
        const len = t.text.len;
        @memcpy(shown[0..len], t.text.slice());
        shown[len] = '|';
        if (t.commit) {
            if (std.fmt.parseFloat(f32, t.text.slice())) |n| {
                value.* = if (range) |s| std.math.clamp(n, s[0], s[1]) else n;
            } else |_| {}
            t.* = .{ .id = u.next, .on = t.advance, .alive = t.advance };
        }
        u.canvas.round(r, u.corner(), accent);
        u.canvas.round(r.inset(1), u.corner() - 1, back);
        u.pair(r, name, shown[0 .. len + 1], .{ dim, if (len == 0) dim else text_color });
    }
};

export fn edilpir_ui_label(u: *Ui, r: *const Rect, words: [*]const u8, len: usize, color: u32) void {
    u.label(r.*, words[0..len], color);
}

/// Devuelve si se acaba de pulsar.
export fn edilpir_ui_button(u: *Ui, r: *const Rect, words: [*]const u8, len: usize, on: bool) bool {
    return u.button(r.*, words[0..len], on);
}

/// Zona en la que se pulsa y se arrastra. Devuelve si se está usando.
export fn edilpir_ui_hold(u: *Ui, r: *const Rect) bool {
    return u.hold(r.*);
}

/// Valor que se cambia arrastrando en horizontal o, con un clic, escribiendo. Con
/// `range` se comporta como deslizador. Devuelve si ha cambiado.
export fn edilpir_ui_number(u: *Ui, r: *const Rect, name: [*]const u8, len: usize, value: *f32, speed: f32, range: ?*const F2) bool {
    return u.number(r.*, name[0..len], value, speed, if (range) |s| s.* else null, false);
}

/// Cantidad entera entre dos extremos. Con `speed`, unidades por píxel en vez de
/// deslizador; con 0, deslizador.
export fn edilpir_ui_whole(u: *Ui, r: *const Rect, name: [*]const u8, len: usize, value: *u32, range: *const [2]u32, speed: f32) bool {
    return u.whole(r.*, name[0..len], value, range.*, speed);
}

test "las teclas forman números y no se salen de su sitio" {
    var d: Digits = .{};
    for ("3x.25-") |k| _ = d.key(k);
    try std.testing.expectEqualStrings("-3.25", d.slice());
    _ = d.key('-');
    try std.testing.expectEqualStrings("3.25", d.slice());
    var random = std.Random.DefaultPrng.init(2);
    for (0..5000) |_| {
        const keys = [_]u32{ '-', '.', '7', '0', '9', '1', backspace, 'x' };
        _ = d.key(keys[random.random().uintLessThan(usize, keys.len)]);
        try std.testing.expect(d.len <= Digits.most + 1);
    }
}

test "un texto cortado o que no es UTF-8 no se sale" {
    var it: Letters = .{ .bytes = "a\xC3\xB1\xFF\xE2\x82" };
    const wanted = [_]u21{ 'a', 0xF1, 0xFFFD, 0xFFFD, 0xFFFD };
    for (wanted) |letter| try std.testing.expectEqual(letter, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "las palabras se escriben y se borran por letras enteras" {
    var w: Words = .{};
    for ([_]u32{ 'P', 0xE1, 7, 0xF1, 0x110000 }) |letter| w.add(letter);
    try std.testing.expectEqualStrings("Páñ", w.slice());
    w.erase();
    try std.testing.expectEqualStrings("Pá", w.slice());
    for (0..99) |_| w.add(0xE1);
    try std.testing.expect(std.unicode.utf8ValidateSlice(w.slice()));
    for (0..99) |_| w.erase();
    try std.testing.expectEqual(0, w.len);
}

test "un dibujo que se sale del recorte no toca lo de fuera" {
    var pixels: [40 * 40]u32 = @splat(7);
    const clip: Rect = .{ .x = 10, .y = 12, .w = 9, .h = 5 };
    const c: Canvas = .{ .pixels = &pixels, .width = 40, .height = 40, .clip = clip };
    c.round(.{ .x = -20, .y = 5, .w = 90, .h = 90 }, 9, 1);
    c.stroke(.{ -50, 3 }, .{ 90, 31 }, 9, 2);
    c.disc(.{ 12, 14 }, 30, 3);
    c.stroke(.{ std.math.nan(f32), 3 }, .{ 90, 31 }, 9, 4);
    c.icon(.cube, .{ .x = 3, .y = 3, .w = 30, .h = 30 }, 5);
    for (pixels, 0..) |p, i| {
        const inside = clip.contains(.{ @intCast(i % 40), @intCast(i / 40) });
        try std.testing.expectEqual(inside, p != 7);
    }
}
