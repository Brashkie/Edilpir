//! Física: telas, cuerpos rígidos y obstáculos que chocan entre sí.
//!
//! Cada fotograma se divide en pasos muy cortos. En cada uno todo avanza por su
//! cuenta y después se corrigen las posiciones hasta que se cumplen las
//! restricciones: hilos que no se estiran, cuerpos que no se atraviesan. La velocidad
//! sale de lo que cada cosa se ha movido de verdad (dinámica basada en posiciones,
//! XPBD). Es estable aunque los pasos sean pocos.
//!
//! Todo está en el mundo, en metros, kilos y segundos. Se reparte entre varios hilos en
//! grupos de cosas que no se tocan entre sí, que no dependen de cuántos hilos hay ni de
//! cuál llega antes: el mismo comienzo da siempre el mismo resultado, bit a bit.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("math.zig");
const collide = @import("collide.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const Shape = collide.Shape;
const Liquid = @import("liquid.zig").Liquid;
const V = m.V;
const P = m.P;
const dot = m.dot;
const cross = m.cross;
const splat = m.splat;
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged;

pub const Kind = enum(u32) {
    none,
    cloth,
    solid,
    wall,
    /// Un cuerpo rígido que no se mueve hasta que algo le da o se queda sin apoyo. Por
    /// dentro es `solid`, dormido y con `held`.
    held,
    /// Llena su malla de gotas. Véase `liquid.zig`.
    liquid,
};

pub const Body = extern struct {
    kind: Kind,
    /// Kilos de un cuerpo; en una tela, los de cada metro cuadrado.
    weight: f32,
    friction: f32,
    /// De 0, no rebota, a 1.
    bounce: f32,
    /// De la tela, de 0 a 1.
    stretch: f32,
    bend: f32,
    /// Cuánto la empuja el aire.
    air: f32,
    /// Distancia que guarda con los demás.
    gap: f32,
    /// Volumen que conserva una tela cerrada, respecto al inicial. 0 si está hueca.
    pressure: f32,

    fn clean(b: Body) Body {
        var c = b;
        inline for (.{ "friction", "stretch", "bend", "air", "gap", "pressure", "bounce" }) |f| {
            const top: f32 = if (f[0] == 'a' or f[0] == 'p') 10 else 1;
            const v = @field(b, f);
            @field(c, f) = if (std.math.isFinite(v)) std.math.clamp(v, 0, top) else 0;
        }
        c.weight = if (std.math.isFinite(b.weight)) std.math.clamp(b.weight, 1e-3, 1e6) else 1;
        return c;
    }
};

pub const Settings = extern struct {
    gravity: P,
    wind: P,
    /// Duración de un fotograma.
    frame: f32,
    /// Pasos por fotograma.
    steps: u32,
};

/// A qué velocidad hay que darle a lo que aguanta para soltarlo, en metros por segundo.
const hard = 0.8;
/// Más despacio, en metros por segundo, algo apoyado no resbala: se arrastra por error.
const creep = 0.15;
/// Cada cuántos pasos se vuelven a buscar los choques.
const every = 5;
const Q = @Vector(4, f32);
/// Puntos que se miran a la vez.
const lanes = collide.lanes;
const F = @Vector(lanes, f32);

pub fn turned(q: Q, v: V) V {
    const u: V = .{ q[0], q[1], q[2] };
    return v + splat(2) * cross(u, cross(u, v) + splat(q[3]) * v);
}

pub fn undone(q: Q, v: V) V {
    return turned(.{ -q[0], -q[1], -q[2], q[3] }, v);
}

/// Gira un poco: `v` son radianes alrededor de cada eje.
fn nudged(q: Q, v: V) Q {
    const u: V = .{ q[0], q[1], q[2] };
    const w = splat(0.5) * (splat(q[3]) * v + cross(v, u));
    const n: Q = .{ q[0] + w[0], q[1] + w[1], q[2] + w[2], q[3] - 0.5 * dot(v, u) };
    return n / @as(Q, @splat(@sqrt(@reduce(.Add, n * n))));
}

/// Matriz simétrica: xx, yy, zz, xy, yz, zx.
const Tensor = [6]f32;

fn applied(t: Tensor, v: V) V {
    return .{
        t[0] * v[0] + t[3] * v[1] + t[5] * v[2],
        t[3] * v[0] + t[1] * v[1] + t[4] * v[2],
        t[5] * v[0] + t[4] * v[1] + t[2] * v[2],
    };
}

fn inverted(t: Tensor) ?Tensor {
    const columns: m.Affine = .{ .{ t[0], t[3], t[5] }, .{ t[3], t[1], t[4] }, .{ t[5], t[4], t[2] }, .{ 0, 0, 0 } };
    var out: m.Affine = undefined;
    if (!m.inverse(&columns, &out)) return null;
    return .{ out[0][0], out[1][1], out[2][2], out[0][1], out[1][2], out[2][0] };
}

/// Punto fijo de un triángulo.
const Sample = struct { triangle: u32, parts: V };

/// Cuerpo rígido u obstáculo.
pub const Collider = struct {
    body: Body,
    /// De un cuerpo rígido, alrededor de su centro y sin girar; de un obstáculo, en
    /// el mundo.
    shape: Shape,
    samples: []Sample,
    /// Sitio de cada muestra respecto a los ejes de `shape`.
    spots: []V,
    /// Lo mismo, de ocho en ocho. Lo que sobra al final está en el infinito.
    broad: [][3]F = &.{},
    radius: f32,

    // Solo de los rígidos.
    inverse_mass: f32 = 0,
    inverse_inertia: Tensor = @splat(0),
    at: V = m.zero,
    turn: Q = .{ 0, 0, 0, 1 },
    speed: V = m.zero,
    spin: V = m.zero,
    last_at: V = m.zero,
    last_turn: Q = .{ 0, 0, 0, 1 },
    old_speed: V = m.zero,
    old_spin: V = m.zero,
    start: V = m.zero,
    calm: f32 = 0,
    asleep: bool = false,
    /// Aguanta en el aire hasta que le dan.
    held: bool = false,
    /// Había algo debajo al empezar.
    propped: bool = false,
    safe: struct { at: V, turn: Q } = .{ .at = m.zero, .turn = .{ 0, 0, 0, 1 } },

    // Solo de los obstáculos: dónde están los puntos al empezar y acabar el fotograma.
    from: []V = &.{},
    to: []V = &.{},
    moving: bool = false,
    /// Lo más deprisa que se mueve su superficie, al buscar los choques.
    rush: f32 = 0,

    low: V = m.zero,
    high: V = m.zero,

    /// Guarda dónde están las muestras.
    fn spread(c: *Collider) void {
        for (c.samples, c.spots) |s, *spot| spot.* = c.shape.blend(s.triangle, s.parts);
        c.widen();
    }
    fn widen(c: *Collider) void {
        for (c.broad, 0..) |*b, i| {
            var axes: [3][lanes]f32 = @splat(@splat(std.math.inf(f32)));
            for (c.spots[i * lanes ..][0..@min(lanes, c.spots.len - i * lanes)], 0..) |p, k| for (0..3) |axis| {
                axes[axis][k] = p[axis];
            };
            b.* = .{ axes[0], axes[1], axes[2] };
        }
    }

    pub fn solid(c: *const Collider) bool {
        return c.body.kind == .solid;
    }
    pub fn free(c: *const Collider) bool {
        return c.solid() and !c.asleep;
    }
    /// Si va contra `c` lo bastante deprisa para soltarlo.
    fn strikes(o: *const Collider, c: *const Collider) bool {
        if (o.moving) return o.rush > hard;
        if (!o.free()) return false;
        const middle = (c.low + c.high) * splat(0.5);
        const way = m.normalize(@min(@max(o.at, c.low), c.high) - o.at);
        const straight = if (dot(way, way) > 0) way else m.normalize(middle - o.at);
        return dot(o.speed, straight) > hard;
    }
    /// Lo más deprisa que va alguno de sus puntos.
    fn pace(c: *const Collider) f32 {
        return m.length(c.speed) + m.length(c.spin) * c.radius;
    }
    fn weightless(c: *const Collider, arm: V, n: V) f32 {
        if (!c.free()) return 0;
        const r = undone(c.turn, cross(arm, n));
        return c.inverse_mass + dot(r, applied(c.inverse_inertia, r));
    }
    pub fn wake(c: *Collider) void {
        c.asleep = false;
        c.held = false;
        c.calm = 0;
    }
    fn push(c: *Collider, arm: V, p: V) void {
        if (!c.free()) return;
        c.at += p * splat(c.inverse_mass);
        c.turn = nudged(c.turn, turned(c.turn, applied(c.inverse_inertia, undone(c.turn, cross(arm, p)))));
    }
    fn kick(c: *Collider, arm: V, p: V) void {
        if (!c.free()) return;
        c.speed += p * splat(c.inverse_mass);
        c.spin += c.twist(cross(arm, p));
    }
    /// El giro que da un empujón.
    pub fn twist(c: *const Collider, p: V) V {
        return turned(c.turn, applied(c.inverse_inertia, undone(c.turn, p)));
    }
};

/// Dos partículas que quieren estar a una distancia.
const Link = struct { a: u32, b: u32, length: f32, give: f32 };

const Cloth = struct {
    body: Body,
    first: u32,
    count: u32,
    triangles: Batch([3]u32),
    /// Si está cerrada y tiene presión.
    volume: f32,
    /// Distancia que guarda consigo misma.
    own_gap: f32,
    low: V = m.zero,
    high: V = m.zero,
};

/// Uno de los dos lados de un choque.
const Side = struct {
    who: enum { particle, collider } = .collider,
    index: u32 = 0,
    /// De un cuerpo rígido, en sus ejes; de un obstáculo, en el mundo al detectarlo.
    spot: V = m.zero,
    /// De un punto de un obstáculo.
    speed: V = m.zero,
};

const Contact = struct {
    a: Side,
    b: Side,
    /// Hacia `a`, en los ejes de `b` si es rígido.
    normal: V,
    gap: f32,
    friction: f32,
    bounce: f32,
    /// Cuánto se han empujado en este paso.
    force: f32 = 0,
    /// Si se habrían tocado de no corregirlo.
    touching: bool = false,
    /// Velocidad con la que deben separarse, e impulso que ya se ha dado.
    goal: f32 = 0,
    given: f32 = 0,
    /// Lo que ha frenado ya el rozamiento.
    rubbed: f32 = 0,
};

/// Lo que no cambia de un choque entre cuerpos mientras se reparten las velocidades, que
/// son muchas vueltas: sale una vez por paso.
const Row = struct {
    normal: V,
    /// Brazos desde cada centro, su giro sobre la normal y lo que gira cada uno al
    /// empujarlo.
    arm: [2]V,
    lever: [2]V,
    twist: [2]V,
    /// Velocidad de los obstáculos, que no cambia.
    drift: V,
    /// Inverso de lo que se dejan mover.
    stiff: f32,
    goal: f32,
    given: f32,
    rubbed: f32,
    friction: f32,
};

/// Lo que cambia de un cuerpo mientras tanto, y lo que se deja mover.
const Motion = struct {
    speed: V,
    spin: V,
    /// Columnas de la inversa de la inercia, ya girada. Todo cero si no se mueve.
    ease: [3]V,
    light: f32,

    fn twist(o: *const Motion, v: V) V {
        return o.ease[0] * splat(v[0]) + o.ease[1] * splat(v[1]) + o.ease[2] * splat(v[2]);
    }
};

const Pair = struct { a: u32, b: u32, gap: f32 };

/// Los choques seguidos de una lista que son entre los mismos dos.
const Patch = struct {
    a: u32,
    b: u32,
    first: u32,
    count: u32,
    /// Qué puesto tiene entre los choques de cada uno de los dos.
    turns: [2]u32 = undefined,
    /// Cuántos se tocan de verdad en este paso.
    rows: u32 = 0,
};

/// Lado que no se mueve por mucho que lo empujen.
const nobody = std.math.maxInt(u32);

/// Cosas que mueven cada una unas pocas partículas o cuerpos, en grupos en los que
/// ninguna mueve lo mismo que otra: cada grupo se puede hacer a la vez.
fn Batch(comptime T: type) type {
    return struct {
        items: List(T) = .{},
        spare: List(T) = .{},
        tones: List(u32) = .{},
        /// Dónde acaba cada grupo.
        ends: List(u32) = .{},
        /// En el último grupo está lo que no cabía en los demás: se hace uno a uno.
        crowded: bool = false,

        const Self = @This();

        fn touched(t: T) if (T == [3]u32) [3]u32 else [2]u32 {
            return if (T == [3]u32) t else .{ t.a, t.b };
        }

        /// `few`: los menos grupos posibles, en cualquier orden. `same`: el resultado es
        /// el mismo que haciéndolo todo de uno en uno, en el orden en que estaba. Una
        /// torre lo necesita, para que el peso llegue de un extremo a otro cada vez.
        /// `used` tiene sitio para todo lo que se puede mover.
        fn arrange(b: *Self, a: Allocator, used: []u64, comptime way: enum { few, same }) Allocator.Error!void {
            const all = b.items.items;
            const most = 64;
            try b.spare.resize(a, all.len);
            try b.tones.resize(a, all.len);
            for (all) |t| for (touched(t)) |v| if (v != nobody) {
                used[v] = 0;
            };
            b.ends.clearRetainingCapacity();
            for (all, b.tones.items) |t, *tone| {
                // Los grupos ya usados, uno por bit, o el primero que queda libre.
                var before: u64 = 0;
                for (touched(t)) |v| if (v != nobody) {
                    before = if (way == .few) before | used[v] else @max(before, used[v]);
                };
                tone.* = if (way == .few) @min(@ctz(~before), most - 1) else @intCast(before);
                for (touched(t)) |v| if (v != nobody) {
                    if (way == .few) used[v] |= @as(u64, 1) << @intCast(tone.*) else used[v] = tone.* + 1;
                };
                while (b.ends.items.len <= tone.*) try b.ends.append(a, 0);
                b.ends.items[tone.*] += 1;
            }
            b.crowded = way == .few and b.ends.items.len == most;
            // De cuántos hay a dónde empiezan; al colocarlos queda dónde acaban.
            var sum: u32 = 0;
            for (b.ends.items) |*end| {
                const n = end.*;
                end.* = sum;
                sum += n;
            }
            for (all, b.tones.items) |t, tone| {
                b.spare.items[b.ends.items[tone]] = t;
                b.ends.items[tone] += 1;
            }
            std.mem.swap(List(T), &b.items, &b.spare);
        }

        /// Pasa por todo, grupo a grupo. `body(context, carril, cosas, hacia atrás)`.
        fn sweep(b: *const Self, pool: ?*tasks.Pool, grain: usize, backwards: bool, context: anytype, comptime body: fn (@TypeOf(context), usize, []const T, bool) void) void {
            const Part = struct {
                context: @TypeOf(context),
                items: []const T,
                backwards: bool,
                fn part(p: @This(), lane: usize, from: usize, to: usize) void {
                    body(p.context, lane, p.items[from..to], p.backwards);
                }
            };
            const ends = b.ends.items;
            for (0..ends.len) |i| {
                const g = if (backwards) ends.len - 1 - i else i;
                const items = b.items.items[if (g == 0) 0 else ends[g - 1]..ends[g]];
                if (b.crowded and g == ends.len - 1) {
                    body(context, 0, items, backwards);
                } else {
                    tasks.split(pool, items.len, grain, Part{ .context = context, .items = items, .backwards = backwards }, Part.part);
                }
            }
        }
    };
}

/// Donde deja lo suyo cada trozo de un reparto. Después se junta en orden.
const Lane = struct {
    contacts: List(Contact) = .{},
    scratch: List(Contact) = .{},
    /// De cada uno de `scratch`: dónde está, a qué distancia y hacia qué lado empuja.
    seen: List(struct { at: V, distance: f32, group: usize }) = .{},
    pairs: List(Pair) = .{},
    patches: List(Patch) = .{},
    sum: f32 = 0,
    failed: bool = false,

    fn deinit(l: *Lane) void {
        inline for (.{ "contacts", "scratch", "seen", "pairs", "patches" }) |f| @field(l, f).deinit(memory.a);
    }
};

const Entry = union(enum) { cloth: u32, collider: u32, liquid: u32 };

pub const World = struct {
    arena: std.heap.ArenaAllocator,
    settings: Settings,
    pool: ?*tasks.Pool = null,
    entries: List(Entry) = .{},
    colliders: List(Collider) = .{},
    cloths: List(Cloth) = .{},
    time: f32 = 0,
    /// Hay cuerpos que aguantan y aún no se ha mirado en qué se apoyan.
    unproven: bool = false,

    // Partículas de todas las telas.
    at: List(V) = .{},
    last: List(V) = .{},
    speed: List(V) = .{},
    /// Inversa de la masa; 0 si está fija.
    light: List(f32) = .{},
    start: List(V) = .{},
    /// Dónde están las fijas al empezar y acabar el fotograma.
    from: List(V) = .{},
    to: List(V) = .{},
    safe: List(V) = .{},
    owner: List(u32) = .{},

    /// Hilos de todas las telas.
    links: Batch(Link) = .{},
    contacts: List(Contact) = .{},
    /// Los choques entre cuerpos, y los de las partículas.
    solids: Batch(Patch) = .{},
    drapes: Batch(Patch) = .{},
    /// Partículas que se rozan.
    pairs: Batch(Pair) = .{},
    lanes: [tasks.most_parts]Lane = @splat(.{}),
    /// Parejas de cuerpos que pueden tocarse.
    close: List(Close) = .{},
    queue: List(Reach) = .{},
    near: List(u64) = .{},
    used: List(u64) = .{},
    heads: List(u32) = .{},
    next: List(u32) = .{},
    /// Hacia dónde crece el volumen con cada partícula.
    gradient: List(V) = .{},
    liquid: ?Liquid = null,
    rows: List(Row) = .{},
    motions: List(Motion) = .{},
    /// Cuántas parejas tiene cada cuerpo, y cuántas de ellas ya se han hecho.
    shares: List(u32) = .{},
    done: List(std.atomic.Value(u32)) = .{},

    const Close = struct { a: u32, b: u32, reach: f32 };
    /// Hasta dónde puede llegar un cuerpo antes de volver a mirar.
    const Reach = struct { low: V, high: V, index: u32, solid: bool };

    fn step(w: *const World) f32 {
        return w.settings.frame / @as(f32, @floatFromInt(w.settings.steps));
    }

    // -------------------------------------------------------------- montaje

    fn add(w: *World, wanted: Body, positions: []const P, triangles: []const [3]u32, pins: []const u32) Allocator.Error!bool {
        const a = w.arena.allocator();
        if (positions.len == 0 or triangles.len == 0) return false;
        var body = wanted;
        if (body.kind == .held) body.kind = .solid;
        if (body.kind == .cloth) return w.addCloth(body, positions, triangles, pins);
        if (body.kind == .liquid) {
            if (w.liquid == null) w.liquid = .{ .a = a };
            const l = &w.liquid.?;
            if (!try l.add(positions, triangles, body)) return false;
            try w.entries.append(a, .{ .liquid = @intCast(l.sources.items.len - 1) });
            return true;
        }
        const shape = try Shape.init(a, positions, triangles);
        if (shape.triangles.len == 0) return false;
        var c: Collider = .{ .body = body, .shape = shape, .samples = &.{}, .spots = &.{}, .radius = 0 };
        c.samples = try sampled(a, &shape);
        c.spots = try a.alloc(V, c.samples.len);
        c.broad = try a.alloc([3]F, (c.samples.len + lanes - 1) / lanes);
        c.spread();
        if (body.kind == .solid) {
            if (!balance(&c)) return false;
            c.held = wanted.kind == .held;
            c.asleep = c.held;
            w.unproven = w.unproven or c.held;
        } else {
            c.radius = m.length(shape.high - shape.low) * 0.5;
            c.from = try a.dupe(V, shape.points);
            c.to = try a.dupe(V, shape.points);
        }
        try w.entries.append(a, .{ .collider = @intCast(w.colliders.items.len) });
        try w.colliders.append(a, c);
        return true;
    }

    fn addCloth(w: *World, body: Body, positions: []const P, triangles: []const [3]u32, pins: []const u32) Allocator.Error!bool {
        const a = w.arena.allocator();
        const first: u32 = @intCast(w.at.items.len);
        const own = try a.alloc([3]u32, triangles.len);
        const mass = try a.alloc(f32, positions.len);
        @memset(mass, 0);
        for (triangles, own) |t, *o| {
            for (t, o) |v, *x| x.* = v + first;
            const p: V = positions[t[0]];
            const area = 0.5 * m.length(cross(@as(V, positions[t[1]]) - p, @as(V, positions[t[2]]) - p));
            for (t) |v| mass[v] += area * body.weight / 3;
        }
        // Un vértice casi sin superficie saldría disparado.
        var whole: f32 = 0;
        for (mass) |x| whole += x;
        const least = @max(whole / @as(f32, @floatFromInt(mass.len)) * 0.1, 1e-9);
        for (positions, mass) |p, x| {
            const v: V = p;
            inline for (.{ "at", "last", "start", "from", "to", "safe" }) |f| try @field(w, f).append(a, v);
            try w.speed.append(a, m.zero);
            try w.light.append(a, 1 / @max(x, least));
            try w.owner.append(a, @intCast(w.cloths.items.len));
        }
        for (pins) |v| if (v < positions.len) {
            w.light.items[first + v] = 0;
        };

        // Un hilo por arista y otro entre las puntas de cada dos caras que la comparten.
        var sides: std.AutoHashMapUnmanaged([2]u32, u32) = .{};
        defer sides.deinit(a);
        const known_links = w.links.items.items.len;
        errdefer w.links.items.shrinkRetainingCapacity(known_links);
        var edge: f64 = 0;
        const give = body.stretch * body.stretch * 0.1;
        for (own) |t| for (0..3) |k| {
            const x = t[k];
            const y = t[(k + 1) % 3];
            const tip = t[(k + 2) % 3];
            const known = try sides.getOrPut(a, .{ @min(x, y), @max(x, y) });
            if (known.found_existing) {
                if (body.bend > 0 and known.value_ptr.* != tip) {
                    const stiff: f32 = if (body.bend >= 0.99) 0 else std.math.pow(f32, 10, -7.5 * body.bend);
                    try w.links.items.append(a, w.link(known.value_ptr.*, tip, stiff));
                }
                continue;
            }
            known.value_ptr.* = tip;
            try w.links.items.append(a, w.link(x, y, give));
            edge += w.links.items.getLast().length;
        };
        const mean: f32 = @floatCast(edge / @as(f64, @floatFromInt(@max(sides.count(), 1))));
        var cloth: Cloth = .{
            .body = body,
            .first = first,
            .count = @intCast(positions.len),
            .triangles = .{ .items = .fromOwnedSlice(own) },
            .volume = 0,
            .own_gap = 0.7 * mean,
        };
        var closed = true;
        var directed: std.AutoHashMapUnmanaged([2]u32, void) = .{};
        defer directed.deinit(a);
        for (own) |t| for (0..3) |k| try directed.put(a, .{ t[k], t[(k + 1) % 3] }, {});
        for (own) |t| for (0..3) |k| {
            closed = closed and directed.contains(.{ t[(k + 1) % 3], t[k] });
        };
        if (closed and body.pressure > 0) cloth.volume = w.volumeOf(&cloth);
        try w.used.resize(a, w.at.items.len);
        try cloth.triangles.arrange(a, w.used.items, .few);
        try w.entries.append(a, .{ .cloth = @intCast(w.cloths.items.len) });
        try w.cloths.append(a, cloth);
        return true;
    }

    fn link(w: *const World, a: u32, b: u32, give: f32) Link {
        return .{ .a = a, .b = b, .length = m.length(w.at.items[a] - w.at.items[b]), .give = give };
    }

    fn volumeOf(w: *const World, c: *const Cloth) f32 {
        const o = w.at.items[c.first];
        var sum: f32 = 0;
        for (c.triangles.items.items) |t| sum += dot(w.at.items[t[0]] - o, cross(w.at.items[t[1]] - o, w.at.items[t[2]] - o));
        return sum / 6;
    }

    // -------------------------------------------------------------- choques

    /// Busca todo lo que puede tocarse en los próximos pasos.
    fn detect(w: *World, share: f32) Allocator.Error!void {
        const a = w.arena.allocator();
        const span = w.step() * every;
        const fall = m.length(@as(V, w.settings.gravity)) * span;
        w.contacts.clearRetainingCapacity();
        w.solids.items.clearRetainingCapacity();
        w.drapes.items.clearRetainingCapacity();
        w.close.clearRetainingCapacity();
        for (w.colliders.items) |*c| {
            if (c.solid()) {
                // Caja de la caja girada.
                const middle = (c.shape.low + c.shape.high) * splat(0.5);
                const half = (c.shape.high - c.shape.low) * splat(0.5);
                const center = c.at + turned(c.turn, middle);
                const reach = @abs(turned(c.turn, .{ half[0], 0, 0 })) + @abs(turned(c.turn, .{ 0, half[1], 0 })) + @abs(turned(c.turn, .{ 0, 0, half[2] }));
                c.low = center - reach;
                c.high = center + reach;
            } else {
                if (c.moving) {
                    for (c.shape.points, c.from, c.to) |*p, x, y| p.* = x + (y - x) * splat(share);
                    c.shape.refit();
                    c.spread();
                }
                c.low = c.shape.low;
                c.high = c.shape.high;
            }
            c.rush = c.pace() + w.wallPace(c);
        }
        const all = w.colliders.items;
        if (w.unproven) {
            for (all) |*c| if (c.held) {
                c.propped = w.rests(c);
            };
            w.unproven = false;
        }
        var woken = false;
        for (try w.candidates(span, fall)) |both| {
            const i: u32 = @intCast(both >> 32);
            const j: u32 = @truncate(both);
            const x = &all[i];
            const y = &all[j];
            if (!x.free() and !y.free() and !x.moving and !y.moving) continue;
            const reach = x.body.gap + y.body.gap + (x.rush + y.rush + 2 * fall) * span * 1.5 + 0.02 * @min(x.radius, y.radius);
            if (!meet(x.low, x.high, y.low, y.high, reach)) continue;
            // Lo que duerme se despierta si algo se le acerca deprisa.
            const lively = 4 * fall;
            if (x.asleep and if (x.held) y.strikes(x) else y.pace() > lively or y.moving) {
                woken = woken or x.held;
                x.wake();
            }
            if (y.asleep and if (y.held) x.strikes(y) else x.pace() > lively or x.moving) {
                woken = woken or y.held;
                y.wake();
            }
            if (!x.free() and !y.free()) continue;
            try w.close.append(a, .{ .a = i, .b = j, .reach = reach });
        }
        // Al caer uno pueden quedarse sin apoyo los de encima, y así hasta arriba.
        while (woken) {
            woken = false;
            for (all) |*c| if (c.held and c.propped and !w.rests(c)) {
                c.wake();
                woken = true;
            };
        }
        tasks.split(w.pool, w.close.items.len, 2, w, probeAll);
        try w.gather(&w.solids);

        for (w.cloths.items) |*c| {
            c.low = splat(std.math.inf(f32));
            c.high = splat(-std.math.inf(f32));
            var fast: f32 = 0;
            const last = c.first + c.count;
            for (w.at.items[c.first..last], w.speed.items[c.first..last]) |p, v| {
                c.low = @min(c.low, p);
                c.high = @max(c.high, p);
                fast = @max(fast, dot(v, v));
            }
            const near: Near = .{ .w = w, .cloth = c, .fast = @sqrt(fast), .fall = fall, .span = span };
            tasks.split(w.pool, c.count, 128, near, Near.part);
            try w.gather(&w.drapes);
        }
        try w.used.resize(a, w.at.items.len + all.len);
        // Ahora ya se sabe quién ha despertado.
        for (w.solids.items.items) |*p| {
            const c = &w.contacts.items[p.first];
            p.a = w.node(c.a);
            p.b = w.node(c.b);
        }
        try w.solids.arrange(a, w.used.items, .same);
        try w.shares.resize(a, all.len);
        try w.done.resize(a, all.len);
        try w.motions.resize(a, all.len);
        try w.rows.resize(a, w.contacts.items.len);
        @memset(w.shares.items, 0);
        const first = w.at.items.len;
        for (w.solids.items.items) |*p| for ([2]u32{ p.a, p.b }, &p.turns) |v, *turn| if (v != nobody) {
            turn.* = w.shares.items[v - first];
            w.shares.items[v - first] += 1;
        };
        try w.drapes.arrange(a, w.used.items, .same);
        try w.neighbors(span, fall);
    }

    /// Parejas de cuerpos con las cajas cerca, en orden. Se recorren por el eje en el que
    /// están más repartidos, y cada uno solo se compara con los que empiezan antes de que
    /// él acabe: con miles, todos contra todos es lo que más tarda.
    fn candidates(w: *World, span: f32, fall: f32) Allocator.Error![]const u64 {
        const a = w.arena.allocator();
        const all = w.colliders.items;
        w.queue.clearRetainingCapacity();
        w.near.clearRetainingCapacity();
        var low = splat(std.math.inf(f32));
        var high = splat(-std.math.inf(f32));
        for (all) |*c| if (c.solid()) {
            low = @min(low, c.at);
            high = @max(high, c.at);
        };
        const wide = high - low;
        const axis: usize = if (wide[0] >= wide[1] and wide[0] >= wide[2]) 0 else if (wide[2] >= wide[1]) 2 else 1;
        for (all, 0..) |*c, i| {
            // La suma de los dos es al menos lo que puede acercarse la pareja.
            const reach = splat((c.body.gap + (c.rush + fall) * span * 1.5 + 0.01 * c.radius) * 1.001 + 1e-6);
            const own: Reach = .{ .low = c.low - reach, .high = c.high + reach, .index = @intCast(i), .solid = c.solid() };
            try w.queue.append(a, own);
        }
        const queue = w.queue.items;
        const by: struct { axis: usize } = .{ .axis = axis };
        std.sort.pdq(Reach, queue, by, struct {
            fn less(o: @TypeOf(by), x: Reach, y: Reach) bool {
                return x.low[o.axis] < y.low[o.axis] or (x.low[o.axis] == y.low[o.axis] and x.index < y.index);
            }
        }.less);
        for (queue, 0..) |*x, i| for (queue[i + 1 ..]) |*y| {
            if (y.low[axis] > x.high[axis]) break;
            if (!(x.solid or y.solid) or !@reduce(.And, x.low <= y.high) or !@reduce(.And, y.low <= x.high)) continue;
            try w.near.append(a, @as(u64, @min(x.index, y.index)) << 32 | @max(x.index, y.index));
        };
        std.sort.pdq(u64, w.near.items, {}, std.sort.asc(u64));
        return w.near.items;
    }

    /// Si debajo de un cuerpo hay algo quieto que lo aguanta.
    fn rests(w: *const World, c: *const Collider) bool {
        const near = c.radius * 0.05 + 0.01;
        for (w.colliders.items) |*o| {
            if (o == c or o.free() or !meet(c.low, c.high, o.low, o.high, near)) continue;
            const top = if (o.solid()) (o.low[1] + o.high[1]) * 0.5 else o.high[1];
            // De lado no aguanta: tiene que estar más abajo, y debajo de él.
            const middle = (c.low + c.high) * splat(0.5);
            if (top > middle[1] - (c.high[1] - c.low[1]) * 0.25) continue;
            const wide = @min(c.high, o.high) - @max(c.low, o.low);
            if (wide[0] > 0 and wide[2] > 0 or !o.solid()) return true;
        }
        return false;
    }

    /// Junta lo que ha encontrado cada trozo, y despierta lo que se ha tocado.
    fn gather(w: *World, into: *Batch(Patch)) Allocator.Error!void {
        const a = w.arena.allocator();
        for (&w.lanes) |*lane| {
            if (lane.failed) return error.OutOfMemory;
            const first: u32 = @intCast(w.contacts.items.len);
            try w.contacts.appendSlice(a, lane.contacts.items);
            for (lane.patches.items) |p| {
                const c = &w.contacts.items[first + p.first];
                const b = &w.colliders.items[c.b.index];
                if (c.a.who == .particle and b.asleep) b.wake();
                try into.items.append(a, .{ .a = w.node(c.a), .b = w.node(c.b), .first = first + p.first, .count = p.count });
            }
            lane.contacts.clearRetainingCapacity();
            lane.patches.clearRetainingCapacity();
        }
    }

    /// Número de lo que mueve un lado de un choque.
    fn node(w: *const World, s: Side) u32 {
        if (s.who == .particle) return s.index;
        return if (w.colliders.items[s.index].free()) @intCast(w.at.items.len + s.index) else nobody;
    }

    fn probeAll(w: *World, i: usize, from: usize, to: usize) void {
        const lane = &w.lanes[i];
        for (w.close.items[from..to]) |p| {
            const first = lane.contacts.items.len;
            w.probePair(lane, p) catch {
                lane.failed = true;
                return;
            };
            const count = lane.contacts.items.len - first;
            if (count > 0) lane.patches.append(memory.a, .{ .a = 0, .b = 0, .first = @intCast(first), .count = @intCast(count) }) catch {
                lane.failed = true;
            };
        }
    }

    fn probePair(w: *const World, lane: *Lane, p: Close) Allocator.Error!void {
        lane.scratch.clearRetainingCapacity();
        try w.probe(lane, p.a, p.b, p.reach);
        try w.probe(lane, p.b, p.a, p.reach);
        try w.reduce(lane, @min(w.colliders.items[p.a].radius, w.colliders.items[p.b].radius));
    }

    /// Las partículas de una tela contra los cuerpos y obstáculos que tiene cerca.
    const Near = struct {
        w: *World,
        cloth: *const Cloth,
        fast: f32,
        fall: f32,
        span: f32,

        fn part(n: Near, i: usize, from: usize, to: usize) void {
            n.search(&n.w.lanes[i], n.cloth.first + from, n.cloth.first + to) catch {
                n.w.lanes[i].failed = true;
            };
        }

        fn search(n: Near, lane: *Lane, from: usize, to: usize) Allocator.Error!void {
            const w = n.w;
            const c = n.cloth;
            for (w.colliders.items, 0..) |*b, j| {
                const gap = c.body.gap + b.body.gap;
                if (!meet(c.low, c.high, b.low, b.high, gap + (n.fast + b.rush + n.fall) * n.span * 1.5)) continue;
                for (from..to) |p| {
                    if (w.light.items[p] == 0) continue;
                    const at = w.at.items[p];
                    const reach = gap * 1.5 + (m.length(w.speed.items[p]) + b.rush + n.fall) * n.span * 1.5;
                    if (!meet(at, at, b.low, b.high, reach)) continue;
                    var contact = w.meeting(at, at, @intCast(j), reach) orelse continue;
                    contact.a = .{ .who = .particle, .index = @intCast(p) };
                    contact.gap = gap;
                    contact.friction = @sqrt(c.body.friction * b.body.friction);
                    contact.bounce = 0;
                    try lane.patches.append(memory.a, .{ .a = 0, .b = 0, .first = @intCast(lane.contacts.items.len), .count = 1 });
                    try lane.contacts.append(memory.a, contact);
                }
            }
        }
    };

    /// Lo más deprisa que se mueve un obstáculo, más o menos: lo que lo hacen los
    /// extremos de sus muestras.
    fn wallPace(w: *const World, c: *const Collider) f32 {
        if (!c.moving) return 0;
        var most: f32 = 0;
        for (c.samples) |s| most = @max(most, m.length(w.wallSpeed(c, s.triangle, s.parts)));
        return most;
    }

    pub fn wallSpeed(w: *const World, c: *const Collider, i: u32, parts: V) V {
        if (!c.moving) return m.zero;
        var sum = m.zero;
        for (c.shape.triangles[i], 0..) |v, k| sum += (c.to[v] - c.from[v]) * splat(parts[k]);
        return sum / splat(w.settings.frame);
    }

    /// El plano de `b` que tiene delante un punto del mundo.
    fn meeting(w: *const World, p: V, from: V, b: u32, reach: f32) ?Contact {
        const c = &w.colliders.items[b];
        var out: Contact = .{ .a = .{}, .b = .{ .index = b }, .normal = undefined, .gap = 0, .friction = 0, .bounce = 0 };
        if (c.solid()) {
            const t = c.shape.touch(undone(c.turn, p - c.at), undone(c.turn, from - c.at), reach) orelse return null;
            out.b.spot = t.at;
            out.normal = t.normal;
        } else {
            const t = c.shape.touch(p, from, reach) orelse return null;
            out.b.spot = t.at;
            out.b.speed = w.wallSpeed(c, t.triangle, t.parts);
            out.normal = t.normal;
        }
        return out;
    }

    /// Las muestras de `a` contra la superficie de `b`.
    fn probe(w: *const World, lane: *Lane, a: u32, b: u32, reach: f32) Allocator.Error!void {
        const x = &w.colliders.items[a];
        const y = &w.colliders.items[b];
        const from = if (x.solid()) x.at else (x.low + x.high) * splat(0.5);
        // Primero, de ocho en ocho, cuáles caen en la caja de `b` puesta en sus ejes: son
        // muy pocos, y mirar la superficie cuesta mucho más.
        var axes: [3]V = undefined;
        for (&axes, 0..) |*axis, k| {
            var unit = m.zero;
            unit[k] = 1;
            axis.* = undone(y.turn, turned(x.turn, unit));
        }
        const offset = undone(y.turn, x.at - y.at);
        const back = undone(y.turn, from - y.at);
        const slack = splat(reach * 1.001 + 1e-5 * (x.radius + y.radius + @reduce(.Max, @abs(offset))));
        const low = y.shape.low - slack;
        const high = y.shape.high + slack;
        var caught: Caught = .{};
        for (x.broad, 0..) |*spots, i| {
            var inside: @Vector(lanes, bool) = @splat(true);
            var place: [3][lanes]f32 = undefined;
            inline for (0..3) |k| {
                const at = spots[0] * @as(F, @splat(axes[0][k])) + spots[1] * @as(F, @splat(axes[1][k])) + spots[2] * @as(F, @splat(axes[2][k])) + @as(F, @splat(offset[k]));
                inside = @select(bool, at >= @as(F, @splat(low[k])), inside, @as(@Vector(lanes, bool), @splat(false)));
                inside = @select(bool, at <= @as(F, @splat(high[k])), inside, @as(@Vector(lanes, bool), @splat(false)));
                place[k] = at;
            }
            var left: u8 = @bitCast(inside);
            while (left != 0) : (left &= left - 1) {
                const k = @ctz(left);
                for (&caught.at, place) |*to, axis| to[caught.count] = axis[k];
                caught.spots[caught.count] = @intCast(i * lanes + k);
                caught.count += 1;
                if (caught.count == lanes) try w.press(lane, &caught, a, b, back, reach);
            }
        }
        if (caught.count > 0) try w.press(lane, &caught, a, b, back, reach);
    }
    /// Muestras que hay que mirar contra una superficie, en los ejes de esta.
    const Caught = struct { at: [3][lanes]f32 = @splat(@splat(0)), spots: [lanes]u32 = undefined, count: usize = 0 };

    fn press(w: *const World, lane: *Lane, caught: *Caught, a: u32, b: u32, from: V, reach: f32) Allocator.Error!void {
        const x = &w.colliders.items[a];
        const y = &w.colliders.items[b];
        var wanted: @Vector(lanes, bool) = undefined;
        for (0..lanes) |k| wanted[k] = k < caught.count;
        var found: [lanes]?collide.Touch = undefined;
        y.shape.touches(&caught.at, wanted, from, reach, &found);
        for (found[0..caught.count], caught.spots[0..caught.count]) |maybe, i| if (maybe) |t| {
            const s = x.samples[i];
            try lane.scratch.append(memory.a, .{
                .a = .{ .index = a, .spot = x.spots[i], .speed = w.wallSpeed(x, s.triangle, s.parts) },
                .b = .{ .index = b, .spot = t.at, .speed = if (y.solid()) m.zero else w.wallSpeed(y, t.triangle, t.parts) },
                .normal = t.normal,
                .gap = x.body.gap + y.body.gap,
                .friction = @sqrt(x.body.friction * y.body.friction),
                .bounce = @max(x.body.bounce, y.body.bounce),
            });
        };
        caught.count = 0;
    }

    /// Entre dos cuerpos bastan unos pocos choques: por cada dirección en la que se
    /// tocan, el más hondo y los que quedan más lejos unos de otros.
    fn reduce(w: *const World, lane: *Lane, size: f32) Allocator.Error!void {
        const a = memory.a;
        const all = lane.scratch.items;
        if (all.len <= 12) return lane.contacts.appendSlice(a, all);
        lane.seen.clearRetainingCapacity();
        for (all) |*c| {
            const now = w.apart(c, 0);
            try lane.seen.append(a, .{ .at = now.a, .distance = now.distance, .group = facing(now.normal) });
        }
        const seen = lane.seen.items;
        for (0..6) |group| {
            var deepest: ?usize = null;
            var least = std.math.inf(f32);
            for (seen, 0..) |s, i| if (s.group == group and s.distance < least) {
                least = s.distance;
                deepest = i;
            };
            const first = deepest orelse continue;
            try lane.contacts.append(a, all[first]);
            const n = w.normalOf(&all[first]);
            const u = m.normalize(cross(n, if (@abs(n[0]) < 0.7) V{ 1, 0, 0 } else V{ 0, 1, 0 }));
            const v = cross(n, u);
            // El que queda más lejos en cada una de ocho direcciones, de una pasada.
            var most: F = @splat(-std.math.inf(f32));
            var best: @Vector(lanes, u32) = @splat(nobody);
            for (seen, 0..) |s, i| {
                if (s.group != group or s.distance > @max(least, 0) + 0.05 * size) continue;
                const far = @as(F, @splat(dot(s.at, u))) * around[0] + @as(F, @splat(dot(s.at, v))) * around[1];
                best = @select(u32, far > most, @as(@Vector(lanes, u32), @splat(@intCast(i))), best);
                most = @max(most, far);
            }
            const picked: [lanes]u32 = best;
            for (picked, 0..) |i, k| {
                if (i == nobody or i == first or std.mem.indexOfScalar(u32, picked[0..k], i) != null) continue;
                try lane.contacts.append(a, all[i]);
            }
        }
    }

    /// Coseno y seno de ocho direcciones repartidas por igual.
    const around: [2]F = ways: {
        var out: [2][lanes]f32 = undefined;
        for (0..lanes) |k| {
            const angle = @as(f32, @floatFromInt(k)) * std.math.pi / 4.0 + 0.1;
            out[0][k] = @cos(angle);
            out[1][k] = @sin(angle);
        }
        break :ways .{ out[0], out[1] };
    };

    fn facing(n: V) usize {
        const s = @abs(n);
        const k: usize = if (s[1] >= s[0] and s[1] >= s[2]) 1 else if (s[0] >= s[2]) 0 else 2;
        return k * 2 + @intFromBool(n[k] < 0);
    }

    /// Partículas de tela que pueden tocarse entre sí.
    fn neighbors(w: *World, span: f32, fall: f32) Allocator.Error!void {
        const a = w.arena.allocator();
        w.pairs.items.clearRetainingCapacity();
        w.pairs.ends.clearRetainingCapacity();
        const n = w.at.items.len;
        if (n == 0) return;
        var cell: f32 = 0;
        for (w.cloths.items) |*c| cell = @max(cell, c.own_gap);
        cell *= 1.5;
        if (!(cell > 0)) return;
        try w.heads.resize(a, std.math.ceilPowerOfTwoAssert(usize, n * 2));
        try w.next.resize(a, n);
        @memset(w.heads.items, nobody);
        const search: Search = .{ .w = w, .cell = cell, .span = span, .fall = fall };
        for (w.at.items, w.next.items, 0..) |p, *next, i| {
            const head = &w.heads.items[search.bucket(search.cellOf(p))];
            next.* = head.*;
            head.* = @intCast(i);
        }
        tasks.split(w.pool, n, 128, search, Search.part);
        for (&w.lanes) |*lane| {
            if (lane.failed) return error.OutOfMemory;
            try w.pairs.items.appendSlice(a, lane.pairs.items);
            lane.pairs.clearRetainingCapacity();
        }
        try w.pairs.arrange(a, w.used.items, .few);
    }

    const Search = struct {
        w: *World,
        cell: f32,
        span: f32,
        fall: f32,

        fn cellOf(s: Search, p: V) @Vector(3, i32) {
            return @intFromFloat(@floor(@max(@min(p / splat(s.cell), splat(1e9)), splat(-1e9))));
        }

        fn bucket(s: Search, q: @Vector(3, i32)) usize {
            const h = q[0] *% 73856093 ^ q[1] *% 19349663 ^ q[2] *% 83492791;
            return @as(u32, @bitCast(h)) & (s.w.heads.items.len - 1);
        }

        fn part(s: Search, i: usize, from: usize, to: usize) void {
            const lane = &s.w.lanes[i];
            for (from..to) |k| s.around(lane, k) catch {
                lane.failed = true;
                return;
            };
        }

        fn around(s: Search, lane: *Lane, i: usize) Allocator.Error!void {
            const w = s.w;
            const p = w.at.items[i];
            const own = s.cellOf(p);
            const c = &w.cloths.items[w.owner.items[i]];
            var buckets: [27]usize = undefined;
            var used: usize = 0;
            // Los más cercanos: en una tela hecha un ovillo hay cientos por punto, que no
            // cabrían ni en la memoria ni en el tiempo, y con estos ya no se juntan más.
            const most = 32;
            var found: [most]Pair = undefined;
            var fars: [most]f32 = undefined;
            var count: usize = 0;
            for (0..27) |k| {
                const off: @Vector(3, i32) = .{ @as(i32, @intCast(k % 3)) - 1, @as(i32, @intCast(k / 3 % 3)) - 1, @as(i32, @intCast(k / 9)) - 1 };
                const there = s.bucket(own +% off);
                if (std.mem.indexOfScalar(usize, buckets[0..used], there) != null) continue;
                buckets[used] = there;
                used += 1;
                var j = w.heads.items[there];
                while (j != nobody) : (j = w.next.items[j]) {
                    // Solo los anteriores, así que cada pareja sale una vez.
                    if (j >= i) continue;
                    if (w.light.items[i] == 0 and w.light.items[j] == 0) continue;
                    const d = p - w.at.items[j];
                    const far = dot(d, d);
                    if (far > s.cell * s.cell or (count == most and far >= std.mem.max(f32, &fars))) continue;
                    var gap = (c.own_gap + w.cloths.items[w.owner.items[j]].own_gap) * 0.5;
                    const close = @min(m.length(w.speed.items[i] - w.speed.items[j]) + s.fall, s.cell / s.span) * s.span;
                    const reach = @min(gap + close, s.cell);
                    if (far > reach * reach) continue;
                    if (w.owner.items[i] == w.owner.items[j]) gap = @min(gap, m.length(w.start.items[i] - w.start.items[j]));
                    const at = if (count < most) count else std.mem.indexOfMax(f32, &fars);
                    found[at] = .{ .a = @intCast(i), .b = j, .gap = gap };
                    fars[at] = far;
                    count = @min(count + 1, most);
                }
            }
            try lane.pairs.appendSlice(memory.a, found[0..count]);
        }
    };

    // ------------------------------------------------------------- un paso

    /// Dónde está un lado de un choque, `since` segundos después de detectarlo.
    fn placeOf(w: *const World, s: Side, since: f32) V {
        if (s.who == .particle) return w.at.items[s.index];
        const c = &w.colliders.items[s.index];
        return if (c.solid()) c.at + turned(c.turn, s.spot) else s.spot + s.speed * splat(since);
    }

    fn placeBefore(w: *const World, s: Side, since: f32) V {
        if (s.who == .particle) return w.last.items[s.index];
        const c = &w.colliders.items[s.index];
        return if (c.solid()) c.last_at + turned(c.last_turn, s.spot) else s.spot + s.speed * splat(since);
    }

    fn normalOf(w: *const World, c: *const Contact) V {
        const b = &w.colliders.items[c.b.index];
        return if (b.solid()) turned(b.turn, c.normal) else c.normal;
    }

    fn apart(w: *const World, c: *const Contact, since: f32) struct { distance: f32, a: V, b: V, normal: V } {
        const x = w.placeOf(c.a, since);
        const y = w.placeOf(c.b, since);
        const n = w.normalOf(c);
        return .{ .distance = dot(x - y, n) - c.gap, .a = x, .b = y, .normal = n };
    }

    fn weightless(w: *const World, s: Side, p: V, n: V) f32 {
        if (s.who == .particle) return w.light.items[s.index];
        const c = &w.colliders.items[s.index];
        return c.weightless(p - c.at, n);
    }

    fn push(w: *World, s: Side, p: V, by: V) void {
        if (s.who == .particle) {
            w.at.items[s.index] += by * splat(w.light.items[s.index]);
        } else {
            const c = &w.colliders.items[s.index];
            c.push(p - c.at, by);
        }
    }

    fn kick(w: *World, s: Side, p: V, by: V) void {
        if (s.who == .particle) {
            w.speed.items[s.index] += by * splat(w.light.items[s.index]);
        } else {
            const c = &w.colliders.items[s.index];
            c.kick(p - c.at, by);
        }
    }

    /// Velocidad de un punto, ahora o antes de este paso.
    fn speedOf(w: *const World, s: Side, p: V, old: bool) V {
        if (s.who == .particle) return if (old) m.zero else w.speed.items[s.index];
        const c = &w.colliders.items[s.index];
        if (!c.solid()) return s.speed;
        return if (old) c.old_speed + cross(c.old_spin, p - c.at) else c.speed + cross(c.spin, p - c.at);
    }

    /// Busca de nuevo lo que tiene delante un choque. Falso si ya no hay nada.
    fn review(w: *const World, c: *Contact, p: V, since: f32, reach: f32) bool {
        const from = if (c.a.who == .particle) w.last.items[c.a.index] else w.colliders.items[c.a.index].at;
        const b = &w.colliders.items[c.b.index];
        const back = if (b.solid()) m.zero else c.b.speed * splat(since);
        const start = if (c.a.who == .collider and !w.colliders.items[c.a.index].solid()) p else from;
        const found = w.meeting(p - back, start - back, c.b.index, reach) orelse return false;
        c.normal = found.normal;
        c.b.spot = found.b.spot;
        return true;
    }

    fn solve(w: *World, c: *Contact, since: f32) void {
        const h = w.step();
        c.force = 0;
        c.rubbed = 0;
        var now = w.apart(c, since);
        if (now.distance >= 0) return;
        if (-now.distance > 0.5 * c.gap) {
            // El plano que se vio al buscar no acaba nunca, y la superficie sí: antes de
            // un empujón fuerte se mira otra vez.
            if (!w.review(c, now.a, since, c.gap - now.distance)) return;
            now = w.apart(c, since);
            if (now.distance >= 0) return;
        }
        const n = now.normal;
        c.touching = true;
        const free = w.weightless(c.a, now.a, n) + w.weightless(c.b, now.b, n);
        if (!(free > 0)) return;
        var deep = -now.distance;
        if (c.a.who == .collider) {
            // Los que ya estaban metidos uno en otro salen poco a poco, no disparados.
            const before = dot(w.placeBefore(c.a, since - h) - w.placeBefore(c.b, since - h), n) - c.gap;
            deep = @min(deep, @max(before - now.distance, 0) + 1.5 * h);
        }
        c.force = deep / free;
        w.push(c.a, now.a, n * splat(c.force));
        w.push(c.b, now.b, n * splat(-c.force));
        // El rozamiento deshace lo que han resbalado, hasta donde llega su fuerza.
        const x = w.placeOf(c.a, since);
        const y = w.placeOf(c.b, since);
        const slid = (x - w.placeBefore(c.a, since - h)) - (y - w.placeBefore(c.b, since - h));
        const side = slid - n * splat(dot(slid, n));
        const length = m.length(side);
        if (length < 1e-9) return;
        const way = side / splat(length);
        const loose = w.weightless(c.a, x, way) + w.weightless(c.b, y, way);
        if (!(loose > 0)) return;
        const hold = @min(length / loose, c.friction * c.force);
        w.push(c.a, x, way * splat(-hold));
        w.push(c.b, y, way * splat(hold));
        c.rubbed = hold / h;
    }

    /// Con qué velocidad deben separarse después de tocarse.
    fn aim(w: *const World, c: *Contact, since: f32) void {
        c.goal = 0;
        // El empujón que ya se ha dado al corregir las posiciones.
        c.given = c.force / w.step();
        if (!c.touching or c.bounce == 0) return;
        const now = w.apart(c, since);
        const before = dot(w.speedOf(c.a, now.a, true) - w.speedOf(c.b, now.b, true), now.normal);
        const calm = 2 * m.length(@as(V, w.settings.gravity)) * w.step() * every;
        if (before < -calm) c.goal = -c.bounce * before;
    }

    /// Lo mismo que `settle`, entre una partícula y un cuerpo. Rebotan lo que toca, y
    /// corregir lo que se habían solapado no les da velocidad.
    fn settleDrape(w: *World, c: *Contact, since: f32) void {
        if (!c.touching) return;
        w.aim(c, since);
        const now = w.apart(c, since);
        const n = now.normal;
        const speed = dot(w.speedOf(c.a, now.a, false) - w.speedOf(c.b, now.b, false), n);
        const free = w.weightless(c.a, now.a, n) + w.weightless(c.b, now.b, n);
        if (!(free > 0)) return;
        const total = @max(c.given + (c.goal - speed) / free, 0);
        const by = n * splat(total - c.given);
        c.given = total;
        w.kick(c.a, now.a, by);
        w.kick(c.b, now.b, -by);
    }

    fn pullLink(w: *World, l: Link, inverse_square: f32) void {
        const x = w.light.items[l.a];
        const y = w.light.items[l.b];
        const free = x + y;
        if (free == 0) return;
        const d = w.at.items[l.a] - w.at.items[l.b];
        const length = m.length(d);
        if (length < 1e-9) return;
        const by = d * splat((l.length - length) / ((free + l.give * inverse_square) * length));
        w.at.items[l.a] += by * splat(x);
        w.at.items[l.b] -= by * splat(y);
    }

    const Inflate = struct {
        w: *World,
        cloth: *const Cloth,
        out: []V,
        o: V,

        fn grow(n: Inflate, lane: usize, triangles: []const [3]u32, _: bool) void {
            const w = n.w;
            var sum: f32 = 0;
            for (triangles) |t| {
                const p = [3]V{ w.at.items[t[0]] - n.o, w.at.items[t[1]] - n.o, w.at.items[t[2]] - n.o };
                sum += dot(p[0], cross(p[1], p[2]));
                // Un tercio de la superficie de alrededor, que es hacia donde crece.
                const by = cross(p[1] - p[0], p[2] - p[0]) / splat(6);
                for (t) |v| n.out[v - n.cloth.first] += by;
            }
            w.lanes[lane].sum += sum;
        }
    };

    fn inflate(w: *World, c: *const Cloth) void {
        const a = w.scratchSpace(c.count) catch return;
        @memset(a, m.zero);
        for (&w.lanes) |*lane| lane.sum = 0;
        const job: Inflate = .{ .w = w, .cloth = c, .out = a, .o = w.at.items[c.first] };
        c.triangles.sweep(w.pool, 256, false, job, Inflate.grow);
        var sum: f32 = 0;
        for (&w.lanes) |*lane| sum += lane.sum;
        var free: f32 = 0;
        for (a, w.light.items[c.first..][0..c.count]) |g, x| free += x * dot(g, g);
        if (!(free > 1e-12)) return;
        const by = (c.volume * c.body.pressure - sum / 6) / free;
        for (a, 0..) |g, i| w.at.items[c.first + i] += g * splat(by * w.light.items[c.first + i]);
    }

    /// Sitio para un vector por partícula.
    fn scratchSpace(w: *World, count: usize) Allocator.Error![]V {
        if (w.gradient.items.len < count) try w.gradient.resize(w.arena.allocator(), count);
        return w.gradient.items[0..count];
    }

    /// Lo que necesitan los trozos de un paso.
    const Now = struct {
        w: *World,
        h: f32,
        share: f32,
        since: f32,
        gravity: V,

        const Air = struct { now: Now, body: *const Body };

        fn blow(n: Air, _: usize, triangles: []const [3]u32, _: bool) void {
            const w = n.now.w;
            const wind: V = w.settings.wind;
            for (triangles) |t| {
                const p = w.at.items[t[0]];
                const normal = m.normalize(cross(w.at.items[t[1]] - p, w.at.items[t[2]] - p));
                // Rachas que recorren la tela, para que ondee.
                const wave = @sin(w.time * 3.1 + p[0] * 1.7 + p[2] * 1.3) * @sin(w.time * 1.3 + p[1] * 0.9 + 1);
                const speed = (w.speed.items[t[0]] + w.speed.items[t[1]] + w.speed.items[t[2]]) / splat(3);
                const across = dot(wind * splat(1 + 0.5 * wave) - speed, normal);
                const by = std.math.clamp(0.6 * n.body.air * @abs(across) * n.now.h / n.body.weight, 0, 0.5) * across;
                for (t) |v| if (w.light.items[v] > 0) {
                    w.speed.items[v] += normal * splat(by / 3);
                };
            }
        }

        fn fall(n: Now, _: usize, from: usize, to: usize) void {
            const w = n.w;
            for (w.at.items[from..to], w.last.items[from..to], w.speed.items[from..to], w.light.items[from..to], from..) |*p, *last, *v, x, i| {
                last.* = p.*;
                if (x == 0) {
                    p.* = w.from.items[i] + (w.to.items[i] - w.from.items[i]) * splat(n.share);
                    continue;
                }
                v.* = (v.* + n.gravity * splat(n.h)) * splat(1 - 0.05 * n.h);
                const fast = m.length(v.*);
                if (fast > 200) v.* *= splat(200 / fast);
                p.* += v.* * splat(n.h);
            }
        }

        fn pull(n: Now, _: usize, links: []const Link, _: bool) void {
            const inverse_square = 2 / (n.h * n.h);
            for (links) |l| n.w.pullLink(l, inverse_square);
        }

        fn rub(n: Now, _: usize, pairs: []const Pair, _: bool) void {
            const w = n.w;
            for (pairs) |p| {
                const d = w.at.items[p.a] - w.at.items[p.b];
                const far = dot(d, d);
                if (far >= p.gap * p.gap or far < 1e-18) continue;
                const length = @sqrt(far);
                const x = w.light.items[p.a];
                const y = w.light.items[p.b];
                const by = d * splat((p.gap - length) / (length * (x + y)));
                w.at.items[p.a] += by * splat(x);
                w.at.items[p.b] -= by * splat(y);
                // Al rozarse tienden a ir juntas.
                const va = w.at.items[p.a] - w.last.items[p.a];
                const vb = w.at.items[p.b] - w.last.items[p.b];
                const mean = (va + vb) * splat(0.5);
                if (x > 0) w.at.items[p.a] += (mean - va) * splat(0.1);
                if (y > 0) w.at.items[p.b] += (mean - vb) * splat(0.1);
            }
        }

        /// Los cuerpos caen y giran como iban.
        fn drop(n: Now, _: usize, from: usize, to: usize) void {
            for (n.w.colliders.items[from..to]) |*c| if (c.free()) {
                c.last_at = c.at;
                c.last_turn = c.turn;
                c.old_speed = c.speed;
                c.old_spin = c.spin;
                c.speed = (c.speed + n.gravity * splat(n.h)) * splat(1 - 0.05 * n.h);
                c.spin *= splat(1 - 0.2 * n.h);
                const fast = m.length(c.speed);
                if (fast > 200) c.speed *= splat(200 / fast);
                // Más de media vuelta por paso no se podría distinguir de girar al revés.
                const quick = m.length(c.spin) * n.h;
                if (quick > 1) c.spin /= splat(quick);
                c.at += c.speed * splat(n.h);
                c.turn = nudged(c.turn, c.spin * splat(n.h));
            };
        }

        /// Con qué velocidad se han movido al final.
        fn gauge(n: Now, _: usize, from: usize, to: usize) void {
            for (n.w.colliders.items[from..to]) |*c| if (c.free()) {
                c.speed = (c.at - c.last_at) / splat(n.h);
                // El giro que lleva de la orientación anterior a la nueva.
                const q = c.turn;
                const o = c.last_turn;
                const u: V = .{ q[0], q[1], q[2] };
                const t: V = .{ -o[0], -o[1], -o[2] };
                const d = splat(q[3]) * t + splat(o[3]) * u + cross(u, t);
                const real = q[3] * o[3] - dot(u, t);
                c.spin = d * splat(if (real < 0) -2 / n.h else 2 / n.h);
            };
        }

        fn feel(n: Now, _: usize, from: usize, to: usize) void {
            for (n.w.contacts.items[from..to]) |*c| c.touching = n.w.apart(c, n.since).distance < 0;
        }

        fn measure(n: Now, _: usize, from: usize, to: usize) void {
            const w = n.w;
            for (w.at.items[from..to], w.last.items[from..to], w.speed.items[from..to]) |p, last, *v| v.* = (p - last) / splat(n.h);
        }

        /// Los choques de unas parejas, uno a uno.
        fn each(comptime one: fn (*World, *Contact, f32) void) fn (Now, usize, []const Patch, bool) void {
            return struct {
                fn each(n: Now, _: usize, patches: []const Patch, backwards: bool) void {
                    for (0..patches.len) |i| {
                        const patch = patches[if (backwards) patches.len - 1 - i else i];
                        const all = n.w.contacts.items[patch.first..][0..patch.count];
                        for (0..all.len) |k| one(n.w, &all[if (backwards) all.len - 1 - k else k], n.since);
                    }
                }
            }.each;
        }
    };

    /// Lo que hace un hilo en `chase`.
    const Chase = struct {
        w: *World,
        now: Now,
        backwards: bool,
        rounds: usize,
        next: *std.atomic.Value(usize),

        /// Espera a que un cuerpo haya pasado por todos los choques de antes.
        inline fn await_(c: Chase, v: u32, turn: u32, round: usize, back: bool) void {
            if (v == nobody) return;
            const i = v - c.w.at.items.len;
            const whole = c.w.shares.items[i];
            const wanted = @as(u32, @intCast(round)) * whole + if (back) whole - 1 - turn else turn;
            var tries: usize = 0;
            while (c.w.done.items[i].load(.acquire) != wanted) {
                tries += 1;
                // Puede que a quien le toca le hayan quitado el procesador.
                if (tries > 1 << 12) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }

        fn part(comptime body: fn (Now, *Patch, bool) void) fn (Chase, usize, usize, usize) void {
            return struct {
                fn part(c: Chase, _: usize, _: usize, _: usize) void {
                    const all = c.w.solids.items.items;
                    const grain = 4;
                    while (true) {
                        const from = c.next.fetchAdd(grain, .monotonic);
                        if (from >= all.len * c.rounds) return;
                        for (from..@min(from + grain, all.len * c.rounds)) |k| {
                            const round = k / all.len;
                            const back = c.backwards != (round % 2 == 1);
                            const i = k % all.len;
                            const p = &all[if (back) all.len - 1 - i else i];
                            c.await_(p.a, p.turns[0], round, back);
                            c.await_(p.b, p.turns[1], round, back);
                            body(c.now, p, back);
                            for ([2]u32{ p.a, p.b }) |v| if (v != nobody) {
                                const d = &c.w.done.items[v - c.w.at.items.len];
                                d.store(d.load(.monotonic) + 1, .release);
                            };
                        }
                    }
                }
            }.part;
        }
    };

    /// Pasa `rounds` veces por todas las parejas de cuerpos, una vez en cada sentido, y
    /// da lo mismo que de una en una. Los hilos las van cogiendo en orden, y cada uno
    /// espera solo por los dos cuerpos de la suya, no por todos los demás: en un montón
    /// hay decenas de turnos de pocas parejas, y juntarse en cada uno costaba más que
    /// las cuentas.
    fn chase(w: *World, now: Now, rounds: usize, backwards: bool, comptime body: fn (Now, *Patch, bool) void) void {
        const all = w.solids.items.items;
        if (all.len == 0) return;
        const threads = std.math.clamp(all.len / (w.solids.ends.items.len * 3), 1, 12);
        if (w.pool == null or threads == 1 or all.len < 16) {
            for (0..rounds) |round| {
                const back = backwards != (round % 2 == 1);
                for (0..all.len) |i| body(now, &all[if (back) all.len - 1 - i else i], back);
            }
            return;
        }
        for (w.done.items) |*d| d.store(0, .monotonic);
        var next: std.atomic.Value(usize) = .init(0);
        const job: Chase = .{ .w = w, .now = now, .backwards = backwards, .rounds = rounds, .next = &next };
        tasks.split(w.pool, threads, 1, job, Chase.part(body));
    }

    fn correct(n: Now, p: *Patch, back: bool) void {
        const all = n.w.contacts.items[p.first..][0..p.count];
        for (0..all.len) |k| n.w.solve(&all[if (back) all.len - 1 - k else k], n.since);
    }

    /// Prepara las filas de unas parejas.
    fn prepare(n: Now, _: usize, from: usize, to: usize) void {
        const w = n.w;
        for (w.solids.items.items[from..to]) |*p| {
            p.rows = 0;
            for (w.contacts.items[p.first..][0..p.count]) |*c| {
                if (!c.touching) continue;
                w.aim(c, n.since);
                const now = w.apart(c, n.since);
                // Unos salen de mirar las muestras de uno y otros las del otro: aquí
                // todos van en el mismo sentido.
                const same = c.a.index == w.contacts.items[p.first].a.index;
                const one = if (same) c.a else c.b;
                const two = if (same) c.b else c.a;
                const normal = if (same) now.normal else -now.normal;
                const x = &w.motions.items[one.index];
                const y = &w.motions.items[two.index];
                const arm = [2]V{
                    (if (same) now.a else now.b) - w.colliders.items[one.index].at,
                    (if (same) now.b else now.a) - w.colliders.items[two.index].at,
                };
                const lever = [2]V{ cross(arm[0], normal), cross(arm[1], normal) };
                const twist = [2]V{ x.twist(lever[0]), y.twist(lever[1]) };
                const free = x.light + y.light + dot(lever[0], twist[0]) + dot(lever[1], twist[1]);
                if (!(free > 0)) continue;
                w.rows.items[p.first + p.rows] = .{
                    .normal = normal,
                    .arm = arm,
                    .lever = lever,
                    .twist = twist,
                    .drift = one.speed - two.speed,
                    .stiff = 1 / free,
                    .goal = c.goal,
                    .given = c.given,
                    .rubbed = c.rubbed,
                    .friction = c.friction,
                };
                p.rows += 1;
            }
        }
    }

    /// Reparte las velocidades de una pareja. En total se empujan, nunca tiran uno del
    /// otro.
    fn settle(n: Now, p: *Patch, back: bool) void {
        if (p.rows == 0) return;
        const w = n.w;
        const rows = w.rows.items[p.first..][0..p.rows];
        const c = &w.contacts.items[p.first];
        const x = &w.motions.items[c.a.index];
        const y = &w.motions.items[c.b.index];
        // Copias: un obstáculo lo comparten muchos y nadie debe escribir en él.
        var va = x.speed;
        var wa = x.spin;
        var vb = y.speed;
        var wb = y.spin;
        const la = splat(x.light);
        const lb = splat(y.light);
        var spare: f32 = 0;
        for (0..rows.len) |k| {
            const r = &rows[if (back) rows.len - 1 - k else k];
            const speed = dot(r.normal, va - vb + r.drift) + dot(r.lever[0], wa) - dot(r.lever[1], wb);
            const total = @max(r.given + (r.goal - speed) * r.stiff, 0);
            const by = splat(total - r.given);
            r.given = total;
            spare += r.friction * total - r.rubbed;
            va += r.normal * by * la;
            wa += r.twist[0] * by;
            vb -= r.normal * by * lb;
            wb -= r.twist[1] * by;
        }
        // Si al corregir las posiciones ha sobrado rozamiento entre dos cuerpos, frena lo
        // que aún resbalan: en una pila, el peso de arriba no llega abajo en una sola
        // pasada. Lo que sobra se cuenta entre todos sus puntos, que se reparten el peso
        // como pueden.
        for (rows) |*r| {
            if (spare <= 0) break;
            const v = va - vb + r.drift + cross(wa, r.arm[0]) - cross(wb, r.arm[1]);
            const side = v - r.normal * splat(dot(v, r.normal));
            const square = dot(side, side);
            // Lo que resbala de verdad ya lo frena `solve`, con la fuerza justa.
            if (square < 1e-12 or square > creep * creep) continue;
            const fast = @sqrt(square);
            const way = side / splat(fast);
            const lever = [2]V{ cross(r.arm[0], way), cross(r.arm[1], way) };
            const twist = [2]V{ x.twist(lever[0]), y.twist(lever[1]) };
            const loose = x.light + y.light + dot(lever[0], twist[0]) + dot(lever[1], twist[1]);
            if (!(loose > 0)) continue;
            const hold = @min(fast / loose, spare, r.friction * r.given);
            spare -= hold;
            r.rubbed += hold;
            const by = splat(hold);
            va -= way * by * la;
            wa -= twist[0] * by;
            vb += way * by * lb;
            wb += twist[1] * by;
        }
        if (p.a != nobody) {
            x.speed = va;
            x.spin = wa;
        }
        if (p.b != nobody) {
            y.speed = vb;
            y.spin = wb;
        }
    }

    /// Pasa las velocidades a donde se reparten.
    fn lend(n: Now, _: usize, from: usize, to: usize) void {
        for (n.w.colliders.items[from..to], n.w.motions.items[from..to]) |*c, *o| {
            o.* = .{ .speed = c.speed, .spin = c.spin, .ease = @splat(m.zero), .light = 0 };
            if (!c.free()) continue;
            o.light = c.inverse_mass;
            for (&o.ease, 0..) |*column, k| {
                var unit = m.zero;
                unit[k] = 1;
                column.* = c.twist(unit);
            }
        }
    }
    fn giveBack(n: Now, _: usize, from: usize, to: usize) void {
        for (n.w.colliders.items[from..to], n.w.motions.items[from..to]) |*c, *o| if (c.free()) {
            c.speed = o.speed;
            c.spin = o.spin;
        };
    }

    fn advance(w: *World, share: f32, since: f32, backwards: bool) void {
        const h = w.step();
        const gravity: V = w.settings.gravity;
        const now: Now = .{ .w = w, .h = h, .share = share, .since = since, .gravity = gravity };
        const count = w.at.items.len;
        for (w.cloths.items) |*c| if (c.body.air > 0) {
            c.triangles.sweep(w.pool, 128, false, Now.Air{ .now = now, .body = &c.body }, Now.blow);
        };
        tasks.split(w.pool, count, 1024, now, Now.fall);
        tasks.split(w.pool, w.colliders.items.len, 128, now, Now.drop);

        // Siempre de ida y vuelta: en un solo sentido la corrección no es simétrica y,
        // paso a paso, la tela gana energía de la nada hasta sacudirse sola.
        for ([_]bool{ false, true }) |back| w.links.sweep(w.pool, 256, back, now, Now.pull);
        for (w.cloths.items) |*c| if (c.volume > 0) w.inflate(c);
        w.pairs.sweep(w.pool, 256, backwards, now, Now.rub);
        const contacts = w.contacts.items.len;
        tasks.split(w.pool, contacts, 256, now, Now.feel);
        if (!backwards) w.chase(now, 1, false, correct);
        w.drapes.sweep(w.pool, 64, backwards, now, Now.each(solve));
        if (backwards) w.chase(now, 1, true, correct);

        tasks.split(w.pool, count, 2048, now, Now.measure);
        tasks.split(w.pool, w.colliders.items.len, 128, now, Now.gauge);
        tasks.split(w.pool, w.colliders.items.len, 128, now, lend);
        tasks.split(w.pool, w.solids.items.items.len, 32, now, prepare);
        // Entre cuerpos se reparte en varias vueltas: una caja que cae plana apoya en
        // muchos puntos a la vez y no debe girar.
        w.chase(now, 8, backwards, settle);
        tasks.split(w.pool, w.colliders.items.len, 512, now, giveBack);
        w.drapes.sweep(w.pool, 64, backwards, now, Now.each(settleDrape));
        w.time += h;
    }

    /// Un fotograma.
    fn run(w: *World, pool: ?*tasks.Pool) Allocator.Error!void {
        w.pool = pool;
        defer w.pool = null;
        const brisk = tasks.Brisk.begin();
        defer brisk.end();
        if (w.links.tones.items.len != w.links.items.items.len) {
            try w.used.resize(w.arena.allocator(), w.at.items.len);
            try w.links.arrange(w.arena.allocator(), w.used.items, .few);
        }
        const steps = w.settings.steps;
        const h = w.step();
        var since: f32 = 0;
        for (0..steps) |i| {
            const done = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            if (i % every == 0) {
                try w.detect(done);
                since = 0;
                if (w.liquid) |*l| try l.advance(pool, w, w.settings.gravity, h * every);
            }
            since += h;
            w.advance(@as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(steps)), since, i % 2 == 1);
        }
        if (w.liquid) |*l| l.part(w);
        const slow = 5 * m.length(@as(V, w.settings.gravity)) * w.step();
        for (w.colliders.items) |*c| {
            if (c.solid()) {
                const fine = m.finite(c.at) and @reduce(.Max, @abs(c.at)) < 1e6 and @reduce(.And, @abs(c.turn) < @as(Q, @splat(2)));
                if (!fine) {
                    c.at = c.safe.at;
                    c.turn = c.safe.turn;
                    c.speed = m.zero;
                    c.spin = m.zero;
                }
                c.safe = .{ .at = c.at, .turn = c.turn };
                // Lo que lleva un rato quieto deja de calcularse, y no tiembla.
                c.calm = if (c.pace() < slow) c.calm + w.settings.frame else 0;
                if (c.calm > 0.5 and !c.asleep) {
                    c.asleep = true;
                    c.speed = m.zero;
                    c.spin = m.zero;
                }
            } else if (c.moving) {
                @memcpy(c.from, c.to);
                @memcpy(c.shape.points, c.to);
                c.shape.refit();
                c.spread();
                c.moving = false;
            }
        }
        for (w.at.items, w.safe.items, w.speed.items) |*p, *safe, *v| {
            if (!m.finite(p.*) or @reduce(.Max, @abs(p.*)) > 1e6) {
                p.* = safe.*;
                v.* = m.zero;
            }
            safe.* = p.*;
        }
        @memcpy(w.from.items, w.to.items);
    }
};

pub fn meet(low: V, high: V, other_low: V, other_high: V, reach: f32) bool {
    return @reduce(.And, low - splat(reach) <= other_high) and @reduce(.And, high + splat(reach) >= other_low);
}

/// Vértices, y puntos de las aristas y caras grandes, a distancias parecidas. Con solo
/// los de las aristas también se tocarían, pero un montón de cajas no se queda quieto.
fn sampled(a: Allocator, s: *const Shape) Allocator.Error![]Sample {
    const size = m.length(s.high - s.low);
    const gap = @max(size / 10, 1e-12);
    var taken: std.AutoHashMapUnmanaged(@Vector(3, i32), void) = .{};
    defer taken.deinit(a);
    var out: List(Sample) = .{};
    // Primero las esquinas, que es por donde se choca.
    for ([_]bool{ true, false }) |corners| for (s.triangles, 0..) |t, i| {
        const p = [3]V{ s.points[t[0]], s.points[t[1]], s.points[t[2]] };
        const longest = @max(m.length(p[1] - p[0]), @max(m.length(p[2] - p[1]), m.length(p[0] - p[2])));
        const n: usize = if (corners) 1 else @intFromFloat(std.math.clamp(@ceil(longest / gap), 1, 24));
        for (0..n + 1) |x| for (0..n + 1 - x) |y| {
            const u = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(n));
            const v = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(n));
            const parts: V = .{ 1 - u - v, u, v };
            const at = s.blend(@intCast(i), parts);
            const cell: @Vector(3, i32) = @intFromFloat(@floor((at - s.low) / splat(gap * 0.7)));
            if ((try taken.getOrPut(a, cell)).found_existing) continue;
            try out.append(a, .{ .triangle = @intCast(i), .parts = parts });
        };
    };
    return out.items;
}

