//! Partículas: nacen repartidas por una malla y en el tiempo, y cada una hace su camino
//! desde que nace sin saber de las demás. Por eso se puede ver cualquier fotograma sin
//! haber pasado por los anteriores.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const strands = @import("strands.zig");
const drift = @import("drift.zig");
const distance = @import("distance.zig");
const swarms = @import("swarm.zig");
const Swarm = swarms.Swarm;
const Dice = strands.Dice;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;

/// Lo que dura un paso, en segundos.
const step = 1.0 / 60.0;

export fn edilpir_swarm_clean(s: *Swarm) void {
    s.* = s.clean();
}

/// Lo que es de cada una desde que nace.
const Fate = struct {
    dice: Dice,
    /// En fotogramas.
    birth: f32,
    /// En segundos: lo que vive y lo que lleva.
    life: f32,
    age: f32 = 0,
    size: f32 = 0,

    fn of(s: *const Swarm, i: u32) Fate {
        var dice: Dice = .{ .seed = strands.scramble(i, 0xA511_E9B3) };
        const turn = (@as(f32, @floatFromInt(i)) + dice.next()) / @as(f32, @floatFromInt(s.count));
        const birth = s.from + (s.to - s.from) * turn;
        const life = s.life * (1 - 0.7 * s.vary * dice.next());
        return .{ .dice = dice, .birth = birth, .life = life };
    }
};

/// Las que viven en un fotograma, una de cada `stride`. En `out` caben todas.
export fn edilpir_swarm_alive(swarm: *const Swarm, now: f32, fps: f32, stride: u32, out: [*]u32) usize {
    const s = swarm.clean();
    var n: usize = 0;
    var i: u32 = 0;
    while (i < s.count) : (i += stride) {
        const fate = Fate.of(&s, i);
        const age = (now - fate.birth) / fps;
        if (!(age >= 0 and age < fate.life)) continue;
        out[n] = i;
        n += 1;
    }
    return n;
}

/// Algo con lo que chocan.
const Wall = extern struct {
    grid: distance.Grid,
    values: [*]const f32,
    /// Dónde está en cada fotograma, como en `Source`.
    places: [*]const m.Affine,
    place_count: usize,

    /// Lo más que se mueve de un fotograma al siguiente cualquiera de sus puntos.
    fn fastest(w: *const Wall) f32 {
        const low: V = w.grid.low;
        const high = low + @as(V, @floatFromInt(@as(@Vector(3, u32), w.grid.size))) * splat(w.grid.cell);
        var most: f32 = 0;
        for (1..w.place_count) |i| for (0..8) |k| {
            const p = @select(f32, @Vector(3, bool){ k & 1 != 0, k & 2 != 0, k & 4 != 0 }, high, low);
            most = @max(most, m.length(m.point(&w.places[i], p) - m.point(&w.places[i - 1], p)));
        };
        return most;
    }
};

/// Dónde está en un fotograma lo que se mueve, si `places` empieza en `first`.
fn placeAt(places: []const m.Affine, first: f32, at: f32) m.Affine {
    const last: f32 = @floatFromInt(places.len - 1);
    const x = @min(@max(at - first, 0), last);
    const i: usize = @intFromFloat(x);
    const a = &places[i];
    const b = &places[@min(i + 1, places.len - 1)];
    var out: m.Affine = undefined;
    for (&out, a, b) |*o, p, q| o.* = @as(V, p) + (@as(V, q) - @as(V, p)) * splat(x - @floor(x));
    return out;
}

