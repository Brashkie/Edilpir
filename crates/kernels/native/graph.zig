//! El panel de nodos de un material.
//!
//! Dibuja y cambia una copia de los nodos; quien llama la aplica con su historial. El
//! estado del panel es de quien llama y coincide con el de `crates/app/src/editor/nodes.rs`.

const std = @import("std");
const shader = @import("shader.zig");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Node = shader.Node;
const Op = shader.Op;
const none = shader.none;
const F2 = [2]f32;

/// Ancho de un nodo, en alturas de letra.
const wide = 10.5;
const rows_tall = 14;
const wire = 0xB9BDC7;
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
};

const Given = extern struct {
    r: Rect,
    gap: i32,
    /// Objeto elegido, o `none`.
    object: u32,
    name: bars.Text,
};

// ---------------------------------------------------------------- la lista

const List = struct {
    nodes: *[shader.most]Node,
    count: usize,
    changed: bool = false,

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
        const kind = &shader.kinds[@intFromEnum(l.nodes[to].op)];
        if (input >= kind.inputs.len or kind.inputs[input].fixed or l.nodes[from].op == .output or l.needs(from, to)) return;
        l.nodes[to].links[input] = @intCast(from);
        l.sort();
        l.changed = true;
    }

    /// Cada uno detrás de los que usa, cambiando lo menos posible.
    fn sort(l: *List) void {
        const old = l.nodes.*;
        var place: [shader.most]u32 = @splat(none);
        for (0..l.count) |at| {
            const next = for (old[0..l.count], 0..) |*node, i| {
                if (place[i] != none or node.op == .output and at + 1 < l.count) continue;
                if (for (node.links) |from| {
                    if (from != none and place[from] == none) break false;
                } else true) break i;
            } else unreachable; // no hay círculos
            place[next] = @intCast(at);
            l.nodes[at] = old[next];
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
        l.count -= 1;
        l.changed = true;
    }

    /// Lo añade y, si el color está libre, lo conecta a él.
    fn add(l: *List, op: Op, at: F2) void {
        if (l.count == 0) {
            l.nodes[0] = .init(.output, 0, .{ at[0] + wide + 4, at[1] });
            l.count = 1;
        }
        if (l.count == shader.most) return;
        const end = &l.nodes[l.count];
        end.* = l.nodes[l.count - 1];
        l.nodes[l.count - 1] = .init(op, 0, at);
        if (end.links[0] == none and op != .place) end.links[0] = @intCast(l.count - 1);
        l.count += 1;
        l.changed = true;
    }
};

// ------------------------------------------------------------- materiales hechos

/// Conexiones (entrada y nodo) y valores (hueco y números) de un nodo de una receta.
const Step = struct { Op, u32, F2, []const [2]u32, []const struct { usize, []const f32 } };
const Recipe = struct { name: []const u8, steps: []const Step };

