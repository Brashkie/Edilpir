//! Pelo: reparte raíces por una malla y hace crecer de cada una un tubo de tres lados.
//!
//! Las raíces se deciden con la malla en reposo, triángulo a triángulo, y no dependen de
//! nada más: al moverse la malla, cada pelo sigue en su sitio. La forma se calcula con la
//! malla tal como se ve.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const hairs = @import("hair.zig");
const comb = @import("comb.zig");
const Hair = hairs.Hair;
const sides = hairs.sides;
const most_steps = hairs.most_steps;
const trianglesOf = hairs.trianglesOf;
const verticesOf = hairs.verticesOf;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const normalize = m.normalize;

/// Pelos que comparten mechón, más o menos.
pub const together = 40.0;

/// Número al azar que depende solo de los dos que se le dan.
pub fn scramble(a: u32, b: u32) u32 {
    var h = a *% 0x9E3779B1 ^ (b +% 0x7F4A7C15) *% 0x85EBCA77;
    h = (h ^ h >> 15) *% 0x2C1B3C6D;
    h = (h ^ h >> 12) *% 0x297A2D39;
    return h ^ h >> 15;
}

/// De 0 a 1, sin llegar.
fn unit(h: u32) f32 {
    return @as(f32, @floatFromInt(h >> 8)) * (1.0 / 16777216.0);
}

/// Serie de números al azar.
pub const Dice = struct {
    seed: u32,
    at: u32 = 0,

    pub fn next(d: *Dice) f32 {
        d.at += 1;
        return unit(scramble(d.seed, d.at));
    }
    /// De -1 a 1 en cada eje.
    pub fn vector(d: *Dice) V {
        const v: V = .{ d.next(), d.next(), d.next() };
        return v * splat(2) - splat(1);
    }
};

/// Dónde nace el pelo número `k` de un triángulo: qué parte de cada uno de sus dos lados.
/// Se reparten por dentro sin huecos ni grumos (Roberts, 2018).
pub fn within(t: u32, k: u32) [2]f32 {
    const spread: f32 = @floatFromInt(k % 65536);
    const first = scramble(t, 0xFFFF_FFFF);
    var u = unit(first) + spread * 0.7548776662;
    var v = unit(first *% 0x2545F491) + spread * 0.5698402910;
    u -= @floor(u);
    v -= @floor(v);
    return if (u + v > 1) .{ 1 - u, 1 - v } else .{ u, v };
}

fn areaOf(positions: [*]const P, t: [3]u32) f32 {
    const a: V = positions[t[0]];
    const area = 0.5 * m.length(cross(@as(V, positions[t[1]]) - a, @as(V, positions[t[2]]) - a));
    return if (std.math.isFinite(area)) area else 0;
}

/// Reparto de las raíces.
const Plan = extern struct {
    /// Pelos.
    count: usize = 0,
    /// Lado de la zona de la que sale cada mechón.
    cell: f32 = 0,
};

/// Lo que ocupa la malla del pelo, por pelo: vértices y triángulos.
export fn edilpir_hair_sizes(hair: *const Hair, out: *[2]usize) void {
    const steps = hair.clean().steps;
    out.* = .{ verticesOf(steps), trianglesOf(steps) };
}

export fn edilpir_hair_clean(hair: *Hair) void {
    hair.* = hair.clean();
}

/// Cuántos pelos salen de cada triángulo: en `starts`, que tiene un sitio más que
/// triángulos hay, el primero de cada uno. Sin `allowed` salen de todos.
export fn edilpir_hair_plan(hair: *const Hair, positions: [*]const P, triangles: [*]const [3]u32, triangle_count: usize, allowed: ?[*]const bool, starts: [*]u32, out: *Plan) void {
    out.* = .{};
    @memset(starts[0 .. triangle_count + 1], 0);
    var total: f64 = 0;
    for (triangles[0..triangle_count], 0..) |t, i| {
        if (allowed) |on| if (!on[i]) continue;
        total += areaOf(positions, t);
    }
    if (!(total > 0) or !std.math.isFinite(total)) return;
    const wanted = hair.clean().count;
    const density = @as(f64, @floatFromInt(wanted)) / total;
    var sum: u32 = 0;
    for (triangles[0..triangle_count], 0..) |t, i| {
        starts[i] = sum;
        if (allowed) |on| if (!on[i]) continue;
        // Lo que no llega a un pelo entero se echa a suertes. Mover un vértice solo cambia
        // los de sus caras.
        const own = areaOf(positions, t) * density + unit(scramble(@intCast(i), 0));
        sum = @min(sum + @as(u32, @intFromFloat(@min(own, 1e9))), wanted);
    }
    starts[triangle_count] = sum;
    out.* = .{ .count = sum, .cell = if (sum > 0) @floatCast(@sqrt(total * together / @as(f64, @floatFromInt(sum)))) else 0 };
}

