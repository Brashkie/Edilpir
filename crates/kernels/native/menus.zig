//! Los menús, el buscador de acciones y los avisos que salen al pasar por un botón.
//!
//! Todo lo que se puede hacer está escrito una sola vez, en las listas de abajo: de
//! ellas salen los menús, el que aparece con el botón derecho y el buscador.

const std = @import("std");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Icon = interface.Icon;
const Order = bars.Order;
const Given = bars.Given;
const settings = @import("settings.zig");
const welcome = @import("welcome.zig");

pub const Menu = enum(u32) { none, file, change, add, act, view, context, search, settings, welcome, ring };

/// Lo que se agarra en la vista para transformar.
pub const Handle = enum(u32) { none, move, rotate, scale };

/// Lo que recuerda la interfaz fuera de sus paneles.
pub const Shell = extern struct {
    menu: Menu,
    /// Se acaba de abrir: lo pulsado ha sido para eso.
    fresh: bool,
    /// Aceptar lo marcado.
    accept: bool,
    /// Esquina del menú, y la fila marcada, que se mueve `step`.
    at: [2]i32,
    chosen: u32,
    step: i32,
    handle: Handle,
    /// Lo que se escribe, y el objeto al que se le cambia el nombre, o `none`.
    words: interface.Words,
    naming: u32,
    /// Forma del puntero: flecha, ancho o alto.
    pointer: u32,
    tip: bars.Text,
    tip_keys: bars.Text,
    tip_at: Rect,
    /// Si el aviso va debajo y no al lado.
    tip_below: bool,
    /// Lo que se busca en la lista de objetos, y si se está escribiendo.
    filter: interface.Words,
    filtering: bool,

    pub fn open(s: *Shell, menu: Menu, at: [2]i32) void {
        s.menu = menu;
        s.at = at;
        s.fresh = true;
        s.accept = false;
        s.chosen = if (menu == .ring) bars.none else 0;
        s.step = 0;
        s.words = .{};
    }

    /// Explica un botón cuando el ratón está encima.
    pub fn explain(s: *Shell, u: *const Ui, r: Rect, name: []const u8, keys: []const u8, below: bool) void {
        if (s.menu != .none or !u.hot(r)) return;
        s.tip = .{ .bytes = name.ptr, .len = name.len };
        s.tip_keys = .{ .bytes = keys.ptr, .len = keys.len };
        s.tip_at = r;
        s.tip_below = below;
    }
};

pub const Command = struct {
    /// Vacío: una raya.
    name: []const u8 = "",
    icon: Icon = .none,
    order: Order = .none,
    value: u32 = 0,
    keys: []const u8 = "",
};

fn key(name: []const u8, icon: Icon, letter: u32, keys: []const u8) Command {
    return .{ .name = name, .icon = icon, .order = .key, .value = letter, .keys = keys };
}

const line: Command = .{};

pub const file = [_]Command{
    .{ .name = "Nuevo", .icon = .file, .order = .new, .keys = "Ctrl N" },
    .{ .name = "Abrir o importar...", .icon = .folder, .order = .open, .keys = "Ctrl O" },
    .{ .name = "Añadir sonido...", .icon = .film, .order = .open_sound },
    .{ .name = "Imagen o vídeo al montaje...", .icon = .image, .order = .open_clip },
    .{ .name = "Título al montaje", .icon = .letter, .order = .add_title },
    .{ .name = "Color al montaje", .icon = .image, .order = .add_card },
    line,
    .{ .name = "Guardar", .icon = .save, .order = .save, .keys = "Ctrl S" },
    .{ .name = "Guardar como...", .order = .save_as, .keys = "Ctrl Mayús S" },
    line,
    .{ .name = "Exportar modelo...", .icon = .export_, .order = .export_model },
    .{ .name = "Exportar imagen...", .icon = .image, .order = .export_image, .keys = "F12" },
    .{ .name = "Exportar animación...", .icon = .film, .order = .export_sequence },
    .{ .name = "Exportar juego...", .icon = .pad, .order = .export_game },
    line,
    .{ .name = "Pantalla de inicio", .icon = .image, .order = .welcome },
    .{ .name = "Cerrar", .icon = .exit, .order = .close },
};

pub const change = [_]Command{
    .{ .name = "Deshacer", .icon = .undo, .order = .undo, .keys = "Ctrl Z" },
    .{ .name = "Rehacer", .icon = .redo, .order = .redo, .keys = "Ctrl Y" },
    line,
    .{ .name = "Copiar", .icon = .copy, .order = .copy, .keys = "Ctrl C" },
    .{ .name = "Cortar", .order = .cut, .keys = "Ctrl X" },
    .{ .name = "Pegar", .icon = .file, .order = .paste, .keys = "Ctrl V" },
    line,
    .{ .name = "Cambiar nombre", .icon = .pencil, .order = .rename, .value = bars.none, .keys = "F2" },
    .{ .name = "Buscar una acción...", .icon = .search, .order = .search, .keys = "F3" },
    .{ .name = "Menú en círculo", .icon = .all, .order = .ring, .keys = "W" },
    line,
    .{ .name = "Preferencias...", .icon = .gear, .order = .settings, .keys = "Ctrl ," },
};

