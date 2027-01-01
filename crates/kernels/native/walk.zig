//! Caminar por una escena: un cuerpo con forma de cápsula que anda, salta, sube escalones y
//! no atraviesa nada. Los obstáculos son los propios triángulos de los objetos.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");

const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const Faces = std.ArrayListUnmanaged([3]V);

/// Lo que hay cerca: triángulos, primero los que no ceden y luego los de las telas.
const Near = struct { all: []const [3]V, hard: usize };

/// Quien camina. Coincide con `Walker` en `crates/kernels/src/walk.rs`.
const Walker = extern struct {
    /// Donde pisa.
    feet: P,
    velocity: P,
    radius: f32,
    height: f32,
    grounded: bool,
    /// Segundos desde que dejó el suelo: aún puede saltar un instante después.
    air: f32,
};

const Wish = extern struct {
    /// Hacia dónde y a qué velocidad quiere ir, en el mundo.
    way: P,
    /// Velocidad con la que salta, o cero.
    jump: f32,
    gravity: f32,
    seconds: f32,
    /// Qué parte de su cuerpo está en un líquido, y hacia dónde va ese líquido.
    wet: f32 = 0,
    flow: P = .{ 0, 0, 0 },
    /// Si nada hacia arriba.
    rise: bool = false,
};

const Obstacle = extern struct {
    positions: [*]const P,
    triangles: [*]const [3]u32,
    count: usize,
    transform: m.Affine,
    low: P,
    high: P,
    /// Las cajas de cada grupo de triángulos, si se saben.
    groups: ?[*]const [2]P = null,
    /// Una tela: sostiene a quien la pisa y se aparta si le da de lado.
    soft: bool = false,
};

/// Con qué parte del cuerpo dentro flota sin hacer nada.
const afloat = 0.8;

/// Lo que puede subir sin saltar, en partes de su altura.
const stair = 0.22;
/// Lo que hay más inclinado que esto no se pisa: se resbala.
const steep = 0.62;
const fastest = 60.0;
/// Triángulos seguidos que se miran juntos. En una malla suelen estar al lado.
const group = 32;

export fn edilpir_walk_groups(positions: [*]const P, triangles: [*]const [3]u32, count: usize, out: [*][2]P) void {
    var start: usize = 0;
    while (start < count) : (start += group) {
        var low: V = splat(std.math.inf(f32));
        var high: V = -low;
        for (triangles[start..@min(start + group, count)]) |t| for (t) |i| {
            low = @min(low, @as(V, positions[i]));
            high = @max(high, @as(V, positions[i]));
        };
        out[start / group] = .{ low, high };
    }
}

/// Los triángulos del mundo que tocan una caja.
fn gather(all: []const Obstacle, low: V, high: V, out: *Faces) Near {
    out.clearRetainingCapacity();
    collect(all, low, high, false, out);
    const hard = out.items.len;
    collect(all, low, high, true, out);
    return .{ .all = out.items, .hard = hard };
}

fn collect(all: []const Obstacle, low: V, high: V, soft: bool, out: *Faces) void {
    for (all) |*o| {
        if (o.soft != soft) continue;
        const middle = (@as(V, o.low) + @as(V, o.high)) * splat(0.5);
        const half = (@as(V, o.high) - @as(V, o.low)) * splat(0.5);
        // La caja del objeto en el mundo.
        const center = m.point(&o.transform, middle);
        const reach = @abs(@as(V, o.transform[0])) * splat(half[0]) + @abs(@as(V, o.transform[1])) * splat(half[1]) + @abs(@as(V, o.transform[2])) * splat(half[2]);
        if (!apart(center - reach, center + reach, low, high)) {
            var back: m.Affine = undefined;
            if (!m.inverse(&o.transform, &back)) continue;
            // Y la que se busca, en el objeto: así no hay que mover todos sus puntos.
            const own = m.point(&back, (low + high) * splat(0.5));
            const size = (high - low) * splat(0.5);
            const wide = @abs(@as(V, back[0])) * splat(size[0]) + @abs(@as(V, back[1])) * splat(size[1]) + @abs(@as(V, back[2])) * splat(size[2]);
            const from = own - wide;
            const to = own + wide;
            var start: usize = 0;
            while (start < o.count) : (start += group) {
                if (o.groups) |g| if (apart(g[start / group][0], g[start / group][1], from, to)) continue;
                for (o.triangles[start..@min(start + group, o.count)]) |t| {
                    const a: V = o.positions[t[0]];
                    const b: V = o.positions[t[1]];
                    const c: V = o.positions[t[2]];
                    if (apart(@min(a, @min(b, c)), @max(a, @max(b, c)), from, to)) continue;
                    memory.must(out.append(memory.a, .{ m.point(&o.transform, a), m.point(&o.transform, b), m.point(&o.transform, c) }));
                }
            }
        }
    }
}