/// El centro del mechón más cercano a un punto, y su número.
fn tuft(p: V, cell: f32) struct { V, u32 } {
    const q = p * splat(1.0 / cell);
    const base = @floor(q);
    var best: V = splat(0);
    var near = std.math.inf(f32);
    var who: u32 = 0;
    for (0..27) |k| {
        const step: V = .{ @floatFromInt(k % 3), @floatFromInt(k / 3 % 3), @floatFromInt(k / 9) };
        const at = base + step - splat(1);
        var seed: u32 = 0;
        inline for (0..3) |i| {
            const whole: i32 = @intFromFloat(@min(@max(at[i], -1e9), 1e9));
            seed = scramble(seed, @bitCast(whole));
        }
        var dice: Dice = .{ .seed = seed };
        const center = at + V{ dice.next(), dice.next(), dice.next() };
        const away = dot(center - q, center - q);
        if (away < near) {
            near = away;
            best = center;
            who = seed;
        }
    }
    return .{ best * splat(cell), who };
}

/// Las mismas coordenadas de un desplazamiento en el plano de un triángulo, llevadas a otro.
fn carried(d: V, from: [2]V, to: [2]V) V {
    const aa = dot(from[0], from[0]);
    const ab = dot(from[0], from[1]);
    const bb = dot(from[1], from[1]);
    const det = aa * bb - ab * ab;
    if (!(det > 1e-12 * aa * bb)) return splat(0);
    const x = dot(d, from[0]);
    const y = dot(d, from[1]);
    return to[0] * splat((x * bb - y * ab) / det) + to[1] * splat((y * aa - x * ab) / det);
}

/// Sin pasar de `most`: un triángulo muy fino puede exagerarlo.
fn short(d: V, most: f32) V {
    const reach = m.length(d);
    return if (reach > most) d * splat(most / reach) else d;
}

/// Una dirección cualquiera de lado a `d`.
pub fn aside(d: V) V {
    const a = @abs(d);
    const axis: V = if (a[0] <= a[1] and a[0] <= a[2]) .{ 1, 0, 0 } else if (a[1] <= a[2]) .{ 0, 1, 0 } else .{ 0, 0, 1 };
    return normalize(cross(d, axis));
}

/// La malla de la que sale: la que se ve, con sus normales, y la que hay en reposo, con los
/// mismos triángulos en el mismo orden.
const Ground = extern struct {
    positions: [*]const P,
    normals: [*]const P,
    triangles: [*]const [3]u32,
    rest_positions: [*]const P,
    rest_triangles: [*]const [3]u32,
    count: usize,
    /// Los de `edilpir_hair_plan`.
    starts: [*]const u32,
    /// Los que se hacen: uno de cada `stride` del plan.
    strands: usize,
    stride: usize,
    cell: f32,
    /// Hacia dónde cae, y mide 1; nada si no pesa.
    down: P,
    /// Lo peinado a mano.
    guides: [*]const hairs.Guide,
    guide_count: usize,
    /// Dónde está el objeto en el mundo ahora, y antes dónde estaba cada `apart` segundos.
    /// Vacío si no se ha movido.
    trail: [*]const m.Affine,
    trail_count: usize,
    apart: f32,
    /// Aire del mundo, en metros por segundo, y el momento.
    wind: P,
    time: f32,
};

