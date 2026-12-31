//! Lo que se agarra dentro de la vista: las flechas, los aros y los cubos con los que
//! se transforma lo elegido, y la bola de ejes con la que se cambia de punto de vista.

const std = @import("std");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const view = @import("view.zig");
const menus = @import("menus.zig");
const m = @import("math.zig");
const V = m.V;
const F2 = [2]f32;
const splat = m.splat;
const Rect = interface.Rect;
const Canvas = interface.Canvas;

const grey = 0xC4C8D0;
const lit = 0xFFE08A;
const axes = [3]V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

const Look = extern struct {
    camera: view.Camera,
    /// La vista en la ventana.
    area: Rect,
    /// Centro de lo elegido, si `handle` no es ninguno.
    pivot: m.P,
    handle: menus.Handle,
    /// Altura de la letra, que da la escala de todo.
    text: f32,
    mouse: [2]i32,
    /// Si tiene la bola de ejes.
    turns: bool = true,
    /// Cómo se ve la escena: una posición de `menus.styles`.
    style: u32 = 1,

    fn size(l: *const Look) F2 {
        return .{ @floatFromInt(l.area.w), @floatFromInt(l.area.h) };
    }

    fn put(l: *const Look, p: V) ?F2 {
        const at = l.camera.project(p, l.size()) orelse return null;
        const out = F2{ at[0] + @as(f32, @floatFromInt(l.area.x)), at[1] + @as(f32, @floatFromInt(l.area.y)) };
        return if (@abs(out[0]) < 1e5 and @abs(out[1]) < 1e5) out else null;
    }

    fn cursor(l: *const Look) F2 {
        return .{ @floatFromInt(l.mouse[0]), @floatFromInt(l.mouse[1]) };
    }

    // ---- lo que transforma

    /// Largo de las flechas, en píxeles y en el mundo.
    fn long(l: *const Look) f32 {
        return l.text * 5;
    }
    fn reach(l: *const Look) f32 {
        return l.long() * 2 * l.camera.tan_half_fov * l.camera.depth(l.pivot) / @max(l.size()[1], 1);
    }

    /// Principio y final de una flecha, o nada si apunta hacia quien mira.
    fn arrow(l: *const Look, axis: usize) ?[2]F2 {
        const far = splat(l.reach());
        const a = l.put(@as(V, l.pivot) + axes[axis] * far * splat(0.2)) orelse return null;
        const b = l.put(@as(V, l.pivot) + axes[axis] * far) orelse return null;
        return if (std.math.hypot(b[0] - a[0], b[1] - a[1]) < l.long() * 0.15) null else .{ a, b };
    }

    const parts = 48;

    /// Un punto del aro de un eje, y si está en la mitad de delante.
    fn ring(l: *const Look, axis: usize, i: usize) ?F2 {
        const turn = @as(f32, @floatFromInt(i)) * (std.math.tau / @as(f32, parts));
        const way = axes[(axis + 1) % 3] * splat(@cos(turn)) + axes[(axis + 2) % 3] * splat(@sin(turn));
        const p = @as(V, l.pivot) + way * splat(l.reach());
        const toward = @as(V, l.camera.eye) - @as(V, l.pivot);
        if (m.dot(way, toward) < -0.03 * m.length(toward)) return null;
        return l.put(p);
    }

    /// Lo que hay bajo el ratón: 1, 2 y 3 son los ejes, 4 el centro, 0 nada.
    fn hit(l: *const Look) u32 {
        if (l.handle == .none or !l.area.contains(l.mouse)) return 0;
        const center = l.put(l.pivot) orelse return 0;
        const mouse = l.cursor();
        const away = std.math.hypot(mouse[0] - center[0], mouse[1] - center[1]);
        const near = l.text * 0.45;
        var best = near;
        var found: u32 = 0;
        for (0..3) |axis| {
            if (l.handle == .rotate) {
                for (0..parts) |i| {
                    const a = l.ring(axis, i) orelse continue;
                    const b = l.ring(axis, i + 1) orelse continue;
                    const d = interface.segment(mouse, a, b);
                    if (d < best) {
                        best = d;
                        found = @intCast(axis + 1);
                    }
                }
            } else if (l.arrow(axis)) |ends| {
                const d = interface.segment(mouse, ends[0], ends[1]);
                if (d < best) {
                    best = d;
                    found = @intCast(axis + 1);
                }
            }
        }
        if (found != 0) return found;
        return switch (l.handle) {
            .none => 0,
            .rotate => if (@abs(away - l.long() * 1.18) < near) 4 else 0,
            .move, .scale => if (away < l.text * 0.6) 4 else 0,
        };
    }

    fn handles(l: *const Look, c: Canvas) void {
        const center = l.put(l.pivot) orelse return;
        const hot = l.hit();
        const w = l.text * 0.13;
        if (l.handle == .rotate) {
            circle(c, center, l.long() * 1.18, w * 0.8, if (hot == 4) lit else grey);
            for (0..3) |axis| {
                const on = hot == axis + 1;
                const color: u32 = if (on) lit else interface.axis_colors[axis];
                for (0..parts) |i| {
                    const a = l.ring(axis, i) orelse continue;
                    const b = l.ring(axis, i + 1) orelse continue;
                    c.stroke(a, b, if (on) w * 1.6 else w * 1.1, color);
                }
            }
            return;
        }
        // Primero las de detrás.
        var order = [3]usize{ 0, 1, 2 };
        std.mem.sort(usize, &order, l, struct {
            fn before(look: *const Look, a: usize, b: usize) bool {
                return m.dot(axes[a], look.camera.forward) > m.dot(axes[b], look.camera.forward);
            }
        }.before);
        for (order) |axis| {
            const ends = l.arrow(axis) orelse continue;
            const color: u32 = if (hot == axis + 1) lit else interface.axis_colors[axis];
            c.stroke(ends[0], ends[1], w, color);
            if (l.handle == .scale) {
                square(c, ends[1], l.text * 0.33, color);
                continue;
            }
            const d = F2{ ends[1][0] - ends[0][0], ends[1][1] - ends[0][1] };
            const step = l.text * 0.75 / std.math.hypot(d[0], d[1]);
            for (0..12) |i| {
                const t = @as(f32, @floatFromInt(i)) / 12.0;
                const at = F2{ ends[1][0] + d[0] * step * t, ends[1][1] + d[1] * step * t };
                c.disc(at, l.text * 0.32 * (1 - t), color);
            }
        }
        if (l.handle == .scale) {
            square(c, center, l.text * 0.33, if (hot == 4) lit else grey);
        } else circle(c, center, l.text * 0.5, w * 0.9, if (hot == 4) lit else grey);
    }

    // ---- cómo se ve

    /// Los botones de `menus.styles`, en la esquina.
    fn pill(l: *const Look) ?Rect {
        const side: i32 = @intFromFloat(l.text * 1.55);
        const w = side * @as(i32, @intCast(menus.styles.len));
        const away: i32 = @intFromFloat(l.text * 0.5);
        if (!l.turns or l.area.w < w * 3 or l.area.h < side * 4) return null;
        return .{ .x = l.area.x + l.area.w - w - away, .y = l.area.y + away, .w = w, .h = side };
    }

    /// Cuál hay bajo el ratón, desde 1.
    fn pillHit(l: *const Look) u32 {
        const r = l.pill() orelse return 0;
        return if (r.contains(l.mouse)) @intCast(@divTrunc(l.mouse[0] - r.x, r.h) + 1) else 0;
    }

    fn styles(l: *const Look, u: *interface.Ui, shell: *menus.Shell) void {
        const r = l.pill() orelse return;
        const radius = u.corner() + 1;
        u.canvas.round(r.inset(-1), radius + 1, interface.outline);
        u.canvas.round(r, radius, interface.panel);
        const hot = l.pillHit();
        for (menus.styles, 0..) |c, i| {
            const own: Rect = .{ .x = r.x + r.h * @as(i32, @intCast(i)), .y = r.y, .w = r.h, .h = r.h };
            const on = l.style == i;
            u.note(c.name, own);
            if (hot == i + 1) shell.explain(u, own, c.name, c.keys, true);
            if (on or hot == i + 1) u.canvas.round(own, radius, if (on) interface.accent else interface.hovered);
            u.canvas.icon(c.icon, own.inset(@intFromFloat(l.text * 0.27)), if (on) interface.on_accent else interface.text_color);
        }
    }

    // ---- la bola de ejes

    fn ball(l: *const Look) ?struct { F2, f32 } {
        if (!l.turns) return null;
        const radius = l.text * 2.5;
        const s = l.size();
        if (s[0] < radius * 5 or s[1] < radius * 4) return null;
        const x: f32 = @floatFromInt(l.area.x + l.area.w);
        const y: f32 = @floatFromInt(l.area.y);
        return .{ .{ x - radius * 1.25, y + radius * 1.25 + l.text * 2.1 }, radius };
    }

    const Tip = struct { at: F2, depth: f32, which: u32 };

    /// Las seis puntas, de detrás a delante.
    fn tips(l: *const Look, center: F2, radius: f32) [6]Tip {
        var out: [6]Tip = undefined;
        for (&out, 0..) |*t, i| {
            const way = axes[i / 2] * splat(if (i % 2 == 0) 1 else -1);
            const by = radius * 0.76;
            t.* = .{
                .at = .{ center[0] + m.dot(way, l.camera.right) * by, center[1] - m.dot(way, l.camera.up) * by },
                .depth = m.dot(way, l.camera.forward),
                .which = @intCast(i),
            };
        }
        std.mem.sort(Tip, &out, {}, struct {
            fn before(_: void, a: Tip, b: Tip) bool {
                return a.depth > b.depth;
            }
        }.before);
        return out;
    }

    /// 0 fuera, 1 sobre la bola y a partir de 2 las puntas: X, -X, Y, -Y, Z, -Z.
    fn ballHit(l: *const Look) u32 {
        const center, const radius = l.ball() orelse return 0;
        const mouse = l.cursor();
        const all = l.tips(center, radius);
        for (0..6) |i| {
            const t = all[5 - i];
            if (std.math.hypot(mouse[0] - t.at[0], mouse[1] - t.at[1]) < l.text * 0.52) return t.which + 2;
        }
        return @intFromBool(std.math.hypot(mouse[0] - center[0], mouse[1] - center[1]) < radius * 1.1);
    }

    fn compass(l: *const Look, u: *interface.Ui) void {
        const center, const radius = l.ball() orelse return;
        const c = u.canvas;
        const hot = l.ballHit();
        c.wash(center, center, radius * 2.2, if (hot > 0) 0xFFFFFF else 0, if (hot > 0) 38 else 26);
        for (l.tips(center, radius)) |t| {
            const axis = t.which / 2;
            const on = hot == t.which + 2;
            const color = interface.axis_colors[axis];
            const big = l.text * 0.5;
            if (t.which % 2 == 1) {
                c.disc(t.at, big * 0.9, if (on) lit else color);
                c.disc(t.at, big * 0.9 - 1.5, darker(color));
                continue;
            }
            c.stroke(center, t.at, l.text * 0.13, color);
            c.disc(t.at, big, if (on) lit else color);
            const name = "XYZ"[axis..][0..1];
            const x: i32 = @intFromFloat(@round(t.at[0]));
            const y: i32 = @intFromFloat(@round(t.at[1] - l.text * 0.5));
            _ = c.write(&u.font, x - @divTrunc(u.font.width(name), 2), y, x + 99, name, 0x15171A);
        }
    }
};