/// Centro, masa e inercia de un cuerpo rígido, y lo deja alrededor de su centro.
fn balance(c: *Collider) bool {
    const s = &c.shape;
    const o = s.points[s.triangles[0][0]];
    var middle: @Vector(3, f64) = @splat(0);
    var whole: f64 = 0;
    for (s.triangles) |t| {
        const p = [3]V{ s.points[t[0]] - o, s.points[t[1]] - o, s.points[t[2]] - o };
        const part: f64 = if (s.closed) dot(p[0], cross(p[1], p[2])) else m.length(cross(p[1] - p[0], p[2] - p[0]));
        const center: V = (p[0] + p[1] + p[2]) / splat(if (s.closed) 4 else 3);
        whole += part;
        middle += @as(@Vector(3, f64), @floatCast(center)) * @as(@Vector(3, f64), @splat(part));
    }
    if (!(whole > 0)) return false;
    const center = o + @as(V, @floatCast(middle / @as(@Vector(3, f64), @splat(whole))));
    if (!m.finite(center)) return false;

    // Integral de los productos de las coordenadas, por tetraedros o por triángulos.
    var sums: [6]f64 = @splat(0);
    var measure: f64 = 0;
    for (s.triangles) |t| {
        const p = [3]V{ s.points[t[0]] - center, s.points[t[1]] - center, s.points[t[2]] - center };
        const part: f64 = if (s.closed) dot(p[0], cross(p[1], p[2])) else m.length(cross(p[1] - p[0], p[2] - p[0]));
        measure += part;
        const total = p[0] + p[1] + p[2];
        const scale: f64 = if (s.closed) 1.0 / 20.0 else 1.0 / 12.0;
        for ([6][2]usize{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } }, 0..) |ij, k| {
            const i = ij[0];
            const j = ij[1];
            const mixed = total[i] * total[j] + p[0][i] * p[0][j] + p[1][i] * p[1][j] + p[2][i] * p[2][j];
            sums[k] += part * scale * mixed;
        }
    }
    const scale = c.body.weight / measure;
    var d: Tensor = undefined;
    for (sums, &d) |x, *y| y.* = @floatCast(x * scale);
    const size = m.length(s.high - s.low);
    // Una lámina no puede tener inercia nula en ningún eje.
    const least = c.body.weight * size * size * 1e-4;
    const t: Tensor = .{ d[1] + d[2] + least, d[0] + d[2] + least, d[0] + d[1] + least, -d[3], -d[4], -d[5] };
    c.inverse_inertia = inverted(t) orelse return false;
    c.inverse_mass = 1 / c.body.weight;
    c.at = center;
    c.last_at = center;
    c.start = center;
    c.safe.at = center;
    for (s.points) |*p| p.* -= center;
    s.refit();
    for (c.spots) |*p| {
        p.* -= center;
        c.radius = @max(c.radius, m.length(p.*));
    }
    c.widen();
    return c.radius > 0;
}