/// Lo que mueve al pelo sin que cambie de forma el cuerpo.
const Sway = struct {
    /// De una raíz, cuánto se aparta la punta, los dos en el espacio del objeto.
    lag: ?m.Affine = null,
    /// Hacia dónde lo lleva el aire, y cómo cambian las ráfagas de un sitio a otro.
    wind: ?V = null,
    ripple: V = m.zero,
    time: f32 = 0,

    /// La punta es un peso en un muelle que tira de ella hacia donde le toca. Si la raíz se
    /// mueve, su sitio es una media de los anteriores, y la media de unas transformaciones
    /// es otra: con una matriz basta para todos los pelos. No hay que simular lo anterior
    /// ni guardarlo.
    fn of(h: *const Hair, g: *const Ground) Sway {
        var s: Sway = .{ .time = g.time };
        if (h.sway == 0 or g.trail_count == 0) return s;
        const trail = g.trail[0..g.trail_count];
        const now = &trail[0];
        var back: m.Affine = undefined;
        if (!m.inverse(now, &back)) return s;
        const scale = std.math.cbrt(m.length(now[0]) * m.length(now[1]) * m.length(now[2]));
        const air = m.length(g.wind);
        if (air > 0) {
            const local = m.vector(&back, g.wind);
            // El doble de viento lo dobla menos del doble: ya no puede tumbarse más.
            s.wind = m.normalize(local) * splat(h.sway * 2 * air / (air + 6));
            s.ripple = local * splat(1.5 / @max(dot(local, local), 1e-20) * air);
            s.time *= 1 + air * 0.4;
        }
        if (trail.len < 2) return s;
        // Uno largo va más despacio, como un péndulo.
        const often = @sqrt(9.8 / @max(h.length * scale, 1e-3)) * (1.7 - h.sway);
        const damp = 0.25 * often;
        const ring = often * @sqrt(1.0 - 0.25 * 0.25);
        var sum: [4]V = @splat(m.zero);
        var total: f32 = 0;
        for (trail, 0..) |*place, i| {
            const t = (@as(f32, @floatFromInt(i)) + 0.5) * g.apart;
            // Lo que queda hoy de un golpe dado hace `t`. Lo frena el aire, no la raíz: por
            // eso también se queda atrás cuando va siempre a la misma velocidad.
            const w = @exp(-damp * t) * @sin(ring * t);
            for (&sum, place) |*c, p| c.* += @as(V, p) * splat(w);
            total += w;
        }
        if (!(total > 0)) return s;
        var lag: m.Affine = undefined;
        for (&lag, sum, now) |*l, c, p| l.* = m.vector(&back, c * splat(1 / total) - @as(V, p)) * splat(h.sway);
        for (lag) |c| if (!m.finite(c)) return s;
        s.lag = lag;
        return s;
    }

    /// Hacia dónde se dobla el que sale de `root` y mide `long`.
    fn bend(s: *const Sway, root: V, long: f32, own: f32) V {
        var out = m.zero;
        if (s.lag) |*lag| out += short(m.point(lag, root) * splat((0.7 + 0.6 * own) / @max(long, 1e-9)), 1.5);
        if (s.wind) |wind| {
            const phase = s.time - dot(root, s.ripple);
            out += wind * splat(0.65 + 0.25 * @sin(phase) + 0.1 * @sin(phase * 2.7 + own * 6));
        }
        return out;
    }
};

