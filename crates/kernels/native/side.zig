//! El panel de la derecha: la lista de objetos y las páginas de lo elegido.
//!
//! Enseña el documento tal como está y no lo toca. Los controles cambian una copia de
//! los valores, que sale en `Edit` con lo que ha cambiado; quien llama la aplica con su
//! historial. Las estructuras coinciden con las de `crates/app/src/editor/panels.rs`.

const std = @import("std");
const memory = @import("memory.zig");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const document = @import("scene.zig");
const view = @import("view.zig");
const menus = @import("menus.zig");
const shelf = @import("shelf.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Rows = bars.Rows;
const Given = bars.Given;
const Object = document.Object;
const Hair = @import("hair.zig").Hair;
const swarms = @import("swarm.zig");
const Swarm = swarms.Swarm;
const repeats = @import("clones.zig");
const Clones = repeats.Clones;
const Letters = @import("letters.zig").Letters;
const Curve = @import("knots.zig").Curve;
const Track = @import("track.zig").Track;
const Knot = @import("knots.zig").Knot;
const Lens = @import("lens.zig").Lens;
const shatter = @import("shatter.zig");
const Breaking = shatter.Breaking;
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

const Page = enum(u32) { object, material, modifiers, clones, hair, particles, physics, play, world };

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
    closed: u64,
    /// Objeto activo y nombre que se cambia, la última vez que se ha dibujado.
    last: u32,
    named: u32,
    /// Cómo se rompe un objeto, y si los pedazos aguantan hasta que algo les da.
    breaking: Breaking,
    held: bool,
    /// De cada cien triángulos, cuántos quedan al reducir; y cuadrados a lo largo al rehacer.
    keep: u32,
    cells: u32,
    /// Punto elegido de una curva, o `none`.
    knot: u32,
    /// Los que tienen plegados a sus hijos, con uno de más; cero es un sitio libre.
    folded: [32]u32,
    /// El que se arrastra por la lista, con uno de más, y dónde se agarró.
    grabbed: u32,
    grabbed_at: [2]i32,

    fn isFolded(s: *const State, id: u32) bool {
        return std.mem.indexOfScalar(u32, &s.folded, id + 1) != null;
    }

    fn fold(s: *State, id: u32) void {
        if (std.mem.indexOfScalar(u32, &s.folded, id + 1)) |i| {
            s.folded[i] = 0;
        } else {
            // Si no caben más, se despliega el más antiguo.
            const i = std.mem.indexOfScalar(u32, &s.folded, 0) orelse blk: {
                std.mem.copyForwards(u32, s.folded[0..31], s.folded[1..]);
                break :blk 31;
            };
            s.folded[i] = id + 1;
        }
    }
};

/// Una fila de la lista de objetos: cuál es, a cuántos pasos está de la raíz y si tiene hijos.
const Leaf = struct { index: u32, depth: u32 = 0, kids: bool = false };

/// Los objetos en orden de árbol, sin lo plegado. Nulo si nadie depende de nadie.
fn tree(scene: anytype, state: *const State) ?[]Leaf {
    const all = scene.objects.slice();
    for (all) |o| {
        if (o.family.parent != none) break;
    } else return null;
    const a = memory.a;
    // Por objeto, su primer hijo y su siguiente hermano.
    const links = memory.must(a.alloc([2]u32, all.len));
    defer a.free(links);
    @memset(links, .{ none, none });
    var root: u32 = none;
    var i = all.len;
    while (i > 0) {
        i -= 1;
        const first = if (scene.above(i)) |up| &links[up][0] else &root;
        links[i][1] = first.*;
        first.* = @intCast(i);
    }
    var out: std.ArrayListUnmanaged(Leaf) = .empty;
    memory.must(out.ensureTotalCapacity(a, all.len));
    // Cada nivel, por dónde va.
    var way: std.ArrayListUnmanaged(u32) = .empty;
    defer way.deinit(a);
    memory.must(way.append(a, root));
    while (way.items.len > 0) {
        const at = way.items[way.items.len - 1];
        if (at == none) {
            _ = way.pop();
            continue;
        }
        const child, const next = links[at];
        way.items[way.items.len - 1] = next;
        out.appendAssumeCapacity(.{ .index = at, .depth = @intCast(way.items.len - 1), .kids = child != none });
        if (child != none and !state.isFolded(all[at].id)) memory.must(way.append(a, child));
    }
    return memory.must(out.toOwnedSlice(a));
}