// ----------------------------------------------------------------- frontera

const page = if (builtin.is_test) std.testing.allocator else std.heap.page_allocator;

export fn edilpir_world_open(settings: *const Settings) ?*World {
    const w = page.create(World) catch return null;
    w.* = .{ .arena = .init(page), .settings = settings.* };
    w.settings.steps = std.math.clamp(settings.steps, every, 400);
    w.settings.frame = std.math.clamp(settings.frame, 1e-4, 1);
    return w;
}

export fn edilpir_world_close(w: *World) void {
    for (&w.lanes) |*lane| lane.deinit();
    w.arena.deinit();
    page.destroy(w);
}

/// Añade un objeto, con sus puntos en el mundo. 1 si se ha añadido, 0 si su malla no
/// sirve y negativo si falta memoria. Se numeran por orden.
export fn edilpir_world_add(w: *World, body: *const Body, positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize, pins: [*]const u32, pin_count: usize) i32 {
    if (body.kind == .none) return 0;
    const added = w.add(body.clean(), positions[0..count], triangles[0..triangle_count], pins[0..pin_count]) catch return -1;
    return @intFromBool(added);
}

/// Dónde estarán los puntos de un obstáculo, o los fijos de una tela, al acabar el
/// próximo fotograma. Deben ser los mismos que al añadirlo.
export fn edilpir_world_move(w: *World, index: usize, positions: [*]const P) void {
    switch (w.entries.items[index]) {
        .cloth => |i| {
            const c = &w.cloths.items[i];
            for (w.to.items[c.first..][0..c.count], positions) |*to, p| to.* = p;
        },
        .collider => |i| {
            const c = &w.colliders.items[i];
            if (c.solid()) return;
            for (c.to, positions) |*to, p| to.* = p;
            c.moving = true;
        },
        .liquid => {},
    }
}

