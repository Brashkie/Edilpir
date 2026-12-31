//! La ventana de preferencias.

const std = @import("std");
const interface = @import("ui.zig");
const menus = @import("menus.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;

/// Lo que cada uno prefiere. Coincide con `Taste` en `crates/app/src/editor/settings.rs`.
pub const Taste = extern struct {
    theme: u32,
    tint: u32,
    /// Tamaño de la interfaz, en tantos por ciento.
    size: u32,
    /// Sombras en los rincones, imagen suave en reposo y cuadrícula.
    creases: bool,
    soft: bool,
    grid: bool,
    /// Cuánto tiene la escena, escrito en la vista.
    figures: bool,
};

const sizes = [_]u32{ 80, 90, 100, 115, 130, 150 };

/// Un programa en miniatura con los colores de un tema.
fn sample(c: interface.Canvas, r: Rect, which: usize, tint: u32, radius: i32) void {
    const t = interface.themes[which];
    const gap = @max(@divTrunc(r.h, 18), 2);
    c.round(r, radius, t.window);
    const top = r.y + @divTrunc(r.h, 6);
    const low = r.y + r.h - gap;
    const right = r.x + r.w - @divTrunc(r.w, 3);
    c.round(.{ .x = r.x + gap, .y = top, .w = right - r.x - gap * 2, .h = low - top }, 3, 0x3A3D45);
    c.disc(.{ @floatFromInt(r.x + @divTrunc(r.w, 3)), @floatFromInt(top + @divTrunc(low - top, 2)) }, @as(f32, @floatFromInt(r.h)) * 0.17, 0xD98A4A);
    const side: Rect = .{ .x = right, .y = top, .w = r.x + r.w - right - gap, .h = low - top };
    c.round(side, 3, t.panel);
    const high = @max(@divTrunc(side.h, 6), 2);
    for ([_]u32{ t.header, tint, t.control, t.control }, 0..) |color, i| {
        c.round(.{ .x = side.x + gap, .y = side.y + gap + @as(i32, @intCast(i)) * (high + 2), .w = side.w - gap * 2, .h = high }, 1, color);
    }
    c.fill(.{ .x = r.x + gap * 2, .y = r.y + gap, .w = @divTrunc(r.w, 3), .h = 2 }, t.dim);
}

/// Devuelve lo que ocupa.
pub fn window(u: *Ui, s: *menus.Shell, taste: *Taste) Rect {
    const all = u.canvas.clip;
    const text: i32 = @intCast(u.font.height);
    const gap = @divTrunc(text, 2);
    const high = text + 8;
    const w = @min(text * 32, all.w);
    const swatch = text * 5;
    const h = @min(high * 4 + swatch + text * 5 + 16 + gap * 7 + 10 + high, all.h);
    const r: Rect = .{ .x = all.x + @divTrunc(all.w - w, 2), .y = all.y + @max(@divTrunc(all.h - h, 3), 0), .w = w, .h = h };
    const radius = u.corner() + 4;
    u.canvas.shade(all, 0, 70);
    u.canvas.shadow(r, text * 2);
    u.canvas.round(r.inset(-1), radius + 1, interface.outline);
    u.canvas.card(r, radius, interface.panel, interface.header);
    u.next = .{ .scope = 1 << 46 };
    const x = r.x + text;
    const wide = r.w - text * 2;
    var y = r.y + gap;
    u.label(.{ .x = x, .y = y, .w = wide, .h = high }, "Preferencias", interface.text_color);
    // Lo que se pulsó para abrirla no cuenta.
    const pressed = u.input.pressed;
    if (s.fresh) u.input.pressed = false;
    defer u.input.pressed = pressed;
    if (u.picture(.{ .x = r.x + r.w - high - gap, .y = y, .w = high, .h = high }, .close, "Cerrar las preferencias", false)) s.menu = .none;
    y += high + gap;

    const title = struct {
        fn put(own: *Ui, left: i32, top: *i32, width: i32, words: []const u8) void {
            const size: i32 = @intCast(own.font.height);
            own.label(.{ .x = left, .y = top.*, .w = width, .h = size }, words, interface.dim);
            top.* += size + 4;
        }
    }.put;

    title(u, x, &y, wide, "Tema");
    const n: i32 = interface.themes.len;
    const part = @divTrunc(wide - gap * (n - 1), n);
    for (interface.theme_names, 0..) |name, i| {
        const own: Rect = .{ .x = x + @as(i32, @intCast(i)) * (part + gap), .y = y, .w = part, .h = swatch };
        u.note(name, own);
        const hover = u.hot(own);
        const on = taste.theme == i;
        if (on or hover) u.canvas.round(own.inset(-3), u.corner() + 3, if (on) interface.accent else interface.hovered);
        sample(u.canvas, own, i, interface.accent, u.corner());
        const width = u.font.width(name);
        u.label(.{ .x = own.x + @max(@divTrunc(part - width, 2), 0), .y = own.y + swatch + 4, .w = part, .h = text }, name, if (on) interface.text_color else interface.dim);
        if (hover and u.input.pressed) taste.theme = @intCast(i);
    }
    y += swatch + text + gap + 6;

    title(u, x, &y, wide, "Color que destaca");
    for (interface.accents, 0..) |color, i| {
        const own: Rect = .{ .x = x + @as(i32, @intCast(i)) * (high + gap), .y = y, .w = high, .h = high };
        var room: [32]u8 = undefined;
        u.note(std.fmt.bufPrint(&room, "color {d}", .{i}) catch unreachable, own);
        const middle = [2]f32{ @as(f32, @floatFromInt(own.x)) + @as(f32, @floatFromInt(high)) * 0.5, @as(f32, @floatFromInt(own.y)) + @as(f32, @floatFromInt(high)) * 0.5 };
        const size = @as(f32, @floatFromInt(high)) * 0.5;
        const hover = u.hot(own);
        if (taste.tint == i or hover) {
            u.canvas.disc(middle, size, if (taste.tint == i) interface.text_color else interface.hovered);
            u.canvas.disc(middle, size - 2, interface.panel);
        }
        u.canvas.disc(middle, size - 4, color);
        if (hover and u.input.pressed) taste.tint = @intCast(i);
    }
    y += high + gap;

    title(u, x, &y, wide, "Tamaño de la interfaz");
    const count: i32 = sizes.len;
    const each = @divTrunc(wide - 4 * (count - 1), count);
    for (sizes, 0..) |size, i| {
        var room: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&room, "{d} %", .{size}) catch unreachable;
        if (u.button(.{ .x = x + @as(i32, @intCast(i)) * (each + 4), .y = y, .w = each, .h = high }, name, taste.size == size)) taste.size = size;
    }
    y += high + gap;

    title(u, x, &y, wide, "Vista");
    const part_w = @divTrunc(wide - 4, 2);
    inline for (.{ .{ "Cuadrícula", "grid" }, .{ "Rincones oscuros", "creases" }, .{ "Suavizar en reposo", "soft" }, .{ "Cifras", "figures" } }, 0..) |item, i| {
        const value = &@field(taste, item[1]);
        if (u.button(.{ .x = x + @as(i32, i % 2) * (part_w + 4), .y = y + @as(i32, i / 2) * (high + 4), .w = part_w, .h = high }, item[0], value.*)) value.* = !value.*;
    }
    return r;
}
