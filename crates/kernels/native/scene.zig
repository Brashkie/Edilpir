//! El documento: objetos, animación, selección e historial.
//!
//! La memoria de todo esto es del núcleo. Los objetos se comparten entre los pasos
//! del historial y se copian al cambiarlos. Las mallas y las imágenes, que son
//! inmutables, las crea quien llama: aquí se guarda una referencia a cada una, que
//! se comparte y se suelta por medio de `Hooks`.
//!
//! Las estructuras coinciden con las de `crates/scene`, que comprueba sus tamaños.

const std = @import("std");
const compose = @import("compose.zig");
const memory = @import("memory.zig");
const m = @import("math.zig");
const Node = @import("shader.zig").Node;
const Hair = @import("hair.zig").Hair;
const Guide = @import("hair.zig").Guide;
const Swarm = @import("swarm.zig").Swarm;
const Clones = @import("clones.zig").Clones;
const Letters = @import("letters.zig").Letters;
const Curve = @import("knots.zig").Curve;
const Knot = @import("knots.zig").Knot;
const Lens = @import("lens.zig").Lens;
const Track = @import("track.zig").Track;
const Joint = @import("skeleton.zig").Joint;
const P = m.P;
const a = memory.a;
const must = memory.must;

/// Referencia a algo que no es del núcleo. Dos iguales son lo mismo.
const Token = usize;
const Kind = enum(u32) { mesh, texture, skin, painted };

const Hooks = extern struct {
    /// Otra referencia a lo mismo.
    share: *const fn (kind: Kind, from: *const Token) callconv(.c) Token,
    drop: *const fn (kind: Kind, token: *Token) callconv(.c) void,
    /// Lo que ocupa una malla o un reparto, sin lo que comparte con otro.
    bytes: *const fn (kind: Kind, token: *const Token, other: ?*const Token) callconv(.c) usize,
};

var hooks: Hooks = undefined;

/// Hay que llamarla antes que a ninguna otra.
export fn edilpir_scene_hooks(table: *const Hooks) void {
    hooks = table.*;
}

// ------------------------------------------------------------ textos y huesos

/// Lista con varios dueños que no cambia de tamaño. Vacía es nula.
fn Shared(comptime T: type) type {
    return extern struct {
        items: ?[*]T = null,
        len: usize = 0,

        const Self = @This();
        /// Delante de los elementos, alineado para cualquiera de ellos.
        const head = 16;

        fn block(s: Self) []align(16) u8 {
            const start: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(s.items.?)) - head);
            return start[0 .. head + s.len * @sizeOf(T)];
        }

        fn refs(s: Self) *memory.Count {
            return @ptrCast(s.block().ptr);
        }

        pub fn slice(s: Self) []T {
            return if (s.items) |p| p[0..s.len] else &.{};
        }

        fn alloc(len: usize) Self {
            if (len == 0) return .{};
            const bytes = must(a.alignedAlloc(u8, 16, head + len * @sizeOf(T)));
            const s: Self = .{ .items = @ptrCast(@alignCast(bytes.ptr + head)), .len = len };
            s.refs().* = .init(1);
            return s;
        }

        fn retain(s: Self) Self {
            if (s.items != null) memory.retain(s.refs());
            return s;
        }

        fn release(s: *Self) void {
            if (s.items != null and memory.release(s.refs())) {
                if (T == Bone) for (s.slice()) |*b| b.release();
                a.free(s.block());
            }
            s.* = .{};
        }

        /// Los elementos, para cambiarlos sin que lo noten los demás dueños.
        fn own(s: *Self) []T {
            if (s.items == null or memory.single(s.refs())) return s.slice();
            const new = alloc(s.len);
            @memcpy(new.slice(), s.slice());
            if (T == Bone) for (new.slice()) |b| b.retain();
            s.release();
            s.* = new;
            return s.slice();
        }
    };
}

const Text = Shared(u8);

fn text(bytes: []const u8) Text {
    const t = Text.alloc(bytes.len);
    @memcpy(t.slice(), bytes);
    return t;
}

const none = std.math.maxInt(u32);

const Bone = extern struct {
    name: Text,
    track: Track,
    head: P,
    tail: P,
    turn: P,
    parent: u32,

    fn retain(b: Bone) void {
        _ = b.name.retain();
        _ = b.track.retain();
    }

    fn release(b: *Bone) void {
        b.name.release();
        b.track.release();
    }

    fn equal(x: Bone, y: Bone) bool {
        return std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.parent == y.parent and
            alike(x.head, y.head) and alike(x.tail, y.tail) and x.track.equal(y.track) and
            // Con claves, el giro solo dice en qué fotograma se está.
            (!x.track.isEmpty() or alike(x.turn, y.turn));
    }
};

const Bones = Shared(Bone);

fn alike(x: anytype, y: @TypeOf(x)) bool {
    return std.meta.eql(x, y);
}

// ------------------------------------------------------------------- objetos

pub const Material = extern struct {
    color: [3]f32,
    metallic: f32,
    roughness: f32,
    emission: f32,
    glass: f32,
    ior: f32,
    pattern: u32,
    second: [3]f32,
    pattern_scale: f32,
    mapped: bool,
    relief: f32,

    /// Lo que se puede animar, en el orden de `Material::to_values`.
    fn animated(o: *Material) [animated_values]*f32 {
        return .{ &o.color[0], &o.color[1], &o.color[2], &o.metallic, &o.roughness, &o.emission, &o.glass, &o.ior, &o.second[0], &o.second[1], &o.second[2], &o.pattern_scale, &o.relief };
    }
};

/// Los de un material y los del mundo son los mismos por casualidad.
const animated_values = 13;

pub const Modifiers = extern struct {
    mirror: [3]bool,
    smooth: u32,
    count: u32,
    offset: P,
    round: f32,
    steps: u32,
    thick: f32,
    axis: u32,
    twist: f32,
    taper: f32,
    ring: u32,
    radius: f32,
    bend: f32,
    lean: f32,
    bumps: f32,
    grain: f32,

    pub fn active(o: Modifiers) bool {
        return o.mirror[0] or o.mirror[1] or o.mirror[2] or o.smooth > 0 or o.count > 1 or
            o.round > 0 or o.thick != 0 or o.twist != 0 or o.taper != 0 or o.ring > 1 or
            o.bend != 0 or o.bumps != 0;
    }
};

/// Qué es en la simulación y cómo se comporta: `Body` de `physics.zig`.
pub const Physics = extern struct { kind: u32, values: [8]f32 };

/// A qué objeto corta este, si es una pieza que corta a otro, y si se suma, se resta o
/// deja lo común.
pub const Link = extern struct { with: u32 = none, how: u32 = 0 };

/// Posición, giro y escala.
const Pose = [9]f32;

/// De quién depende un objeto. `Object.transform` dice siempre dónde está en el mundo, y
/// `Scene.follow` la pone al día cuando el padre se mueve. Las claves de un hijo guardan
/// `own`, así que si el padre también está animado los dos movimientos se suman.
pub const Family = extern struct {
    parent: u32 = none,
    /// Dónde estaba el padre al emparentarlo: mientras siga ahí, `own` es el sitio del mundo.
    hold: Pose = @splat(0),
    own: Pose = @splat(0),
    /// Dónde lo dejó `follow` y dónde estaba entonces el padre. Si ya no está ahí, es que lo
    /// ha movido alguien.
    placed: Pose = @splat(0),
    anchor: Pose = @splat(0),
};