/// Avanza un fotograma, entre los hilos de `pool` si se da. Falso si falta memoria.
export fn edilpir_world_run(w: *World, pool: ?*tasks.Pool) bool {
    w.run(pool) catch return false;
    return true;
}

/// Puntos de una tela en el mundo.
export fn edilpir_world_shape(w: *const World, index: usize, out: [*]P) void {
    const c = &w.cloths.items[w.entries.items[index].cloth];
    for (w.at.items[c.first..][0..c.count], out) |p, *o| o.* = p;
}

/// Hacia dónde sale un líquido que mana.
export fn edilpir_world_aim(w: *World, index: usize, way: *const P) void {
    w.liquid.?.aim(w.entries.items[index].liquid, way.*);
}

/// Lo que se habrá movido la boca de un líquido desde el comienzo al acabar el próximo
/// fotograma: tres ejes y un sitio.
export fn edilpir_world_carry(w: *World, index: usize, place: *const [4]P) void {
    w.liquid.?.carry(w.entries.items[index].liquid, place);
}

/// Las gotas de un líquido y lo que mide cada una. Devuelve cuántas hay, y copia las que
/// caben.
export fn edilpir_world_drops(w: *const World, index: usize, out: [*]P, room: usize, size: *f32) usize {
    const l = &w.liquid.?;
    size.* = l.size;
    return l.take(w.entries.items[index].liquid, out[0..room]);
}

