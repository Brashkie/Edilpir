//! Lo que rodea a la vista: la barra de arriba, las herramientas y la barra de estado.
//!
//! Como el resto de paneles, dibujan y dicen qué se ha pulsado, pero no tocan el
//! documento: eso sale en `Act` y lo aplica quien llama. Las estructuras coinciden con
//! las de `crates/app/src/editor/panels.rs`.

const std = @import("std");
const interface = @import("ui.zig");
const document = @import("scene.zig");
const menus = @import("menus.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;

/// Lo que se ha pedido con un botón.
pub const Order = enum(u32) {
    none,
    // Archivos.
    new,
    open,
    save,
    save_as,
    export_model,
    export_image,
    // Historial, y lo que se ve.
    undo,
    redo,
    live,
    denoise,
    timeline,
    // Herramientas. `value` dice cuál, o la tecla que hace lo mismo.
    box,
    key,
    tool,
    shape,
    /// Objetos, edición, escultura o esqueleto.
    mode,
    duplicate,
    subdivide,
    delete,
    task,
    key_pose,
    rest,
    new_chain,
    delete_bone,
    // Páginas del panel.
    dynamic,
    bone,
    forget_weights,
    texture,
    map_by_uv,
    unwrap_object,
    apply_modifiers,
    pin_top,
    pin_chosen,
    unpin,
    keep_physics,
    create_uvs,
    unwrap,
    uvs_from_view,
    fit_uvs,
    // Menús, vista y lista de objetos.
    close,
    export_sequence,
    rename,
    search,
    hide,
    show_all,
    /// Se ve o no el objeto con ese número.
    show,
    select_all,
    look,
    focus,
    play,
    insert_key,
    brush,
    paint,
    flat,
    apply_scale,
    split,
    /// Sumar, restar o lo común con los demás elegidos.
    solid,
    /// Lo mismo sin aplicarlo; cambiar cómo corta una pieza, soltarla y aplicarlas.
    link,
    relink,
    unlink,
    apply_links,
    /// Los del material, en el sitio de la animación.
    nodes,
    /// Ponerle pelo a un objeto o quitárselo, y que crezca en todo o en lo elegido.
    grow_hair,
    shave,
    hair_all,
    hair_chosen,
    /// Con qué se peina, y volver a como sale solo.
    comb,
    uncomb,
    /// Que un objeto eche partículas, que deje de echarlas, y que sean otro objeto.
    grow_swarm,
    stop_swarm,
    swarm_piece,
    /// Repetir un objeto, dejar de hacerlo, repartirlo sobre otro, que otro haga de campo, y
    /// convertir las copias en objetos.
    grow_clones,
    stop_clones,
    clone_onto,
    clone_field,
    free_clones,
    /// Añadir un texto.
    letters,
    /// Enfocar el objeto elegido.
    focus_on,
    shatter,
    /// Añadir una curva, ponerle o quitarle un punto y hacerlos todos suaves o esquinas.
    add_curve,
    add_knot,
    remove_knot,
    round_knots,
    /// Llevar los demás elegidos, o la cámara, por la curva.
    ride,
    ride_camera,
    /// Poner una clave del material o del mundo, o quitarlas todas.
    key_material,
    stop_material,
    key_world,
    stop_world,
    /// Repartir las copias a lo largo de una curva.
    clone_along,
    watery,
    open_sound,
    /// Poner en el montaje una imagen o un vídeo, un título o un color.
    open_clip,
    add_title,
    add_card,
    /// Cómo se ve la escena.
    style,
    /// Los materiales listos para poner, y las preferencias.
    shelf,
    settings,
    /// Mover, girar y escalar a pasos exactos.
    magnet,
    /// Reunir lo elegido, colgarlo del objeto con ese número (o `none`: del último elegido),
    /// soltarlo y elegir también a sus hijos.
    group,
    adopt,
    release,
    children,
    /// La pantalla de inicio; empezar una escena de las suyas, abrir uno de los últimos, y
    /// recuperar (1) o tirar (0) lo que se salvó.
    welcome,
    begin,
    recent,
    rescue,
    /// Entre proyectos: copiar, cortar y pegar objetos, y guardar o quitar un material.
    copy,
    cut,
    paste,
    keep_material,
    drop_material,
    /// El menú en círculo.
    ring,
    walk,
    export_game,
    /// Abrir o cerrar el código, ponerle un script a lo elegido (`value`: el ejemplo por
    /// cuatro, más el lenguaje) y quitárselo.
    code,
    write_script,
    drop_script,
    /// Menos triángulos (`value`: cuántos quedan de cada cien) y la malla de nuevo
    /// (`value`: cuadrados a lo largo).
    reduce,
    remesh,
    /// Extender lo elegido (`reach.How`).
    spread,
    /// Lo que se mueve se lleva consigo lo de alrededor.
    soft,
    /// Repartir mejor los vértices elegidos, dar la vuelta a las caras elegidas, ponerlas
    /// todas hacia fuera, y hacer de las elegidas otro objeto.
    relax,
    flip,
    outward,
    separate,
    /// Dejar caer los objetos sobre lo que tengan debajo, y ceñirlos al último elegido.
    drop,
    fit,
};

/// Lo que hay que hacer.
pub const Act = extern struct {
    order: Order = .none,
    value: u32 = 0,

    pub fn ask(act: *Act, order: Order, value: u32) void {
        act.* = .{ .order = order, .value = value };
    }
};

pub const Text = extern struct {
    bytes: ?[*]const u8,
    len: usize,

    pub fn slice(t: Text) []const u8 {
        return if (t.bytes) |p| p[0..t.len] else "";
    }
};

/// Que no hay ninguno.
pub const none = std.math.maxInt(u32);

pub const Mode = enum(u32) { object, edit, sculpt, skeleton, comb };
pub const Task = enum(u32) { build, pose, paint };

/// En qué está el editor.
pub const Given = extern struct {
    document: *const document.Document,
    /// Separación entre controles.
    gap: i32,
    mode: Mode,
    /// Lo que se elige al editar: vértices, aristas o caras.
    element: u32,
    /// Transformación en curso, o `none`.
    tool: u32,
    task: Task,
    /// Hueso elegido, o `none`.
    bone: u32,
    live: bool,
    denoise: bool,
    timeline: bool,
    /// Qué nodos se ven, desde 1, o 0.
    nodes: u8,
    /// El próximo arrastre será un recuadro.
    boxing: bool,
    /// Sin perspectiva.
    flat: bool,
    /// Hay cuatro vistas.
    split: bool,
    /// La activa mira de frente a un eje y no gira.
    side: bool,
    /// Los materiales, a la vista.
    shelf: bool,
    /// `look.Style`.
    style: u32,
    magnet: bool,
    /// El código, a la vista.
    code: bool,
    /// Lo que se mueve se lleva lo de alrededor.
    soft: bool,
};

/// Pinceles de escultura y de peinar. Se recuerdan de una vez para otra.
pub const Brush = extern struct {
    kind: u32,
    /// Radio en píxeles.
    size: f32,
    strength: f32,
    mirror: bool,
    dynamic: bool,
    detail: f32,
    simplify: bool,
    /// Con qué se peina: véase `menus.combs`.
    comb: u32 = 0,
};

/// Lo que se recuerda de los huesos.
pub const Joints = extern struct {
    mirror: bool,
    /// Huesos que se doblan al tirar de uno.
    chain: u32,
    /// Del pincel de pesos.
    mode: u32,
    strength: f32,
};

/// Filas iguales de arriba abajo.
pub const Rows = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    step: i32,
    gap: i32,

    pub fn next(l: *Rows) Rect {
        defer l.y += l.step;
        return .{ .x = l.x, .y = l.y, .w = l.w, .h = l.h };
    }

    /// Una fila en `n` partes iguales.
    pub fn split(l: *Rows, comptime n: comptime_int) [n]Rect {
        const line = l.next();
        const half = @divTrunc(l.gap, 2);
        const w = @divTrunc(line.w - half * (n - 1), n);
        var out: [n]Rect = undefined;
        for (&out, 0..) |*r, i| r.* = .{ .x = line.x + @as(i32, @intCast(i)) * (w + half), .y = line.y, .w = w, .h = line.h };
        return out;
    }
};

