//! Formato `.edil`: cabecera y bloques `etiqueta, longitud, datos, CRC-32`,
//! todo en little-endian.
//!
//! Los bloques desconocidos se saltan, de modo que una versión puede añadir
//! datos sin romper a las anteriores. `FIN ` permite detectar archivos cortados.
//!
//! Como `picture.zig`, se compila siempre con comprobaciones.

const std = @import("std");
const compose = @import("compose.zig");
const behave = @import("behave.zig");
const picture = @import("picture.zig");
const shader = @import("shader.zig");
const Hair = @import("hair.zig").Hair;
const Guide = @import("hair.zig").Guide;
const Swarm = @import("swarm.zig").Swarm;
const Clones = @import("clones.zig").Clones;
const Letters = @import("letters.zig").Letters;
const Curve = @import("knots.zig").Curve;
const Knot = @import("knots.zig").Knot;
const Lens = @import("lens.zig").Lens;
const Allocator = std.mem.Allocator;
const Arena = picture.Arena;
const Failure = picture.Failure;
const Report = picture.Report;
const crc32 = picture.crc32;

const magic = "EDILPIR\x00";
/// Solo cambia si un programa anterior ya no puede entender el archivo.
/// La 2 incluye la etiqueta en el CRC; la 1 se sigue leyendo.
const version = 2;

/// Sin imagen, o hueso sin padre.
pub const none = std.math.maxInt(u32);
const max_frame = 100_000;
const max_bones = 255;

fn List(comptime T: type) type {
    return extern struct {
        items: [*]const T = undefined,
        count: usize = 0,

        const Self = @This();
        fn slice(l: Self) []const T {
            return l.items[0..l.count];
        }
        fn from(values: []const T) Self {
            return .{ .items = values.ptr, .count = values.len };
        }
    };
}

/// Pendiente fijada a mano: fotograma, valor y lado de la clave.
const Slope = extern struct { frame: u32, value: u32, side: u32, slope: f32 };

/// Claves de un número de valores que depende de para qué sean.
const Track = extern struct {
    frames: List(u32) = .{},
    eases: List(u32) = .{},
    values: List(f32) = .{},
    slopes: List(Slope) = .{},
};

const Mesh = extern struct {
    positions: List([3]f32),
    triangles: List([3]u32),
    /// Si está hecha de polígonos: lados de cada uno y sus vértices seguidos.
    sizes: List(u32) = .{},
    corners: List(u32) = .{},
    /// Tres por triángulo.
    uvs: List([6]f32) = .{},
    has_polygons: u32 = 0,
    has_uvs: u32 = 0,
};

const Picture = extern struct { name: List(u8), file: List(u8) };

const Modifiers = extern struct {
    mirror: u32 = 0,
    smooth: u32 = 0,
    count: u32 = 1,
    offset: [3]f32 = .{ 1.5, 0, 0 },
    more: More = .{},
    extra: Extra = .{},

    fn active(m: Modifiers) bool {
        return m.mirror != 0 or m.smooth > 0 or m.count > 1;
    }

    /// Redondeo, grosor, torsión y corona. Van aparte: los archivos de antes no los
    /// tienen, y las versiones de antes se los saltan.
    const More = extern struct {
        round: f32 = 0,
        steps: u32 = 3,
        thick: f32 = 0,
        axis: u32 = 1,
        twist: f32 = 0,
        taper: f32 = 0,
        ring: u32 = 1,
        radius: f32 = 2,
    };

    /// Doblado y relieve, que llegaron después.
    const Extra = extern struct { bend: f32 = 0, lean: f32 = 0, bumps: f32 = 0, grain: f32 = 0.5 };
};

const Bone = extern struct {
    name: List(u8),
    /// Anterior a él en la lista, o `none`.
    parent: u32,
    head: [3]f32,
    tail: [3]f32,
    turn: [3]f32,
    track: Track,
};

/// Huesos que mueven un vértice y cuánto.
const Weight = extern struct { bones: [4]u8, parts: [4]f32 };

/// `Body` de `physics.zig`: qué es y cómo se comporta.
const Physics = extern struct {
    kind: u32 = 0,
    /// Peso, rozamiento, rebote, elasticidad, rigidez al doblar, aire, separación y
    /// volumen.
    values: [8]f32 = .{ 1, 0.5, 0, 0, 0.2, 1, 0.005, 0 },
};

const Object = extern struct {
    name: List(u8),
    motion: Track = .{},
    bones: List(Bone) = .{},
    /// Hechos a mano, uno por vértice de la malla, o ninguno.
    weights: List(Weight) = .{},
    id: u32,
    mesh: u32,
    /// 1 si las normales son suaves, más 2 si está oculto.
    smooth: u32,
    /// Posición, giro, escala, color, metal, rugosidad y emisión.
    values: [15]f32,
    /// Cristal, índice de refracción, escala del dibujo y segundo color.
    look: [6]f32 = .{ 0, 1.5, 1, 0.1, 0.1, 0.1 },
    pattern: u32 = 0,
    image: u32 = none,
    modifiers: Modifiers = .{},
    mapped: u32 = 0,
    /// Imágenes de relieve, rugosidad y metal.
    maps: [3]u32 = @splat(none),
    relief: f32 = 1,
    physics: Physics = .{},
    /// Por dónde está sujeta una tela.
    pins: List([3]f32) = .{},
    /// A qué objeto corta, o `none`, y cómo.
    link: [2]u32 = .{ none, 0 },
    /// De quién depende, o `none`, y dónde estaba al emparentarlo.
    parent: u32 = none,
    hold: [9]f32 = @splat(0),
    /// Lo que hace cuando se juega y en qué eje, cuánto y a qué velocidad.
    role: [2]u32 = .{ 0, 1 },
    role_values: [2]f32 = .{ 0, 0 },
    /// Su script: la letra del lenguaje y el texto.
    script: List(u8) = .{},
    /// Los del material.
    nodes: List(shader.Node) = .{},
    /// Los de lo que hace al jugar.
    acts: List(behave.Node) = .{},
    /// Cómo es el pelo, si lo tiene, y entre qué puntos crece.
    hair: List(Hair) = .{},
    scalp: List([3]f32) = .{},
    /// Lo peinado a mano.
    combed: List(Guide) = .{},
    /// Cómo son las partículas que echa, si las echa.
    swarm: List(Swarm) = .{},
    /// Cómo se repite, si se repite.
    clones: List(Clones) = .{},
    /// Cómo son las letras, si es un texto.
    letters: List(Letters) = .{},
    /// Qué sale de su línea y por dónde pasa, si es una curva.
    curve: List(Curve) = .{},
    knots: List(Knot) = .{},
    /// Claves del material.
    tints: Track = .{},
};

