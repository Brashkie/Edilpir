//! El panel de nodos: los del material de un objeto, los de la composición y los de lo que hace
//! un objeto al jugar.
//!
//! Dibuja y cambia una copia de los nodos; quien llama la aplica con su historial. El
//! estado del panel es de quien llama y coincide con el de `crates/app/src/editor/nodes.rs`.

const std = @import("std");
const shader = @import("shader.zig");
const compose = @import("compose.zig");
const behave = @import("behave.zig");
const wiring = @import("wiring.zig");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const Track = @import("track.zig").Track;
const Ui = interface.Ui;
const Rect = interface.Rect;
const none = wiring.none;
const F2 = [2]f32;

/// Ancho de un nodo y de los botones de la izquierda, en alturas de letra.
const wide = 10.5;
const shelf_wide = 19;
const rows_tall = 15;
const wire = 0xB9BDC7;
/// El de las claves, como en la línea de tiempo.
const key_color = 0xFFA028;
/// Las cabeceras: lo que sale, lo que dibuja, y lo que cambia otra cosa.
const heads = [3]u32{ 0x7A3B3B, 0x3B6A4A, 0x3E5277 };

const State = extern struct {
    /// Lo que se ha movido el fondo, en alturas de letra.
    pan: F2 = .{ 0, 0 },
    /// Pasos de rueda pendientes, a lo ancho y a lo alto.
    wheel: F2 = .{ 0, 0 },
    /// Lo que se arrastra: un nodo, un cable que sale de él, o el fondo.
    what: enum(u32) { none, node, wire, back } = .none,
    which: u32 = 0,
    /// Objeto que se está viendo, o `none`.
    seen: u32 = none,
    /// Qué lista se ve.
    list: enum(u32) { material, compose, play } = .material,
};

const Given = extern struct {
    r: Rect,
    gap: i32,
    /// Objeto elegido, o `none`. En la composición, siempre el mismo número.
    object: u32,
    name: bars.Text,
    /// Fotograma actual y objeto elegido, aunque se vea la composición, o `none`.
    frame: u32,
    chosen: u32,
    /// Cuántas cosas hay en el montaje.
    clips: u32,
    /// Por nodo, cómo se llama lo que muestra, si lo hay.
    shows: [wiring.most]bars.Text,
};

/// Lo que se cambia, además de los nodos.
const Extra = extern struct {
    /// Las claves de cada nodo. Los materiales no tienen.
    moves: [wiring.most]Track,
    /// Fotograma al que ir, o `none`.
    go: u32,
};

/// Conexiones (entrada y nodo) y valores (hueco y números) de un nodo de una receta.
fn Step(comptime Op: type) type {
    return struct { Op, u32, F2, []const [2]u32, []const struct { usize, []const f32 } };
}
fn Recipe(comptime Op: type) type {
    return struct { name: []const u8, steps: []const Step(Op) };
}

// -------------------------------------------------------------- los materiales

const Materials = struct {
    const Op = shader.Op;
    const Node = shader.Node;
    const kinds = shader.kinds;
    const op_count = shader.op_count;
    const about = "";
    const keyed = false;
    const ready = "Materiales hechos";
    const empty = "Añade un nodo, o empieza por un material hecho";
    const short = .{ .{ Op.material, "Dibujo" }, .{ Op.edge, "Bordes" } };

    fn moves(_: Op) bool {
        return false;
    }

    fn refers(_: Op) bool {
        return false;
    }

    fn takesClips(_: Op) bool {
        return false;
    }

    fn makes(op: Op) bool {
        return switch (op) {
            .material, .color, .noise, .cells, .waves, .checker, .bricks => true,
            else => false,
        };
    }

    /// Lo añade y, si el color está libre, lo conecta a él.
    fn add(l: anytype, op: Op, at: F2) void {
        if (l.count == 0) {
            l.nodes[0] = .init(.output, 0, .{ at[0] + wide + 4, at[1] });
            l.count = 1;
        }
        if (l.count == wiring.most) return;
        const end = l.widen();
        l.nodes[l.count - 1] = .init(op, 0, at);
        if (end.links[0] == none and op != .place) end.links[0] = @intCast(l.count - 1);
        l.count += 1;
        l.changed = true;
    }

    const recipes = [_]Recipe(Op){
        .{ .name = "Madera", .steps = &.{
            .{ .waves, 1, .{ 0, 0 }, &.{}, &.{.{ 0, &.{ 4, 0.8 } }} },
            .{ .place, 0, .{ 0, 9 }, &.{}, &.{.{ 6, &.{ 30, 1.2, 30 } }} },
            .{ .ramp, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0.1, 0.9, 0.42, 0.2, 0.075, 0.17, 0.06, 0.02 } }} },
            .{ .noise, 0, .{ 13, 13 }, &.{.{ 0, 1 }}, &.{.{ 0, &.{ 1, 3 } }} },
            .{ .mix, 1, .{ 26, 0 }, &.{ .{ 0, 2 }, .{ 1, 3 } }, &.{.{ 6, &.{0.6} }} },
            .{ .output, 0, .{ 39, 0 }, &.{ .{ 0, 4 }, .{ 5, 3 } }, &.{.{ 0, &.{0.004} }} },
        } },
        .{ .name = "Mármol", .steps = &.{
            .{ .waves, 0, .{ 0, 0 }, &.{}, &.{.{ 0, &.{ 1, 2.8 } }} },
            .{ .ramp, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0, 0.14, 0.1, 0.1, 0.13, 0.86, 0.85, 0.82 } }} },
            .{ .output, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{} },
        } },
        .{ .name = "Óxido", .steps = &.{
            .{ .noise, 0, .{ 0, 0 }, &.{}, &.{.{ 0, &.{ 2.5, 7 } }} },
            .{ .noise, 0, .{ 0, 7 }, &.{}, &.{.{ 0, &.{ 14, 4 } }} },
            .{ .ramp, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0.42, 0.56 } }} },
            .{ .ramp, 0, .{ 13, 13 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{ 0.2, 0.8, 0.12, 0.03, 0.012, 0.45, 0.14, 0.03 } }} },
            .{ .mix, 0, .{ 26, 0 }, &.{ .{ 1, 3 }, .{ 2, 2 } }, &.{.{ 0, &.{ 0.56, 0.57, 0.58 } }} },
            .{ .ramp, 1, .{ 26, 9 }, &.{.{ 0, 2 }}, &.{.{ 1, &.{ 0, 1, 0.25, 0.25, 0.25, 0.9, 0.9, 0.9 } }} },
            .{ .math, 1, .{ 26, 21 }, &.{.{ 1, 2 }}, &.{} },
            .{ .math, 2, .{ 39, 13 }, &.{ .{ 0, 1 }, .{ 1, 2 } }, &.{} },
            .{ .output, 0, .{ 52, 0 }, &.{ .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 5, 7 } }, &.{.{ 0, &.{0.02} }} },
        } },
        .{ .name = "Ladrillo", .steps = &.{
            .{ .bricks, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .noise, 0, .{ 13, 9 }, &.{}, &.{.{ 0, &.{ 20, 3 } }} },
            .{ .bricks, 0, .{ 0, 13 }, &.{}, &.{.{ 1, &.{ 1, 1, 1, 0, 0, 0, 0.12, 0 } }} },
            .{ .mix, 1, .{ 13, 0 }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{} },
            .{ .output, 0, .{ 26, 0 }, &.{ .{ 0, 3 }, .{ 5, 2 } }, &.{.{ 0, &.{0.01} }} },
        } },
        .{ .name = "Piedra", .steps = &.{
            .{ .cells, 1, .{ 0, 0 }, &.{}, &.{.{ 0, &.{2.5} }} },
            .{ .cells, 2, .{ 0, 7 }, &.{}, &.{.{ 0, &.{2.5} }} },
            .{ .noise, 0, .{ 0, 14 }, &.{}, &.{.{ 0, &.{12} }} },
            .{ .ramp, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0.02, 0.14, 0.05, 0.05, 0.05 } }} },
            .{ .ramp, 1, .{ 13, 13 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{ 0, 1, 0.2, 0.19, 0.18, 0.5, 0.46, 0.41 } }} },
            .{ .mix, 1, .{ 26, 9 }, &.{ .{ 0, 4 }, .{ 1, 2 } }, &.{} },
            .{ .mix, 1, .{ 39, 0 }, &.{ .{ 0, 5 }, .{ 1, 3 } }, &.{.{ 6, &.{1} }} },
            .{ .output, 0, .{ 52, 0 }, &.{ .{ 0, 6 }, .{ 5, 3 } }, &.{} },
        } },
        .{ .name = "Cuero", .steps = &.{
            .{ .cells, 1, .{ 0, 0 }, &.{}, &.{.{ 0, &.{14} }} },
            .{ .ramp, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0, 0.35 } }} },
            .{ .ramp, 1, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{ 0, 1, 0.05, 0.015, 0.008, 0.24, 0.08, 0.035 } }} },
            .{ .ramp, 1, .{ 26, 13 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{ 0, 1, 0.8, 0.8, 0.8, 0.45, 0.45, 0.45 } }} },
            .{ .output, 0, .{ 39, 0 }, &.{ .{ 0, 2 }, .{ 1, 3 }, .{ 5, 1 } }, &.{.{ 0, &.{0.01} }} },
        } },
    };
};