inline fn apart(low: V, high: V, other_low: V, other_high: V) bool {
    return @reduce(.Or, low > other_high) or @reduce(.Or, high < other_low);
}

/// El punto de un triángulo más cercano a otro (Ericson, 2005).
fn nearest(p: V, t: *const [3]V) V {
    const a, const b, const c = t.*;
    const ab = b - a;
    const ac = c - a;
    const ap = p - a;
    const d1 = dot(ab, ap);
    const d2 = dot(ac, ap);
    if (d1 <= 0 and d2 <= 0) return a;
    const bp = p - b;
    const d3 = dot(ab, bp);
    const d4 = dot(ac, bp);
    if (d3 >= 0 and d4 <= d3) return b;
    const vc = d1 * d4 - d3 * d2;
    if (vc <= 0 and d1 >= 0 and d3 <= 0) return a + ab * splat(d1 / (d1 - d3));
    const cp = p - c;
    const d5 = dot(ab, cp);
    const d6 = dot(ac, cp);
    if (d6 >= 0 and d5 <= d6) return c;
    const vb = d5 * d2 - d1 * d6;
    if (vb <= 0 and d2 >= 0 and d6 <= 0) return a + ac * splat(d2 / (d2 - d6));
    const va = d3 * d6 - d5 * d4;
    if (va <= 0 and d4 - d3 >= 0 and d5 - d6 >= 0) return b + (c - b) * splat((d4 - d3) / ((d4 - d3) + (d5 - d6)));
    const whole = va + vb + vc;
    // Sin superficie no tiene interior.
    if (!(@abs(whole) > 0)) return a;
    return a + ab * splat(vb / whole) + ac * splat(vc / whole);
}

/// Los puntos más cercanos de dos segmentos.
fn between(p1: V, q1: V, p2: V, q2: V) [2]V {
    const d1 = q1 - p1;
    const d2 = q2 - p2;
    const r = p1 - p2;
    const a = dot(d1, d1);
    const e = dot(d2, d2);
    const f = dot(d2, r);
    if (!(e > 0)) return .{ p1 + d1 * splat(if (a > 0) std.math.clamp(-dot(d1, r) / a, 0, 1) else 0), p2 };
    const c = dot(d1, r);
    const b = dot(d1, d2);
    const whole = a * e - b * b;
    var s: f32 = if (whole > 1e-9 * a * e) std.math.clamp((b * f - c * e) / whole, 0, 1) else 0;
    var t = (b * s + f) / e;
    if (t < 0) {
        t = 0;
        s = if (a > 0) std.math.clamp(-c / a, 0, 1) else 0;
    } else if (t > 1) {
        t = 1;
        s = if (a > 0) std.math.clamp((b - c) / a, 0, 1) else 0;
    }
    return .{ p1 + d1 * splat(s), p2 + d2 * splat(t) };
}

/// Dónde se acercan más el eje de la cápsula y un triángulo: el punto del eje y el otro.
fn closest(low: V, high: V, t: *const [3]V) [2]V {
    var best = [2]V{ low, nearest(low, t) };
    var least = square(best[0] - best[1]);
    const Try = struct {
        fn it(found: *[2]V, size: *f32, pair: [2]V) void {
            const s = square(pair[0] - pair[1]);
            if (s < size.*) {
                size.* = s;
                found.* = pair;
            }
        }
    };
    Try.it(&best, &least, .{ high, nearest(high, t) });
    for (0..3) |i| Try.it(&best, &least, between(low, high, t[i], t[(i + 1) % 3]));
    return best;
}

