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
const hull = @import("hull.zig");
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
    /// Si es convexo y sencillo. Un obstáculo que se mueve se puede deformar, y no.
    hull: ?hull.Hull = null,
    /// Si es una bola.
    ball: ?hull.Ball = null,
    /// Si es una lámina plana.
    flat: bool = false,
    /// Solo si hay copias, que la comparten.
    field: ?collide.Field = null,

    // Solo de los rígidos.
    inverse_mass: f32 = 0,
    inverse_inertia: Tensor = @splat(0),
    at: V = m.zero,
    turn: Q = .{ 0, 0, 0, 1 },
    speed: V = m.zero,
    spin: V = m.zero,
    last_at: V = m.zero,
    last_turn: Q = .{ 0, 0, 0, 1 },
    /// Cómo estaba girada su forma al empezar.
    first_turn: Q = .{ 0, 0, 0, 1 },
    old_speed: V = m.zero,
    old_spin: V = m.zero,
    start: V = m.zero,
    calm: f32 = 0,
    asleep: bool = false,
    /// Aguanta en el aire hasta que le dan.
    held: bool = false,
    /// Había algo debajo al empezar.
    propped: bool = false,
    /// Ya no está: nadie choca con él.
    gone: bool = false,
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

    /// Una caja que no toca nada.
    fn hide(c: *Collider) void {
        c.low = splat(std.math.inf(f32));
        c.high = splat(-std.math.inf(f32));
        c.rush = 0;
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

/// Lo más que puede alejarse una partícula de una fija: lo que mide la tela entre las dos.
const Tether = struct { pin: u32 = nobody, length: f32 = 0 };
/// Fijas a las que se ata cada una, en direcciones distintas.
const tethers = 6;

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
    /// Cuántos se tocan de verdad en este paso.
    rows: u32 = 0,
    /// Están lejos: en este paso no se van a tocar.
    idle: bool = false,
};