/// En la barra de herramientas solo caben las primeras.
pub const common = add[0..12];
pub const add = [_]Command{
    .{ .name = "Cubo", .icon = .cube, .order = .shape, .value = 0 },
    .{ .name = "Esfera", .icon = .sphere, .order = .shape, .value = 1 },
    .{ .name = "Cilindro", .icon = .cylinder, .order = .shape, .value = 2 },
    .{ .name = "Cono", .icon = .cone, .order = .shape, .value = 3 },
    .{ .name = "Toro", .icon = .torus, .order = .shape, .value = 4 },
    .{ .name = "Plano", .icon = .plane, .order = .shape, .value = 5 },
    .{ .name = "Texto", .icon = .letter, .order = .letters },
    line,
    .{ .name = "Tubo", .icon = .curve, .order = .add_curve, .value = 0 },
    .{ .name = "Cinta", .icon = .curve, .order = .add_curve, .value = 1 },
    .{ .name = "Torno", .icon = .vase, .order = .add_curve, .value = 2 },
    .{ .name = "Perfil con grosor", .icon = .star, .order = .add_curve, .value = 3 },
    line,
    .{ .name = "Cápsula", .icon = .capsule, .order = .shape, .value = 6 },
    .{ .name = "Tubo hueco", .icon = .tube, .order = .shape, .value = 7 },
    .{ .name = "Muelle", .icon = .spring, .order = .shape, .value = 8 },
    .{ .name = "Engranaje", .icon = .gear, .order = .shape, .value = 9 },
    .{ .name = "Escalera", .icon = .stairs, .order = .shape, .value = 10 },
    .{ .name = "Terreno", .icon = .terrain, .order = .shape, .value = 11 },
};

pub const transforms = [_]Command{
    .{ .name = "Mover", .icon = .move, .order = .tool, .value = 0, .keys = "G" },
    .{ .name = "Rotar", .icon = .rotate, .order = .tool, .value = 1, .keys = "R" },
    .{ .name = "Escalar", .icon = .scale, .order = .tool, .value = 2, .keys = "S" },
};
pub const box: Command = .{ .name = "Recuadro", .icon = .box, .order = .box, .keys = "C" };

pub const magnet: Command = .{ .name = "Imán: a pasos exactos", .icon = .magnet, .order = .magnet, .keys = "Mayús Tab" };

pub const on_whole = [_]Command{
    .{ .name = "Duplicar", .icon = .copy, .order = .duplicate, .keys = "Mayús D" },
    .{ .name = "Subdividir", .icon = .grid, .order = .subdivide },
    .{ .name = "Borrar", .icon = .trash, .order = .delete, .keys = "X" },
};

const on_objects = transforms ++ [_]Command{
    line,
    on_whole[0],
    on_whole[1],
    .{ .name = "Reducir triángulos a la mitad", .icon = .reduce, .order = .reduce, .value = 50 },
    .{ .name = "Rehacer malla", .icon = .remesh, .order = .remesh, .value = 64 },
    .{ .name = "Aplicar escala", .icon = .scale, .order = .apply_scale, .keys = "Ctrl A" },
    .{ .name = "Poner clave", .icon = .key, .order = .insert_key, .keys = "I" },
    .{ .name = "Dejar caer", .icon = .drop, .order = .drop, .keys = "Fin" },
    .{ .name = "Ceñir al último elegido", .icon = .fit, .order = .fit },
    line,
    .{ .name = "Agrupar", .icon = .folder, .order = .group, .keys = "Ctrl G" },
    .{ .name = "Colgar del último", .icon = .nodes, .order = .adopt, .value = bars.none, .keys = "Ctrl P" },
    .{ .name = "Soltar del padre", .order = .release, .keys = "Ctrl Mayús P" },
    .{ .name = "Elegir también los hijos", .order = .children },
    line,
    .{ .name = "Unir sólidos", .icon = .join, .order = .solid, .value = 0, .keys = "Ctrl +" },
    .{ .name = "Restar sólidos", .icon = .subtract, .order = .solid, .value = 1, .keys = "Ctrl -" },
    .{ .name = "Dejar lo común", .icon = .common, .order = .solid, .value = 2 },
    .{ .name = "Unir sin aplicar", .icon = .join, .order = .link, .value = 0 },
    .{ .name = "Restar sin aplicar", .icon = .subtract, .order = .link, .value = 1, .keys = "Mayús -" },
    .{ .name = "Lo común sin aplicar", .icon = .common, .order = .link, .value = 2 },
    line,
    .{ .name = "Repetir", .icon = .clones, .order = .grow_clones },
    .{ .name = "Poner pelo", .icon = .hair, .order = .grow_hair },
    .{ .name = "Echar partículas", .icon = .particles, .order = .grow_swarm },
    .{ .name = "Romper en pedazos", .icon = .shatter, .order = .shatter },
    .{ .name = "Llevar por la curva", .icon = .curve, .order = .ride },
    .{ .name = "Cámara por la curva", .icon = .film, .order = .ride_camera },
    line,
    .{ .name = "Todo o nada", .icon = .all, .order = .select_all, .keys = "A" },
    box,
    .{ .name = "Ocultar", .icon = .eye_off, .order = .hide, .keys = "Mayús H" },
    .{ .name = "Mostrar todo", .icon = .eye, .order = .show_all, .keys = "Ctrl H" },
    line,
    on_whole[2],
};

