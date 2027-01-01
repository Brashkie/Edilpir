//! La vista de trabajo: la cámara que gira alrededor de un punto y las herramientas
//! que mueven, giran y escalan siguiendo al ratón.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const half_fov = m.half_fov;
const narrowing = m.narrowing;

pub const F2 = [2]f32;

/// Inclinación al mirar desde arriba. Con la mitad exacta de pi, que se redondea hacia
/// arriba, la cámara quedaría boca abajo.
const steepest: f32 = 1.5707962;
/// La vista ortográfica es un teleobjetivo: la misma imagen desde este número de veces
/// más lejos. En pantalla se aparta menos de un píxel de unas paralelas perfectas, y
/// todo lo que parte del ojo sirve igual.
const telephoto: f32 = 256;

pub const Camera = extern struct {
    eye: P,
    right: P,
    up: P,
    forward: P,
    tan_half_fov: f32,
    near: f32,

    pub fn depth(c: *const Camera, p: V) f32 {
        return dot(p - @as(V, c.eye), c.forward);
    }

    /// Posición en píxeles de un punto del mundo, o nada si queda detrás.
    pub fn project(c: *const Camera, p: V, size: F2) ?F2 {
        const away = c.depth(p);
        if (away < c.near) return null;
        const d = p - @as(V, c.eye);
        const scale = size[1] * 0.5 / (c.tan_half_fov * away);
        return .{ size[0] * 0.5 + dot(d, c.right) * scale, size[1] * 0.5 - dot(d, c.up) * scale };
    }
};

const Lens = enum(u32) {
    perspective,
    /// Ortográfica mientras se mire de frente a un eje; al girar vuelve la perspectiva.
    aligned,
    flat,
};

/// Cámara que gira alrededor de un punto.
const Orbit = extern struct {
    target: P,
    distance: f32,
    yaw: f32,
    pitch: f32,
    /// Tamaño de lo que se ha encuadrado.
    radius: f32,
    lens: Lens = .perspective,

    fn camera(o: *const Orbit) Camera {
        const sy = @sin(o.yaw);
        const cy = @cos(o.yaw);
        const sp = @sin(o.pitch);
        const cp = @cos(o.pitch);
        const forward: V = .{ -sy * cp, -sp, -cy * cp };
        const right: V = .{ cy, 0, -sy };
        const away = if (o.lens == .perspective) o.distance else @min(o.distance * telephoto, 1e18);
        return .{
            .eye = @as(V, o.target) - forward * splat(away),
            .right = right,
            .up = m.cross(right, forward),
            .forward = forward,
            .tan_half_fov = if (o.lens == .perspective) half_fov else half_fov * (o.distance / away),
            .near = away * 0.01,
        };
    }
};

/// Encuadra una caja sin cambiar la orientación.
export fn edilpir_orbit_frame(o: *Orbit, low: *const P, high: *const P) void {
    const half = splat(0.5);
    const lo: V = low.*;
    const hi: V = high.*;
    // Se divide antes de sumar para no desbordar con coordenadas enormes.
    o.radius = std.math.clamp(m.length(hi * half - lo * half), 1e-6, 1e15);
    o.target = lo * half + hi * half;
    o.distance = o.radius * 2.8;
}

/// Gira según un arrastre en píxeles.
export fn edilpir_orbit_rotate(o: *Orbit, dx: f32, dy: f32) void {
    o.yaw = @rem(o.yaw - dx * 0.008, std.math.tau);
    o.pitch = std.math.clamp(o.pitch + dy * 0.008, -steepest, steepest);
    if (o.lens == .aligned) o.lens = .perspective;
}

/// Desplaza el objetivo para que siga al cursor.
export fn edilpir_orbit_pan(o: *Orbit, dx: f32, dy: f32, view_height: f32) void {
    const c = o.camera();
    const scale = 2 * half_fov * o.distance / @max(view_height, 1);
    o.target = @as(V, o.target) + (@as(V, c.up) * splat(dy) - @as(V, c.right) * splat(dx)) * splat(scale);
}

