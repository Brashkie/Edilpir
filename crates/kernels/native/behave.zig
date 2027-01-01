//! Lo que hace un objeto al jugar, dicho con nodos: cuándo pasa algo, qué números hacen falta
//! y qué hacer. No se compila nada: se recorren en orden en cada imagen.
//!
//! Lo que va por un cable es un número, y una señal es uno mayor que 0,5. Lo que pasa de una
//! vez (un sonido, unos puntos...) ocurre al encenderse su señal; lo demás, mientras dura. Sin
//! conectar, «Cuándo» es siempre.

const std = @import("std");
const wiring = @import("wiring.zig");
const none = wiring.none;
const most = wiring.most;

pub const Op = enum(u32) {
    /// No hay nodo de resultado, pero su sitio se guarda: el panel cuenta desde el siguiente.
    output,
    start,
    key,
    touch,
    near,
    every,
    wait,
    toggle,
    logic,
    compare,
    data,
    random,
    count,
    math,
    smooth,
    move,
    turn,
    place,
    chase,
    size,
    paint,
    vanish,
    push,
    copy,
    points,
    say,
    sound,
    finish,
    _,
};
pub const op_count = @typeInfo(Op).@"enum".fields.len;
pub const Node = wiring.Node(Op, &kinds, false);

const Input = wiring.Input;
const when: Input = .{ .name = "Cuándo" };

fn number(name: []const u8, slot: u8, start: f32, speed: f32) Input {
    return .{ .name = name, .slot = slot, .speed = speed, .start = @splat(start), .range = .{ -1e5, 1e5 } };
}
fn axes(x: f32, y: f32, z: f32, speed: f32) [4]Input {
    return .{ when, number("X", 0, x, speed), number("Y", 1, y, speed), number("Z", 2, z, speed) };
}