pub const modeling = [_]Command{
    key("Extruir", .extrude, 'E', "E"),
    key("Insertar", .inset, 'I', "I"),
    key("Biselar", .bevel, 'B', "B"),
    key("Corte bucle", .loop, 'K', "K"),
    key("Cuchillo", .knife, 'L', "L"),
    key("Crear cara", .face, 'F', "F"),
    key("Fusionar", .merge, 'M', "M"),
    key("Tender puente", .bridge, 'J', "J"),
};
/// En el orden de `reach.How`.
pub const spreading = [_]Command{
    .{ .name = "Crecer", .icon = .grow, .order = .spread, .value = 0, .keys = "Ctrl +" },
    .{ .name = "Encoger", .icon = .shrink, .order = .spread, .value = 1, .keys = "Ctrl -" },
    .{ .name = "Pieza entera", .icon = .linked, .order = .spread, .value = 2, .keys = "Ctrl L" },
    .{ .name = "Invertir", .icon = .invert, .order = .spread, .value = 3, .keys = "Ctrl I" },
    .{ .name = "Bucle", .icon = .loop, .order = .spread, .value = 4, .keys = "Doble clic" },
    .{ .name = "Anillo", .icon = .ring_, .order = .spread, .value = 5, .keys = "Ctrl doble clic" },
};
/// Arreglos de la malla.
pub const mending = [_]Command{
    .{ .name = "Relajar", .icon = .relax, .order = .relax, .keys = "T" },
    .{ .name = "Dar la vuelta", .icon = .flip, .order = .flip },
    .{ .name = "Caras hacia fuera", .icon = .outward, .order = .outward },
    .{ .name = "Separar", .icon = .separate, .order = .separate, .keys = "P" },
};
pub const soft: Command = .{ .name = "Influencia suave", .icon = .soft, .order = .soft, .keys = "O" };

const on_mesh = transforms ++ [_]Command{ soft, line } ++ modeling ++ [_]Command{line} ++ mending ++ [_]Command{
    line,
    key("Todo o nada", .all, 'A', "A"),
    box,
} ++ spreading ++ [_]Command{
    line,
    key("Borrar", .trash, interface.delete, "X"),
};

pub const elements = [_]Command{
    key("Vértices", .vertex, '1', "1"),
    key("Aristas", .edge, '2', "2"),
    key("Caras", .face, '3', "3"),
};

pub const brushes = [_]Command{
    .{ .name = "Inflar", .icon = .inflate, .order = .brush, .value = 0, .keys = "1" },
    .{ .name = "Suavizar", .icon = .smooth, .order = .brush, .value = 1, .keys = "2" },
    .{ .name = "Arrastrar", .icon = .grab, .order = .brush, .value = 2, .keys = "3" },
    .{ .name = "Aplanar", .icon = .flatten, .order = .brush, .value = 3, .keys = "4" },
    .{ .name = "Pellizcar", .icon = .pinch, .order = .brush, .value = 4, .keys = "5" },
    .{ .name = "Capas", .icon = .layer, .order = .brush, .value = 5, .keys = "6" },
    .{ .name = "Surco", .icon = .crease, .order = .brush, .value = 6, .keys = "7" },
    .{ .name = "Raspar", .icon = .scrape, .order = .brush, .value = 7, .keys = "8" },
    .{ .name = "Torcer", .icon = .twist, .order = .brush, .value = 8, .keys = "9" },
};
pub const details = [_]Command{
    .{ .name = "Más detalle", .icon = .grid, .order = .subdivide },
    .{ .name = "Rehacer malla", .icon = .remesh, .order = .remesh, .value = 128 },
    .{ .name = "Detalle dinámico", .icon = .spark, .order = .dynamic, .keys = "D" },
};
/// En el orden de `comb.Kind`.
pub const combs = [_]Command{
    .{ .name = "Peinar", .icon = .comb, .order = .comb, .value = 0, .keys = "1" },
    .{ .name = "Cortar", .icon = .cut, .order = .comb, .value = 1, .keys = "2" },
    .{ .name = "Alargar", .icon = .longer, .order = .comb, .value = 2, .keys = "3" },
    .{ .name = "Levantar", .icon = .lift, .order = .comb, .value = 3, .keys = "4" },
    .{ .name = "Alisar", .icon = .smooth, .order = .comb, .value = 4, .keys = "5" },
};
const on_hair = combs ++ [_]Command{ line, .{ .name = "Quitar lo peinado", .icon = .undo, .order = .uncomb } };
const on_clay = brushes ++ [_]Command{line} ++ details;