/// Lo que hace un objeto cuando se juega. Coincide con `Role` en `crates/scene/src/role.rs`,
/// que explica cada clase.
pub const Role = extern struct {
    kind: u32 = 0,
    axis: u32 = 1,
    amount: f32 = 0,
    speed: f32 = 0,
};

/// Lleva algo del sitio de `from` al de `to`. No puede torcer: con una escala distinta en
/// cada eje y un giro de por medio, la forma se conserva y solo cambian el sitio y el tamaño.
fn carry(from: *const Pose, to: *const Pose, pose: *const Pose) Pose {
    if (alike(from.*, to.*)) return pose.*;
    const ratio = struct {
        fn f(x: f32, y: f32) f32 {
            return if (@abs(y) < 1e-12) 1 else x / y;
        }
    }.f;
    var old: m.Affine = undefined;
    var new: m.Affine = undefined;
    var turn: m.Affine = undefined;
    m.rotation(from[3..6], &old);
    m.rotation(to[3..6], &new);
    m.rotation(pose[3..6], &turn);
    const away = @as(m.V, pose[0..3].*) - @as(m.V, from[0..3].*);
    var inside: P = undefined;
    for (&inside, 0..) |*x, i| x.* = m.dot(old[i], away) * ratio(to[6 + i], from[6 + i]);
    var out: Pose = undefined;
    out[0..3].* = @as(m.V, to[0..3].*) + m.vector(&new, inside);
    for (turn[0..3]) |*axis| {
        const v: m.V = axis.*;
        axis.* = m.vector(&new, .{ m.dot(old[0], v), m.dot(old[1], v), m.dot(old[2], v) });
    }
    var angles: P = undefined;
    m.euler(&turn, &angles);
    m.nearestTurn(&angles, pose[3..6], out[3..6]);
    for (out[6..], 0..) |*x, i| x.* = pose[6 + i] * ratio(to[6 + i], from[6 + i]);
    return out;
}

var pool: memory.Pool(Object) = .{};

pub const Object = extern struct {
    refs: memory.Count,
    /// Lo que sigue es lo que ve quien llama, que empieza en un múltiplo de 8.
    spare: u32 = 0,
    id: u32,
    smooth: bool,
    resting: bool,
    /// Ni se ve ni sale en el render.
    hidden: bool,
    /// La malla que se ve. Lo que se mira en cada fotograma va junto.
    mesh: Token,
    /// Posición, giro y escala.
    transform: [9]f32,
    material: Material,
    name: Text,
    /// La malla de partida. Si no hay nada que aplicarle, la misma que se ve.
    base: Token,
    texture: Token,
    maps: [3]Token,
    /// Reparto de la malla entre los huesos: el último calculado y el hecho a mano.
    skin: Token,
    painted: Token,
    motion: Track,
    bones: Bones,
    /// Huesos con los que se ha hecho `mesh`; ninguno en reposo.
    shown: Bones,
    modifiers: Modifiers,
    physics: Physics,
    /// Puntos por los que está sujeta una tela, en reposo y en sus ejes.
    pins: Shared(P),
    /// Los del material.
    nodes: Shared(Node),
    /// Lo que hace al jugar, con nodos.
    acts: Shared(Node),
    /// Cómo es su pelo, si lo tiene, y los puntos entre los que crece.
    hair: Shared(Hair),
    scalp: Shared(P),
    /// Lo peinado a mano.
    combed: Shared(Guide),
    /// Cómo son las partículas que echa, si las echa.
    swarm: Shared(Swarm),
    /// Cómo se repite, si se repite.
    clones: Shared(Clones),
    /// Cómo son las letras, si es un texto.
    letters: Shared(Letters),
    /// Qué sale de su línea y por dónde pasa, si es una curva.
    curve: Shared(Curve),
    knots: Shared(Knot),
    /// Claves del material: véase `Material.animated`.
    tints: Track,
    link: Link,
    family: Family,
    role: Role,
    /// Lo que hace al jugar, programado: la letra del lenguaje y el texto.
    script: Text,

    const tokens = .{
        .{ "mesh", Kind.mesh }, .{ "base", Kind.mesh },       .{ "texture", Kind.texture },
        .{ "skin", Kind.skin }, .{ "painted", Kind.painted },
    };

    fn retain(o: *Object) *Object {
        memory.retain(&o.refs);
        return o;
    }

    fn release(o: *Object) void {
        if (!memory.release(&o.refs)) return;
        inline for (tokens) |t| hooks.drop(t[1], &@field(o, t[0]));
        for (&o.maps) |*map| hooks.drop(.texture, map);
        inline for (.{ "name", "motion", "bones", "shown", "pins", "nodes", "acts", "hair", "scalp", "combed", "swarm", "clones", "letters", "curve", "knots", "tints", "script" }) |f| @field(o, f).release();
        pool.destroy(o);
    }

    fn copy(o: *const Object) *Object {
        const new = pool.create();
        new.* = o.*;
        new.refs = .init(1);
        inline for (tokens) |t| @field(new, t[0]) = hooks.share(t[1], &@field(o, t[0]));
        for (&new.maps, &o.maps) |*map, *old| map.* = hooks.share(.texture, old);
        inline for (.{ "name", "motion", "bones", "shown", "pins", "nodes", "acts", "hair", "scalp", "combed", "swarm", "clones", "letters", "curve", "knots", "tints", "script" }) |f| _ = @field(o, f).retain();
        return new;
    }

    /// Si al guardarlos darían lo mismo, aunque estén en otra postura.
    fn savesLike(x: *const Object, y: *const Object) bool {
        if (x == y) return true;
        inline for (.{ "id", "base", "texture", "maps", "painted", "transform", "material", "modifiers", "smooth", "hidden", "physics", "link", "role" }) |f| {
            if (!alike(@field(x, f), @field(y, f))) return false;
        }
        if (x.family.parent != y.family.parent) return false;
        if (x.family.parent != none and !alike(x.family.hold, y.family.hold)) return false;
        if (!std.mem.eql(u8, x.name.slice(), y.name.slice()) or !x.motion.equal(y.motion) or !x.tints.equal(y.tints)) return false;
        inline for (.{ "pins", "nodes", "acts", "hair", "scalp", "combed", "swarm", "clones", "letters", "curve", "knots", "script" }) |f| {
            if (!std.mem.eql(u8, std.mem.sliceAsBytes(@field(x, f).slice()), std.mem.sliceAsBytes(@field(y, f).slice()))) return false;
        }
        if (x.bones.items == y.bones.items) return true;
        if (x.bones.len != y.bones.len) return false;
        for (x.bones.slice(), y.bones.slice()) |b, c| if (!b.equal(c)) return false;
        return true;
    }

    /// Lo que ocupa de más que la versión anterior, contando mallas y pesos.
    fn bytes(o: *const Object, last: ?*const Object) usize {
        var sum: usize = 0;
        const mesh = if (last) |l| &l.mesh else null;
        const base = if (last) |l| &l.base else null;
        const painted = if (last) |l| &l.painted else null;
        if (mesh == null or mesh.?.* != o.mesh) sum += hooks.bytes(.mesh, &o.mesh, mesh);
        if (o.base != o.mesh and (base == null or base.?.* != o.base)) sum += hooks.bytes(.mesh, &o.base, base);
        if (painted == null or painted.?.* != o.painted) sum += hooks.bytes(.painted, &o.painted, painted);
        return sum;
    }

    fn hasBoneKeys(o: *const Object) bool {
        for (o.bones.slice()) |b| if (!b.track.isEmpty()) return true;
        return false;
    }

    /// Los huesos con los que hay que verlo; ninguno en reposo.
    fn wanted(o: *const Object, resting: bool) []const Bone {
        if (!resting) for (o.bones.slice()) |b| if (!alike(b.turn, .{ 0, 0, 0 })) return o.bones.slice();
        return &.{};
    }

    /// Si la malla que se ve no es la que toca.
    fn stale(o: *const Object, resting: bool) bool {
        const want = o.wanted(resting);
        const shown = o.shown.slice();
        if (want.len != shown.len) return true;
        if (want.ptr == shown.ptr) return false;
        for (want, shown) |x, y| {
            if (!alike(x.turn, y.turn) or !alike(x.head, y.head) or !alike(x.tail, y.tail) or x.parent != y.parent) return true;
        }
        return false;
    }

    /// Pone una clave con la posición, el giro y la escala actuales.
    fn key(o: *Object, frame: u32) void {
        const f = &o.family;
        if (f.parent == none) return o.motion.set(frame, &o.transform);
        if (!alike(o.transform, f.placed)) o.settle(&f.anchor);
        o.motion.set(frame, &f.own);
    }

    /// Lo han movido a mano: se apunta su sitio respecto al del padre.
    fn settle(o: *Object, parent: *const Pose) void {
        const f = &o.family;
        f.own = carry(parent, &f.hold, &o.transform);
        f.placed = o.transform;
        f.anchor = parent.*;
    }

    /// Deja de depender de nadie, sin moverse. Sus claves pasan a ser sitios del mundo.
    fn leave(o: *Object) void {
        const f = o.family;
        o.family = .{};
        if (alike(f.hold, f.anchor) or f.parent == none) return;
        if (o.motion.own()) |k| {
            var i: usize = 0;
            while (i < k.values.items.len) : (i += 9) k.values.items[i..][0..9].* = carry(&f.hold, &f.anchor, k.values.items[i..][0..9]);
        }
    }

    /// Pone una clave con la postura actual de todos los huesos.
    fn keyBones(o: *Object, frame: u32) void {
        for (o.bones.own()) |*b| {
            // Sin vueltas de más desde la clave anterior.
            var last: P = undefined;
            if (frame > 0) if (b.track.before(frame - 1)) |i| {
                const k = b.track.keys.?;
                if (k.frames.items[i] < @as(f32, @floatFromInt(frame))) {
                    last = k.values.items[i * 3 ..][0..3].*;
                    var near: P = undefined;
                    m.nearestTurn(&b.turn, &last, &near);
                    b.turn = near;
                }
            };
            b.track.set(frame, &b.turn);
        }
    }
};

