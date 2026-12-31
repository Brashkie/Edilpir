//! Cómo se mueve un cuerpo al andar, sin claves: qué partes son piernas y brazos, y qué
//! postura les toca en cada instante. El personaje mira hacia +Z.

const std = @import("std");
const m = @import("math.zig");

const V = m.V;
const P = m.P;
const none = std.math.maxInt(u32);

/// Una parte del cuerpo: un objeto que cuelga de él, o un hueso. Coincide con `Part` en
/// `crates/kernels/src/gait.rs`.
const Part = extern struct {
    low: P,
    high: P,
    /// De dónde a dónde va, si es un hueso.
    head: P,
    tail: P,
    /// Siempre va antes que él.
    parent: u32,
    is_bone: bool,
    /// Lo que dice su nombre: 1, pierna; 2, brazo.
    hint: u32,
};

/// 0 no se mueve sola; 1 muslo o pierna entera; 2 de la rodilla para abajo; 3 brazo;
/// 4 del codo para abajo.
const Kind = enum(u32) { still, leg, shin, arm, forearm };

const Limb = extern struct {
    kind: Kind = .still,
    /// Media vuelta de más: los dos lados van al revés.
    turn: f32 = 0,
    /// Lo que hay que bajar un brazo que se dibujó en cruz.
    drop: f32 = 0,
    /// Alrededor de qué punto gira.
    pivot: P = .{ 0, 0, 0 },
};

const Gait = extern struct {
    phase: f32 = 0,
    /// Cuánto anda, cuánto está en el aire y cuánto nada, de 0 a 1. Cambian poco a poco.
    stride: f32 = 0,
    air: f32 = 0,
    swim: f32 = 0,
    /// Lo que abre las piernas, en radianes.
    wide: f32 = 0,
    time: f32 = 0,
};

const Step = extern struct {
    seconds: f32,
    /// Metros por segundo sobre lo que pisa, y lo que miden sus piernas y él.
    speed: f32,
    leg: f32,
    height: f32,
    grounded: bool,
    wet: f32,
};

fn center(p: *const Part) V {
    return (@as(V, p.low) + @as(V, p.high)) * m.splat(0.5);
}

/// Si hay otra parte igual al otro lado. Una cola o una antena no la tienen.
fn mirrored(parts: []const Part, i: usize, height: f32) bool {
    const c = center(&parts[i]);
    for (parts, 0..) |*o, k| {
        const d = center(o);
        if (k != i and c[0] * d[0] < 0 and @abs(c[0] + d[0]) < height * 0.06 and @abs(c[1] - d[1]) < height * 0.06 and @abs(c[2] - d[2]) < height * 0.12) return true;
    }
    return false;
}

fn hangs(parts: []const Part, limbs: []const Limb, i: usize) Kind {
    var at = parts[i].parent;
    while (at < i) : (at = parts[at].parent) if (limbs[at].kind != .still) return limbs[at].kind;
    return .still;
}

/// Reconoce las piernas y los brazos. Las medidas van desde los pies, con el centro en cero.
/// Devuelve lo que miden las piernas, o cero.
export fn edilpir_gait_learn(all: [*]const Part, count: usize, height: f32, limbs: [*]Limb) f32 {
    const parts = all[0..count];
    const out = limbs[0..count];
    @memset(out, .{});
    if (!(height > 0) or count == 0) return 0;
    if (parts[0].is_bone) bones(parts, height, out) else pieces(parts, height, out);
    // A cuatro patas, las que van juntas son las cruzadas.
    var legs: f32 = 0;
    var middle: f32 = 0;
    var longest: f32 = 0;
    for (out) |*l| if (l.kind == .leg) {
        legs += 1;
        middle += l.pivot[2];
        longest = @max(longest, l.pivot[1]);
    };
    if (legs >= 4) for (out) |*l| {
        if (l.kind == .leg and l.pivot[2] < middle / legs) l.turn = 0.5 - l.turn;
    };
    for (out, parts, 0..) |*l, *p, i| if (l.kind == .shin or l.kind == .forearm) {
        var at = p.parent;
        while (at < i and out[at].kind != .leg and out[at].kind != .arm) at = parts[at].parent;
        if (at < i) l.turn = out[at].turn;
    };
    return longest;
}