/// De dónde salen y qué las mueve.
const Source = extern struct {
    positions: [*]const P,
    triangles: [*]const [3]u32,
    count: usize,
    /// Los de `edilpir_hair_plan`: de qué triángulo sale cada una.
    starts: [*]const u32,
    /// Dónde estaba el objeto en cada fotograma desde `first`. Uno solo si no se mueve.
    places: [*]const m.Affine,
    place_count: usize,
    first: f32,
    now: f32,
    fps: f32,
    gravity: P,
    wind: P,
    /// Lo que se ve de cada una, de tamaño 1 y centrado, y si tiene sus propias UV.
    shape: [*]const P,
    faces: [*]const [3]u32,
    uvs: ?[*]const [3][2]f32,
    vertex_count: usize,
    face_count: usize,
    walls: [*]const Wall,
    wall_count: usize,
};

/// Unas cuantas que avanzan juntas.
const Flock = struct {
    d: drift.Drift,
    fates: [drift.lanes]Fate,
    /// Lo que puede recorrer cada una sin tocar cada obstáculo. Los que no caben comparten
    /// el último sitio.
    clear: [slots][drift.lanes]f32 = @splat(@splat(0)),
    /// Cada obstáculo quieto, y lo más que se mueve en un paso cada uno de los demás.
    still: [slots]?Spot = undefined,
    rush: [slots]f32 = @splat(0),
    /// De qué lado está de cada obstáculo, un bit por uno.
    behind: [drift.lanes]u64 = @splat(0),

    const slots = 16;

    fn get(list: *const [3][drift.lanes]f32, i: usize) V {
        return .{ list[0][i], list[1][i], list[2][i] };
    }
    fn put(list: *[3][drift.lanes]f32, i: usize, v: V) void {
        for (list, 0..) |*l, k| l[i] = v[k];
    }

    /// Lleva las `n` primeras hasta el momento que se mira.
    fn fly(f: *Flock, g: *const Source, n: usize) void {
        const walls = g.walls[0..g.wall_count];
        // Si nada cambia con el tiempo, la que se queda quieta ya no se vuelve a mover.
        var calm = f.d.swirl == 0;
        for (walls, 0..) |*w, k| {
            const slot = @min(k, slots - 1);
            const rush = w.fastest() * step * g.fps;
            f.rush[slot] = @max(f.rush[slot], rush);
            if (rush > 0) calm = false;
            if (k < slots) f.still[k] = if (rush > 0) null else Spot.of(w, g, 0);
        }
        if (walls.len > 0) for (0..n) |i| f.settle(g, walls, i);
        const longest = @reduce(.Max, @as(@Vector(drift.lanes, f32), f.d.left));
        var left = @as(usize, @intFromFloat(@ceil(longest / step))) + 1;
        if (walls.len == 0) {
            while (left > 0) : (left -= 1) drift.advance(&f.d);
            return;
        }
        while (left > 0) : (left -= 1) {
            const from = f.d.at;
            const time = f.d.time;
            drift.advance(&f.d);
            const L = @Vector(drift.lanes, f32);
            var far: L = @splat(0);
            for (&f.d.at, &from) |*p, *q| {
                const way = @as(L, p.*) - @as(L, q.*);
                far += way * way;
            }
            far = @sqrt(far);
            var least: L = @splat(std.math.inf(f32));
            for (f.clear[0..@min(walls.len, slots)], f.rush[0..@min(walls.len, slots)]) |*c, rush| {
                c.* = @as(L, c.*) - far - @as(L, @splat(rush));
                least = @min(least, @as(L, c.*));
            }
            if (@reduce(.Min, least) > 0) continue;
            for (0..n) |i| {
                if (least[i] <= 0 and f.d.time[i] > time[i]) f.bump(g, walls, i, get(&from, i), time[i], calm);
            }
            if (calm and @reduce(.Max, @as(L, f.d.left)) <= 0) break;
        }
    }

    /// Al nacer: de qué lado está de cada uno.
    fn settle(f: *Flock, g: *const Source, walls: []const Wall, i: usize) void {
        const at = get(&f.d.at, i);
        for (walls, 0..) |*w, k| {
            const spot = Spot.of(w, g, f.d.time[i]) orelse continue;
            if (spot.look(w, at).away < 0 and k < 64) f.behind[i] |= @as(u64, 1) << @intCast(k);
        }
    }

    /// Mira si en el último paso ha dado con algo, y entonces la para allí.
    fn bump(f: *Flock, g: *const Source, walls: []const Wall, i: usize, start: V, began: f32, calm: bool) void {
        const half = f.d.half[i];
        var at = get(&f.d.at, i);
        var speed = get(&f.d.speed, i);
        const h = f.d.time[i] - began;
        var touched = false;
        for (walls, 0..) |*w, k| {
            const slot = @min(k, slots - 1);
            const free = &f.clear[slot][i];
            // El sitio compartido vale lo del que menos deje.
            if (k < slots) {
                if (free.* > 0) continue;
                free.* = std.math.inf(f32);
            }
            const moves = f.rush[slot] > 0;
            const now = (if (moves or k >= slots) Spot.of(w, g, f.d.time[i]) else f.still[k]) orelse continue;
            const old = if (moves) Spot.of(w, g, began) orelse continue else now;
            // Visto desde el objeto, el que se mueve es siempre la partícula.
            const a = m.point(&old.inverse, start);
            const way = m.point(&now.inverse, at) - a;
            var side: f32 = 1;
            const bit = if (k < 64) @as(u64, 1) << @intCast(k) else 0;
            const first = now.read(w, a);
            // Apoyada en él, el lado se sabe por el anterior.
            if (@abs(first.away) > half * 0.5 and first.away < std.math.inf(f32)) {
                f.behind[i] = if (first.away < 0) f.behind[i] | bit else f.behind[i] & ~bit;
                if (first.away < 0) side = -1;
            } else if (f.behind[i] & bit != 0) side = -1;

            // Se avanza cada vez lo que seguro que está libre: por fino que sea el objeto y
            // rápida que vaya, no lo atraviesa.
            const long = m.length(m.vector(&now.place, way));
            var t: f32 = 0;
            var s = first;
            for (0..24) |_| {
                if (s.away * side < half * 0.98 and s.away * s.away < std.math.inf(f32)) {
                    // Metida, solo se saca si no está saliendo ya.
                    const p = a + way * splat(t);
                    const n = s.normal * splat(side);
                    const place = m.point(&now.place, p);
                    at = place + n * splat(half - s.away * side);
                    const carried = if (moves and h > 0) (place - m.point(&old.place, p)) * splat(1 / h) else m.zero;
                    const own = speed - carried;
                    const into = dot(own, n);
                    if (into < 0) {
                        const up = -into * f.d.bounce;
                        speed = carried + (own - n * splat(into)) * splat(drift.slow) + n * splat(if (up > drift.stop) up else 0);
                    }
                    s.least = 0;
                    touched = true;
                    break;
                }
                if (t >= 1) break;
                // Cerca, lo que dice la reja es más fino que lo que asegura.
                const near = if (std.math.isFinite(s.away)) (s.away * side - half) * 0.7 else 0;
                t = @min(t + @max(s.least - half, near, half * 0.5) / @max(long, 1e-9), 1);
                s = now.read(w, a + way * splat(t));
            } else if (t < 1) {
                // No se ha llegado a saber si toca: se queda donde seguro que no.
                at = m.point(&now.place, a + way * splat(t));
                s.least = 0;
            }
            free.* = @min(free.*, (s.least - half) * 0.9);
        }
        if (calm and touched and m.length(at - start) < half * 1e-3 and m.length(speed) < 1e-3) f.d.left[i] = 0;
        put(&f.d.at, i, at);
        put(&f.d.speed, i, speed);
    }
};