/// En el orden de `Op`. Las teclas son las de `KEYS` en `src/behave.rs`.
pub const kinds = [op_count]wiring.Kind{
    .{ .name = "Nada" },
    .{ .name = "Al empezar", .modes = &.{ "La partida", "Si es una copia", "Si es el original" } },
    .{ .name = "Tecla", .modes = &.{ "Espacio", "E", "F", "Q", "T", "X", "1", "2", "3", "Intro", "Arriba", "Abajo", "Izquierda", "Derecha", "Botón del ratón" } },
    .{ .name = "Al tocarlo" },
    .{ .name = "Jugador cerca", .modes = &.{ "Cerca", "Cerca y a la vista", "Lejos" }, .inputs = &.{number("Metros", 0, 3, 0.05)} },
    .{ .name = "Cada cierto tiempo", .inputs = &.{number("Segundos", 0, 1, 0.02)} },
    .{ .name = "Esperar", .inputs = &.{ when, number("Segundos", 0, 1, 0.02) } },
    .{ .name = "Interruptor", .modes = &.{ "Empieza apagado", "Empieza encendido" }, .inputs = &.{when} },
    .{ .name = "Juntar", .modes = &.{ "Las dos", "Alguna", "Una sin la otra" }, .inputs = &.{ .{ .name = "Una" }, .{ .name = "Otra" } } },
    .{ .name = "Comparar", .modes = &.{ "Mayor que", "Menor que", "Igual a" }, .inputs = &.{ number("Uno", 0, 0, 0.05), number("Otro", 1, 1, 0.05) } },
    .{ .name = "Dato", .modes = &.{ "Segundos de partida", "Puntos", "Metros al jugador", "Altura", "X", "Z", "Giro" } },
    .{ .name = "Azar", .inputs = &.{ when, number("Desde", 0, 0, 0.05), number("Hasta", 1, 1, 0.05) } },
    .{ .name = "Contar", .inputs = &.{ when, .{ .name = "A cero" }, number("De", 0, 1, 0.05) } },
    .{ .name = "Cuenta", .modes = &.{ "Sumar", "Restar", "Multiplicar", "Dividir", "El menor", "El mayor", "Vaivén" }, .inputs = &.{ number("Uno", 0, 1, 0.05), number("Otro", 1, 1, 0.05) } },
    .{ .name = "Poco a poco", .inputs = &.{ number("Hasta", 0, 1, 0.05), number("Por segundo", 1, 1, 0.05) } },
    .{ .name = "Mover", .modes = &.{ "En el mundo", "Hacia donde mira" }, .inputs = &axes(0, 0, 1, 0.05) },
    .{ .name = "Girar", .inputs = &axes(0, 90, 0, 1) },
    .{ .name = "Colocar", .modes = &.{ "Desde donde empezó", "En el mundo", "Desde el jugador" }, .inputs = &axes(0, 1, 0, 0.05) },
    .{ .name = "Perseguir", .modes = &.{ "Perseguir", "Huir", "Solo mirarlo" }, .inputs = &.{ when, number("Metros/s", 0, 2, 0.05) } },
    .{ .name = "Tamaño", .inputs = &.{ when, number("Veces", 0, 1.5, 0.02) } },
    .{ .name = "Color", .inputs = &.{
        when,
        .{ .name = "Color", .slot = 0, .wide = true, .tint = true, .fixed = true, .range = .{ 0, 1 }, .start = .{ 1, 0.5, 0.1 } },
        number("Brillo", 3, 0, 0.05),
    } },
    .{ .name = "Desaparecer", .modes = &.{ "Mientras dure", "Al revés", "Para siempre" }, .inputs = &.{when} },
    .{ .name = "Empujar", .modes = &.{ "Este objeto", "Al jugador" }, .inputs = &axes(0, 5, 0, 0.05) },
    .{ .name = "Copiar", .modes = &.{ "Donde está", "Donde el jugador" }, .inputs = &.{when} },
    .{ .name = "Puntos", .inputs = &.{ when, number("Cuántos", 0, 1, 0.05) } },
    .{ .name = "Mensaje", .modes = &.{ "Su nombre", "¡Bien!", "¡Cuidado!", "¡Te pillé!", "Un número" }, .inputs = &.{ when, number("Número", 0, 0, 0.05) } },
    .{ .name = "Sonido", .modes = &.{ "Una nota", "Moneda", "Salto", "Golpe" }, .inputs = &.{ when, number("Hercios", 0, 660, 2), number("Segundos", 1, 0.1, 0.005) } },
    .{ .name = "Partida", .modes = &.{ "Ganar", "Volver al principio" }, .inputs = &.{when} },
};

/// Si da una señal, y no un número.
pub fn signals(op: Op) bool {
    return switch (op) {
        .start, .key, .touch, .near, .every, .wait, .toggle, .logic, .compare => true,
        else => false,
    };
}

/// Si cambia algo del juego.
pub fn acts(op: Op) bool {
    return @intFromEnum(op) >= @intFromEnum(Op.move);
}

/// Lo que recuerda cada objeto. Empieza todo a cero.
pub const Mind = extern struct {
    held: [most][2]f32 = @splat(@splat(0)),
    /// Un bit por nodo: si su señal estaba encendida.
    was: u64 = 0,
    begun: u32 = 0,
};

/// Cómo está todo. Sitio, giro en radianes y escala.
pub const View = extern struct {
    seconds: f32,
    time: f32,
    points: f32,
    start: [9]f32,
    pose: [9]f32,
    player: [3]f32,
    /// Hacia dónde mira.
    facing: f32,
    /// Un bit por tecla de las del nodo.
    keys: u32,
    touching: bool,
    /// Si nada tapa al jugador.
    seen: bool,
    copied: bool,
    seed: u32,
};