/// Bytes: un nombre, o una lista de lo que sea que no tenga dueños.
export fn edilpir_text(bytes: [*]const u8, len: usize) Text {
    return text(bytes[0..len]);
}

export fn edilpir_text_retain(t: *const Text) Text {
    return t.retain();
}

export fn edilpir_text_release(t: *Text) void {
    t.release();
}

/// Se queda con lo que hay en `from`, que quien llama ya no debe tocar.
export fn edilpir_bones(from: [*]const Bone, count: usize) Bones {
    const b = Bones.alloc(count);
    @memcpy(b.slice(), from[0..count]);
    return b;
}

export fn edilpir_bones_retain(b: *const Bones) Bones {
    return b.retain();
}

export fn edilpir_bones_release(b: *Bones) void {
    b.release();
}

export fn edilpir_bones_own(b: *Bones) void {
    _ = b.own();
}

/// Si no tiene malla, como los grupos.
pub fn isHollow(o: *const Object) bool {
    return hooks.bytes(.mesh, &o.base, null) == 0;
}

/// Tamaños para comprobar que coinciden con los de quien llama.
export fn edilpir_scene_sizes(out: *[7]usize) void {
    const o = Object;
    out.* = .{ @sizeOf(o), @sizeOf(Bone), @sizeOf(Scene), @sizeOf(Document), @offsetOf(o, "id"), @offsetOf(o, "transform"), @offsetOf(o, "resting") };
}

/// Una copia aparte, que comparte con el original las mallas y lo demás.
export fn edilpir_object_copy(o: *const Object) *Object {
    return o.copy();
}

/// Se queda con lo que hay en `from`, que quien llama ya no debe tocar.
export fn edilpir_object(from: *const Object) *Object {
    const o = pool.create();
    o.* = from.*;
    o.refs = .init(1);
    return o;
}

export fn edilpir_object_retain(o: *Object) *Object {
    return o.retain();
}

export fn edilpir_object_release(o: *Object) void {
    o.release();
}

/// Deja en `slot` un objeto que se puede cambiar sin que lo noten otros dueños.
export fn edilpir_object_own(slot: **Object) *Object {
    if (!memory.single(&slot.*.refs)) {
        const new = slot.*.copy();
        slot.*.release();
        slot.* = new;
    }
    return slot.*;
}

export fn edilpir_object_saves_like(x: *const Object, y: *const Object) bool {
    return x.savesLike(y);
}

export fn edilpir_object_stale(o: *const Object, resting: bool) bool {
    return o.stale(resting);
}

export fn edilpir_object_key(o: *Object, frame: u32) void {
    o.key(frame);
}

export fn edilpir_object_key_bones(o: *Object, frame: u32) void {
    o.keyBones(frame);
}

/// Cambia la postura. Si está animada, en una clave.
export fn edilpir_object_turn(o: *Object, turns: [*]const P, count: usize, frame: u32) void {
    const bones = o.bones.own();
    const n = @min(count, bones.len);
    for (bones[0..n], turns[0..n]) |*b, turn| if (m.finite(turn)) {
        b.turn = turn;
    };
    if (o.hasBoneKeys()) o.keyBones(frame);
}

fn changeEase(t: *Track, frame: u32, ease: u32) void {
    const i = t.before(frame) orelse return;
    t.setEase(@intFromFloat(t.keys.?.frames.items[i]), ease);
}

/// Cómo se sale de la clave que precede a un fotograma.
export fn edilpir_object_ease(o: *Object, frame: u32, ease: u32) void {
    changeEase(&o.motion, frame, ease);
    changeEase(&o.tints, frame, ease);
    if (o.hasBoneKeys()) for (o.bones.own()) |*b| changeEase(&b.track, frame, ease);
}

/// Cambia de sitio las claves de un fotograma.
export fn edilpir_object_shift(o: *Object, from: u32, to: u32) void {
    _ = o.motion.shift(from, to);
    _ = o.tints.shift(from, to);
    if (o.hasBoneKeys()) for (o.bones.own()) |*b| {
        _ = b.track.shift(from, to);
    };
}

/// Devuelve si había una clave en ese fotograma.
export fn edilpir_object_unkey(o: *Object, frame: u32) bool {
    var removed = o.motion.remove(frame);
    removed = o.tints.remove(frame) or removed;
    if (o.hasBoneKeys()) for (o.bones.own()) |*b| {
        removed = b.track.remove(frame) or removed;
    };
    return removed;
}

// --------------------------------------------------------------------- escena