/// Partes de las páginas que se pueden plegar.
const Section = enum(u6) {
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
    hair,
    combed,
    dyed,
    scalp,
    born,
    moving,
    looks,
    letters,
    spots,
    steps,
    chance,
    wave,
    entry,
    field,
    tint,
    lens,
    finish,
    shatter,
    curve,
    knots,
    ride,
    living,
    weather,
    role,
    script,
    behavior,
    mesh,
    elements,

    fn words(s: Section) []const u8 {
        return switch (s) {
            .role => "Al jugar",
            .script => "Script",
            .behavior => "Nodos",
            .mesh => "Rehacer la malla",
            .elements => "Elegir y arreglar",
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
            .hair => "Pelo",
            .combed => "Peinado",
            .dyed => "Color del pelo",
            .scalp => "Dónde crece",
            .born => "Nacimiento",
            .moving => "Movimiento",
            .looks => "Cómo se ven",
            .letters => "Texto",
            .spots => "Reparto",
            .steps => "Paso a paso",
            .chance => "Al azar",
            .wave => "Onda",
            .entry => "Aparición",
            .field => "Campo",
            .tint => "Color de las copias",
            .lens => "Enfoque de la cámara",
            .finish => "Acabado de la imagen",
            .shatter => "Romper en pedazos",
            .curve => "Curva",
            .knots => "Puntos",
            .ride => "Recorrerla",
            .living => "Animar el material",
            .weather => "Animar luz y cámara",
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
    /// Lo que hay que separar las copias para que no se toquen.
    span: f32,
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
    /// Una bola con el material de lo elegido, y lo que mide de lado.
    ball: ?[*]const u32,
    ball_side: i32,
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
    role: document.Role = .{},

    modify: bool = false,
    modifiers: document.Modifiers = std.mem.zeroes(document.Modifiers),

    comb: bool = false,
    hair: Hair = .{},

    flow: bool = false,
    swarm: Swarm = .{},

    crowd: bool = false,
    clones: Clones = .{},

    write: bool = false,
    letters: Letters = .{},

    trace: bool = false,
    curve: Curve = .{},
    knot: Knot = .{},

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
        p.u.label(p.rows.next(), words, interface.dim);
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
        const text: i32 = @intCast(u.font.height);
        const step = p.rows.h + 1;
        var room: [64]u8 = undefined;
        const top: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = p.rows.h };
        const count = if (p.known.selected < 2)
            print(&room, "{d} {s}", .{ all.len, if (all.len == 1) "objeto" else "objetos" })
        else
            print(&room, "{d} de {d} elegidos", .{ p.known.selected, all.len });
        const w = u.font.width(count);
        // El título es también donde se busca.
        const field: Rect = .{ .x = r.x, .y = r.y, .w = @max(r.w - w - 12, 0), .h = top.h };
        u.note("Buscar un objeto", field);
        p.shell.explain(u, field, "Buscar un objeto por su nombre", "", true);
        const part = p.shell.filter.slice();
        if (p.shell.filtering or part.len > 0) {
            u.entry(field, part, "Nombre");
            const clear: Rect = .{ .x = field.x + field.w - field.h, .y = field.y, .w = field.h, .h = field.h };
            if (u.picture(clear.inset(2), .close, "Dejar de buscar", false)) {
                p.shell.filter = .{};
                p.shell.filtering = false;
            }
        } else {
            const over = u.hot(field);
            if (over) u.canvas.round(field, u.corner(), interface.control);
            u.canvas.icon(.search, .{ .x = r.x + 4, .y = r.y + @divTrunc(top.h - text, 2) + 1, .w = text - 2, .h = text - 2 }, interface.dim);
            u.label(.{ .x = r.x + text + 8, .y = r.y, .w = field.w - text - 8, .h = top.h }, "Escena", interface.text_color);
            if (over and u.input.pressed) p.shell.filtering = true;
        }
        if (part.len > 0) return p.found(r, top, part);
        u.label(.{ .x = @max(r.x + r.w - w - 4, r.x), .y = r.y, .w = w + 4, .h = top.h }, count, interface.dim);

        const box: Rect = .{ .x = r.x, .y = r.y + top.h + 1, .w = r.w, .h = @max(r.h - top.h - 1, 0) };
        u.canvas.card(box, u.corner(), interface.back, interface.outline);
        const rows = tree(&p.g.document.scene, p.state);
        defer if (rows) |x| memory.a.free(x);
        const lines = if (rows) |x| x.len else all.len;
        const seen: usize = @intCast(@max(@divTrunc(box.h - 2, step), 1));
        const most = lines -| seen;
        const active = document.edilpir_document_active(p.g.document);
        if (active != p.state.last or p.shell.naming != none and p.shell.naming != p.state.named) {
            // Lo que se acaba de elegir en la vista tiene que verse en la lista.
            const wanted = if (p.shell.naming != none) p.shell.naming else active;
            if (p.g.document.scene.find(wanted)) |object| {
                const i = if (rows) |x| for (x, 0..) |leaf, i| {
                    if (leaf.index == object) break i;
                } else p.state.scroll else object;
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
        p.state.exact = u.scroll(.{ .x = box.x + box.w - bar, .y = box.y + 1, .w = bar, .h = box.h - 2 }, exact, @floatFromInt(seen), @floatFromInt(lines));
        p.state.scroll = @min(lossy(u32, @round(p.state.exact)), lossy(u32, most));

        const rest: Rect = .{ .x = box.x + 1, .y = box.y + 1, .w = box.w - bar - 2, .h = box.h - 2 };
        for (first..@min(first + seen, lines), 0..) |i, line| {
            const leaf: Leaf = if (rows) |x| x[i] else .{ .index = @intCast(i) };
            p.item(all[leaf.index], leaf, .{ .x = rest.x, .y = rest.y + @as(i32, @intCast(line)) * step, .w = rest.w, .h = step }, i, active);
        }

        // Arrastrar una fila a otra la cuelga de ella; a lo vacío, la suelta.
        const next = u.next;
        defer u.next = next;
        u.next = .{ .scope = 1 << 46 };
        const using = u.hold(rest);
        const mouse = u.input.mouse;
        const own = p.state.grabbed -% 1;
        if (!using or p.state.grabbed == 0) {
            p.state.grabbed = 0;
            return;
        }
        const from = p.state.grabbed_at;
        if (@abs(mouse[0] - from[0]) + @abs(mouse[1] - from[1]) < 8) return;
        const line: usize = @intCast(@max(@divFloor(mouse[1] - rest.y, step), 0));
        if (u.over(rest)) {
            const i = first + line;
            if (i < lines) {
                const target = all[if (rows) |x| x[i].index else i];
                if (target.id != own) {
                    const row: Rect = .{ .x = rest.x, .y = rest.y + @as(i32, @intCast(line)) * step, .w = rest.w, .h = step };
                    for ([_]Rect{
                        .{ .x = row.x, .y = row.y, .w = row.w, .h = 2 },
                        .{ .x = row.x, .y = row.y + row.h - 2, .w = row.w, .h = 2 },
                        .{ .x = row.x, .y = row.y, .w = 2, .h = row.h },
                        .{ .x = row.x + row.w - 2, .y = row.y, .w = 2, .h = row.h },
                    }) |edge| u.canvas.fill(edge, interface.accent);
                    if (u.input.released) p.edit.act.ask(.adopt, target.id);
                }
            } else if (u.input.released) p.edit.act.ask(.release, 0);
        }
        const o = all[p.g.document.scene.find(own) orelse return];
        const name = o.name.slice();
        const tag: Rect = .{ .x = mouse[0] + 12, .y = mouse[1] + 4, .w = u.font.width(name) + 12, .h = step };
        u.canvas.card(tag, u.corner(), interface.popup, interface.accent);
        u.label(.{ .x = tag.x + 6, .y = tag.y, .w = tag.w, .h = tag.h }, name, interface.text_color);
    }

    /// Los objetos con ese trozo en su nombre.
    fn found(p: *Panel, r: Rect, top: Rect, part: []const u8) void {
        const u = p.u;
        const step = p.rows.h + 1;
        const box: Rect = .{ .x = r.x, .y = r.y + top.h + 1, .w = r.w, .h = @max(r.h - top.h - 1, 0) };
        u.canvas.card(box, u.corner(), interface.back, interface.outline);
        const active = document.edilpir_document_active(p.g.document);
        var y = box.y + 1;
        for (p.g.document.scene.objects.slice(), 0..) |o, i| {
            if (!menus.has(o.name.slice(), part)) continue;
            if (y + step > box.y + box.h) return;
            p.item(o, .{ .index = @intCast(i) }, .{ .x = box.x + 1, .y = y, .w = box.w - 2, .h = step }, i, active);
            y += step;
        }
        if (y == box.y + 1) u.label(.{ .x = box.x + 6, .y = y, .w = box.w - 8, .h = step }, "Ninguno se llama así", interface.dim);
    }

    /// Una fila de la lista.
    fn item(p: *Panel, o: *const Object, leaf: Leaf, row: Rect, line: usize, active: u32) void {
        const i = leaf.index;
        const u = p.u;
        const text: i32 = @intCast(u.font.height);
        const step = row.h;
        {
            const on = std.mem.indexOfScalar(u32, p.g.document.history.selection.items, o.id) != null;
            const eye: Rect = .{ .x = row.x + row.w - step, .y = row.y, .w = step, .h = step };
            const hover = u.hot(row);
            const color: u32 = if (on) (if (o.id == active) interface.accent else interface.tinted) else if (hover) interface.control else if (line % 2 == 1) interface.stripe else interface.back;
            u.canvas.round(row, u.corner(), color);
            const ink: u32 = if (o.hidden) interface.dim else if (on) interface.on_accent else interface.text_color;
            // Cada nivel se mete un poco más; con muchos, dejan de meterse para que quepa el nombre.
            const inner = @divTrunc(text * 3, 4);
            var x = row.x + @min(@as(i32, @intCast(leaf.depth)) * inner, @divTrunc(row.w, 3));
            for (0..leaf.depth) |k| {
                const at = row.x + @as(i32, @intCast(k)) * inner + @divTrunc(text, 2) + 2;
                if (at < x) u.canvas.fill(.{ .x = at, .y = row.y, .w = 1, .h = step }, interface.outline);
            }
            if (leaf.kids or leaf.depth > 0) {
                const arrow: Rect = .{ .x = x, .y = row.y, .w = inner + 2, .h = step };
                if (leaf.kids) {
                    var branch: [32]u8 = undefined;
                    const closed = p.state.isFolded(o.id);
                    u.note(print(&branch, "rama {d}", .{i}), arrow);
                    u.canvas.icon(if (closed) .right else .down, .{ .x = x + 2, .y = row.y + @divTrunc(step - text, 2) + 3, .w = text - 5, .h = text - 5 }, ink);
                    if (u.hot(arrow) and u.input.pressed) {
                        p.state.fold(o.id);
                        return;
                    }
                }
                x += inner;
            }
            const icon: interface.Icon = if (leaf.kids and document.isHollow(o)) .folder else if (o.bones.len > 0) .bone else if (o.clones.len > 0) .clones else if (o.letters.len > 0) .letter else if (o.curve.len > 0) .curve else if (o.material.emission > 0) .light else if (o.physics.kind != 0) .physics else .cube;
            const tint: u32 = if (o.hidden or on) ink else switch (icon) {
                .folder => 0xB9C0CC,
                .light => 0xF2C14E,
                .bone => 0xC9A7F0,
                .clones, .curve, .letter => 0x7FC8A9,
                .physics => 0xE58A6B,
                else => 0xE09A4A,
            };
            u.canvas.icon(icon, .{ .x = x + 4, .y = row.y + @divTrunc(step - text, 2) + 1, .w = text - 2, .h = text - 2 }, tint);
            const name: Rect = .{ .x = x + text + 6, .y = row.y, .w = row.x + row.w - x - text - step - 8, .h = step };
            var tag: [48]u8 = undefined;
            u.note(print(&tag, "objeto {d}", .{i}), name);
            if (p.shell.naming == o.id) {
                u.entry(name, p.shell.words.slice(), "Nombre");
                p.shell.pointer = 3;
                return;
            }
            u.label(name, o.name.slice(), ink);
            {
                u.note(print(&tag, "ojo {d}", .{i}), eye);
                p.shell.explain(u, eye, if (o.hidden) "Mostrar" else "Ocultar", "", true);
                u.canvas.icon(if (o.hidden) .eye_off else .eye, eye.inset(@divTrunc(step - text + 2, 2)), if (u.hot(eye) or on) ink else interface.dim);
                if (u.hot(eye) and u.input.pressed) {
                    p.edit.act.ask(.show, o.id);
                    return;
                }
            }
            if (!hover or !u.input.pressed) return;
            if (u.input.twice and !u.input.fine) {
                p.edit.act.ask(.rename, o.id);
            } else {
                p.edit.pick = true;
                p.edit.add = u.input.fine;
                p.edit.picked = o.id;
                p.state.grabbed = o.id + 1;
                p.state.grabbed_at = u.input.mouse;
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
            .comb => .{ "Pincel", .brush },
        };
        var r: Rect = .{ .x = x, .y = top, .w = side, .h = side };
        for ([_]First{ first, .{ "Material", .material }, .{ "Modificadores", .wrench }, .{ "Clones", .clones }, .{ "Pelo", .hair }, .{ "Partículas", .particles }, .{ "Física", .physics }, .{ "Juego", .pad }, .{ "Mundo y cámara", .world } }, 0..) |t, i| {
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
        const bit = @as(u64, 1) << @intFromEnum(which);
        const name = which.words();
        const r = p.rows.next();
        const u = p.u;
        var tag: [48]u8 = undefined;
        u.note(print(&tag, "sección {s}", .{name}), r);
        const hover = u.hot(r);
        if (hover and u.input.pressed) p.state.closed ^= bit;
        const open = p.state.closed & bit == 0;
        u.canvas.round(r, u.corner(), if (hover) interface.hovered else interface.header);
        const text: i32 = @intCast(u.font.height);
        u.canvas.icon(if (open) .down else .right, .{ .x = r.x + 4, .y = r.y + @divTrunc(r.h - text, 2) + 2, .w = text - 4, .h = text - 4 }, interface.dim);
        u.label(.{ .x = r.x + text + 5, .y = r.y, .w = r.w - text - 5, .h = r.h }, name, interface.text_color);
        return open;
    }

    // ---- objeto

    fn written(p: *Panel, o: *const Object) void {
        if (o.letters.len == 0) return;
        const old = &o.letters.slice()[0];
        const l = &p.edit.letters;
        l.* = old.*;
        if (!p.section(.letters)) return;
        p.ask("Cambiar el texto", .rename, o.id);
        const r = p.rows.split(2);
        _ = p.u.number(r[0], "Letra", &l.size, 0.01, .{ 0.001, 1000 }, false);
        _ = p.u.number(r[1], "Grosor", &l.depth, 0.005, .{ 0, 1000 }, false);
        const s = p.rows.split(2);
        _ = p.u.number(s[0], "Separar", &l.gap, 0.005, .{ -0.5, 10 }, false);
        _ = p.u.number(s[1], "Bisel", &l.bevel, 0.0005, .{ 0, l.size * 0.03 }, false);
        _ = p.u.whole(p.rows.next(), "Finura de las curvas", &l.steps, .{ 1, 16 }, 0);
        p.edit.write = !std.meta.eql(l.*, old.*);
    }

    fn curved(p: *Panel, o: *const Object) void {
        if (o.curve.len == 0) return;
        const old = &o.curve.slice()[0];
        const knots = o.knots.slice();
        const c = &p.edit.curve;
        const u = p.u;
        c.* = old.*;
        if (p.section(.curve)) {
            inline for (.{ .{ "Tubo", "Cinta" }, .{ "Torno", "Perfil" } }, 0..) |names, row| {
                if (p.choice(2, names, c.kind -% @as(u32, row * 2))) |i| c.kind = @intCast(row * 2 + i);
            }
            if (c.kind != 3) {
                var closed = c.closed != 0;
                if (p.flip("Cerrada", &closed)) c.closed = @intFromBool(closed);
            }
            const r = p.rows.split(2);
            switch (c.kind) {
                0 => {
                    _ = u.number(r[0], "Radio", &c.radius, 0.002, .{ 0.0001, 10000 }, false);
                    _ = u.whole(r[1], "Lados", &c.sides, .{ 3, 128 }, 0.1);
                },
                1 => {
                    var wide = c.radius * 2;
                    if (u.number(r[0], "Ancho", &wide, 0.004, .{ 0.0002, 20000 }, false)) c.radius = wide / 2;
                    _ = u.number(r[1], "Grosor", &c.depth, 0.001, .{ 0, 10000 }, false);
                },
                2 => {
                    _ = u.number(r[0], "Giro", &c.angle, 0.5, .{ 1, 360 }, false);
                    _ = u.whole(r[1], "Lados", &c.sides, .{ 3, 128 }, 0.1);
                },
                else => {
                    _ = u.number(r[0], "Grosor", &c.depth, 0.004, .{ 0, 10000 }, false);
                    _ = u.number(r[1], "Bisel", &c.bevel, 0.001, .{ 0, 10000 }, false);
                },
            }
            if (c.kind < 2) _ = u.number(p.rows.next(), "Vueltas sobre sí misma", &c.twist, 0.01, .{ -100, 100 }, false);
            _ = u.whole(p.rows.next(), "Tramos entre puntos", &c.steps, .{ 1, 64 }, 0.05);
        }
        const k = &p.edit.knot;
        const chosen = p.state.knot < knots.len;
        if (chosen) k.* = knots[p.state.knot];
        const before = k.*;
        if (p.section(.knots)) {
            var room: [64]u8 = undefined;
            if (chosen) {
                p.title(print(&room, "Punto {d} de {d}", .{ p.state.knot + 1, knots.len }));
                _ = p.three(axes, &k.at, 0.01, null);
                if (c.kind < 2) _ = u.number(p.rows.next(), "Ancho aquí", &k.width, 0.005, .{ 0, 1000 }, false);
                var sharp = k.sharp != 0;
                if (p.flip("Hace esquina", &sharp)) k.sharp = @intFromBool(sharp);
            } else {
                p.title(print(&room, "{d} puntos: pulsa uno en la vista", .{knots.len}));
            }
            if (p.choice(2, .{ "Añadir", "Quitar" }, none)) |i| {
                p.edit.act.ask(if (i == 0) .add_knot else .remove_knot, 0);
            }
            if (p.choice(2, .{ "Todo suave", "Todo esquinas" }, none)) |i| p.edit.act.ask(.round_knots, i);
        }
        if (p.section(.ride)) {
            p.ask("Llevar lo elegido", .ride, 0);
            p.ask("Llevar la cámara", .ride_camera, 0);
        }
        p.edit.trace = !std.meta.eql(c.*, old.*) or !std.meta.eql(k.*, before);
    }

    // ---- clones

    /// Puntos de partida, para un objeto que mide `g`.
    fn recipe(which: u32, g: f32) Clones {
        const all = [3]f32{ g, g, g };
        return switch (which) {
            0 => .{ .counts = .{ 9, 6, 1 }, .gap = all, .tint = 2 },
            1 => .{ .counts = .{ 20, 1, 20 }, .gap = all, .wave = g * 0.8, .long = g * 9, .swell = 0.35, .tint = 1 },
            2 => .{ .way = 2, .counts = .{ 80, 1, 1 }, .gap = .{ g, g * 9, g }, .radius = g * 3.5, .laps = 4, .grow = 0.4, .tint = 1 },
            3 => .{ .counts = .{ 7, 7, 7 }, .gap = .{ g * 1.4, g * 1.4, g * 1.4 }, .shake = all, .spin = 3, .vary = 0.7, .tint = 2 },
            4 => .{ .counts = .{ 1, 24, 1 }, .gap = .{ g, g * 0.8, g }, .turn = .{ 0, 4.7, 0 }, .grow = 0.3, .tint = 1 },
            else => .{ .way = 1, .counts = .{ 18, 6, 1 }, .gap = .{ g, g * 0.8, g }, .radius = g * 4, .swell = 0.3, .long = g * 5, .vary = 0.2, .tint = 1 },
        };
    }

    /// El nombre de otro objeto, si existe.
    fn other(p: *Panel, id: u32) ?[]const u8 {
        const i = p.g.document.scene.find(id) orelse return null;
        return p.g.document.scene.objects.slice()[i].name.slice();
    }

    fn clones(p: *Panel, o: *const Object) void {
        const e = p.edit;
        const old = if (o.clones.len > 0) &o.clones.slice()[0] else {
            p.title("Este objeto no se repite");
            return p.ask("Repetir", .grow_clones, 0);
        };
        e.clones = old.*;
        const c = &e.clones;
        const part = [2]f32{ 0, 1 };
        inline for (.{ .{ "Muro", "Ola", "Hélice" }, .{ "Nube", "Torre", "Corro" } }, 0..) |names, row| {
            if (p.choice(3, names, none)) |i| {
                c.* = recipe(@intCast(row * 3 + i), p.known.span);
                c.start = old.start;
                c.end = old.end;
                c.onto = old.onto;
                c.field = old.field;
                c.reach = old.reach;
                c.push = old.push;
                c.size = old.size;
                c.twist = old.twist;
            }
        }
        var room: [96]u8 = undefined;
        if (p.section(.spots)) {
            if (p.choice(3, .{ "Reja", "Corona", "Espiral" }, c.way)) |way| c.way = way;
            if (p.choice(2, .{ "Encima", "Por una curva" }, c.way -% 3)) |i| e.act.ask(if (i == 0) .clone_onto else .clone_along, 0);
            switch (c.way) {
                0 => {
                    for (p.rows.split(3), axes, &c.counts, 0..) |r, name, *n, i| {
                        _ = p.u.whole(r, name, n, .{ 1, repeats.most }, 0.1);
                        p.mark(r, i);
                    }
                    p.title("Separación");
                    _ = p.three(axes, &c.gap, 0.02, null);
                },
                1 => {
                    const r = p.rows.split(2);
                    _ = p.u.whole(r[0], "En corro", &c.counts[0], .{ 1, repeats.most }, 0.1);
                    _ = p.u.whole(r[1], "Pisos", &c.counts[1], .{ 1, repeats.most }, 0.1);
                    const s = p.rows.split(2);
                    _ = p.u.number(s[0], "Radio", &c.radius, 0.02, .{ 0, 10_000 }, false);
                    _ = p.u.number(s[1], "Alto", &c.gap[1], 0.02, null, false);
                },
                2 => {
                    const r = p.rows.split(2);
                    _ = p.u.whole(r[0], "Copias", &c.counts[0], .{ 1, repeats.most }, 0.3);
                    _ = p.u.number(r[1], "Vueltas", &c.laps, 0.02, null, false);
                    const s = p.rows.split(2);
                    _ = p.u.number(s[0], "Radio", &c.radius, 0.02, .{ 0, 10_000 }, false);
                    _ = p.u.number(s[1], "Alto", &c.gap[1], 0.02, null, false);
                },
                else => {
                    p.title(if (p.other(c.onto)) |name| print(&room, "{s} «{s}»", .{ if (c.way == 3) "Sobre" else "Por", name }) else "Ese objeto ya no está");
                    const r = p.rows.split(2);
                    _ = p.u.whole(r[0], "Copias", &c.counts[0], .{ 1, repeats.most }, 1);
                    _ = p.u.number(r[1], "Levantar", &c.gap[1], 0.005, null, false);
                    if (c.way == 4) _ = p.u.number(p.rows.next(), "Avanzan (m/s)", &c.laps, 0.01, null, false);
                },
            }
            _ = p.u.whole(p.rows.next(), "Otro azar", &c.seed, .{ 0, 9999 }, 0.05);
        }
        if (p.section(.steps)) {
            p.title("Giro hasta la última (grados)");
            for (p.rows.split(3), axes, &c.turn, 0..) |r, name, *v, i| {
                _ = p.angle(r, name, v, 1, null);
                p.mark(r, i);
            }
            _ = p.slide("Tamaño de la última", &c.grow, 0, 3);
        }
        if (p.section(.chance)) {
            p.title("Moverse");
            _ = p.three(axes, &c.shake, 0.01, null);
            const r = p.rows.split(2);
            _ = p.angle(r[0], "Girar", &c.spin, 1, .{ 0, 180 });
            _ = p.u.number(r[1], "Encoger", &c.vary, 0, part, false);
        }
        if (p.section(.wave)) {
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Subir", &c.wave, 0.01, null, false);
            _ = p.u.number(r[1], "Crecer", &c.swell, 0, .{ 0, 2 }, false);
            const s = p.rows.split(2);
            _ = p.u.number(s[0], "Largo", &c.long, 0.02, .{ 0.001, 100_000 }, false);
            _ = p.u.number(s[1], "Rapidez", &c.pace, 0.01, null, false);
        }
        if (p.section(.entry)) {
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Desde", &c.from, 0.5, null, false);
            _ = p.u.number(r[1], "Hasta", &c.to, 0.5, null, false);
            p.title(if (c.from == c.to) "Están desde el principio" else "Van saliendo entre esos fotogramas");
        }
        if (p.section(.field)) {
            if (p.other(c.field)) |name| {
                p.title(print(&room, "Las cambia «{s}» al acercarse", .{name}));
                _ = p.u.number(p.rows.next(), "Alcance", &c.reach, 0.02, .{ 0.001, 100_000 }, false);
                const r = p.rows.split(2);
                _ = p.u.number(r[0], "Apartar", &c.push, 0.01, null, false);
                _ = p.u.number(r[1], "Tamaño", &c.size, 0, .{ 0, 3 }, false);
                _ = p.angle(p.rows.next(), "Girar cerca", &c.twist, 1, null);
                if (p.button("Quitar el campo", false)) c.field = none;
            } else p.ask("Usar otro objeto", .clone_field, 0);
        }
        if (p.section(.tint)) {
            if (p.choice(4, .{ "Propio", "Paso", "Azar", "Campo" }, c.tint)) |i| c.tint = i;
            if (c.tint != 0) {
                _ = p.three(.{ "R", "V", "A" }, &c.start, 0, part);
                _ = p.three(.{ "R2", "V2", "A2" }, &c.end, 0, part);
            }
        }
        c.* = c.clean();
        e.crowd = !std.meta.eql(c.*, old.*);
        p.title(print(&room, "{d} copias · {d} triángulos", .{ c.total(), @as(u64, c.total()) * p.known.shown }));
        p.ask("Convertir en objetos", .free_clones, 0);
        p.ask("No repetir", .stop_clones, 0);
    }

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
            changed = p.flip("Normales suaves", &e.smooth) or changed;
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
        if (p.known.ball) |pixels| {
            // A su lado, lo que se hace con el material entero.
            const side = p.known.ball_side;
            const top = p.rows.y;
            const box: Rect = .{ .x = p.rows.x, .y = top, .w = p.rows.w, .h = side + p.rows.gap };
            p.u.canvas.card(box, p.u.corner() + 1, interface.back, interface.outline);
            shelf.ball(p.u.canvas, pixels, side, box.x + p.rows.gap, top + @divTrunc(p.rows.gap, 2));
            const left = box.x + side + p.rows.gap * 3;
            const w = box.x + box.w - left - p.rows.gap * 2;
            if (w > p.rows.h * 3) {
                const y = top + @divTrunc(box.h - p.rows.step * 2, 2);
                if (p.u.button(.{ .x = left, .y = y, .w = w, .h = p.rows.h }, "Biblioteca", p.g.shelf)) act.ask(.shelf, 0);
                if (p.u.button(.{ .x = left, .y = y + p.rows.step, .w = w, .h = p.rows.h }, "Nodos", p.g.nodes == 1)) act.ask(.nodes, 0);
            }
            p.rows.y += box.h + p.rows.gap;
        }
        if (p.section(.surface)) changed = p.surface(m, colors);
        if (p.section(.pattern)) changed = p.pattern(o, m, act, colors) or changed;
        if (p.section(.maps)) changed = p.pictures(o, m, act) or changed;
        if (p.section(.living)) p.alive(o.tints, "Clave del material", .key_material, .stop_material);
        return changed;
    }

    /// Claves de algo que no es el sitio de un objeto.
    fn alive(p: *Panel, keys: Track, name: []const u8, set: bars.Order, stop: bars.Order) void {
        var room: [64]u8 = undefined;
        if (keys.count() > 0) p.title(print(&room, "{d} claves; cambiarlo aquí pone otra", .{keys.count()}));
        p.ask(name, set, 0);
        if (keys.count() > 0) p.ask("Quitar todas", stop, 0);
    }

    fn pictures(p: *Panel, o: *const Object, m: *document.Material, act: *bars.Act) bool {
        var changed = false;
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
        p.u.label(line, "Color", interface.dim);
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
            p.u.label(cells[0], "Colocar", interface.dim);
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
        if (p.section(.mesh)) {
            const r = p.rows.split(2);
            _ = p.u.whole(r[0], "Dejar %", &p.state.keep, .{ 1, 99 }, 0);
            if (p.u.button(r[1], "Reducir", false)) e.act.ask(.reduce, p.state.keep);
            const s = p.rows.split(2);
            _ = p.u.whole(s[0], "Cuadros", &p.state.cells, .{ 8, 400 }, 0);
            if (p.u.button(s[1], "Malla nueva", false)) e.act.ask(.remesh, p.state.cells);
        }
    }

    // ---- pelo

    fn strands(p: *Panel, o: *const Object) void {
        const e = p.edit;
        const old = if (o.hair.len > 0) &o.hair.slice()[0] else {
            p.title("Este objeto no tiene pelo");
            return p.ask("Poner pelo", .grow_hair, 0);
        };
        e.hair = old.*;
        const h = &e.hair;
        const part = [2]f32{ 0, 1 };
        if (p.section(.hair)) {
            const r = p.rows.split(2);
            _ = p.u.whole(r[0], "Pelos", &h.count, .{ 1, 200_000 }, 50);
            _ = p.u.whole(r[1], "Tramos", &h.steps, .{ 1, 24 }, 0);
            const s = p.rows.split(2);
            _ = p.u.number(s[0], "Largo", &h.length, 0.002, null, false);
            // En metros es un número demasiado pequeño para leerlo.
            var thin = h.width * 1000;
            if (p.u.number(s[1], "Grosor (mm)", &thin, 0.02, null, false)) h.width = thin / 1000;
        }
        if (p.section(.combed)) {
            _ = p.slide("Desorden", &h.mess, 0, 1);
            _ = p.slide("Peso", &h.fall, 0, 1);
            _ = p.slide("Mechones", &h.clump, 0, 1);
            _ = p.slide("Vaivén", &h.sway, 0, 1);
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Rizo", &h.curl, 0, .{ 0, 2 }, false);
            _ = p.u.number(r[1], "Vueltas", &h.turns, 0, .{ 0, 20 }, false);
        }
        const hand = p.rows.split(2);
        if (p.u.button(hand[0], "Peinar", p.g.mode == .comb)) e.act.ask(.mode, 4);
        if (p.u.button(hand[1], "Quitar lo peinado", false)) e.act.ask(.uncomb, 0);
        if (p.section(.dyed)) {
            p.title("Raíz");
            _ = p.three(.{ "R", "V", "A" }, &h.root, 0, part);
            p.title("Punta");
            _ = p.three(.{ "R2", "V2", "A2" }, &h.tip, 0, part);
            _ = p.slide("Variar", &h.vary, 0, 1);
            _ = p.slide("Aspereza", &h.rough, 0, 1);
        }
        e.comb = !std.meta.eql(h.*, old.*);
        if (p.section(.scalp)) {
            var room: [64]u8 = undefined;
            p.title(if (o.scalp.len == 0) "En todo el objeto" else print(&room, "Entre {d} vértices", .{o.scalp.len}));
            if (p.choice(2, .{ "En todo", "Selección" }, none)) |i| {
                e.act.ask(if (i == 0) .hair_all else .hair_chosen, 0);
            }
        }
        p.ask("Quitar el pelo", .shave, 0);
    }

    // ---- partículas

    fn particles(p: *Panel, o: *const Object) void {
        const e = p.edit;
        const old = if (o.swarm.len > 0) &o.swarm.slice()[0] else {
            p.title("Este objeto no echa partículas");
            return p.ask("Echar partículas", .grow_swarm, 0);
        };
        e.swarm = old.*;
        const s = &e.swarm;
        const part = [2]f32{ 0, 1 };
        inline for (.{ 0, 3 }) |first| {
            const r = swarms.recipes;
            if (p.choice(3, .{ r[first][0], r[first + 1][0], r[first + 2][0] }, none)) |i| {
                s.* = r[first + i][1];
                // Las mismas por segundo, dure lo que dure la animación.
                const end: f32 = @floatFromInt(@max(p.g.document.scene.timeline.end, 1));
                const wanted = @as(f32, @floatFromInt(s.count)) * (end - s.from) / (s.to - s.from);
                s.count = @intFromFloat(@min(wanted, swarms.most));
                s.to = end;
            }
        }
        if (p.section(.born)) {
            const r = p.rows.split(2);
            _ = p.u.whole(r[0], "Cuántas", &s.count, .{ 1, swarms.most }, 20);
            _ = p.u.number(r[1], "Vida (s)", &s.life, 0.02, .{ 0.01, 60 }, false);
            const when = p.rows.split(2);
            _ = p.u.number(when[0], "Desde", &s.from, 1, null, false);
            _ = p.u.number(when[1], "Hasta", &s.to, 1, null, false);
            _ = p.slide("Rapidez", &s.speed, 0, 20);
            _ = p.slide("Abrirse", &s.spread, 0, 1);
            _ = p.slide("Variar", &s.vary, 0, 1);
        }
        if (p.section(.moving)) {
            _ = p.slide("Peso", &s.weight, -1, 2);
            _ = p.slide("Aire", &s.drag, 0, 5);
            _ = p.slide("Remolino", &s.swirl, 0, 10);
            _ = p.slide("Rebote", &s.bounce, 0, 1);
            if (p.button("Chocan con el suelo", s.floor != 0)) s.floor ^= 1;
            p.title("Y con los objetos fijos de Física");
        }
        if (p.section(.looks)) {
            if (p.choice(4, .{ "Bola", "Copo", "Chispa", "Objeto" }, s.shape)) |i| {
                if (i == 3) e.act.ask(.swarm_piece, 0) else s.shape = i;
            }
            const r = p.rows.split(2);
            _ = p.u.number(r[0], "Tamaño", &s.size, 0.002, null, false);
            _ = p.u.number(r[1], "Mengua", &s.shrink, 0, part, false);
            // Otro objeto se ve con su propio material.
            if (s.shape != 3) {
                _ = p.slide("Brillo", &s.glow, 0, 20);
                _ = p.slide("Aspereza", &s.rough, 0, 1);
                p.title("Al nacer");
                _ = p.three(.{ "R", "V", "A" }, &s.start, 0, part);
                p.title("Al morir");
                _ = p.three(.{ "R2", "V2", "A2" }, &s.end, 0, part);
            }
            if (p.button("Esconder el objeto", s.alone != 0)) s.alone ^= 1;
        }
        e.flow = !std.meta.eql(s.*, old.*);
        p.ask("Quitar las partículas", .stop_swarm, 0);
    }

    // ---- física

    const nothing = 0;
    const cloth = 1;
    const solid = 2;
    const wall = 3;
    const held = 4;
    const liquid = 5;

    /// Valores normales para lo que es: peso, rozamiento, rebote, estirarse, doblarse,
    /// aire, separación y presión.
    fn body(kind: u32) document.Physics {
        if (kind == liquid) return .{ .kind = kind, .values = .{ 1, 0.1, 0, 0, 0, 1, 0, 0 } };
        return .{ .kind = kind, .values = .{ if (kind == cloth) 0.3 else 1, 0.5, 0, 0, 0.2, 1, 0.005, 0 } };
    }

    fn physics(p: *Panel, o: *const Object) bool {
        const changed = p.behavior(o);
        if (p.section(.shatter)) {
            const s = &p.state.breaking;
            inline for (.{ .{ "Trozos", "Golpe" }, .{ "Astillas", "Ladrillos" } }, 0..) |names, row| {
                if (p.choice(2, names, @intFromEnum(s.kind) -% @as(u32, @intCast(row * 2)))) |i| s.kind = @enumFromInt(row * 2 + i);
            }
            if (s.kind == .hit) p.title("El golpe llega desde la cámara");
            const r = p.rows.split(2);
            _ = p.u.whole(r[0], "Pedazos", &s.count, .{ 2, shatter.most }, 0.2);
            _ = p.u.whole(r[1], "Otro azar", &s.seed, .{ 0, 9999 }, 0.05);
            _ = p.flip("Aguantan hasta que algo les da", &p.state.held);
            p.ask("Romper", .shatter, 0);
        }
        return changed;
    }

    fn behavior(p: *Panel, o: *const Object) bool {
        const b = &p.edit.physics;
        const act = &p.edit.act;
        var changed = false;
        const main = p.section(.kind);
        if (main) inline for (.{ .{ "Nada", "Tela", "Fijo" }, .{ "Rígido", "Aguanta", "Líquido" } }, .{ [3]u32{ nothing, cloth, wall }, [3]u32{ solid, held, liquid } }) |names, kinds| {
            const now: u32 = @intCast(std.mem.indexOfScalar(u32, &kinds, b.kind) orelse 9);
            if (p.choice(names.len, names, now)) |i| if (kinds[i] != b.kind) {
                b.* = body(kinds[i]);
                changed = true;
            };
        };
        if (main) p.title(switch (b.kind) {
            nothing => "No participa en la simulación",
            cloth => "Cuelga, se dobla y choca",
            solid => if (o.clones.len > 0) "Cada copia cae y choca por su cuenta" else "Cae y choca sin deformarse",
            held => "Quieto hasta que algo le da",
            liquid => if (b.values[7] > 0) "Mana hacia abajo del objeto: gíralo" else "Se derrama, choca y hace flotar",
            else => "Los demás chocan con él",
        });
        if (b.kind == nothing) return changed;
        const weight, const friction, const bounce, const stretch, const bend, const air, const apart, const pressure = .{ &b.values[0], &b.values[1], &b.values[2], &b.values[3], &b.values[4], &b.values[5], &b.values[6], &b.values[7] };
        if (b.kind == liquid) {
            if (p.section(.body)) {
                changed = p.u.number(p.rows.next(), "Mana a (m/s)", pressure, 0.02, .{ 0, 10 }, false) or changed;
                changed = p.u.number(p.rows.next(), "Tamaño de gota (m)", apart, 0.0005, .{ 0, 1 }, false) or changed;
                if (apart.* == 0) p.title("0: lo calcula según el objeto");
                changed = p.slide("Espesor", bend, 0, 1) or changed;
                changed = p.slide("Rozamiento", friction, 0, 1) or changed;
                changed = p.u.number(p.rows.next(), "Peso (kg/litro)", weight, 0.01, .{ 0.01, 100 }, false) or changed;
                p.ask("Material de agua", .watery, 0);
            }
        } else if (p.section(.body)) {
            if (b.kind == cloth) changed = p.u.number(p.rows.next(), "Peso (kg/m²)", weight, 0.01, .{ 0.01, 50 }, false) or changed;
            if (b.kind == solid or b.kind == held) changed = p.u.number(p.rows.next(), "Peso (kg)", weight, 0.02, .{ 0.001, 100_000 }, false) or changed;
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
        p.ask(if (b.kind != cloth and b.kind != liquid) "Convertir en claves" else "Dejar la malla como se ve", .keep_physics, 0);
        return false;
    }

    // ---- juego

    /// Lo que hace al jugar, sin programar nada.
    fn play(p: *Panel, o: *const document.Object) bool {
        const role = &p.edit.role;
        var changed = false;
        if (p.section(.role)) {
            const names = .{ .{ "Nada", "Gira", "Va y viene" }, .{ "Se recoge", "Trampolín", "Peligro" }, .{ "Meta", "Se atraviesa", "Agua" } };
            inline for (names, [3]u32{ 0, 3, 6 }) |line, first| {
                if (p.choice(line.len, line, role.kind -% first)) |k| if (role.kind != first + k) {
                    role.* = roleOf(first + k);
                    changed = true;
                };
            }
            p.title(switch (role.kind) {
                1 => "Da vueltas sin parar",
                2 => "Lleva encima a quien lo pise",
                3 => "Desaparece al tocarlo y da puntos",
                4 => "Lanza hacia arriba a quien lo pise",
                5 => "Quien lo toca vuelve al principio",
                6 => "Se gana al llegar hasta él",
                7 => "Se ve, pero no se choca con él",
                8 => "Se nada dentro; un plano es un mar",
                else => "Se choca con él y nada más",
            });
            if (role.kind == 1 or role.kind == 2) if (p.choice(3, axes, role.axis)) |i| {
                changed = changed or role.axis != i;
                role.axis = i;
            };
            changed = switch (role.kind) {
                1 => p.u.number(p.rows.next(), "Grados por segundo", &role.speed, 1, .{ -3600, 3600 }, false),
                2 => two: {
                    const far = p.u.number(p.rows.next(), "Recorrido (m)", &role.amount, 0.02, .{ -1000, 1000 }, false);
                    break :two p.u.number(p.rows.next(), "Ida y vuelta (s)", &role.speed, 0.02, .{ 0.2, 600 }, false) or far;
                },
                3 => p.u.number(p.rows.next(), "Puntos", &role.amount, 0.05, .{ 0, 1000 }, true),
                4 => p.u.number(p.rows.next(), "Altura (m)", &role.amount, 0.02, .{ 0.1, 100 }, false),
                else => false,
            } or changed;
        }
        if (p.section(.behavior)) {
            const count = o.acts.slice().len;
            var room: [64]u8 = undefined;
            p.title(if (count == 0) "Cuándo pasa algo y qué hace, sin programar" else print(&room, "{d} {s}", .{ count, if (count == 1) "nodo" else "nodos" }));
            p.ask(if (p.g.nodes == 3) "Cerrar los nodos" else "Abrir los nodos", .nodes, 2);
        }
        if (p.section(.script)) p.script(o.script.slice());
        p.ask("Jugar (F5)", .walk, 0);
        return changed;
    }

    /// Lo que hace, programado. El texto empieza por la letra de su lenguaje.
    fn script(p: *Panel, own: []const u8) void {
        if (own.len > 0) {
            var room: [64]u8 = undefined;
            const tongue = switch (own[0]) {
                'c' => "C",
                'z' => "Zig",
                'f' => "Fortran",
                else => "Ensamblador",
            };
            p.title(print(&room, "En {s}, {d} líneas", .{ tongue, std.mem.count(u8, own, "\n") + 1 }));
            p.ask(if (p.g.code) "Cerrar el código" else "Abrir el código", .code, 0);
            p.ask("Quitar el script", .drop_script, 0);
            return;
        }
        p.title("Lo que quieras, en el lenguaje que quieras");
        if (p.choice(4, .{ "C", "Zig", "Ensam.", "Fortran" }, tongue_now)) |i| tongue_now = i;
        // En ensamblador, el que hay ya gira.
        const starts = [_][]const u8{ "En blanco", "Girar y latir", "Perseguir al jugador", "Puerta que se abre", "Disparar" };
        for (starts[0..if (tongue_now == 2) 1 else starts.len], 0..) |name, i| p.ask(name, .write_script, @intCast(i * 4 + tongue_now));
    }

    /// En qué lenguaje se empieza el próximo.
    var tongue_now: u32 = 0;

    /// Con valores normales para lo que es. Los mismos que `Role::new`.
    fn roleOf(kind: u32) document.Role {
        return switch (kind) {
            1 => .{ .kind = kind, .speed = 90 },
            2 => .{ .kind = kind, .axis = 0, .amount = 3, .speed = 4 },
            3 => .{ .kind = kind, .amount = 1 },
            4 => .{ .kind = kind, .amount = 3 },
            else => .{ .kind = kind },
        };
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
        if (p.section(.lens)) {
            const l = &w.lens;
            changed = p.u.number(p.rows.next(), "Desenfoque", &l.aperture, 0.001, .{ 0, 100 }, false) or changed;
            if (l.aperture > 0) {
                var room: [64]u8 = undefined;
                p.title(if (l.focus > 0) print(&room, "Nítido a {d:.2} m", .{l.focus}) else "Nítido lo que está en el centro");
                if (l.focus > 0) changed = p.u.number(p.rows.next(), "Distancia", &l.focus, 0.02, .{ 0.001, 1e6 }, false) or changed;
                const r = p.rows.split(2);
                if (p.u.button(r[0], "Al centro", l.focus == 0) and l.focus != 0) {
                    l.focus = 0;
                    changed = true;
                }
                if (p.u.button(r[1], "A lo elegido", false)) p.edit.act.ask(.focus_on, 0);
            }
        }
        if (p.section(.finish)) {
            const l = &w.lens;
            inline for (.{ .{ "Natural", "Cine", "Sueño" }, .{ "Fría", "Dramática", "Gris" } }, 0..) |names, row| {
                if (p.choice(3, names, none)) |i| {
                    const now = l.*;
                    l.* = looks[row * 3 + i];
                    l.aperture = now.aperture;
                    l.focus = now.focus;
                    changed = true;
                }
            }
            changed = p.slide("Exposición", &l.exposure, -5, 5) or changed;
            changed = p.slide("Contraste", &l.contrast, -1, 1) or changed;
            changed = p.slide("Color", &l.saturation, -1, 1) or changed;
            changed = p.slide("Calidez", &l.warmth, -1, 1) or changed;
            changed = p.slide("Resplandor", &l.bloom, 0, 1) or changed;
            changed = p.slide("Viñeta", &l.vignette, 0, 1) or changed;
        }
        if (p.section(.weather)) p.alive(p.g.document.scene.timeline.weather, "Clave de luz y cámara", .key_world, .stop_world);
        return changed;
    }

    /// En el orden de los botones.
    const looks = [6]Lens{
        .{},
        .{ .contrast = 0.45, .saturation = 0.1, .warmth = 0.18, .bloom = 0.3, .vignette = 0.35 },
        .{ .exposure = 0.35, .contrast = -0.2, .saturation = -0.1, .warmth = 0.12, .bloom = 0.9, .vignette = 0.1 },
        .{ .contrast = 0.25, .saturation = -0.15, .warmth = -0.5, .bloom = 0.15, .vignette = 0.2 },
        .{ .exposure = -0.4, .contrast = 0.9, .saturation = -0.25, .bloom = 0.25, .vignette = 0.75 },
        .{ .contrast = 0.4, .saturation = -1, .vignette = 0.3 },
    };

    /// Lo que se hace con lo elegido al editar.
    fn elements(p: *Panel) void {
        if (!p.section(.elements)) return;
        const all = menus.spreading ++ menus.mending;
        var i: usize = 0;
        while (i < all.len) : (i += 2) for (p.rows.split(2), all[i..][0..2]) |r, c| {
            if (p.u.button(r, c.name, false)) p.edit.act.ask(c.order, c.value);
        };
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

    fn combing(p: *Panel, brush: *bars.Brush) void {
        p.title(menus.combs[@min(brush.comb, menus.combs.len - 1)].name);
        p.size(brush);
        _ = p.slide("Fuerza", &brush.strength, 0, 1);
        _ = p.flip("Simetría en X", &brush.mirror);
        p.ask("Quitar lo peinado", .uncomb, 0);
        p.ask("Terminar", .mode, 0);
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
        e.role = o.role;
        e.modifiers = o.modifiers;
        p.title(o.name.slice());
        if (which == .object) switch (p.g.mode) {
            .object => {},
            .edit => {
                p.scope(1 << 40 | @as(u64, id));
                p.uvs();
                return p.elements();
            },
            .sculpt => {
                p.scope(1 << 42);
                return p.sculpt(brush);
            },
            .comb => {
                p.scope(1 << 44);
                return p.combing(brush);
            },
            .skeleton => {
                p.scope(1 << 43 | @as(u64, id));
                return p.skeleton(o, brush, joints);
            },
        };
        p.scope((@as(u64, id) + 1) * 16 + @intFromEnum(which));
        switch (which) {
            .object => {
                p.written(o);
                p.curved(o);
                e.object = p.place(o);
            },
            .clones => p.clones(o),
            .material => e.object = p.material(o),
            .modifiers => p.modifiers(o),
            .hair => p.strands(o),
            .particles => p.particles(o),
            .physics => e.object = p.physics(o),
            .play => e.object = p.play(o),
            .world => unreachable,
        }
    }
};

const degrees_per_radian = 57.2957795130823208767981548141051703;

/// Lleva a `to` lo que ha cambiado de `old` a `new`, y solo eso.
fn spread(comptime T: type, old: T, new: T, to: *T) void {
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.fields) |f| spread(f.type, @field(old, f.name), @field(new, f.name), &@field(to, f.name)),
        .array => |a| for (old, new, to) |x, y, *t| spread(a.child, x, y, t),
        else => if (old != new) {
            to.* = new;
        },
    }
}

export fn edilpir_spread_material(old: *const document.Material, new: *const document.Material, to: *document.Material) void {
    spread(document.Material, old.*, new.*, to);
}

/// Un cuerpo que pasa a ser otra cosa trae los valores de lo que es ahora.
export fn edilpir_spread_physics(old: *const document.Physics, new: *const document.Physics, to: *document.Physics) void {
    if (old.kind != new.kind) to.* = new.* else spread(document.Physics, old.*, new.*, to);
}

export fn edilpir_spread_modifiers(old: *const document.Modifiers, new: *const document.Modifiers, to: *document.Modifiers) void {
    spread(document.Modifiers, old.*, new.*, to);
}

export fn edilpir_spread_hair(old: *const Hair, new: *const Hair, to: *Hair) void {
    spread(Hair, old.*, new.*, to);
}

export fn edilpir_spread_swarm(old: *const Swarm, new: *const Swarm, to: *Swarm) void {
    spread(Swarm, old.*, new.*, to);
}

export fn edilpir_spread_clones(old: *const Clones, new: *const Clones, to: *Clones) void {
    spread(Clones, old.*, new.*, to);
}

export fn edilpir_spread_letters(old: *const Letters, new: *const Letters, to: *Letters) void {
    spread(Letters, old.*, new.*, to);
}

export fn edilpir_spread_curve(old: *const Curve, new: *const Curve, to: *Curve) void {
    spread(Curve, old.*, new.*, to);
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
    u.canvas.fill(.{ .x = r.x, .y = between.y + g.gap - 1, .w = r.w, .h = 1 }, interface.window);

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