// -------------------------------------------------------------- la composición

const Pictures = struct {
    const Op = compose.Op;
    const Node = compose.Node;
    const kinds = compose.kinds;
    const op_count = compose.op_count;
    const about = "Cambia la imagen entera, ya calculada";
    const keyed = true;
    const ready = "Aspectos hechos";
    const empty = "Añade un nodo, o empieza por un aspecto hecho";
    const short = .{ .{ Op.image, "Escena" }, .{ Op.balance, "Luces" }, .{ Op.key, "Buscar" }, .{ Op.flat, "Planos" }, .{ Op.clip, "Montaje" }, .{ Op.object, "Un objeto" } };
    const refers = compose.refers;

    fn takesClips(op: Op) bool {
        return op == .clip;
    }

    fn makes(op: Op) bool {
        return switch (op) {
            .image, .depth, .color, .shape, .clip, .object => true,
            else => false,
        };
    }

    /// Si sus valores se pueden animar.
    fn moves(op: Op) bool {
        return op != .image and !refers(op);
    }

    /// Lo que cambia la imagen se pone en el camino, justo antes del resultado; lo demás,
    /// suelto.
    fn add(l: anytype, op: Op, at: F2) void {
        if (l.count == 0) {
            l.nodes[0] = .init(.image, 0, at);
            l.nodes[1] = .init(.output, 0, .{ at[0] + wide + 3, at[1] });
            l.nodes[1].links[0] = 0;
            l.count = 2;
            l.changed = true;
            if (op == .image) return;
        }
        if (l.count == wiring.most) return;
        const end = l.widen();
        const new = &l.nodes[l.count - 1];
        new.* = .init(op, 0, at);
        switch (op) {
            .grade, .balance, .mix, .flat, .grain, .blur, .glow, .mosaic, .lens, .move => {
                new.at = end.at;
                new.links[0] = end.links[0];
                end.links[0] = @intCast(l.count - 1);
                end.at[0] += wide + 3;
            },
            // Dan una máscara: solo miran la imagen.
            .key, .edges, .mask => new.links[0] = end.links[0],
            else => {},
        }
        l.count += 1;
        l.changed = true;
    }

    const recipes = [_]Recipe(Op){
        .{ .name = "Cine", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .balance, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{ 0, 0.003, 0.01, 1, 1, 1, 1.1, 1, 0.86 } }} },
            .{ .grade, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{ 0.18, 0.08 } }} },
            .{ .glow, 0, .{ 39, 0 }, &.{.{ 0, 2 }}, &.{.{ 0, &.{ 1, 6, 0.35 } }} },
            .{ .lens, 0, .{ 52, 0 }, &.{.{ 0, 3 }}, &.{.{ 0, &.{ 0, 0.12, 0.35 } }} },
            .{ .grain, 0, .{ 65, 0 }, &.{.{ 0, 4 }}, &.{.{ 0, &.{0.06} }} },
            .{ .output, 0, .{ 78, 0 }, &.{.{ 0, 5 }}, &.{} },
        } },
        .{ .name = "Sueño", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .blur, 0, .{ 13, 5 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{2} }} },
            .{ .mix, 4, .{ 26, 0 }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{.{ 6, &.{0.7} }} },
            .{ .grade, 0, .{ 39, 0 }, &.{.{ 0, 2 }}, &.{.{ 0, &.{ 0, -0.1, 0.15, 0.2 } }} },
            .{ .output, 0, .{ 52, 0 }, &.{.{ 0, 3 }}, &.{} },
        } },
        .{ .name = "Niebla", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .depth, 1, .{ 0, 5 }, &.{}, &.{.{ 0, &.{ 4, 60 } }} },
            .{ .mix, 0, .{ 13, 0 }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{.{ 3, &.{ 0.55, 0.63, 0.72 } }} },
            .{ .output, 0, .{ 26, 0 }, &.{.{ 0, 2 }}, &.{} },
        } },
        .{ .name = "Cómic", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .flat, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{4} }} },
            .{ .grade, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 2, &.{0.35} }} },
            .{ .edges, 1, .{ 13, 6 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{ 0.3, 0.6 } }} },
            .{ .mix, 0, .{ 39, 0 }, &.{ .{ 0, 2 }, .{ 2, 3 } }, &.{.{ 3, &.{ 0, 0, 0 } }} },
            .{ .output, 0, .{ 52, 0 }, &.{.{ 0, 4 }}, &.{} },
        } },
        .{ .name = "Noche", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .grade, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{ -2.2, 0.1, -0.45, -0.7 } }} },
            .{ .glow, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 0, &.{ 0.35, 8, 0.8 } }} },
            .{ .lens, 0, .{ 39, 0 }, &.{.{ 0, 2 }}, &.{.{ 0, &.{ 0, 0, 0.5 } }} },
            .{ .output, 0, .{ 52, 0 }, &.{.{ 0, 3 }}, &.{} },
        } },
        .{ .name = "Antigua", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .grade, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{ 0.2, -1 } }} },
            .{ .balance, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 6, &.{ 1.15, 0.95, 0.66 } }} },
            .{ .blur, 0, .{ 39, 0 }, &.{.{ 0, 2 }}, &.{.{ 0, &.{0.12} }} },
            .{ .grain, 0, .{ 52, 0 }, &.{.{ 0, 3 }}, &.{.{ 0, &.{0.18} }} },
            .{ .lens, 0, .{ 65, 0 }, &.{.{ 0, 4 }}, &.{.{ 0, &.{ 0.05, 0, 0.7 } }} },
            .{ .output, 0, .{ 78, 0 }, &.{.{ 0, 5 }}, &.{} },
        } },
        .{ .name = "Estrellas", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .glow, 1, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{ 2, 9, 0.45 } }} },
            .{ .output, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{} },
        } },
        .{ .name = "Píxeles", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .mosaic, 0, .{ 13, 0 }, &.{.{ 0, 0 }}, &.{.{ 0, &.{1.4} }} },
            .{ .flat, 0, .{ 26, 0 }, &.{.{ 0, 1 }}, &.{.{ 0, &.{7} }} },
            .{ .output, 0, .{ 39, 0 }, &.{.{ 0, 2 }}, &.{} },
        } },
        .{ .name = "Maqueta", .steps = &.{
            .{ .image, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .shape, 2, .{ 0, 5 }, &.{}, &.{.{ 1, &.{ 0.55, 0.6, 0.55, 1 } }} },
            .{ .math, 1, .{ 13, 6 }, &.{.{ 1, 1 }}, &.{} },
            .{ .blur, 0, .{ 26, 0 }, &.{ .{ 0, 0 }, .{ 1, 2 } }, &.{.{ 0, &.{1.6} }} },
            .{ .grade, 0, .{ 39, 0 }, &.{.{ 0, 3 }}, &.{.{ 0, &.{ 0.2, 0.1, 0.3 } }} },
            .{ .output, 0, .{ 52, 0 }, &.{.{ 0, 4 }}, &.{} },
        } },
    };
};