/// Un obstáculo en un momento.
const Spot = struct {
    place: m.Affine,
    inverse: m.Affine,
    /// Lo que mide como poco en el mundo un metro suyo.
    scale: f32,

    /// Nada si está aplastado.
    fn of(w: *const Wall, g: *const Source, time: f32) ?Spot {
        if (w.grid.size[0] == 0) return null;
        var s: Spot = undefined;
        s.place = placeAt(w.places[0..w.place_count], g.first, time * g.fps);
        if (!m.inverse(&s.place, &s.inverse)) return null;
        s.scale = @min(m.length(s.place[0]), m.length(s.place[1]), m.length(s.place[2]));
        return s;
    }

    const Seen = struct { away: f32, least: f32, normal: V };

    fn look(s: *const Spot, w: *const Wall, p: V) Seen {
        return s.read(w, m.point(&s.inverse, p));
    }

    /// Desde un punto en el espacio del objeto, lo que mide en el mundo.
    fn read(s: *const Spot, w: *const Wall, p: V) Seen {
        const d = distance.sample(&w.grid, w.values, p);
        // Las normales van con la traspuesta de la inversa.
        const slope = m.normalize(d.slope);
        const n: V = .{ dot(s.inverse[0], slope), dot(s.inverse[1], slope), dot(s.inverse[2], slope) };
        const long = m.length(n);
        if (!(long > 0) or !std.math.isFinite(d.away)) return .{ .away = std.math.inf(f32), .least = d.least * s.scale, .normal = m.zero };
        return .{ .away = d.away / long, .least = d.least * s.scale, .normal = n * splat(1 / long) };
    }
};