pub const tasks = [_]Command{
    .{ .name = "Crear", .icon = .bone, .order = .task, .value = 0, .keys = "1" },
    .{ .name = "Posar", .icon = .rotate, .order = .task, .value = 1, .keys = "2" },
    .{ .name = "Pesos", .icon = .brush, .order = .task, .value = 2, .keys = "3" },
};
pub const building = [_]Command{
    .{ .name = "Otra cadena", .icon = .plus, .order = .new_chain, .keys = "Esc" },
    .{ .name = "Borrar hueso", .icon = .trash, .order = .delete_bone, .keys = "X" },
};
pub const posing = [_]Command{
    .{ .name = "Poner clave", .icon = .key, .order = .key_pose, .keys = "I" },
    .{ .name = "Reposo", .icon = .undo, .order = .rest, .keys = "R" },
};
pub const painting = [_]Command{
    .{ .name = "Añadir peso", .icon = .plus, .order = .paint, .value = 0 },
    .{ .name = "Quitar peso", .icon = .close, .order = .paint, .value = 1 },
    .{ .name = "Igualar peso", .icon = .smooth, .order = .paint, .value = 2 },
};
const while_building = tasks ++ [_]Command{line} ++ building;
const while_posing = tasks ++ [_]Command{line} ++ posing;
const while_painting = tasks ++ [_]Command{line} ++ painting;

pub const modes = [_]Command{
    .{ .name = "Objeto", .icon = .cube, .order = .mode, .value = 0 },
    .{ .name = "Edición", .icon = .edit, .order = .mode, .value = 1, .keys = "Tab" },
    .{ .name = "Escultura", .icon = .brush, .order = .mode, .value = 2, .keys = "E" },
    .{ .name = "Esqueleto", .icon = .bone, .order = .mode, .value = 3, .keys = "H" },
    .{ .name = "Peinado", .icon = .comb, .order = .mode, .value = 4, .keys = "P" },
};

pub const live: Command = .{ .name = "Render en vivo", .icon = .light, .order = .live, .keys = "V" };
/// Cómo se ve la escena, en el orden de `look.Style` y con el render al final.
pub const styles = [_]Command{
    .{ .name = "Alambre", .icon = .world, .order = .style, .value = 2, .keys = "Z" },
    .{ .name = "Sólido", .icon = .ball, .order = .style, .value = 0, .keys = "Z" },
    .{ .name = "Materiales con luz", .icon = .material, .order = .style, .value = 1, .keys = "Z" },
    live,
};
pub const denoise: Command = .{ .name = "Quitar ruido", .icon = .clean, .order = .denoise };
pub const timeline: Command = .{ .name = "Animación", .icon = .film, .order = .timeline };
pub const nodes: Command = .{ .name = "Nodos del material", .icon = .nodes, .order = .nodes, .value = 0, .keys = "N" };
pub const shelf: Command = .{ .name = "Biblioteca de materiales", .icon = .shelf, .order = .shelf, .keys = "Mayús M" };
const composing: Command = .{ .name = "Composición de la imagen", .icon = .nodes, .order = .nodes, .value = 1, .keys = "Mayús N" };
pub const play: Command = .{ .name = "Jugar", .icon = .play, .order = .walk, .keys = "F5" };
pub const script: Command = .{ .name = "Código de los scripts", .icon = .code, .order = .code, .keys = "F4" };
pub const split: Command = .{ .name = "Cuatro vistas", .icon = .panes, .order = .split, .keys = "Q" };