export fn edilpir_orbit_zoom(o: *Orbit, steps: f32) void {
    const distance = o.distance * std.math.pow(f32, 0.88, steps);
    o.distance = std.math.clamp(distance, o.radius * 0.01, o.radius * 100);
}

/// Se coloca según el punto al que mira, la distancia, el giro y la inclinación.
export fn edilpir_orbit_follow(o: *Orbit, values: *const [6]f32) void {
    o.target = values[0..3].*;
    o.distance = std.math.clamp(values[3], 1e-6, 1e17);
    o.yaw = values[4];
    o.pitch = std.math.clamp(values[5], -steepest, steepest);
}

export fn edilpir_orbit_camera(o: *const Orbit, out: *Camera) void {
    out.* = o.camera();
}

export fn edilpir_project(c: *const Camera, p: *const P, size: *const F2, out: *F2) bool {
    out.* = c.project(p.*, size.*) orelse return false;
    return true;
}

// -------------------------------------------------------------- herramientas

const Tool = enum(u32) { move, rotate, scale, inset, bevel };

/// Transformación que se está haciendo con el ratón o escribiendo un valor.
const Drag = extern struct {
    tool: Tool,
    /// 0, 1 y 2 son los del mundo; 3, ninguno, y 4, `direction`.
    axis: u32,
    direction: P,
    /// Centro, en el mundo.
    pivot: P,
    camera: Camera,
    /// Tamaño de la vista, y el ratón en ella al empezar y ahora.
    size: F2,
    start: F2,
    now: F2,
    typed: f32,
    has_typed: bool,

    fn way(d: *const Drag) ?V {
        return switch (d.axis) {
            0 => .{ 1, 0, 0 },
            1 => .{ 0, 1, 0 },
            2 => .{ 0, 0, 1 },
            3 => null,
            else => d.direction,
        };
    }

    /// Escala por igual, salvo que haya un eje elegido.
    fn scaled(d: *const Drag, factor: f32) Motion {
        var by: P = @splat(factor);
        if (d.axis < 3) for (&by, 0..) |*x, i| {
            if (i != d.axis) x.* = 1;
        };
        return .{ .kind = .scale, .vector = by };
    }

    /// Lo mismo que el ratón, con el valor escrito: distancia, grados o factor.
    fn exact(d: *const Drag, value: f32) Motion {
        return switch (d.tool) {
            // Sin eje elegido, una distancia necesita alguno: X.
            .move => .{ .kind = .move, .vector = (d.way() orelse V{ 1, 0, 0 }) * splat(value) },
            .rotate => .{
                .kind = .rotate,
                // Sin eje, el que va hacia quien mira.
                .vector = d.way() orelse @as(V, d.camera.forward) * splat(-1),
                .amount = value * (std.math.pi / 180.0),
            },
            .scale => d.scaled(value),
            .inset, .bevel => .{ .kind = .amount, .amount = @max(value, 0) },
        };
    }

    fn motion(d: *const Drag) ?Motion {
        if (d.has_typed) return d.exact(d.typed);
        const c = &d.camera;
        const pivot: V = d.pivot;
        const center = c.project(pivot, d.size) orelse return null;
        const dx = d.now[0] - d.start[0];
        const dy = d.now[1] - d.start[1];
        const depth = c.depth(pivot);
        // Tamaño de un píxel a la profundidad del centro.
        const unit = 2 * c.tan_half_fov * depth / d.size[1];
        switch (d.tool) {
            .move => {
                const axis = d.way() orelse {
                    const by = (@as(V, c.right) * splat(dx) - @as(V, c.up) * splat(dy)) * splat(unit);
                    return .{ .kind = .move, .vector = by };
                };
                // Cuántos píxeles recorre en pantalla una unidad del eje.
                const step = depth * 0.05 * narrowing(c.tan_half_fov);
                const tip = c.project(pivot + axis * splat(step), d.size) orelse return null;
                const ax = (tip[0] - center[0]) / step;
                const ay = (tip[1] - center[1]) / step;
                const square = ax * ax + ay * ay;
                // Si el eje apunta a la cámara vale el movimiento vertical.
                const far = if (@sqrt(square) * depth * narrowing(c.tan_half_fov) > d.size[1] * 0.02) (dx * ax + dy * ay) / square else -dy * unit;
                return .{ .kind = .move, .vector = axis * splat(far) };
            },
            .rotate => {
                const turn = angle(d.now, center) - angle(d.start, center);
                const axis = d.way() orelse return .{ .kind = .rotate, .vector = c.forward, .amount = turn };
                return .{ .kind = .rotate, .vector = axis, .amount = if (dot(axis, c.forward) < 0) -turn else turn };
            },
            .scale => {
                const from = std.math.hypot(d.start[0] - center[0], d.start[1] - center[1]);
                const to = std.math.hypot(d.now[0] - center[0], d.now[1] - center[1]);
                // Desde muy cerca del centro cualquier paso sería enorme: se cuenta como si
                // se empezara a diez píxeles, para que sin moverse no cambie nada.
                const more = @max(10 - from, 0);
                return d.scaled((to + more) / (from + more));
            },
            .inset, .bevel => return .{ .kind = .amount, .amount = @max(dx * unit, 0) },
        }
    }
};

