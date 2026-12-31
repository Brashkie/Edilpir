//! Líquidos: gotas que se empujan para no ocupar menos sitio del que les toca, chocan con
//! todo lo demás y levantan lo que flota (dinámica de fluidos basada en posiciones, PBF).
//!
//! Cada gota busca a sus vecinas, mide lo apretada que está y se aparta lo justo. Junto a
//! una pared cuenta también lo que habría al otro lado: sin eso el líquido se amontonaría
//! contra ella, y es además lo que hace que un cuerpo hundido suba. La piel que se ve la
//! hace `skin.zig`.
//!
//! Como en `physics.zig`, el resultado no depende de cuántos hilos haya.

const std = @import("std");
const m = @import("math.zig");
const collide = @import("collide.zig");
const physics = @import("physics.zig");
const tasks = @import("tasks.zig");
const Shape = collide.Shape;
const Collider = physics.Collider;
const V = m.V;
const P = m.P;
const dot = m.dot;
const cross = m.cross;
const splat = m.splat;
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;

/// Gotas como mucho, entre todos los líquidos.
pub const most = 100_000;
/// Las que salen de un cuerpo si no se dice su tamaño.
const usual = 12_000;
/// Alcance de una gota, en gotas.
const span = 2.0;
/// Vecinas que se tienen en cuenta. Apretado del todo no hay tantas.
const crowd = 48;
/// Veces que se corrigen las posiciones en cada paso.
const rounds = 4;
/// Paredes que toca a la vez cada gota.
const sides = 3;

/// Lo que se acerca una gota a una pared, en gotas.
const close = 0.3;
/// Una tela no tiene grosor, y la piel del líquido asomaría por el otro lado. Para las gotas
/// tiene este por cada uno, en gotas.
const padding = 0.55;

/// Agua, en kilos por metro cúbico.
const water = 1000.0;

const Body = struct {
    /// Sitio de cada gota al empezar, o de la boca por la que salen.
    seeds: []V,
    /// Hacia dónde sale, y a qué velocidad. Quieto, sale todo de golpe.
    way: V,
    flow: f32,
    /// Lo que ha salido desde la última tanda, en metros.
    out: f32 = 0,
    /// Kilos por litro.
    weight: f32,
    /// Lo espeso que es, de 0 a 1.
    thick: f32,
    friction: f32,
    /// Lo que se ha movido la boca desde el comienzo, al empezar y al acabar el fotograma, y
    /// la parte de él que ha pasado.
    old: [4]V = still,
    new: [4]V = still,
    done: f32 = 1,

    /// La parte de su velocidad que pierde contra una pared.
    fn grip(b: *const Body, dt: f32) f32 {
        return 1 - @exp(-dt * (b.friction * 8 + b.thick * 60));
    }

    /// Dónde está ahora un punto de la boca, y a qué velocidad va.
    fn mouth(b: *const Body, p: V, frame: f32) [2]V {
        const from = carried(&b.old, p);
        const way = carried(&b.new, p) - from;
        const t = @min(b.done, 1);
        return .{ from + way * splat(t), if (b.done < 1.001) way / splat(frame) else m.zero };
    }
};

const still = [4]V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, m.zero };

fn carried(place: *const [4]V, p: V) V {
    return place[0] * splat(p[0]) + place[1] * splat(p[1]) + place[2] * splat(p[2]) + place[3];
}

/// Lo que se sabe de un líquido hasta que empieza.
const Source = struct { shape: Shape, wanted: f32, volume: f32, body: Body };

const Contact = struct {
    normal: V = m.zero,
    /// `dot(normal, p)` en la superficie, al acabar el paso.
    offset: f32 = 0,
    /// Velocidad de la superficie en ese punto.
    speed: V = m.zero,
    collider: u32 = none,
    /// Lo que ha empujado a la gota.
    push: f32 = 0,
    triangle: u32 = 0,
};

/// Una tela, vista por las gotas: una pared que se mueve. Su número va detrás de los de los
/// cuerpos.
const Drape = struct {
    wall: Collider,
    /// Su primera partícula.
    first: u32,
    /// Lo que mide una arista, por término medio.
    edge: f32,
    /// En cuántos triángulos está cada partícula, y sitio para repartir.
    shares: []f32,
    spare: []Tug,

    /// Una gota mayor que los triángulos empuja a más de uno. Cada partícula reparte lo suyo
    /// entre las de alrededor, sin perder nada.
    fn spread(d: *const Drape, tugs: []Tug, size: f32) void {
        const wide = size / @max(d.edge, size * 0.1);
        const times: usize = @intFromFloat(std.math.clamp(@round(wide * wide), 0, 12));
        for (0..times) |_| {
            for (d.spare, tugs, d.shares) |*o, t, n| o.* = if (n > 0) .{} else t;
            for (d.wall.shape.triangles) |t| {
                var sum: Tug = .{};
                for (t) |v| {
                    const part = 1 / (3 * d.shares[v]);
                    sum.push += tugs[v].push * splat(part);
                    sum.flow += tugs[v].flow * splat(part);
                    sum.around += tugs[v].around * part;
                }
                for (t) |v| {
                    d.spare[v].push += sum.push;
                    d.spare[v].flow += sum.flow;
                    d.spare[v].around += sum.around;
                }
            }
            @memcpy(tugs, d.spare);
        }
    }

    /// La pone donde está la tela, o donde estará `dt` después si sigue como va.
    fn follow(d: *Drape, w: *const physics.World, dt: f32) void {
        const c = &d.wall;
        const n = c.shape.points.len;
        var rush: f32 = 0;
        for (c.shape.points, c.to, w.at.items[d.first..][0..n], w.speed.items[d.first..][0..n]) |*p, *to, at, speed| {
            p.* = if (dt == 0) at else p.* + speed * splat(dt);
            to.* = speed * splat(w.settings.frame);
            rush = @max(rush, dot(speed, speed));
        }
        c.rush = @sqrt(rush);
        c.shape.refit();
        c.low = c.shape.low;
        c.high = c.shape.high;
    }
};