pub const sides = [_]Command{
    .{ .name = "Vista frontal", .order = .look, .value = 0, .keys = "Num 1" },
    .{ .name = "Vista trasera", .order = .look, .value = 1, .keys = "Ctrl Num 1" },
    .{ .name = "Vista derecha", .order = .look, .value = 2, .keys = "Num 3" },
    .{ .name = "Vista izquierda", .order = .look, .value = 3, .keys = "Ctrl Num 3" },
    .{ .name = "Vista superior", .order = .look, .value = 4, .keys = "Num 7" },
    .{ .name = "Vista inferior", .order = .look, .value = 5, .keys = "Ctrl Num 7" },
};
const seeing = [_]Command{ play, script } ++ styles ++ [_]Command{
    denoise,
    timeline,
    shelf,
    nodes,
    composing,
    .{ .name = "Reproducir o parar", .icon = .play, .order = .play, .keys = "Espacio" },
    line,
    .{ .name = "Encuadrar", .icon = .frame, .order = .focus, .keys = "F" },
    .{ .name = "Vista ortográfica", .icon = .cube, .order = .flat, .keys = "Num 5" },
    split,
} ++ sides;

/// Los menús en círculo: lo que más se usa en cada momento, siempre en el mismo sitio, para
/// que la mano lo aprenda. El primero va arriba y los demás siguen al reloj.
const around_whole = [_]Command{
    transforms[0],
    transforms[1],
    transforms[2],
    on_whole[0],
    modes[1],
    .{ .name = "Encuadrar", .icon = .frame, .order = .focus, .keys = "F" },
    shelf,
    .{ .name = "Ocultar", .icon = .eye_off, .order = .hide, .keys = "Mayús H" },
};
const around_mesh = [_]Command{ modeling[0], modeling[1], modeling[2], modeling[3], elements[2], elements[1], elements[0], modeling[4] };
const around_clay = brushes[0..7].* ++ [_]Command{details[1]};
const around_pose = tasks ++ posing;
const around_bones = tasks ++ building;
const around_weights = tasks ++ painting;

fn circle(g: *const Given) []const Command {
    return switch (g.mode) {
        .object => if (g.document.history.selection.items.len == 0) add[0..7] else &around_whole,
        .edit => &around_mesh,
        .sculpt => &around_clay,
        .comb => &on_hair_ring,
        .skeleton => switch (g.task) {
            .build => &around_bones,
            .pose => &around_pose,
            .paint => &around_weights,
        },
    };
}
const on_hair_ring = combs ++ [_]Command{on_hair[on_hair.len - 1]};

/// Lo que se puede hacer con lo elegido.
fn acting(g: *const Given) []const Command {
    return switch (g.mode) {
        .object => &on_objects,
        .edit => &on_mesh,
        .sculpt => &on_clay,
        .comb => &on_hair,
        .skeleton => switch (g.task) {
            .build => &while_building,
            .pose => &while_posing,
            .paint => &while_painting,
        },
    };
}

/// Cómo se llama su menú.
pub fn acts(g: *const Given) []const u8 {
    return switch (g.mode) {
        .object => "Objeto",
        .edit => "Malla",
        .sculpt => "Escultura",
        .comb => "Pelo",
        .skeleton => "Esqueleto",
    };
}

fn listed(menu: Menu, g: *const Given) []const Command {
    return switch (menu) {
        .none, .search, .settings, .welcome, .ring => &.{},
        .file => &file,
        .change => &change,
        .add => &add,
        .act => acting(g),
        // Sin nada elegido, lo que tiene sentido es añadir algo.
        .context => if (g.mode == .object and g.document.history.selection.items.len == 0) &add else acting(g),
        .view => &seeing,
    };
}

/// Si es algo que está puesto, o en lo que se está.
pub fn isOn(c: Command, g: *const Given) bool {
    return switch (c.order) {
        .live => g.live,
        .denoise => g.denoise,
        .style => !g.live and g.style == c.value,
        .shelf => g.shelf,
        .code => g.code,
        .magnet => g.magnet,
        .soft => g.soft,
        .timeline => g.timeline,
        .nodes => g.nodes == c.value + 1,
        .box => g.boxing,
        .flat => g.flat,
        .split => g.split,
        .mode => c.value == @intFromEnum(g.mode),
        .task => c.value == @intFromEnum(g.task),
        else => false,
    };
}

// ------------------------------------------------------------------ el buscador

/// Más de lo que nunca se encuentra.
const room_for = 96;

/// Letra sin acento y en minúscula.
fn plain(letter: u21) u21 {
    return switch (letter) {
        'A'...'Z' => letter + 32,
        0xC1, 0xE1 => 'a',
        0xC9, 0xE9 => 'e',
        0xCD, 0xED => 'i',
        0xD3, 0xF3 => 'o',
        0xDA, 0xFA, 0xDC, 0xFC => 'u',
        0xD1, 0xF1 => 'n',
        else => letter,
    };
}

pub fn has(words: []const u8, part: []const u8) bool {
    var from = std.unicode.Utf8View.initUnchecked(words).iterator();
    while (true) {
        var a = from;
        var b = std.unicode.Utf8View.initUnchecked(part).iterator();
        while (b.nextCodepoint()) |wanted| {
            if (plain(a.nextCodepoint() orelse return false) != plain(wanted)) break;
        } else return true;
        _ = from.nextCodepoint();
    }
}