// ----------------------------------------------------------------- lo que hace al jugar

const Behaviors = struct {
    const Op = behave.Op;
    const Node = behave.Node;
    const kinds = behave.kinds;
    const op_count = behave.op_count;
    const about = "";
    const keyed = false;
    const ready = "Comportamientos hechos";
    const empty = "Añade cuándo (Tecla, Tocarlo...) y después qué hace, o empieza por uno hecho";
    const short = .{
        .{ Op.start, "Empezar" },   .{ Op.touch, "Tocarlo" },  .{ Op.near, "Cerca" },       .{ Op.every, "Cada rato" },
        .{ Op.smooth, "Despacio" }, .{ Op.vanish, "Ocultar" }, .{ Op.toggle, "Interrup." }, .{ Op.chase, "Perseguir" },
    };

    fn moves(_: Op) bool {
        return false;
    }

    fn refers(_: Op) bool {
        return false;
    }

    fn takesClips(_: Op) bool {
        return false;
    }

    fn makes(op: Op) bool {
        return behave.signals(op);
    }

    /// Lo añade, y si espera una señal lo conecta a la última que haya.
    fn add(l: anytype, op: Op, at: F2) void {
        if (l.count == wiring.most) return;
        var new: Node = .init(op, 0, at);
        const waits = behave.acts(op) or op == .wait or op == .toggle or op == .count;
        if (waits) {
            var i = l.count;
            while (i > 0) {
                i -= 1;
                if (!behave.signals(l.nodes[i].op)) continue;
                new.links[0] = @intCast(i);
                // A su derecha, debajo de los que ya cuelgan de él.
                var below: f32 = 0;
                for (l.nodes[0..l.count]) |*n| below += @as(f32, @floatFromInt(@intFromBool(n.links[0] == i))) * 8;
                new.at = .{ l.nodes[i].at[0] + wide + 3, l.nodes[i].at[1] + below };
                break;
            }
        }
        l.nodes[l.count] = new;
        l.moves[l.count] = .{};
        l.count += 1;
        l.changed = true;
    }

    const recipes = [_]Recipe(Op){
        .{ .name = "Moneda", .steps = &.{
            .{ .turn, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .touch, 0, .{ 0, 9 }, &.{}, &.{} },
            .{ .points, 0, .{ 14, 0 }, &.{.{ 0, 1 }}, &.{} },
            .{ .sound, 1, .{ 14, 6 }, &.{.{ 0, 1 }}, &.{} },
            .{ .vanish, 2, .{ 14, 14 }, &.{.{ 0, 1 }}, &.{} },
        } },
        .{ .name = "Puerta", .steps = &.{
            .{ .near, 0, .{ 0, 0 }, &.{}, &.{.{ 0, &.{3.5} }} },
            .{ .math, 2, .{ 14, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{2.2} }} },
            .{ .smooth, 0, .{ 28, 0 }, &.{.{ 0, 1 }}, &.{.{ 1, &.{3} }} },
            .{ .place, 0, .{ 42, 0 }, &.{.{ 2, 2 }}, &.{} },
        } },
        .{ .name = "Enemigo", .steps = &.{
            .{ .near, 1, .{ 0, 0 }, &.{}, &.{.{ 0, &.{9} }} },
            .{ .chase, 0, .{ 14, 0 }, &.{.{ 0, 0 }}, &.{} },
            .{ .touch, 0, .{ 0, 8 }, &.{}, &.{} },
            .{ .say, 3, .{ 14, 8 }, &.{.{ 0, 2 }}, &.{} },
            .{ .finish, 1, .{ 14, 15 }, &.{.{ 0, 2 }}, &.{} },
        } },
        .{ .name = "Ascensor", .steps = &.{
            .{ .data, 0, .{ 0, 0 }, &.{}, &.{} },
            .{ .math, 3, .{ 14, 0 }, &.{.{ 0, 0 }}, &.{.{ 1, &.{6} }} },
            .{ .math, 6, .{ 28, 0 }, &.{.{ 1, 1 }}, &.{.{ 0, &.{1.5} }} },
            .{ .math, 0, .{ 42, 0 }, &.{.{ 0, 2 }}, &.{.{ 1, &.{1.5} }} },
            .{ .place, 0, .{ 56, 0 }, &.{.{ 2, 3 }}, &.{} },
        } },
        .{ .name = "Lámpara", .steps = &.{
            .{ .near, 0, .{ 0, 0 }, &.{}, &.{.{ 0, &.{2.5} }} },
            .{ .key, 1, .{ 0, 6 }, &.{}, &.{} },
            .{ .logic, 0, .{ 14, 0 }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{} },
            .{ .toggle, 0, .{ 28, 0 }, &.{.{ 0, 2 }}, &.{} },
            .{ .paint, 0, .{ 42, 0 }, &.{.{ 0, 3 }}, &.{.{ 0, &.{ 1, 0.75, 0.35, 5 } }} },
        } },
        .{ .name = "Disparar", .steps = &.{
            .{ .key, 14, .{ 0, 0 }, &.{}, &.{} },
            .{ .copy, 1, .{ 14, 0 }, &.{.{ 0, 0 }}, &.{} },
            .{ .sound, 0, .{ 14, 6 }, &.{.{ 0, 1 }}, &.{} },
            .{ .start, 2, .{ 0, 6 }, &.{}, &.{} },
            .{ .vanish, 0, .{ 0, 11 }, &.{.{ 0, 3 }}, &.{} },
            .{ .start, 1, .{ 30, 0 }, &.{}, &.{} },
            .{ .move, 1, .{ 44, 0 }, &.{.{ 0, 5 }}, &.{.{ 0, &.{ 0, 0, 12 } }} },
            .{ .wait, 0, .{ 44, 9 }, &.{.{ 0, 5 }}, &.{.{ 0, &.{2} }} },
            .{ .vanish, 2, .{ 58, 9 }, &.{.{ 0, 7 }}, &.{} },
        } },
    };
};