/// Lo que las gotas le hacen a una partícula de una tela, y lo que pesan las que la tocan.
const Tug = struct { push: V = m.zero, around: f32 = 0, flow: V = m.zero };
const none = std.math.maxInt(u32);

const Drop = struct {
    at: V,
    last: V,
    speed: V,
    owner: u32,
};

/// Qué parte de un cuerpo está dentro, y a qué velocidad va lo que lo rodea.
const Soak = struct { share: f32 = 0, flow: V = m.zero };

pub const Liquid = struct {
    a: Allocator,
    sources: List(Source) = .{},
    /// Separación entre gotas; 0 hasta que empieza.
    size: f32 = 0,
    drops: List(Drop) = .{},
    // De trabajo, por gota.
    spare: List(Drop) = .{},
    keys: List(u64) = .{},
    heads: List(u32) = .{},
    contacts: List([sides]Contact) = .{},
    near: List([crowd]u32) = .{},
    counts: List(u32) = .{},
    pull: List(f32) = .{},
    /// Lo más deprisa que iba cada una o alguna de sus vecinas.
    pace: List(f32) = .{},
    moves: List(V) = .{},
    /// Por cuerpo: lo que le empuja, lo que le hace girar y lo que pesa lo que toca.
    kicks: List([3]V) = .{},
    drapes: List(Drape) = .{},
    /// Por partícula de las telas.
    tugs: List(Tug) = .{},
    /// Lo que pesa cada una sin líquido encima, al revés, como en `World.light`.
    dry: List(f32) = .{},
    /// Más abajo ya no hay nada con que chocar.
    floor: f32 = std.math.inf(f32),

    /// Falso si la malla no encierra nada.
    pub fn add(l: *Liquid, positions: []const P, triangles: []const [3]u32, body: physics.Body) Allocator.Error!bool {
        const shape = try Shape.init(l.a, positions, triangles);
        if (!shape.closed or shape.triangles.len == 0) return false;
        var volume: f32 = 0;
        for (shape.triangles) |t| {
            const o = shape.points[0];
            volume += dot(shape.points[t[0]] - o, cross(shape.points[t[1]] - o, shape.points[t[2]] - o)) / 6;
        }
        if (!(volume > 1e-12 and volume < 1e12)) return false;
        try l.sources.append(l.a, .{ .shape = shape, .wanted = body.gap, .volume = volume, .body = .{
            .seeds = &.{},
            .way = .{ 0, -1, 0 },
            .flow = body.pressure,
            .weight = std.math.clamp(body.weight, 0.01, 100),
            .thick = @min(body.bend, 1),
            .friction = body.friction,
        } });
        return true;
    }

    /// Hacia dónde sale el líquido `i`.
    pub fn aim(l: *Liquid, i: usize, way: P) void {
        const w: V = way;
        if (m.finite(w) and dot(w, w) > 1e-12) l.sources.items[i].body.way = m.normalize(w);
    }

    /// Lo que se habrá movido la boca `i` desde el comienzo al acabar el próximo fotograma:
    /// tres ejes y un sitio.
    pub fn carry(l: *Liquid, i: usize, place: *const [4]P) void {
        const b = &l.sources.items[i].body;
        var new: [4]V = undefined;
        for (&new, place) |*to, from| to.* = from;
        for (new) |axis| if (!m.finite(axis)) return;
        b.old = b.new;
        b.new = new;
        b.done = 0;
    }

    fn start(l: *Liquid, colliders: []Collider) Allocator.Error!void {
        // Todas las gotas miden lo mismo: lo que pide el más fino, si caben. Los que no piden
        // nada solo cuentan si nadie lo hace, y sin llegar a muchas.
        var size = std.math.inf(f32);
        var free = size;
        var volume: f32 = 0;
        for (l.sources.items) |s| {
            const side = std.math.cbrt(s.volume);
            if (s.wanted > 0) size = @min(size, s.wanted) else free = @min(free, if (s.body.flow > 0) side / 8 else std.math.cbrt(s.volume / usual));
            if (s.body.flow <= 0) volume += s.volume;
        }
        if (std.math.isInf(size)) size = @max(free, std.math.cbrt(volume / (usual * 3)));
        l.size = @max(size, std.math.cbrt(volume / (most * 0.95)), 1e-5);
        for (l.sources.items, 0..) |*s, i| {
            s.body.seeds = try l.seed(s, colliders);
            l.floor = @min(l.floor, s.shape.low[1]);
            if (s.body.flow > 0) {
                // La primera tanda sale ya.
                s.body.out = l.size;
                continue;
            }
            for (s.body.seeds) |p| try l.pour(p, m.zero, @intCast(i));
        }
        for (colliders) |*c| l.floor = @min(l.floor, c.low[1]);
        l.floor -= 10;
    }

    fn pour(l: *Liquid, p: V, speed: V, owner: u32) Allocator.Error!void {
        if (l.drops.items.len < most) try l.drops.append(l.a, .{ .at = p, .last = p, .speed = speed, .owner = owner });
    }

    /// Una reja de gotas que llena la malla o, si es una boca, una sola capa.
    fn seed(l: *Liquid, s: *const Source, colliders: []Collider) Allocator.Error![]V {
        const d = l.size;
        const mouth = s.body.flow > 0;
        const up = if (mouth) s.body.way else V{ 0, 1, 0 };
        const u = m.normalize(cross(up, if (@abs(up[0]) < 0.9) V{ 1, 0, 0 } else V{ 0, 0, 1 }));
        const w = cross(u, up);
        const middle = (s.shape.low + s.shape.high) * splat(0.5);
        // Lo que ocupa a lo largo de cada eje, para que la reja quede centrada.
        var half = m.zero;
        for (s.shape.points) |p| half = @max(half, @abs(V{ dot(p - middle, u), dot(p - middle, up), dot(p - middle, w) }));
        var count: [3]i32 = undefined;
        for (&count, @as(P, half)) |*n, h| n.* = @intFromFloat(@min(@max(@floor(2 * h / d + 0.01), 1), 4000));
        if (mouth) count[1] = 1;
        var out: List(V) = .{};
        for (0..@intCast(count[1])) |j| for (0..@intCast(count[2])) |k| for (0..@intCast(count[0])) |i| {
            const c = [3]f32{ @floatFromInt(i), @floatFromInt(j), @floatFromInt(k) };
            var p = middle;
            for ([3]V{ u, up, w }, c, count) |axis, x, n| p += axis * splat((x - @as(f32, @floatFromInt(n - 1)) * 0.5) * d);
            const t = s.shape.touch(p, p, std.math.inf(f32)) orelse continue;
            if (t.distance > -0.3 * d) continue;
            const buried = for (colliders) |*o| {
                if (!o.shape.closed) continue;
                const q = inside(o, p);
                if (o.shape.touch(q, q, d * 0.4)) |x| {
                    if (x.distance < d * 0.4) break true;
                } else if (within(o, q)) {
                    const far = o.shape.touch(q, q, std.math.inf(f32)) orelse continue;
                    if (far.distance < 0) break true;
                }
            } else false;
            if (!buried and out.items.len < most) try out.append(l.a, p);
        };
        return out.items;
    }

    /// Avanza `dt` segundos. Los cuerpos rígidos reciben lo que les empuja.
    pub fn advance(l: *Liquid, pool: ?*tasks.Pool, w: *physics.World, gravity: V, dt: f32) Allocator.Error!void {
        const colliders = w.colliders.items;
        if (l.sources.items.len == 0) return;
        if (l.size == 0) {
            try l.start(colliders);
        }
        // También las que se añaden después.
        if (l.drapes.items.len < w.cloths.items.len) try l.dress(w);
        @memcpy(w.light.items, l.dry.items);
        l.part(w);
        // Casi ninguna gota debe adelantar a su vecina en un paso. Las pocas que van sueltas y
        // muy deprisa no tienen a quién adelantar.
        var sum: f32 = 0;
        for (l.drops.items) |d| sum += dot(d.speed, d.speed);
        var fast = 2 * @sqrt(sum / @as(f32, @floatFromInt(@max(l.drops.items.len, 1))));
        for (l.sources.items) |s| {
            const own = if (s.body.seeds.len > 0) m.length(s.body.mouth(s.body.seeds[0], w.settings.frame)[1]) else 0;
            fast = @max(fast, s.body.flow + own);
        }
        const reach = (fast + m.length(gravity) * dt) * dt / (l.size * 0.8);
        const steps: usize = @intFromFloat(std.math.clamp(@ceil(reach), 1, 8));
        const slice = dt / @as(f32, @floatFromInt(steps));
        for (0..steps) |i| {
            if (i > 0) for (l.drapes.items) |*d| d.follow(w, slice);
            try l.step(pool, w, colliders, gravity, slice);
        }
    }

    /// Prepara las telas que hay al empezar.
    fn dress(l: *Liquid, w: *const physics.World) Allocator.Error!void {
        try l.dry.appendSlice(l.a, w.light.items[l.dry.items.len..]);
        for (w.cloths.items[l.drapes.items.len..]) |*c| {
            const points = try l.a.alloc(P, c.count);
            const triangles = try l.a.alloc([3]u32, c.triangles.items.items.len);
            for (points, w.at.items[c.first..][0..c.count]) |*p, at| p.* = at;
            for (triangles, c.triangles.items.items) |*o, t| {
                for (o, t) |*v, x| v.* = x - c.first;
            }
            var shape = try Shape.init(l.a, points, triangles);
            // Sin aire dentro se arruga, y ya no se sabe qué es dentro.
            shape.closed = shape.closed and c.volume > 0;
            const from = try l.a.alloc(V, c.count);
            @memset(from, m.zero);
            const shares = try l.a.alloc(f32, c.count);
            @memset(shares, 0);
            for (shape.triangles) |t| for (t) |v| {
                shares[v] += 1;
            };
            const spare = try l.a.alloc(Tug, c.count);
            try l.drapes.append(l.a, .{ .first = c.first, .edge = c.own_gap / 0.7, .shares = shares, .spare = spare, .wall = .{
                .body = c.body,
                .shape = shape,
                .samples = &.{},
                .spots = &.{},
                .radius = 0,
                .from = from,
                .to = try l.a.alloc(V, c.count),
                .moving = true,
            } });
        }
    }

    /// Las telas no siempre se han movido como se esperaba. Las gotas que las tocaban siguen
    /// en el lado en el que estaban.
    pub fn part(l: *Liquid, w: *const physics.World) void {
        if (l.drapes.items.len == 0) return;
        for (l.drapes.items) |*d| d.follow(w, 0);
        if (l.contacts.items.len != l.drops.items.len) return;
        const solids = w.colliders.items.len;
        const size = l.size;
        for (l.drops.items, l.contacts.items) |*d, *all| {
            var moved = false;
            for (all) |*c| {
                if (c.collider == none) break;
                if (c.collider < solids) continue;
                const s = &l.drapes.items[c.collider - solids].wall.shape;
                var normal = s.faceNormal(c.triangle);
                if (dot(normal, c.normal) < 0) normal = -normal;
                const t = s.triangles[c.triangle];
                const spot = collide.project(d.at, s.points[t[0]], s.points[t[1]], s.points[t[2]]);
                const away = d.at - s.blend(c.triangle, spot.parts);
                const lack = (close + padding) * size - dot(normal, away);
                // Si ya no está enfrente, no la ha atravesado.
                if (lack <= 0 or lack > 2 * size or dot(away, away) > 4 * size * size) continue;
                d.at += normal * splat(lack);
                moved = true;
            }
            if (!moved) continue;
            for (all) |*c| {
                if (c.collider >= solids) continue;
                const lack = 0.1 * size - (dot(c.normal, d.at) - c.offset);
                if (lack > 0) d.at += c.normal * splat(lack);
            }
        }
    }

    fn step(l: *Liquid, pool: ?*tasks.Pool, w: *physics.World, colliders: []Collider, gravity: V, dt: f32) Allocator.Error!void {
        for (l.sources.items, 0..) |*s, i| {
            if (s.body.flow <= 0) continue;
            s.body.done += dt / w.settings.frame;
            s.body.out += s.body.flow * dt;
            while (s.body.out >= l.size) {
                s.body.out -= l.size;
                for (s.body.seeds) |seed_at| {
                    const at = s.body.mouth(seed_at, w.settings.frame);
                    try l.pour(at[0] + s.body.way * splat(s.body.out), s.body.way * splat(s.body.flow) + at[1], @intCast(i));
                }
            }
        }
        var kept: usize = 0;
        for (l.drops.items) |d| {
            if (!m.finite(d.at) or !m.finite(d.speed) or @reduce(.Max, @abs(d.at)) > 1e5 or d.at[1] < l.floor) continue;
            l.drops.items[kept] = d;
            kept += 1;
        }
        l.drops.shrinkRetainingCapacity(kept);
        const n = kept;
        if (n == 0) return;
        inline for (.{ "spare", "keys", "contacts", "near", "counts", "pull", "pace", "moves" }) |f| {
            try @field(l, f).resize(l.a, n);
        }
        try l.heads.resize(l.a, (std.math.ceilPowerOfTwo(usize, n * 2) catch unreachable) + 1);
        const now: Now = .{ .l = l, .w = w, .colliders = colliders, .gravity = gravity, .dt = dt, .kernel = .init(l.size) };
        tasks.split(pool, n, 1024, &now, Now.launch);
        l.sort(now.kernel.h);
        tasks.split(pool, n, 256, &now, Now.look);
        for (0..rounds) |_| {
            tasks.split(pool, n, 256, &now, Now.press);
            tasks.split(pool, n, 256, &now, Now.part);
            tasks.split(pool, n, 2048, &now, Now.shift);
        }
        tasks.split(pool, n, 1024, &now, Now.settle);
        tasks.split(pool, n, 512, &now, Now.blend);
        tasks.split(pool, n, 2048, &now, Now.finish);
        try l.lift(colliders, gravity, dt);
        try l.drag(w, colliders.len, gravity, dt);
    }

    /// Deja juntas las gotas que están en la misma celda.
    fn sort(l: *Liquid, cell: f32) void {
        const heads = l.heads.items;
        @memset(heads, 0);
        const mask = heads.len - 2;
        for (l.drops.items, l.keys.items) |d, *key| {
            key.* = pack(cellOf(d.at, cell));
            heads[(scatter(key.*) & mask) + 1] += 1;
        }
        for (1..heads.len) |i| heads[i] += heads[i - 1];
        // Del final al principio, para acabar con el comienzo de cada una en `heads`.
        var i = l.drops.items.len;
        while (i > 0) {
            i -= 1;
            const slot = &heads[(scatter(l.keys.items[i]) & mask) + 1];
            slot.* -= 1;
            l.spare.items[slot.*] = l.drops.items[i];
        }
        // `heads[c + 1]` es ahora el comienzo de la celda `c`: se corre un sitio.
        for (0..heads.len - 1) |c| heads[c] = heads[c + 1];
        heads[heads.len - 1] = @intCast(l.drops.items.len);
        std.mem.swap(List(Drop), &l.drops, &l.spare);
        for (l.drops.items, l.keys.items) |d, *key| key.* = pack(cellOf(d.at, cell));
    }

    /// Lo que el líquido empuja a los cuerpos.
    fn lift(l: *Liquid, colliders: []Collider, gravity: V, dt: f32) Allocator.Error!void {
        try l.kicks.resize(l.a, colliders.len);
        @memset(l.kicks.items, @splat(m.zero));
        const litre = water * l.size * l.size * l.size;
        for (l.drops.items, l.contacts.items) |d, *all| {
            const mass = litre * l.sources.items[d.owner].body.weight;
            for (all) |*c| {
                if (c.collider == none) break;
                if (c.collider >= colliders.len) continue;
                const o = &colliders[c.collider];
                if (!o.solid()) continue;
                if (dot(c.normal, d.at) - c.offset < l.size) l.kicks.items[c.collider][2][0] += mass;
                if (c.push <= 0) continue;
                const p = c.normal * splat(-c.push * mass / dt);
                l.kicks.items[c.collider][0] += p;
                l.kicks.items[c.collider][1] += cross(d.at - o.at, p);
            }
        }
        for (colliders, l.kicks.items) |*c, k| {
            const around = k[2][0];
            if (!c.solid() or around == 0 or c.held) continue;
            const weight = 1 / c.inverse_mass;
            // Lo que está dormido solo despierta si el líquido puede con parte de su peso.
            if (c.asleep and m.length(k[0]) < 0.1 * weight * m.length(gravity) * dt) continue;
            if (c.asleep) c.wake();
            c.calm = 0;
            // Para moverlo hay que mover también el líquido que tiene alrededor. Sin contarlo,
            // algo ligero saldría disparado.
            const share = weight / (weight + around);
            const fall = gravity * splat(dt);
            c.speed += (k[0] * splat(c.inverse_mass) + fall) * splat(share) - fall;
            c.spin += c.twist(k[1] * splat(share));
            // Y frena lo que gira dentro de él.
            c.spin *= splat(@exp(-dt * 1.5 * around / (weight + around)));
        }
    }

    /// Lo que empuja a las telas, repartido entre las puntas de cada triángulo.
    fn drag(l: *Liquid, w: *physics.World, solids: usize, gravity: V, dt: f32) Allocator.Error!void {
        if (l.drapes.items.len == 0) return;
        try l.tugs.resize(l.a, w.at.items.len);
        @memset(l.tugs.items, .{});
        const litre = water * l.size * l.size * l.size;
        for (l.drops.items, l.contacts.items) |d, *all| {
            const body = &l.sources.items[d.owner].body;
            const mass = litre * body.weight;
            for (all) |*c| {
                if (c.collider == none) break;
                if (c.collider < solids) continue;
                const o = &l.drapes.items[c.collider - solids];
                const s = &o.wall.shape;
                const t = s.triangles[c.triangle];
                const near = dot(c.normal, d.at) - c.offset < l.size;
                if (!near and c.push <= 0) continue;
                const slide = d.speed - c.speed;
                const along = slide - c.normal * splat(dot(slide, c.normal));
                const by = c.normal * splat(-c.push * mass / dt) + along * splat(if (near) mass * body.grip(dt) else 0);
                const parts = collide.project(d.at, s.points[t[0]], s.points[t[1]], s.points[t[2]]).parts;
                for (t, 0..) |v, k| {
                    const tug = &l.tugs.items[o.first + v];
                    tug.push += by * splat(parts[k]);
                    if (near) {
                        tug.around += mass * parts[k];
                        tug.flow += d.speed * splat(mass * parts[k]);
                    }
                }
            }
        }
        for (l.drapes.items) |*d| d.spread(l.tugs.items[d.first..][0..d.wall.shape.points.len], l.size);
        const fall = gravity * splat(dt);
        // Lo que empuja cada gota tiembla. Ni de golpe ni sin seguir al agua que la rodea.
        const most_kick = @sqrt(m.length(gravity) * l.size);
        const follow = 1 - @exp(-dt * 15);
        for (l.tugs.items, w.speed.items, w.light.items, l.dry.items, 0..) |t, *speed, *light, dry, i| {
            light.* = dry;
            if (dry == 0 or !(t.around > 0)) continue;
            // Como con los cuerpos: se mueve a la vez que el líquido que la toca. Hasta el
            // próximo paso carga con él; si no, saltaría como un muelle y lo lanzaría.
            const share = 1 / (1 + t.around * dry);
            var kick = (t.push * splat(dry) + fall) * splat(share) - fall;
            const strong = m.length(kick);
            if (strong > most_kick) kick *= splat(most_kick / strong);
            speed.* += kick;
            speed.* += (t.flow / splat(t.around) - speed.*) * splat(follow * (1 - share));
            // Las gotas cuentan con que siga así: si está tirante no puede.
            speed.* = w.held(i, speed.*);
            // Con muchísimo más peso que el suyo se estiraría como una goma.
            light.* = dry * @max(share, 0.01);
        }
    }

    /// Las gotas del líquido `i`. Devuelve cuántas son, y las copia si caben.
    pub fn take(l: *const Liquid, i: usize, out: []P) usize {
        var n: usize = 0;
        for (l.drops.items) |d| if (d.owner == i) {
            if (n < out.len) out[n] = d.at;
            n += 1;
        };
        return n;
    }

    /// Qué parte de alguien de pie está en el líquido, y a qué velocidad va lo que lo rodea.
    /// Donde está él no hay gotas: se cuentan las de alrededor, por alturas.
    pub fn soak(l: *const Liquid, feet: V, radius: f32, height: f32) Soak {
        if (!(l.size > 0) or !m.finite(feet) or !(radius > 0 and height > 0)) return .{};
        const from = radius + l.size * 0.5;
        const to = from + @max(radius, l.size * 2);
        const slices = @min(16, @max(1, height / (l.size * 1.5)));
        const whole = @floor(slices);
        var counts: [16]f32 = @splat(0);
        var flow = m.zero;
        var all: f32 = 0;
        for (l.drops.items) |d| {
            const p = d.at - feet;
            const far = p[0] * p[0] + p[2] * p[2];
            if (!(far >= from * from and far <= to * to and p[1] >= 0 and p[1] < height)) continue;
            counts[@intFromFloat(@min(p[1] / height * whole, whole - 1))] += 1;
            flow += d.speed;
            all += 1;
        }
        if (all == 0) return .{};
        // Junto a una pared falta un lado: con medio anillo lleno ya cuenta entero.
        const full = std.math.pi * (to * to - from * from) * (height / whole) / (l.size * l.size * l.size);
        var share: f32 = 0;
        for (counts) |n| share += @min(n / (full * 0.5), 1);
        return .{ .share = share / whole, .flow = flow / m.splat(all) };
    }
};