fn find(part: []const u8, g: *const Given, out: *[room_for]Command) []const Command {
    var n: usize = 0;
    const all = [_][]const Command{ acting(g), if (g.mode == .object) &add else if (g.mode == .edit) &elements else &.{}, &modes, &seeing, &change, &file };
    for (all) |list| for (list) |c| {
        if (c.name.len == 0 or c.order == .search or !has(c.name, part) or n == out.len) continue;
        out[n] = c;
        n += 1;
    };
    return out[0..n];
}

// -------------------------------------------------------------------- lo de encima

/// Más filas no se ven a la vez en el buscador.
const most_found = 12;

const Popup = struct {
    u: *Ui,
    s: *Shell,
    g: *const Given,
    act: *bars.Act,
    text: i32,

    fn frame(p: *Popup, r: Rect) void {
        const c = p.u.canvas;
        const radius = p.u.corner() + 2;
        c.shadow(r, p.text);
        c.round(r.inset(-1), radius + 1, interface.outline);
        c.card(r, radius, interface.popup, interface.header);
    }

    /// Dentro de la ventana, si cabe.
    fn inside(p: *Popup, x: i32, y: i32, w: i32, h: i32) Rect {
        const all = p.u.canvas.clip;
        return .{ .x = @max(@min(x, all.x + all.w - w - 2), all.x), .y = @max(@min(y, all.y + all.h - h - 2), all.y), .w = w, .h = h };
    }

    fn rows(p: *Popup, list: []const Command, r: Rect, first: usize) void {
        const u = p.u;
        const s = p.s;
        const high = p.tallness();
        const pad = @divTrunc(p.text, 2);
        // La fila marcada sigue a las flechas, y al ratón cuando se mueve.
        if (list.len > 0) {
            const n: i32 = @intCast(list.len);
            var at: i32 = @min(@as(i32, @intCast(@min(s.chosen, 1 << 20))), n - 1);
            at = @mod(at + s.step, n);
            if (list[@intCast(at)].name.len == 0) at = @mod(at + (if (s.step < 0) @as(i32, -1) else 1), n);
            s.chosen = @intCast(at);
        }
        s.step = 0;
        const moved = u.input.drag[0] != 0 or u.input.drag[1] != 0 or u.input.pressed;
        var y = r.y;
        for (list[first..], first..) |c, i| {
            if (c.name.len == 0) {
                u.canvas.fill(.{ .x = r.x + pad, .y = y + 2, .w = r.w - pad * 2, .h = 1 }, interface.control);
                y += 5;
                continue;
            }
            const own: Rect = .{ .x = r.x + 3, .y = y, .w = r.w - 6, .h = high };
            if (y + high > r.y + r.h) break;
            y += high;
            u.note(c.name, own);
            const hover = u.hot(own);
            if (hover and moved) s.chosen = @intCast(i);
            const marked = s.chosen == i;
            if (marked) u.canvas.round(own, u.corner(), interface.accent);
            const on = isOn(c, p.g);
            const place: Rect = .{ .x = own.x + 5, .y = own.y + @divTrunc(high - p.text, 2), .w = p.text, .h = p.text };
            if (on and !marked) u.canvas.round(place.inset(-2), u.corner(), interface.accent);
            const ink: u32 = if (marked) interface.on_accent else interface.text_color;
            u.canvas.icon(if (c.icon == .none and on) .dots else c.icon, place, if (on) interface.on_accent else ink);
            const x = own.x + p.text + 14;
            const wide = u.font.width(c.keys);
            u.label(.{ .x = x, .y = own.y, .w = own.x + own.w - x - wide - 12, .h = high }, c.name, ink);
            u.label(.{ .x = own.x + own.w - wide - 8, .y = own.y, .w = wide + 8, .h = high }, c.keys, if (marked) ink else interface.dim);
            if ((hover and u.input.pressed and !s.fresh) or (marked and s.accept)) {
                s.menu = .none;
                p.act.ask(c.order, c.value);
            }
        }
    }

    fn tallness(p: *const Popup) i32 {
        return p.text + 7;
    }

    fn drop(p: *Popup) Rect {
        const list = listed(p.s.menu, p.g);
        var w: i32 = p.text * 11;
        var h: i32 = 6;
        for (list) |c| {
            w = @max(w, p.u.font.width(c.name) + p.u.font.width(c.keys) + p.text * 4);
            h += if (c.name.len == 0) 5 else p.tallness();
        }
        const r = p.inside(p.s.at[0], p.s.at[1], w, h);
        p.frame(r);
        p.rows(list, .{ .x = r.x, .y = r.y + 3, .w = r.w, .h = r.h - 3 }, 0);
        return r;
    }

    /// Se elige con la dirección en la que se mueve el ratón, esté lo lejos que esté.
    fn ring(p: *Popup) Rect {
        const u = p.u;
        const s = p.s;
        const all = u.canvas.clip;
        const list = circle(p.g);
        const n: f32 = @floatFromInt(list.len);
        const high = p.text + 12;
        const wide = p.text * 5;
        const tall = p.text * 5;
        // Con sitio para lo más largo a los lados, si lo hay.
        const room = wide + p.text * 10;
        const x = @max(@min(s.at[0], all.x + all.w - room), all.x + @min(room, @divTrunc(all.w, 2)));
        const y = @max(@min(s.at[1], all.y + all.h - tall - high), all.y + @min(tall + high, @divTrunc(all.h, 2)));
        const middle = [2]f32{ @floatFromInt(x), @floatFromInt(y) };
        // Hacia dónde se ha movido desde que se abrió: cerca del borde no es desde el centro.
        const dx: f32 = @floatFromInt(u.input.mouse[0] - s.at[0]);
        const dy: f32 = @floatFromInt(u.input.mouse[1] - s.at[1]);
        const size: f32 = @floatFromInt(p.text);
        const turn = std.math.tau / n;
        const away = std.math.hypot(dx, dy);
        const pointed = away > size * 0.8;
        if (pointed) {
            s.chosen = @intFromFloat(@mod(@round(std.math.atan2(dx, -dy) / turn), n));
        } else if (s.step != 0) {
            const at: i32 = if (s.chosen >= list.len) (if (s.step > 0) -1 else 0) else @intCast(s.chosen);
            s.chosen = @intCast(@mod(at + s.step, @as(i32, @intCast(list.len))));
        }
        s.step = 0;
        const c = u.canvas;
        c.disc(middle, size * 1.15, interface.outline);
        c.disc(middle, size * 1.1, interface.popup);
        c.disc(middle, size * 0.72, interface.control);
        for (list, 0..) |item, i| {
            const angle = turn * @as(f32, @floatFromInt(i));
            const side = @sin(angle);
            const up = -@cos(angle);
            const marked = s.chosen == i;
            if (marked) {
                const out = size * 1.55;
                c.stroke(.{ middle[0] + side * size * 0.9, middle[1] + up * size * 0.9 }, .{ middle[0] + side * out, middle[1] + up * out }, 4, interface.accent);
                c.disc(.{ middle[0] + side * size * 0.9, middle[1] + up * size * 0.9 }, size * 0.24, interface.accent);
            }
            const w = p.text + 24 + u.font.width(item.name) + (if (item.keys.len > 0) u.font.width(item.keys) + 12 else 0);
            const px: i32 = x + @as(i32, @intFromFloat(side * @as(f32, @floatFromInt(wide))));
            const py: i32 = y + @as(i32, @intFromFloat(up * @as(f32, @floatFromInt(tall))));
            const own: Rect = .{
                .x = if (side > 0.2) px else if (side < -0.2) px - w else px - @divTrunc(w, 2),
                .y = py - @divTrunc(high, 2),
                .w = w,
                .h = high,
            };
            u.note(item.name, own);
            const on = isOn(item, p.g);
            const radius = @divTrunc(high, 2);
            c.round(own.inset(-1), radius + 1, if (on) interface.accent else interface.outline);
            c.round(own, radius, if (marked) interface.accent else interface.popup);
            const ink: u32 = if (marked) interface.on_accent else interface.text_color;
            const left = own.x + 10;
            c.icon(item.icon, .{ .x = left, .y = own.y + 6, .w = p.text, .h = p.text }, ink);
            const after = left + p.text + 6;
            u.label(.{ .x = after, .y = own.y, .w = own.x + w - after, .h = high }, item.name, ink);
            const keys = u.font.width(item.keys);
            u.label(.{ .x = own.x + w - keys - 9, .y = own.y, .w = keys + 2, .h = high }, item.keys, if (marked) ink else interface.dim);
        }
        if (s.chosen < list.len and ((pointed and u.input.pressed and !s.fresh) or s.accept)) {
            s.menu = .none;
            p.act.ask(list[s.chosen].order, list[s.chosen].value);
        } else if (u.input.pressed and !s.fresh) s.menu = .none;
        return all;
    }

    fn search(p: *Popup) Rect {
        const all = p.u.canvas.clip;
        const w = @min(p.text * 24, all.w);
        const high_ = p.tallness();
        var room: [room_for]Command = undefined;
        const list = find(p.s.words.slice(), p.g, &room);
        const lines: i32 = @intCast(std.math.clamp(list.len, 1, most_found));
        const r = p.inside(all.x + @divTrunc(all.w - w, 2), all.y + @divTrunc(all.h, 6), w, high_ * (lines + 1) + 14);
        p.frame(r);
        p.u.entry(.{ .x = r.x + 5, .y = r.y + 5, .w = r.w - 10, .h = high_ }, p.s.words.slice(), "Escribe lo que quieres hacer");
        const below: Rect = .{ .x = r.x, .y = r.y + high_ + 9, .w = r.w, .h = high_ * lines };
        if (list.len == 0) p.u.label(.{ .x = r.x + 12, .y = below.y, .w = r.w - 24, .h = high_ }, "No hay nada con ese nombre", interface.dim);
        // Con las flechas se llega más allá de lo que cabe.
        const after = @min(@as(usize, @intCast(@max(@as(i64, @min(p.s.chosen, room_for)) + p.s.step, 0))), list.len -| 1);
        p.rows(list, below, after -| (most_found - 1));
        return r;
    }

    fn tip(p: *Popup) void {
        const s = p.s;
        const name = s.tip.slice();
        const keys = s.tip_keys.slice();
        const pad = @divTrunc(p.text, 2);
        const wide = p.u.font.width(keys);
        const w = p.u.font.width(name) + pad * 2 + if (keys.len > 0) wide + pad * 2 else 0;
        const h = p.text + pad;
        const at = s.tip_at;
        const r = if (s.tip_below)
            p.inside(at.x, at.y + at.h + 7, w, h)
        else
            p.inside(at.x + at.w + 9, at.y + @divTrunc(at.h - h, 2), w, h);
        p.frame(r);
        p.u.label(.{ .x = r.x + pad, .y = r.y, .w = r.w, .h = h }, name, interface.text_color);
        if (keys.len == 0) return;
        const cap: Rect = .{ .x = r.x + r.w - wide - pad - 5, .y = r.y + 3, .w = wide + 10, .h = h - 6 };
        p.u.canvas.round(cap, p.u.corner(), interface.control);
        p.u.label(.{ .x = cap.x + 5, .y = cap.y, .w = cap.w, .h = cap.h }, keys, interface.dim);
    }
};