const calm = [3]f32{ 9.81, 0, 0 };

const Sound = extern struct {
    name: List(u8) = .{},
    samples: List(i16) = .{},
    channels: u32 = 1,
    rate: u32 = 0,
    start: u32 = 0,
    volume: f32 = 1,
    /// Lo que se salta, lo que suena, lo que tarda en subir y en apagarse, en segundos.
    cut: [4]f32 = @splat(0),
};

const Clip = extern struct {
    name: List(u8) = .{},
    data: List(u8) = .{},
    kind: u32 = 0,
    start: u32 = 0,
    length: u32 = 0,
    blend: u32 = 0,
    /// En el orden de `Clip` en `scene.zig`.
    values: [13]f32 = @splat(0),
    /// De `Clip.Look`.
    keys: Track = .{},
};

/// Entre qué valores va cada uno.
const clip_limits = [13][2]f32{
    .{ 0, 36_000 }, .{ 0, 60 },   .{ 0, 60 }, .{ 0, 36_000 }, .{ 0, 1 }, .{ -2, 3 }, .{ -2, 3 },
    .{ 0.01, 10 },  .{ -0.9, 4 }, .{ 0, 1 },  .{ 0, 1 },      .{ 0, 1 }, .{ 0, 1 },
};

const Project = extern struct {
    meshes: List(Mesh) = .{},
    /// En orden de primer uso: las de color y después las demás.
    images: List(Picture) = .{},
    objects: List(Object) = .{},
    camera: Track = .{},
    weather: Track = .{},
    next_id: u32 = 0,
    end: u32 = 100,
    fps: u32 = 24,
    /// Si el cielo es el de la atmósfera, y cuánto polvo tiene.
    air: u32 = 0,
    haze: f32 = 1,
    /// Giro, altura y fuerza del sol, y fuerza del cielo.
    world: [4]f32 = .{ -0.7, 0.7, 3, 0.8 },
    /// Gravedad, fuerza del viento y hacia dónde sopla.
    forces: [3]f32 = calm,
    lens: Lens = .{},
    sounds: List(Sound) = .{},
    clips: List(Clip) = .{},
    /// La composición.
    steps: List(compose.Node) = .{},
    /// Las claves de los valores de cada nodo, o ninguna.
    moves: List(Track) = .{},
};

// ---------------------------------------------------------------- escritura

const Writer = struct {
    a: Allocator,
    out: std.ArrayListUnmanaged(u8) = .{},
    /// Dónde empieza el bloque abierto.
    start: usize = 0,

    fn bytes(w: *Writer, data: []const u8) Allocator.Error!void {
        try w.out.appendSlice(w.a, data);
    }
    /// Cualquier dato de 32 bits, o varios seguidos.
    fn put(w: *Writer, value: anytype) Allocator.Error!void {
        try w.bytes(std.mem.asBytes(&value));
    }
    fn many(w: *Writer, values: anytype) Allocator.Error!void {
        try w.bytes(std.mem.sliceAsBytes(values));
    }
    fn text(w: *Writer, value: List(u8)) Allocator.Error!void {
        try w.put(@as(u32, @intCast(value.count)));
        try w.bytes(value.slice());
    }
    fn begin(w: *Writer, tag: *const [4]u8) Allocator.Error!void {
        w.start = w.out.items.len;
        try w.bytes(tag);
        try w.put(@as(u64, 0));
    }
    fn body(w: *Writer) []u8 {
        return w.out.items[w.start + 12 ..];
    }
    fn close(w: *Writer) Allocator.Error!void {
        const own = w.out.items[w.start..];
        std.mem.writeInt(u64, own[4..12], w.body().len, .little);
        try w.put(crc32(crc32(0, own[0..4]), w.body()));
    }
    fn image(w: *Writer, p: Picture) Allocator.Error!void {
        try w.begin("IMAG");
        try w.text(p.name);
        try w.bytes(p.file.slice());
        try w.close();
    }
    /// Cada una, con el número de su pista.
    fn slopes(w: *Writer, which: usize, t: Track) Allocator.Error!void {
        for (t.slopes.slice()) |s| {
            try w.put(@as(u32, @intCast(which)));
            try w.put(s);
        }
    }
    fn track(w: *Writer, t: Track, comptime width: usize) Allocator.Error!void {
        try w.put(@as(u32, @intCast(t.frames.count)));
        for (t.frames.slice(), t.eases.slice(), 0..) |frame, ease, i| {
            try w.put([2]u32{ frame, ease });
            try w.many(t.values.slice()[i * width ..][0..width]);
        }
    }
};

