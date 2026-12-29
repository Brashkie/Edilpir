//! El panel de la derecha: la lista de objetos y las páginas de lo elegido.
//!
//! Enseña el documento tal como está y no lo toca. Los controles cambian una copia de
//! los valores, que sale en `Edit` con lo que ha cambiado; quien llama la aplica con su
//! historial. Las estructuras coinciden con las de `crates/app/src/editor/panels.rs`.

const std = @import("std");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const document = @import("scene.zig");
const view = @import("view.zig");
const menus = @import("menus.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Rows = bars.Rows;
const Given = bars.Given;
const Object = document.Object;
const dim = interface.dim;
const lossy = std.math.lossyCast;
const none = bars.none;
const print = bars.print;

/// Anchos entre los que se puede dejar el panel, en alturas de letra.
const narrowest = 12;
const widest = 40;
/// Con menos vértices una tela apenas se puede doblar.
const fine = 100;
/// Tamaños entre los que se puede cambiar un trozo de la imagen.
const smallest = 1e-4;
const largest = 1e4;

const unwraps = [4][]const u8{ "Caja", "Trozos", "Cilindro", "Esfera" };
const axes = [3][]const u8{ "X", "Y", "Z" };

// ------------------------------------------------------------- lo que coincide

const Page = enum(u32) { object, material, modifiers, physics, world };

/// Lo que recuerda el panel.
const State = extern struct {
    page: Page,
    /// Primer objeto de la lista, y lo mismo con decimales.
    scroll: u32,
    exact: f32,
    map: Map,
    /// Pasos de rueda sin aplicar.
    wheel: f32,
    /// Ancho del panel y alto de la lista, en alturas de letra.
    width: f32,
    list: f32,
    /// Lo que se ha desplazado la página, y lo que mide entera.
    offset: f32,
    tall: f32,
    /// Un bit por cada sección plegada.
    closed: u32,
    /// Objeto activo y nombre que se cambia, la última vez que se ha dibujado.
    last: u32,
    named: u32,
};

/// Partes de las páginas que se pueden plegar.
const Section = enum(u5) {
    place,
    look,
    surface,
    pattern,
    maps,
    mirror,
    smooth,
    copies,
    result,
    kind,
    body,
    held,
    bake,
    sun,
    sky,
    forces,
    brush,
    map,
    spread,
    round,
    thick,
    bend,
    ring,
    bumps,
    solids,

    fn words(s: Section) []const u8 {
        return switch (s) {
            .place => "Transformación",
            .look => "Aspecto",
            .surface => "Superficie",
            .pattern => "Dibujo",
            .maps => "Mapas",
            .mirror => "Espejo",
            .smooth => "Suavizado",
            .copies => "Repetición",
            .result => "Resultado",
            .kind => "Comportamiento",
            .body => "Cuerpo",
            .held => "Sujeción",
            .bake => "Simulación",
            .sun => "Sol",
            .sky => "Cielo",
            .forces => "Fuerzas",
            .brush => "Pincel",
            .map => "Sobre la imagen",
            .spread => "Repartir la imagen",
            .round => "Redondear esquinas",
            .thick => "Grosor",
            .bend => "Torcer, afinar y doblar",
            .ring => "Corona",
            .bumps => "Relieve",
            .solids => "Sólidos",
        };
    }
};

/// Lo que no está en el documento. Solo hace falta lo de la página abierta.
const Known = extern struct {
    /// Objetos elegidos que existen.
    selected: usize,
    /// De la malla de partida y de la que se ve.
    vertices: usize,
    triangles: usize,
    shown: usize,
    /// Piezas que lo cortan sin aplicar.
    cutters: usize,
    /// Nombres de las imágenes de relieve, rugosidad y metal.
    maps: [3]bars.Text,
    /// Vértices que sujetan una tela.
    pinned: usize,
    simulation: enum(u32) { idle, done, busy, failed },
    /// Fotogramas calculados, o qué ha fallado.
    ready: u32,
    wrong: bars.Text,
    /// Caras elegidas, y si la malla tiene UV.
    faces: usize,
    has_uvs: bool,
    /// Lo que ocupan en la imagen, y sus lados.
    low: [2]f32,
    high: [2]f32,
    lines: ?[*]const [2][2]f32,
    line_count: usize,
    /// La imagen y sus reducciones, si se usa.
    levels: ?[*]const Level,
    level_count: usize,
};

const Level = extern struct { width: usize, height: usize, pixels: [*]const u32 };

/// Valores cambiados. Cada uno vale si está su marca; sin ella es válido, pero no
/// significa nada.
const Edit = extern struct {
    act: bars.Act = .{},
    /// Objeto pulsado en la lista, y si se suma a los demás.
    pick: bool = false,
    add: bool = false,
    picked: u32 = 0,

    object: bool = false,
    smooth: bool = false,
    /// Imagen que hay que quitar, o `none`.
    remove: u32 = none,
    transform: [9]f32 = @splat(0),
    material: document.Material = std.mem.zeroes(document.Material),
    physics: document.Physics = std.mem.zeroes(document.Physics),

    modify: bool = false,
    modifiers: document.Modifiers = std.mem.zeroes(document.Modifiers),

    sky: bool = false,
    world: document.World = std.mem.zeroes(document.World),

    turn: bool = false,
    turned: [3]f32 = @splat(0),

    /// Llevar lo elegido de la imagen a otro sitio, tamaño y giro.
    place: bool = false,
    aspect: f32 = 1,
    from: [2]f32 = @splat(0),
    to: [2]f32 = @splat(0),
    stretch: [2]f32 = @splat(0),
    degrees: f32 = 0,
};

// --------------------------------------------------------- la imagen con las caras

/// Cuadro del panel que muestra la imagen con las caras encima.
const Map = extern struct {
    /// Dónde está; vacío si no se muestra.
    rect: Rect,
    /// Pasos de rueda sin aplicar.
    wheel: f32,
    center: [2]f32,
    /// Píxeles que mide la imagen a lo ancho y a lo alto.
    scale: [2]f32,

    const line_color = 0xFFA028;

    fn place(p: *const Map, uv: [2]f32) [2]f32 {
        const r = p.rect;
        return .{
            float(r.x) + float(r.w) * 0.5 + (uv[0] - p.center[0]) * p.scale[0],
            float(r.y) + float(r.h) * 0.5 - (uv[1] - p.center[1]) * p.scale[1],
        };
    }

    /// Encuadra la imagen entera y las caras.
    fn frame(p: *Map, low: [2]f32, high: [2]f32, aspect: f32) void {
        const shape = [2]f32{ @min(aspect, 1), @min(1 / aspect, 1) };
        var span: f32 = 0;
        for (0..2) |i| {
            const lo = @min(low[i], 0);
            const hi = @max(high[i], 1);
            p.center[i] = (lo + hi) * 0.5;
            span = @max(span, (hi - lo) * shape[i]);
        }
        for (&p.scale, shape) |*s, k| s.* = k * float(p.rect.w) / (span * 1.06);
    }

    fn draw(p: *const Map, c: interface.Canvas, levels: []const Level) void {
        const r = p.rect;
        // La reducción que más se acerca a un punto por píxel, o la menor.
        var level: ?Level = null;
        for (levels) |l| {
            level = l;
            if (@as(f32, @floatFromInt(l.width)) <= p.scale[0] * 1.5) break;
        }
        const in = r.cut(c.clip);
        var y = in.y;
        while (y < in.y + in.h) : (y += 1) {
            const v = p.center[1] - (float(y - r.y) + 0.5 - float(r.h) * 0.5) / p.scale[1];
            const t = 1 - (v - @floor(v));
            var x = in.x;
            while (x < in.x + in.w) : (x += 1) {
                const u = p.center[0] + (float(x - r.x) + 0.5 - float(r.w) * 0.5) / p.scale[0];
                const s = u - @floor(u);
                const color: u32 = if (level) |l| texel: {
                    const column = @min(lossy(usize, s * @as(f32, @floatFromInt(l.width))), l.width - 1);
                    const row = @min(lossy(usize, t * @as(f32, @floatFromInt(l.height))), l.height - 1);
                    // De bytes R, G, B a 0xRRGGBB.
                    break :texel @byteSwap(l.pixels[row * l.width + column]) >> 8;
                } else if ((lossy(u32, s * 8) + lossy(u32, t * 8)) % 2 == 0) 0x565A64 else 0x454952;
                const inside = u >= 0 and u < 1 and v >= 0 and v < 1;
                c.pixels[@as(usize, @intCast(y)) * c.width + @as(usize, @intCast(x))] = if (inside) color else color >> 2 & 0x3F3F3F;
            }
        }
        const corners = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
        for (corners, 0..) |corner, i| p.line(c, corner, corners[(i + 1) % 4], interface.text_color);
    }

    fn line(p: *const Map, c: interface.Canvas, a: [2]f32, b: [2]f32, color: u32) void {
        interface.edilpir_ui_line(&c, &p.rect, &p.place(a), &p.place(b), color);
    }
};

fn float(x: i32) f32 {
    return @floatFromInt(x);
}

// --------------------------------------------------------------------- páginas

const Panel = struct {
    u: *Ui,
    g: *const Given,
    known: *const Known,
    shell: *menus.Shell,
    state: *State,
    rows: Rows,
    edit: *Edit,

    fn title(p: *Panel, words: []const u8) void {
        p.u.label(p.rows.next(), words, dim);
    }
    fn button(p: *Panel, name: []const u8, on: bool) bool {
        return p.u.button(p.rows.next(), name, on);
    }
    fn ask(p: *Panel, name: []const u8, order: bars.Order, value: u32) void {
        if (p.button(name, false)) p.edit.act.ask(order, value);
    }
    fn flip(p: *Panel, name: []const u8, value: *bool) bool {
        const hit = p.button(name, value.*);
        if (hit) value.* = !value.*;
        return hit;
    }
    /// Deslizador entre dos valores.
    fn slide(p: *Panel, name: []const u8, value: *f32, low: f32, high: f32) bool {
        return p.u.number(p.rows.next(), name, value, 0, .{ low, high }, false);
    }
    /// Un ángulo, que se guarda en radianes y se enseña en grados.
    fn angle(p: *Panel, r: Rect, name: []const u8, value: *f32, speed: f32, range: ?[2]f32) bool {
        var degrees = value.* * degrees_per_radian;
        const changed = p.u.number(r, name, &degrees, speed, range, false);
        if (changed) value.* = degrees * (std.math.pi / 180.0);
        return changed;
    }
    /// Tres números en una fila.
    fn three(p: *Panel, names: [3][]const u8, values: *[3]f32, speed: f32, range: ?[2]f32) bool {
        var changed = false;
        for (p.rows.split(3), names, values, 0..) |r, name, *v, i| {
            changed = p.u.number(r, name, v, speed, range, false) or changed;
            if (names[0].ptr == axes[0].ptr) p.mark(r, i);
        }
        return changed;
    }
    /// El color de un eje en el borde de su campo.
    fn mark(p: *Panel, r: Rect, axis: usize) void {
        p.u.canvas.fill(.{ .x = r.x, .y = r.y + 3, .w = 2, .h = r.h - 6 }, interface.axis_colors[axis]);
    }
    /// Botones de los que uno está elegido. Devuelve cuál se ha pulsado.
    fn choice(p: *Panel, comptime n: comptime_int, names: [n][]const u8, chosen: u32) ?u32 {
        var hit: ?u32 = null;
        for (p.rows.split(n), names, 0..) |r, name, i| if (p.u.button(r, name, chosen == i)) {
            hit = @intCast(i);
        };
        return hit;
    }

    /// Los objetos de la escena.
    fn list(p: *Panel, r: Rect) void {
        const u = p.u;
        const all = p.g.document.scene.objects.slice();
        const chosen = p.g.document.history.selection.items;
        const text: i32 = @intCast(u.font.height);
        const step = p.rows.h + 1;
        var room: [64]u8 = undefined;
        const top: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = p.rows.h };
        const count = if (p.known.selected < 2)
            print(&room, "{d} {s}", .{ all.len, if (all.len == 1) "objeto" else "objetos" })
        else
            print(&room, "{d} de {d} elegidos", .{ p.known.selected, all.len });
        const w = u.font.width(count);
        u.label(.{ .x = r.x + 4, .y = r.y, .w = r.w - w - 12, .h = top.h }, "Escena", interface.text_color);
        u.label(.{ .x = @max(r.x + r.w - w - 4, r.x), .y = r.y, .w = w + 4, .h = top.h }, count, dim);

        const box: Rect = .{ .x = r.x, .y = r.y + top.h + 1, .w = r.w, .h = @max(r.h - top.h - 1, 0) };
        u.canvas.round(box, u.corner(), interface.back);
        const seen: usize = @intCast(@max(@divTrunc(box.h - 2, step), 1));
        const most = all.len -| seen;
        const active = document.edilpir_document_active(p.g.document);
        if (active != p.state.last or p.shell.naming != none and p.shell.naming != p.state.named) {
            // Lo que se acaba de elegir en la vista tiene que verse en la lista.
            const wanted = if (p.shell.naming != none) p.shell.naming else active;
            if (p.g.document.scene.find(wanted)) |i| {
                if (i < p.state.scroll) p.state.scroll = @intCast(i);
                if (i >= p.state.scroll + seen) p.state.scroll = @intCast(i + 1 - seen);
            }
        }
        p.state.last = active;
        p.state.named = p.shell.naming;
        if (u.over(box)) {
            const by: i64 = lossy(i64, @round(-p.state.wheel * 3));
            p.state.scroll = @intCast(std.math.clamp(@as(i64, p.state.scroll) + by, 0, @as(i64, @intCast(most))));
            p.state.wheel = 0;
        }
        p.state.scroll = @intCast(@min(p.state.scroll, most));
        const bar: i32 = if (most > 0) @divTrunc(text, 2) else 0;
        const first = p.state.scroll;
        // La barra lleva la cuenta con decimales para no perder los arrastres cortos.
        const exact = if (@round(p.state.exact) == @as(f32, @floatFromInt(first))) p.state.exact else @as(f32, @floatFromInt(first));
        p.state.exact = u.scroll(.{ .x = box.x + box.w - bar, .y = box.y + 1, .w = bar, .h = box.h - 2 }, exact, @floatFromInt(seen), @floatFromInt(all.len));
        p.state.scroll = @min(lossy(u32, @round(p.state.exact)), lossy(u32, most));

        var y = box.y + 1;
        for (all[first..@min(first + seen, all.len)], first..) |o, i| {
            const row: Rect = .{ .x = box.x + 1, .y = y, .w = box.w - bar - 2, .h = step };
            y += step;
            const on = std.mem.indexOfScalar(u32, chosen, o.id) != null;
            const eye: Rect = .{ .x = row.x + row.w - step, .y = row.y, .w = step, .h = step };
            const hover = u.hot(row);
            const color: u32 = if (on) (if (o.id == active) interface.accent else darker(interface.accent)) else if (hover) interface.control else if (i % 2 == 1) 0x23252A else interface.back;
            u.canvas.round(row, u.corner(), color);
            const ink: u32 = if (o.hidden) dim else interface.text_color;
            const icon: interface.Icon = if (o.bones.len > 0) .bone else if (o.material.emission > 0) .light else if (o.physics.kind != 0) .physics else .cube;
            u.canvas.icon(icon, .{ .x = row.x + 4, .y = row.y + @divTrunc(step - text, 2) + 1, .w = text - 2, .h = text - 2 }, ink);
            const name: Rect = .{ .x = row.x + text + 6, .y = row.y, .w = row.w - text - step - 8, .h = step };
            var tag: [48]u8 = undefined;
            u.note(print(&tag, "objeto {d}", .{i}), name);
            if (p.shell.naming == o.id) {
                u.entry(name, p.shell.words.slice(), "Nombre");
                p.shell.pointer = 3;
                continue;
            }
            u.label(name, o.name.slice(), ink);
            if (o.hidden or hover) {
                u.note(print(&tag, "ojo {d}", .{i}), eye);
                p.shell.explain(u, eye, if (o.hidden) "Mostrar" else "Ocultar", "", true);
                u.canvas.icon(if (o.hidden) .eye_off else .eye, eye.inset(@divTrunc(step - text + 2, 2)), if (u.hot(eye)) 0xFFFFFF else ink);
                if (u.hot(eye) and u.input.pressed) {
                    p.edit.act.ask(.show, o.id);
                    continue;
                }
            }
            if (!hover or !u.input.pressed) continue;
            if (u.input.twice and !u.input.fine) {
                p.edit.act.ask(.rename, o.id);
            } else {
                p.edit.pick = true;
                p.edit.add = u.input.fine;
                p.edit.picked = o.id;
            }
        }
    }

    /// Las páginas, en una columna de dibujos.
    fn tabs(p: *Panel, x: i32, top: i32, side: i32) void {
        const First = struct { []const u8, interface.Icon };
        const first: First = switch (p.g.mode) {
            .object => .{ "Propiedades", .cube },
            .edit => .{ "UV", .uv },
            .sculpt => .{ "Pincel", .brush },
            .skeleton => .{ "Huesos", .bone },
        };
        var r: Rect = .{ .x = x, .y = top, .w = side, .h = side };
        for ([_]First{ first, .{ "Material", .material }, .{ "Modificadores", .wrench }, .{ "Física", .physics }, .{ "Mundo", .world } }, 0..) |t, i| {
            p.shell.explain(p.u, r, t[0], "", true);
            if (p.u.picture(r, t[1], t[0], @intFromEnum(p.state.page) == i) and @intFromEnum(p.state.page) != i) {
                p.state.page = @enumFromInt(i);
                p.state.offset = 0;
            }
            r.y += side + 2;
        }
    }

    /// Cabecera que pliega lo que viene debajo. Devuelve si está desplegado.
    fn section(p: *Panel, which: Section) bool {
        const bit = @as(u32, 1) << @intFromEnum(which);
        const name = which.words();
        const r = p.rows.next();
        const u = p.u;
        var tag: [48]u8 = undefined;
        u.note(print(&tag, "sección {s}", .{name}), r);
        const hover = u.hot(r);
        if (hover and u.input.pressed) p.state.closed ^= bit;
        const open = p.state.closed & bit == 0;
        u.canvas.round(r, u.corner(), if (hover) interface.control else interface.header);
        const text: i32 = @intCast(u.font.height);
        u.canvas.icon(if (open) .down else .right, .{ .x = r.x + 4, .y = r.y + @divTrunc(r.h - text, 2) + 2, .w = text - 4, .h = text - 4 }, dim);
        u.label(.{ .x = r.x + text + 5, .y = r.y, .w = r.w - text - 5, .h = r.h }, name, interface.text_color);
        return open;
    }

    // ---- objeto

    fn place(p: *Panel, o: *const Object) bool {
        const e = p.edit;
        var changed = false;
        if (p.section(.place)) {
            p.title("Posición");
            changed = p.three(axes, e.transform[0..3], 0.02, null);
            p.title("Rotación (grados)");
            for (p.rows.split(3), axes, e.transform[3..6], 0..) |r, name, *v, i| {
                changed = p.angle(r, name, v, 0.5, null) or changed;
                p.mark(r, i);
            }
            p.title("Escala");
            for (p.rows.split(3), axes, e.transform[6..9], 0..) |r, name, *v, i| {
                if (p.u.number(r, name, v, 0.01, null, false)) {
                    v.* = view.validScale(v.*);
                    changed = true;
                }
                p.mark(r, i);
            }
        }
        if (p.section(.look)) {
            changed = p.flip("Normales suaves (render)", &e.smooth) or changed;
            if (p.button("Oculto", o.hidden)) e.act.ask(.show, o.id);
            var room: [80]u8 = undefined;
            p.title(print(&room, "{d} vértices · {d} triángulos", .{ p.known.vertices, p.known.shown }));
        }
        return changed;
    }

    // ---- material

    fn material(p: *Panel, o: *const Object) bool {
        const m = &p.edit.material;
        const act = &p.edit.act;
        const colors = [2]f32{ 0, 1 };
        var changed = false;
        if (p.section(.surface)) changed = p.surface(m, colors);
        if (p.section(.pattern)) changed = p.pattern(o, m, act, colors) or changed;
        if (!p.section(.maps)) return changed;
        for ([_][]const u8{ "Relieve", "Rugosidad", "Metal" }, o.maps, p.known.maps, 0..) |name, map, file, i| {
            const cells = p.rows.split(3);
            p.u.label(cells[0], name, interface.text_color);
            if (p.u.button(cells[1], if (map != 0) file.slice() else "Cargar", map != 0)) act.ask(.texture, @intCast(i + 1));
            if (map != 0 and p.u.button(cells[2], "Quitar", false)) {
                p.edit.remove = @intCast(i);
                changed = true;
            }
        }
        if (o.maps[0] != 0 and p.edit.remove != 0) changed = p.slide("Fuerza del relieve", &m.relief, -4, 4) or changed;
        return changed;
    }

    fn surface(p: *Panel, m: *document.Material, colors: [2]f32) bool {
        const line = p.rows.next();
        p.u.label(line, "Color", dim);
        var swatch: u32 = 0;
        for (m.color) |c| swatch = swatch << 8 | lossy(u32, @sqrt(std.math.clamp(c, 0, 1)) * 255);
        const third = @divTrunc(line.w, 3);
        p.u.canvas.round(.{ .x = line.x + third, .y = line.y, .w = line.w - third, .h = line.h }, p.u.corner(), swatch);
        var changed = p.three(.{ "R", "V", "A" }, &m.color, 0, colors);
        changed = p.slide("Metal", &m.metallic, 0, 1) or changed;
        changed = p.slide("Rugosidad", &m.roughness, 0, 1) or changed;
        changed = p.slide("Emisión", &m.emission, 0, 100) or changed;
        changed = p.slide("Vidrio", &m.glass, 0, 1) or changed;
        if (m.glass > 0) changed = p.slide("Refracción", &m.ior, 1, 2.5) or changed;
        return changed;
    }

    fn pattern(p: *Panel, o: *const Object, m: *document.Material, act: *bars.Act, colors: [2]f32) bool {
        var changed = false;
        const image = 3;
        if (p.choice(4, .{ "Liso", "Cuadros", "Ruido", "Imagen" }, m.pattern)) |new| {
            // Volver a pulsarla sirve para cambiar de imagen.
            if (new == image and (m.pattern == image or o.texture == 0)) {
                act.ask(.texture, 0);
            } else {
                m.pattern = new;
                changed = true;
            }
        }
        const mapped = for (o.maps) |map| {
            if (map != 0) break true;
        } else false;
        if (m.pattern != 0 or mapped) {
            changed = p.u.number(p.rows.next(), "Repeticiones", &m.pattern_scale, 0.02, null, false) or changed;
            const cells = p.rows.split(3);
            p.u.label(cells[0], "Colocar", dim);
            if (p.u.button(cells[1], "Por ejes", !m.mapped) and m.mapped) {
                m.mapped = false;
                changed = true;
            }
            if (p.u.button(cells[2], "Por UV", m.mapped) and !m.mapped) act.ask(.map_by_uv, 0);
            if (m.mapped) if (p.choice(4, unwraps, none)) |how| act.ask(.unwrap_object, how);
        }
        if (m.pattern == 1 or m.pattern == 2) changed = p.three(.{ "R2", "V2", "A2" }, &m.second, 0, colors) or changed;

        return changed;
    }

    // ---- modificadores

    fn modifiers(p: *Panel, o: *const Object) void {
        const e = p.edit;
        const m = &e.modifiers;
        if (p.g.document.scene.find(o.link.with)) |i| {
            if (p.section(.solids)) {
                var room: [96]u8 = undefined;
                p.title(print(&room, "Pieza de «{s}»", .{p.g.document.scene.objects.slice()[i].name.slice()}));
                if (p.choice(3, .{ "Unir", "Restar", "Común" }, o.link.how)) |how| e.act.ask(.relink, how);
                p.ask("Soltar", .unlink, 0);
            }
        }
        if (p.known.cutters > 0 and p.section(.solids)) {
            var room: [64]u8 = undefined;
            p.title(print(&room, "Piezas que lo cambian: {d}", .{p.known.cutters}));
            p.ask("Aplicar los sólidos", .apply_links, 0);
        }
        if (p.section(.mirror)) for (p.rows.split(3), axes, &m.mirror) |r, name, *on| if (p.u.button(r, name, on.*)) {
            on.* = !on.*;
        };
        if (p.section(.round)) {
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Ancho", &m.round, 0.005, .{ 0, 1000 }, false);
            _ = p.u.whole(r[1], "Tramos", &m.steps, .{ 1, 8 }, 0);
        }
        if (p.section(.smooth)) if (p.choice(4, .{ "No", "1", "2", "3" }, m.smooth)) |level| {
            m.smooth = level;
            e.smooth = e.smooth or level > 0;
        };
        if (p.section(.bumps)) {
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Alto", &m.bumps, 0.005, .{ -1000, 1000 }, false);
            _ = p.u.number(r[1], "Ancho", &m.grain, 0.01, .{ 0.001, 1000 }, false);
        }
        if (p.section(.thick)) _ = p.u.number(p.rows.next(), "Hacia dentro", &m.thick, 0.005, .{ -1000, 1000 }, false);
        if (p.section(.bend)) {
            if (p.choice(3, axes, m.axis)) |axis| m.axis = axis;
            const r = p.rows.split(2);
            _ = p.angle(r[0], "Giro", &m.twist, 1, .{ -3600, 3600 });
            _ = p.u.number(r[1], "Afinar", &m.taper, 0.01, .{ -0.99, 0.99 }, false);
            const s = p.rows.split(2);
            _ = p.angle(s[0], "Doblar", &m.bend, 1, .{ -3600, 3600 });
            _ = p.angle(s[1], "Hacia", &m.lean, 1, .{ -360, 360 });
        }
        if (p.section(.copies)) {
            _ = p.u.whole(p.rows.next(), "Ejemplares", &m.count, .{ 1, 50 }, 0);
            _ = p.three(axes, &m.offset, 0.02, null);
        }
        if (p.section(.ring)) {
            const r = p.rows.split(2);
            _ = p.u.whole(r[0], "Copias", &m.ring, .{ 1, 100 }, 0);
            _ = p.u.number(r[1], "Radio", &m.radius, 0.02, null, false);
        }
        e.modify = !std.meta.eql(m.*, o.modifiers);
        if (o.modifiers.active() and p.section(.result)) {
            var room: [64]u8 = undefined;
            p.title(print(&room, "{d} -> {d} triángulos", .{ p.known.triangles, p.known.shown }));
            p.ask("Aplicar a la malla", .apply_modifiers, 0);
        }
    }

    // ---- física

    const nothing = 0;
    const cloth = 1;
    const solid = 2;
    const wall = 3;

    /// Valores normales para lo que es: peso, rozamiento, rebote, estirarse, doblarse,
    /// aire, separación y presión.
    fn body(kind: u32) document.Physics {
        return .{ .kind = kind, .values = .{ if (kind == cloth) 0.3 else 1, 0.5, 0, 0, 0.2, 1, 0.005, 0 } };
    }

    fn physics(p: *Panel) bool {
        const b = &p.edit.physics;
        const act = &p.edit.act;
        var changed = false;
        const main = p.section(.kind);
        if (main) if (p.choice(4, .{ "Nada", "Tela", "Rígido", "Fijo" }, b.kind)) |kind| if (kind != b.kind) {
            b.* = body(kind);
            changed = true;
        };
        if (main) p.title(switch (b.kind) {
            nothing => "No participa en la simulación",
            cloth => "Cuelga, se dobla y choca",
            solid => "Cae y choca sin deformarse",
            else => "Los demás chocan con él",
        });
        if (b.kind == nothing) return changed;
        const weight, const friction, const bounce, const stretch, const bend, const air, const apart, const pressure = .{ &b.values[0], &b.values[1], &b.values[2], &b.values[3], &b.values[4], &b.values[5], &b.values[6], &b.values[7] };
        if (p.section(.body)) {
            if (b.kind == cloth) changed = p.u.number(p.rows.next(), "Peso (kg/m²)", weight, 0.01, .{ 0.01, 50 }, false) or changed;
            if (b.kind == solid) changed = p.u.number(p.rows.next(), "Peso (kg)", weight, 0.02, .{ 0.001, 100_000 }, false) or changed;
            changed = p.slide("Rozamiento", friction, 0, 1) or changed;
            if (b.kind == cloth) {
                changed = p.slide("Elasticidad", stretch, 0, 1) or changed;
                changed = p.slide("Rigidez al doblar", bend, 0, 1) or changed;
                changed = p.slide("Fuerza del aire", air, 0, 10) or changed;
                changed = p.slide("Aire dentro", pressure, 0, 3) or changed;
            } else changed = p.slide("Rebote", bounce, 0, 1) or changed;
            changed = p.slide("Separación", apart, 0, 1) or changed;
        }

        var room: [96]u8 = undefined;
        if (b.kind == cloth and p.section(.held)) {
            p.title(print(&room, "Sujeta por {d} vértices", .{p.known.pinned}));
            if (p.choice(3, .{ "Por arriba", "Selección", "Soltar" }, none)) |i| {
                act.ask(([3]bars.Order{ .pin_top, .pin_chosen, .unpin })[i], 0);
            }
            if (p.known.vertices < fine) {
                p.title("Tiene pocos vértices para doblarse:");
                p.title("subdivide la malla en modo edición");
            }
        }
        // Lo que se ha calculado ya no es de lo que se enseña.
        if (changed or b.kind == wall or !p.section(.bake)) return changed;
        p.title(switch (p.known.simulation) {
            .idle => "Espacio: ponerla en marcha",
            .done => print(&room, "Calculada: {d} fotogramas", .{p.known.ready}),
            .busy => print(&room, "Calculando: {d} de {d}", .{ p.known.ready, p.g.document.scene.timeline.end + 1 }),
            .failed => p.known.wrong.slice(),
        });
        p.ask(if (b.kind == solid) "Convertir en claves" else "Dejar la malla como se ve", .keep_physics, 0);
        return false;
    }

    // ---- mundo

    fn world(p: *Panel) bool {
        const w = &p.edit.world;
        var changed = false;
        if (p.section(.sun)) {
            changed = p.angle(p.rows.next(), "Giro del sol", &w.sun[0], 0, .{ -180, 180 });
            changed = p.angle(p.rows.next(), "Altura del sol", &w.sun[1], 0, .{ 0, 90 }) or changed;
            changed = p.slide("Luz del sol", &w.sun[2], 0, 10) or changed;
        }
        if (p.section(.sky)) {
            changed = p.slide("Luz del cielo", &w.sky_strength, 0, 3) or changed;
            if (p.choice(2, .{ "Liso", "Atmósfera" }, w.sky)) |sky| if (w.sky != sky) {
                w.sky = sky;
                changed = true;
            };
            if (w.sky == 1) changed = p.slide("Bruma", &w.haze, 0, 10) or changed;
        }
        if (p.section(.forces)) {
            changed = p.slide("Gravedad", &w.gravity, -20, 20) or changed;
            changed = p.slide("Viento (m/s)", &w.wind, 0, 40) or changed;
            if (w.wind > 0) changed = p.angle(p.rows.next(), "Hacia dónde sopla", &w.wind_azimuth, 0, .{ -180, 180 }) or changed;
        }
        return changed;
    }

    // ---- escultura y huesos

    fn size(p: *Panel, brush: *bars.Brush) void {
        _ = p.slide("Tamaño", &brush.size, 5, 400);
    }

    fn sculpt(p: *Panel, brush: *bars.Brush) void {
        p.title(menus.brushes[@min(brush.kind, menus.brushes.len - 1)].name);
        p.size(brush);
        const grab = 2;
        if (brush.kind != grab) _ = p.slide("Fuerza", &brush.strength, 0, 1);
        _ = p.flip("Simetría en X", &brush.mirror);
        if (p.button("Detalle dinámico", brush.dynamic)) p.edit.act.ask(.dynamic, 0);
        if (brush.dynamic) {
            _ = p.slide("Detalle", &brush.detail, 3, 60);
            _ = p.flip("Unir lo pequeño", &brush.simplify);
        }
    }

    fn skeleton(p: *Panel, o: *const Object, brush: *bars.Brush, joints: *bars.Joints) void {
        const bones = o.bones.slice();
        const chosen = if (p.g.bone < bones.len) p.g.bone else none;
        var room: [160]u8 = undefined;
        const name = if (chosen == none) "Ninguno elegido" else bones[chosen].name.slice();
        p.title(print(&room, "{s} · {d} en total", .{ name, bones.len }));
        switch (p.g.task) {
            .build => _ = p.flip("Simetría en X", &joints.mirror),
            .pose => {
                _ = p.u.whole(p.rows.next(), "Huesos que se doblan", &joints.chain, .{ 1, 16 }, 0);
                if (chosen == none) return;
                p.title("Rotación (grados)");
                p.edit.turned = bones[chosen].turn;
                for (p.rows.split(3), axes, &p.edit.turned) |r, axis, *v| if (p.angle(r, axis, v, 0.5, null)) {
                    p.edit.turn = true;
                };
            },
            .paint => {
                var number = if (chosen == none) 0 else chosen + 1;
                // Con uno no hay nada que elegir.
                if (bones.len > 1 and p.u.whole(p.rows.next(), "Hueso", &number, .{ 1, @intCast(bones.len) }, 0)) {
                    p.edit.act.ask(.bone, number - 1);
                }
                p.size(brush);
                _ = p.slide("Fuerza", &joints.strength, 0, 1);
                _ = p.flip("Simetría en X", &joints.mirror);
                p.title(if (o.painted != 0) "Pesos: retocados" else "Pesos: automáticos");
                p.ask("Reparto automático", .forget_weights, 0);
                p.title("Azul: no lo mueve · Rojo: del todo");
            },
        }
    }

    // ---- UV

    fn uvs(p: *Panel) void {
        const known = p.known;
        const e = p.edit;
        if (!known.has_uvs) {
            p.title("La malla no tiene coordenadas UV");
            return p.ask("Crear coordenadas UV", .create_uvs, 0);
        }
        var room: [48]u8 = undefined;
        p.title(switch (known.faces) {
            0 => "UV de toda la malla",
            1 => "UV de una cara",
            else => |n| print(&room, "UV de {d} caras", .{n}),
        });
        const map = &p.state.map;
        map.rect = p.rows.next();
        const top = map.rect.y;
        while (map.rect.h < map.rect.w) {
            const last = p.rows.next();
            map.rect.h = last.y + last.h - top;
        }
        const levels = if (known.levels) |l| l[0..known.level_count] else &.{};
        const aspect = if (levels.len > 0) @as(f32, @floatFromInt(levels[0].width)) / @as(f32, @floatFromInt(levels[0].height)) else 1;
        const lo = known.low;
        const hi = known.high;
        // El encuadre no cambia a medio arrastre: el ratón perdería el sitio.
        if (!p.u.input.busy) map.frame(lo, hi, aspect);
        const speed: f32 = if (!p.u.hold(map.rect)) 0 else if (p.u.input.fine) 0.1 else 1;
        map.draw(p.u.canvas, levels);
        if (known.lines) |l| for (l[0..known.line_count]) |ends| map.line(p.u.canvas, ends[0], ends[1], Map.line_color);

        const center = [2]f32{ (lo[0] + hi[0]) * 0.5, (lo[1] + hi[1]) * 0.5 };
        const own = [2]f32{ hi[0] - lo[0], hi[1] - lo[1] };
        const drag = p.u.input.drag;
        var to = [2]f32{ center[0] + drag[0] * speed / map.scale[0], center[1] - drag[1] * speed / map.scale[1] };
        const zoom: f32 = @floatCast(std.math.pow(f64, @as(f32, 1.1), map.wheel));
        map.wheel = 0;
        var wanted = [2]f32{ own[0] * zoom, own[1] * zoom };
        for ([_][2][]const u8{ .{ "U", "V" }, .{ "Ancho", "Alto" } }, [_]*[2]f32{ &to, &wanted }) |names, values| {
            for (p.rows.split(2), names, values) |r, name, *v| _ = p.u.number(r, name, v, 0.005, null, false);
        }
        const turns = p.rows.split(2);
        _ = p.u.number(turns[0], "Giro", &e.degrees, 0.5, null, false);
        if (p.u.button(turns[1], "Girar 90°", false)) e.degrees = 90;
        for (&e.stretch, own, wanted) |*s, was, want| {
            const valid = was > 1e-9 and want != was;
            s.* = if (valid) std.math.clamp(@abs(want), smallest, largest) / was else 1;
        }
        for (&e.to, to) |*t, want| t.* = std.math.clamp(want, -largest, largest);
        e.from = center;
        e.aspect = aspect;
        e.place = !std.meta.eql(e.to, center) or !std.meta.eql(e.stretch, .{ 1, 1 }) or e.degrees != 0;

        if (!p.section(.spread)) return;
        if (p.choice(4, unwraps, none)) |how| e.act.ask(.unwrap, how);
        const last = p.rows.split(2);
        if (p.u.button(last[0], "Desde la vista", false)) e.act.ask(.uvs_from_view, 0);
        if (p.u.button(last[1], "Encajar", false)) e.act.ask(.fit_uvs, 0);
    }

    fn scope(p: *Panel, own: u64) void {
        p.u.next = .{ .scope = own };
    }

    /// La página abierta. Cada una tiene sus propios controles, y cada objeto también.
    fn page(p: *Panel, brush: *bars.Brush, joints: *bars.Joints) void {
        const e = p.edit;
        const which = p.state.page;
        if (which == .world) {
            p.scope(0);
            e.sky = p.world();
            return;
        }
        const id = document.edilpir_document_active(p.g.document);
        const i = p.g.document.scene.find(id) orelse {
            p.title("Selecciona un objeto");
            // El pincel es siempre el mismo.
            if (which == .object and p.g.mode == .sculpt) {
                p.scope(1 << 42);
                p.sculpt(brush);
            }
            return;
        };
        const o = p.g.document.scene.objects.slice()[i];
        e.transform = o.transform;
        e.smooth = o.smooth;
        e.material = o.material;
        e.physics = o.physics;
        e.modifiers = o.modifiers;
        p.title(o.name.slice());
        if (which == .object) switch (p.g.mode) {
            .object => {},
            .edit => {
                p.scope(1 << 40 | @as(u64, id));
                return p.uvs();
            },
            .sculpt => {
                p.scope(1 << 42);
                return p.sculpt(brush);
            },
            .skeleton => {
                p.scope(1 << 43 | @as(u64, id));
                return p.skeleton(o, brush, joints);
            },
        };
        p.scope((@as(u64, id) + 1) * 8 + @intFromEnum(which));
        switch (which) {
            .object => e.object = p.place(o),
            .material => e.object = p.material(o),
            .modifiers => p.modifiers(o),
            .physics => e.object = p.physics(),
            .world => unreachable,
        }
    }
};