// -------------------------------------------------------------- barra de arriba

/// Botón con un dibujo que se explica solo al pasar por encima.
fn picture(u: *Ui, shell: *menus.Shell, act: *Act, r: Rect, c: menus.Command, on: bool, below: bool) void {
    shell.explain(u, r, c.name, c.keys, below);
    if (u.picture(r, c.icon, c.name, on)) act.ask(c.order, c.value);
}

/// Botones pegados, con dibujo y con nombre si cabe. Devuelve dónde acaban.
fn segments(u: *Ui, shell: *menus.Shell, act: *Act, g: *const Given, at: Rect, list: []const menus.Command, named: bool) i32 {
    var x = at.x;
    const text: i32 = @intCast(u.font.height);
    for (list) |c| {
        const on = menus.isOn(c, g) or (c.order == .key and g.mode == .edit and c.value == '1' + g.element);
        const w = if (named) u.font.width(c.name) + text * 2 + 4 else at.h + 4;
        const r: Rect = .{ .x = x, .y = at.y, .w = w, .h = at.h };
        if (!named) {
            picture(u, shell, act, r, c, on, true);
        } else {
            shell.explain(u, r, c.name, c.keys, true);
            const hover = u.hot(r);
            u.note(c.name, r);
            u.canvas.round(r, u.corner(), if (on) interface.accent else if (hover) interface.hovered else interface.control);
            const color: u32 = if (on) interface.on_accent else interface.text_color;
            const gap = @divTrunc(text, 3);
            u.canvas.icon(c.icon, .{ .x = x + gap, .y = at.y + @divTrunc(at.h - text, 2), .w = text, .h = text }, color);
            u.label(.{ .x = x + text + gap * 2 - 1, .y = at.y, .w = w, .h = at.h }, c.name, color);
            if (hover and u.input.pressed) act.ask(c.order, c.value);
        }
        x += w + 1;
    }
    return x;
}