fn darker(color: u32) u32 {
    return color >> 1 & 0x7F7F7F;
}

fn square(c: Canvas, at: F2, half: f32, color: u32) void {
    const side: i32 = @intFromFloat(@round(half * 2));
    c.round(.{ .x = @intFromFloat(@round(at[0] - half)), .y = @intFromFloat(@round(at[1] - half)), .w = side, .h = side }, 2, color);
}

fn circle(c: Canvas, center: F2, radius: f32, width: f32, color: u32) void {
    const parts = 64;
    var last = F2{ center[0] + radius, center[1] };
    for (1..parts + 1) |i| {
        const turn = @as(f32, @floatFromInt(i)) * (std.math.tau / @as(f32, parts));
        const next = F2{ center[0] + @cos(turn) * radius, center[1] + @sin(turn) * radius };
        c.stroke(last, next, width, color);
        last = next;
    }
}

/// Desde dónde se mira, si es de frente a un eje.
fn standpoint(forward: V) []const u8 {
    const names = [_][2][]const u8{ .{ "Izquierda", "Derecha" }, .{ "Abajo", "Arriba" }, .{ "Detrás", "Frente" } };
    for (names, 0..) |pair, i| if (@abs(forward[i]) > 0.99999) return pair[@intFromBool(forward[i] < 0)];
    return "";
}