const Job = struct {
    swarm: Swarm,
    source: *const Source,
    alive: [*]const u32,
    positions: [*]P,
    triangles: [*][3]u32,
    uvs: [*][3][2]f32,

    fn part(j: *const Job, _: usize, from: usize, to: usize) void {
        const g = j.source;
        const s = &j.swarm;
        var i = from;
        while (i < to) : (i += drift.lanes) {
            const n = @min(to - i, drift.lanes);
            var push = @as(V, g.gravity) * splat(s.weight) + @as(V, g.wind) * splat(s.drag);
            // Lo que falta en cada eje del remolino, que se reparte aquí para no sumarlo
            // en cada paso.
            push += splat(s.swirl * 0.5);
            var f: Flock = .{ .fates = undefined, .d = .{
                .push = push,
                .swirl = s.swirl,
                .drag = s.drag,
                .bounce = s.bounce,
                .step = step,
                .floor = if (s.floor != 0) std.math.maxInt(u32) else 0,
            } };
            for (0..n) |k| j.born(&f, k, j.alive[i + k]);
            f.fly(g, n);
            for (0..n) |k| j.dress(&f, k, i + k);
        }
    }

    /// Dónde nace: un sitio cualquiera de los que se han repartido por la malla.
    fn born(j: *const Job, f: *Flock, k: usize, who: u32) void {
        const g = j.source;
        const s = &j.swarm;
        f.fates[k] = Fate.of(s, who);
        const fate = &f.fates[k];
        const dice = &fate.dice;
        const starts = g.starts[0 .. g.count + 1];
        const root = strands.scramble(who, 0x3C6E_F372) % starts[g.count];
        const t = std.sort.upperBound(u32, starts, root, struct {
            fn order(x: u32, item: u32) std.math.Order {
                return std.math.order(x, item);
            }
        }.order) - 1;
        const u, const v = strands.within(@intCast(t), root - starts[t]);
        const place = placeAt(g.places[0..g.place_count], g.first, fate.birth);
        const face = g.triangles[t];
        const a = m.point(&place, g.positions[face[0]]);
        const ab = m.point(&place, g.positions[face[1]]) - a;
        const ac = m.point(&place, g.positions[face[2]]) - a;
        // Reflejado, el dentro pasa a ser fuera.
        const inside = dot(place[0], m.cross(place[1], place[2])) < 0;
        const n = m.normalize(m.cross(ab, ac)) * splat(if (inside) -1 else 1);
        Flock.put(&f.d.at, k, a + ab * splat(u) + ac * splat(v));
        Flock.put(&f.d.speed, k, (n + dice.vector() * splat(s.spread)) * splat(s.speed * (1 - 0.7 * s.vary * dice.next())));
        fate.size = s.size * (1 - 0.7 * s.vary * dice.next());
        fate.age = @min(@max((g.now - fate.birth) / g.fps, 0), fate.life);
        // Crece de golpe al nacer y mengua poco a poco.
        fate.size *= (1 - s.shrink * fate.age / fate.life) * @min(fate.age * 20 + 0.2, 1);
        f.d.half[k] = fate.size * 0.5;
        f.d.time[k] = fate.birth / g.fps;
        f.d.left[k] = fate.age;
    }

    fn dress(j: *const Job, f: *Flock, k: usize, i: usize) void {
        const g = j.source;
        const s = &j.swarm;
        const fate = &f.fates[k];
        const dice = &fate.dice;
        const size = fate.size;
        const age = fate.age;
        const x = age / fate.life;
        const at = Flock.get(&f.d.at, k);
        const speed = Flock.get(&f.d.speed, k);

        var turn: m.Affine = undefined;
        if (s.shape == 2) {
            // Una chispa va estirada hacia donde se mueve.
            const fast = m.length(speed);
            const along = if (fast > 1e-6) speed * splat(1 / fast) else V{ 0, 1, 0 };
            const side = strands.aside(along);
            const long = size + @min(fast * 0.03, size * 20);
            turn = .{ side * splat(size), along * splat(long), m.cross(side, along) * splat(size), at };
        } else {
            var angles: P = undefined;
            const spin = if (s.shape == 0) 0 else 6 * dice.next();
            // Lo que está posado no sigue dando vueltas.
            const rolled = if (dot(speed, speed) < 0.01 and (s.floor != 0 or g.wall_count > 0)) 0 else age * spin;
            for (&angles) |*r| r.* = dice.next() * std.math.tau + rolled;
            m.rotation(&angles, &turn);
            for (turn[0..3]) |*axis| axis.* = @as(V, axis.*) * splat(size);
            turn[3] = at;
        }
        for (j.positions[i * g.vertex_count ..][0..g.vertex_count], g.shape) |*p, q| p.* = m.point(&turn, q);
        const base: u32 = @intCast(i * g.vertex_count);
        for (j.triangles[i * g.face_count ..][0..g.face_count], g.faces) |*c, q| c.* = .{ base + q[0], base + q[1], base + q[2] };
        const uvs = j.uvs[i * g.face_count ..][0..g.face_count];
        if (g.uvs) |own| {
            @memcpy(uvs, own[0..g.face_count]);
        } else @memset(uvs, @splat(.{ dice.next(), x }));
    }
};