export fn edilpir_top_bar(u: *Ui, r: *const Rect, g: *const Given, shell: *menus.Shell, act: *Act) void {
    act.* = .{};
    u.canvas.fill(r.*, interface.window);
    const text: i32 = @intCast(u.font.height);
    const y = r.y + g.gap;
    const h = r.h - g.gap * 2;
    var x = r.x + g.gap;
    const Item = struct { []const u8, menus.Menu };
    for ([_]Item{ .{ "Archivo", .file }, .{ "Editar", .change }, .{ "Añadir", .add }, .{ menus.acts(g), .act }, .{ "Ver", .view } }) |item| {
        const name, const menu = item;
        if (menu == .add and g.mode != .object) continue;
        const own: Rect = .{ .x = x, .y = y, .w = u.font.width(name) + text, .h = h };
        // El nombre del modo está también en su selector.
        if (menu != .act) u.note(name, own);
        const open = shell.menu == menu;
        const hover = u.hot(own);
        if (open or hover) u.canvas.round(own, u.corner(), if (open) interface.accent else interface.control);
        u.label(.{ .x = x + @divTrunc(text, 2), .y = y, .w = own.w, .h = h }, name, if (open) interface.on_accent else interface.text_color);
        const under = [2]i32{ x, r.y + r.h };
        if (hover and u.input.pressed) {
            if (open) shell.menu = .none else shell.open(menu, under);
        } else if (hover and !open and shell.menu != .none and shell.menu != .search and shell.menu != .context and shell.menu != .settings and shell.menu != .welcome and shell.menu != .ring) {
            // Con uno abierto, basta pasar por encima del siguiente.
            shell.open(menu, under);
        }
        x += own.w + 1;
    }
    x += text;
    // Lo de la derecha se coloca primero: lo que sobra decide si los modos llevan nombre.
    const w = h + 4;
    var right = r.x + r.w - g.gap;
    for ([_]menus.Command{ menus.play, menus.script, .{}, menus.denoise, menus.split, .{}, menus.nodes, menus.shelf, menus.timeline, .{}, menus.change[1], menus.change[0] }) |c| {
        if (c.name.len == 0) {
            right -= text;
            continue;
        }
        right -= w + 2;
        if (right > x) picture(u, shell, act, .{ .x = right, .y = y, .w = w, .h = h }, c, menus.isOn(c, g), true);
    }
    var wide = text;
    for (menus.modes) |c| wide += u.font.width(c.name) + text * 2 + 5;
    if (g.mode == .edit) wide += w * 3 + text;
    var bar = u.*;
    // Sin sitio, no tapan lo de la derecha.
    bar.canvas.clip = bar.canvas.clip.cut(.{ .x = 0, .y = r.y, .w = @max(right, 0), .h = r.h });
    x = segments(&bar, shell, act, g, .{ .x = x, .y = y, .w = 0, .h = h }, &menus.modes, x + wide < right);
    if (g.mode == .edit) _ = segments(&bar, shell, act, g, .{ .x = x + text, .y = y, .w = 0, .h = h }, &menus.elements, false);
}