fn write(a: Allocator, p: *const Project) Allocator.Error![]u8 {
    var w: Writer = .{ .a = a };
    const objects = p.objects.slice();
    // Lo que ocupa casi todo, para no tener que mover los datos al crecer.
    var size: usize = 4096 + objects.len * 256;
    for (p.meshes.slice()) |m| {
        size += 80 + m.positions.count * 12 + m.triangles.count * 12 + (m.sizes.count + m.corners.count) * 4 + m.uvs.count * 24;
    }
    for (p.images.slice()) |i| size += i.file.count + i.name.count + 32;
    try w.out.ensureTotalCapacity(a, size);

    try w.bytes(magic);
    try w.put(@as(u32, version));
    for (p.meshes.slice()) |m| {
        try w.begin("MALL");
        try w.put([2]u32{ @intCast(m.positions.count), @intCast(m.triangles.count) });
        try w.many(m.positions.slice());
        try w.many(m.triangles.slice());
        try w.close();
        // Aparte, para que una versión sin polígonos pueda leer los triángulos.
        if (m.has_polygons != 0) {
            try w.begin("POLI");
            try w.put(@as(u32, @intCast(m.sizes.count)));
            try w.many(m.sizes.slice());
            try w.many(m.corners.slice());
            try w.close();
        }
        if (m.has_uvs != 0) {
            try w.begin("UVS ");
            try w.many(m.uvs.slice());
            try w.close();
        }
    }

    try w.begin("OBJS");
    try w.put([2]u32{ p.next_id, @intCast(objects.len) });
    for (objects) |o| {
        try w.put(o.id);
        try w.text(o.name);
        try w.put([2]u32{ o.mesh, o.smooth });
        try w.put(o.values);
    }
    try w.close();

    var colors: usize = 0;
    var modified = false;
    var mapped = false;
    var maps = false;
    var animated = p.camera.frames.count > 0 or p.end != 100 or p.fps != 24;
    var bones = false;
    var weights = false;
    var physics = !std.meta.eql(p.forces, calm);
    for (objects) |o| {
        if (o.image != none) colors = @max(colors, o.image + 1);
        modified = modified or o.modifiers.active();
        mapped = mapped or o.mapped != 0;
        for (o.maps) |m| maps = maps or m != none;
        animated = animated or o.motion.frames.count > 0;
        bones = bones or o.bones.count > 0;
        weights = weights or o.weights.count > 0;
        physics = physics or o.pins.count > 0 or !std.meta.eql(o.physics, .{});
    }
    for (p.images.slice()[0..colors]) |i| try w.image(i);
    // Desde aquí, un elemento por objeto en el orden de OBJS.
    try w.begin("ASPE");
    for (objects) |o| {
        try w.put(o.look);
        try w.put([2]u32{ o.pattern, o.image });
    }
    try w.close();
    if (modified) {
        try w.begin("MODI");
        for (objects) |o| {
            try w.put([3]u32{ o.modifiers.mirror, o.modifiers.smooth, o.modifiers.count });
            try w.put(o.modifiers.offset);
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (!std.meta.eql(o.modifiers.more, Modifiers.More{})) break true;
    } else false) {
        try w.begin("MOD2");
        for (objects) |o| try w.put(o.modifiers.more);
        try w.close();
    }
    if (for (objects) |o| {
        if (!std.meta.eql(o.modifiers.extra, Modifiers.Extra{})) break true;
    } else false) {
        try w.begin("MOD3");
        for (objects) |o| try w.put(o.modifiers.extra);
        try w.close();
    }
    if (mapped) {
        try w.begin("MAPA");
        for (objects) |o| try w.put(o.mapped);
        try w.close();
    }
    if (maps) {
        for (p.images.slice()[colors..]) |i| try w.image(i);
        try w.begin("MAPS");
        for (objects) |o| {
            try w.put(o.maps);
            try w.put(o.relief);
        }
        try w.close();
    }
    if (animated) {
        try w.begin("ANIM");
        try w.put([2]u32{ p.end, p.fps });
        try w.track(p.camera, 6);
        for (objects) |o| try w.track(o.motion, 9);
        try w.close();
        // Pendientes a mano. La pista 0 es la de la cámara.
        const before = w.out.items.len;
        try w.begin("CURV");
        try w.slopes(0, p.camera);
        for (objects, 1..) |o, i| try w.slopes(i, o.motion);
        if (w.body().len > 0) try w.close() else w.out.shrinkRetainingCapacity(before);
    }
    if (p.weather.frames.count > 0 or for (objects) |o| {
        if (o.tints.frames.count > 0) break true;
    } else false) {
        // Lo del mundo y lo de cada material.
        try w.begin("TINT");
        try w.track(p.weather, 13);
        for (objects) |o| try w.track(o.tints, 13);
        try w.close();
    }
    if (bones) {
        try w.begin("HUES");
        for (objects) |o| {
            try w.put(@as(u32, @intCast(o.bones.count)));
            for (o.bones.slice()) |b| {
                try w.text(b.name);
                try w.put(b.parent);
                try w.put([3][3]f32{ b.head, b.tail, b.turn });
                try w.track(b.track, 3);
                try w.put(@as(u32, @intCast(b.track.slopes.count)));
                try w.many(b.track.slopes.slice());
            }
        }
        try w.close();
    }
    if (weights) {
        try w.begin("PESO");
        for (objects) |o| {
            try w.put(@as(u32, @intCast(o.weights.count)));
            try w.many(o.weights.slice());
        }
        try w.close();
    }
    try w.begin("MUND");
    try w.put(p.world);
    try w.close();
    if (p.air != 0) {
        try w.begin("AIRE");
        try w.put(p.haze);
        try w.close();
    }
    if (!std.meta.eql(p.lens, .{})) {
        try w.begin("LENT");
        try w.put(p.lens);
        try w.close();
    }
    if (p.sounds.count > 0) {
        try w.begin("SONI");
        try w.put(@as(u32, @intCast(p.sounds.count)));
        for (p.sounds.slice()) |s| {
            try w.text(s.name);
            try w.put([3]u32{ s.channels, s.rate, s.start });
            try w.put(s.volume);
            try w.put(@as(u32, @intCast(s.samples.count)));
            try w.many(s.samples.slice());
        }
        try w.close();
        const cut = for (p.sounds.slice()) |s| {
            if (!std.mem.eql(f32, &s.cut, &.{ 0, 0, 0, 0 })) break true;
        } else false;
        if (cut) {
            try w.begin("SONC");
            for (p.sounds.slice()) |s| try w.put(s.cut);
            try w.close();
        }
    }
    if (p.clips.count > 0) {
        try w.begin("CLIP");
        try w.put(@as(u32, @intCast(p.clips.count)));
        for (p.clips.slice()) |c| {
            try w.text(c.name);
            try w.put([4]u32{ c.kind, c.start, c.length, c.blend });
            try w.put(c.values);
            try w.text(c.data);
        }
        try w.close();
        if (for (p.clips.slice()) |c| {
            if (c.keys.frames.count > 0) break true;
        } else false) {
            try w.begin("CLAV");
            for (p.clips.slice()) |c| try w.track(c.keys, 8);
            try w.close();
        }
    }
    if (p.steps.count > 0) {
        try w.begin("COMP");
        try w.put(@as(u32, @intCast(p.steps.count)));
        try w.many(p.steps.slice());
        try w.close();
        if (p.moves.count == p.steps.count and for (p.moves.slice()) |t| {
            if (t.frames.count > 0) break true;
        } else false) {
            try w.begin("COMC");
            for (p.moves.slice()) |t| try w.track(t, compose.value_count);
            try w.close();
        }
    }
    // Las pendientes a mano de lo que no es movimiento: el mundo, los materiales y el
    // montaje, en ese orden.
    const pending = w.out.items.len;
    try w.begin("PEND");
    try w.slopes(0, p.weather);
    for (objects, 1..) |o, i| try w.slopes(i, o.tints);
    for (p.clips.slice(), objects.len + 1..) |c, i| try w.slopes(i, c.keys);
    if (w.body().len > 0) try w.close() else w.out.shrinkRetainingCapacity(pending);
    if (physics) {
        try w.begin("FISI");
        try w.put(p.forces);
        for (objects) |o| {
            try w.put(o.physics);
            try w.put(@as(u32, @intCast(o.pins.count)));
            try w.many(o.pins.slice());
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.link[0] != none) break true;
    } else false) {
        try w.begin("SOLI");
        for (objects) |o| try w.put(o.link);
        try w.close();
    }
    if (for (objects) |o| {
        if (o.parent != none) break true;
    } else false) {
        try w.begin("PADR");
        for (objects) |o| {
            try w.put(o.parent);
            try w.put(o.hold);
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.role[0] != 0) break true;
    } else false) {
        try w.begin("PAPL");
        for (objects) |o| {
            try w.put(o.role);
            try w.put(o.role_values);
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.script.count > 0) break true;
    } else false) {
        try w.begin("GUIO");
        // El que ya ha salido en otro objeto se guarda una vez.
        for (objects, 0..) |o, i| {
            const same = for (objects[0..i], 0..) |other, k| {
                if (std.mem.eql(u8, o.script.slice(), other.script.slice())) break k;
            } else none;
            try w.put(@as(u32, @intCast(same)));
            if (same == none) try w.text(o.script);
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.nodes.count > 0) break true;
    } else false) {
        try w.begin("NODO");
        for (objects) |o| {
            try w.put(@as(u32, @intCast(o.nodes.count)));
            try w.many(o.nodes.slice());
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.acts.count > 0) break true;
    } else false) {
        try w.begin("HACE");
        for (objects) |o| {
            try w.put(@as(u32, @intCast(o.acts.count)));
            try w.many(o.acts.slice());
        }
        try w.close();
    }
    if (for (objects) |o| {
        if (o.hair.count > 0) break true;
    } else false) {
        try w.begin("PELO");
        for (objects) |o| {
            // Un 1 era el pelo sin vaivén.
            try w.put(@as(u32, @intCast(o.hair.count * 2)));
            if (o.hair.count == 0) continue;
            try w.many(o.hair.slice());
            try w.put(@as(u32, @intCast(o.scalp.count)));
            try w.many(o.scalp.slice());
        }
        try w.close();
    }
    inline for (.{ .{ "PEIN", "combed" }, .{ "PART", "swarm" }, .{ "CLON", "clones" }, .{ "TEXT", "letters" }, .{ "LINE", "curve" }, .{ "NUDO", "knots" } }) |pair| {
        if (for (objects) |o| {
            if (@field(o, pair[1]).count > 0) break true;
        } else false) {
            try w.begin(pair[0]);
            for (objects) |o| {
                try w.put(@as(u32, @intCast(@field(o, pair[1]).count)));
                try w.many(@field(o, pair[1]).slice());
            }
            try w.close();
        }
    }
    try w.begin("FIN ");
    try w.close();
    return w.out.items;
}