/// Los objetos de una escena. Las copias comparten la lista hasta que una la cambia, así
/// que copiar una escena, guardar un paso o comparar dos iguales no depende de cuántos haya.
const Objects = extern struct {
    items: ?[*]*Object = null,
    len: usize = 0,
    room: usize = 0,

    /// Delante de la lista va la cuenta de sus dueños.
    const head = 16;

    fn block(s: Objects) []align(16) u8 {
        const start: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(s.items.?)) - head);
        return start[0 .. head + s.room * @sizeOf(*Object)];
    }

    fn refs(s: Objects) *memory.Count {
        return @ptrCast(s.block().ptr);
    }

    fn alloc(room: usize) Objects {
        const bytes = must(a.alignedAlloc(u8, 16, head + room * @sizeOf(*Object)));
        const s: Objects = .{ .items = @ptrCast(@alignCast(bytes.ptr + head)), .room = room };
        s.refs().* = .init(1);
        return s;
    }

    pub fn slice(s: Objects) []*Object {
        return if (s.items) |p| p[0..s.len] else &.{};
    }

    /// La lista, para cambiarla sin que lo noten los demás dueños. Hace falta también
    /// antes de cambiar uno de los objetos.
    fn own(s: *Objects) []*Object {
        // Justo, porque los pasos del historial no crecen.
        if (s.items != null and !memory.single(s.refs())) s.move(s.len);
        return s.slice();
    }

    /// Pasa a otra lista, solo suya.
    fn move(s: *Objects, room: usize) void {
        var new = alloc(room);
        @memcpy(new.items.?[0..s.len], s.slice());
        new.len = s.len;
        if (s.items != null) {
            if (memory.single(s.refs())) {
                a.free(s.block());
            } else {
                for (new.slice()) |o| _ = o.retain();
                s.free();
            }
        }
        s.* = new;
    }

    fn push(s: *Objects, o: *Object) void {
        _ = s.own();
        // La copia de una lista compartida es justa, y si estaba vacía no tiene sitio.
        if (s.len == s.room) s.move(@max(s.room * 2, 8));
        s.items.?[s.len] = o;
        s.len += 1;
    }

    fn copy(s: Objects) Objects {
        if (s.items != null) memory.retain(s.refs());
        return s;
    }

    fn free(s: *Objects) void {
        if (s.items != null and memory.release(s.refs())) {
            for (s.slice()) |o| o.release();
            a.free(s.block());
        }
        s.* = .{};
    }
};

pub const World = extern struct {
    sun: [3]f32,
    sky_strength: f32,
    sky: u32,
    haze: f32,
    gravity: f32,
    wind: f32,
    wind_azimuth: f32,
    lens: Lens = .{},

    /// Lo que se puede animar, en el orden de `World::to_values`. El viento y la gravedad
    /// no, porque la simulación tendría que empezar de nuevo en cada fotograma.
    fn animated(o: *World) [animated_values]*f32 {
        const l = &o.lens;
        return .{ &o.sun[0], &o.sun[1], &o.sun[2], &o.sky_strength, &o.haze, &l.aperture, &l.focus, &l.exposure, &l.contrast, &l.saturation, &l.warmth, &l.bloom, &l.vignette };
    }
};
/// Posición, distancia y giro de la cámara en `camera`, lo del mundo en `weather`, y los
/// nodos de la composición en `steps`, con las claves de los valores de cada uno en `moves`.
const Timeline = extern struct { end: u32, fps: u32, camera: Track, weather: Track, sounds: [most_sounds]Sound, clips: [most_clips]Clip, steps: Shared(compose.Node), moves: [compose.most]Track };

/// Lo que cabe en el montaje.
pub const most_clips = 24;

/// Lo que se ve encima de la escena durante un rato: una imagen, un vídeo, un título o un
/// color. Los de después tapan a los de antes. Coincide con el de
/// `crates/scene/src/montage.rs`.
pub const Clip = extern struct {
    /// De un título, lo que dice.
    name: Text,
    /// El archivo tal cual.
    data: Text,
    /// Claves de `Look`. Con ellas, lo que vale aquí no cuenta.
    keys: Track,
    kind: enum(u32) { none, picture, film, title, card },
    /// En fotogramas.
    start: u32,
    length: u32,
    blend: u32,
    /// En segundos: lo que se salta del comienzo de un vídeo, lo que tarda en aparecer y en
    /// irse, y lo que dura el vídeo entero.
    skip: f32,
    rise: f32,
    fall: f32,
    whole: f32,
    opacity: f32,
    /// Dónde cae su centro, de 0 a 1, lo que mide y cuánto crece mientras se ve.
    at: [2]f32,
    size: f32,
    zoom: f32,
    /// Si no es 0, se quita el color de la esquina y los parecidos.
    key: f32,
    color: [3]f32,

    /// Lo que se puede animar: opacidad, centro, tamaño, lo que se quita del fondo y color.
    pub const Look = [8]f32;
    const bounds = [8][2]f32{ .{ 0, 1 }, .{ -2, 3 }, .{ -2, 3 }, .{ 0.01, 10 }, .{ 0, 1 }, .{ 0, 1 }, .{ 0, 1 }, .{ 0, 1 } };

    /// Lo que vale en un fotograma. Fuera de lo que dura, lo que vale en su borde.
    pub fn look(c: *const Clip, frame: u32) Look {
        var out: Look = .{ c.opacity, c.at[0], c.at[1], c.size, c.key, c.color[0], c.color[1], c.color[2] };
        const at = std.math.clamp(frame, c.start, c.start +| (c.length -| 1));
        // Una pendiente puesta a mano puede llevar la curva fuera de lo que cabe.
        if (c.keys.sample(@floatFromInt(at), &out)) for (&out, bounds) |*v, b| {
            v.* = std.math.clamp(v.*, b[0], b[1]);
        };
        return out;
    }

    fn equal(x: *const Clip, y: *const Clip) bool {
        if (!x.keys.equal(y.keys)) return false;
        const from = @offsetOf(Clip, "kind");
        // Lo que hay después del color es relleno.
        const to = @offsetOf(Clip, "color") + @sizeOf([3]f32);
        return std.mem.eql(u8, std.mem.asBytes(x)[from..to], std.mem.asBytes(y)[from..to]) and
            std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.data.len == y.data.len and
            (x.data.items == y.data.items or std.mem.eql(u8, x.data.slice(), y.data.slice()));
    }
};

export fn edilpir_clip_look(c: *const Clip, frame: u32, out: *Clip.Look) void {
    out.* = c.look(frame);
}

/// Los sonidos que caben.
pub const most_sounds = 16;

/// Un sonido de la animación. Coincide con el de `crates/scene/src/sound.rs`.
pub const Sound = extern struct {
    name: Text,
    samples: Shared(i16),
    channels: u32,
    rate: u32,
    /// Fotograma en el que empieza.
    start: u32,
    volume: f32,
    /// En segundos: lo que se salta del comienzo, lo que suena (0, hasta el final), lo que
    /// tarda en subir y lo que tarda en apagarse.
    skip: f32,
    keep: f32,
    rise: f32,
    fall: f32,

    /// El primer instante que suena y cuántos lo hacen.
    pub fn part(s: *const Sound) [2]usize {
        const all = s.samples.len / @max(s.channels, 1);
        const speed: f64 = @floatFromInt(s.rate);
        const from = @min(std.math.lossyCast(usize, @round(s.skip * speed)), all);
        const count = if (s.keep > 0) std.math.lossyCast(usize, @round(s.keep * speed)) else all;
        return .{ from, @min(count, all - from) };
    }

    fn equal(x: *const Sound, y: *const Sound) bool {
        return x.channels == y.channels and x.rate == y.rate and x.start == y.start and x.volume == y.volume and
            x.skip == y.skip and x.keep == y.keep and x.rise == y.rise and x.fall == y.fall and
            std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.samples.len == y.samples.len and
            (x.samples.items == y.samples.items or std.mem.eql(i16, x.samples.slice(), y.samples.slice()));
    }
};