/// Pone en su sitio las de `alive`. La U de cada una es un número al azar y su V, la parte
/// de la vida que lleva. En la salida cabe `shape` una vez por cada una.
export fn edilpir_swarm_show(swarm: *const Swarm, source: *const Source, alive: [*]const u32, count: usize, positions: [*]P, triangles: [*][3]u32, uvs: [*][3][2]f32) void {
    if (source.starts[source.count] == 0) return;
    const job: Job = .{ .swarm = swarm.clean(), .source = source, .alive = alive, .positions = positions, .triangles = triangles, .uvs = uvs };
    tasks.split(tasks.Pool.shared(), count, 64, &job, Job.part);
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

const Trial = struct {
    points: [600]P = undefined,
    triangles: [200][3]u32 = undefined,
    uvs: [200][3][2]f32 = undefined,
    alive: [200]u32 = undefined,
    count: usize = 0,
    walls: []const Wall = &.{},

    const square = [4]P{ .{ -1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 } };
    const faces = [2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    const still = [1]m.Affine{.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 5, 0 } }};

    fn run(t: *Trial, s: *const Swarm, now: f32, places: []const m.Affine, first: f32) void {
        t.count = edilpir_swarm_alive(s, now, 24, 1, &t.alive);
        edilpir_swarm_show(s, &.{
            .positions = &square,
            .triangles = &faces,
            .count = 2,
            .starts = &[_]u32{ 0, 40, 80 },
            .places = places.ptr,
            .place_count = places.len,
            .first = first,
            .now = now,
            .fps = 24,
            .gravity = .{ 0, -10, 0 },
            .wind = .{ 0, 0, 0 },
            // Un triángulo centrado.
            .shape = &[_]P{ .{ -0.5, 0, 0 }, .{ 0.5, 0, -0.5 }, .{ 0, 0, 0.5 } },
            .faces = &[_][3]u32{.{ 0, 1, 2 }},
            .uvs = null,
            .vertex_count = 3,
            .face_count = 1,
            .walls = t.walls.ptr,
            .wall_count = t.walls.len,
        }, &t.alive, t.count, &t.points, &t.triangles, &t.uvs);
    }

    fn middle(t: *const Trial, i: usize) V {
        return (@as(V, t.points[i * 3]) + @as(V, t.points[i * 3 + 1]) + @as(V, t.points[i * 3 + 2])) * splat(1.0 / 3.0);
    }

    fn find(t: *const Trial, who: u32) ?V {
        for (t.alive[0..t.count], 0..) |w, i| if (w == who) return t.middle(i);
        return null;
    }
};