// ------------------------------------------------------------------ lectura

const Reader = struct {
    a: Allocator,
    data: []const u8,
    report: *Report,

    fn take(r: *Reader, n: usize) Failure![]const u8 {
        if (n > r.data.len) return r.report.say("el archivo está incompleto");
        defer r.data = r.data[n..];
        return r.data[0..n];
    }
    fn u(r: *Reader) Failure!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
    fn f(r: *Reader) Failure!f32 {
        return (try r.floats(1))[0];
    }
    fn floats(r: *Reader, comptime n: usize) Failure![n]f32 {
        const values = std.mem.bytesToValue([n]f32, (try r.take(n * 4))[0 .. n * 4]);
        try r.finite(&values);
        return values;
    }
    fn finite(r: *Reader, values: []const f32) Failure!void {
        var bad: u32 = 0;
        for (values) |v| bad |= @intFromBool(@as(u32, @bitCast(v)) & 0x7F80_0000 == 0x7F80_0000);
        if (bad != 0) return r.report.say("número no finito");
    }
    /// Copia alineada de `n` elementos seguidos. No reserva más de lo que hay.
    fn copy(r: *Reader, comptime T: type, n: usize) Failure!List(T) {
        const data = try r.take(std.math.mul(usize, n, @sizeOf(T)) catch std.math.maxInt(usize));
        const out = try r.a.alloc(T, n);
        @memcpy(std.mem.sliceAsBytes(out), data);
        return List(T).from(out);
    }
    fn text(r: *Reader) Failure!List(u8) {
        return List(u8).from(try r.take(try r.u()));
    }
    fn track(r: *Reader, comptime width: usize) Failure!Track {
        const count: usize = try r.u();
        const Key = extern struct { frame: u32, ease: u32, values: [width]f32 };
        const keys = (try r.copy(Key, count)).slice();
        const frames = try r.a.alloc(u32, count);
        const eases = try r.a.alloc(u32, count);
        const values = try r.a.alloc([width]f32, count);
        for (keys, frames, eases, values) |k, *frame, *ease, *value| {
            frame.* = @min(k.frame, max_frame);
            ease.* = if (k.ease > 2) 0 else k.ease;
            value.* = k.values;
        }
        const flat = @as([*]const f32, @ptrCast(values.ptr))[0 .. count * width];
        try r.finite(flat);
        return .{ .frames = List(u32).from(frames), .eases = List(u32).from(eases), .values = List(f32).from(flat) };
    }
    fn slope(r: *Reader) Failure!Slope {
        return .{ .frame = try r.u(), .value = try r.u(), .side = @min(try r.u(), 1), .slope = try r.f() };
    }
};

