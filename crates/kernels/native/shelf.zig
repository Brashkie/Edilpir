//! La biblioteca de materiales: una fila de bolas que se ponen con un clic o arrastrándolas
//! hasta un objeto. Las bolas ya vienen dibujadas.

const std = @import("std");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const menus = @import("menus.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const none = bars.none;

/// Los dos del final son los materiales de la escena y lo que se puede añadir a ella.
const groups = [_][]const u8{ "Todos", "Metales", "Plásticos", "Cristales", "Naturales", "Luces", "En la escena", "Formas", "Míos" };
/// Los dos últimos no son como los demás.
const forms = groups.len - 2;
const mine = groups.len - 1;

const Card = extern struct {
    name: bars.Text,
    /// Cuadrada, con la opacidad en el byte de arriba. Sin ella, todavía no está.
    pixels: ?[*]const u32,
};

const State = extern struct {
    /// Una posición de `groups`.
    group: u32,
    offset: f32,
    wheel: f32,
    /// La que se ha cogido, dónde, y si ya se arrastra.
    held: u32,
    from: [2]i32,
    dragged: bool,
};

/// Lo que mide de lado una bola.
export fn edilpir_ball_side(text: i32) i32 {
    return text * 4;
}

export fn edilpir_shelf_height(text: i32, gap: i32) i32 {
    return text + gap * 5 + edilpir_ball_side(text) + text + gap * 3;
}

/// Pinta una bola.
pub fn ball(c: interface.Canvas, pixels: [*]const u32, side: i32, x: i32, y: i32) void {
    const n: usize = @intCast(side);
    for (0..n) |row| for (pixels[row * n ..][0..n], 0..) |p, column| {
        if (p >> 24 != 0) c.mix(x + @as(i32, @intCast(column)), y + @as(i32, @intCast(row)), p & 0xFFFFFF, p >> 24);
    };
}

/// Devuelve la pulsada, o `none`. Si se suelta después de arrastrarla, quien llama mira dónde.
export fn edilpir_shelf(u: *Ui, r: *const Rect, gap: i32, shell: *menus.Shell, state: *State, cards: [*]const Card, count: usize, act: *bars.Act) u32 {
    act.* = .{};
    const whole = u.canvas.clip;
    defer u.canvas.clip = whole;
    u.canvas.clip = whole.cut(r.*);
    u.canvas.fill(r.*, interface.panel);
    u.next = .{ .scope = 1 << 45 };
    const text: i32 = @intCast(u.font.height);
    const side = edilpir_ball_side(text);
    const high = text + gap * 2;
    var x = r.x + gap * 2;
    const close: Rect = .{ .x = r.x + r.w - high - gap, .y = r.y + gap, .w = high, .h = high };
    // En un panel estrecho las pestañas se aprietan, y la que no quepa se corta.
    var need = x + 2 * @as(i32, groups.len);
    for (groups) |name| need += u.font.width(name) + text;
    const over = @max(need - close.x, 0);
    const pad = @max(text - @divTrunc(over + @as(i32, groups.len) - 1, @as(i32, groups.len)), 6);
    const inside = u.canvas.clip;
    u.canvas.clip = inside.cut(.{ .x = r.x, .y = r.y, .w = close.x - r.x, .h = r.h });
    for (groups, 0..) |name, i| {
        const full: Rect = .{ .x = x, .y = r.y + gap, .w = u.font.width(name) + pad, .h = high };
        const own: Rect = .{ .x = x, .y = full.y, .w = @min(full.w, close.x - x), .h = high };
        if (own.w <= pad) break;
        x += full.w + 2;
        const on = state.group == i;
        const hover = u.hot(own);
        u.note(name, own);
        if (on or hover) u.canvas.round(own, u.corner(), if (on) interface.accent else interface.control);
        u.label(.{ .x = own.x + @divTrunc(pad, 2), .y = own.y, .w = own.w, .h = high }, name, if (on) interface.on_accent else interface.text_color);
        if (hover and u.input.pressed) {
            state.group = @intCast(i);
            state.offset = 0;
        }
    }
    u.canvas.clip = inside;
    if (u.picture(close, .close, "Cerrar la biblioteca", false)) act.ask(.shelf, 0);
    const hint = if (state.group == forms) "Clic: añadirla · Arrastrar: soltarla donde quieras" else "Clic: ponerlo en lo elegido · Arrastrar: soltarlo sobre un objeto";
    const wide = u.font.width(hint);
    if (state.group == mine) {
        const words = "Guardar el del elegido";
        const own = u.font.width(words) + text;
        // Si no cabe al lado de las pestañas, se pone encima de ellas.
        if (u.button(.{ .x = close.x - own - gap * 2, .y = close.y, .w = own, .h = high }, words, false)) act.ask(.keep_material, 0);
    } else if (close.x - wide - text > x) u.label(.{ .x = close.x - wide - gap * 2, .y = close.y, .w = wide, .h = high }, hint, interface.dim);

    const box: Rect = .{ .x = r.x + gap, .y = r.y + high + gap * 2, .w = r.w - gap * 2, .h = r.h - high - gap * 3 };
    if (box.w <= 0 or box.h <= 0) return none;
    u.canvas.card(box, u.corner(), interface.back, interface.outline);
    const cell = side + text * 2;
    // Las filas que hacen falta con el ancho que hay.
    const columns: usize = @intCast(@max(@divTrunc(box.w - text, cell), 1));
    const step = side + text + gap * 2;
    const rows = std.math.divCeil(usize, count, columns) catch unreachable;
    const seen: f32 = @floatFromInt(box.h);
    const tall: f32 = @floatFromInt(@as(i32, @intCast(rows)) * step + gap);
    if (u.over(r.*)) state.offset -= state.wheel * @as(f32, @floatFromInt(step)) * 0.5;
    state.wheel = 0;
    const bar = @divTrunc(text, 2);
    state.offset = u.scroll(.{ .x = box.x + box.w - bar - 1, .y = box.y + 1, .w = bar, .h = box.h - 2 }, state.offset, seen, @max(tall, seen));
    const start = box.y + gap - @as(i32, @intFromFloat(@round(state.offset)));

    u.canvas.clip = u.canvas.clip.cut(box.inset(1));
    if (count == 0) u.label(.{ .x = box.x + text, .y = box.y + gap, .w = box.w, .h = high }, if (state.group == mine) "Aún no has guardado ninguno. Elige un objeto y guarda el suyo." else "No hay ninguno", interface.dim);
    const using = u.hold(.{ .x = box.x, .y = box.y, .w = box.w - bar - 2, .h = box.h });
    var hit: u32 = none;
    if (u.input.pressed) state.* = .{ .group = state.group, .offset = state.offset, .wheel = 0, .held = none, .from = u.input.mouse, .dragged = false };
    for (cards[0..count], 0..) |*card, i| {
        const own: Rect = .{
            .x = box.x + gap + @as(i32, @intCast(i % columns)) * cell,
            .y = start + @as(i32, @intCast(i / columns)) * step,
            .w = cell - gap,
            .h = step - 2,
        };
        if (own.y > box.y + box.h) break;
        if (own.y + own.h < box.y) continue;
        const name = card.name.slice();
        u.note(name, own);
        const hover = u.over(own) and (using or !u.input.busy);
        const bin: Rect = .{ .x = own.x + own.w - text - 3, .y = own.y + 2, .w = text + 2, .h = text + 2 };
        const drop = state.group == mine and hover and !state.dragged;
        const throwing = drop and bin.contains(u.input.mouse);
        if (hover and u.input.pressed) {
            if (throwing) act.ask(.drop_material, @intCast(i)) else state.held = @intCast(i);
        }
        if (state.held == i and using) {
            u.canvas.card(own, u.corner() + 1, interface.tinted, interface.accent);
        } else if (hover and !using) u.canvas.round(own, u.corner() + 1, interface.control);
        if (card.pixels) |pixels| ball(u.canvas, pixels, side, own.x + @divTrunc(own.w - side, 2), own.y) else {
            const middle = [2]f32{ @floatFromInt(own.x + @divTrunc(own.w, 2)), @floatFromInt(own.y + @divTrunc(side, 2)) };
            u.canvas.disc(middle, @as(f32, @floatFromInt(side)) * 0.45, interface.header);
        }
        if (drop) {
            u.canvas.round(bin, u.corner(), if (throwing) interface.accent else interface.header);
            u.canvas.icon(.trash, bin.inset(2), if (throwing) interface.on_accent else interface.text_color);
        }
        // El nombre, centrado si cabe.
        const w = u.font.width(name);
        if (w > own.w) shell.explain(u, own, name, "", false);
        u.label(.{ .x = own.x + @max(@divTrunc(own.w - w, 2), 2), .y = own.y + side, .w = own.w - 4, .h = text + 2 }, name, if (hover) interface.text_color else interface.dim);
    }
    if (using and state.held != none) {
        const mouse = u.input.mouse;
        if (@abs(mouse[0] - state.from[0]) + @abs(mouse[1] - state.from[1]) > 6) state.dragged = true;
        if (u.input.released and !state.dragged) {
            hit = state.held;
            state.held = none;
        }
    } else if (!using) state.held = none;
    return hit;
}

/// La que se está arrastrando, pegada al ratón.
export fn edilpir_shelf_ghost(u: *Ui, pixels: [*]const u32, side: i32) void {
    const mouse = u.input.mouse;
    ball(u.canvas, pixels, side, mouse[0] - @divTrunc(side, 2), mouse[1] - @divTrunc(side, 2));
}