inline fn square(v: V) f32 {
    return dot(v, v);
}

const Touch = struct { ground: bool = false, wall: bool = false, normal: V = .{ 0, 1, 0 } };

/// Saca la cápsula de lo que esté tocando y le quita la velocidad que va contra ello.
fn free(w: *Walker, near: Near) Touch {
    var touch: Touch = .{};
    for (0..5) |_| {
        var moved = false;
        for (near.all, 0..) |*t, i| {
            const feet: V = w.feet;
            const low = feet + V{ 0, w.radius, 0 };
            const high = feet + V{ 0, @max(w.height - w.radius, w.radius), 0 };
            const axis, const other = closest(low, high, t);
            const away = axis - other;
            const size = square(away);
            if (!(size < w.radius * w.radius)) continue;
            const distance = @sqrt(size);
            // Con el eje justo encima, se sale por la cara.
            var n = if (distance > 1e-5) away * splat(1 / distance) else m.normalize(cross(t[1] - t[0], t[2] - t[0]));
            if (square(n) == 0) continue;
            if (distance <= 1e-5 and n[1] < 0) n = -n;
            if (i >= near.hard and n[1] <= steep) continue;
            const deep = w.radius - distance;
            if (deep < 1e-5) continue;
            moved = true;
            if (n[1] > steep) {
                // En una cuesta se sube en vertical: si no, parado se iría resbalando.
                w.feet[1] += deep / n[1];
                touch.ground = true;
                touch.normal = n;
                w.velocity[1] = @max(w.velocity[1], 0);
            } else {
                // De pie contra una pared no se sube ni se baja por ella.
                const flat = V{ n[0], 0, n[2] };
                const level = m.length(flat);
                const out = if (n[1] > -0.5 and level > 0.3) flat * splat(1 / level) else n;
                w.feet = feet + out * splat(deep);
                const against = dot(@as(V, w.velocity), out);
                if (against < 0) w.velocity = @as(V, w.velocity) - out * splat(against);
                touch.wall = touch.wall or n[1] > -0.5;
            }
        }
        if (!moved) break;
    }
    return touch;
}