// --------------------------------------------------------------- herramientas

const Tools = struct {
    u: *Ui,
    shell: *menus.Shell,
    g: *const Given,
    act: *Act,
    at: Rect,

    fn button(t: *Tools, c: menus.Command, on: bool) bool {
        defer t.at.y += t.at.h + 2;
        t.shell.explain(t.u, t.at, c.name, c.keys, false);
        return t.u.picture(t.at, c.icon, c.name, on);
    }
    fn all(t: *Tools, list: []const menus.Command) void {
        for (list) |c| {
            if (c.name.len == 0) t.gap() else if (t.button(c, menus.isOn(c, t.g))) t.act.ask(c.order, c.value);
        }
    }
    fn gap(t: *Tools) void {
        t.u.canvas.fill(.{ .x = t.at.x + 4, .y = t.at.y + 3, .w = t.at.w - 8, .h = 1 }, interface.control);
        t.at.y += 7;
    }

    /// Qué se agarra en la vista para transformar.
    fn handles(t: *Tools) void {
        const list = [_]menus.Command{.{ .name = "Seleccionar", .icon = .select }} ++ menus.transforms;
        for (list, 0..) |c, i| if (t.button(c, @intFromEnum(t.shell.handle) == i)) {
            t.shell.handle = @enumFromInt(i);
        };
        t.all(&.{ menus.box, menus.magnet });
        if (t.g.mode == .edit) t.all(&.{menus.soft});
        t.gap();
    }
};

export fn edilpir_tool_bar(u: *Ui, r: *const Rect, g: *const Given, shell: *menus.Shell, brush: *Brush, joints: *Joints, act: *Act) void {
    act.* = .{};
    u.canvas.fill(r.*, interface.panel);
    var own = u.*;
    own.canvas.clip = own.canvas.clip.cut(r.*);
    const side = r.w - g.gap * 2;
    var t: Tools = .{ .u = &own, .shell = shell, .g = g, .act = act, .at = .{ .x = r.x + g.gap, .y = r.y + g.gap, .w = side, .h = side - 2 } };
    switch (g.mode) {
        .object => {
            t.handles();
            t.all(menus.common);
            t.gap();
            t.all(&menus.on_whole);
        },
        .edit => {
            t.handles();
            t.all(&menus.modeling);
            t.gap();
            t.all(&.{.{ .name = "Borrar", .icon = .trash, .order = .key, .value = interface.delete, .keys = "X" }});
        },
        .sculpt => {
            for (menus.brushes) |c| if (t.button(c, brush.kind == c.value)) {
                brush.kind = c.value;
            };
            t.gap();
            t.all(menus.details[0..1]);
            if (t.button(menus.details[1], brush.dynamic)) act.ask(.dynamic, 0);
        },
        .comb => for (menus.combs) |c| if (t.button(c, brush.comb == c.value)) {
            brush.comb = c.value;
        },
        .skeleton => {
            t.all(&menus.tasks);
            t.gap();
            switch (g.task) {
                .build => t.all(&menus.building),
                .pose => t.all(&menus.posing),
                .paint => for (menus.painting) |c| if (t.button(c, joints.mode == c.value)) {
                    joints.mode = c.value;
                },
            }
        },
    }
}

// ------------------------------------------------------------ barra de estado