fn read(a: Allocator, data: []const u8, p: *Project, report: *Report) Failure!void {
    var file: Reader = .{ .a = a, .data = data, .report = report };
    if (!std.mem.startsWith(u8, data, magic)) return report.say("no es un proyecto de Edilpir");
    file.data = data[magic.len..];
    const own_version = try file.u();
    if (own_version < 1 or own_version > version) {
        return report.print("versión de formato {} no compatible", .{own_version});
    }
    var meshes: std.ArrayListUnmanaged(Mesh) = .{};
    var images: std.ArrayListUnmanaged(Picture) = .{};
    var objects: std.ArrayListUnmanaged(Object) = .{};
    var seen: std.AutoHashMapUnmanaged(u32, void) = .{};
    while (true) {
        const tag = (try file.take(4))[0..4];
        const length = std.mem.readInt(u64, (try file.take(8))[0..8], .little);
        const body = try file.take(std.math.cast(usize, length) orelse std.math.maxInt(usize));
        const sum = crc32(if (own_version == 1) 0 else crc32(0, tag), body);
        if (sum != try file.u()) return report.say("los datos están dañados (CRC incorrecto)");
        var r: Reader = .{ .a = a, .data = body, .report = report };
        switch (std.mem.readInt(u32, tag, .big)) {
            name("MALL") => {
                const vertices: usize = try r.u();
                const triangles: usize = try r.u();
                if ((vertices + triangles) * 12 != r.data.len) return report.say("malla con tamaño incorrecto");
                const positions = try r.copy([3]f32, vertices);
                try r.finite(@as([*]const f32, @ptrCast(positions.items))[0 .. vertices * 3]);
                try meshes.append(a, .{ .positions = positions, .triangles = try r.copy([3]u32, triangles) });
            },
            name("POLI") => {
                if (meshes.items.len == 0) return report.say("polígonos sin malla");
                const mesh = &meshes.items[meshes.items.len - 1];
                const wrong = "polígonos con tamaño incorrecto";
                mesh.sizes = try r.copy(u32, try r.u());
                var total: usize = 0;
                for (mesh.sizes.slice()) |n| {
                    if (n < 3) return report.say(wrong);
                    total += n;
                }
                if (total * 4 != r.data.len) return report.say(wrong);
                mesh.corners = try r.copy(u32, total);
                mesh.has_polygons = 1;
            },
            name("UVS ") => {
                if (meshes.items.len == 0) return report.say("UV sin malla");
                const mesh = &meshes.items[meshes.items.len - 1];
                if (r.data.len != mesh.triangles.count * 24) return report.say("UV con tamaño incorrecto");
                mesh.uvs = try r.copy([6]f32, mesh.triangles.count);
                try r.finite(@as([*]const f32, @ptrCast(mesh.uvs.items))[0 .. mesh.uvs.count * 6]);
                mesh.has_uvs = 1;
            },
            name("OBJS") => {
                p.next_id = try r.u();
                for (0..try r.u()) |_| {
                    const id = try r.u();
                    const own_name = try r.text();
                    const mesh = try r.u();
                    if (mesh >= meshes.items.len) return report.say("objeto sin malla");
                    if (id >= p.next_id or (try seen.getOrPut(a, id)).found_existing) {
                        return report.say("identificador de objeto repetido o no válido");
                    }
                    const smooth = try r.u();
                    try objects.append(a, .{
                        .id = id,
                        .name = own_name,
                        .mesh = mesh,
                        .smooth = smooth & 3,
                        .values = try r.floats(15),
                    });
                }
            },
            name("IMAG") => try images.append(a, .{ .name = try r.text(), .file = List(u8).from(r.data) }),
            name("ASPE") => for (objects.items) |*o| {
                o.look = try r.floats(6);
                o.pattern = try r.u();
                if (o.pattern > 3) return report.say("dibujo de material desconocido");
                o.image = try image(&r, images.items.len);
            },
            name("MODI") => for (objects.items) |*o| {
                o.modifiers = .{
                    .mirror = try r.u() & 7,
                    .smooth = try r.u(),
                    .count = try r.u(),
                    .offset = try r.floats(3),
                };
            },
            name("MOD2") => for (objects.items) |*o| {
                o.modifiers.more = .{
                    .round = try r.f(),
                    .steps = try r.u(),
                    .thick = try r.f(),
                    .axis = try r.u(),
                    .twist = try r.f(),
                    .taper = try r.f(),
                    .ring = try r.u(),
                    .radius = try r.f(),
                };
            },
            name("MOD3") => for (objects.items) |*o| {
                o.modifiers.extra = .{ .bend = try r.f(), .lean = try r.f(), .bumps = try r.f(), .grain = try r.f() };
            },
            name("MAPA") => for (objects.items) |*o| {
                o.mapped = @intFromBool(try r.u() != 0);
            },
            name("MAPS") => for (objects.items) |*o| {
                for (&o.maps) |*m| m.* = try image(&r, images.items.len);
                o.relief = try r.f();
            },
            name("ANIM") => {
                p.end = std.math.clamp(try r.u(), 1, max_frame);
                p.fps = std.math.clamp(try r.u(), 1, 240);
                p.camera = try r.track(6);
                for (objects.items) |*o| o.motion = try r.track(9);
            },
            name("TINT") => {
                p.weather = try r.track(13);
                for (objects.items) |*o| o.tints = try r.track(13);
            },
            name("CURV"), name("PEND") => {
                const motion = std.mem.eql(u8, tag, "CURV");
                const clips = @constCast(p.clips.slice());
                var last: u32 = none;
                var list: std.ArrayListUnmanaged(Slope) = .{};
                while (r.data.len > 0) {
                    const which = try r.u();
                    const slope = try r.slope();
                    const count = objects.items.len;
                    const own: *Track = if (which == 0)
                        (if (motion) &p.camera else &p.weather)
                    else if (which <= count)
                        (if (motion) &objects.items[which - 1].motion else &objects.items[which - 1].tints)
                    else if (!motion and which - 1 - count < clips.len)
                        &clips[which - 1 - count].keys
                    else
                        return report.say("pendientes de una animación que no existe");
                    // En la cámara y en el mundo sobran, y no hacen daño.
                    if (own.frames.count == 0 and which > 0) return report.say("pendientes de una animación que no existe");
                    // Las de una pista van seguidas.
                    if (which != last) list = .{};
                    last = which;
                    if (list.items.len == 0) try list.appendSlice(a, own.slopes.slice());
                    try list.append(a, slope);
                    own.slopes = List(Slope).from(list.items);
                }
            },
            name("HUES") => for (objects.items) |*o| {
                const wrong = "esqueleto no válido";
                const count = try r.u();
                if (count > max_bones) return report.say(wrong);
                const bones = try a.alloc(Bone, count);
                for (bones, 0..) |*b, i| {
                    b.name = try r.text();
                    b.parent = try r.u();
                    if (b.parent != none and b.parent >= i) return report.say(wrong);
                    b.head = try r.floats(3);
                    b.tail = try r.floats(3);
                    b.turn = try r.floats(3);
                    b.track = try r.track(3);
                    b.track.slopes = try r.copy(Slope, try r.u());
                    for (b.track.slopes.slice()) |s| {
                        try r.finite(&.{s.slope});
                        if (s.side > 1) return report.say(wrong);
                    }
                }
                o.bones = List(Bone).from(bones);
            },
            name("PESO") => for (objects.items) |*o| {
                const wrong = "pesos no válidos";
                o.weights = try r.copy(Weight, try r.u());
                if (o.weights.count == 0) continue;
                if (o.bones.count == 0 or o.weights.count != meshes.items[o.mesh].positions.count) return report.say(wrong);
                for (o.weights.slice()) |w| {
                    try r.finite(&w.parts);
                    var whole: f32 = 0;
                    for (w.bones, w.parts) |b, part| {
                        if (part < 0 or (part > 0 and b >= o.bones.count)) return report.say(wrong);
                        whole += part;
                    }
                    if (!(whole > 0.5 and whole < 2)) return report.say(wrong);
                }
            },
            name("MUND") => {
                p.world = try r.floats(4);
                p.air = 0;
                p.haze = 1;
            },
            name("AIRE") => {
                p.air = 1;
                p.haze = try r.f();
            },
            name("LENT") => p.lens = @as(Lens, @bitCast(try r.floats(8))).clean(),
            name("SONI") => {
                const n = try r.u();
                if (n > 16) return report.say("demasiados sonidos");
                const all = try r.a.alloc(Sound, n);
                for (all) |*s| {
                    s.* = .{};
                    s.name = try r.text();
                    s.channels = try r.u();
                    s.rate = try r.u();
                    s.start = @min(try r.u(), 100_000);
                    s.volume = std.math.clamp(try r.f(), 0, 4);
                    if (s.channels == 0 or s.channels > 2 or s.rate == 0 or s.rate > 768_000) return report.say("sonido no válido");
                    s.samples = try r.copy(i16, try r.u());
                    if (s.samples.count == 0 or s.samples.count % s.channels != 0) return report.say("sonido no válido");
                }
                p.sounds = List(Sound).from(all);
            },
            name("SONC") => for (@constCast(p.sounds.slice())) |*s| {
                for (&s.cut) |*x| x.* = std.math.clamp(try r.f(), 0, 36_000);
            },
            name("CLIP") => {
                const n = try r.u();
                if (n > 24) return report.say("demasiadas cosas en el montaje");
                const all = try r.a.alloc(Clip, n);
                for (all) |*c| {
                    c.* = .{ .name = try r.text() };
                    c.kind = try r.u();
                    c.start = @min(try r.u(), 100_000);
                    c.length = std.math.clamp(try r.u(), 1, 100_000);
                    c.blend = try r.u();
                    if (c.kind == 0 or c.kind > 4 or c.blend > 4) return report.say("montaje desconocido");
                    c.values = try r.floats(13);
                    for (&c.values, clip_limits) |*x, s| x.* = std.math.clamp(x.*, s[0], s[1]);
                    c.data = try r.text();
                    // Una imagen o un vídeo sin archivo no se pueden enseñar.
                    if ((c.data.count > 0) != (c.kind <= 2)) return report.say("montaje no válido");
                }
                p.clips = List(Clip).from(all);
            },
            name("COMP") => {
                p.steps = try r.copy(compose.Node, try r.u());
                if (!compose.Node.check(p.steps.slice())) return report.say("composición no válida");
            },
            name("COMC") => {
                const moves = try a.alloc(Track, p.steps.count);
                for (moves) |*t| t.* = try r.track(compose.value_count);
                p.moves = List(Track).from(moves);
            },
            name("CLAV") => for (@constCast(p.clips.slice())) |*c| {
                c.keys = try r.track(8);
            },
            name("FISI") => {
                p.forces = try r.floats(3);
                for (objects.items) |*o| {
                    o.physics = .{ .kind = try r.u(), .values = try r.floats(8) };
                    if (o.physics.kind > 5) return report.say("física desconocida");
                    o.pins = try r.copy([3]f32, try r.u());
                    try r.finite(@as([*]const f32, @ptrCast(o.pins.items))[0 .. o.pins.count * 3]);
                }
            },
            name("SOLI") => for (objects.items) |*o| {
                o.link = .{ try r.u(), try r.u() };
                if (o.link[1] > 2) return report.say("sólido desconocido");
            },
            name("PADR") => for (objects.items) |*o| {
                o.parent = try r.u();
                o.hold = try r.floats(9);
            },
            name("PAPL") => for (objects.items) |*o| {
                o.role = .{ try r.u(), try r.u() };
                o.role_values = try r.floats(2);
                if (o.role[0] > 8 or o.role[1] > 2) return report.say("papel desconocido");
            },
            name("GUIO") => for (objects.items, 0..) |*o, i| {
                const same = try r.u();
                if (same != none and same >= i) return report.say("script no válido");
                o.script = if (same == none) try r.text() else objects.items[same].script;
                const s = o.script.slice();
                if (s.len > 0 and std.mem.indexOfScalar(u8, "czsf", s[0]) == null) return report.say("lenguaje de script desconocido");
                if (!std.unicode.utf8ValidateSlice(s)) return report.say("script con un texto no válido");
            },
            name("NODO") => for (objects.items) |*o| {
                o.nodes = try r.copy(shader.Node, try r.u());
                if (!shader.check(o.nodes.items, o.nodes.count)) return report.say("nodos de material no válidos");
            },
            name("HACE") => for (objects.items) |*o| {
                o.acts = try r.copy(behave.Node, try r.u());
                if (!behave.Node.check(o.acts.slice())) return report.say("comportamiento no válido");
            },
            name("PELO") => for (objects.items) |*o| {
                const count = try r.u();
                if (count > 2) return report.say("pelo desconocido");
                if (count == 0) continue;
                if (count == 2) o.hair = try r.copy(Hair, 1) else {
                    const hair = try r.a.alloc(Hair, 1);
                    hair[0] = .{};
                    @memcpy(std.mem.asBytes(&hair[0])[0..@offsetOf(Hair, "sway")], try r.take(@offsetOf(Hair, "sway")));
                    o.hair = List(Hair).from(hair);
                }
                // Los valores fuera de sitio se corrigen; los que no son números, no.
                try r.finite(@as([*]const f32, @ptrCast(&o.hair.items[0].length))[0..16]);
                @constCast(&o.hair.items[0]).* = o.hair.items[0].clean();
                o.scalp = try r.copy([3]f32, try r.u());
                try r.finite(@as([*]const f32, @ptrCast(o.scalp.items))[0 .. o.scalp.count * 3]);
            },
            name("PEIN") => for (objects.items) |*o| {
                o.combed = try r.copy(Guide, try r.u());
                try r.finite(@as([*]const f32, @ptrCast(o.combed.items))[0 .. o.combed.count * 11]);
                for (@constCast(o.combed.slice())) |*g| g.* = g.clean();
            },
            name("PART") => for (objects.items) |*o| {
                const count = try r.u();
                if (count > 1) return report.say("partículas desconocidas");
                if (count == 0) continue;
                o.swarm = try r.copy(Swarm, 1);
                try r.finite(@as([*]const f32, @ptrCast(&o.swarm.items[0].from))[0..20]);
                @constCast(&o.swarm.items[0]).* = o.swarm.items[0].clean();
            },
            name("CLON") => for (objects.items) |*o| {
                const count = try r.u();
                if (count > 1) return report.say("copias desconocidas");
                if (count == 0) continue;
                o.clones = try r.copy(Clones, 1);
                try r.finite(@as([*]const f32, @ptrCast(&o.clones.items[0].gap))[0..30]);
                @constCast(&o.clones.items[0]).* = o.clones.items[0].clean();
            },
            name("TEXT") => for (objects.items) |*o| {
                const count = try r.u();
                if (count > 1) return report.say("texto desconocido");
                if (count == 0) continue;
                o.letters = try r.copy(Letters, 1);
                try r.finite(@as([*]const f32, @ptrCast(o.letters.items))[0..4]);
                @constCast(&o.letters.items[0]).* = o.letters.items[0].clean();
            },
            name("LINE") => for (objects.items) |*o| {
                const count = try r.u();
                if (count > 1) return report.say("curva desconocida");
                if (count == 0) continue;
                o.curve = try r.copy(Curve, 1);
                try r.finite(@as([*]const f32, @ptrCast(&o.curve.items[0].radius))[0..5]);
                @constCast(&o.curve.items[0]).* = o.curve.items[0].clean();
            },
            name("NUDO") => for (objects.items) |*o| {
                o.knots = try r.copy(Knot, try r.u());
                for (@constCast(o.knots.slice())) |*k| {
                    try r.finite(@as([*]const f32, @ptrCast(k))[0..4]);
                    k.* = k.clean();
                }
            },
            name("FIN ") => break,
            else => {},
        }
    }
    p.meshes = List(Mesh).from(meshes.items);
    p.images = List(Picture).from(images.items);
    p.objects = List(Object).from(objects.items);
}