export fn edilpir_walk(w: *Walker, wish: *const Wish, obstacles: [*]const Obstacle, count: usize) void {
    var faces: Faces = .empty;
    defer faces.deinit(memory.a);
    const seconds = std.math.clamp(wish.seconds, 0, 0.1);
    if (!m.finite(w.feet) or !m.finite(w.velocity) or seconds == 0) return;
    // Cambia de velocidad deprisa en el suelo y despacio en el aire.
    const wet = if (wish.wet > 0) @min(wish.wet, 1) else 0;
    const dry = 1 - 0.45 * wet;
    const eager = 1 - @exp(-seconds * @as(f32, if (w.grounded) 14 * dry else 3 + 2 * wet));
    for ([2]usize{ 0, 2 }) |i| w.velocity[i] += (wish.way[i] * dry + wish.flow[i] * wet - w.velocity[i]) * eager;
    if (wish.jump > 0 and w.air < 0.12) {
        w.velocity[1] = wish.jump * dry;
        w.grounded = false;
        w.air = 1;
    } else {
        // El líquido sostiene, y frena lo que sube y lo que baja.
        w.velocity[1] -= wish.gravity * seconds * (1 - @min(wet / afloat, 1.2));
        w.velocity[1] += (wish.flow[1] * wet - w.velocity[1]) * (1 - @exp(-seconds * wet * 2.5));
        if (wish.rise and wet > 0.25 and wish.gravity > 0) {
            // Con medio cuerpo fuera, el impulso da para subirse a un borde.
            const up = @sqrt(wish.gravity * w.height * @as(f32, if (wet < 0.6) 0.8 else 0.15));
            if (wet < 0.6) {
                if (w.velocity[1] > 0) w.velocity[1] = @max(w.velocity[1], up);
            } else w.velocity[1] += (up - w.velocity[1]) * (1 - @exp(-seconds * 8));
        }
    }
    const speed = m.length(w.velocity);
    if (speed > fastest) w.velocity = @as(V, w.velocity) * splat(fastest / speed);

    const step_up = w.height * stair;
    const reach = splat(m.length(w.velocity) * seconds + step_up + w.radius);
    const near = gather(obstacles[0..count], @as(V, w.feet) - V{ w.radius, 0, w.radius } - reach, @as(V, w.feet) + V{ w.radius, w.height, w.radius } + reach, &faces);

    const was = w.grounded;
    const parts: usize = @intFromFloat(@ceil(std.math.clamp(m.length(w.velocity) * seconds / (w.radius * 0.4), 1, 64)));
    const h = seconds / @as(f32, @floatFromInt(parts));
    var ground = false;
    for (0..parts) |_| {
        const before = w.*;
        w.feet = @as(V, w.feet) + @as(V, w.velocity) * splat(h);
        var touch = free(w, near);
        // Contra algo bajo: se prueba a pasar por encima.
        if (touch.wall and (was or ground)) {
            var over = before;
            over.velocity[1] = 0;
            over.feet[1] += step_up;
            const roof = free(&over, near);
            over.feet = @as(V, over.feet) + V{ before.velocity[0], 0, before.velocity[2] } * splat(h);
            // Un poco más adelante, para que el pie llegue a apoyarse.
            const ahead = m.normalize(.{ before.velocity[0], 0, before.velocity[2] }) * splat(w.radius * 0.35);
            var probe = over;
            probe.feet = @as(V, probe.feet) + ahead;
            const wall = free(&probe, near);
            if (!roof.wall and !wall.wall) {
                const down = fall(&probe, near, step_up);
                if (down and probe.feet[1] > before.feet[1] + 1e-3) {
                    probe.velocity = .{ before.velocity[0], 0, before.velocity[2] };
                    probe.feet = .{ over.feet[0] + ahead[0] * 0.3, probe.feet[1], over.feet[2] + ahead[2] * 0.3 };
                    w.* = probe;
                    touch = .{ .ground = true };
                }
            }
        }
        ground = touch.ground;
    }
    // Cuesta abajo, o al bajar un escalón, sigue pegado al suelo.
    if (!ground and was and w.velocity[1] <= 0) {
        var low = w.*;
        if (fall(&low, near, step_up)) {
            w.* = low;
            ground = true;
        }
    }
    w.grounded = ground;
    if (ground) {
        w.air = 0;
        w.velocity[1] = @max(w.velocity[1], 0);
    } else w.air += seconds;
}

/// Lo baja hasta que pise algo. Falso, y se queda donde estaba, si no hay nada tan cerca.
fn fall(w: *Walker, near: Near, most: f32) bool {
    const start = w.*;
    const parts = 8;
    for (0..parts) |_| {
        w.feet[1] -= most / parts;
        if (free(w, near).ground) return true;
    }
    w.* = start;
    return false;
}

/// Si está tocando algo, o le falta menos de `margin`.
export fn edilpir_walk_touches(w: *const Walker, obstacles: [*]const Obstacle, count: usize, margin: f32) bool {
    var faces: Faces = .empty;
    defer faces.deinit(memory.a);
    const feet: V = w.feet;
    const far = w.radius + margin;
    _ = gather(obstacles[0..count], feet - V{ far, margin, far }, feet + V{ far, w.height + margin, far }, &faces);
    const low = feet + V{ 0, w.radius, 0 };
    const high = feet + V{ 0, @max(w.height - w.radius, w.radius), 0 };
    for (faces.items) |*t| {
        const pair = closest(low, high, t);
        if (square(pair[0] - pair[1]) < far * far) return true;
    }
    return false;
}