const recipes = [_]Recipe{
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

fn cook(recipe: *const Recipe, out: *[shader.most]Node) usize {
    for (recipe.steps, out[0..recipe.steps.len]) |step, *node| {
        const op, const mode, const at, const links, const values = step;
        node.* = .init(op, mode, at);
        for (links) |l| node.links[l[0]] = l[1];
        for (values) |v| @memcpy(node.values[v[0]..][0..v[1].len], v[1]);
    }
    return recipe.steps.len;
}

// ------------------------------------------------------------------- dibujo

const View = struct {
    u: *Ui,
    r: Rect,
    gap: i32,
    /// Altura de letra y de fila.
    text: f32,
    row: i32,
    pan: F2,
    mouse: [2]i32,

    fn rect(v: *const View, node: *const Node) Rect {
        const kind = &shader.kinds[@intFromEnum(node.op)];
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
        const kind = &shader.kinds[@intFromEnum(node.op)];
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
            for (shader.kinds[@intFromEnum(node.op)].inputs, 0..) |*input, k| {
                if (!input.fixed and v.near(socket(v.entry(node, k)))) return .{ .in = .{ i, k } };
            }
            const r = v.rect(node);
            if (!r.contains(v.mouse)) continue;
            const head = v.mouse[1] < r.y + v.row and (node.op == .output or v.mouse[0] < r.x + r.w - v.row);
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

    /// Un nodo con sus controles. Devuelve si hay que quitarlo.
    fn draw(v: *const View, node: *Node, top: bool, changed: *bool) bool {
        const u = v.u;
        const r = v.rect(node);
        const kind = &shader.kinds[@intFromEnum(node.op)];
        u.canvas.round(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, u.corner() + 1, if (top) interface.hovered else interface.outline);
        u.canvas.round(r, u.corner(), interface.panel);
        const group: usize = switch (node.op) {
            .output => 0,
            .material, .color, .noise, .cells, .waves, .checker, .bricks => 1,
            else => 2,
        };
        u.canvas.round(.{ .x = r.x, .y = r.y, .w = r.w, .h = v.row }, u.corner(), heads[group]);
        u.label(.{ .x = r.x + v.gap * 2, .y = r.y, .w = r.w - v.row, .h = v.row }, kind.name, 0xFFFFFF);
        note(u, "Nodo", kind.name, .{ .x = r.x, .y = r.y, .w = r.w - v.row, .h = v.row });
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
        for (kind.inputs, 0..) |*i, k| {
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
};

const Hit = union(enum) { back, head: usize, body: usize, out: usize, in: [2]usize };

fn real(x: i32) f32 {
    return @floatFromInt(x);
}

/// Muy lejos da igual dónde.
fn pixels(x: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(x, -1e6, 1e6)));
}

/// Si a una fila le llega un cable. A las que solo se escriben, nunca.
fn wired(node: *const Node, k: usize) bool {
    return k < node.links.len and node.links[k] != none;
}

/// Filas que ocupa una entrada: sus tres números van debajo del nombre.
fn lines(node: *const Node, input: *const shader.Input, k: usize) i32 {
    return if (input.wide and !wired(node, k)) 2 else 1;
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

/// Los botones de la izquierda. Devuelve dónde acaban.
fn shelf(u: *Ui, g: *const Given, list: *List, at: F2) i32 {
    const text: i32 = @intCast(u.font.height);
    const w = text * 14;
    var rows: bars.Rows = .{ .x = g.r.x + g.gap, .y = g.r.y + g.gap, .w = w, .h = text + g.gap - 2, .step = text + g.gap, .gap = g.gap };
    u.label(rows.next(), g.name.slice(), interface.text_color);
    const first = @intFromEnum(Op.material);
    for (0..(shader.op_count - first + 1) / 2) |i| {
        for (rows.split(2), 0..) |r, k| {
            const op = first + i * 2 + k;
            if (op < shader.op_count and u.button(r, short[op], false)) list.add(@enumFromInt(op), at);
        }
    }
    u.label(rows.next(), "Materiales hechos", interface.dim);
    for (0..recipes.len / 2) |i| {
        for (rows.split(2), recipes[i * 2 ..][0..2]) |r, *recipe| if (u.button(r, recipe.name, false)) {
            list.count = cook(recipe, list.nodes);
            list.changed = true;
        };
    }
    if (u.button(rows.next(), "Quitar todos los nodos", false) and list.count > 0) {
        list.count = 0;
        list.changed = true;
    }
    return g.r.x + w + g.gap * 2;
}

/// Nombres que caben en un botón.
const short = names: {
    var names: [shader.op_count][]const u8 = undefined;
    for (&names, shader.kinds) |*name, kind| name.* = kind.name;
    names[@intFromEnum(Op.material)] = "Dibujo";
    names[@intFromEnum(Op.edge)] = "Bordes";
    break :names names;
};

/// `nodes` trae `count` nodos y sale con los que haya que poner. Devuelve cuántos, o
/// `none` si no ha cambiado nada.
export fn edilpir_graph(u: *Ui, s: *State, g: *const Given, nodes: *[shader.most]Node, count: usize) u32 {
    const text: i32 = @intCast(u.font.height);
    u.canvas.fill(g.r, interface.panel);
    if (g.object == none) {
        s.* = .{};
        u.label(.{ .x = g.r.x + text, .y = g.r.y, .w = g.r.w - text, .h = g.r.h }, "Elige un objeto para ver los nodos de su material", interface.dim);
        return none;
    }
    var list: List = .{ .nodes = nodes, .count = count };
    const before = u.next;
    const clip = u.canvas.clip;
    defer {
        u.next = before;
        u.canvas.clip = clip;
    }
    // Lo que se dibuja después cuenta desde donde iba: aquí se numera aparte.
    u.next = .{ .scope = 1 << 46, .index = 0 };
    // Los nodos nuevos, en cascada y a la vista.
    const step = real(@intCast(count % 6));
    const left = text * 14 + g.gap * 2;
    const x = shelf(u, g, &list, .{ 2 - s.pan[0] + step * 2, 1 - s.pan[1] + step });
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
    var v: View = .{ .u = u, .r = r, .gap = g.gap, .text = real(text), .row = text + g.gap, .pan = s.pan, .mouse = u.input.mouse };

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
                .body => |i| for (shader.kinds[@intFromEnum(list.nodes[i].op)].inputs, 0..) |*input, k| {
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
        u.label(.{ .x = r.x + text, .y = r.y, .w = r.w - text, .h = r.h }, "Añade un nodo, o empieza por un material hecho", interface.dim);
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
        if (v.draw(node, i == top or held and s.what == .node and s.which == i, &list.changed)) gone = i;
        u.input.mouse = v.mouse;
        const kind = &shader.kinds[@intFromEnum(node.op)];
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

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "las recetas son válidas y cada nodo tiene su sitio" {
    for (&recipes) |*recipe| {
        var nodes: [shader.most]Node = undefined;
        const count = cook(recipe, &nodes);
        try testing.expect(shader.check(&nodes, count));
        // Todos sirven para algo.
        var look = std.mem.zeroes(@import("look.zig").Look);
        shader.attach(&look, &nodes, count);
        try testing.expectEqual((@as(u64, 1) << @intCast(count - 1)) - 1, look.masks.shade | look.masks.relief);
    }
}

test "conectar, añadir y quitar al azar deja siempre algo que se puede calcular" {
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    var nodes: [shader.most]Node = undefined;
    var list: List = .{ .nodes = &nodes, .count = 0 };
    for (0..20000) |_| {
        const what = r.uintLessThan(u32, 8);
        if (list.count == 0 or what < 2) {
            list.add(@enumFromInt(r.intRangeLessThan(u32, 1, shader.op_count)), .{ 0, 0 });
        } else if (what == 2 and list.count > 1) {
            list.remove(r.uintLessThan(usize, list.count - 1));
        } else {
            list.link(r.uintLessThan(usize, list.count), r.uintLessThan(usize, list.count), r.uintLessThan(usize, 7));
        }
        try testing.expect(shader.check(&nodes, list.count));
    }
}