// -------------------------------------------------------------------- el panel

/// El panel para una clase de nodos, que dice `L`.
/// Los nodos de uno de los materiales hechos.
pub fn material(name: []const u8, out: *[wiring.most]shader.Node) usize {
    for (&Materials.recipes) |*recipe| if (std.mem.eql(u8, recipe.name, name)) return Panel(Materials).cook(recipe, out);
    unreachable;
}

fn Panel(comptime L: type) type {
    return struct {
        const Op = L.Op;
        const Node = L.Node;

        const List = struct {
            nodes: *[wiring.most]Node,
            /// Las claves van siempre con su nodo.
            moves: *[wiring.most]Track,
            count: usize,
            changed: bool = false,

            /// Corre el último un sitio, y lo devuelve. En el que deja hay que poner otro.
            fn widen(l: *List) *Node {
                const end = &l.nodes[l.count];
                end.* = l.nodes[l.count - 1];
                l.moves[l.count] = l.moves[l.count - 1];
                l.moves[l.count - 1] = .{};
                return end;
            }

            fn clear(l: *List) void {
                for (l.moves[0..l.count]) |*t| t.release();
                l.count = 0;
                l.changed = true;
            }

            fn all(l: *List) []Node {
                return l.nodes[0..l.count];
            }

            /// Si un nodo necesita a otro, aunque sea de lejos.
            fn needs(l: *List, node: usize, other: usize) bool {
                if (node == other) return true;
                var mask = @as(u64, 1) << @intCast(node);
                var i = node + 1;
                while (i > 0) {
                    i -= 1;
                    if (mask >> @intCast(i) & 1 != 0) for (l.nodes[i].links) |from| if (from != none) {
                        mask |= @as(u64, 1) << @intCast(from);
                    };
                }
                return mask >> @intCast(other) & 1 != 0;
            }

            /// Conecta la salida de uno a una entrada de otro, si no se formaría un círculo.
            fn link(l: *List, from: usize, to: usize, input: usize) void {
                const kind = &L.kinds[@intFromEnum(l.nodes[to].op)];
                if (input >= kind.inputs.len or kind.inputs[input].fixed or l.nodes[from].op == .output or l.needs(from, to)) return;
                l.nodes[to].links[input] = @intCast(from);
                l.sort();
                l.changed = true;
            }

            /// Cada uno detrás de los que usa, cambiando lo menos posible.
            fn sort(l: *List) void {
                const old = l.nodes.*;
                const keys = l.moves.*;
                var place: [wiring.most]u32 = @splat(none);
                for (0..l.count) |at| {
                    const next = for (old[0..l.count], 0..) |*node, i| {
                        if (place[i] != none or node.op == .output and at + 1 < l.count) continue;
                        if (for (node.links) |from| {
                            if (from != none and place[from] == none) break false;
                        } else true) break i;
                    } else unreachable; // no hay círculos
                    place[next] = @intCast(at);
                    l.nodes[at] = old[next];
                    l.moves[at] = keys[next];
                }
                for (l.all()) |*node| for (&node.links) |*from| if (from.* != none) {
                    from.* = place[from.*];
                };
            }

            fn remove(l: *List, which: usize) void {
                for (l.all()) |*node| for (&node.links) |*from| {
                    if (from.* == which) from.* = none else if (from.* != none and from.* > which) from.* -= 1;
                };
                std.mem.copyForwards(Node, l.nodes[which .. l.count - 1], l.nodes[which + 1 .. l.count]);
                l.moves[which].release();
                std.mem.copyForwards(Track, l.moves[which .. l.count - 1], l.moves[which + 1 .. l.count]);
                l.count -= 1;
                l.moves[l.count] = .{};
                l.changed = true;
            }
        };

        fn cook(recipe: *const Recipe(Op), out: *[wiring.most]Node) usize {
            for (recipe.steps, out[0..recipe.steps.len]) |step, *node| {
                const op, const mode, const at, const links, const values = step;
                node.* = .init(op, mode, at);
                for (links) |l| node.links[l[0]] = l[1];
                for (values) |v| @memcpy(node.values[v[0]..][0..v[1].len], v[1]);
            }
            return recipe.steps.len;
        }

        const View = struct {
            u: *Ui,
            r: Rect,
            gap: i32,
            /// Altura de letra y de fila.
            text: f32,
            row: i32,
            pan: F2,
            mouse: [2]i32,
            given: *const Given,

            /// Lo que ocupan los botones de una cabecera.
            fn knobs(v: *const View, node: *const Node) i32 {
                return v.row * (@as(i32, @intFromBool(node.op != .output)) + @intFromBool(L.moves(node.op)));
            }

            fn rect(v: *const View, node: *const Node) Rect {
                const kind = &L.kinds[@intFromEnum(node.op)];
                var rows: i32 = 1 + @as(i32, @intFromBool(kind.modes.len > 0));
                for (kind.inputs, 0..) |*input, k| rows += lines(node, input, k);
                return .{
                    .x = v.r.x + pixels((node.at[0] + v.pan[0]) * v.text),
                    .y = v.r.y + pixels((node.at[1] + v.pan[1]) * v.text),
                    .w = pixels(wide * v.text),
                    .h = rows * v.row + v.gap,
                };
            }

            /// Dónde sale su cable.
            fn exit(v: *const View, node: *const Node) F2 {
                const r = v.rect(node);
                return .{ real(r.x + r.w), real(r.y) + real(v.row) * 0.5 };
            }

            /// La fila de una entrada.
            fn entry(v: *const View, node: *const Node, which: usize) Rect {
                const r = v.rect(node);
                const kind = &L.kinds[@intFromEnum(node.op)];
                var y = r.y + v.row * (1 + @as(i32, @intFromBool(kind.modes.len > 0)));
                for (kind.inputs[0..which], 0..) |*i, k| y += lines(node, i, k) * v.row;
                return .{ .x = r.x, .y = y, .w = r.w, .h = v.row };
            }

            fn near(v: *const View, at: F2) bool {
                return std.math.hypot(at[0] - real(v.mouse[0]), at[1] - real(v.mouse[1])) < v.text * 0.6;
            }

            /// Lo que hay bajo el ratón, empezando por lo de encima.
            fn under(v: *const View, list: *List) Hit {
                var i = list.count;
                while (i > 0) {
                    i -= 1;
                    const node = &list.nodes[i];
                    if (node.op != .output and v.near(v.exit(node))) return .{ .out = i };
                    for (L.kinds[@intFromEnum(node.op)].inputs, 0..) |*input, k| {
                        if (!input.fixed and v.near(socket(v.entry(node, k)))) return .{ .in = .{ i, k } };
                    }
                    const r = v.rect(node);
                    if (!r.contains(v.mouse)) continue;
                    const head = v.mouse[1] < r.y + v.row and v.mouse[0] < r.x + r.w - v.knobs(node);
                    return if (head) .{ .head = i } else .{ .body = i };
                }
                return .back;
            }

            fn cable(v: *const View, from: F2, to: F2, color: u32) void {
                // Los tiradores nunca vuelven sobre sí mismos.
                const pull = @max(@abs(to[0] - from[0]) * 0.5, v.text);
                var last = from;
                for (1..25) |i| {
                    const t = real(@intCast(i)) / 24.0;
                    const s = 1 - t;
                    const a = s * s * s + 3 * s * s * t;
                    const b = 3 * s * s * t * pull - 3 * s * t * t * pull;
                    const at: F2 = .{ from[0] * a + to[0] * (1 - a) + b, from[1] * a + to[1] * (1 - a) };
                    v.u.canvas.stroke(last, at, 2, color);
                    last = at;
                }
            }

            fn plug(v: *const View, at: F2, on: bool, lit: bool) void {
                v.u.canvas.disc(at, v.text * 0.32, interface.outline);
                v.u.canvas.disc(at, v.text * 0.24, if (lit) interface.accent else if (on) wire else interface.dim);
            }

            /// El rombo de las claves: lleno en una, a medias si tiene en otro sitio, y hueco.
            fn key(v: *const View, r: Rect, node: *const Node, moves: *Track, changed: *bool) void {
                const u = v.u;
                const now = v.given.frame;
                const here = moves.find(now) != null;
                u.note("Clave del nodo", r);
                const hover = u.hot(r);
                if (hover) u.canvas.round(r, u.corner(), interface.hovered);
                const at = F2{ real(r.x) + real(r.w) * 0.5, real(r.y) + real(r.h) * 0.5 };
                const reach = v.text * 0.34;
                const color: u32 = if (moves.isEmpty()) wire else key_color;
                const ends = [4]F2{ .{ at[0], at[1] - reach }, .{ at[0] + reach, at[1] }, .{ at[0], at[1] + reach }, .{ at[0] - reach, at[1] } };
                for (ends, 0..) |end, i| u.canvas.stroke(end, ends[(i + 1) % 4], 1.5, color);
                if (here) u.canvas.stroke(.{ at[0] - reach * 0.4, at[1] }, .{ at[0] + reach * 0.4, at[1] }, reach * 0.9, color);
                if (!(hover and u.input.pressed)) return;
                if (!moves.remove(now)) moves.set(now, &node.values);
                changed.* = true;
            }

            /// Un nodo con sus controles. Devuelve si hay que quitarlo.
            fn draw(v: *const View, which: usize, node: *Node, moves: *Track, top: bool, changed: *bool) bool {
                const values = node.values;
                // Con claves, lo que se cambia queda en la de ahora.
                defer if (!moves.isEmpty() and !std.meta.eql(values, node.values)) moves.set(v.given.frame, &node.values);
                const u = v.u;
                const r = v.rect(node);
                const kind = &L.kinds[@intFromEnum(node.op)];
                u.canvas.round(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, u.corner() + 1, if (top) interface.hovered else interface.outline);
                u.canvas.round(r, u.corner(), interface.panel);
                const group: usize = if (node.op == .output) 0 else if (L.makes(node.op)) 1 else 2;
                u.canvas.round(.{ .x = r.x, .y = r.y, .w = r.w, .h = v.row }, u.corner(), heads[group]);
                const room = r.w - v.knobs(node);
                u.label(.{ .x = r.x + v.gap * 2, .y = r.y, .w = room - v.gap * 2, .h = v.row }, kind.name, 0xFFFFFF);
                note(u, "Nodo", kind.name, .{ .x = r.x, .y = r.y, .w = room, .h = v.row });
                if (L.moves(node.op)) v.key(.{ .x = r.x + room, .y = r.y, .w = v.row, .h = v.row }, node, moves, changed);
                var gone = false;
                if (node.op != .output) gone = u.picture(.{ .x = r.x + r.w - v.row, .y = r.y, .w = v.row, .h = v.row }, .close, "Quitar nodo", false);

                var line: Rect = .{ .x = r.x + v.gap * 2, .y = r.y + v.row, .w = r.w - v.gap * 4, .h = v.row - 2 };
                if (kind.modes.len > 0) {
                    if (u.button(line, kind.modes[node.mode], false)) {
                        node.mode = @intCast((node.mode + 1) % kind.modes.len);
                        changed.* = true;
                    }
                    line.y += v.row;
                }
                if (L.refers(node.op)) {
                    v.choose(which, node, line, changed);
                } else for (kind.inputs, 0..) |*i, k| {
                    const loose = i.slot != null and !wired(node, k);
                    const color: u32 = if (wired(node, k) or loose) interface.text_color else interface.dim;
                    if (!loose) {
                        u.label(line, i.name, color);
                    } else if (!i.wide) {
                        changed.* = u.number(line, i.name, &node.values[i.slot.?], i.speed, i.range, false) or changed.*;
                    } else {
                        u.label(line, i.name, color);
                        const own = node.values[i.slot.?..][0..3];
                        if (i.tint) {
                            const swatch: Rect = .{ .x = line.x + @divTrunc(line.w * 2, 3), .y = line.y + 2, .w = @divTrunc(line.w, 3), .h = line.h - 4 };
                            u.canvas.round(swatch, u.corner(), shown(own.*));
                        }
                        line.y += v.row;
                        const w = @divTrunc(line.w - v.gap, 3);
                        const names: [3][]const u8 = if (i.tint) .{ "R", "V", "A" } else .{ "X", "Y", "Z" };
                        for (names, own, 0..) |name, *value, n| {
                            const cell: Rect = .{ .x = line.x + @as(i32, @intCast(n)) * (w + @divTrunc(v.gap, 2)), .y = line.y, .w = w, .h = line.h };
                            changed.* = u.number(cell, name, value, i.speed, i.range, false) or changed.*;
                        }
                    }
                    line.y += v.row;
                }
                return gone;
            }

            /// Qué muestra un nodo: se pasa de una cosa del montaje a la siguiente, o se toma el
            /// objeto elegido.
            fn choose(v: *const View, which: usize, node: *Node, line: Rect, changed: *bool) void {
                const u = v.u;
                const g = v.given;
                const name = g.shows[which].slice();
                const clip = L.takesClips(node.op);
                const words = if (name.len > 0) name else if (clip and g.clips == 0) "No hay montaje" else if (clip) "Elegir..." else "Usar el elegido";
                const hit = u.button(line, words, name.len > 0);
                note(u, "Mostrar en", L.kinds[@intFromEnum(node.op)].name, line);
                if (!hit) return;
                const old = node.values[0];
                if (clip) {
                    const last = @min(@max(old, 0), 1e6);
                    node.values[0] = if (g.clips == 0) 0 else real(@intCast(@as(u32, @intFromFloat(last)) % g.clips + 1));
                } else if (g.chosen != none) node.values[0] = real(@intCast(g.chosen +| 1));
                changed.* = changed.* or old != node.values[0];
            }
        };

        const Hit = union(enum) { back, head: usize, body: usize, out: usize, in: [2]usize };

        /// Si a una fila le llega un cable. A las que solo se escriben, nunca.
        fn wired(node: *const Node, k: usize) bool {
            return k < node.links.len and node.links[k] != none;
        }

        /// Filas que ocupa una entrada: sus tres números van debajo del nombre.
        fn lines(node: *const Node, input: *const wiring.Input, k: usize) i32 {
            return if (input.wide and !wired(node, k)) 2 else 1;
        }

        /// Los botones de la izquierda. Devuelve dónde acaban.
        fn shelf(u: *Ui, g: *const Given, extra: *Extra, list: *List, at: F2) i32 {
            const text: i32 = @intCast(u.font.height);
            const w = text * shelf_wide;
            var rows: bars.Rows = .{ .x = g.r.x + g.gap, .y = g.r.y + g.gap, .w = w, .h = text + g.gap - 2, .step = text + g.gap, .gap = g.gap };
            _ = rows.next(); // el cambio de lista
            u.label(rows.next(), if (L.about.len > 0) L.about else g.name.slice(), interface.text_color);
            // El primero es el resultado, que siempre está.
            for (0..(L.op_count + 1) / 3) |i| {
                for (rows.split(3), 1..) |r, k| {
                    const op = i * 3 + k;
                    if (op < L.op_count and u.button(r, short[op], false)) L.add(list, @enumFromInt(op), at);
                }
            }
            if (L.keyed) {
                var before: ?u32 = null;
                var after: ?u32 = null;
                for (extra.moves[0..list.count]) |t| for (0..t.count()) |i| {
                    const key_at = t.frameOf(i);
                    if (key_at < g.frame) before = @max(before orelse 0, key_at);
                    if (key_at > g.frame) after = @min(after orelse key_at, key_at);
                };
                for (rows.split(2), [2][]const u8{ "Clave anterior", "Clave siguiente" }, [2]?u32{ before, after }) |r, name, to| {
                    if (u.button(r, name, false)) extra.go = to orelse none;
                }
            }
            u.label(rows.next(), L.ready, interface.dim);
            for (0..L.recipes.len / 3) |i| {
                for (rows.split(3), L.recipes[i * 3 ..][0..3]) |r, *recipe| if (u.button(r, recipe.name, false)) {
                    list.clear();
                    list.count = cook(recipe, list.nodes);
                };
            }
            if (u.button(rows.next(), "Quitar todos los nodos", false) and list.count > 0) list.clear();
            return g.r.x + w + g.gap * 2;
        }

        /// Nombres que caben en un botón.
        const short = names: {
            var names: [L.op_count][]const u8 = undefined;
            for (&names, L.kinds) |*name, kind| name.* = kind.name;
            for (L.short) |s| names[@intFromEnum(s[0])] = s[1];
            break :names names;
        };

        /// `nodes` trae `count` nodos y sale con los que haya que poner. Devuelve cuántos, o
        /// `none` si no ha cambiado nada.
        fn run(u: *Ui, s: *State, g: *const Given, extra: *Extra, nodes: *[wiring.most]Node, count: usize) u32 {
            const text: i32 = @intCast(u.font.height);
            var list: List = .{ .nodes = nodes, .moves = &extra.moves, .count = count };
            const clip = u.canvas.clip;
            defer u.canvas.clip = clip;
            u.next = .{ .scope = 1 << 46, .index = 0 };
            // Los nodos nuevos, en cascada y a la vista.
            const step = real(@intCast(count % 6));
            const left = text * shelf_wide + g.gap * 2;
            const x = shelf(u, g, extra, &list, .{ 2 - s.pan[0] + step * 2, 1 - s.pan[1] + step });
            const r: Rect = .{ .x = x, .y = g.r.y, .w = @max(g.r.w - left, 0), .h = g.r.h };
            u.canvas.clip = clip.cut(r);
            u.canvas.fill(r, interface.back);

            if (s.seen != g.object or list.changed and (count == 0 or list.count == 0)) {
                s.pan = .{ 1.5, 1.5 };
                if (list.count > 0) {
                    var low: F2 = @splat(std.math.inf(f32));
                    for (list.all()) |*node| for (&low, node.at) |*l, at| {
                        l.* = @min(l.*, at);
                    };
                    for (&s.pan, low) |*p, l| p.* -= l;
                }
                s.seen = g.object;
                s.what = .none;
            }
            for (&s.pan, &s.wheel) |*p, *w| {
                p.* = std.math.clamp(p.* + w.* * 3, -1e5, 1e5);
                w.* = 0;
            }
            var v: View = .{ .u = u, .r = r, .gap = g.gap, .text = real(text), .row = text + g.gap, .pan = s.pan, .mouse = u.input.mouse, .given = g };

            // ---- ratón
            const free = u.over(r) and !u.input.busy;
            const hit: Hit = if (free or s.what == .wire) v.under(&list) else .back;
            const pressed = u.input.pressed;
            // Lo que se pulsa dentro de un nodo es de sus controles.
            if (hit == .body) u.input.pressed = false;
            const held = u.hold(r);
            u.input.pressed = pressed;
            if (!held) s.what = .none;
            if (held and pressed) switch (hit) {
                .back, .body => s.what = .back,
                .head => |i| {
                    s.what = .node;
                    s.which = @intCast(i);
                },
                .out => |i| {
                    s.what = .wire;
                    s.which = @intCast(i);
                },
                .in => |at| {
                    // De una entrada conectada se tira del cable; de una libre, del fondo.
                    const from = &list.nodes[at[0]].links[at[1]];
                    s.what = if (from.* == none) .back else .wire;
                    if (from.* != none) {
                        s.which = from.*;
                        from.* = none;
                        list.changed = true;
                    }
                },
            };
            const drag = F2{ u.input.drag[0] / v.text, u.input.drag[1] / v.text };
            if (s.what != .none and s.what != .back and s.which >= list.count) s.what = .none;
            switch (s.what) {
                .back => for (&s.pan, drag) |*p, d| {
                    p.* = std.math.clamp(p.* + d, -1e5, 1e5);
                },
                .node => if (drag[0] != 0 or drag[1] != 0) {
                    for (&list.nodes[s.which].at, drag) |*a, d| a.* = std.math.clamp(a.* + d, -1e5, 1e5);
                    list.changed = true;
                },
                .wire => if (u.input.released) {
                    const target: ?[2]usize = switch (hit) {
                        .in => |at| at,
                        // Vale soltarlo en cualquier sitio de la fila.
                        .body => |i| for (L.kinds[@intFromEnum(list.nodes[i].op)].inputs, 0..) |*input, k| {
                            var row = v.entry(&list.nodes[i], k);
                            row.h *= lines(&list.nodes[i], input, k);
                            if (row.contains(v.mouse)) break .{ i, k };
                        } else null,
                        else => null,
                    };
                    if (target) |at| list.link(s.which, at[0], at[1]);
                    s.what = .none;
                },
                .none => {},
            }
            v.pan = s.pan;

            // ---- fondo, cables y nodos
            const pitch = v.text * 2;
            var gy = @mod(s.pan[1] * v.text, pitch);
            while (gy < real(r.h)) : (gy += pitch) {
                var gx = @mod(s.pan[0] * v.text, pitch);
                while (gx < real(r.w)) : (gx += pitch) u.canvas.fill(.{ .x = r.x + pixels(gx), .y = r.y + pixels(gy), .w = 1, .h = 1 }, interface.control);
            }
            if (list.count == 0) {
                u.label(.{ .x = r.x + text, .y = r.y, .w = r.w - text, .h = r.h }, L.empty, interface.dim);
            }
            for (list.all()) |*node| for (node.links, 0..) |from, k| if (from != none) {
                v.cable(v.exit(&list.nodes[from]), socket(v.entry(node, k)), wire);
            };
            var gone: ?usize = null;
            const top: usize = if (held) none else switch (hit) {
                .body, .head => |i| i,
                else => none,
            };
            for (list.all(), 0..) |*node, i| {
                // Cada nodo cuenta sus controles, y solo el de encima ve el ratón.
                u.next = .{ .scope = 1 << 45 | @as(u64, i), .index = 0 };
                if (i != top) u.input.mouse = @splat(std.math.minInt(i32) / 2);
                if (v.draw(i, node, &extra.moves[i], i == top or held and s.what == .node and s.which == i, &list.changed)) gone = i;
                u.input.mouse = v.mouse;
                const kind = &L.kinds[@intFromEnum(node.op)];
                for (kind.inputs, 0..) |*input, k| if (!input.fixed) {
                    const at = socket(v.entry(node, k));
                    v.plug(at, wired(node, k), (free or s.what == .wire) and v.near(at));
                    noteAt(u, "Entra", input.name, at);
                };
                if (node.op != .output) {
                    const at = v.exit(node);
                    v.plug(at, true, free and v.near(at));
                    noteAt(u, "Sale", kind.name, at);
                }
            }
            if (s.what == .wire) v.cable(v.exit(&list.nodes[s.which]), .{ real(v.mouse[0]), real(v.mouse[1]) }, interface.accent);
            if (gone) |i| list.remove(i);
            return if (list.changed) @intCast(list.count) else none;
        }
    };
}