const Scene = extern struct {
    objects: Objects,
    world: World,
    timeline: Timeline,
    next_id: u32,

    fn copy(s: *const Scene) Scene {
        var new = s.*;
        new.objects = s.objects.copy();
        new.timeline.camera = s.timeline.camera.retain();
        new.timeline.weather = s.timeline.weather.retain();
        for (&new.timeline.sounds) |*o| {
            _ = o.name.retain();
            _ = o.samples.retain();
        }
        for (&new.timeline.clips) |*o| {
            _ = o.name.retain();
            _ = o.data.retain();
            _ = o.keys.retain();
        }
        _ = new.timeline.steps.retain();
        for (&new.timeline.moves) |t| _ = t.retain();
        return new;
    }

    fn free(s: *Scene) void {
        s.objects.free();
        s.timeline.camera.release();
        s.timeline.weather.release();
        for (&s.timeline.sounds) |*o| {
            o.name.release();
            o.samples.release();
        }
        for (&s.timeline.clips) |*o| {
            o.name.release();
            o.data.release();
            o.keys.release();
        }
        s.timeline.steps.release();
        for (&s.timeline.moves) |*t| t.release();
    }

    pub fn find(s: *const Scene, id: u32) ?usize {
        const all = s.objects.slice();
        // Los números crecen, porque los nuevos van al final.
        var low: usize = 0;
        var high = all.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const other = all[middle].id;
            if (other == id) return middle;
            if (other < id) low = middle + 1 else high = middle;
        }
        // Salvo que un archivo los traiga en otro orden.
        if (id < s.next_id) for (all, 0..) |o, i| if (o.id == id) return i;
        return null;
    }

    fn savesLike(x: *const Scene, y: *const Scene) bool {
        if (!alike(x.world, y.world) or x.next_id != y.next_id or x.objects.len != y.objects.len) return false;
        if (x.timeline.end != y.timeline.end or x.timeline.fps != y.timeline.fps) return false;
        if (!x.timeline.camera.equal(y.timeline.camera) or !x.timeline.weather.equal(y.timeline.weather)) return false;
        for (&x.timeline.sounds, &y.timeline.sounds) |*o, *q| if (!o.equal(q)) return false;
        for (&x.timeline.clips, &y.timeline.clips) |*o, *q| if (!o.equal(q)) return false;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(x.timeline.steps.slice()), std.mem.sliceAsBytes(y.timeline.steps.slice()))) return false;
        for (x.timeline.moves, y.timeline.moves) |t, o| if (!t.equal(o)) return false;
        if (x.objects.items == y.objects.items) return true;
        for (x.objects.slice(), y.objects.slice()) |o, p| if (!o.savesLike(p)) return false;
        return true;
    }

    /// El padre de un objeto, si lo tiene y existe.
    pub fn above(s: *const Scene, i: usize) ?usize {
        const parent = s.objects.slice()[i].family.parent;
        return if (parent == none) null else s.find(parent);
    }

    /// Lleva a los hijos detrás de sus padres. El que se haya movido por su cuenta se queda
    /// donde está. Los que han perdido a su padre, o se muerden la cola, quedan sueltos.
    fn follow(s: *Scene) void {
        for (s.objects.slice()) |o| {
            if (o.family.parent != none) break;
        } else return;
        const n = s.objects.len;
        const state = must(a.alloc(enum(u8) { waiting, climbing, done }, n));
        defer a.free(state);
        @memset(state, .waiting);
        const way = must(a.alloc(u32, n));
        defer a.free(way);
        for (0..n) |start| {
            var depth: usize = 0;
            var at = start;
            while (state[at] == .waiting) {
                state[at] = .climbing;
                way[depth] = @intCast(at);
                depth += 1;
                if (s.objects.slice()[at].family.parent == none) break;
                const up = s.above(at);
                if (up == null or state[up.?] == .climbing) {
                    edilpir_object_own(&s.objects.own()[at]).leave();
                    break;
                }
                at = up.?;
            }
            while (depth > 0) {
                depth -= 1;
                s.settle(way[depth]);
                state[way[depth]] = .done;
            }
        }
    }

    /// Coloca un hijo cuyo padre ya está en su sitio.
    fn settle(s: *Scene, i: usize) void {
        const o = s.objects.slice()[i];
        const parent = s.objects.slice()[s.above(i) orelse return].transform;
        if (!alike(o.transform, o.family.placed)) return edilpir_object_own(&s.objects.own()[i]).settle(&parent);
        if (alike(parent, o.family.anchor)) return;
        const new = edilpir_object_own(&s.objects.own()[i]);
        new.transform = carry(&new.family.hold, &parent, &new.family.own);
        new.family.placed = new.transform;
        new.family.anchor = parent;
    }

    /// Dónde está un objeto en un instante, sin cambiar nada. Se llama tras `follow`.
    fn poseAt(s: *const Scene, i: usize, frame: f32) Pose {
        const o = s.objects.slice()[i];
        const up = s.above(i);
        var pose = if (up == null) o.transform else o.family.own;
        _ = o.motion.sample(frame, &pose);
        return if (up) |parent| carry(&o.family.hold, &s.poseAt(parent, frame), &pose) else pose;
    }

    /// Coloca los objetos con claves, y sus huesos, donde les toca en un instante.
    fn place(s: *Scene, frame: f32) void {
        // Antes de mover a los padres, para saber qué han movido a mano.
        s.follow();
        defer s.follow();
        var values: [animated_values]f32 = undefined;
        if (s.timeline.weather.sample(frame, &values)) {
            for (s.world.animated(), values) |to, x| to.* = x;
        }
        for (0..s.objects.len) |i| {
            const o = s.objects.slice()[i];
            var transform: Pose = undefined;
            const child = o.family.parent != none;
            if (o.motion.sample(frame, &transform) and !alike(transform, if (child) o.family.own else o.transform)) {
                const new = edilpir_object_own(&s.objects.own()[i]);
                if (child) {
                    new.family.own = transform;
                    // Con esto `follow` lo coloca aunque el padre no se mueva.
                    new.family.anchor[0] = std.math.nan(f32);
                } else new.transform = transform;
            }
            if (o.tints.sample(frame, &values)) {
                var material = o.material;
                for (material.animated(), values) |to, x| to.* = x;
                if (!alike(material, o.material)) edilpir_object_own(&s.objects.own()[i]).material = material;
            }
            const moved = for (s.objects.slice()[i].bones.slice()) |b| {
                var turn: P = undefined;
                if (b.track.sample(frame, &turn) and !alike(turn, b.turn)) break true;
            } else false;
            if (moved) for (edilpir_object_own(&s.objects.own()[i]).bones.own()) |*b| {
                _ = b.track.sample(frame, &b.turn);
            };
        }
    }

    /// Continúa la numeración del último objeto con el mismo nombre base.
    fn freeName(s: *const Scene, name: []const u8) Text {
        const base = split(name).base;
        var i = s.objects.len;
        while (i > 0) {
            i -= 1;
            const last = split(s.objects.slice()[i].name.slice());
            if (!std.mem.eql(u8, last.base, base)) continue;
            const full = must(std.fmt.allocPrint(a, "{s}.{d:0>3}", .{ base, last.number +| 1 }));
            defer a.free(full);
            return text(full);
        }
        return text(name);
    }

    fn number(s: *Scene) u32 {
        defer s.next_id += 1;
        return s.next_id;
    }
};