fn inside(c: *const Collider, p: V) V {
    return if (c.solid()) physics.undone(c.turn, p - c.at) else p;
}

fn within(c: *const Collider, q: V) bool {
    if (c.shape.nodes.len == 0) return false;
    const n = &c.shape.nodes[0];
    return @reduce(.And, q >= n.low) and @reduce(.And, q <= n.high);
}

const Cell = @Vector(3, i32);

fn cellOf(p: V, cell: f32) Cell {
    return @intFromFloat(@floor(@max(@min(p / splat(cell), splat(1e6)), splat(-1e6))));
}

fn pack(c: Cell) u64 {
    const u: @Vector(3, u32) = @bitCast(c +% @as(Cell, @splat(1 << 20)));
    return @as(u64, u[0] & 0x1FFFFF) | @as(u64, u[1] & 0x1FFFFF) << 21 | @as(u64, u[2] & 0x1FFFFF) << 42;
}

fn scatter(key: u64) usize {
    return @intCast((key *% 0x9E3779B97F4A7C15) >> 32);
}

/// Cuánto cuenta una gota según lo lejos que está: `(1 - r/h)³`.
const Kernel = struct {
    h: f32,
    size: f32,
    /// Lo que suma una reja de gotas, y su inversa.
    rest: f32,

    fn init(size: f32) Kernel {
        const h = size * span;
        var rest: f32 = 0;
        var i: i32 = -3;
        while (i <= 3) : (i += 1) {
            var j: i32 = -3;
            while (j <= 3) : (j += 1) {
                var k: i32 = -3;
                while (k <= 3) : (k += 1) {
                    const r = @sqrt(@as(f32, @floatFromInt(i * i + j * j + k * k))) / span;
                    if (r < 1) rest += (1 - r) * (1 - r) * (1 - r);
                }
            }
        }
        return .{ .h = h, .size = size, .rest = 1 / rest };
    }

    /// Lo que sumaría el líquido que habría al otro lado de una pared a esa distancia, y
    /// cómo cambia al alejarse.
    fn behind(k: Kernel, away: f32) [2]f32 {
        var sum: f32 = 0;
        var slope: f32 = 0;
        for (0..2) |i| {
            const z = away + (@as(f32, @floatFromInt(i)) + 0.5) * k.size;
            const t = std.math.clamp(1 - z / k.h, 0, 1);
            const t3 = t * t * t;
            sum += t3 * t * (0.25 - 0.2 * t);
            slope -= t3 * (1 - t);
        }
        const layer = 2 * std.math.pi * span * span;
        return .{ sum * layer, slope * layer / k.h };
    }
};