export fn edilpir_gizmo_hit(l: *const Look) u32 {
    return l.hit();
}

/// Qué manera de ver la escena hay bajo el ratón, desde 1.
export fn edilpir_style_hit(l: *const Look) u32 {
    return l.pillHit();
}

export fn edilpir_ball_hit(l: *const Look) u32 {
    return l.ballHit();
}

/// `name` es lo elegido y `what`, lo que se está haciendo, si es algo.
export fn edilpir_view_overlay(u: *interface.Ui, l: *const Look, shell: *menus.Shell, name: *const bars.Text, figures: *const bars.Text, what: *const bars.Text) void {
    const whole = u.canvas.clip;
    defer u.canvas.clip = whole;
    u.canvas.clip = whole.cut(l.area);
    if (l.handle != .none) l.handles(u.canvas);
    l.compass(u);
    l.styles(u, shell);
    const text: i32 = @intCast(u.font.height);
    var r: Rect = .{ .x = l.area.x + @divTrunc(text * 2, 3), .y = l.area.y + @divTrunc(text, 2), .w = l.area.w, .h = text + 4 };
    var room: [64]u8 = undefined;
    const side = standpoint(l.camera.forward);
    const flat = m.isFlat(l.camera.tan_half_fov);
    const seen = if (side.len == 0) (if (flat) "Ortográfica" else "Perspectiva") else std.fmt.bufPrint(&room, "{s} · {s}", .{ side, if (flat) "ortográfica" else "perspectiva" }) catch side;
    for ([_][]const u8{ seen, name.slice(), figures.slice(), what.slice() }, [_]u32{ 0xE4E6EA, 0xC9CCD3, 0xA9AEB8, lit }) |words, color| {
        if (words.len == 0) continue;
        const pad = @divTrunc(text, 3);
        u.canvas.veil(.{ .x = r.x, .y = r.y, .w = u.font.width(words) + pad * 2, .h = r.h }, u.corner(), 0x101216, 130);
        u.label(.{ .x = r.x + pad, .y = r.y, .w = r.w - pad, .h = r.h }, words, color);
        r.y += r.h + 2;
    }
}