/// Lo que hay que hacer.
pub const Wants = extern struct {
    /// Cómo queda, y cuánto se ha movido y girado a lo que lleve.
    pose: [9]f32,
    delta: [6]f32 = @splat(0),
    /// 0 no se mueve, 1 se mueve poco a poco, 2 va de golpe.
    moved: u32 = 0,
    /// 1 cambia de color, 2 vuelve al suyo.
    paint: u32 = 0,
    color: [3]f32 = @splat(0),
    glow: f32 = 0,
    /// 1 se ve, 2 se oculta, 3 desaparece del todo.
    show: u32 = 0,
    push: [3]f32 = @splat(0),
    shove: [3]f32 = @splat(0),
    /// 1 aquí, 2 donde quien juega.
    copy: u32 = 0,
    points: f32 = 0,
    /// Qué mensaje, desde 1, y su número.
    say: u32 = 0,
    number: f32 = 0,
    /// Qué sonido, desde 1, y cómo es la nota.
    sound: u32 = 0,
    beep: [2]f32 = @splat(0),
    /// 1 gana, 2 vuelve al principio.
    finish: u32 = 0,
};

fn sane(x: f32) f32 {
    return if (std.math.isFinite(x)) std.math.clamp(x, -1e6, 1e6) else 0;
}