/// Un paso, por trozos.
const Now = struct {
    l: *Liquid,
    w: *const physics.World,
    colliders: []Collider,
    gravity: V,
    dt: f32,
    kernel: Kernel,

    fn launch(n: *const Now, _: usize, from: usize, to: usize) void {
        for (n.l.drops.items[from..to]) |*d| {
            d.speed += n.gravity * splat(n.dt);
            d.last = d.at;
            d.at += d.speed * splat(n.dt);
        }
    }

    /// Las vecinas y las paredes de cada una.
    fn look(n: *const Now, _: usize, from: usize, to: usize) void {
        const l = n.l;
        const drops = l.drops.items;
        const keys = l.keys.items;
        const mask = l.heads.items.len - 2;
        const h2 = n.kernel.h * n.kernel.h;
        for (from..to) |i| {
            const p = drops[i].at;
            const cell = cellOf(p, n.kernel.h);
            var count: u32 = 0;
            var pace = dot(drops[i].speed, drops[i].speed);
            const list = &l.near.items[i];
            search: for (0..27) |k| {
                const at = cell + Cell{ @as(i32, @intCast(k % 3)) - 1, @as(i32, @intCast(k / 3 % 3)) - 1, @as(i32, @intCast(k / 9)) - 1 };
                const key = pack(at);
                const c = scatter(key) & mask;
                for (l.heads.items[c]..l.heads.items[c + 1]) |j| {
                    if (keys[j] != key or j == i) continue;
                    const d = p - drops[j].at;
                    if (dot(d, d) >= h2) continue;
                    pace = @max(pace, dot(drops[j].speed, drops[j].speed));
                    list[count] = @intCast(j);
                    count += 1;
                    if (count == crowd) break :search;
                }
            }
            l.counts.items[i] = count;
            n.walls(&drops[i], &l.contacts.items[i]);
            for (l.contacts.items[i]) |c| pace = @max(pace, dot(c.speed, c.speed));
            l.pace.items[i] = @sqrt(pace);
        }
    }

    fn walls(n: *const Now, d: *const Drop, out: *[sides]Contact) void {
        out.* = @splat(.{});
        const size = n.kernel.size;
        const near = 1.6 * size + m.length(d.at - d.last);
        var found: Found = .{ .out = out };
        for (0..n.colliders.len + n.l.drapes.items.len) |i| {
            const solid = i < n.colliders.len;
            const c = if (solid) &n.colliders[i] else &n.l.drapes.items[i - n.colliders.len].wall;
            // Una tela también puede venir hacia ella.
            const reach = if (solid) near else near + padding * size + c.rush * n.dt;
            const low = @min(d.at, d.last) - splat(reach);
            const high = @max(d.at, d.last) + splat(reach);
            if (!physics.meet(c.low, c.high, low, high, 0)) continue;
            const p = inside(c, d.at);
            // Desde dónde venía, contando con lo que se ha movido la pared.
            const from = inside(c, d.last);
            const first = c.shape.touch(p, from, reach) orelse continue;
            found.keep(n.contact(c, @intCast(i), first.normal, dot(first.normal, first.at), first.triangle, first.parts), d.at);
            n.corners(c, @intCast(i), p, from, reach, first.normal, &found, d.at);
        }
    }

    const Found = struct {
        out: *[sides]Contact,
        count: usize = 0,

        /// Se queda con las más cercanas, en orden.
        fn keep(f: *Found, c: Contact, p: V) void {
            const away = dot(c.normal, p) - c.offset;
            var at = f.count;
            while (at > 0 and dot(f.out[at - 1].normal, p) - f.out[at - 1].offset > away) at -= 1;
            if (at == sides) return;
            var i = @min(f.count, sides - 1);
            while (i > at) : (i -= 1) f.out[i] = f.out[i - 1];
            f.out[at] = c;
            f.count = @min(f.count + 1, sides);
        }
    };

    /// El plano de una pared, llevado al mundo y al final del paso.
    fn contact(n: *const Now, c: *const Collider, i: u32, normal: V, offset: f32, triangle: u32, parts: V) Contact {
        const spot = c.shape.blend(triangle, parts);
        if (c.solid()) {
            const world = physics.turned(c.turn, normal);
            const arm = physics.turned(c.turn, spot);
            const speed = if (c.free()) c.speed + cross(c.spin, arm) else m.zero;
            return .{ .normal = world, .offset = offset + dot(world, c.at + speed * splat(n.dt)), .speed = speed, .collider = i, .triangle = triangle };
        }
        const speed = n.w.wallSpeed(c, triangle, parts);
        const more = if (c.body.kind == .cloth) padding * n.kernel.size else 0;
        return .{ .normal = normal, .offset = offset + more + dot(normal, speed) * n.dt, .speed = speed, .collider = i, .triangle = triangle };
    }

    /// En un rincón hay más de una cara cerca, y con la primera no basta.
    fn corners(n: *const Now, c: *const Collider, i: u32, p: V, from: V, reach: f32, first: V, found: *Found, world: V) void {
        const s = &c.shape;
        var known = [_]V{first} ++ [_]V{m.zero} ** 3;
        var count: usize = 1;
        var stack: [64]u32 = undefined;
        stack[0] = 0;
        var size: usize = 1;
        while (size > 0) {
            size -= 1;
            const at = stack[size];
            const node = &s.nodes[at];
            const d = @max(@max(node.low - p, p - node.high), splat(0));
            if (dot(d, d) >= reach * reach) continue;
            if (node.count == 0) {
                stack[size] = node.next;
                stack[size + 1] = at + 1;
                size += 2;
                continue;
            }
            for (s.order[node.next..][0..node.count]) |t| {
                var face = s.faceNormal(t);
                const corner = s.points[s.triangles[t][0]];
                const side = dot(from - corner, face);
                if (side < 0) {
                    // Detrás de una cara de un cuerpo cerrado está su interior.
                    if (s.closed) continue;
                    face = -face;
                }
                if (dot(p - corner, face) > reach) continue;
                const like = for (known[0..count]) |k| {
                    if (dot(k, face) > 0.85) break true;
                } else false;
                if (like) continue;
                const spot = collide.project(from, corner, s.points[s.triangles[t][1]], s.points[s.triangles[t][2]]);
                if (spot.feature != .face) continue;
                found.keep(n.contact(c, i, face, dot(face, corner), t, spot.parts), world);
                known[count] = face;
                count += 1;
                if (count == known.len) return;
            }
        }
    }

    /// Lo apretada que está cada una, y cuánto hay que apartarla por ello.
    fn press(n: *const Now, _: usize, from: usize, to: usize) void {
        const l = n.l;
        const k = n.kernel;
        for (from..to) |i| {
            const p = l.drops.items[i].at;
            var sum: f32 = 1;
            var own = m.zero;
            var all: f32 = 0;
            for (l.near.items[i][0..l.counts.items[i]]) |j| {
                const d = p - l.drops.items[j].at;
                const r = @sqrt(dot(d, d));
                const q = 1 - r / k.h;
                if (q <= 0) continue;
                sum += q * q * q;
                const slope = -3 * q * q / k.h * k.rest;
                own += d * splat(slope / @max(r, 1e-9));
                all += slope * slope;
            }
            for (l.contacts.items[i]) |c| {
                if (c.collider == none) break;
                const b = k.behind(dot(c.normal, p) - c.offset);
                sum += b[0];
                own += c.normal * splat(b[1] * k.rest);
            }
            const tight = sum * k.rest - 1;
            // Suelta no se junta: las gotas se separan sin más.
            l.pull.items[i] = if (tight > 0) -tight / (all + dot(own, own) + 0.02 / (k.size * k.size)) else 0;
        }
    }

    fn part(n: *const Now, _: usize, from: usize, to: usize) void {
        const l = n.l;
        const k = n.kernel;
        for (from..to) |i| {
            const p = l.drops.items[i].at;
            const pull = l.pull.items[i];
            var move = m.zero;
            for (l.near.items[i][0..l.counts.items[i]]) |j| {
                const both = pull + l.pull.items[j];
                if (both == 0) continue;
                const d = p - l.drops.items[j].at;
                const r = @sqrt(dot(d, d));
                const q = 1 - r / k.h;
                if (q <= 0) continue;
                // Dos en el mismo sitio se separan siempre hacia el mismo lado.
                const way = if (r > 1e-6 * k.size) d / splat(r) else V{ 0, if (i < j) 1 else -1, 0 };
                move += way * splat(-3 * q * q / k.h * k.rest * both);
            }
            for (&l.contacts.items[i]) |*c| {
                if (c.collider == none) break;
                const by = k.behind(dot(c.normal, p) - c.offset)[1] * k.rest * pull * 2;
                move += c.normal * splat(by);
                c.push += by;
            }
            // Un apretón de golpe no debe lanzarla lejos.
            const far = m.length(move);
            if (far > 0.5 * k.size) move *= splat(0.5 * k.size / far);
            for (0..2) |_| for (&l.contacts.items[i]) |*c| {
                if (c.collider == none) break;
                const lack = close * k.size - (dot(c.normal, p + move) - c.offset);
                if (lack <= 0) continue;
                move += c.normal * splat(lack);
                c.push += lack;
            };
            l.moves.items[i] = move;
        }
    }

    fn shift(n: *const Now, _: usize, from: usize, to: usize) void {
        for (n.l.drops.items[from..to], n.l.moves.items[from..to]) |*d, move| d.at += move;
    }

    /// La velocidad sale de lo que se han movido. Junto a una pared se frenan con ella.
    fn settle(n: *const Now, _: usize, from: usize, to: usize) void {
        const l = n.l;
        // Al apretarse de golpe no puede salir más deprisa de lo que venía: se inventaría
        // energía. Lo de más es lo que la gravedad le da en lo que mide una gota, y se suma en
        // energía: sumado a la velocidad, a una gota rápida se le regalaría mucha más.
        const more = 0.25 * m.length(n.gravity) * n.kernel.size;
        const wind: V = n.w.settings.wind;
        const windy = dot(wind, wind) > 0;
        for (l.drops.items[from..to], l.contacts.items[from..to], l.pace.items[from..to], l.counts.items[from..to]) |*d, *all, pace, count| {
            const fastest = @sqrt(pace * pace + more);
            d.speed = (d.at - d.last) / splat(n.dt);
            const v = m.length(d.speed);
            if (v > fastest) d.speed *= splat(fastest / v);
            if (windy) {
                // Se lleva lo que salpica, empuja un poco la superficie y no llega adentro.
                const bare = @max(1 - @as(f32, @floatFromInt(count)) / 24, 0);
                d.speed += (wind - d.speed) * splat(1 - @exp(-n.dt * 1.5 * bare * bare));
            }
            const hold = l.sources.items[d.owner].body.grip(n.dt);
            for (all) |*c| {
                if (c.collider == none) break;
                if (dot(c.normal, d.at) - c.offset > 0.75 * n.kernel.size) continue;
                const slide = d.speed - c.speed;
                const along = slide - c.normal * splat(dot(slide, c.normal));
                d.speed -= along * splat(hold);
            }
        }
    }

    /// Las vecinas tiran unas de otras: poco en el agua y mucho en la miel.
    fn blend(n: *const Now, _: usize, from: usize, to: usize) void {
        const l = n.l;
        const k = n.kernel;
        for (from..to) |i| {
            const d = &l.drops.items[i];
            const thick = l.sources.items[d.owner].body.thick;
            const hold = 1 - std.math.pow(f32, 1 - @min(0.02 + 0.93 * @sqrt(thick), 0.95), n.dt * 96);
            var sum = m.zero;
            var share: f32 = 1e-6;
            for (l.near.items[i][0..l.counts.items[i]]) |j| {
                const o = &l.drops.items[j];
                const q = 1 - m.length(d.at - o.at) / k.h;
                if (q <= 0) continue;
                sum += (o.speed - d.speed) * splat(q);
                share += q;
            }
            l.moves.items[i] = d.speed + sum * splat(hold / share);
        }
    }

    fn finish(n: *const Now, _: usize, from: usize, to: usize) void {
        for (n.l.drops.items[from..to], n.l.moves.items[from..to]) |*d, v| d.speed = v;
    }
};