/// Lo que se ha movido un cuerpo rígido desde el comienzo.
export fn edilpir_world_place(w: *const World, index: usize, out: *m.Affine) void {
    const c = &w.colliders.items[w.entries.items[index].collider];
    out.* = .{ turned(c.turn, .{ 1, 0, 0 }), turned(c.turn, .{ 0, 1, 0 }), turned(c.turn, .{ 0, 0, 1 }), m.zero };
    out[3] = c.at - m.vector(out, c.start);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const plain: Body = .{ .kind = .solid, .weight = 1, .friction = 0.5, .bounce = 0, .stretch = 0, .bend = 0.2, .air = 1, .gap = 0.005, .pressure = 0 };

fn open(wind: P) *World {
    return edilpir_world_open(&.{ .gravity = .{ 0, -9.81, 0 }, .wind = wind, .frame = 1.0 / 24.0, .steps = 20 }).?;
}

fn addMoved(w: *World, body: Body, points: []const P, triangles: []const [3]u32, scale: f32, by: P, turn: P, pins: []const u32) !void {
    var own: m.Affine = undefined;
    m.rotation(&turn, &own);
    const list = try testing.allocator.alloc(P, points.len);
    defer testing.allocator.free(list);
    for (list, points) |*o, p| o.* = m.vector(&own, @as(V, p) * splat(scale)) + @as(V, by);
    try testing.expectEqual(1, edilpir_world_add(w, &body, list.ptr, list.len, triangles.ptr, triangles.len, pins.ptr, pins.len));
}

const floor_points = [_]P{ .{ -10, 0, -10 }, .{ 10, 0, -10 }, .{ 10, 0, 10 }, .{ -10, 0, 10 } };
const floor_triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };

fn addFloor(w: *World) !void {
    var body = plain;
    body.kind = .wall;
    try addMoved(w, body, &floor_points, &floor_triangles, 1, .{ 0, 0, 0 }, .{ 0, 0, 0 }, &.{});
}

fn placeOfBody(w: *const World, index: usize) V {
    return w.colliders.items[w.entries.items[index].collider].at;
}

test "una caja cae con la gravedad, se posa y se duerme" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    try addMoved(w, plain, &collide.cube_points, &collide.cube_triangles, 0.5, .{ 0, 5, 0 }, .{ 0, 0, 0 }, &.{});
    try testing.expectApproxEqAbs(1, w.colliders.items[1].inverse_mass, 1e-6);
    // Un cubo de lado 1 y un kilo: 1/6 en cada eje.
    for (w.colliders.items[1].inverse_inertia[0..3]) |i| try testing.expectApproxEqAbs(6, i, 0.02);
    for (0..12) |_| try testing.expect(edilpir_world_run(w, null));
    // Medio segundo: 1,23 metros.
    try testing.expectApproxEqAbs(5 - 0.5 * 9.81 * 0.25, placeOfBody(w, 1)[1], 0.05);
    for (0..100) |_| try testing.expect(edilpir_world_run(w, null));
    const at = placeOfBody(w, 1);
    try testing.expectApproxEqAbs(0.51, at[1], 0.003);
    try testing.expect(@abs(at[0]) + @abs(at[2]) < 0.03 and w.colliders.items[1].asleep);
}