const Turn = struct {
    nodes: []const Node,
    mind: *Mind,
    view: *const View,
    out: *Wants,
    gives: [most]f32 = @splat(0),
    i: usize = 0,

    /// Lo que llega a una entrada.
    fn get(t: *const Turn, k: usize) f32 {
        const node = &t.nodes[t.i];
        if (node.known(k)) return t.gives[node.links[k]];
        return node.values[kinds[@intFromEnum(node.op)].inputs[k].slot.?];
    }

    /// Una señal. Sin conectar vale `free`.
    fn on(t: *const Turn, k: usize, free: bool) bool {
        const node = &t.nodes[t.i];
        return if (node.known(k)) t.gives[node.links[k]] > 0.5 else free;
    }

    fn wasOn(t: *const Turn) bool {
        return t.mind.was >> @intCast(t.i) & 1 != 0;
    }

    fn three(t: *const Turn) [3]f32 {
        return .{ t.get(1), t.get(2), t.get(3) };
    }

    fn lead(t: *Turn, k: usize, by: f32) void {
        t.out.delta[k] = sane(t.out.delta[k] + by);
        t.out.pose[k] = sane(t.out.pose[k] + by);
        t.out.moved = @max(t.out.moved, 1);
    }

    fn put(t: *Turn, k: usize, to: f32) void {
        t.out.pose[k] = sane(to);
        t.out.moved = 2;
    }

    fn apart(t: *const Turn) f32 {
        const v = t.view;
        return std.math.hypot(std.math.hypot(v.player[0] - v.pose[0], v.player[1] - v.pose[1]), v.player[2] - v.pose[2]);
    }

    fn step(t: *Turn) f32 {
        const node = &t.nodes[t.i];
        const v = t.view;
        const out = t.out;
        const own = &t.mind.held[t.i];
        const first = t.mind.begun == 0;
        // Casi todos tienen delante su «Cuándo».
        const timed = node.op == .wait or node.op == .toggle or node.op == .random or node.op == .count or acts(node.op);
        const live = timed and t.on(0, true);
        const rising = live and !t.wasOn();
        const falling = timed and !live and t.wasOn();
        if (live) t.mind.was |= @as(u64, 1) << @intCast(t.i) else t.mind.was &= ~(@as(u64, 1) << @intCast(t.i));
        switch (node.op) {
            .start => return yes(switch (node.mode) {
                0 => first,
                1 => v.copied,
                else => !v.copied,
            }),
            .key => return yes(v.keys >> @intCast(@min(node.mode, 31)) & 1 != 0),
            .touch => return yes(v.touching),
            .near => {
                const close = t.apart() < t.get(0);
                return yes(switch (node.mode) {
                    0 => close,
                    1 => close and v.seen,
                    else => !close,
                });
            },
            .every => {
                const each = @max(t.get(0), 1e-3);
                own[0] += v.seconds;
                if (own[0] < each) return 0;
                own[0] = @mod(own[0], each);
                return 1;
            },
            .wait => {
                if (own[1] == 0) {
                    if (!rising) return 0;
                    own.* = .{ 0, 1 };
                } else own[0] += v.seconds;
                if (own[0] < t.get(1)) return 0;
                // Si mientras tanto ha llegado otra, empieza otra vez.
                own.* = .{ 0, @floatFromInt(@intFromBool(rising)) };
                return 1;
            },
            .toggle => {
                if (first) own[0] = @floatFromInt(node.mode);
                // Lo que ya estaba encendido al empezar no cuenta como pulsarlo.
                if (rising and (node.known(0) or !first)) own[0] = 1 - own[0];
                return own[0];
            },
            .logic => return yes(switch (node.mode) {
                0 => t.on(0, true) and t.on(1, true),
                1 => t.on(0, false) or t.on(1, false),
                else => t.on(0, true) and !t.on(1, false),
            }),
            .compare => {
                const a = t.get(0);
                const b = t.get(1);
                return yes(switch (node.mode) {
                    0 => a > b,
                    1 => a < b,
                    else => @abs(a - b) < 1e-3 * @max(@abs(a), @abs(b), 1),
                });
            },
            .data => return switch (node.mode) {
                0 => v.time,
                1 => v.points,
                2 => t.apart(),
                3 => v.pose[1],
                4 => v.pose[0],
                5 => v.pose[2],
                else => v.pose[4] * 180 / std.math.pi,
            },
            .random => {
                if (rising or first) {
                    var random = std.Random.SplitMix64.init(@as(u64, v.seed) << 8 | t.i);
                    const part: f32 = @floatFromInt(random.next() >> 40);
                    own[0] = t.get(1) + (t.get(2) - t.get(1)) * part / (1 << 24);
                }
                return own[0];
            },
            .count => {
                if (rising and (node.known(0) or first)) own[0] += t.get(2);
                if (t.on(1, false)) own[0] = 0;
                return own[0];
            },
            .math => {
                const a = t.get(0);
                const b = t.get(1);
                return switch (node.mode) {
                    0 => a + b,
                    1 => a - b,
                    2 => a * b,
                    3 => if (b == 0) 0 else a / b,
                    4 => @min(a, b),
                    5 => @max(a, b),
                    else => a * @sin(@mod(b, 1) * std.math.tau),
                };
            },
            .smooth => {
                const most_now = @abs(t.get(1)) * v.seconds;
                own[0] += std.math.clamp(t.get(0) - own[0], -most_now, most_now);
                return own[0];
            },
            .move => if (live) {
                var by = t.three();
                if (node.mode == 1) {
                    const s = @sin(v.pose[4]);
                    const c = @cos(v.pose[4]);
                    by = .{ by[0] * c + by[2] * s, by[1], by[2] * c - by[0] * s };
                }
                for (by, 0..) |x, k| if (x != 0) t.lead(k, x * v.seconds);
            },
            .turn => if (live) {
                for (t.three(), 3..) |x, k| if (x != 0) t.lead(k, x * v.seconds * std.math.pi / 180);
            },
            .place => if (live) {
                for (t.three(), 0..) |x, k| t.put(k, x + switch (node.mode) {
                    0 => v.start[k],
                    1 => 0,
                    else => v.player[k],
                });
                // Quieto no se vuelve a colocar: si cae, que caiga.
                if (!rising and std.meta.eql(out.pose[0..3].*, v.pose[0..3].*) and out.moved == 2) out.moved = 0;
            },
            .chase => if (live) {
                const x = v.player[0] - v.pose[0];
                const z = v.player[2] - v.pose[2];
                const far = std.math.hypot(x, z);
                if (far < 0.05) return 1;
                const way: f32 = if (node.mode == 1) -1 else 1;
                const turn = std.math.atan2(x * way, z * way) - v.pose[4];
                t.lead(4, turn - @round(turn / std.math.tau) * std.math.tau);
                if (node.mode == 2) return 1;
                const pace = @min(t.get(1) * v.seconds, if (way > 0) far else std.math.inf(f32)) * way / far;
                t.lead(0, x * pace);
                t.lead(2, z * pace);
            },
            .size => if (live or falling) {
                const by = if (live) t.get(1) else 1;
                if (own[0] != by or rising) for (6..9) |k| t.put(k, v.start[k] * by);
                own[0] = by;
            },
            .paint => {
                if (rising or live and own[0] != t.get(2)) {
                    out.paint = 1;
                    out.color = node.values[0..3].*;
                    out.glow = std.math.clamp(t.get(2), 0, 100);
                    own[0] = t.get(2);
                }
                if (falling and out.paint == 0) out.paint = 2;
            },
            .vanish => if (node.mode == 2) {
                if (rising) out.show = 3;
            } else {
                const hide = live == (node.mode == 0);
                if ((rising or falling or first) and (hide or !first) and out.show != 3) out.show = if (hide) 2 else 1;
            },
            .push => if (rising) {
                const to = if (node.mode == 0) &out.push else &out.shove;
                for (to, t.three()) |*o, x| o.* = std.math.clamp(o.* + x, -200, 200);
            },
            .copy => if (rising and !v.copied) {
                out.copy = node.mode + 1;
            },
            .points => if (rising) {
                out.points = sane(out.points + t.get(1));
            },
            .say => if (rising) {
                out.say = node.mode + 1;
                out.number = sane(t.get(1));
            },
            .sound => if (rising) {
                out.sound = node.mode + 1;
                out.beep = .{ std.math.clamp(t.get(1), 20, 20000), std.math.clamp(t.get(2), 0.01, 5) };
            },
            .finish => if (rising) {
                out.finish = node.mode + 1;
            },
            else => {},
        }
        // Lo que hace algo pasa su señal, para encadenar.
        return yes(live);
    }
};