/// Cómo va la partida. Coincide con `Board` en `crates/app/src/editor/play.rs`.
const Board = extern struct {
    /// Lo que se ve aún de la explicación de las teclas, y del último daño, de 0 a 1.
    seen: f32,
    hurt: f32,
    paused: bool,
    won: bool,
    found: u32,
    total: u32,
    points: f32,
    seconds: f32,
    falls: u32,
    /// Es un juego exportado: no hay editor al que volver.
    alone: bool,
    /// Lo que dice un script, y los segundos que le quedan.
    said: bars.Text,
    left: f32,
};

/// Lo que se lee mientras se juega: cómo se maneja, que se va quitando, el marcador, la
/// pausa y el final.
export fn edilpir_play_overlay(u: *interface.Ui, r: *const Rect, b: *const Board, figures: *const bars.Text) void {
    const seen = b.seen;
    const text: i32 = @intCast(u.font.height);
    const c = u.canvas;
    if (figures.slice().len > 0) {
        const w = u.font.width(figures.slice()) + text;
        c.veil(.{ .x = r.x + text, .y = r.y + text, .w = w, .h = text + 8 }, u.corner(), 0x101216, 130);
        u.label(.{ .x = r.x + text + @divTrunc(text, 2), .y = r.y + text, .w = w, .h = text + 8 }, figures.slice(), 0xC9CCD3);
    }
    const Hint = struct { []const u8, []const u8 };
    const hints = [_]Hint{ .{ "W A S D", "andar" }, .{ "Ratón", "mirar" }, .{ "Espacio", "saltar" }, .{ "Mayús", "correr" }, .{ "Rueda", "distancia" }, .{ "Esc", "salir" } };
    var wide: i32 = text;
    for (hints) |h| wide += u.font.width(h[0]) + u.font.width(h[1]) + text * 2 + 8;
    if (seen > 0 and wide <= r.w) {
        const h = text + 18;
        // En el último segundo se va por abajo.
        const gone: i32 = @intFromFloat(@as(f32, @floatFromInt(h + text)) * (1 - @min(seen, 1)));
        var at: Rect = .{ .x = r.x + @divTrunc(r.w - wide, 2), .y = r.y + r.h - h - text + gone, .w = wide, .h = h };
        c.veil(at, u.corner() * 2, 0x101216, 170);
        at.x += text;
        for (hints) |hint| {
            const w = u.font.width(hint[0]) + 12;
            const key: Rect = .{ .x = at.x, .y = at.y + 6, .w = w, .h = h - 12 };
            c.round(key, u.corner(), 0x3A3F4A);
            u.label(.{ .x = key.x + 6, .y = key.y, .w = w, .h = key.h }, hint[0], 0xF2F3F5);
            u.label(.{ .x = key.x + w + 6, .y = key.y, .w = r.w, .h = key.h }, hint[1], 0xC9CCD3);
            at.x += w + 6 + u.font.width(hint[1]) + text;
        }
    }
    if (b.left > 0 and b.said.slice().len > 0) {
        // En el último medio segundo se apaga.
        const words = b.said.slice();
        const w = @min(u.font.width(words) + text * 2, r.w);
        const box: Rect = .{ .x = r.x + @divTrunc(r.w - w, 2), .y = r.y + text * 4, .w = w, .h = text + 16 };
        const part = @min(b.left * 2, 1);
        c.veil(box, u.corner() * 2, 0x101216, @intFromFloat(200 * part));
        if (part > 0.4) u.label(.{ .x = box.x + text, .y = box.y, .w = w - text, .h = box.h }, words, 0xFFFFFF);
    }
    if (b.hurt > 0) c.shade(r.*, 0xC01818, @intFromFloat(130 * @min(b.hurt, 1)));
    var rooms: [3][96]u8 = undefined;
    const whole: u32 = std.math.lossyCast(u32, b.seconds);
    const clock = bars.print(&rooms[0], "{d}:{d:0>2}", .{ whole / 60, whole % 60 });
    const points: u32 = std.math.lossyCast(u32, b.points);
    // Con un punto por cosa, contarlo dos veces sobra.
    const score = if (points == b.found) "" else bars.print(&rooms[1], " · {d} puntos", .{points});
    if (b.total > 0 or b.won) {
        const count = bars.print(&rooms[2], "{d} de {d}{s}", .{ b.found, b.total, score });
        const h = text + 16;
        const w = u.font.width(count) + u.font.width(clock) + text * 5;
        const box: Rect = .{ .x = r.x + @divTrunc(r.w - w, 2), .y = r.y + text, .w = w, .h = h };
        c.veil(box, h, 0x101216, 170);
        c.icon(.star, .{ .x = box.x + text, .y = box.y + 8, .w = text, .h = text }, 0xFFC83C);
        u.label(.{ .x = box.x + text * 2 + 8, .y = box.y, .w = w, .h = h }, count, 0xFFFFFF);
        u.label(.{ .x = box.x + w - text - u.font.width(clock), .y = box.y, .w = w, .h = h }, clock, 0xC9CCD3);
    }
    if (b.paused or b.won) {
        if (b.paused) c.shade(r.*, 0x000000, 110);
        const falls = if (b.falls == 0) "sin caer ni una vez" else if (b.falls == 1) "con una caída" else bars.print(&rooms[1], "con {d} caídas", .{b.falls});
        const words = [_][]const u8{
            if (b.paused) "En pausa" else bars.print(&rooms[2], "¡Conseguido en {s}, {s}!", .{ clock, falls }),
            if (b.paused) (if (b.alone) "Pulsa con el ratón para seguir, o Esc para salir" else "Pulsa con el ratón para seguir, o Esc para volver al editor") else if (b.alone) "R para jugar otra vez, Esc para salir" else "R para jugar otra vez, Esc para volver al editor",
        };
        const w = @min(@max(u.font.width(words[0]), u.font.width(words[1])) + text * 3, r.w);
        const box: Rect = .{ .x = r.x + @divTrunc(r.w - w, 2), .y = r.y + @divTrunc(r.h - text * 5, 2), .w = w, .h = text * 5 };
        c.veil(box, u.corner() * 2, 0x101216, 225);
        for (words, 0..) |line, i| {
            const own = u.font.width(line);
            u.label(.{ .x = box.x + @divTrunc(w - own, 2), .y = box.y + text + @as(i32, @intCast(i)) * text * 2 - 4, .w = own + 2, .h = text + 8 }, line, if (i == 0) 0xFFFFFF else 0xC9CCD3);
        }
    }
}