const Status = extern struct {
    /// Resultado de la última acción.
    message: Text,
    /// Valor escrito de la transformación en curso, y su eje: los tres del mundo, 3 si
    /// es libre, y 4 si es otro.
    typed: Text,
    axis: u32,
    /// Del bisel.
    segments: u32,
    /// Hasta dónde llega la influencia, o 0 si no hay.
    reach: f32,
    /// Corte a medio trazar: puntos que faltan, y si atraviesa.
    knife: u32,
    through: bool,
    /// Se está poniendo el segundo extremo de un hueso.
    started: bool,
    /// Ratón sobre la imagen de las UV, sobre la animación, y si tiene curvas.
    over_map: bool,
    over_strip: bool,
    over_nodes: bool,
    curves: bool,
    /// De qué se informa a la derecha.
    what: enum(u32) { sequence, physics, preparing, edit, sculpt, skeleton, live, scene },
    counts: [2]u64,
    /// Juego de instrucciones con el que se traza.
    level: Text,
    /// Milisegundos del último dibujo.
    elapsed: f32,
    /// Parte hecha de un trabajo largo; 1 si no hay ninguno.
    done: f32,

    /// Teclas con su tapa y, después, para qué sirven.
    fn caps(u: *Ui, r: Rect, words: []const u8) void {
        const pad = 5;
        var x = r.x;
        var parts = std.mem.splitSequence(u8, words, " · ");
        while (parts.next()) |part| {
            const cut = std.mem.indexOf(u8, part, ": ");
            const key = part[0 .. cut orelse part.len];
            const w = u.font.width(key);
            const use = if (cut) |c| part[c + 2 ..] else "";
            const all = w + pad * 2 + if (cut != null) u.font.width(use) + pad * 3 else pad;
            // Lo que no cabe entero no se empieza.
            if (x + all > r.x + r.w and x > r.x) return;
            if (cut != null) u.canvas.round(.{ .x = x, .y = r.y + 3, .w = w + pad * 2, .h = r.h - 6 }, u.corner(), interface.control);
            u.label(.{ .x = x + pad, .y = r.y, .w = @min(w + pad, r.x + r.w - x), .h = r.h }, key, interface.text_color);
            u.label(.{ .x = x + w + pad * 3, .y = r.y, .w = @min(all, r.x + r.w - x - w - pad * 3), .h = r.h }, use, interface.dim);
            x += all + pad;
        }
    }

    fn hint(s: *const Status, u: *const Ui, g: *const Given, room: []u8) []const u8 {
        if (g.tool != none) return s.modal(g.tool, room);
        if (s.knife > 0) return print(room, "Cuchillo: {s} · T: {s} · Esc: cancelar", .{
            if (s.knife == 1) "pulsa el segundo punto" else "pulsa el primer punto",
            if (s.through) "corta también lo oculto" else "corta solo lo visible",
        });
        if (u.input.typing.on) return "Escribe el valor · Intro: aceptar · Tab: siguiente campo · Esc: cancelar";
        if (s.over_map) return "Arrastrar: mover sobre la imagen · Rueda: cambiar el tamaño · Mayús: más despacio";
        if (g.boxing) return "Arrastra un recuadro sobre lo que quieras seleccionar · Esc: cancelar";
        if (g.mode == .sculpt) return "1-9: pincel · D: detalle dinámico · Ctrl: al revés · Mayús: suavizar · Mayús + rueda: tamaño · Central: girar · Derecho: desplazar · Rueda: acercar · Tab: salir";
        if (g.mode == .comb) return "Arrastrar sobre el objeto: peinar · 1-5: con qué · Mayús: alisar · Ctrl: al revés · Mayús + rueda: tamaño · Central: girar · Derecho: desplazar · P: salir";
        if (s.over_nodes) return "Arrastrar de una salida a una entrada: conectarlas · De una entrada: soltar el cable · El fondo, o rueda: mover la vista · N: cerrar";
        if (s.over_strip) return if (s.curves)
            "Arrastrar una clave o sus pendientes · Mayús: solo el valor, o solo un lado · Rueda: acercar el tiempo · Mayús + rueda: desplazarlo"
        else
            "Arrastrar la regla: cambiar de fotograma · Arrastrar una clave: moverla · Rueda: acercar · I: poner clave · Espacio: reproducir";
        return switch (g.mode) {
            .skeleton => switch (g.task) {
                .paint => "Arrastrar sobre la malla: pintar cuánto la mueve el hueso · Ctrl: quitar · Mayús: igualar · Mayús + rueda: tamaño · Clic en una articulación: otro hueso · 2: probar · Tab: salir",
                .pose => "Arrastra una articulación para doblar el cuerpo · I: poner clave · R: quitar la postura · 1: crear huesos · 3: pesos · Tab: salir",
                .build => if (s.started)
                    "Pulsa dónde acaba el hueso · Esc: cancelar"
                else if (g.bone != none)
                    "Clic en la malla: seguir desde la articulación elegida · Arrastrarla: moverla · X: borrar · Esc: otra cadena · 2: posturas"
                else
                    "Clic en la malla: empezar un hueso, en mitad de su grosor · Clic en una articulación: elegirla · 2: posturas · Tab: salir",
            },
            .edit => "1/2/3: vértices, aristas, caras · Mayús + clic: sumar · Doble clic: bucle · Ctrl + doble clic: anillo · O: influencia · E: extruir · I: insertar · B: biselar · K: corte · L: cuchillo · Tab: salir",
            else => if (g.side) "Arrastrar: desplazar · Rueda: acercar · Mayús A: añadir · G/R/S: mover, rotar, escalar · F: encuadrar · F3: buscar · Q: una sola vista" else "Arrastrar: girar · Derecho: menú, o desplazar · Rueda: acercar · Mayús A: añadir · G/R/S: mover, rotar, escalar · W: menú rápido · F3: buscar · Tab: editar malla · Z: cómo se ve · V: render",
        };
    }

    fn modal(s: *const Status, tool: u32, room: []u8) []const u8 {
        const typed = s.typed.slice();
        // Un valor escrito sin elegir eje va en X.
        const axis = if (s.axis == 3 and typed.len > 0) 0 else s.axis;
        const what = switch (tool) {
            0 => if (axis < 3) ([_][]const u8{ "Mover en X", "Mover en Y", "Mover en Z" })[axis] else "Mover",
            1 => "Rotar (grados)",
            2 => "Escalar",
            3 => "Insertar",
            else => "Biselar",
        };
        var extra: [48]u8 = undefined;
        return print(room, "{s}: {s} · {s} · Clic o Intro: aceptar · Esc: cancelar", .{
            what,
            if (typed.len == 0) "mueve el ratón o escribe un valor" else typed,
            switch (tool) {
                4 => print(&extra, "Rueda: segmentos ({d})", .{s.segments}),
                3 => "Crece hacia la derecha",
                else => if (s.reach > 0) print(&extra, "X/Y/Z: eje · Rueda: influencia ({d:.2})", .{s.reach}) else "X/Y/Z: eje · Ctrl: a pasos exactos",
            },
        });
    }

    fn state(s: *const Status, room: []u8) []const u8 {
        const x, const y = s.counts;
        return switch (s.what) {
            .sequence => print(room, "Exportando {d}/{d} · Esc: cancelar", .{ x, y }),
            .physics => print(room, "Calculando la física: {d} de {d}", .{ x, y }),
            .preparing => "Preparando el render...",
            .edit => print(room, "{d} vértices · {d} caras · {d:.1} ms", .{ x, y, s.elapsed }),
            .sculpt => print(room, "{d} vértices · {d:.1} ms", .{ x, s.elapsed }),
            .skeleton => print(room, "{d} huesos · {d:.1} ms", .{ x, s.elapsed }),
            .live => print(room, "{d}/{d} muestras ({s})", .{ x, y, s.level.slice() }),
            .scene => print(room, "{d} triángulos · {d:.1} ms", .{ x, s.elapsed }),
        };
    }
};

/// Si no cabe, puntos suspensivos.
pub fn print(room: []u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(room, format, args) catch "...";
}

export fn edilpir_status_bar(u: *Ui, r: *const Rect, g: *const Given, s: *const Status) void {
    u.canvas.fill(r.*, interface.window);
    const inset = g.gap * 2;
    var room: [256]u8 = undefined;
    const state = s.state(&room);
    const w = u.font.width(state);
    const x = r.x + r.w - w - inset;
    u.label(.{ .x = x, .y = r.y, .w = w + inset, .h = r.h }, state, interface.dim);
    var other: [256]u8 = undefined;
    const message = s.message.slice();
    const place: Rect = .{ .x = r.x + inset, .y = r.y, .w = x - r.x - inset * 2, .h = r.h };
    if (message.len == 0 or g.tool != none) Status.caps(u, place, s.hint(u, g, &other)) else u.label(place, message, interface.text_color);
    if (s.done < 1) u.canvas.fill(.{ .x = r.x, .y = r.y, .w = std.math.lossyCast(i32, @as(f32, @floatFromInt(r.w)) * s.done), .h = 2 }, interface.accent);
}