fn angle(p: F2, center: F2) f32 {
    return std.math.atan2(p[1] - center[1], p[0] - center[0]);
}

/// Lo que indica el ratón, ya en unidades del mundo.
const Motion = extern struct {
    kind: enum(u32) { move, rotate, scale, amount },
    vector: P = @splat(0),
    amount: f32 = 0,

    fn point(o: *const Motion, pivot: V, p: V) V {
        return switch (o.kind) {
            .move => p + @as(V, o.vector),
            .rotate => pivot + turned(p - pivot, o.vector, o.amount),
            .scale => pivot + (p - pivot) * @as(V, o.vector),
            .amount => p,
        };
    }
};

/// Giro alrededor de un eje unitario.
fn turned(v: V, axis: V, by: f32) V {
    return turnedBy(v, axis, @sin(by), @cos(by));
}

inline fn turnedBy(v: V, axis: V, s: f32, c: f32) V {
    return v * splat(c) + m.cross(axis, v) * splat(s) + axis * splat(dot(axis, v) * (1 - c));
}

/// Por debajo una escala no se podría invertir.
const min_scale = 0.001;

pub fn validScale(s: f32) f32 {
    return if (@abs(s) < min_scale) std.math.copysign(@as(f32, min_scale), s) else s;
}

/// Falso si desde aquí no se puede saber lo que indica el ratón.
export fn edilpir_drag(d: *const Drag, out: *Motion) bool {
    if (!(d.size[0] > 0 and d.size[1] > 0)) return false;
    out.* = d.motion() orelse return false;
    return true;
}