test "se agarra cada flecha donde se ve y la bola dice hacia dónde mirar" {
    var l: Look = .{
        .camera = .{ .eye = .{ 3, 2, 5 }, .right = undefined, .up = undefined, .forward = undefined, .tan_half_fov = 0.414, .near = 0.01 },
        .area = .{ .x = 44, .y = 32, .w = 900, .h = 700 },
        .pivot = .{ 0, 0, 0 },
        .handle = .move,
        .text = 17,
        .mouse = .{ 0, 0 },
    };
    const eye: V = l.camera.eye;
    const forward = -eye / splat(m.length(eye));
    const side = m.cross(forward, .{ 0, 1, 0 });
    const right = side / splat(m.length(side));
    l.camera.forward = forward;
    l.camera.right = right;
    l.camera.up = m.cross(right, forward);
    for ([_]menus.Handle{ .move, .scale }) |handle| for (0..3) |axis| {
        l.handle = handle;
        const end = l.arrow(axis).?[1];
        l.mouse = .{ @intFromFloat(end[0]), @intFromFloat(end[1]) };
        try std.testing.expectEqual(axis + 1, l.hit());
    };
    const center = l.put(l.pivot).?;
    l.mouse = .{ @intFromFloat(center[0]), @intFromFloat(center[1]) };
    try std.testing.expectEqual(4, l.hit());
    l.handle = .rotate;
    try std.testing.expectEqual(0, l.hit());
    l.mouse[0] += @intFromFloat(l.long() * 1.18);
    try std.testing.expectEqual(4, l.hit());
    const at, const radius = l.ball().?;
    for (l.tips(at, radius)) |t| {
        l.mouse = .{ @intFromFloat(@round(t.at[0])), @intFromFloat(@round(t.at[1])) };
        if (t.depth < 0) try std.testing.expectEqual(t.which + 2, l.ballHit());
    }
    // Con la cámara encima no se dibuja nada fuera ni se agarra nada.
    l.pivot = l.camera.eye;
    try std.testing.expectEqual(0, l.hit());
}