const Job = struct {
    hair: Hair,
    ground: *const Ground,
    combed: comb.Field,
    sway: Sway,
    positions: [*]P,
    triangles: [*][3]u32,
    uvs: [*][3][2]f32,

    fn part(j: *const Job, _: usize, from: usize, to: usize) void {
        const g = j.ground;
        const starts = g.starts[0 .. g.count + 1];
        // El último triángulo que empieza en `from` o antes.
        var t = std.sort.upperBound(u32, starts, @as(u32, @intCast(from * g.stride)), struct {
            fn order(x: u32, item: u32) std.math.Order {
                return std.math.order(x, item);
            }
        }.order) - 1;
        for (from..to) |i| {
            const which = i * g.stride;
            while (starts[t + 1] <= which) t += 1;
            j.strand(i, @intCast(t), @intCast(which - starts[t]));
        }
    }

    fn strand(j: *const Job, i: usize, t: u32, k: u32) void {
        const g = j.ground;
        const h = &j.hair;
        var dice: Dice = .{ .seed = scramble(t +% 0x5BD1E995, k) };
        const u, const v = within(t, k);

        const face = g.triangles[t];
        const a: V = g.positions[face[0]];
        const edges = [2]V{ @as(V, g.positions[face[1]]) - a, @as(V, g.positions[face[2]]) - a };
        const flat = normalize(cross(edges[0], edges[1]));
        const mean = @as(V, g.normals[face[0]]) * splat(1 - u - v) + @as(V, g.normals[face[1]]) * splat(u) + @as(V, g.normals[face[2]]) * splat(v);
        var n = normalize(mean);
        if (dot(n, flat) < 0.1) n = flat;
        const root = a + edges[0] * splat(u) + edges[1] * splat(v);

        // Los mechones y lo peinado se deciden en reposo y siguen a la superficie.
        var pull = splat(0);
        var group: u32 = 0;
        var lean = splat(0);
        var kept: f32 = 1;
        const tufted = g.cell > 0 and (h.clump > 0 or h.curl > 0);
        const guided = j.combed.guides.len > 0;
        if (tufted or guided) {
            const rest = g.rest_triangles[t];
            const b: V = g.rest_positions[rest[0]];
            const still = [2]V{ @as(V, g.rest_positions[rest[1]]) - b, @as(V, g.rest_positions[rest[2]]) - b };
            const from = b + still[0] * splat(u) + still[1] * splat(v);
            if (tufted) {
                const center, group = tuft(from, g.cell);
                pull = short(carried(center - from, still, edges) * splat(h.clump * 0.9), g.cell * 2);
            }
            if (guided) {
                const now = j.combed.at(from, normalize(cross(still[0], still[1])));
                lean = short(carried(now.lean, still, edges), m.length(now.lean) * 1.5);
                kept = now.length;
            }
        }

        const steps = h.steps;
        const long = h.length * kept * (1 - 0.6 * h.mess * dice.next());
        // Lo que se corta del todo tampoco deja el grueso de su raíz.
        const thick = h.width * @min(kept * 10, 1);
        const wild = dice.vector();
        const later = dice.vector() * splat(0.8 * h.mess);
        const start = normalize(n + lean + wild * splat(0.8 * h.mess));
        const side = aside(start);
        const other = cross(start, side);
        // Los de un mechón se rizan a la vez.
        const phase = (unit(group) + (1 - h.clump) * dice.next()) * std.math.tau;
        // Uno que está de pie justo bajo su peso tiene que caer hacia algún lado.
        const weight = if (dot(@as(V, g.down), @as(V, g.down)) > 0) h.fall else 0;
        const tilt = (side * splat(@cos(phase)) + other * splat(@sin(phase))) * splat(0.9 * weight);
        const down = @as(V, g.down) * splat(3.5 * weight);
        const step = long / @as(f32, @floatFromInt(steps));
        // El doble, porque en la raíz no se nota y en la punta sí.
        const swing = j.sway.bend(root, long, unit(scramble(dice.seed, 0xBEEF))) * splat(2);

        const points = j.positions[i * verticesOf(steps) ..][0..verticesOf(steps)];
        var line: [most_steps + 1]V = undefined;
        // La raíz, un poco hundida para que no se le vea el corte.
        line[0] = root - n * splat(@min(thick, step) * 0.5);
        var at = root;
        for (1..steps + 1) |s| {
            const x = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
            var d = start + (down + tilt + later + swing) * splat(x);
            // Cae pegado al cuerpo, pero no se mete en él.
            const out = dot(d, n);
            if (out < 0.04) d += n * splat(0.04 - out);
            at += normalize(d) * splat(step);
            const angle = phase + x * h.turns * std.math.tau;
            const ring = h.curl * long * 0.15 * @min(x * 4, 1);
            line[s] = at + pull * splat(x * @sqrt(x)) + (side * splat(@cos(angle)) + other * splat(@sin(angle))) * splat(ring);
        }

        var across = side;
        for (0..steps) |s| {
            const x = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
            const along = normalize(line[s + 1] - line[if (s == 0) 0 else s - 1]);
            const turned = across - along * splat(dot(across, along));
            across = if (dot(turned, turned) > 1e-6) normalize(turned) else aside(along);
            const third = cross(along, across);
            const r = thick * 0.5 * (1 - 0.6 * x);
            const half = 0.8660254;
            points[s * sides ..][0..sides].* = .{
                line[s] + across * splat(r),
                line[s] + (across * splat(-0.5) + third * splat(half)) * splat(r),
                line[s] + (across * splat(-0.5) - third * splat(half)) * splat(r),
            };
        }
        points[steps * sides] = line[steps];

        const base: u32 = @intCast(i * verticesOf(steps));
        const faces = j.triangles[i * trianglesOf(steps) ..][0..trianglesOf(steps)];
        const uvs = j.uvs[i * trianglesOf(steps) ..][0..trianglesOf(steps)];
        const id = dice.next();
        var f: usize = 0;
        for (0..steps) |s| {
            const low = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
            const high = @as(f32, @floatFromInt(s + 1)) / @as(f32, @floatFromInt(steps));
            const ring: u32 = base + @as(u32, @intCast(s)) * sides;
            for (0..sides) |c| {
                const p = ring + @as(u32, @intCast(c));
                const q = ring + @as(u32, @intCast((c + 1) % sides));
                if (s + 1 == steps) {
                    faces[f] = .{ p, q, ring + sides };
                    uvs[f] = .{ .{ id, low }, .{ id, low }, .{ id, 1 } };
                    f += 1;
                } else {
                    faces[f] = .{ p, q, q + sides };
                    uvs[f] = .{ .{ id, low }, .{ id, low }, .{ id, high } };
                    faces[f + 1] = .{ p, q + sides, p + sides };
                    uvs[f + 1] = .{ .{ id, low }, .{ id, high }, .{ id, high } };
                    f += 2;
                }
            }
        }
    }
};