fn yes(x: bool) f32 {
    return if (x) 1 else 0;
}

/// Pasa una imagen. Los nodos tienen que estar comprobados.
pub fn run(nodes: []const Node, mind: *Mind, view: *const View, out: *Wants) void {
    out.* = .{ .pose = view.pose };
    var t: Turn = .{ .nodes = nodes, .mind = mind, .view = view, .out = out };
    for (0..nodes.len) |i| {
        t.i = i;
        t.gives[i] = sane(t.step());
    }
    mind.begun = 1;
}

pub fn check(nodes: [*]const Node, count: usize) callconv(.c) bool {
    return Node.check(nodes[0..count]);
}

/// Si hace falta saber si se ve a quien juega, que cuesta más.
pub fn looks(nodes: [*]const Node, count: usize) callconv(.c) bool {
    for (nodes[0..count]) |*n| if (n.op == .near and n.mode == 1) return true;
    return false;
}

pub fn step(nodes: [*]const Node, count: usize, mind: *Mind, view: *const View, out: *Wants) callconv(.c) void {
    run(nodes[0..count], mind, view, out);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const calm: View = .{
    .seconds = 0.1,
    .time = 0,
    .points = 0,
    .start = .{ 0, 1, 0, 0, 0, 0, 1, 1, 1 },
    .pose = .{ 0, 1, 0, 0, 0, 0, 1, 1, 1 },
    .player = .{ 10, 1, 0 },
    .facing = 0,
    .keys = 0,
    .touching = false,
    .seen = true,
    .copied = false,
    .seed = 1,
};

fn linked(op: Op, mode: u32, links: []const u32) Node {
    var node: Node = .init(op, mode, .{ 0, 0 });
    @memcpy(node.links[0..links.len], links);
    return node;
}

test "una tecla hace lo suyo una vez, y lo que dura, mientras se pulsa" {
    const nodes = [_]Node{ linked(.key, 1, &.{}), linked(.points, 0, &.{0}), linked(.move, 0, &.{0}), linked(.paint, 0, &.{0}), linked(.sound, 1, &.{1}) };
    try testing.expect(Node.check(&nodes));
    var mind: Mind = .{};
    var out: Wants = undefined;
    var view = calm;
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.points == 0 and out.moved == 0 and out.paint == 0 and out.sound == 0);
    view.keys = 2;
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.points == 1 and out.moved == 1 and out.paint == 1 and out.sound == 2);
    try testing.expectApproxEqAbs(0.1, out.pose[2], 1e-6);
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.points == 0 and out.moved == 1 and out.paint == 0);
    view.keys = 0;
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.moved == 0 and out.paint == 2);
}