test "una torre se queda en pie y una caja en cuesta resbala según el rozamiento" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    for (0..8) |i| {
        const y = 0.51 + 1.01 * @as(f32, @floatFromInt(i));
        try addMoved(w, plain, &collide.cube_points, &collide.cube_triangles, 0.5, .{ 0, y, 0 }, .{ 0, 0, 0 }, &.{});
    }
    for (0..120) |_| try testing.expect(edilpir_world_run(w, null));
    const top = placeOfBody(w, 8);
    try testing.expect(top[1] > 7.4 and @abs(top[0]) + @abs(top[2]) < 0.1);

    // Una cuesta de 30 grados: su tangente es 0,577.
    for ([_]f32{ 0.7, 0.3 }, 0..) |friction, k| {
        const s = open(.{ 0, 0, 0 });
        defer edilpir_world_close(s);
        var wall = plain;
        wall.kind = .wall;
        wall.friction = friction;
        var box = plain;
        box.friction = friction;
        const tilt: P = .{ 0, 0, -std.math.pi / 6.0 };
        try addMoved(s, wall, &floor_points, &floor_triangles, 1, .{ 0, 0, 0 }, tilt, &.{});
        const up = [2]f32{ @sin(std.math.pi / 6.0), @cos(std.math.pi / 6.0) };
        try addMoved(s, box, &collide.cube_points, &collide.cube_triangles, 0.5, .{ up[0] * 0.511, up[1] * 0.511, 0 }, tilt, &.{});
        const from = placeOfBody(s, 1);
        for (0..24) |_| try testing.expect(edilpir_world_run(s, null));
        const moved = m.length(placeOfBody(s, 1) - from);
        // g (sen 30 - 0,3 cos 30) / 2 = 1,18 metros en un segundo.
        if (k == 0) try testing.expect(moved < 0.02) else try testing.expectApproxEqAbs(1.18, moved, 0.1);
    }
}

test "el rebote devuelve la parte que se le pide" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    var ball = plain;
    ball.bounce = 0.8;
    try addMoved(w, ball, &collide.cube_points, &collide.cube_triangles, 0.25, .{ 0, 2.25, 0 }, .{ 0, 0, 0 }, &.{});
    var low: f32 = 9;
    var high: f32 = 0;
    for (0..34) |_| {
        try testing.expect(edilpir_world_run(w, null));
        const y = placeOfBody(w, 1)[1] - 0.25;
        if (y < 0.5 and high == 0) low = @min(low, y) else if (low < 0.5) high = @max(high, y);
    }
    // Sube a 0,64 veces la altura de la que cae, menos lo que le quita el aire.
    try testing.expectApproxEqAbs(1.23, high, 0.05);
    try testing.expect(m.length(w.colliders.items[1].spin) < 0.5);
}

const Grid = struct {
    points: [441]P,
    triangles: [800][3]u32,

    /// Un cuadrado de 2 metros con 20 x 20 cuadros.
    fn init() Grid {
        var g: Grid = undefined;
        for (0..21) |i| for (0..21) |j| {
            g.points[i * 21 + j] = .{ @as(f32, @floatFromInt(j)) * 0.1 - 1, 0, @as(f32, @floatFromInt(i)) * 0.1 - 1 };
        };
        for (0..20) |i| for (0..20) |j| {
            const v: u32 = @intCast(i * 21 + j);
            g.triangles[(i * 20 + j) * 2] = .{ v, v + 21, v + 1 };
            g.triangles[(i * 20 + j) * 2 + 1] = .{ v + 1, v + 21, v + 22 };
        };
        return g;
    }
};

test "un mantel cuelga de un cubo sin atravesarlo ni estirarse" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    var wall = plain;
    wall.kind = .wall;
    try addMoved(w, wall, &collide.cube_points, &collide.cube_triangles, 0.5, .{ 0, 1, 0 }, .{ 0, 0, 0 }, &.{});
    var cloth = plain;
    cloth.kind = .cloth;
    cloth.weight = 0.3;
    const g = Grid.init();
    try addMoved(w, cloth, &g.points, &g.triangles, 1, .{ 0, 1.7, 0 }, .{ 0, 0.3, 0 }, &.{});
    for (0..72) |_| try testing.expect(edilpir_world_run(w, null));
    var lowest: f32 = 9;
    for (w.at.items) |p| {
        const inside = 0.5 - @reduce(.Max, @abs(p - V{ 0, 1, 0 }));
        try testing.expect(inside < 0.002 and p[1] > 0);
        lowest = @min(lowest, p[1]);
    }
    try testing.expect(lowest < 1.2 and w.at.items[220][1] > 1.49);
    var worst: f32 = 0;
    var sum: f32 = 0;
    const links = w.links.items.items;
    for (links) |l| if (l.give == 0) {
        const grown = m.length(w.at.items[l.a] - w.at.items[l.b]) / l.length - 1;
        worst = @max(worst, grown);
        sum += @abs(grown);
    };
    try testing.expect(worst < 0.1 and sum / @as(f32, @floatFromInt(links.len)) < 0.02);
}

test "una bandera sujeta por un lado ondea a favor del viento y sigue a su mástil" {
    const w = open(.{ 12, 0, 0 });
    defer edilpir_world_close(w);
    var cloth = plain;
    cloth.kind = .cloth;
    cloth.weight = 0.15;
    const g = Grid.init();
    var pins: [21]u32 = undefined;
    for (&pins, 0..) |*p, i| p.* = @intCast(i * 21);
    // De pie, con el lado fijo en vertical.
    try addMoved(w, cloth, &g.points, &g.triangles, 1, .{ 0, 3, 0 }, .{ std.math.pi / 2.0, 0.6, 0 }, &pins);
    const start = try testing.allocator.dupe(V, w.at.items);
    defer testing.allocator.free(start);
    for (0..72) |_| try testing.expect(edilpir_world_run(w, null));
    try testing.expect(m.length(w.at.items[0] - start[0]) < 1e-6);
    try testing.expect(w.at.items[10 * 21 + 20][0] - w.at.items[10 * 21][0] > 1.0);
    var goal: [441]P = undefined;
    for (&goal, start) |*o, p| o.* = p + V{ 0, 0, 1 };
    edilpir_world_move(w, 0, &goal);
    for (0..24) |_| try testing.expect(edilpir_world_run(w, null));
    try testing.expect(m.length(w.at.items[0] - start[0] - V{ 0, 0, 1 }) < 1e-5);
    try testing.expect(w.at.items[10 * 21 + 20][2] - w.at.items[10 * 21][2] < 1.5);
}

test "un globo cerrado conserva su volumen y un obstáculo que se mueve empuja" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    var ball = plain;
    ball.kind = .cloth;
    ball.weight = 0.5;
    ball.pressure = 1;
    try addMoved(w, ball, &collide.cube_points, &collide.cube_triangles, 0.5, .{ 0, 2, 0 }, .{ 0.4, 0.2, 0 }, &.{});
    for (0..60) |_| try testing.expect(edilpir_world_run(w, null));
    try testing.expectApproxEqAbs(1, w.volumeOf(&w.cloths.items[0]), 0.05);

    const s = open(.{ 0, 0, 0 });
    defer edilpir_world_close(s);
    try addFloor(s);
    try addMoved(s, plain, &collide.cube_points, &collide.cube_triangles, 0.5, .{ 0, 0.51, 0 }, .{ 0, 0, 0 }, &.{});
    var wall = plain;
    wall.kind = .wall;
    try addMoved(s, wall, &collide.cube_points, &collide.cube_triangles, 0.5, .{ -2, 0.6, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..48) |i| {
        var goal: [8]P = undefined;
        const x = -2 + 2 * @as(f32, @floatFromInt(i + 1)) / 48.0;
        for (&goal, collide.cube_points) |*o, p| o.* = @as(V, p) * splat(0.5) + V{ x, 0.6, 0 };
        edilpir_world_move(s, 2, &goal);
        try testing.expect(edilpir_world_run(s, null));
    }
    try testing.expectApproxEqAbs(1.01, placeOfBody(s, 1)[0], 0.05);
}

test "escenas al azar nunca dan valores imposibles" {
    var random = std.Random.DefaultPrng.init(11);
    const r = random.random();
    const g = Grid.init();
    for (0..6) |_| {
        const w = open(.{ r.floatNorm(f32) * 9, r.floatNorm(f32), 0 });
        defer edilpir_world_close(w);
        try addFloor(w);
        for (0..12) |i| {
            const body: Body = .{
                .kind = if (i % 6 == 5) .cloth else if (r.boolean()) .solid else .wall,
                .weight = std.math.pow(f32, 10, r.float(f32) * 6 - 3),
                .friction = r.float(f32),
                .bounce = r.float(f32),
                .stretch = r.float(f32),
                .bend = r.float(f32),
                .air = r.float(f32) * 10,
                .gap = r.float(f32) * 0.05,
                .pressure = 0,
            };
            // A propósito, unos dentro de otros.
            const by: P = .{ r.floatNorm(f32), r.float(f32) * 3, r.floatNorm(f32) };
            const turn: P = .{ r.float(f32) * 6, r.float(f32) * 6, r.float(f32) * 6 };
            if (body.kind == .cloth)
                try addMoved(w, body, &g.points, &g.triangles, 1, by, turn, &.{ 0, 20 })
            else
                try addMoved(w, body, &collide.cube_points, &collide.cube_triangles, 0.1 + r.float(f32) * 0.6, by, turn, &.{});
        }
        for (0..40) |_| try testing.expect(edilpir_world_run(w, null));
        for (w.at.items) |p| try testing.expect(m.finite(p) and m.length(p) < 1000);
        for (w.colliders.items) |*c| if (c.solid()) try testing.expect(m.finite(c.at) and m.length(c.at) < 1000);
    }
}

