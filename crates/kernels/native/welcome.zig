//! La pantalla con la que se empieza: escenas nuevas, lo último que se abrió y lo que se
//! pudo salvar si el programa se cerró de golpe.

const std = @import("std");
const interface = @import("ui.zig");
const menus = @import("menus.zig");
const bars = @import("bars.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Icon = @import("icons.zig").Icon;

/// Un proyecto de los últimos. Coincide con `Row` en `crates/app/src/editor/start.rs`.
const Recent = extern struct {
    name: bars.Text,
    place: bars.Text,
    when: bars.Text,
    /// De `thumb` por lado, o nada si no la hay.
    pixels: ?[*]const u32,
};

/// Coincide con `Page` en `crates/app/src/editor/start.rs`.
pub const Page = extern struct {
    /// La imagen de arriba.
    picture: ?[*]const u32,
    size: [2]i32,
    recents: [*]const Recent,
    count: usize,
    /// Lo que se salvó: su nombre y de cuándo es. Sin nombre, no hay nada.
    rescue: bars.Text,
    rescued: bars.Text,
    /// Cuántas cosas más se salvaron.
    others: u32,
    /// Enseñarla al empezar.
    always: bool,
};

const thumb = [2]i32{ 128, 72 };

const Kind = struct { name: []const u8, about: []const u8, icon: Icon };
/// En el orden de `Editor::begin`.
const kinds = [_]Kind{
    .{ .name = "General", .about = "Un cubo y buena luz", .icon = .cube },
    .{ .name = "Vacía", .about = "Nada todavía", .icon = .file },
    .{ .name = "Estudio", .about = "Fondo curvo y tres focos", .icon = .light },
    .{ .name = "Escultura", .about = "Una bola de barro", .icon = .brush },
    .{ .name = "Animación", .about = "Con la línea de tiempo", .icon = .play },
    .{ .name = "Montaje de vídeo", .about = "Vídeos, títulos y sonido", .icon = .film },
    .{ .name = "Juego", .about = "Un juego que ya funciona", .icon = .pad },
    .{ .name = "Ejemplo", .about = "Una escena de muestra", .icon = .sphere },
};

/// Lo que mide la imagen de arriba.
pub export fn edilpir_welcome_size(text: i32, width: i32, height: i32, out: *[2]i32) void {
    const w = @min(text * 46, width - text * 2);
    // Si no cabe todo, es lo primero que se encoge.
    const rest = body(text);
    out.* = .{ @max(w, 0), std.math.clamp(height - rest - text * 2, 0, text * 11) };
}

fn row(text: i32) i32 {
    return text * 2 + 12;
}

fn body(text: i32) i32 {
    return text * 4 + 18 + row(text) * @as(i32, kinds.len);
}

/// Copia una imagen con las esquinas de arriba redondeadas por quien llame.
fn paste(c: interface.Canvas, pixels: [*]const u32, size: [2]i32, x: i32, y: i32) void {
    const in = (Rect{ .x = x, .y = y, .w = size[0], .h = size[1] }).cut(c.clip);
    var j = in.y;
    while (j < in.y + in.h) : (j += 1) {
        const from: usize = @intCast((j - y) * size[0] + in.x - x);
        const to = @as(usize, @intCast(j)) * c.width + @as(usize, @intCast(in.x));
        const n: usize = @intCast(in.w);
        @memcpy(c.pixels[to..][0..n], pixels[from..][0..n]);
    }
}

/// La imagen a la mitad, o a lo que quepa, tomando el punto más cercano a cada uno.
fn small(c: interface.Canvas, pixels: [*]const u32, r: Rect) void {
    const in = r.cut(c.clip);
    var j = in.y;
    while (j < in.y + in.h) : (j += 1) {
        var i = in.x;
        while (i < in.x + in.w) : (i += 1) {
            // Media de lo que cae en cada punto: cuatro muestras bastan para reducir a la mitad.
            var sum = [3]u32{ 0, 0, 0 };
            for (0..4) |k| {
                const dx: i32 = @intCast(k & 1);
                const dy: i32 = @intCast(k >> 1);
                const u = @min(@divTrunc(((i - r.x) * 2 + dx) * thumb[0], r.w * 2), thumb[0] - 1);
                const v = @min(@divTrunc(((j - r.y) * 2 + dy) * thumb[1], r.h * 2), thumb[1] - 1);
                const p = pixels[@intCast(v * thumb[0] + u)];
                for (0..3) |q| sum[q] += p >> @intCast(q * 8) & 255;
            }
            c.pixels[@as(usize, @intCast(j)) * c.width + @as(usize, @intCast(i))] = sum[0] / 4 | sum[1] / 4 << 8 | sum[2] / 4 << 16;
        }
    }
}

/// Un texto que, si no cabe, acaba en puntos.
fn fitted(u: *Ui, r: Rect, words: []const u8, color: u32) void {
    if (u.font.width(words) <= r.w) return u.label(r, words, color);
    const dots = "...";
    var end = words.len;
    const room = r.w - u.font.width(dots);
    while (end > 0 and u.font.width(words[0..end]) > room) {
        end -= 1;
        while (end > 0 and words[end] & 0xC0 == 0x80) end -= 1;
    }
    u.label(r, words[0..end], color);
    u.label(.{ .x = r.x + u.font.width(words[0..end]), .y = r.y, .w = r.w, .h = r.h }, dots, color);
}

/// Devuelve lo que ocupa.
pub fn window(u: *Ui, s: *menus.Shell, page: *Page, act: *bars.Act) Rect {
    const all = u.canvas.clip;
    const text: i32 = @intCast(u.font.height);
    const gap = @divTrunc(text, 2);
    const w = page.size[0];
    const h = @min(page.size[1] + body(text) + (if (page.rescue.len > 0) row(text) + gap else 0), all.h);
    const r: Rect = .{ .x = all.x + @divTrunc(all.w - w, 2), .y = all.y + @max(@divTrunc(all.h - h, 2), 0), .w = w, .h = h };
    const radius = u.corner() + 6;
    u.canvas.shade(all, 0, 90);
    u.canvas.shadow(r, text * 2);
    u.canvas.round(r.inset(-1), radius + 1, interface.outline);
    u.canvas.round(r, radius, interface.panel);
    u.next = .{ .scope = 1 << 47 };
    const pressed = u.input.pressed;
    if (s.fresh) u.input.pressed = false;
    defer u.input.pressed = pressed;

    const top: Rect = .{ .x = r.x, .y = r.y, .w = w, .h = page.size[1] };
    if (page.picture) |pixels| if (top.h > 0) {
        // Las esquinas se quedan como estaban, con lo que había detrás.
        var kept: [2][24 * 24]u32 = undefined;
        const k: i32 = @min(radius, 24);
        for (0..2) |i| corner(u.canvas, r, k, i, &kept[i], false);
        paste(u.canvas, pixels, page.size, r.x, r.y);
        for (0..2) |i| corner(u.canvas, r, k, i, &kept[i], true);
        const slogan = "Modelar, animar, simular, montar y sacar imágenes";
        const wide = u.font.width(slogan);
        if (wide + text * 10 < w) u.label(.{ .x = r.x + w - wide - text, .y = top.y + top.h - text * 2, .w = wide + 4, .h = text }, slogan, 0xC9CEDA);
    };
    const high = text + 8;
    if (u.picture(.{ .x = r.x + w - high - gap, .y = r.y + gap, .w = high, .h = high }, .close, "Cerrar el inicio", false)) s.menu = .none;

    var y = top.y + top.h + gap;
    if (page.rescue.len > 0) {
        const own: Rect = .{ .x = r.x + text, .y = y, .w = w - text * 2, .h = row(text) };
        u.canvas.card(own, u.corner() + 2, interface.tinted, interface.accent);
        const button = text * 6;
        const right = own.x + own.w - gap;
        const inside: Rect = .{ .x = own.x + text, .y = own.y + 5, .w = own.w - button * 2 - text * 2 - gap, .h = text };
        fitted(u, inside, "Se cerró sin guardar. Hay una copia:", interface.text_color);
        var room: [512]u8 = undefined;
        const more = if (page.others > 0) std.fmt.bufPrint(&room, "{s}, {s} (y {d} más)", .{ page.rescue.slice(), page.rescued.slice(), page.others }) else std.fmt.bufPrint(&room, "{s}, {s}", .{ page.rescue.slice(), page.rescued.slice() });
        fitted(u, .{ .x = inside.x, .y = inside.y + text + 2, .w = inside.w, .h = text }, more catch page.rescue.slice(), interface.text_color);
        const at = own.y + @divTrunc(own.h - high, 2);
        if (u.button(.{ .x = right - button, .y = at, .w = button, .h = high }, "Recuperar", true)) act.ask(.rescue, 1);
        if (u.button(.{ .x = right - button * 2 - gap, .y = at, .w = button, .h = high }, "Descartar", false)) act.ask(.rescue, 0);
        y += own.h + gap;
    }

    const left_w = @divTrunc((w - text * 3) * 2, 5);
    const left = r.x + text;
    const right = left + left_w + text;
    const right_w = r.x + w - text - right;
    u.label(.{ .x = left, .y = y, .w = left_w, .h = high }, "Empezar algo nuevo", interface.dim);
    u.label(.{ .x = right, .y = y, .w = right_w, .h = high }, "Lo último", interface.dim);
    y += high;
    const each = row(text);
    for (kinds, 0..) |kind, i| {
        const own: Rect = .{ .x = left, .y = y + @as(i32, @intCast(i)) * each, .w = left_w, .h = each - 3 };
        u.note(kind.name, own);
        const hover = u.hot(own);
        if (hover) u.canvas.round(own, u.corner(), interface.hovered);
        const size = own.h - gap;
        const box: Rect = .{ .x = own.x + @divTrunc(gap, 2), .y = own.y + @divTrunc(gap, 2), .w = size, .h = size };
        u.canvas.round(box, u.corner(), if (hover) interface.accent else interface.control);
        const pad = @divTrunc(size - text - 2, 2);
        u.canvas.icon(kind.icon, box.inset(pad), if (hover) 0xFFFFFF else interface.text_color);
        const x = box.x + size + gap;
        const wide = own.x + own.w - x;
        fitted(u, .{ .x = x, .y = own.y + 3, .w = wide, .h = text }, kind.name, interface.text_color);
        fitted(u, .{ .x = x, .y = own.y + text + 5, .w = wide, .h = text }, kind.about, interface.dim);
        if (hover and u.input.pressed) act.ask(.begin, @intCast(i));
    }
    if (page.count == 0) {
        u.label(.{ .x = right, .y = y, .w = right_w, .h = each }, "Aquí saldrán los proyectos que guardes.", interface.dim);
    }
    for (page.recents[0..@min(page.count, kinds.len)], 0..) |recent, i| {
        const own: Rect = .{ .x = right, .y = y + @as(i32, @intCast(i)) * each, .w = right_w, .h = each - 3 };
        var room: [32]u8 = undefined;
        u.note(std.fmt.bufPrint(&room, "reciente {d}", .{i}) catch unreachable, own);
        const hover = u.hot(own);
        if (hover) u.canvas.round(own, u.corner(), interface.hovered);
        const tall = own.h - 6;
        const box: Rect = .{ .x = own.x + 3, .y = own.y + 3, .w = @divTrunc(tall * thumb[0], thumb[1]), .h = tall };
        if (recent.pixels) |pixels| {
            small(u.canvas, pixels, box);
        } else {
            u.canvas.round(box, u.corner(), interface.control);
            u.canvas.icon(.file, .{ .x = box.x + @divTrunc(box.w - text, 2), .y = box.y + @divTrunc(box.h - text, 2), .w = text, .h = text }, interface.dim);
        }
        u.canvas.mask(box, u.corner(), if (hover) interface.hovered else interface.panel);
        const x = box.x + box.w + gap;
        const when = recent.when.slice();
        const wide = own.x + own.w - x - gap;
        const last = u.font.width(when);
        fitted(u, .{ .x = x, .y = own.y + 3, .w = wide - last - gap, .h = text }, recent.name.slice(), interface.text_color);
        u.label(.{ .x = x + wide - last, .y = own.y + 3, .w = last + 2, .h = text }, when, interface.dim);
        // De una carpeta lo que más dice es el final.
        const place = recent.place.slice();
        const mark = "...";
        var from: usize = 0;
        while (from < place.len and u.font.width(place[from..]) > wide - if (from > 0) u.font.width(mark) else 0) {
            from += 1;
            while (from < place.len and place[from] & 0xC0 == 0x80) from += 1;
        }
        const line: Rect = .{ .x = x, .y = own.y + text + 5, .w = wide, .h = text };
        if (from > 0) u.label(line, mark, interface.dim);
        const ahead = if (from > 0) u.font.width(mark) else 0;
        u.label(.{ .x = x + ahead, .y = line.y, .w = wide - ahead + 2, .h = text }, place[from..], interface.dim);
        if (hover and u.input.pressed) act.ask(.recent, @intCast(i));
    }
    y += each * @as(i32, kinds.len) + gap;
    const part = @divTrunc(left_w - gap, 2);
    if (u.button(.{ .x = left, .y = y, .w = part, .h = high }, "Abrir...", false)) act.ask(.open, 0);
    if (u.button(.{ .x = left + part + gap, .y = y, .w = part, .h = high }, "Seguir", false)) s.menu = .none;
    const words = "Enseñar al empezar";
    const wide = @min(u.font.width(words) + text * 2, right_w);
    const check: Rect = .{ .x = right + right_w - wide, .y = y, .w = wide, .h = high };
    if (u.button(check, words, page.always)) page.always = !page.always;
    if (act.order != .none) s.menu = .none;
    return r;
}

/// Guarda o repone lo que queda fuera de una esquina redonda de arriba. `side` 1 es la derecha.
fn corner(c: interface.Canvas, r: Rect, k: i32, side: usize, kept: *[24 * 24]u32, back: bool) void {
    const size: f32 = @floatFromInt(k);
    var dy: i32 = 0;
    while (dy < k) : (dy += 1) {
        var dx: i32 = 0;
        while (dx < k) : (dx += 1) {
            const x = if (side == 0) r.x + dx else r.x + r.w - 1 - dx;
            const y = r.y + dy;
            if (!c.clip.contains(.{ x, y })) continue;
            const p = &c.pixels[@as(usize, @intCast(y)) * c.width + @as(usize, @intCast(x))];
            const own = &kept[@intCast(dy * 24 + dx)];
            if (!back) {
                own.* = p.*;
                continue;
            }
            const away = std.math.hypot(size - @as(f32, @floatFromInt(dx)) - 0.5, size - @as(f32, @floatFromInt(dy)) - 0.5);
            const part = std.math.clamp(away - size + 0.5, 0, 1);
            c.mix(x, y, own.*, @intFromFloat(part * 255));
        }
    }
}