test "esperar, contar, comparar y apagar y encender" {
    const nodes = [_]Node{ linked(.every, 0, &.{}), linked(.wait, 0, &.{0}), linked(.toggle, 0, &.{0}), linked(.count, 0, &.{0}), linked(.compare, 0, &.{3}), linked(.finish, 0, &.{4}), linked(.size, 0, &.{2}), linked(.points, 0, &.{1}) };
    var mind: Mind = .{};
    var out: Wants = undefined;
    var wins: f32 = 0;
    var sum: f32 = 0;
    for (1..36) |i| {
        run(&nodes, &mind, &calm, &out);
        if (out.finish == 1) wins += @floatFromInt(i);
        sum += out.points;
        if (i == 10) try testing.expectApproxEqAbs(1.5, out.pose[6], 1e-6);
        if (i == 20) try testing.expect(out.moved == 2 and out.pose[6] == 1);
    }
    // A los dos segundos la cuenta pasa de 1, y solo una vez.
    try testing.expect(wins >= 20 and wins <= 21 and sum == 2);
}

test "los del original no los hacen sus copias, y perseguir llega sin pasarse" {
    const nodes = [_]Node{ linked(.start, 2, &.{}), linked(.copy, 0, &.{}), linked(.vanish, 0, &.{0}), linked(.chase, 0, &.{}) };
    var out: Wants = undefined;
    var view = calm;
    view.player = .{ 0.15, 1, 0 };
    var mind: Mind = .{};
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.copy == 1 and out.show == 2 and @abs(out.pose[0] - 0.15) < 1e-6);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, out.pose[4], 1e-5);
    mind = .{};
    view.copied = true;
    run(&nodes, &mind, &view, &out);
    try testing.expect(out.copy == 0 and out.show == 0);
}

test "con cualquier cosa conectada y valores absurdos sale algo posible" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..3000) |_| {
        var nodes: [most]Node = undefined;
        const count = r.intRangeAtMost(usize, 1, most);
        for (nodes[0..count], 0..) |*node, i| {
            const op: Op = @enumFromInt(r.intRangeLessThan(u32, 1, op_count));
            const kind = &kinds[@intFromEnum(op)];
            node.* = .init(op, r.uintLessThan(u32, @intCast(@max(kind.modes.len, 1))), .{ 0, 0 });
            for (kind.inputs, 0..) |*input, k| if (i > 0 and !input.fixed and r.boolean()) {
                node.links[k] = r.uintLessThan(u32, @intCast(i));
            };
            for (&node.values) |*v| v.* = (r.float(f32) - 0.5) * @exp(r.float(f32) * 20);
        }
        try testing.expect(check(&nodes, count));
        var mind: Mind = .{};
        var out: Wants = undefined;
        var view = calm;
        for (0..8) |_| {
            view.keys = r.int(u32);
            view.touching = r.boolean();
            view.pose = out: {
                run(nodes[0..count], &mind, &view, &out);
                break :out out.pose;
            };
            for (out.pose ++ out.delta ++ out.push ++ out.shove ++ out.beep ++ [_]f32{ out.points, out.number, out.glow }) |x| try testing.expect(@abs(x) <= 1e6);
        }
    }
}