fn name(comptime tag: *const [4]u8) u32 {
    return comptime std.mem.readInt(u32, tag, .big);
}

fn image(r: *Reader, count: usize) Failure!u32 {
    const i = try r.u();
    if (i != none and i >= count) return r.report.say("falta una imagen");
    return i;
}

// ----------------------------------------------------------------- frontera

/// Archivo completo de un proyecto. Nulo si no hay memoria.
export fn edilpir_project_write(p: *const Project, out: *[*]const u8, size: *usize) ?*Arena {
    const own = picture.arena() orelse return null;
    const file = write(own.allocator(), p) catch {
        picture.edilpir_files_release(own);
        return null;
    };
    out.* = file.ptr;
    size.* = file.len;
    return own;
}

/// Lee un proyecto. `data` debe seguir existiendo mientras se use el resultado. Si
/// falla deja en `message` el motivo; si no, lo deja vacío.
export fn edilpir_project_read(data: [*]const u8, size: usize, out: *Project, message: *[*]const u8, message_size: *usize) ?*Arena {
    const own = picture.arena() orelse return null;
    out.* = .{};
    message_size.* = 0;
    var report: Report = .{};
    read(own.allocator(), data[0..size], out, &report) catch {
        const text = own.allocator().dupe(u8, report.text) catch "?";
        message.* = text.ptr;
        message_size.* = text.len;
    };
    return own;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "ida y vuelta, cortes y daños" {
    var own = Arena.init(testing.allocator);
    defer own.deinit();
    const a = own.allocator();
    const mesh: Mesh = .{
        .positions = List([3]f32).from(&.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }),
        .triangles = List([3]u32).from(&.{.{ 0, 1, 2 }}),
        .sizes = List(u32).from(&.{3}),
        .corners = List(u32).from(&.{ 0, 1, 2 }),
        .uvs = List([6]f32).from(&.{.{ 0, 0, 1, 0, 0, 1 }}),
        .has_polygons = 1,
        .has_uvs = 1,
    };
    const track: Track = .{
        .frames = List(u32).from(&.{ 3, 9 }),
        .eases = List(u32).from(&.{ 0, 2 }),
        .values = List(f32).from(&(.{1.0} ** 9 ++ .{2.0} ** 9)),
        .slopes = List(Slope).from(&.{ .{ .frame = 3, .value = 1, .side = 1, .slope = 4 }, .{ .frame = 9, .value = 0, .side = 0, .slope = 5 } }),
    };
    var bone: Bone = .{
        .name = List(u8).from("Hueso"),
        .parent = none,
        .head = .{ 0, 0, 0 },
        .tail = .{ 0, 1, 0 },
        .turn = .{ 0.1, 0.2, 0.3 },
        .track = track,
    };
    bone.track.values.count = 6;
    var child = bone;
    child.parent = 0;
    var nodes = [_]shader.Node{ .init(.noise, 0, .{ 1, 2 }), .init(.output, 0, .{ 9, 2 }) };
    nodes[1].links[1] = 0;
    var steps = [_]compose.Node{ .init(.glow, 1, .{ 1, 2 }), .init(.output, 0, .{ 9, 2 }) };
    steps[1].links[0] = 0;
    const base: Object = .{
        .name = List(u8).from("Uno"),
        .id = 4,
        .mesh = 0,
        .smooth = 1,
        .values = @splat(0.5),
        .motion = track,
        .bones = List(Bone).from(&.{ bone, child }),
        .weights = List(Weight).from(&(.{Weight{ .bones = .{ 1, 0, 0, 0 }, .parts = .{ 0.75, 0.25, 0, 0 } }} ** 3)),
        .image = 0,
        .pattern = 3,
        .maps = .{ 1, 0, none },
        .modifiers = .{ .mirror = 5, .count = 3, .more = .{ .thick = 0.5, .ring = 6 }, .extra = .{ .bend = 0.7, .bumps = 0.1 } },
        .physics = .{ .kind = 1 },
        .link = .{ 0, 1 },
        .parent = 7,
        .hold = .{ 1, 2, 3, 0, 0, 0, 1, 1, 1 },
        .role = .{ 2, 0 },
        .role_values = .{ 3, 4 },
        .script = List(u8).from("cvoid al_empezar(Objeto yo) {}"),
        .nodes = List(shader.Node).from(&nodes),
        .acts = List(behave.Node).from(&.{ .init(.key, 14, .{ 1, 2 }), .init(.points, 0, .{ 9, 2 }) }),
        .pins = List([3]f32).from(&.{ .{ 0, 0, 0 }, .{ 0, 1, 0 } }),
    };
    var other = base;
    other.id = 7;
    other.motion = .{};
    const png: Picture = .{ .name = List(u8).from("a.png"), .file = List(u8).from("datos") };
    var camera = track;
    camera.values.count = 12;
    var weather = track;
    weather.values = List(f32).from(&(.{3.0} ** 26));
    var moves = track;
    moves.values.count = 16;
    const project: Project = .{
        .meshes = List(Mesh).from(&.{mesh}),
        .images = List(Picture).from(&.{ png, png }),
        .objects = List(Object).from(&.{ base, other, .{ .name = List(u8).from(""), .id = 0, .mesh = 0, .smooth = 0, .values = @splat(1) } }),
        .camera = camera,
        .next_id = 9,
        .air = 1,
        .haze = 2,
        .lens = .{ .aperture = 0.1, .bloom = 0.5 },
        .weather = weather,
        .steps = List(compose.Node).from(&steps),
        .moves = List(Track).from(&.{ .{ .frames = List(u32).from(&.{ 2, 9 }), .eases = List(u32).from(&.{ 0, 1 }), .values = List(f32).from(&@as([24]f32, @splat(0.5))) }, .{} }),
        .clips = List(Clip).from(&.{ .{ .kind = 3, .length = 9, .values = @splat(0.5), .keys = moves }, .{ .kind = 4, .length = 1, .values = @splat(1) } }),
    };
    const good = try write(a, &project);
    var report: Report = .{};
    var back: Project = .{};
    try read(a, good, &back, &report);
    try testing.expectEqualSlices(u8, good, try write(a, &back));
    try testing.expectEqual(2, back.objects.slice()[1].pins.count);
    try testing.expectEqual(0, back.objects.slice()[1].nodes.slice()[1].links[1]);
    try testing.expect(back.weather.slopes.count == 2 and back.clips.slice()[0].keys.slopes.count == 2);
    try testing.expectEqual(2, back.objects.slice()[1].bones.slice()[1].track.slopes.count);
    var bad = try a.dupe(u8, good);
    for (0..good.len) |i| {
        back = .{};
        try testing.expectError(error.Wrong, read(a, good[0..i], &back, &report));
        bad[i] ^= 0x41;
        try testing.expectError(error.Wrong, read(a, bad, &back, &report));
        bad[i] = good[i];
    }
}