/// Parejas seguidas que hace un solo hilo: las de dentro de una cuadrilla, o las que hay
/// entre dos.
const Gang = struct { a: u32, b: u32, first: u32, count: u32 };
/// Los cuerpos de un montón que caben en una cuadrilla sin partirlo.
const crew = 200;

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
    near: List(u64) = .{},
    /// Dónde van los suyos al juntarlos.
    start: usize = 0,
    sum: f32 = 0,
    failed: bool = false,

    fn deinit(l: *Lane) void {
        inline for (.{ "contacts", "scratch", "seen", "pairs", "patches", "near" }) |f| @field(l, f).deinit(memory.a);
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
    /// Se ha quitado alguno: puede que otro se haya quedado sin apoyo.
    shaken: bool = false,
    /// Los quitados cuyo sitio puede ocupar otro.
    spare: List(u32) = .{},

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
    ties: List([tethers]Tether) = .{},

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
    far: List(u64) = .{},
    used: List(u64) = .{},
    heads: List(u32) = .{},
    next: List(u32) = .{},
    /// Hacia dónde crece el volumen con cada partícula.
    gradient: List(V) = .{},
    liquid: ?Liquid = null,
    rows: List(Row) = .{},
    motions: List(Motion) = .{},
    gangs: Batch(Gang) = .{},
    /// De cada cuerpo: el montón en el que está, y su cuadrilla.
    piles: List(u32) = .{},
    /// Los cuerpos rígidos con forma propia, para reconocer sus copias.
    molds: List(Mold) = .{},
    crews: List(u32) = .{},
    shares: List(u32) = .{},
    sorted: List(Patch) = .{},
    ends: List(u32) = .{},

    const Mold = struct {
        /// De sus triángulos.
        mark: u64,
        collider: u32,
        /// Tres puntos bien separados.
        three: [3]u32,
    };
    const Close = struct {
        a: u32,
        b: u32,
        reach: f32,
        /// Si se pueden tocar aunque todo lo demás siga como va.
        live: bool,
    };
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
        const mark = std.hash.Wyhash.hash(positions.len, std.mem.sliceAsBytes(triangles));
        if (body.kind == .solid) if (try w.copied(mark, positions)) |known| {
            var c = known;
            c.inverse_mass = 1 / body.weight;
            for (0..6) |k| c.inverse_inertia[k] *= c.body.weight / body.weight;
            c.body = body;
            try w.enter(c, wanted.kind == .held);
            return true;
        };
        const shape = try Shape.init(a, positions, triangles);
        if (shape.triangles.len == 0) return false;
        var c: Collider = .{ .body = body, .shape = shape, .samples = &.{}, .spots = &.{}, .radius = 0 };
        c.samples = try sampled(a, &shape);
        c.spots = try a.alloc(V, c.samples.len);
        c.broad = try a.alloc([3]F, (c.samples.len + lanes - 1) / lanes);
        c.spread();
        if (body.kind == .solid) {
            if (!balance(&c)) return false;
        } else {
            c.radius = m.length(shape.high - shape.low) * 0.5;
            c.from = try a.dupe(V, shape.points);
            c.to = try a.dupe(V, shape.points);
        }
        c.hull = try .of(a, &c.shape);
        c.ball = .of(&c.shape);
        c.flat = hull.flat(&c.shape);
        if (c.solid()) try w.molds.append(a, .{ .mark = mark, .collider = @intCast(w.colliders.items.len), .three = apart3(c.shape.points) });
        try w.enter(c, wanted.kind == .held);
        return true;
    }

    fn enter(w: *World, wanted: Collider, held_up: bool) Allocator.Error!void {
        const a = w.arena.allocator();
        var c = wanted;
        c.held = held_up;
        c.asleep = held_up;
        w.unproven = w.unproven or held_up;
        // En un juego se crean y se quitan sin parar: se aprovechan los sitios.
        if (w.spare.pop()) |i| {
            try w.entries.append(a, .{ .collider = i });
            w.colliders.items[i] = c;
            return;
        }
        try w.entries.append(a, .{ .collider = @intCast(w.colliders.items.len) });
        try w.colliders.append(a, c);
    }

    /// Quita un cuerpo o un obstáculo. Su número no lo tendrá otro.
    fn remove(w: *World, index: usize) Allocator.Error!void {
        const i = w.entries.items[index].collider;
        const c = &w.colliders.items[i];
        if (c.gone) return;
        // Lo que descansaba en él se cae.
        for (w.colliders.items) |*o| {
            if (o.asleep and !o.held and !o.gone and meet(o.low, o.high, c.low, c.high, 0.02 + 0.1 * @min(c.radius, o.radius))) o.wake();
        }
        c.gone = true;
        c.asleep = true;
        c.held = false;
        c.moving = false;
        c.hide();
        w.shaken = true;
        // Las copias usan la forma del primero, que se queda.
        for (w.molds.items) |mold| {
            if (mold.collider == i) return;
        }
        if (c.solid()) try w.spare.append(w.arena.allocator(), i);
    }

    /// Un cuerpo igual que otro, movido y girado, usa su misma forma. Con miles de copias
    /// se ahorra prepararla, y sobre todo que todas quepan en la memoria rápida: buscar
    /// los choques tarda la mitad.
    fn copied(w: *World, mark: u64, positions: []const P) Allocator.Error!?Collider {
        const all = w.molds.items;
        for (0..@min(all.len, 32)) |back| {
            const mold = all[all.len - 1 - back];
            if (mold.mark != mark) continue;
            const o = &w.colliders.items[mold.collider];
            const own = o.shape.points;
            if (own.len != positions.len) continue;
            const x = frame(own[mold.three[0]], own[mold.three[1]], own[mold.three[2]]) orelse continue;
            const y = frame(positions[mold.three[0]], positions[mold.three[1]], positions[mold.three[2]]) orelse continue;
            // De los ejes de uno a los del otro.
            var axes: [3]V = undefined;
            for (&axes, 0..) |*axis, k| axis.* = y[0] * splat(x[0][k]) + y[1] * splat(x[1][k]) + y[2] * splat(x[2][k]);
            const turn = turnOf(axes);
            const first: V = positions[mold.three[0]];
            const at = first - turned(turn, own[mold.three[0]]);
            const near = 3e-5 * o.radius + 5e-7 * @reduce(.Max, @abs(first));
            for (own, positions) |p, q| {
                const off = at + turned(turn, p) - @as(V, q);
                if (!(dot(off, off) <= near * near)) break;
            } else {
                if (o.field == null and o.hull == null and o.ball == null) o.field = try .of(w.arena.allocator(), &o.shape);
                var c: Collider = .{ .body = o.body, .field = o.field, .shape = o.shape, .samples = o.samples, .spots = o.spots, .broad = o.broad, .radius = o.radius, .hull = o.hull, .ball = o.ball, .flat = o.flat };
                c.inverse_inertia = o.inverse_inertia;
                c.at = at;
                c.last_at = at;
                c.start = at;
                c.turn = turn;
                c.last_turn = turn;
                c.first_turn = turn;
                c.safe = .{ .at = at, .turn = turn };
                return c;
            }
        }
        return null;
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
            try w.ties.append(a, @splat(.{}));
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
        try w.tie(first, own, body.stretch);
        try w.used.resize(a, w.at.items.len);
        try cloth.triangles.arrange(a, w.used.items, .few);
        try w.entries.append(a, .{ .cloth = @intCast(w.cloths.items.len) });
        try w.cloths.append(a, cloth);
        return true;
    }

    /// Mide por la tela lo que hay desde unas cuantas partículas fijas hasta las demás, y
    /// ata cada una a las que más cerca tiene hacia cada lado. Con hilos solo entre vecinas
    /// el tirón pasa de una a otra en cada vuelta, y con mucho peso no llega a tiempo: la
    /// tela se estiraba como una goma.
    fn tie(w: *World, first: u32, triangles: []const [3]u32, stretch: f32) Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(memory.a);
        defer arena.deinit();
        const a = arena.allocator();
        const at = w.at.items[first..];
        const n = at.len;
        var pins: List(u32) = .{};
        for (w.light.items[first..], 0..) |x, i| if (x == 0) try pins.append(a, @intCast(i));
        if (pins.items.len == 0 or pins.items.len == n) return;

        // Caminos: las aristas, y de punta a punta de cada dos caras vecinas, desdoblándolas.
        const Road = struct { to: u32, length: f32 };
        const roads = try a.alloc(List(Road), n);
        @memset(roads, .{});
        var sides: std.AutoHashMapUnmanaged([2]u32, u32) = .{};
        for (triangles) |t| for (0..3) |k| {
            const x = t[k] - first;
            const y = t[(k + 1) % 3] - first;
            const tip = t[(k + 2) % 3] - first;
            const known = try sides.getOrPut(a, .{ @min(x, y), @max(x, y) });
            const way = at[y] - at[x];
            const long = m.length(way);
            var ends = [2]u32{ x, y };
            var length = long;
            if (known.found_existing) {
                if (!(long > 0)) continue;
                const u = way / splat(long);
                const p = at[tip] - at[x];
                const q = at[known.value_ptr.*] - at[x];
                const along = [2]f32{ dot(p, u), dot(q, u) };
                const high = [2]f32{ m.length(p - u * splat(along[0])), m.length(q - u * splat(along[1])) };
                const sum = high[0] + high[1];
                if (!(sum > 0)) continue;
                const cut = along[0] + (along[1] - along[0]) * high[0] / sum;
                if (cut < 0 or cut > long) continue;
                ends = .{ tip, known.value_ptr.* };
                length = @sqrt(sum * sum + (along[1] - along[0]) * (along[1] - along[0]));
            } else known.value_ptr.* = tip;
            for (ends, [2]u32{ ends[1], ends[0] }) |i, j| try roads[i].append(a, .{ .to = j, .length = length });
        };

        // Las fijas de las que se mide: cada una la más lejana de las ya elegidas, para que
        // rodeen a las demás. En una tela enorme, menos.
        const most = std.math.clamp(2_000_000 / n, 4, 48);
        const fars = try a.alloc(f32, pins.items.len);
        @memset(fars, std.math.inf(f32));
        var from: List(u32) = .{};
        var next: usize = 0;
        while (from.items.len < @min(most, pins.items.len) and fars[next] > 0) {
            const own = pins.items[next];
            try from.append(a, own);
            for (pins.items, fars) |p, *far| far.* = @min(far.*, dot(at[p] - at[own], at[p] - at[own]));
            next = std.mem.indexOfMax(f32, fars);
        }
        const all = try a.alloc(f32, from.items.len * n);
        const Step = struct {
            far: f32,
            to: u32,
            fn less(_: void, x: @This(), y: @This()) std.math.Order {
                return std.math.order(x.far, y.far);
            }
        };
        var queue = std.PriorityQueue(Step, void, Step.less).init(a, {});
        for (from.items, 0..) |own, k| {
            const far = all[k * n ..][0..n];
            @memset(far, std.math.inf(f32));
            far[own] = 0;
            try queue.add(.{ .far = 0, .to = own });
            while (queue.removeOrNull()) |s| {
                if (s.far > far[s.to]) continue;
                for (roads[s.to].items) |road| {
                    const d = s.far + road.length;
                    if (d >= far[road.to]) continue;
                    far[road.to] = d;
                    try queue.add(.{ .far = d, .to = road.to });
                }
            }
        }

        // Una tela elástica da más de sí.
        const slack = 1.01 + stretch * stretch * 0.5;
        for (0..n) |i| {
            if (w.light.items[first + i] == 0) continue;
            var ways: [tethers]V = undefined;
            for (0..tethers) |j| {
                var best = std.math.inf(f32);
                var chosen: usize = 0;
                for (from.items, 0..) |own, k| {
                    const far = all[k * n + i];
                    if (far >= best) continue;
                    const way = m.normalize(at[own] - at[i]);
                    for (ways[0..j]) |other| {
                        if (dot(way, other) > 0.6) break;
                    } else {
                        best = far;
                        chosen = k;
                    }
                }
                if (std.math.isInf(best)) break;
                ways[j] = m.normalize(at[from.items[chosen]] - at[i]);
                w.ties.items[first + i][j] = .{ .pin = first + from.items[chosen], .length = best * slack };
            }
        }
    }

    /// La velocidad que de verdad puede llevar una partícula: si está tirante, no se aleja.
    pub fn held(w: *const World, i: usize, wanted: V) V {
        var speed = wanted;
        for (0..6) |_| for (w.ties.items[i]) |t| {
            if (t.pin == nobody) break;
            const d = w.at.items[i] - w.at.items[t.pin];
            const square = dot(d, d);
            if (square < t.length * t.length * 0.98) continue;
            const away = dot(speed, d);
            if (away > 0) speed -= d * splat(away / square);
        };
        return speed;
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
        tasks.split(w.pool, w.colliders.items.len, 128, Boxes{ .w = w, .share = share }, Boxes.part);
        const all = w.colliders.items;
        if (w.unproven) {
            for (all) |*c| if (c.held) {
                c.propped = w.rests(c);
            };
            w.unproven = false;
        }
        var woken = w.shaken;
        w.shaken = false;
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
            // Cuánto pueden acercarse si nadie más los frena.
            const both_free = x.solid() and y.solid();
            const own = m.length(x.speed - y.speed) + (m.length(x.spin) * x.radius + m.length(y.spin) * y.radius) + 2 * fall;
            const live = !both_free or meet(x.low, x.high, y.low, y.high, x.body.gap + y.body.gap + own * span * 1.5 + 0.02 * @min(x.radius, y.radius));
            try w.close.append(a, .{ .a = i, .b = j, .reach = reach, .live = live });
        }
        try w.quiet();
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
        try w.enlist();
        try w.motions.resize(a, all.len);
        try w.rows.resize(a, w.contacts.items.len);
        try w.drapes.arrange(a, w.used.items, .same);
        try w.neighbors(span, fall);
    }

    /// La caja que ocupa cada uno, y lo deprisa que va.
    const Boxes = struct {
        w: *World,
        share: f32,

        fn part(n: Boxes, _: usize, from: usize, to: usize) void {
            for (n.w.colliders.items[from..to]) |*c| {
                if (c.gone) {
                    c.hide();
                    continue;
                }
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
                        for (c.shape.points, c.from, c.to) |*p, x, y| p.* = x + (y - x) * splat(n.share);
                        c.shape.refit();
                        c.spread();
                    }
                    c.low = c.shape.low;
                    c.high = c.shape.high;
                }
                c.rush = c.pace() + n.w.wallPace(c);
            }
        }
    };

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
        for (all) |*c| if (c.solid() and !c.gone) {
            low = @min(low, c.at);
            high = @max(high, c.at);
        };
        const wide = high - low;
        const axis: usize = if (wide[0] >= wide[1] and wide[0] >= wide[2]) 0 else if (wide[2] >= wide[1]) 2 else 1;
        for (all, 0..) |*c, i| {
            if (c.gone) continue;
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
        tasks.split(w.pool, queue.len, 64, Facing{ .w = w, .axis = axis }, Facing.part);
        for (&w.lanes) |*lane| {
            if (lane.failed) return error.OutOfMemory;
            try w.near.appendSlice(a, lane.near.items);
            lane.near.clearRetainingCapacity();
        }
        // Se ordenan por el segundo y después por el primero, sin cambiar lo que ya está.
        try w.far.resize(a, w.near.items.len);
        try w.ends.resize(a, all.len + 1);
        for ([_]u6{ 0, 32 }) |shift| {
            const ends = w.ends.items;
            @memset(ends, 0);
            for (w.near.items) |both| ends[@as(u32, @truncate(both >> shift)) + 1] += 1;
            for (ends[1..], 0..) |*end, i| end.* += ends[i];
            for (w.near.items) |both| {
                const at = &ends[@as(u32, @truncate(both >> shift))];
                w.far.items[at.*] = both;
                at.* += 1;
            }
            std.mem.swap(List(u64), &w.near, &w.far);
        }
        return w.near.items;
    }

    /// Las parejas que forma cada uno con los que tiene después en la cola.
    const Facing = struct {
        w: *World,
        axis: usize,

        fn part(n: Facing, i: usize, from: usize, to: usize) void {
            const queue = n.w.queue.items;
            const lane = &n.w.lanes[i];
            for (queue[from..to], from + 1..) |*x, next| for (queue[next..]) |*y| {
                if (y.low[n.axis] > x.high[n.axis]) break;
                if (!@reduce(.And, x.low <= y.high) or !@reduce(.And, y.low <= x.high) or !(x.solid or y.solid)) continue;
                lane.near.append(memory.a, @as(u64, @min(x.index, y.index)) << 32 | @max(x.index, y.index)) catch {
                    lane.failed = true;
                    return;
                };
            };
        }
    };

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
        var sum = w.contacts.items.len;
        for (&w.lanes) |*lane| {
            if (lane.failed) return error.OutOfMemory;
            lane.start = sum;
            sum += lane.contacts.items.len;
        }
        const pool = if (sum - w.contacts.items.len < 2000) null else w.pool;
        try w.contacts.resize(a, sum);
        tasks.split(pool, w.lanes.len, 1, w, struct {
            fn part(o: *World, _: usize, from: usize, to: usize) void {
                for (o.lanes[from..to]) |*lane| @memcpy(o.contacts.items[lane.start..][0..lane.contacts.items.len], lane.contacts.items);
            }
        }.part);
        for (&w.lanes) |*lane| {
            const first: u32 = @intCast(lane.start);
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
        if (try w.roll(lane, p) or try w.oppose(lane, p)) return;
        lane.scratch.clearRetainingCapacity();
        try w.probe(lane, p.a, p.b, p.reach);
        try w.probe(lane, p.b, p.a, p.reach);
        try w.reduce(lane, @min(w.colliders.items[p.a].radius, w.colliders.items[p.b].radius));
    }

    /// Choques de una bola con otra, o con algo convexo o plano: se tocan en un punto.
    fn roll(w: *const World, lane: *Lane, p: Close) Allocator.Error!bool {
        const first = w.colliders.items[p.a].ball != null and w.colliders.items[p.b].ball == null;
        const a = if (first) p.a else p.b;
        const b = if (first) p.b else p.a;
        const x = &w.colliders.items[a];
        const y = &w.colliders.items[b];
        const ball = x.ball orelse return false;
        if (y.ball == null and y.hull == null and !y.flat) return false;
        // En los ejes del otro.
        const at = undone(y.turn, x.at + turned(x.turn, ball.center) - y.at);
        const gap = x.body.gap + y.body.gap;
        var c: Contact = .{ .a = .{ .index = a }, .b = .{ .index = b }, .normal = undefined, .gap = gap, .friction = @sqrt(x.body.friction * y.body.friction), .bounce = @max(x.body.bounce, y.body.bounce) };
        if (y.ball) |other| {
            const way = at - other.center;
            const far = m.length(way);
            if (far - ball.radius - other.radius > p.reach) return true;
            c.normal = if (far > 1e-9) way / splat(far) else .{ 0, 1, 0 };
            c.b.spot = other.center + c.normal * splat(other.radius);
        } else {
            const t = y.shape.touch(at, at, p.reach + ball.radius) orelse return true;
            c.normal = t.normal;
            c.b.spot = t.at;
        }
        c.a.spot = ball.center - undone(x.turn, turned(y.turn, c.normal)) * splat(ball.radius);
        try lane.contacts.append(memory.a, c);
        return true;
    }

    /// Choques entre dos cuerpos convexos. Falso si hay que mirarlos como los demás.
    fn oppose(w: *const World, lane: *Lane, p: Close) Allocator.Error!bool {
        const x = &w.colliders.items[p.a];
        const y = &w.colliders.items[p.b];
        const one = &(x.hull orelse return false);
        const two = &(y.hull orelse return false);
        var pose: hull.Pose = .{ .axes = undefined, .offset = undone(x.turn, y.at - x.at) };
        for (&pose.axes, 0..) |*axis, k| {
            var unit = m.zero;
            unit[k] = 1;
            axis.* = undone(x.turn, turned(y.turn, unit));
        }
        // Por los dos lados, cuando se tocan cara con cara: con los puntos de uno solo, una
        // torre alta se mece sin pararse nunca.
        switch (hull.meet(one, two, &pose, p.reach)) {
            .apart => return true,
            .other => return false,
            .edge => |e| {
                try lane.contacts.append(memory.a, .{
                    .a = .{ .index = p.a, .spot = e.points[0] },
                    .b = .{ .index = p.b, .spot = e.points[1] },
                    .normal = undone(y.turn, turned(x.turn, -e.normal)),
                    .gap = x.body.gap + y.body.gap,
                    .friction = @sqrt(x.body.friction * y.body.friction),
                    .bounce = @max(x.body.bounce, y.body.bounce),
                });
            },
            .face => |both| for (both) |maybe| if (maybe) |f| {
                for (f.points[0..f.count]) |spots| try lane.contacts.append(memory.a, .{
                    .a = .{ .index = if (f.second) p.a else p.b, .spot = spots[0] },
                    .b = .{ .index = if (f.second) p.b else p.a, .spot = spots[1] },
                    .normal = f.normal,
                    .gap = x.body.gap + y.body.gap,
                    .friction = @sqrt(x.body.friction * y.body.friction),
                    .bounce = @max(x.body.bounce, y.body.bounce),
                });
            },
        }
        return true;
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
            if (y.field) |*f| if (@reduce(.Or, inside)) {
                inside = @select(bool, f.near(&.{ place[0], place[1], place[2] }, reach), inside, @as(@Vector(lanes, bool), @splat(false)));
            };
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
        y.shape.touches(&caught.at, wanted, from, reach, y.moving, &found);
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

        /// Ninguna se aleja de las fijas más de lo que da la tela.
        fn hold(n: Now, _: usize, from: usize, to: usize) void {
            const w = n.w;
            for (w.at.items[from..to], w.ties.items[from..to]) |*p, *own| for (own) |t| {
                if (t.pin == nobody) break;
                const d = w.at.items[t.pin] - p.*;
                const square = dot(d, d);
                if (square > t.length * t.length) p.* += d * splat(1 - t.length / @sqrt(square));
            };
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

        /// Qué choques se tocan, y qué parejas ni se acercan.
        fn feel(n: Now, patches: []Patch) void {
            for (patches) |*p| {
                const all = n.w.contacts.items[p.first..][0..p.count];
                var least = std.math.inf(f32);
                for (all) |*c| {
                    const far = n.w.apart(c, n.since).distance;
                    c.touching = far < 0;
                    least = @min(least, far);
                }
                // Corregir a los demás los mueve mucho menos que esto.
                const a = &n.w.colliders.items[all[0].a.index];
                const b = &n.w.colliders.items[all[0].b.index];
                p.idle = least > 0.1 * if (!a.solid()) b.radius else if (!b.solid()) a.radius else @min(a.radius, b.radius);
            }
        }
        fn feelSolids(n: Now, _: usize, from: usize, to: usize) void {
            feel(n, n.w.solids.items.items[from..to]);
        }
        fn feelDrapes(n: Now, _: usize, from: usize, to: usize) void {
            for (n.w.drapes.items.items[from..to]) |p| for (n.w.contacts.items[p.first..][0..p.count]) |*c| {
                c.touching = n.w.apart(c, n.since).distance < 0;
            };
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

    /// Pasa `rounds` veces por todas las parejas de cuerpos, una vez en cada sentido.
    fn chase(w: *World, now: Now, rounds: usize, backwards: bool, comptime body: fn (Now, *Patch, bool) void) void {
        const all = w.solids.items.items;
        const part = struct {
            fn part(n: Now, _: usize, gangs: []const Gang, back: bool) void {
                for (gangs) |g| {
                    const own = n.w.solids.items.items[g.first..][0..g.count];
                    for (0..own.len) |i| body(n, &own[if (back) own.len - 1 - i else i], back);
                }
            }
        }.part;
        // Por unas pocas parejas no merece la pena llamar a nadie.
        const pool = if (all.len < 32) null else w.pool;
        const grain = @max(1, w.gangs.items.items.len * 8 / @max(all.len, 1));
        for (0..rounds) |round| w.gangs.sweep(pool, grain, backwards != (round % 2 == 1), now, part);
    }

    /// El primero del montón de uno. Deja más corto el camino.
    fn root(piles: []u32, from: u32) u32 {
        var i = from;
        while (piles[i] != i) : (i = piles[i]) piles[i] = piles[piles[i]];
        return i;
    }

    /// Quita las parejas de los grupos en los que nadie puede tocar a nadie: las cosas que
    /// caen a la par van deprisa y muy juntas, pero no se acercan. Basta que uno del grupo
    /// pueda chocar para mirarlos todos, porque al frenar él le alcanzan los de detrás.
    fn quiet(w: *World) Allocator.Error!void {
        const a = w.arena.allocator();
        const count = w.colliders.items.len;
        try w.piles.resize(a, count);
        try w.shares.resize(a, count);
        const piles = w.piles.items;
        const lively = w.shares.items;
        for (piles, 0..) |*p, i| p.* = @intCast(i);
        @memset(lively, 0);
        const all = w.colliders.items;
        for (w.close.items) |p| if (all[p.a].free() and all[p.b].free()) {
            const x = root(piles, p.a);
            const y = root(piles, p.b);
            piles[@max(x, y)] = @min(x, y);
        };
        for (w.close.items) |p| if (p.live) for ([2]u32{ p.a, p.b }) |i| if (all[i].free()) {
            lively[root(piles, i)] = 1;
        };
        var kept: usize = 0;
        for (w.close.items) |p| {
            if (lively[root(piles, if (all[p.a].free()) p.a else p.b)] == 0) continue;
            w.close.items[kept] = p;
            kept += 1;
        }
        w.close.shrinkRetainingCapacity(kept);
    }

    /// Reparte las parejas de cuerpos en cuadrillas, para que los hilos no tengan que
    /// esperarse a cada paso. Los montones que no se tocan entre sí van enteros, y sale lo
    /// mismo que de una en una. Los grandes se parten en columnas: así el peso de una pila
    /// sigue llegando de arriba abajo en cada vuelta. Después van las parejas que hay
    /// entre dos columnas.
    fn enlist(w: *World) Allocator.Error!void {
        const a = w.arena.allocator();
        const bodies = w.colliders.items;
        const first: u32 = @intCast(w.at.items.len);
        const all = w.solids.items.items;
        try w.piles.resize(a, bodies.len);
        try w.crews.resize(a, bodies.len);
        const piles = w.piles.items;
        const crews = w.crews.items;
        for (piles, 0..) |*p, i| p.* = @intCast(i);
        for (all) |p| if (p.a != nobody and p.b != nobody) {
            const x = root(piles, p.a - first);
            const y = root(piles, p.b - first);
            piles[@max(x, y)] = @min(x, y);
        };
        // Cuántos hay en cada montón, y lo que miden los de los grandes.
        try w.shares.resize(a, bodies.len);
        const shares = w.shares.items;
        @memset(shares, 0);
        for (bodies, piles, 0..) |*c, *p, i| {
            p.* = root(piles, @intCast(i));
            shares[p.*] += @intFromBool(c.free());
        }
        var size: f32 = 0;
        var many: f32 = 0;
        for (bodies, piles) |*c, p| if (c.free() and shares[p] > crew) {
            size += c.radius;
            many += 1;
        };
        const cell = splat(@max(size / @max(many, 1) * 4, 1e-6));
        var cells: std.AutoHashMapUnmanaged([2]i32, u32) = .{};
        defer cells.deinit(memory.a);
        var count: u32 = 0;
        for (bodies, piles, crews, 0..) |*c, p, *own, i| {
            own.* = nobody;
            if (!c.free()) continue;
            if (shares[p] > crew) {
                const q = @max(@min(@floor(c.at / cell), splat(1e9)), splat(-1e9));
                const known = try cells.getOrPut(memory.a, .{ @intFromFloat(q[0]), @intFromFloat(q[2]) });
                if (!known.found_existing) {
                    known.value_ptr.* = count;
                    count += 1;
                }
                own.* = known.value_ptr.*;
            } else if (p == i or crews[p] == nobody) {
                own.* = count;
                crews[p] = count;
                count += 1;
            } else own.* = crews[p];
        }
        // Se ordenan por cuadrillas sin cambiar el orden de dentro: primero por la segunda
        // y luego por la primera.
        try w.sorted.resize(a, all.len);
        try w.ends.resize(a, count + 1);
        const sides = struct {
            fn sides(own: []const u32, base: u32, p: Patch) [2]u32 {
                const x = if (p.a == nobody) own[p.b - base] else own[p.a - base];
                const y = if (p.b == nobody) x else own[p.b - base];
                return .{ @min(x, y), @max(x, y) };
            }
        }.sides;
        for ([2]usize{ 1, 0 }) |k| {
            const from = w.solids.items.items;
            const ends = w.ends.items;
            @memset(ends, 0);
            for (from) |p| ends[sides(crews, first, p)[k] + 1] += 1;
            for (ends[1..], 0..) |*end, i| end.* += ends[i];
            for (from) |p| {
                const at = &ends[sides(crews, first, p)[k]];
                w.sorted.items[at.*] = p;
                at.* += 1;
            }
            std.mem.swap(List(Patch), &w.sorted, &w.solids.items);
        }
        const gangs = &w.gangs.items;
        gangs.clearRetainingCapacity();
        for ([2]bool{ true, false }) |inside| {
            var i: u32 = 0;
            const sorted = w.solids.items.items;
            while (i < sorted.len) {
                const own = sides(crews, first, sorted[i]);
                const start = i;
                while (i < sorted.len and std.meta.eql(sides(crews, first, sorted[i]), own)) i += 1;
                if ((own[0] == own[1]) != inside) continue;
                try gangs.append(a, .{ .a = own[0], .b = if (inside) nobody else own[1], .first = start, .count = i - start });
            }
        }
        try w.used.resize(a, @max(w.used.items.len, count));
        try w.gangs.arrange(a, w.used.items, .few);
    }

    fn correct(n: Now, p: *Patch, back: bool) void {
        if (p.idle) return;
        const all = n.w.contacts.items[p.first..][0..p.count];
        for (0..all.len) |k| n.w.solve(&all[if (back) all.len - 1 - k else k], n.since);
    }

    /// Prepara las filas de unas parejas.
    fn prepare(n: Now, _: usize, from: usize, to: usize) void {
        const w = n.w;
        for (w.solids.items.items[from..to]) |*p| {
            p.rows = 0;
            if (p.idle) continue;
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
        tasks.split(w.pool, count, 1024, now, Now.hold);
        w.pairs.sweep(w.pool, 256, backwards, now, Now.rub);
        tasks.split(w.pool, w.solids.items.items.len, 32, now, Now.feelSolids);
        tasks.split(w.pool, w.drapes.items.items.len, 256, now, Now.feelDrapes);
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

/// Tres puntos que marcan bien cómo está girada una forma.
fn apart3(points: []const V) [3]u32 {
    var out: [3]u32 = @splat(0);
    var most: f32 = 0;
    for (points, 0..) |p, i| {
        const d = m.length(p - points[0]);
        if (d > most) {
            most = d;
            out[1] = @intCast(i);
        }
    }
    const along = m.normalize(points[out[1]] - points[0]);
    most = 0;
    for (points, 0..) |p, i| {
        const d = m.length(cross(p - points[0], along));
        if (d > most) {
            most = d;
            out[2] = @intCast(i);
        }
    }
    return out;
}

/// Tres ejes que salen de tres puntos.
fn frame(a: V, b: V, c: V) ?[3]V {
    const x = m.normalize(b - a);
    const z = m.normalize(cross(x, c - a));
    if (!(dot(z, z) > 0.5)) return null;
    return .{ x, cross(z, x), z };
}

/// El giro que lleva los ejes del mundo a esos.
/// Un giro detrás de otro.
fn after(a: Q, b: Q) Q {
    const u: V = .{ a[0], a[1], a[2] };
    const v: V = .{ b[0], b[1], b[2] };
    const s = u * splat(b[3]) + v * splat(a[3]) + cross(u, v);
    return .{ s[0], s[1], s[2], a[3] * b[3] - dot(u, v) };
}

fn turnOf(axes: [3]V) Q {
    const t = axes[0][0] + axes[1][1] + axes[2][2];
    var q: Q = undefined;
    if (t > 0) {
        q = .{ axes[1][2] - axes[2][1], axes[2][0] - axes[0][2], axes[0][1] - axes[1][0], 1 + t };
    } else {
        var i: usize = if (axes[1][1] > axes[0][0]) 1 else 0;
        if (axes[2][2] > axes[i][i]) i = 2;
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        var all: [4]f32 = undefined;
        all[i] = 1 + axes[i][i] - axes[j][j] - axes[k][k];
        all[j] = axes[i][j] + axes[j][i];
        all[k] = axes[i][k] + axes[k][i];
        all[3] = axes[j][k] - axes[k][j];
        q = all;
    }
    return q / @as(Q, @splat(@sqrt(@reduce(.Add, q * q))));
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
            c.hull = null;
            c.ball = null;
            c.flat = false;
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

/// Qué parte de alguien de pie está dentro de algún líquido, y a qué velocidad va.
export fn edilpir_world_wet(w: *const World, feet: *const P, radius: f32, height: f32, flow: *P) f32 {
    flow.* = m.zero;
    const l = if (w.liquid) |*l| l else return 0;
    const found = l.soak(feet.*, radius, height);
    flow.* = found.flow;
    return found.share;
}

/// Suma una velocidad a un cuerpo rígido, y lo despierta.
export fn edilpir_world_kick(w: *World, index: usize, speed: *const P) void {
    const c = &w.colliders.items[w.entries.items[index].collider];
    c.wake();
    c.speed += @as(V, speed.*);
}

/// Pone a un cuerpo rígido la velocidad y el giro (en radianes por segundo) que se den. Lo
/// que no sea un número se queda como está.
export fn edilpir_world_drive(w: *World, index: usize, speed: *const P, spin: *const P) void {
    const c = &w.colliders.items[w.entries.items[index].collider];
    c.wake();
    for (0..3) |k| {
        if (std.math.isFinite(speed[k])) c.speed[k] = speed[k];
        if (std.math.isFinite(spin[k])) c.spin[k] = spin[k];
    }
}

/// Lleva de golpe un cuerpo rígido a donde se diga, como lo cuenta `edilpir_world_place`, y lo
/// deja quieto.
export fn edilpir_world_seat(w: *World, index: usize, place: *const m.Affine) void {
    const c = &w.colliders.items[w.entries.items[index].collider];
    c.wake();
    c.at = @as(V, m.vector(place, c.start)) + @as(V, place[3]);
    c.turn = after(turnOf(.{ place[0], place[1], place[2] }), c.first_turn);
    c.last_at = c.at;
    c.last_turn = c.turn;
    c.safe = .{ .at = c.at, .turn = c.turn };
    c.speed = m.zero;
    c.spin = m.zero;
}

/// Quita un cuerpo rígido o un obstáculo. Falso si falta memoria.
export fn edilpir_world_remove(w: *World, index: usize) bool {
    w.remove(index) catch return false;
    return true;
}

/// Lo que se ha movido un cuerpo rígido desde el comienzo.
export fn edilpir_world_place(w: *const World, index: usize, out: *m.Affine) void {
    const c = &w.colliders.items[w.entries.items[index].collider];
    for (out[0..3], 0..) |*axis, k| {
        var unit = m.zero;
        unit[k] = 1;
        axis.* = turned(c.turn, undone(c.first_turn, unit));
    }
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

test "se quitan, se añaden y se llevan de un sitio a otro con todo en marcha" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    const run = struct {
        fn run(o: *World, frames: usize) !void {
            for (0..frames) |_| try testing.expect(edilpir_world_run(o, null));
        }
    }.run;
    const box = struct {
        fn add(o: *World, at: P) !void {
            try addMoved(o, plain, &collide.cube_points, &collide.cube_triangles, 0.5, at, .{ 0, 0, 0 }, &.{});
        }
    };
    try addFloor(w);
    for (0..3) |i| try box.add(w, .{ 0, 0.51 + 1.01 * @as(f32, @floatFromInt(i)), 0 });
    try run(w, 60);
    try testing.expect(w.colliders.items[3].asleep);
    // Sin el de abajo, los otros dos bajan.
    try testing.expect(edilpir_world_remove(w, 1) and edilpir_world_remove(w, 1));
    try run(w, 60);
    try testing.expectApproxEqAbs(0.51, placeOfBody(w, 2)[1], 0.02);
    try testing.expectApproxEqAbs(1.52, placeOfBody(w, 3)[1], 0.03);
    // Las copias nuevas chocan, y su sitio se aprovecha; el del primero, no, que da la forma.
    for (4..40) |i| {
        try box.add(w, .{ 0, 4, 0 });
        try run(w, 2);
        if (i < 39) try testing.expect(edilpir_world_remove(w, i));
    }
    try testing.expect(w.colliders.items.len == 5);
    try run(w, 60);
    try testing.expectApproxEqAbs(2.53, placeOfBody(w, 39)[1], 0.05);
    // De golpe a otro sitio, girado, y vuelve a caer.
    const place: m.Affine = .{ .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 5, 3, 2 } };
    edilpir_world_seat(w, 39, &place);
    var out: m.Affine = undefined;
    edilpir_world_place(w, 39, &out);
    for (out, place) |x, y| for (x, y) |p, q| try testing.expectApproxEqAbs(q, p, 1e-4);
    try run(w, 48);
    edilpir_world_place(w, 39, &out);
    try testing.expectApproxEqAbs(0.51, placeOfBody(w, 39)[1], 0.01);
    // Con una velocidad a lo ancho sigue cayendo por su cuenta.
    const nan = std.math.nan(f32);
    edilpir_world_seat(w, 39, &.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 2, 5 } });
    const from = placeOfBody(w, 39);
    for (0..12) |_| {
        edilpir_world_drive(w, 39, &.{ 2, nan, nan }, &.{ nan, 1, nan });
        try run(w, 1);
    }
    const to = placeOfBody(w, 39);
    try testing.expectApproxEqAbs(1, to[0] - from[0], 0.02);
    try testing.expectApproxEqAbs(-1.2, to[1] - from[1], 0.1);
    edilpir_world_place(w, 39, &out);
    try testing.expectApproxEqAbs(@cos(0.5), out[0][0], 0.02);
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

test "las bolas ruedan, chocan entre sí y se quedan sobre el suelo" {
    // Una esfera de paralelos y meridianos.
    const wide = 20;
    const tall = 12;
    var points: [wide * (tall - 1) + 2]P = undefined;
    var triangles: [wide * (tall - 1) * 2][3]u32 = undefined;
    points[points.len - 2] = .{ 0, 1, 0 };
    points[points.len - 1] = .{ 0, -1, 0 };
    for (points[0 .. points.len - 2], 0..) |*p, i| {
        const u = @as(f32, @floatFromInt(i % wide)) / wide * std.math.tau;
        const v = @as(f32, @floatFromInt(i / wide + 1)) / tall * std.math.pi;
        p.* = .{ @cos(u) * @sin(v), @cos(v), @sin(u) * @sin(v) };
    }
    var n: usize = 0;
    for (0..wide) |i| {
        const next = (i + 1) % wide;
        triangles[n] = .{ points.len - 2, @intCast(next), @intCast(i) };
        triangles[n + 1] = .{ points.len - 1, @intCast((tall - 2) * wide + i), @intCast((tall - 2) * wide + next) };
        n += 2;
        for (0..tall - 2) |j| {
            const x: u32 = @intCast(j * wide + i);
            const y: u32 = @intCast(j * wide + next);
            triangles[n] = .{ x, y, y + wide };
            triangles[n + 1] = .{ x, y + wide, x + wide };
            n += 2;
        }
    }
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    var ball = plain;
    ball.gap = 0;
    for ([_]P{ .{ 0, 0.3, 0 }, .{ 2, 0.3, 0 }, .{ 2.02, 0.95, 0.01 } }) |at| try addMoved(w, ball, &points, &triangles, 0.3, at, .{ 0.3, 0, 0 }, &.{});
    try testing.expect(w.colliders.items[1].ball != null and w.colliders.items[0].flat and w.colliders.items[0].ball == null);
    // Resbalando a 1 m/s acaba rodando a 5/7 de eso.
    w.colliders.items[1].speed = .{ 0, 0, 1 };
    for (0..24) |_| try testing.expect(edilpir_world_run(w, null));
    const rolling = &w.colliders.items[1];
    try testing.expectApproxEqAbs(5.0 / 7.0, rolling.speed[2], 0.05);
    try testing.expectApproxEqAbs(rolling.speed[2], rolling.spin[0] * 0.3, 0.04);
    for (0..100) |_| try testing.expect(edilpir_world_run(w, null));
    for (w.colliders.items[1..], 0..) |*c, i| {
        try testing.expectApproxEqAbs(0.3, c.at[1], 0.02);
        for (w.colliders.items[i + 2 ..]) |*o| try testing.expect(m.length(c.at - o.at) > 0.57);
    }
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
        try testing.expect(w.pairs.items.items.len > 256 and w.solids.items.items.len > 30 and w.drapes.items.items.len > 128);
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
            through = 0;
            for (l.drops.items) |d| {
                const s = &l.drapes.items[0].wall.shape;
                const t = s.touch(d.at, d.at + V{ 0, 9, 0 }, 9) orelse {
                    through += 1;
                    continue;
                };
                // Lo que salpica por encima del borde no la ha atravesado.
                const out = @max(@abs(d.at[0]), @abs(d.at[2])) > 1;
                if (!out and dot(d.at - t.at, V{ 0, 1, 0 }) < 0) through += 1;
            }
        }
        try testing.expect(all > 500 and through * 100 < all);
        // Empieza a 0,3 m. Con 175 kilos encima cede muy poco: no es de goma.
        try testing.expect(w.at.items[220][1] < 0.3 and w.at.items[220][1] > 0.26);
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

test "las copias comparten forma, giradas o no, y caen como si no lo hicieran" {
    const turns = [_]P{ .{ 0, 0, 0 }, .{ 0.4, 1.1, -0.7 }, .{ 3.1, 0.2, 0 }, .{ 0, std.math.pi, 0 }, .{ -1.2, 0, 2.9 } };
    var ends: [2][turns.len]V = undefined;
    for (&ends, 0..) |*list, apart_| {
        const w = open(.{ 0, 0, 0 });
        defer edilpir_world_close(w);
        try addFloor(w);
        for (turns, 0..) |turn, i| {
            try addMoved(w, plain, &collide.cube_points, &collide.cube_triangles, 0.2, .{ @floatFromInt(i * 2), 0.8, 0 }, turn, &.{});
            // Sin moldes que mirar, cada una se hace la suya.
            if (apart_ == 1) w.molds.clearRetainingCapacity();
        }
        if (apart_ == 0) try testing.expectEqual(1, w.molds.items.len);
        for (0..turns.len) |i| {
            var place: m.Affine = undefined;
            edilpir_world_place(w, i + 1, &place);
            const p: V = .{ 1, 2, 3 };
            try testing.expect(m.length(m.vector(&place, p) + @as(V, place[3]) - p) < 1e-4);
        }
        for (0..60) |_| try testing.expect(edilpir_world_run(w, null));
        for (list, 0..) |*at, i| at.* = placeOfBody(w, i + 1);
    }
    for (ends[0], ends[1]) |x, y| {
        try testing.expectApproxEqAbs(0.2, x[1], 0.02);
        try testing.expect(m.length(x - y) < 0.25);
    }
    // Un reflejo, o una más ancha, no son copias.
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    const wedge = [_]P{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 2, 0 }, .{ 0, 0, 3 } };
    const faces = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 0, 3, 2 }, .{ 1, 2, 3 } };
    var other = wedge;
    try addMoved(w, plain, &wedge, &faces, 0.2, .{ 0, 1, 0 }, .{ 0, 0, 0 }, &.{});
    for (&other) |*p| p[0] = -p[0];
    try addMoved(w, plain, &other, &faces, 0.2, .{ 2, 1, 0 }, .{ 0, 0, 0 }, &.{});
    for (&other) |*p| p[0] *= -1.01;
    try addMoved(w, plain, &other, &faces, 0.2, .{ 4, 1, 0 }, .{ 0, 0, 0 }, &.{});
    try testing.expectEqual(3, w.molds.items.len);
}

test "el agua que cae de alto no gana energía al chocar" {
    const pool = tasks.Pool.open(6);
    defer pool.close();
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    try addMoved(w, liquidBody(0.08, 0), &collide.cube_points, &collide.cube_triangles, 0.4, .{ 0, 3.4, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..30) |_| {
        try testing.expect(edilpir_world_run(w, pool));
        for (w.liquid.?.drops.items) |d| {
            // La más alta empieza a 3,8 m.
            try testing.expect(dot(d.speed, d.speed) / 2 + 9.81 * d.at[1] < 9.81 * 3.8 * 1.06);
        }
    }
}

test "un golpe lo lanza y lo que se lleva a otro sitio cae allí" {
    const w = open(.{ 0, 0, 0 });
    defer edilpir_world_close(w);
    try addFloor(w);
    const corners = [_]P{ .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 }, .{ -1, -1, 1 }, .{ 1, -1, 1 }, .{ 1, 1, 1 }, .{ -1, 1, 1 } };
    const faces = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 4, 5, 6 }, .{ 4, 6, 7 }, .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 3, 6, 2 }, .{ 3, 7, 6 }, .{ 0, 4, 7 }, .{ 0, 7, 3 }, .{ 1, 2, 6 }, .{ 1, 6, 5 } };
    try addMoved(w, plain, &corners, &faces, 0.25, .{ 0, 0.26, 0 }, .{ 0, 0, 0 }, &.{});
    for (0..48) |_| try testing.expect(edilpir_world_run(w, null));
    edilpir_world_kick(w, 1, &.{ 0, 5, 0 });
    for (0..10) |_| try testing.expect(edilpir_world_run(w, null));
    // Media g por t al cuadrado: 0,25 + 5 · 0,417 - 0,85.
    try testing.expectApproxEqAbs(1.48, placeOfBody(w, 1)[1], 0.08);
    edilpir_world_seat(w, 1, &.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 3, 1, 0 } });
    for (0..60) |_| try testing.expect(edilpir_world_run(w, null));
    const at = placeOfBody(w, 1);
    try testing.expect(@abs(at[0] - 3) < 0.05 and @abs(at[1] - 0.25) < 0.02);
}