fn pieces(parts: []const Part, height: f32, out: []Limb) void {
    var wide: f32 = 0;
    for (parts) |*p| wide = @max(wide, @max(@abs(p.low[0]), @abs(p.high[0])));
    for (parts, out, 0..) |*p, *l, i| {
        const size = @as(V, p.high) - @as(V, p.low);
        const c = center(p);
        const side: f32 = if (c[0] > 0) 0 else 0.5;
        // Se dobla por donde se junta con el cuerpo.
        const top = P{ c[0], p.high[1] - @min(size[0], size[1]) * 0.3, c[2] };
        if (hangs(parts, out, i) != .still) continue;
        const pair = mirrored(parts, i, height);
        const low = p.low[1] / height;
        const high = p.high[1] / height;
        if (p.hint == 1 or (p.hint == 0 and pair and low < 0.12 and high < 0.62 and size[1] > height * 0.12 and size[1] > size[0])) {
            l.* = .{ .kind = .leg, .turn = side, .pivot = top };
        } else if (p.hint == 2 or (p.hint == 0 and pair and low > 0.1 and high > 0.4 and high < 0.92 and size[1] > size[0] * 1.2 and @abs(c[0]) + size[0] * 0.5 > wide * 0.75)) {
            l.* = .{ .kind = .arm, .turn = side + 0.5, .pivot = top };
        }
    }
}

fn bones(parts: []const Part, height: f32, out: []Limb) void {
    for (parts, 0..) |*leaf, i| {
        for (parts[i + 1 ..]) |*o| {
            if (o.parent == i) break;
        } else {
            // Desde la punta hacia arriba mientras siga al mismo lado.
            const side = leaf.head[0] + leaf.tail[0];
            if (@abs(side) < height * 0.05) continue;
            var chain: [16]u32 = undefined;
            var n: usize = 0;
            var at: u32 = @intCast(i);
            while (at != none and n < chain.len) : (at = parts[at].parent) {
                const p = &parts[at];
                if ((p.head[0] + p.tail[0]) * std.math.sign(side) < height * 0.04) break;
                chain[n] = at;
                n += 1;
            }
            if (n == 0) continue;
            var top = parts[chain[n - 1]];
            const is_leg = leaf.tail[1] < height * 0.2 and top.head[1] < height * 0.7;
            // La clavícula no gira con el brazo.
            if (!is_leg and n > 2 and length(&top) < length(&parts[chain[n - 2]]) * 0.7) {
                n -= 1;
                top = parts[chain[n - 1]];
            }
            if (!is_leg and !(top.head[1] > height * 0.45 and top.head[1] < height * 0.92)) continue;
            const turn: f32 = if (side > 0) 0 else 0.5;
            const way = m.normalize(@as(V, top.tail) - @as(V, top.head));
            out[chain[n - 1]] = .{
                .kind = if (is_leg) .leg else .arm,
                .turn = if (is_leg) turn else turn + 0.5,
                // En cruz queda a unos quince grados del cuerpo; si ya cuelga, no se toca.
                .drop = if (is_leg) 0 else -std.math.sign(side) * @max(std.math.acos(std.math.clamp(-way[1], -1, 1)) - 0.26, 0),
                .pivot = top.head,
            };
            if (n > 1) {
                const next = chain[n - 2];
                if (out[next].kind == .still) out[next] = .{ .kind = if (is_leg) .shin else .forearm, .pivot = parts[next].head };
            }
        }
    }
}

fn length(p: *const Part) f32 {
    return m.length(@as(V, p.tail) - @as(V, p.head));
}

fn toward(value: *f32, goal: f32, seconds: f32, pace: f32) void {
    value.* += (goal - value.*) * (1 - @exp(-seconds * pace));
}