test "con uno o con muchos hilos sale lo mismo, bit a bit" {
    const n = 60;
    var points: [n * n]P = undefined;
    var triangles: [(n - 1) * (n - 1) * 2][3]u32 = undefined;
    for (&points, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % n)) * 0.05 - 1.5, 0, @as(f32, @floatFromInt(i / n)) * 0.05 - 1.5 };
    for (0..n - 1) |i| for (0..n - 1) |j| {
        const v: u32 = @intCast(i * n + j);
        triangles[(i * (n - 1) + j) * 2] = .{ v, v + n, v + 1 };
        triangles[(i * (n - 1) + j) * 2 + 1] = .{ v + 1, v + n, v + n + 1 };
    };
    var results: [3]u32 = undefined;
    for (&results, [_]usize{ 0, 3, 12 }) |*result, threads| {
        const pool: ?*tasks.Pool = if (threads > 0) .open(threads) else null;
        defer if (pool) |p| p.close();
        const w = open(.{ 3, 0, 1 });
        defer edilpir_world_close(w);
        try addFloor(w);
        var random = std.Random.DefaultPrng.init(9);
        const r = random.random();
        for (0..40) |i| {
            const by: P = .{ @as(f32, @floatFromInt(i % 4)) * 0.6 - 1, 0.5 + @as(f32, @floatFromInt(i / 16)) * 0.6, @as(f32, @floatFromInt(i / 4 % 4)) * 0.6 - 1 };
            try addMoved(w, plain, &collide.cube_points, &collide.cube_triangles, 0.2, by, .{ r.float(f32), r.float(f32), 0 }, &.{});
        }
        var cloth = plain;
        cloth.kind = .cloth;
        cloth.weight = 0.3;
        // Doblada sobre sí misma, para que también se roce.
        var folded = points;
        for (&folded) |*p| if (p[0] > 0) {
            p.* = .{ -p[0], 0.04, p[2] };
        };
        try addMoved(w, cloth, &folded, &triangles, 1, .{ 0.8, 1.9, 0 }, .{ 0.1, 0, 0 }, &.{0});
        for (0..24) |_| try testing.expect(edilpir_world_run(w, pool));
        try testing.expect(w.pairs.items.items.len > 256 and w.solids.items.items.len > 30 and w.drapes.items.items.len > 256);
        var hash = std.hash.Crc32.init();
        for (w.at.items) |p| hash.update(std.mem.asBytes(&@as(P, p)));
        for (w.colliders.items) |*c| {
            hash.update(std.mem.asBytes(&@as(P, c.at)));
            hash.update(std.mem.asBytes(&c.turn));
        }
        result.* = hash.final();
    }
    try testing.expectEqual(results[0], results[1]);
    try testing.expectEqual(results[0], results[2]);
}

test "una tela hecha un ovillo no llena la memoria" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    var cloth = plain;
    cloth.kind = .cloth;
    const g = Grid.init();
    try addMoved(w, cloth, &g.points, &g.triangles, 1, .{ 0, 0, 0 }, .{ 0, 0, 0 }, &.{});
    // Todos los puntos en el mismo sitio, o casi.
    for (w.at.items, 0..) |*p, i| p.* = splat(@as(f32, @floatFromInt(i)) * 1e-6);
    try testing.expect(edilpir_world_run(w, null));
    try testing.expect(w.pairs.items.items.len > 1000 and w.pairs.items.items.len <= g.points.len * 32);
    for (w.at.items) |p| try testing.expect(m.finite(p) and m.length(p) < 100);
}

const tank_points = [_]P{ .{ -1, 0, -0.5 }, .{ 1, 0, -0.5 }, .{ 1, 0, 0.5 }, .{ -1, 0, 0.5 }, .{ -1, 3, -0.5 }, .{ 1, 3, -0.5 }, .{ 1, 3, 0.5 }, .{ -1, 3, 0.5 } };
/// Una caja sin tapa, de una sola hoja.
const tank_triangles = [_][3]u32{
    .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 1, 2, 6 }, .{ 1, 6, 5 }, .{ 2, 3, 7 }, .{ 2, 7, 6 }, .{ 3, 0, 4 }, .{ 3, 4, 7 },
};

fn liquidBody(size: f32, flow: f32) Body {
    var body = plain;
    body.kind = .liquid;
    body.friction = 0.1;
    body.bend = 0;
    body.gap = size;
    body.pressure = flow;
    return body;
}

/// Una pila de 2 x 1 m con medio metro de agua, echada desde un lado.
fn filled(pool: ?*tasks.Pool, frames: usize) !*World {
    const w = open(.{ 0, 0, 0 });
    var wall = plain;
    wall.kind = .wall;
    wall.friction = 0.1;
    try addMoved(w, wall, &tank_points, &tank_triangles, 1, .{ 0, 0, 0 }, .{ 0, 0, 0 }, &.{});
    // Un cubo de un metro cúbico a medio metro del fondo.
    try addMoved(w, liquidBody(0.08, 0), &collide.cube_points, &collide.cube_triangles, 0.49, .{ -0.5, 0.6, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..frames) |_| try testing.expect(edilpir_world_run(w, pool));
    return w;
}

test "el agua se reparte por la pila, no se sale y conserva su volumen" {
    const pool = tasks.Pool.open(6);
    defer pool.close();
    const w = try filled(pool, 96);
    defer edilpir_world_close(w);
    const l = &w.liquid.?;
    const n: f32 = @floatFromInt(l.drops.items.len);
    try testing.expectEqual(12 * 12 * 12, l.drops.items.len);
    var middle = m.zero;
    var high: f32 = 0;
    var fast: f32 = 0;
    for (l.drops.items) |d| {
        try testing.expect(@abs(d.at[0]) < 1 and @abs(d.at[2]) < 0.5 and d.at[1] > 0);
        middle += d.at / splat(n);
        high += d.at[1] / n;
        fast = @max(fast, m.length(d.speed));
    }
    const depth = n * l.size * l.size * l.size / 2;
    // La altura media es la mitad de la que tendría sin comprimirse.
    try testing.expectApproxEqAbs(depth / 2, high, depth * 0.08);
    // Va y viene un rato.
    try testing.expect(@abs(middle[0]) < 0.15 and fast < 1.5);
}

test "en el agua lo ligero flota a su altura y lo pesado se hunde" {
    const pool = tasks.Pool.open(6);
    defer pool.close();
    for ([_]f32{ 27, 13, 200 }) |weight| {
        const w = try filled(pool, 48);
        defer edilpir_world_close(w);
        // Un cubo de 27 litros por cada 0,3 m de lado.
        var body = plain;
        body.weight = weight / 2;
        body.gap = 0;
        try addMoved(w, body, &collide.cube_points, &collide.cube_triangles, 0.15, .{ 0.2, 0.9, 0.1 }, .{ 0.2, 0.3, 0 }, &.{});
        for (0..120) |_| try testing.expect(edilpir_world_run(w, pool));
        const at = placeOfBody(w, 2);
        // El agua llega a 0,46 m.
        const wanted: f32 = if (weight > 100) 0.155 else 0.46 + 0.15 - 0.3 * weight / 2 / 27;
        try testing.expectApproxEqAbs(wanted, at[1], 0.05);
    }
}

test "una tela sujeta recoge el agua, se hunde con ella y no la deja pasar" {
    var last: [2][]V = undefined;
    for (&last, [_]usize{ 0, 5 }) |*list, threads| {
        const pool = if (threads > 0) tasks.Pool.open(threads) else null;
        defer if (pool) |p| p.close();
        const w = open(.{ 0, 0, 0 });
        defer edilpir_world_close(w);
        var cloth = plain;
        cloth.kind = .cloth;
        cloth.weight = 0.3;
        var g = Grid.init();
        // Un cuenco de un palmo largo, sujeto por el borde.
        for (&g.points) |*p| p[1] = 0.7 * (@max(@abs(p[0]), @abs(p[2])) - 1);
        var pins: [80]u32 = undefined;
        var n: usize = 0;
        for (0..441) |i| if (i / 21 == 0 or i / 21 == 20 or i % 21 == 0 or i % 21 == 20) {
            pins[n] = @intCast(i);
            n += 1;
        };
        try addMoved(w, cloth, &g.points, &g.triangles, 1, .{ 0, 1, 0 }, .{ 0, 0, 0 }, pins[0..n]);
        try addMoved(w, liquidBody(0.07, 0), &collide.cube_points, &collide.cube_triangles, 0.3, .{ 0, 1.2, 0 }, .{ 0, 0, 0 }, &.{});
        try testing.expect(edilpir_world_run(w, pool));
        const l = &w.liquid.?;
        const all = l.drops.items.len;
        var through: usize = 0;
        for (0..80) |_| {
            try testing.expect(edilpir_world_run(w, pool));
            through = all - l.drops.items.len;
            for (l.drops.items) |d| {
                const s = &l.drapes.items[0].wall.shape;
                const t = s.touch(d.at, d.at + V{ 0, 9, 0 }, 9) orelse {
                    through += 1;
                    continue;
                };
                if (dot(d.at - t.at, V{ 0, 1, 0 }) < 0) through += 1;
            }
        }
        try testing.expect(all > 500 and through * 100 < all);
        // Empieza a 0,3 m, y con 175 kilos encima baja un poco.
        try testing.expect(w.at.items[220][1] < 0.28 and w.at.items[220][1] > 0.1);
        list.* = try testing.allocator.dupe(V, w.at.items);
    }
    defer for (last) |x| testing.allocator.free(x);
    try testing.expectEqualSlices(V, last[0], last[1]);
}

test "una tela que cae al agua se queda encima" {
    const pool = tasks.Pool.open(6);
    defer pool.close();
    const w = try filled(pool, 72);
    defer edilpir_world_close(w);
    var cloth = plain;
    cloth.kind = .cloth;
    cloth.weight = 0.3;
    const g = Grid.init();
    try addMoved(w, cloth, &g.points, &g.triangles, 0.35, .{ 0, 0.8, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..72) |_| try testing.expect(edilpir_world_run(w, pool));
    // El agua llega a 0,46 m, y la tela se queda a 0,85 gotas.
    var middle: f32 = 0;
    for (w.at.items) |p| middle += p[1] / 441;
    try testing.expectApproxEqAbs(0.46 + 0.85 * 0.08, middle, 0.05);
    var fast: f32 = 0;
    for (w.speed.items) |v| fast = @max(fast, m.length(v));
    try testing.expect(fast < 2);

    // Y un globo lleno de aire, casi todo fuera.
    const s = try filled(pool, 72);
    defer edilpir_world_close(s);
    var ball = cloth;
    ball.weight = 0.5;
    ball.pressure = 1;
    try addMoved(s, ball, &collide.cube_points, &collide.cube_triangles, 0.2, .{ 0, 0.9, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..72) |_| try testing.expect(edilpir_world_run(s, pool));
    try testing.expectApproxEqAbs(0.064, s.volumeOf(&s.cloths.items[0]), 0.006);
    middle = 0;
    for (s.at.items) |p| middle += p[1] / 8;
    try testing.expect(middle > 0.55 and middle < 0.75);
}

test "un grifo que se mueve va dejando el agua por el camino, y el viento se la lleva" {
    var middle: [2]f32 = undefined;
    for (&middle, [_]f32{ 0, 12 }) |*to, wind| {
        const w = open(.{ 0, 0, wind });
        defer edilpir_world_close(w);
        try addMoved(w, liquidBody(0.05, 1), &collide.cube_points, &collide.cube_triangles, 0.1, .{ 0, 5, 0 }, .{ 0, 0, 0 }, &.{});
        for (0..24) |i| {
            const x = @as(f32, @floatFromInt(i + 1)) / 24;
            edilpir_world_carry(w, 0, &.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ x * 3, 0, 0 } });
            try testing.expect(edilpir_world_run(w, null));
        }
        var size: f32 = 0;
        const n = edilpir_world_drops(w, 0, undefined, 0, &size);
        try testing.expect(n > 200);
        const list = try testing.allocator.alloc(P, n);
        defer testing.allocator.free(list);
        _ = edilpir_world_drops(w, 0, list.ptr, n, &size);
        // Va a 3 m/s y el agua sale con su velocidad: toda sigue debajo de él.
        var low: f32 = 9;
        var sum: f32 = 0;
        for (list) |q| {
            if (wind == 0) try testing.expect(@abs(q[0] - 3) < 0.4 and @abs(q[2]) < 0.4);
            low = @min(low, q[1]);
            sum += q[2];
        }
        try testing.expect(low < 2);
        to.* = sum / @as(f32, @floatFromInt(n));
    }
    try testing.expect(@abs(middle[0]) < 0.02 and middle[1] > 0.2);
}

test "un grifo no para, llena el cubo y da lo mismo con cualquier número de hilos" {
    var last: [2][]P = undefined;
    for (&last, [_]usize{ 0, 5 }) |*list, threads| {
        const pool = if (threads > 0) tasks.Pool.open(threads) else null;
        defer if (pool) |p| p.close();
        const w = open(.{ 0, 0, 0 });
        defer edilpir_world_close(w);
        var wall = plain;
        wall.kind = .wall;
        try addMoved(w, wall, &tank_points, &tank_triangles, 0.5, .{ 0, 0, 0 }, .{ 0, 0, 0 }, &.{});
        try addMoved(w, liquidBody(0.04, 1.5), &collide.cube_points, &collide.cube_triangles, 0.1, .{ 0, 1.2, 0 }, .{ 0, 0, 0 }, &.{});
        edilpir_world_aim(w, 1, &.{ 0.3, -1, 0 });
        for (0..36) |_| try testing.expect(edilpir_world_run(w, pool));
        var size: f32 = 0;
        const n = edilpir_world_drops(w, 1, undefined, 0, &size);
        list.* = try testing.allocator.alloc(P, n);
        _ = edilpir_world_drops(w, 1, list.ptr, n, &size);
        // 1,5 s a 1,5 m/s por una boca de unos 5 x 5.
        try testing.expect(n > 1000 and n < 2200);
        for (list.*) |p| try testing.expect(p[1] > -0.01 and @abs(p[0]) < 0.51);
    }
    defer for (last) |x| testing.allocator.free(x);
    try testing.expectEqualSlices(P, last[0], last[1]);
}