/// Qué parte del camino entre dos puntos está libre, para que la cámara no se meta en nada.
export fn edilpir_walk_clear(from: *const P, to: *const P, obstacles: [*]const Obstacle, count: usize) f32 {
    var faces: Faces = .empty;
    defer faces.deinit(memory.a);
    const start: V = from.*;
    const way = @as(V, to.*) - start;
    const near = gather(obstacles[0..count], @min(start, @as(V, to.*)), @max(start, @as(V, to.*)), &faces);
    var best: f32 = 1;
    // Una tela no le tapa la vista a la cámara.
    for (near.all[0..near.hard]) |*t| {
        const e1 = t[1] - t[0];
        const e2 = t[2] - t[0];
        const p = cross(way, e2);
        const whole = dot(e1, p);
        if (@abs(whole) < 1e-12) continue;
        const s = start - t[0];
        const u = dot(s, p) / whole;
        const q = cross(s, e1);
        const v = dot(way, q) / whole;
        const k = dot(e2, q) / whole;
        if (u >= 0 and v >= 0 and u + v <= 1 and k > 0 and k < best) best = k;
    }
    return best;
}

/// A qué altura está una tela alrededor de unos pies, sin contar lo que se hunde bajo ellos.
/// Nada si no la hay.
export fn edilpir_walk_level(feet: *const P, radius: f32, cloths: [*]const Obstacle, count: usize) f32 {
    var sum: f32 = 0;
    var many: f32 = 0;
    for (cloths[0..count]) |*o| for (o.triangles[0..o.count]) |t| for (t) |i| {
        const p = m.point(&o.transform, o.positions[i]) - @as(V, feet.*);
        const far = @sqrt(p[0] * p[0] + p[2] * p[2]);
        if (far < radius * 2.5 or far > radius * 5 or @abs(p[1]) > radius * 3) continue;
        sum += p[1];
        many += 1;
    };
    return if (many > 0) feet[1] + sum / many else std.math.nan(f32);
}

const testing = std.testing;

/// Una caja del mundo, con sus doce triángulos.
const Box = struct {
    corners: [8]P,

    fn init(low: P, high: P) Box {
        var b: Box = undefined;
        for (&b.corners, 0..) |*c, i| c.* = .{ if (i & 1 == 0) low[0] else high[0], if (i & 2 == 0) low[1] else high[1], if (i & 4 == 0) low[2] else high[2] };
        return b;
    }

    fn obstacle(b: *const Box) Obstacle {
        const identity: m.Affine = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
        return .{ .positions = &b.corners, .triangles = &sides, .count = sides.len, .transform = identity, .low = b.corners[0], .high = b.corners[7] };
    }

    const sides = [_][3]u32{ .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 }, .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 } };
};

fn run(w: *Walker, way: P, jump: f32, steps: usize, all: []const Obstacle) void {
    for (0..steps) |i| edilpir_walk(w, &.{ .way = way, .jump = if (i == 0) jump else 0, .gravity = 9.81, .seconds = 1.0 / 60.0 }, all.ptr, all.len);
}