/// Hace crecer el pelo. Los sitios de salida miden lo que dice `edilpir_hair_sizes` por
/// cada pelo de la malla. La U de cada pelo es un número al azar, y su V va de 0 en la raíz
/// a 1 en la punta.
export fn edilpir_hair_grow(hair: *const Hair, ground: *const Ground, positions: [*]P, triangles: [*][3]u32, uvs: [*][3][2]f32) void {
    if (ground.strands == 0) return;
    const combed = comb.Field.open(ground.guides[0..ground.guide_count]);
    defer combed.close();
    const h = hair.clean();
    const job: Job = .{ .hair = h, .ground = ground, .combed = combed, .sway = Sway.of(&h, ground), .positions = positions, .triangles = triangles, .uvs = uvs };
    tasks.split(tasks.Pool.shared(), ground.strands, 256, &job, Job.part);
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

const Patch = struct {
    const square = [4]P{ .{ -1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 } };
    const up = [4]P{ .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 } };
    const faces = [2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };

    points: []P,
    triangles: [][3]u32,
    uvs: [][3][2]f32,
    strands: usize,
    vertices: usize,

    fn grow(hair: *const Hair, down: P, seen: *const [4]P) !Patch {
        return combed(hair, down, seen, &.{});
    }

    fn combed(hair: *const Hair, down: P, seen: *const [4]P, guides: []const hairs.Guide) !Patch {
        return moved(hair, down, seen, guides, &.{}, .{ 0, 0, 0 });
    }

    fn moved(hair: *const Hair, down: P, seen: *const [4]P, guides: []const hairs.Guide, trail: []const m.Affine, wind: P) !Patch {
        var starts: [3]u32 = undefined;
        var plan: Plan = undefined;
        edilpir_hair_plan(hair, &square, &faces, 2, null, &starts, &plan);
        var sizes: [2]usize = undefined;
        edilpir_hair_sizes(hair, &sizes);
        const patch: Patch = .{
            .points = try testing.allocator.alloc(P, plan.count * sizes[0]),
            .triangles = try testing.allocator.alloc([3]u32, plan.count * sizes[1]),
            .uvs = try testing.allocator.alloc([3][2]f32, plan.count * sizes[1]),
            .strands = plan.count,
            .vertices = sizes[0],
        };
        edilpir_hair_grow(hair, &.{
            .positions = seen,
            .normals = &up,
            .triangles = &faces,
            .rest_positions = &square,
            .rest_triangles = &faces,
            .count = 2,
            .starts = &starts,
            .strands = plan.count,
            .stride = 1,
            .cell = plan.cell,
            .down = down,
            .guides = guides.ptr,
            .guide_count = guides.len,
            .trail = trail.ptr,
            .trail_count = trail.len,
            .apart = 1.0 / 60.0,
            .wind = wind,
            .time = 2,
        }, patch.points.ptr, patch.triangles.ptr, patch.uvs.ptr);
        return patch;
    }

    fn free(p: Patch) void {
        testing.allocator.free(p.points);
        testing.allocator.free(p.triangles);
        testing.allocator.free(p.uvs);
    }

    fn tip(p: Patch, i: usize) V {
        return p.points[(i + 1) * p.vertices - 1];
    }
};