const degrees_per_radian = 57.2957795130823208767981548141051703;

fn darker(color: u32) u32 {
    return (color >> 1 & 0x7F7F7F) + (color >> 3 & 0x1F1F1F);
}

export fn edilpir_side_panel(u: *Ui, r: *const Rect, g: *const Given, known: *const Known, shell: *menus.Shell, state: *State, brush: *bars.Brush, joints: *bars.Joints, edit: *Edit) void {
    edit.* = .{ .world = g.document.scene.world };
    state.map.rect = std.mem.zeroes(Rect);
    const whole = u.canvas.clip;
    defer u.canvas.clip = whole;
    u.canvas.clip = whole.cut(r.*);
    u.canvas.fill(r.*, interface.panel);
    const text: i32 = @intCast(u.font.height);
    const em: f32 = @floatFromInt(@max(text, 1));
    // Los bordes que se arrastran: el del panel y el de la lista.
    const grip = g.gap + 1;
    const edge: Rect = .{ .x = r.x, .y = r.y, .w = grip, .h = r.h };
    u.note("borde", edge);
    if (u.hold(edge)) {
        state.width = std.math.clamp(state.width - u.input.drag[0] / em, narrowest, widest);
        shell.pointer = 1;
    } else if (u.hot(edge)) shell.pointer = 1;

    const h = text + g.gap;
    const x = r.x + grip;
    const w = @max(r.w - grip - g.gap, 0);
    const tall: i32 = @intFromFloat(std.math.clamp(state.list * em, 0, @max(@as(f32, @floatFromInt(r.h)) - em * 8, em * 3)));
    const between: Rect = .{ .x = x, .y = r.y + g.gap + tall, .w = w, .h = g.gap * 2 };
    u.note("borde de la lista", between);
    if (u.hold(between)) {
        state.list = std.math.clamp(state.list + u.input.drag[1] / em, 3, 60);
        shell.pointer = 2;
    } else if (u.hot(between)) shell.pointer = 2;
    u.canvas.fill(.{ .x = r.x, .y = between.y + g.gap - 1, .w = r.w, .h = 1 }, interface.outline);

    const column = text + g.gap * 2;
    var p: Panel = .{
        .u = u,
        .g = g,
        .known = known,
        .shell = shell,
        .state = state,
        .edit = edit,
        .rows = .{ .x = x, .y = 0, .w = w, .h = h, .step = h + @divTrunc(g.gap, 2), .gap = g.gap },
    };
    p.list(.{ .x = x, .y = r.y + g.gap, .w = w, .h = tall });
    const top = between.y + between.h;
    p.tabs(x, top, column);

    // La página, con lo que no cabe fuera de la vista.
    const page: Rect = .{ .x = x + column + g.gap, .y = top, .w = @max(w - column - g.gap, 0), .h = @max(r.y + r.h - top - 2, 0) };
    if (u.over(page) or u.over(.{ .x = x, .y = top, .w = column, .h = page.h })) state.offset -= state.wheel * em * 3;
    state.wheel = 0;
    const seen: f32 = @floatFromInt(page.h);
    const bar = @divTrunc(text, 2);
    const over = state.tall > seen;
    u.next = .{ .scope = 1 << 44 };
    state.offset = u.scroll(.{ .x = r.x + r.w - bar, .y = page.y, .w = if (over) bar else 0, .h = page.h }, state.offset, seen, if (over) state.tall else 0);
    u.canvas.clip = u.canvas.clip.cut(page);
    const from = page.y - @as(i32, @intFromFloat(@round(state.offset)));
    p.rows.x = page.x;
    p.rows.y = from;
    p.rows.w = @max(page.w - (if (over) bar - g.gap + 2 else 0), 0);
    p.page(brush, joints);
    state.tall = @floatFromInt(p.rows.y - from + g.gap);
}