test "cae, camina, choca, salta y sube escalones" {
    const floor = Box.init(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    const wall = Box.init(.{ 5, 0, -20 }, .{ 6, 4, 20 });
    const steps = [3]Box{ Box.init(.{ -20, 0, -3 }, .{ 2, 0.3, 20 }), Box.init(.{ -20, 0, -2.5 }, .{ 2, 0.6, 20 }), Box.init(.{ -20, 0, -2 }, .{ 2, 0.9, 20 }) };
    const world = [_]Obstacle{ floor.obstacle(), wall.obstacle(), steps[0].obstacle(), steps[1].obstacle(), steps[2].obstacle() };
    var w: Walker = .{ .feet = .{ 3.5, 2, -8 }, .velocity = .{ 0, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = false, .air = 1 };
    run(&w, .{ 0, 0, 0 }, 0, 90, &world);
    try testing.expect(w.grounded);
    try testing.expectApproxEqAbs(0, w.feet[1], 0.01);
    // Contra la pared se para, y no la sube.
    run(&w, .{ 5, 0, 0 }, 0, 120, &world);
    try testing.expectApproxEqAbs(4.7, w.feet[0], 0.02);
    try testing.expectApproxEqAbs(0, w.feet[1], 0.02);
    // En diagonal se desliza por ella.
    run(&w, .{ 4, 0, 2 }, 0, 60, &world);
    try testing.expect(w.feet[2] > -6.4);
    // Un salto de 5 m/s sube 1,27 m, y desde el aire no se puede saltar otra vez.
    var top: f32 = 0;
    run(&w, .{ 0, 0, 0 }, 5, 1, &world);
    for (0..80) |_| {
        run(&w, .{ 0, 0, 0 }, 5, 1, &world);
        top = @max(top, w.feet[1]);
        if (w.grounded) break;
    }
    try testing.expectApproxEqAbs(1.25, top, 0.08);
    // La escalera, andando.
    w.feet = .{ 0, 0, -8 };
    w.velocity = .{ 0, 0, 0 };
    run(&w, .{ 0, 0, 0 }, 0, 10, &world);
    run(&w, .{ 0, 0, 3 }, 0, 240, &world);
    try testing.expectApproxEqAbs(0.9, w.feet[1], 0.02);
    try testing.expect(w.feet[2] > 1);
    // Y abajo sin despegarse.
    for (0..200) |_| {
        run(&w, .{ 0, 0, -3 }, 0, 1, &world);
        try testing.expect(w.grounded);
    }
    try testing.expectApproxEqAbs(0, w.feet[1], 0.02);
}

test "una tela sostiene por encima y se aparta de lado" {
    const points = [4]P{ .{ -5, 1, -5 }, .{ 5, 1, -5 }, .{ 5, 1, 5 }, .{ -5, 1, 5 } };
    const hung = [4]P{ .{ -5, 0, 2 }, .{ 5, 0, 2 }, .{ 5, 3, 2 }, .{ -5, 3, 2 } };
    const two = [2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    const identity: m.Affine = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
    var cloths = [2]Obstacle{
        .{ .positions = &points, .triangles = &two, .count = 2, .transform = identity, .low = points[0], .high = points[2], .soft = true },
        .{ .positions = &hung, .triangles = &two, .count = 2, .transform = identity, .low = hung[0], .high = hung[2], .soft = true },
    };
    var w: Walker = .{ .feet = .{ 0, 3, 0 }, .velocity = .{ 0, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = false, .air = 1 };
    run(&w, .{ 0, 0, 0 }, 0, 90, &cloths);
    try testing.expect(w.grounded);
    try testing.expectApproxEqAbs(1, w.feet[1], 0.02);
    run(&w, .{ 0, 0, 3 }, 0, 90, &cloths);
    try testing.expect(w.feet[2] > 3.5);
    try testing.expect(edilpir_walk_clear(&.{ 0, 2, 0 }, &.{ 0, 2, 4 }, &cloths, 2) == 1);
    // Si no cediera, no pasaría.
    cloths[1].soft = false;
    w.feet = .{ 0, 1, 0 };
    run(&w, .{ 0, 0, 3 }, 0, 90, &cloths);
    try testing.expectApproxEqAbs(1.7, w.feet[2], 0.02);
}

test "flota, y nadando sale a la superficie y a un borde" {
    const floor = Box.init(.{ -20, -9, -20 }, .{ 20, -8, 20 });
    const edge = Box.init(.{ 3, -9, -20 }, .{ 20, 0.25, 20 });
    const world = [_]Obstacle{ floor.obstacle(), edge.obstacle() };
    var w: Walker = .{ .feet = .{ 0, 0, 0 }, .velocity = .{ 0, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = false, .air = 1 };
    const Sea = struct {
        fn go(b: *Walker, way: P, rise: bool, steps: usize, all: []const Obstacle) void {
            for (0..steps) |_| {
                const wet = std.math.clamp(-b.feet[1] / b.height, 0, 1);
                edilpir_walk(b, &.{ .way = way, .jump = 0, .gravity = 9.81, .seconds = 1.0 / 60.0, .wet = wet, .rise = rise }, all.ptr, all.len);
            }
        }
    };
    Sea.go(&w, .{ 0, 0, 0 }, false, 900, &world);
    try testing.expectApproxEqAbs(-1.7 * afloat, w.feet[1], 0.05);
    w.feet[1] = -7;
    Sea.go(&w, .{ 0, 0, 0 }, true, 60, &world);
    try testing.expect(w.feet[1] > -6 and w.velocity[1] > 1 and w.velocity[1] < 2);
    Sea.go(&w, .{ 3, 0, 0 }, true, 500, &world);
    try testing.expect(w.feet[0] > 4);
    try testing.expectApproxEqAbs(0.25, w.feet[1], 0.05);
}

test "ni a toda velocidad atraviesa una pared fina" {
    const floor = Box.init(.{ -50, -1, -50 }, .{ 50, 0, 50 });
    const wall = Box.init(.{ 5, 0, -20 }, .{ 5.01, 9, 20 });
    const world = [_]Obstacle{ floor.obstacle(), wall.obstacle() };
    var w: Walker = .{ .feet = .{ 0, 0, 0 }, .velocity = .{ 55, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = true, .air = 0 };
    for (0..60) |_| {
        run(&w, .{ 55, 0, 3 }, 0, 1, &world);
        try testing.expect(w.feet[0] < 5);
    }
    try testing.expect(!edilpir_walk_touches(&w, &.{Box.init(.{ 4, 3, 0 }, .{ 5, 4, 90 }).obstacle()}, 1, 0.1));
    try testing.expect(edilpir_walk_touches(&w, &.{Box.init(.{ 4, 1, -90 }, .{ 5, 4, 90 }).obstacle()}, 1, 0.1));
    const eye = P{ 0, 1, 0 };
    const beyond = P{ 10, 1, 0 };
    try testing.expectApproxEqAbs(0.5, edilpir_walk_clear(&eye, &beyond, &world, world.len), 1e-3);
}

test "quieto en una cuesta no resbala" {
    // Una cuesta de unos 27 grados, girando una caja.
    const slab = Box.init(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    var o = slab.obstacle();
    const s = @sin(0.47);
    const c = @cos(0.47);
    o.transform = .{ .{ c, s, 0 }, .{ -s, c, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
    var w: Walker = .{ .feet = .{ 0, 0.5, 0 }, .velocity = .{ 0, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = false, .air = 1 };
    run(&w, .{ 0, 0, 0 }, 0, 60, &.{o});
    const x = w.feet[0];
    run(&w, .{ 0, 0, 0 }, 0, 120, &.{o});
    try testing.expect(w.grounded);
    try testing.expectApproxEqAbs(x, w.feet[0], 0.01);
    // Y subiéndola sigue pisando.
    for (0..60) |_| {
        run(&w, .{ 3, 0, 0 }, 0, 1, &.{o});
        try testing.expect(w.grounded);
    }
    try testing.expect(w.feet[1] > 0.5);
}

test "con los triángulos en grupos choca con los mismos" {
    // Un terreno de 64 x 64 con ondas, mirado entero y por grupos.
    const side = 65;
    var points: [side * side]P = undefined;
    for (&points, 0..) |*p, i| {
        const x: f32 = @floatFromInt(i % side);
        const z: f32 = @floatFromInt(i / side);
        p.* = .{ x - 32, @sin(x * 0.7) * @cos(z * 0.4), z - 32 };
    }
    var faces: [(side - 1) * (side - 1) * 2][3]u32 = undefined;
    for (0..side - 1) |z| for (0..side - 1) |x| {
        const a: u32 = @intCast(z * side + x);
        faces[(z * (side - 1) + x) * 2 ..][0..2].* = .{ .{ a, a + side, a + 1 }, .{ a + 1, a + side, a + side + 1 } };
    };
    var groups: [faces.len / group][2]P = undefined;
    edilpir_walk_groups(&points, &faces, faces.len, &groups);
    const whole: Obstacle = .{ .positions = &points, .triangles = &faces, .count = faces.len, .transform = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } }, .low = .{ -32, -1, -32 }, .high = .{ 32, 1, 32 } };
    var quick = whole;
    quick.groups = &groups;
    var one: Walker = .{ .feet = .{ -20, 3, -20 }, .velocity = .{ 0, 0, 0 }, .radius = 0.3, .height = 1.7, .grounded = false, .air = 1 };
    var two = one;
    for (0..400) |_| {
        run(&one, .{ 5, 0, 4 }, 0, 1, &.{whole});
        run(&two, .{ 5, 0, 4 }, 0, 1, &.{quick});
        try testing.expectEqual(one.feet, two.feet);
    }
    try testing.expect(one.feet[0] > 0 and one.feet[1] > -1.5);
}