/// Separa "Cubo.002" en "Cubo" y 2. Sin número es 0.
fn split(name: []const u8) struct { base: []const u8, number: u32 } {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        const digits = name[dot + 1 ..];
        const plain = for (digits) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else digits.len >= 3;
        if (plain) if (std.fmt.parseInt(u32, digits, 10)) |n| {
            return .{ .base = name[0..dot], .number = n };
        } else |_| {};
    }
    return .{ .base = name, .number = 0 };
}

export fn edilpir_objects_copy(s: *const Objects) Objects {
    return s.copy();
}

/// Prepara la lista para cambiarla o cambiar alguno de sus objetos.
export fn edilpir_objects_own(s: *Objects) void {
    _ = s.own();
}

export fn edilpir_objects_free(s: *Objects) void {
    s.free();
}

/// Se queda con la referencia.
export fn edilpir_objects_push(s: *Objects, o: *Object) void {
    s.push(o);
}

/// Quita los que no estén marcados.
export fn edilpir_objects_keep(s: *Objects, keep: [*]const bool) void {
    var n: usize = 0;
    for (s.own(), keep[0..s.len]) |o, stays| {
        if (stays) {
            s.items.?[n] = o;
            n += 1;
        } else o.release();
    }
    s.len = n;
}

export fn edilpir_scene_follow(s: *Scene) void {
    s.follow();
}

/// Hace a un objeto hijo de otro, o lo suelta con `none`, sin moverlo. Falso si alguno no
/// existe o el padre depende de él.
export fn edilpir_scene_parent(s: *Scene, id: u32, parent: u32) bool {
    s.follow();
    const i = s.find(id) orelse return false;
    if (parent == none) {
        if (s.objects.slice()[i].family.parent != none) edilpir_object_own(&s.objects.own()[i]).leave();
        return true;
    }
    const top = s.find(parent) orelse return false;
    var at: ?usize = top;
    while (at) |up| : (at = s.above(up)) if (up == i) return false;
    const o = edilpir_object_own(&s.objects.own()[i]);
    if (o.family.parent == parent) return true;
    o.leave();
    const pose = s.objects.slice()[top].transform;
    o.family = .{ .parent = parent, .hold = pose, .own = o.transform, .placed = o.transform, .anchor = pose };
    // Sus claves son sitios del mundo, y lo siguen siendo con el padre donde está ahora.
    return true;
}

/// Un padre ha cambiado de escala sin que se note, porque ha pasado a su malla: los hijos
/// no deben notarlo tampoco.
export fn edilpir_scene_rescaled(s: *Scene, id: u32, before: *const P) void {
    const now = s.objects.slice()[s.find(id) orelse return].transform;
    for (0..s.objects.len) |i| {
        if (s.objects.slice()[i].family.parent != id) continue;
        const o = edilpir_object_own(&s.objects.own()[i]);
        for (o.family.hold[6..], before, now[6..]) |*x, old, new| x.* *= if (@abs(old) < 1e-12) 1 else new / old;
        o.family.anchor = now;
    }
}

/// Dónde está un objeto en varios instantes seguidos, contando con sus padres. Falso, sin
/// escribir nada, si ni él ni ninguno de ellos tiene claves.
export fn edilpir_scene_path(s: *Scene, id: u32, first: f32, step: f32, out: [*]Pose, count: usize) bool {
    const i = s.find(id) orelse return false;
    var at: ?usize = i;
    var steps: usize = 0;
    while (at) |up| : (at = s.above(up)) {
        if (!s.objects.slice()[up].motion.isEmpty()) break;
        steps += 1;
        if (steps > s.objects.len) return false;
    } else return false;
    for (out[0..count], 0..) |*pose, k| {
        pose.* = s.poseAt(i, first + step * @as(f32, @floatFromInt(k)));
        if (k > 0) {
            const turn: P = pose[3..6].*;
            m.nearestTurn(&turn, out[k - 1][3..6], pose[3..6]);
        }
    }
    return true;
}

const Chain = extern struct { target: u32, depth: u32 };

/// Piezas seguidas, una cortando a otra, que se admiten.
const longest_chain = 64;

/// Para cada objeto, en qué sitio de la lista está aquel al que corta y cuántos hay hasta
/// el último. Los que cortan a uno que no existe o se muerden la cola no cuentan. Devuelve
/// cuántas piezas hay; si no hay ninguna, no escribe nada.
export fn edilpir_scene_links(s: *const Scene, out: [*]Chain) usize {
    const all = s.objects.slice();
    for (all) |o| {
        if (o.link.with != none) break;
    } else return 0;
    for (all, out) |o, *c| {
        const target = if (o.link.with == none or o.link.with == o.id) null else s.find(o.link.with);
        c.* = .{ .target = if (target) |t| @intCast(t) else none, .depth = 0 };
    }
    var count: usize = 0;
    for (0..all.len) |i| {
        var at = out[i].target;
        while (at != none and out[i].depth <= longest_chain) : (at = out[at].target) out[i].depth += 1;
        count += @intFromBool(out[i].depth > 0 and out[i].depth <= longest_chain);
    }
    for (out[0..all.len]) |*c| if (c.depth > longest_chain) {
        c.* = .{ .target = none, .depth = 0 };
    };
    return count;
}

/// Dónde está un objeto, o el máximo si no está.
export fn edilpir_scene_find(s: *const Scene, id: u32) usize {
    return s.find(id) orelse std.math.maxInt(usize);
}

/// Añade un objeto con número propio y un nombre que no esté ya. Se queda con lo
/// que hay en `from`, salvo el nombre.
export fn edilpir_scene_add(s: *Scene, from: *const Object, name: [*]const u8, len: usize) void {
    const o = edilpir_object(from);
    o.name = s.freeName(name[0..len]);
    o.id = s.number();
    s.objects.push(o);
}

/// Añade una copia de un objeto, de esta escena o de otra.
export fn edilpir_scene_adopt(s: *Scene, from: *const Object, plain: bool) u32 {
    const o = from.copy();
    const old = from.name.slice();
    const name = s.freeName(if (plain) split(old).base else old);
    o.name.release();
    o.name = name;
    o.id = s.number();
    // De otra escena: aquí ese número sería el de cualquiera.
    if (!plain) o.leave();
    s.objects.push(o);
    return o.id;
}

export fn edilpir_scene_saves_like(x: *const Scene, y: *const Scene) bool {
    return x.savesLike(y);
}

export fn edilpir_scene_place(s: *Scene, frame: f32) void {
    s.place(frame);
}

/// El primer objeto desde `from` cuya malla hay que rehacer, o la cantidad si no
/// queda ninguno. `rest` es el que se muestra en reposo.
export fn edilpir_scene_stale(s: *const Scene, from: usize, rest: u32) usize {
    const all = s.objects.slice();
    for (all[@min(from, all.len)..], from..) |o, i| {
        const resting = o.id == rest;
        if (o.resting != resting and o.bones.len > 0 or o.stale(resting)) return i;
    }
    return all.len;
}

// ------------------------------------------------------------------ historial

const most_steps = 200;

const Step = struct {
    scene: Scene,
    selection: []u32,
    /// Tamaño de las mallas que no estaban en el paso anterior.
    bytes: usize,

    fn free(s: *Step) void {
        s.scene.free();
        a.free(s.selection);
    }
};