test "los pelos se reparten por igual y son tubos cerrados hacia fuera" {
    const hair: Hair = .{ .count = 1000, .mess = 0, .fall = 0, .clump = 0, .length = 0.5 };
    const p = try Patch.grow(&hair, .{ 0, -1, 0 }, &Patch.square);
    defer p.free();
    try testing.expect(p.strands >= 998 and p.strands <= 1000);
    var quarters: [4]usize = @splat(0);
    for (0..p.strands) |i| {
        const at = p.tip(i);
        try testing.expectApproxEqAbs(0.5, at[1], 1e-5);
        quarters[@as(usize, @intFromBool(at[0] > 0)) * 2 + @intFromBool(at[2] > 0)] += 1;
    }
    for (quarters) |q| try testing.expect(q > 220 and q < 280);
    // Sin la tapa de la raíz, que queda hundida, el volumen sale positivo.
    var six: f32 = 0;
    for (p.triangles[0..trianglesOf(hair.steps)]) |t| {
        const o: V = p.points[0];
        six += dot(@as(V, p.points[t[0]]) - o, cross(@as(V, p.points[t[1]]) - o, @as(V, p.points[t[2]]) - o));
    }
    try testing.expect(six > 0);
}

test "el peso los tumba sin meterlos en el cuerpo, y siguen a la superficie" {
    var hair: Hair = .{ .count = 500, .mess = 0, .fall = 1, .clump = 0, .length = 0.5 };
    const low = try Patch.grow(&hair, .{ 0, -1, 0 }, &Patch.square);
    defer low.free();
    for (0..low.strands) |i| try testing.expect(low.tip(i)[1] > 0 and low.tip(i)[1] < 0.3);
    // La superficie se estira y se levanta: cada pelo va con su sitio.
    hair.fall = 0;
    const still = try Patch.grow(&hair, .{ 0, -1, 0 }, &Patch.square);
    defer still.free();
    var seen = Patch.square;
    for (&seen) |*q| q.* = .{ q[0] * 2, 3, q[2] };
    const moved = try Patch.grow(&hair, .{ 0, -1, 0 }, &seen);
    defer moved.free();
    for (0..still.strands) |i| {
        const a = still.tip(i);
        const b = moved.tip(i);
        try testing.expect(m.length(V{ a[0] * 2, a[1] + 3, a[2] } - b) < 1e-4);
    }
}

test "sigue lo peinado, también si la superficie gira" {
    const hair: Hair = .{ .count = 500, .mess = 0, .fall = 0, .clump = 0, .length = 0.5 };
    var guides: [2]hairs.Guide = undefined;
    // A un lado, tumbado hacia Z; al otro, a la mitad.
    for (&guides, [_]f32{ -1, 1 }) |*g, x| g.* = .{ .at = .{ x, 0, 0 }, .normal = .{ 0, 1, 0 }, .reach = 1.5 };
    guides[0].lean = .{ 0, 0, 3 };
    guides[1].length = 0.5;
    var seen = Patch.square;
    // Un cuarto de vuelta alrededor de Y: lo que iba hacia Z va hacia X.
    for (&seen, Patch.square) |*q, p| q.* = .{ p[2], 0, -p[0] };
    for ([_]*const [4]P{ &Patch.square, &seen }, 0..) |where, turned| {
        const plain = try Patch.grow(&hair, .{ 0, 0, 0 }, where);
        defer plain.free();
        const p = try Patch.combed(&hair, .{ 0, 0, 0 }, where, &guides);
        defer p.free();
        var leaned: usize = 0;
        var cut: usize = 0;
        for (0..p.strands) |i| {
            const root = plain.tip(i) - V{ 0, 0.5, 0 };
            const d = p.tip(i) - root;
            const side = if (turned == 0) root[0] else -root[2];
            const along = if (turned == 0) d[2] else d[0];
            if (side < -0.6) {
                try testing.expect(along > 0.4 and d[1] < 0.2);
                leaned += 1;
            } else if (side > 0.6) {
                try testing.expect(@abs(along) < 1e-3 and @abs(d[1] - 0.25) < 1e-3);
                cut += 1;
            }
        }
        try testing.expect(leaned > 50 and cut > 50);
    }
}