/// Mueve un objeto: posición, giro y escala. Falso si el resultado no es válido.
export fn edilpir_drag_object(o: *const Motion, pivot: *const P, from: *const [9]f32, out: *[9]f32) bool {
    const at: V = from[0..3].*;
    out.* = from.*;
    out[0..3].* = o.point(pivot.*, at);
    if (o.kind == .rotate) {
        var own: m.Affine = undefined;
        m.rotation(from[3..6], &own);
        for (own[0..3]) |*column| column.* = turned(column.*, o.vector, o.amount);
        var turn: P = undefined;
        m.euler(&own, &turn);
        m.nearestTurn(&turn, from[3..6], out[3..6]);
    }
    if (o.kind == .scale) for (out[6..9], o.vector) |*s, f| {
        if (f != 1) s.* = validScale(s.* * f);
    };
    for (out) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

/// Mueve algunos vértices de un objeto, sin repetir, desde `positions` hasta el mismo sitio
/// de `out`. Con `weights`, cada uno solo esa parte. Falso si alguno se va al infinito.
export fn edilpir_drag_points(o: *const Motion, pivot: *const P, to_world: *const m.Affine, to_local: *const m.Affine, positions: [*]const P, chosen: [*]const u32, weights: ?[*]const f32, count: usize, out: [*]P) bool {
    const Context = struct {
        o: Motion,
        pivot: V,
        to_world: m.Affine,
        to_local: m.Affine,
        positions: [*]const P,
        chosen: []const u32,
        weights: ?[*]const f32,
        out: [*]P,
        bad: std.atomic.Value(bool) = .init(false),

        fn part(c: *@This(), _: usize, from: usize, to: usize) void {
            // El giro calcula su seno una vez.
            const own = c.*;
            var good = true;
            switch (own.o.kind) {
                inline else => |kind| {
                    var motion = own.o;
                    motion.kind = kind;
                    const s = @sin(motion.amount);
                    const k = @cos(motion.amount);
                    for (own.chosen[from..to], from..) |v, i| {
                        const at = m.point(&own.to_world, own.positions[v]);
                        const part_of: f32 = if (own.weights) |w| w[i] else 1;
                        const moved = if (kind != .rotate)
                            at + (motion.point(own.pivot, at) - at) * splat(part_of)
                        else if (part_of == 1)
                            own.pivot + turnedBy(at - own.pivot, motion.vector, s, k)
                        else
                            own.pivot + turned(at - own.pivot, motion.vector, motion.amount * part_of);
                        const new = m.point(&own.to_local, moved);
                        good = good and m.finite(new);
                        own.out[v] = new;
                    }
                },
            }
            if (!good) c.bad.store(true, .monotonic);
        }
    };
    var context: Context = .{ .o = o.*, .pivot = pivot.*, .to_world = to_world.*, .to_local = to_local.*, .positions = positions, .chosen = chosen[0..count], .weights = weights, .out = out };
    tasks.split(tasks.Pool.shared(), count, grain, &context, Context.part);
    return !context.bad.raw;
}

/// Vértices de cada parte cuando hay muchos.
const grain = 1 << 14;

/// Centro en el mundo de algunos vértices, al menos uno.
export fn edilpir_center(to_world: *const m.Affine, positions: [*]const P, chosen: [*]const u32, count: usize, out: *P) void {
    const D = @Vector(3, f64);
    const Context = struct { positions: [*]const P, chosen: []const u32, sums: [tasks.most_parts]D = @splat(@splat(0)) };
    var c: Context = .{ .positions = positions, .chosen = chosen[0..count] };
    tasks.split(tasks.Pool.shared(), count, grain, &c, struct {
        fn part(x: *Context, i: usize, from: usize, to: usize) void {
            var sum: D = @splat(0);
            for (x.chosen[from..to]) |v| sum += @as(D, @floatCast(@as(V, x.positions[v])));
            x.sums[i] = sum;
        }
    }.part);
    var total: D = @splat(0);
    for (c.sums) |s| total += s;
    out.* = m.point(to_world, @floatCast(total / @as(D, @splat(@floatFromInt(count)))));
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

fn close(a: V, b: V) !void {
    try testing.expect(m.length(a - b) < 1e-4);
}

test "la cámara siempre es ortonormal y lo que mira queda en el centro" {
    var o: Orbit = .{ .target = undefined, .distance = undefined, .yaw = 0.7, .pitch = 0.5, .radius = undefined };
    edilpir_orbit_frame(&o, &.{ 1, 2, 3 }, &.{ 3, 4, 5 });
    for (0..50) |_| {
        edilpir_orbit_rotate(&o, 37, 11);
        const c = o.camera();
        try close(m.cross(c.right, c.up), -@as(V, c.forward));
        try testing.expect(@abs(m.length(c.up) - 1) < 1e-5 and c.up[1] >= 0);
        const p = c.project(o.target, .{ 800, 600 }).?;
        try testing.expect(@abs(p[0] - 400) < 0.01 and @abs(p[1] - 300) < 0.01);
        try testing.expect(c.project(@as(V, c.eye) - @as(V, c.forward), .{ 800, 600 }) == null);
    }
    edilpir_orbit_zoom(&o, 1e9);
    try testing.expectApproxEqRel(o.radius * 0.01, o.distance, 1e-5);
}

test "la vista ortográfica no hace más pequeño lo lejano" {
    var o: Orbit = .{ .target = .{ 1, 2, 3 }, .distance = 5, .yaw = 0.7, .pitch = 0.5, .radius = 1.8, .lens = .flat };
    const size = F2{ 800, 600 };
    const c = o.camera();
    const look: V = c.forward;
    const side = @as(V, o.target) + @as(V, c.right) * splat(1.5);
    const middle = c.project(side, size).?;
    // El centro mide lo mismo que en perspectiva.
    o.lens = .perspective;
    try testing.expectApproxEqAbs(o.camera().project(side, size).?[0], middle[0], 0.05);
    for ([_]f32{ -1.8, 1.8 }) |away| {
        const p = c.project(side + look * splat(away), size).?;
        try testing.expect(@abs(p[0] - middle[0]) < 0.5 and @abs(p[1] - middle[1]) < 0.5);
    }
    // La de los ejes se quita al girar; la elegida a propósito, no.
    o.lens = .aligned;
    edilpir_orbit_rotate(&o, 3, 0);
    try testing.expect(o.lens == .perspective);
    o.lens = .flat;
    edilpir_orbit_rotate(&o, 3, 0);
    try testing.expect(o.lens == .flat);
    // Ni a la mayor distancia deja de haber cámara.
    o.distance = 1e17;
    try testing.expect(m.finite(o.camera().eye) and o.camera().tan_half_fov > 0);
}

test "arrastrar mueve justo lo que recorre el ratón, y lo escrito manda" {
    var o: Orbit = .{ .target = .{ 0, 0, 0 }, .distance = 5, .yaw = 0, .pitch = 0, .radius = 1 };
    var d: Drag = .{
        .tool = .move,
        .axis = 3,
        .direction = .{ 0, 0, 0 },
        .pivot = .{ 0, 0, 0 },
        .camera = o.camera(),
        .size = .{ 800, 600 },
        .start = .{ 400, 300 },
        .now = .{ 460, 250 },
        .typed = 90,
        .has_typed = false,
    };
    // Libre o por un eje, el centro acaba debajo del ratón.
    const free = d.motion().?;
    const p = d.camera.project(free.vector, d.size).?;
    try testing.expect(@abs(p[0] - 460) < 0.01 and @abs(p[1] - 250) < 0.01);
    d.axis = 0;
    const along = d.motion().?;
    try testing.expectEqual(0, along.vector[1]);
    try testing.expect(@abs(d.camera.project(along.vector, d.size).?[0] - 460) < 0.01);

    d.tool = .rotate;
    d.axis = 1;
    d.has_typed = true;
    const turn = d.motion().?;
    var out: [9]f32 = undefined;
    try testing.expect(edilpir_drag_object(&turn, &.{ 0, 0, 0 }, &.{ 1, 0, 0, 0, 0, 0, 1, 1, 1 }, &out));
    try close(out[0..3].*, .{ 0, 0, -1 });
    try testing.expectApproxEqAbs(std.math.pi / 2.0, out[4], 1e-4);

    // La escala nunca se anula ni cambia los demás ejes.
    const flat: Motion = .{ .kind = .scale, .vector = .{ 1, 0, 1 } };
    try testing.expect(edilpir_drag_object(&flat, &.{ 0, 0, 0 }, &.{ 1, 2, 0, 0, 0, 0, 1, -2, 1 }, &out));
    try testing.expect(@abs(out[7]) == 0.001 and out[6] == 1 and out[1] == 0);
    const wild: Motion = .{ .kind = .move, .vector = .{ std.math.inf(f32), 0, 0 } };
    try testing.expect(!edilpir_drag_object(&wild, &.{ 0, 0, 0 }, &.{ 1, 2, 0, 0, 0, 0, 1, 1, 1 }, &out));
}