/// Lo último que se dibuja: el menú abierto, o la explicación de un botón.
export fn edilpir_popups(u: *Ui, g: *const Given, s: *Shell, taste: *settings.Taste, page: *welcome.Page, act: *bars.Act) void {
    act.* = .{};
    var p: Popup = .{ .u = u, .s = s, .g = g, .act = act, .text = @intCast(u.font.height) };
    if (s.menu != .none) {
        const r = switch (s.menu) {
            .search => p.search(),
            .ring => p.ring(),
            .settings => settings.window(u, s, taste),
            .welcome => welcome.window(u, s, page, act),
            else => p.drop(),
        };
        if (u.input.pressed and !s.fresh and !r.contains(u.input.mouse)) s.menu = .none;
    } else if (s.tip.len > 0) p.tip();
    s.fresh = false;
    s.accept = false;
}

export fn edilpir_menu_open(s: *Shell, menu: Menu, at: *const [2]i32) void {
    s.open(menu, at.*);
    // Lo que se pulse a partir de ahora ya es para él.
    s.fresh = false;
}

/// Tecla para el buscador de la lista de objetos.
export fn edilpir_filter_key(s: *Shell, code: u32) void {
    switch (code) {
        interface.escape => {
            s.filter = .{};
            s.filtering = false;
        },
        interface.enter, interface.tab => s.filtering = false,
        interface.backspace => interface.eraseWords(&s.filter),
        else => {},
    }
}

/// Tecla para el menú abierto.
export fn edilpir_menu_key(s: *Shell, code: u32) void {
    switch (code) {
        interface.escape => s.menu = .none,
        interface.enter => s.accept = true,
        interface.up => s.step -= 1,
        interface.down => s.step += 1,
        interface.backspace => {
            interface.eraseWords(&s.words);
            s.chosen = 0;
        },
        else => {},
    }
}

test "el buscador no distingue acentos ni mayúsculas" {
    try std.testing.expect(has("Buscar una acción", "ACCION"));
    try std.testing.expect(has("Duplicar", ""));
    try std.testing.expect(has("Añadir peso", "anad"));
    try std.testing.expect(!has("Mover", "moverse"));
    try std.testing.expect(!has("", "a"));
}

test "cada acción dice qué hace y ninguna está dos veces en su lista" {
    const lists = [_][]const Command{ &file, &change, &add, &on_objects, &on_mesh, &on_clay, &while_building, &while_posing, &while_painting, &seeing, &modes };
    for (lists) |list| for (list, 0..) |c, i| {
        if (c.name.len == 0) continue;
        try std.testing.expect(c.order != .none);
        for (list[0..i]) |other| try std.testing.expect(c.order != other.order or c.value != other.value);
    };
}