const History = struct {
    undo: std.ArrayListUnmanaged(Step) = .empty,
    redo: std.ArrayListUnmanaged(Step) = .empty,
    /// En orden; el último es el activo. Puede contener objetos borrados.
    selection: std.ArrayListUnmanaged(u32) = .empty,
    /// Para devolver los que existen.
    found: std.ArrayListUnmanaged(u32) = .empty,
};

pub const Document = extern struct {
    scene: Scene,
    /// Como se guardó por última vez.
    saved: Scene,
    history: *History,
    /// Geometría que puede retener el historial. El último paso se conserva siempre.
    most_bytes: usize,
    /// Fotograma en el que están colocados los objetos animados.
    frame: f32,
    /// Se muestra en reposo mientras se edita.
    resting: u32,

    /// Se queda con la escena.
    fn step(d: *const Document, scene: Scene) Step {
        // Suele cambiar un solo objeto, así que basta comparar por posición.
        const undo = d.history.undo.items;
        const last: []const *Object = if (undo.len > 0) undo[undo.len - 1].scene.objects.slice() else &.{};
        var bytes: usize = 0;
        for (scene.objects.slice(), 0..) |o, i| {
            const old = if (i < last.len) last[i] else null;
            if (old != o) bytes += o.bytes(old);
        }
        return .{ .scene = scene, .selection = must(a.dupe(u32, d.history.selection.items)), .bytes = bytes };
    }

    fn checkpoint(d: *Document) void {
        const h = d.history;
        must(h.undo.append(a, d.step(d.scene.copy())));
        var bytes: usize = 0;
        for (h.undo.items) |s| bytes += s.bytes;
        var gone: usize = 0;
        while (h.undo.items.len - gone > most_steps or (bytes > d.most_bytes and h.undo.items.len - gone > 1)) {
            bytes -= h.undo.items[gone].bytes;
            h.undo.items[gone].free();
            gone += 1;
        }
        h.undo.replaceRangeAssumeCapacity(0, gone, &.{});
        clear(&h.redo);
    }

    fn clear(steps: *std.ArrayListUnmanaged(Step)) void {
        for (steps.items) |*s| s.free();
        steps.clearRetainingCapacity();
    }

    fn select(d: *Document, ids: []const u32) void {
        d.history.selection.clearRetainingCapacity();
        must(d.history.selection.appendSlice(a, ids));
    }

    /// Pone la escena y la selección de un paso, que deja de existir.
    fn restore(d: *Document, s: Step) void {
        d.scene = s.scene;
        d.select(s.selection);
        a.free(s.selection);
        d.scene.place(d.frame); // el paso puede ser de otro fotograma
    }

    /// Cambia la escena por el último paso de una lista y pone la actual en la otra.
    fn swap(d: *Document, from: *std.ArrayListUnmanaged(Step), to: *std.ArrayListUnmanaged(Step)) bool {
        const s = from.pop() orelse return false;
        must(to.append(a, d.step(d.scene)));
        d.restore(s);
        return true;
    }
};

/// Prepara el historial de un documento al que ya se le han puesto las escenas.
export fn edilpir_document_open(d: *Document) void {
    d.history = memory.create(History);
    d.history.* = .{};
}

/// Suelta el historial. Las dos escenas las suelta quien llama.
export fn edilpir_document_close(d: *Document) void {
    const h = d.history;
    Document.clear(&h.undo);
    Document.clear(&h.redo);
    h.undo.deinit(a);
    h.redo.deinit(a);
    h.selection.deinit(a);
    h.found.deinit(a);
    a.destroy(h);
}

/// Llamar justo antes de modificar la escena.
export fn edilpir_document_checkpoint(d: *Document) void {
    d.checkpoint();
}

/// Descarta los cambios hechos desde el último `checkpoint`.
export fn edilpir_document_rollback(d: *Document) void {
    const s = d.history.undo.pop() orelse return;
    d.scene.free();
    d.restore(s);
}

export fn edilpir_document_undo(d: *Document) bool {
    return d.swap(&d.history.undo, &d.history.redo);
}

export fn edilpir_document_redo(d: *Document) bool {
    return d.swap(&d.history.redo, &d.history.undo);
}

export fn edilpir_document_steps(d: *const Document) usize {
    return d.history.undo.items.len;
}

/// Pasa a otro fotograma. No es un cambio que haya que guardar o deshacer.
export fn edilpir_document_frame(d: *Document, frame: f32) void {
    d.frame = frame;
    d.scene.place(frame);
    d.saved.place(frame);
}

export fn edilpir_document_select(d: *Document, ids: [*]const u32, count: usize) void {
    d.select(ids[0..count]);
}

/// Suma un objeto a la selección, o lo quita si ya estaba.
export fn edilpir_document_toggle(d: *Document, id: u32) void {
    const s = &d.history.selection;
    var n: usize = 0;
    for (s.items) |other| {
        if (other == id) continue;
        s.items[n] = other;
        n += 1;
    }
    const was = n < s.items.len;
    s.shrinkRetainingCapacity(n);
    if (!was) must(s.append(a, id));
}

/// El último seleccionado que todavía existe, o el máximo si no hay ninguno.
pub export fn edilpir_document_active(d: *const Document) u32 {
    const s = d.history.selection.items;
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (d.scene.find(s[i]) != null) return s[i];
    }
    return none;
}