test "contenido absurdo con sumas correctas" {
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    const tags = "MALLPOLIUVS OBJSIMAGASPEMODIMAPAMAPSANIMCURVHUESPESOMUNDAIREFISIMOD2MOD3SOLIPADRGUIONODOHACEPELOPEINPARTCLONTEXTLENTSONISONCCLIPCLAVPENDCOMP";
    for (0..3000) |_| {
        var own = Arena.init(testing.allocator);
        defer own.deinit();
        var w: Writer = .{ .a = own.allocator() };
        try w.bytes(magic);
        try w.put(@as(u32, version));
        // Una malla y un objeto válidos, y después cualquier cosa.
        try w.begin("MALL");
        try w.put([2]u32{ 1, 0 });
        try w.put([3]f32{ 0, 0, 0 });
        try w.close();
        try w.begin("OBJS");
        try w.put([5]u32{ 9, 1, 3, 0, 0 });
        try w.put(@as(u32, 0));
        try w.put(@as([15]f32, @splat(0)));
        try w.close();
        for (0..6) |_| {
            try w.begin(tags[r.uintLessThan(usize, tags.len / 4) * 4 ..][0..4]);
            for (0..r.uintLessThan(usize, 60)) |_| {
                try w.put(switch (r.uintLessThan(u32, 6)) {
                    0 => r.int(u32),
                    1 => none,
                    else => r.uintLessThan(u32, 4),
                });
            }
            try w.close();
        }
        try w.begin("FIN ");
        try w.close();
        var out: Project = .{};
        var report: Report = .{};
        read(own.allocator(), w.out.items, &out, &report) catch continue;
        _ = try write(own.allocator(), &out);
    }
}