/// Pasa el tiempo.
export fn edilpir_gait_step(g: *Gait, s: *const Step) void {
    const seconds = std.math.clamp(s.seconds, 0, 0.1);
    const size = @sqrt(@max(s.height, 0.01) * 9.81);
    const pace = s.speed / size;
    const swims = !s.grounded and s.wet > 0.35;
    toward(&g.stride, std.math.clamp(pace * 6, 0, 1), seconds, 12);
    toward(&g.air, if (s.grounded or swims) 0 else 1, seconds, 10);
    toward(&g.swim, if (swims) 1 else 0, seconds, 5);
    toward(&g.wide, std.math.clamp(0.3 + pace * 0.42, 0, 0.95), seconds, 8);
    // Lo que avanza un pie apoyado es lo que avanza el cuerpo: así no patina.
    const cycle = 4 * @max(s.leg, s.height * 0.2) * @sin(@max(g.wide, 0.2));
    const walked = @min(s.speed / cycle, 3.2 * @sqrt(1.7 / @max(s.height, 0.2)));
    const wading = 0.55 + pace;
    g.phase += seconds * (walked * (1 - g.swim) + wading * g.swim);
    g.phase -= @floor(g.phase);
    g.time = @mod(g.time + seconds, 1000);
}

inline fn wave(turns: f32) f32 {
    return @sin(turns * std.math.tau);
}

/// Los ángulos de una parte: alrededor de X y de Z. Hacia delante es negativo.
export fn edilpir_gait_limb(g: *const Gait, l: *const Limb, out: *[2]f32) void {
    const at = g.phase + l.turn;
    const land = g.stride * (1 - g.air) * (1 - g.swim);
    // Cada lado cae de una manera.
    const uneven: f32 = if (l.turn - @floor(l.turn) < 0.25) 1 else -0.6;
    const breath = @sin(g.time * 1.9);
    const flutter = wave(g.phase * 3 + l.turn);
    out.* = switch (l.kind) {
        .still => .{ 0, 0 },
        .leg => .{ -g.wide * wave(at) * land - 0.45 * uneven * g.air + (0.12 + 0.3 * flutter) * g.swim, 0 },
        // Se dobla mientras la pierna va hacia delante, y nunca al revés.
        .shin => .{ g.wide * 1.35 * @max(wave(at + 0.2), 0) * land + 0.7 * g.air + 0.25 * (1 + flutter) * g.swim, 0 },
        .arm => .{
            -g.wide * 0.85 * wave(at) * land + 0.03 * breath * (1 - g.stride) - 0.5 * g.air + (-2.2 + 1.0 * wave(at)) * g.swim,
            l.drop * (1 - 0.35 * g.air),
        },
        .forearm => .{ -(0.12 + 0.75 * g.wide * land + 0.5 * g.air + 0.3 * g.swim), 0 },
    };
}

/// El cuerpo entero: lo que sube, y lo que se inclina hacia delante y de lado. `legs` es si
/// tiene piernas; sin ellas se balancea más, para que se note que anda.
export fn edilpir_gait_body(g: *const Gait, height: f32, legs: bool, out: *P) void {
    const land = g.stride * (1 - g.air) * (1 - g.swim);
    const bounce = 0.5 - 0.5 * wave(g.phase * 2 + 0.25);
    out.* = .{
        height * (if (legs) @as(f32, 0.02) else 0.035) * bounce * land + height * 0.012 * @sin(g.time * 2.1) * g.swim,
        (0.03 + g.wide * 0.1) * land + 0.06 * g.air + (0.12 + 0.95 * g.stride) * g.swim,
        (if (legs) @as(f32, 0.02) else 0.075) * wave(g.phase) * land,
    };
}

const testing = std.testing;

fn box(low: P, high: P, parent: u32) Part {
    return .{ .low = low, .high = high, .head = low, .tail = high, .parent = parent, .is_bone = false, .hint = 0 };
}

fn bone(head: P, tail: P, parent: u32) Part {
    return .{ .low = @min(@as(V, head), @as(V, tail)), .high = @max(@as(V, head), @as(V, tail)), .head = head, .tail = tail, .parent = parent, .is_bone = true, .hint = 0 };
}