test "nacen, caen como deben, rebotan en el suelo y mueren" {
    const s: Swarm = .{ .count = 200, .from = 0, .to = 100, .life = 1, .vary = 0, .speed = 0, .drag = 0, .size = 0.01 };
    var t: Trial = .{};
    t.run(&s, -1, &Trial.still, 0);
    try testing.expectEqual(0, t.count);
    t.run(&s, 50, &Trial.still, 0);
    // Dos por fotograma durante 24.
    try testing.expect(t.count >= 47 and t.count <= 49);
    for (0..t.count) |i| {
        // Todas tienen menos de un segundo: han caído menos de cinco metros.
        const age = t.uvs[i][0][1];
        try testing.expect(age >= 0 and age < 1);
        try testing.expectApproxEqAbs(@max(5 - 5 * age * age, 0), t.middle(i)[1], 0.1);
    }
    t.run(&s, 130, &Trial.still, 0);
    try testing.expectEqual(0, t.count);
    // Con más vida, ninguna pasa del suelo.
    var long = s;
    long.life = 3;
    t.run(&long, 100, &Trial.still, 0);
    try testing.expect(t.count > 100);
    for (0..t.count) |i| try testing.expect(t.middle(i)[1] >= 0);
}

test "cada una sigue su camino, y nace donde estaba el objeto entonces" {
    const s: Swarm = .{ .count = 200, .from = 0, .to = 100, .life = 4, .swirl = 2, .weight = 0, .floor = 0 };
    // Se mueve un metro por fotograma.
    var places: [101]m.Affine = undefined;
    for (&places, 0..) |*p, i| p.* = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ @floatFromInt(i), 0, 0 } };
    var t: Trial = .{};
    t.run(&s, 60, &places, 0);
    const before = t;
    t.run(&s, 60.25, &places, 0);
    var same: usize = 0;
    for (before.alive[0..before.count], 0..) |who, i| {
        const now = t.find(who) orelse continue;
        // Sin saltos de un instante al siguiente.
        try testing.expect(m.length(now - before.middle(i)) < 0.2);
        same += 1;
        // No se arrastra con el objeto: se queda por donde nació.
        const birth = (@as(f32, @floatFromInt(who)) + 0.5) / 2;
        try testing.expect(@abs(now[0] - birth) < 1 + 0.25 + 6 * 2.5);
    }
    try testing.expect(same > 100);
}