test "la punta se queda atrás, luego llega, y el aire la lleva" {
    const hair: Hair = .{ .count = 300, .mess = 0, .fall = 0, .clump = 0, .length = 0.4, .sway = 0.6 };
    const down: P = .{ 0, 0, 0 };
    const still = try Patch.grow(&hair, down, &Patch.square);
    defer still.free();
    const Mean = struct {
        fn of(a: Patch, b: Patch) V {
            var sum = m.zero;
            for (0..a.strands) |i| sum += a.tip(i) - b.tip(i);
            return sum * splat(1 / @as(f32, @floatFromInt(a.strands)));
        }
    };
    // Iba a dos metros por segundo hacia +X hasta hace `since` pasos.
    const go = struct {
        fn go(since: usize) [240]m.Affine {
            var trail: [240]m.Affine = undefined;
            for (&trail, 0..) |*p, i| p.* = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ -@as(f32, @floatFromInt(i -| since)) / 30.0, 3, 0 } };
            return trail;
        }
    }.go;
    var farthest: f32 = 0;
    for ([_]usize{ 0, 20, 239 }, 0..) |since, k| {
        const p = try Patch.moved(&hair, down, &Patch.square, &.{}, &go(since), down);
        defer p.free();
        const d = Mean.of(p, still);
        switch (k) {
            0 => try testing.expect(d[0] < -0.02 and @abs(d[2]) < 0.01),
            // Al parar, sigue hacia delante.
            1 => farthest = d[0],
            else => try testing.expect(m.length(d) < 1e-3),
        }
    }
    try testing.expect(farthest > 0.01);
    // Un giro echa cada punta hacia su lado.
    var turn: [240]m.Affine = undefined;
    for (&turn, 0..) |*p, i| m.rotation(&.{ 0, -@as(f32, @floatFromInt(i)) / 20.0, 0 }, p);
    const spun = try Patch.moved(&hair, down, &Patch.square, &.{}, &turn, down);
    defer spun.free();
    var apart: f32 = 0;
    for (0..spun.strands) |i| apart += dot(spun.tip(i) - still.tip(i), m.cross(.{ 0, 1, 0 }, still.tip(i)));
    try testing.expect(@abs(apart) > 1);
    const blown = try Patch.moved(&hair, down, &Patch.square, &.{}, go(239)[0..1], .{ 0, 0, 5 });
    defer blown.free();
    try testing.expect(Mean.of(blown, still)[2] > 0.1);
    // Ningún pelo se estira.
    for (0..blown.strands) |i| {
        const root = (@as(V, blown.points[i * blown.vertices]) + @as(V, blown.points[i * blown.vertices + 1]) + @as(V, blown.points[i * blown.vertices + 2])) * splat(1.0 / 3.0);
        try testing.expect(m.length(blown.tip(i) - root) < 0.41);
    }
}

test "los mechones juntan las puntas" {
    const apart: Hair = .{ .count = 2000, .mess = 0, .fall = 0, .clump = 0 };
    var joined = apart;
    joined.clump = 1;
    var nearest: [2]f32 = undefined;
    for ([_]*const Hair{ &apart, &joined }, &nearest) |hair, *sum| {
        const p = try Patch.grow(hair, .{ 0, -1, 0 }, &Patch.square);
        defer p.free();
        sum.* = 0;
        for (0..200) |i| {
            var best = std.math.inf(f32);
            for (0..p.strands) |k| if (k != i) {
                best = @min(best, m.length(p.tip(i) - p.tip(k)));
            };
            sum.* += best;
        }
    }
    try testing.expect(nearest[1] < nearest[0] * 0.6);
}

test "cualquier valor da algo finito" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    const odd = [_]f32{ 0, -1, 1, 1e30, -1e30, std.math.nan(f32), std.math.inf(f32), 1e-30, 0.5 };
    for (0..400) |_| {
        var hair: Hair = .{ .count = r.uintLessThan(u32, 300), .steps = r.uintLessThan(u32, 40) };
        inline for (.{ "length", "width", "mess", "fall", "curl", "turns", "clump", "vary" }) |f| {
            @field(hair, f) = odd[r.uintLessThan(usize, odd.len)];
        }
        var seen = Patch.square;
        if (r.boolean()) seen[r.uintLessThan(usize, 4)] = seen[0];
        const p = try Patch.grow(&hair, if (r.boolean()) .{ 0, 0, 0 } else .{ 0, 1, 0 }, &seen);
        defer p.free();
        for (p.points) |q| try testing.expect(m.finite(q));
        for (p.triangles) |t| for (t) |v| try testing.expect(v < p.points.len);
    }
}