fn real(x: i32) f32 {
    return @floatFromInt(x);
}

/// Muy lejos da igual dónde.
fn pixels(x: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(x, -1e6, 1e6)));
}

fn socket(row: Rect) F2 {
    return .{ real(row.x), real(row.y) + real(row.h) * 0.5 };
}

/// Un color lineal, tal como se ve.
fn shown(color: [3]f32) u32 {
    var out: u32 = 0;
    for (color) |c| {
        const x = std.math.clamp(c, 0, 1);
        const s = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
        out = out << 8 | interface.cover(s);
    }
    return out;
}

fn note(u: *const Ui, what: []const u8, name: []const u8, r: Rect) void {
    var room: [64]u8 = undefined;
    u.note(std.fmt.bufPrint(&room, "{s} {s}", .{ what, name }) catch return, r);
}

fn noteAt(u: *const Ui, what: []const u8, name: []const u8, at: F2) void {
    note(u, what, name, .{ .x = pixels(at[0]) - 2, .y = pixels(at[1]) - 2, .w = 5, .h = 5 });
}

export fn edilpir_graph_height(text: i32, gap: i32) i32 {
    return rows_tall * (text + gap) + gap * 2;
}

/// `nodes` trae `count` nodos de la lista que diga `s` y sale con los que haya que poner.
/// Devuelve cuántos, o `none` si no ha cambiado nada.
export fn edilpir_graph(u: *Ui, s: *State, g: *const Given, extra: *Extra, nodes: *[wiring.most]Materials.Node, count: usize) u32 {
    const text: i32 = @intCast(u.font.height);
    const before = u.next;
    defer u.next = before;
    // Lo que se dibuja después cuenta desde donde iba: aquí se numera aparte.
    u.next = .{ .scope = 1 << 47, .index = 0 };
    u.canvas.fill(g.r, interface.panel);
    var rows: bars.Rows = .{ .x = g.r.x + g.gap, .y = g.r.y + g.gap, .w = text * shelf_wide, .h = text + g.gap - 2, .step = text + g.gap, .gap = g.gap };
    for (rows.split(3), [3][]const u8{ "Del material", "De la imagen", "Al jugar" }, 0..) |r, name, i| {
        if (u.button(r, name, i == @intFromEnum(s.list)) and i != @intFromEnum(s.list)) {
            s.* = .{ .list = @enumFromInt(i) };
            // Los que han llegado son de la otra.
            return none;
        }
    }
    if (g.object == none) {
        s.* = .{ .list = s.list };
        const x = g.r.x + text * (shelf_wide + 1) + g.gap * 2;
        u.label(.{ .x = x, .y = g.r.y, .w = g.r.x + g.r.w - x, .h = g.r.h }, "Elige un objeto para ver sus nodos", interface.dim);
        return none;
    }
    return switch (s.list) {
        .material => Panel(Materials).run(u, s, g, extra, nodes, count),
        .compose => Panel(Pictures).run(u, s, g, extra, @ptrCast(nodes), count),
        .play => Panel(Behaviors).run(u, s, g, extra, @ptrCast(nodes), count),
    };
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "las recetas son válidas y cada nodo tiene su sitio" {
    for (&Materials.recipes) |*recipe| {
        var nodes: [wiring.most]shader.Node = undefined;
        const count = Panel(Materials).cook(recipe, &nodes);
        try testing.expect(shader.check(&nodes, count));
        // Todos sirven para algo.
        var look = std.mem.zeroes(@import("look.zig").Look);
        shader.attach(&look, &nodes, count);
        try testing.expectEqual((@as(u64, 1) << @intCast(count - 1)) - 1, look.masks.shade | look.masks.relief);
    }
    for (&Behaviors.recipes) |*recipe| {
        var nodes: [wiring.most]behave.Node = undefined;
        const count = Panel(Behaviors).cook(recipe, &nodes);
        try testing.expect(behave.Node.check(nodes[0..count]));
        // Cada uno hace algo, o lo usa otro.
        for (nodes[0..count], 0..) |*node, i| {
            const used = for (nodes[i + 1 .. count]) |*other| {
                if (std.mem.indexOfScalar(u32, &other.links, @intCast(i)) != null) break true;
            } else false;
            try testing.expect(used or behave.acts(node.op));
        }
    }
    for (&Pictures.recipes) |*recipe| {
        var nodes: [wiring.most]compose.Node = undefined;
        const count = Panel(Pictures).cook(recipe, &nodes);
        try testing.expect(compose.check(&nodes, count));
        var used: u64 = 0;
        for (nodes[0..count]) |*node| for (node.links) |from| if (from != none) {
            used |= @as(u64, 1) << @intCast(from);
        };
        try testing.expectEqual((@as(u64, 1) << @intCast(count - 1)) - 1, used);
    }
}

test "conectar, añadir y quitar al azar deja siempre algo que se puede calcular" {
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    inline for (.{ Materials, Pictures, Behaviors }) |L| {
        var nodes: [wiring.most]L.Node = undefined;
        var moves: [wiring.most]Track = @splat(.{});
        defer for (&moves) |*t| t.release();
        var list: Panel(L).List = .{ .nodes = &nodes, .moves = &moves, .count = 0 };
        for (0..20000) |turn| {
            // Cada clave dice de qué nodo es, y este lo recuerda en su sitio.
            if (list.count > 0 and turn % 5 == 0) {
                const i = r.uintLessThan(usize, list.count);
                nodes[i].values[11] = @floatFromInt(turn);
                moves[i].set(3, &nodes[i].values);
            }
            const what = r.uintLessThan(u32, 8);
            if (list.count == 0 or what < 2) {
                L.add(&list, @enumFromInt(r.intRangeLessThan(u32, 1, L.op_count)), .{ 0, 0 });
            } else if (what == 2 and list.count > 1) {
                list.remove(r.uintLessThan(usize, list.count - @intFromBool(L != Behaviors)));
            } else {
                list.link(r.uintLessThan(usize, list.count), r.uintLessThan(usize, list.count), r.uintLessThan(usize, 7));
            }
            try testing.expect(L.Node.check(nodes[0..list.count]));
            for (nodes[0..list.count], moves[0..list.count]) |*node, t| {
                var own: [wiring.value_count]f32 = undefined;
                if (t.sample(0, &own)) try testing.expectEqual(node.values[11], own[11]);
            }
            for (moves[list.count..]) |t| try testing.expect(t.isEmpty());
        }
    }
}