test "reconoce piernas y brazos de piezas y de huesos" {
    var limbs: [16]Limb = undefined;
    // Cuerpo aparte: cabeza, orejas, antena, dos piernas con sus botas y dos brazos.
    const robot = [_]Part{
        box(.{ -0.3, 1.1, -0.3 }, .{ 0.3, 1.7, 0.3 }, none),   box(.{ -0.02, 1.7, -0.02 }, .{ 0.02, 1.9, 0.02 }, 0),
        box(.{ 0.25, 1.4, -0.05 }, .{ 0.35, 1.8, 0.05 }, 0),   box(.{ -0.35, 1.4, -0.05 }, .{ -0.25, 1.8, 0.05 }, 0),
        box(.{ 0.05, 0.05, -0.1 }, .{ 0.25, 0.6, 0.1 }, none), box(.{ -0.25, 0.05, -0.1 }, .{ -0.05, 0.6, 0.1 }, none),
        box(.{ 0.05, 0, -0.1 }, .{ 0.25, 0.15, 0.3 }, 4),      box(.{ -0.25, 0, -0.1 }, .{ -0.05, 0.15, 0.3 }, 5),
        box(.{ 0.35, 0.5, -0.1 }, .{ 0.5, 1.1, 0.1 }, none),   box(.{ -0.5, 0.5, -0.1 }, .{ -0.35, 1.1, 0.1 }, none),
    };
    const long = edilpir_gait_learn(&robot, robot.len, 1.9, &limbs);
    try testing.expect(long > 0.5 and long < 0.6);
    const kinds = [_]Kind{ .still, .still, .still, .still, .leg, .leg, .still, .still, .arm, .arm };
    for (kinds, limbs[0..robot.len]) |k, l| try testing.expectEqual(k, l.kind);
    try testing.expect(limbs[4].turn == 0 and limbs[5].turn == 0.5 and limbs[8].turn == 0.5 and limbs[9].turn == 1);
    // Un esqueleto en cruz, con clavículas y pies.
    const body = [_]Part{
        bone(.{ 0, 0.9, 0 }, .{ 0, 1.4, 0 }, none),      bone(.{ 0, 1.4, 0 }, .{ 0, 1.8, 0 }, 0),
        bone(.{ 0, 1.4, 0 }, .{ 0.15, 1.42, 0 }, 0),     bone(.{ 0.15, 1.42, 0 }, .{ 0.45, 1.42, 0 }, 2),
        bone(.{ 0.45, 1.42, 0 }, .{ 0.75, 1.42, 0 }, 3), bone(.{ 0.1, 0.9, 0 }, .{ 0.1, 0.5, 0 }, 0),
        bone(.{ 0.1, 0.5, 0 }, .{ 0.1, 0.08, 0 }, 5),    bone(.{ 0.1, 0.08, 0 }, .{ 0.1, 0, 0.15 }, 6),
        bone(.{ -0.1, 0.9, 0 }, .{ -0.1, 0.5, 0 }, 0),   bone(.{ -0.1, 0.5, 0 }, .{ -0.1, 0.08, 0 }, 8),
    };
    _ = edilpir_gait_learn(&body, body.len, 1.8, &limbs);
    const own = [_]Kind{ .still, .still, .still, .arm, .forearm, .leg, .shin, .still, .leg, .shin };
    for (own, limbs[0..body.len]) |k, l| try testing.expectEqual(k, l.kind);
    try testing.expect(limbs[3].drop < -1 and limbs[9].turn == 0.5);
}

test "anda, para, salta y nada sin saltos bruscos" {
    var g: Gait = .{};
    const leg: Limb = .{ .kind = .leg };
    const shin: Limb = .{ .kind = .shin };
    var last: [2]f32 = .{ 0, 0 };
    var most: f32 = 0;
    for (0..600) |i| {
        const s: Step = .{ .seconds = 1.0 / 60.0, .speed = if (i < 200) 3.2 else if (i < 300) 0 else 6.5, .leg = 0.8, .height = 1.7, .grounded = i < 400, .wet = if (i > 480) 1 else 0 };
        edilpir_gait_step(&g, &s);
        var now: [2]f32 = undefined;
        edilpir_gait_limb(&g, &leg, &now);
        try testing.expect(@abs(now[0] - last[0]) < 0.35);
        last = now;
        most = @max(most, now[0]);
        if (i == 299) try testing.expect(@abs(now[0]) < 0.01);
        edilpir_gait_limb(&g, &shin, &now);
        try testing.expect(now[0] >= 0);
        var body: P = undefined;
        edilpir_gait_body(&g, 1.7, true, &body);
        try testing.expect(m.finite(body) and @abs(body[0]) < 0.1);
    }
    try testing.expect(most > 0.3 and g.swim > 0.9);
}