test "chocan con lo que hay en medio, por fino o rápido que sea" {
    const collide = @import("collide.zig");
    const sheet = [_]P{ .{ -9, 0, -9 }, .{ 9, 0, -9 }, .{ 9, 0, 9 }, .{ -9, 0, 9 } };
    const Kind = struct { []const P, []const [3]u32, f32 };
    for ([_]Kind{ .{ &collide.cube_points, &collide.cube_triangles, 1 }, .{ &sheet, &.{ .{ 0, 2, 1 }, .{ 0, 3, 2 } }, 0 } }) |kind| {
        const points, const faces, const top = kind;
        var w: Wall = undefined;
        const values = try testing.allocator.alloc(f32, distance.edilpir_grid_fit(points.ptr, points.len, &w.grid));
        defer testing.allocator.free(values);
        try testing.expect(distance.edilpir_grid_bake(points.ptr, points.len, faces.ptr, faces.len, &w.grid, values.ptr));
        w.values = values.ptr;
        // Cuatro veces más grande y a media altura.
        w.places = &.{.{ .{ 4, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 4 }, .{ 0, 1, 0 } }};
        w.place_count = 1;
        const s: Swarm = .{ .count = 200, .from = 0, .to = 100, .life = 3, .vary = 0, .speed = 0, .spread = 0, .drag = 0, .size = 0.02, .shrink = 0, .bounce = 0 };
        for ([_]f32{ 1, 10, 10 }, [_]f32{ 0.02, 0.02, 0.002 }) |weight, size| {
            var t: Trial = .{ .walls = (&w)[0..1] };
            var heavy = s;
            heavy.weight = weight;
            heavy.size = size;
            t.run(&heavy, 100, &Trial.still, 0);
            try testing.expect(t.count > 100);
            for (0..t.count) |i| {
                const age = t.uvs[i][0][1] * 3;
                const fallen = 5 - 5 * weight * age * age;
                const high = t.middle(i)[1];
                try testing.expect(high > 1 + top - 0.02);
                // Un paso después de cuando tenía que llegar, ya está posada.
                const late = 5 - 5 * weight * (age - 2 * step) * (age - 2 * step);
                if (age > 2 * step and late < 1 + top) try testing.expectApproxEqAbs(1 + top, high, 0.02);
                if (fallen > 1 + top) try testing.expect(high < 5.02 and high > fallen - 0.6 * weight);
            }
        }
        // Uno que sube las empuja, y no las deja debajo.
        var lift: [101]m.Affine = undefined;
        for (&lift, 0..) |*p, i| p.* = .{ .{ 4, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 4 }, .{ 0, 1 + @as(f32, @floatFromInt(i)) * 0.1, 0 } };
        w.places = &lift;
        w.place_count = lift.len;
        var t: Trial = .{ .walls = (&w)[0..1] };
        t.run(&s, 20, &Trial.still, 0);
        try testing.expect(t.count > 30);
        for (0..t.count) |i| try testing.expect(t.middle(i)[1] > 3 + top);
    }
}

test "cualquier valor da algo finito" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    const odd = [_]f32{ 0, -1, 1, 1e30, -1e30, std.math.nan(f32), std.math.inf(f32), 1e-30, 0.5 };
    for (0..600) |_| {
        var s: Swarm = .{ .count = r.uintLessThan(u32, 200), .shape = r.uintLessThan(u32, 6), .floor = r.int(u32) };
        inline for (@typeInfo(Swarm).@"struct".fields) |f| if (f.type == f32 and r.boolean()) {
            @field(s, f.name) = odd[r.uintLessThan(usize, odd.len)];
        };
        var t: Trial = .{};
        t.run(&s, r.float(f32) * 200 - 50, &Trial.still, 0);
        for (t.points[0 .. t.count * 3]) |q| try testing.expect(m.finite(q));
    }
    for (swarms.recipes) |recipe| try testing.expectEqual(recipe[1], recipe[1].clean());
}