/// Los seleccionados que existen, en el orden de la escena. Vale hasta la próxima
/// llamada.
export fn edilpir_document_selected(d: *const Document, count: *usize) [*]const u32 {
    const h = d.history;
    h.found.clearRetainingCapacity();
    // Lo normal: unos pocos entre muchos.
    if (h.selection.items.len <= 16) {
        var places: [16]usize = undefined;
        var n: usize = 0;
        for (h.selection.items) |id| if (d.scene.find(id)) |at| {
            if (std.mem.indexOfScalar(usize, places[0..n], at) != null) continue;
            places[n] = at;
            n += 1;
        };
        std.mem.sortUnstable(usize, places[0..n], {}, std.sort.asc(usize));
        for (places[0..n]) |at| must(h.found.append(a, d.scene.objects.slice()[at].id));
        count.* = n;
        return h.found.items.ptr;
    }
    var chosen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer chosen.deinit(a);
    for (h.selection.items) |id| must(chosen.put(a, id, {}));
    if (chosen.count() > 0) for (d.scene.objects.slice()) |o| {
        if (chosen.contains(o.id)) must(h.found.append(a, o.id));
    };
    count.* = h.found.items.len;
    return h.found.items.ptr;
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

/// Referencias vivas a cada malla de mentira.
var alive: [64]i32 = @splat(0);

const fake: Hooks = .{
    .share = struct {
        fn f(_: Kind, t: *const Token) callconv(.c) Token {
            if (t.* != 0) alive[t.*] += 1;
            return t.*;
        }
    }.f,
    .drop = struct {
        fn f(_: Kind, t: *Token) callconv(.c) void {
            if (t.* != 0) alive[t.*] -= 1;
        }
    }.f,
    .bytes = struct {
        fn f(kind: Kind, t: *const Token, _: ?*const Token) callconv(.c) usize {
            return if (kind == .mesh) 100 else t.*;
        }
    }.f,
};

fn sample(d: *Document, name: []const u8, mesh: Token) *Object {
    var o = std.mem.zeroes(Object);
    o.mesh = mesh;
    o.base = mesh;
    o.family = .{};
    o.transform[6..].* = .{ 1, 1, 1 };
    alive[mesh] += 2;
    edilpir_scene_add(&d.scene, &o, name.ptr, name.len);
    return d.scene.objects.slice()[d.scene.objects.len - 1];
}

test "deshacer, rehacer y descartar devuelven todas las referencias" {
    edilpir_scene_hooks(&fake);
    @memset(&alive, 0);
    var d = std.mem.zeroes(Document);
    d.most_bytes = 1000;
    edilpir_document_open(&d);
    const first = sample(&d, "Cubo", 1);
    first.bones = edilpir_bones(&[_]Bone{.{
        .name = text("a"),
        .track = .{},
        .head = .{ 0, 0, 0 },
        .tail = .{ 0, 1, 0 },
        .turn = .{ 0, 0, 0 },
        .parent = none,
    }}, 1);
    _ = sample(&d, "Cubo", 2);
    try testing.expectEqualStrings("Cubo.001", d.scene.objects.slice()[1].name.slice());
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..3000) |i| {
        const n = d.scene.objects.len;
        const frame = r.uintLessThan(u32, 50);
        switch (r.uintLessThan(u32, 9)) {
            0 => edilpir_document_checkpoint(&d),
            1 => _ = edilpir_document_undo(&d),
            2 => _ = edilpir_document_redo(&d),
            3 => edilpir_document_rollback(&d),
            4 => edilpir_document_frame(&d, @floatFromInt(frame)),
            5 => if (n > 0 and n < 40) {
                edilpir_document_checkpoint(&d);
                edilpir_document_toggle(&d, edilpir_scene_adopt(&d.scene, d.scene.objects.slice()[i % n], true));
            },
            6 => if (n > 2) {
                edilpir_document_checkpoint(&d);
                var keep: [64]bool = @splat(true);
                keep[r.uintLessThan(usize, n)] = false;
                edilpir_objects_keep(&d.scene.objects, &keep);
            },
            else => if (n > 0) {
                edilpir_document_checkpoint(&d);
                const o = edilpir_object_own(&d.scene.objects.own()[i % n]);
                o.transform[0] = @floatFromInt(i);
                o.key(frame);
                edilpir_object_turn(o, &.{.{ 0, 0, @floatFromInt(frame) }}, 1, frame);
                o.keyBones(frame);
                edilpir_object_shift(o, frame, frame + 3);
                if (i % 3 == 0) _ = edilpir_object_unkey(o, frame + 3);
                try testing.expect(o.bones.len == 0 or o.stale(false) == (o.wanted(false).len > 0));
            },
        }
        // Cada objeto vivo tiene su sitio en la escena.
        const active = edilpir_document_active(&d);
        try testing.expect(active == none or d.scene.find(active) != null);
        try testing.expect(d.history.undo.items.len <= most_steps);
    }
    // Quedan referencias, y ninguna cuando se cierra. La memoria la mira el asignador.
    try testing.expect(alive[1] + alive[2] > 0);
    edilpir_document_close(&d);
    d.scene.free();
    d.saved.free();
    try testing.expect(alive[1] == 0 and alive[2] == 0);
}

test "se añade a una lista compartida que se quedó vacía" {
    edilpir_scene_hooks(&fake);
    @memset(&alive, 0);
    var d = std.mem.zeroes(Document);
    d.most_bytes = 1000;
    edilpir_document_open(&d);
    _ = sample(&d, "Cubo", 1);
    edilpir_objects_keep(&d.scene.objects, &[_]bool{false});
    var other = d.scene.objects.copy();
    _ = sample(&d, "Cubo", 2);
    try testing.expect(d.scene.objects.len == 1 and d.scene.objects.room >= 1 and other.len == 0);
    other.free();
    edilpir_document_close(&d);
    d.scene.free();
    d.saved.free();
    try testing.expect(alive[1] == 0 and alive[2] == 0);
}

test "los hijos siguen a sus padres" {
    edilpir_scene_hooks(&fake);
    @memset(&alive, 0);
    var d = std.mem.zeroes(Document);
    d.most_bytes = 100000;
    edilpir_document_open(&d);
    for (0..3) |_| _ = sample(&d, "Cubo", 1);
    const s = &d.scene;
    const near = struct {
        fn f(pose: Pose, at: P) !void {
            for (at, pose[0..3]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4);
        }
    }.f;
    const own = struct {
        fn f(scene: *Scene, i: usize) *Object {
            return edilpir_object_own(&scene.objects.own()[i]);
        }
    }.f;
    own(s, 1).transform[0] = 2;
    own(s, 2).transform[0] = 3;
    try testing.expect(edilpir_scene_parent(s, 1, 0) and edilpir_scene_parent(s, 2, 1));
    // Nadie desciende de sí mismo.
    try testing.expect(!edilpir_scene_parent(s, 0, 2) and !edilpir_scene_parent(s, 1, 1));
    edilpir_document_checkpoint(&d);
    // Un cuarto de vuelta en Y lleva +X a -Z; el doble de tamaño, al doble de lejos.
    own(s, 0).transform[4] = std.math.pi / 2.0;
    own(s, 0).transform[6..].* = .{ 2, 2, 2 };
    s.follow();
    try near(s.objects.slice()[1].transform, .{ 0, 0, -4 });
    try near(s.objects.slice()[2].transform, .{ 0, 0, -6 });
    // El que se mueve a mano se queda donde lo dejan, y después sigue al padre desde ahí.
    own(s, 1).transform[1] = 5;
    s.follow();
    try near(s.objects.slice()[2].transform, .{ 0, 5, -6 });
    own(s, 0).transform[0] = 1;
    s.follow();
    try near(s.objects.slice()[1].transform, .{ 1, 5, -4 });
    try testing.expect(edilpir_document_undo(&d));
    s.follow();
    try near(s.objects.slice()[2].transform, .{ 3, 0, 0 });
    // Los movimientos de los dos se suman.
    for ([_]u32{ 0, 10 }, [_]f32{ 0, 4 }) |frame, x| {
        for (0..2) |i| {
            d.scene.place(@floatFromInt(frame));
            const o = own(s, i);
            o.transform[@intCast(i)] = x;
            if (i == 1) o.transform[0] = 2 + x;
            o.key(frame);
            s.follow();
        }
    }
    s.place(10);
    try near(s.objects.slice()[1].transform, .{ 6, 4, 0 });
    try near(s.objects.slice()[2].transform, .{ 7, 4, 0 });
    var path: [3]Pose = undefined;
    try testing.expect(edilpir_scene_path(s, 2, 0, 5, &path, 3));
    try near(path[0], .{ 3, 0, 0 });
    try near(path[1], .{ 5, 2, 0 });
    try near(path[2], .{ 7, 4, 0 });
    s.place(0);
    s.place(10);
    try testing.expect(s.savesLike(s));
    // Al borrar al padre, los hijos se quedan donde estaban.
    edilpir_objects_keep(&s.objects, &[_]bool{ false, true, true });
    s.follow();
    try near(s.objects.slice()[0].transform, .{ 6, 4, 0 });
    try testing.expect(s.objects.slice()[0].family.parent == none and s.objects.slice()[1].family.parent == 1);
    s.place(10);
    try near(s.objects.slice()[1].transform, .{ 7, 4, 0 });
    edilpir_document_close(&d);
    s.free();
    d.saved.free();
    try testing.expect(alive[1] == 0);
}

test "los nombres siguen la numeración" {
    try testing.expectEqualStrings("Cubo", split("Cubo.002").base);
    try testing.expectEqual(2, split("Cubo.002").number);
    for ([_][]const u8{ "Cubo.02", "Cubo.0a2", "Cubo.99999999999", "Cubo.", "" }) |name| {
        try testing.expectEqualStrings(name, split(name).base);
    }
}
