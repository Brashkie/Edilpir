//! Rasterizador de la vista de trabajo. Se compila una vez por nivel de CPU.
//!
//! 1. Vértices: proyección a coordenadas de punto fijo.
//! 2. Triángulos y marcas: descarte, recorte, sombreado y reparto en baldosas.
//! 3. Baldosas: cada una se rellena en un búfer local que cabe en caché y se
//!    copia a la imagen. Al ser disjuntas no hay bloqueos, y el resultado no
//!    depende del número de hilos.
//! 4. Alambre de la malla que se edita, directo sobre la imagen acabada.
//!
//! La cobertura usa aristas enteras exactas con la regla superior-izquierda: dos
//! triángulos que comparten arista no dejan huecos ni pintan dos veces.
//!
//! Quien llama reparte los trabajos entre hilos (`Table`). Los índices de las
//! mallas se dan por buenos. Los búferes se conservan entre fotogramas.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("math.zig");
const looks = @import("look.zig");
const lights = @import("backdrop.zig");
const Look = looks.Look;
const Span = looks.Span;
const surface = @import("plane.zig");
const Buffer = @import("buffer.zig").Buffer;

pub const panic = std.debug.simple_panic;

const V = m.V;
const P = m.P;
const Uv = [2]f32;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;

const page = std.heap.page_allocator;
const Error = error{OutOfMemory};

const lanes = 8;
const F = @Vector(lanes, f32);
const I = @Vector(lanes, i32);
const U = @Vector(lanes, u32);

inline fn all(x: f32) F {
    return @splat(x);
}
/// 0, 1, 2...
const ramp: F = std.simd.iota(f32, lanes);
const ramp_i: I = std.simd.iota(i32, lanes);

// ------------------------------------------------------------------ frontera

const tile_size = looks.tile_size;
const max_size = 16384;
/// Unidad del byte que la pantalla ignora. Ahí se guarda de qué objeto
/// seleccionado es cada píxel, o 0.
const selected_unit: u32 = 0x0100_0000;
const outline_color: u32 = 0x00FF_A028;

const Shape = looks.Shape;

/// Línea o punto sobre la imagen.
const Mark = extern struct { from: P, to: P, color: u32, width: u8 };

/// Las aristas de una malla y, si se eligen vértices, también ellos, encima de lo
/// dibujado. Debe coincidir con `RawWires` en `src/raster.rs`.
const Wires = extern struct {
    positions: [*]const P,
    count: usize,
    edges: [*]const [2]u32,
    edge_count: usize,
    /// Por arista, si está elegida.
    edges_on: [*]const bool,
    /// Por vértice, o nulo si no se dibujan.
    points_on: ?[*]const bool,
    to_world: m.Affine,
};

const PaintFn = *const fn (*const Span, [*]const f32, u32, [*]u32) callconv(.c) void;

const Frame = extern struct {
    shapes: [*]const Shape,
    shape_count: usize,
    marks: [*]const Mark,
    mark_count: usize,
    /// Por marca: 1 si se ve algún píxel suyo.
    seen: [*]u8,
    /// Con `ids` no cuenta.
    wires: ?*const Wires,
    pixels: [*]u32,
    paint: PaintFn,
    eye: P,
    right: P,
    up: P,
    forward: P,
    tan_half_fov: f32,
    near: f32,
    width: u32,
    height: u32,
    threads: u32,
    cull: u32,
    grid: u32,
    /// 1: en lugar de la imagen, escribe el índice de cada objeto más 1. 2: solo interesa
    /// `far`, y `pixels` no se toca.
    ids: u32,
    /// Si no es nulo, recibe `near / w` de cada píxel, sin las marcas.
    far: ?[*]f32,
    /// Con ella, los píxeles se iluminan después de saber qué hay en cada uno. Con `ids` no
    /// cuenta.
    lit: ?*const looks.Lit,
    /// Si no es nulo, qué cuadros hay que hacer; los demás se quedan como estaban. Solo cuenta
    /// con `ids` = 2.
    stale: ?[*]const u8,
};

/// Cuántos trabajos tiene cada fase; el contorno se hace en dos.
const Plan = extern struct {
    vertices: usize,
    triangles: usize,
    marks: usize,
    tiles: usize,
    /// Iluminar cada baldosa, cuando ya se sabe lo que hay en todas.
    lights: usize,
    spots: usize,
    /// Los de cada clase de alambre, que van una detrás de otra.
    wires: [wire_steps]usize,
    outline: usize,
};

const Table = extern struct {
    create: *const fn () callconv(.c) ?*Raster,
    destroy: *const fn (*Raster) callconv(.c) void,
    /// Falso si no hay memoria. Lo que indica `Frame` debe durar hasta el final.
    begin: *const fn (*Raster, *const Frame, *Plan) callconv(.c) bool,
    vertices: *const fn (*Raster, usize) callconv(.c) void,
    triangles: *const fn (*Raster, usize) callconv(.c) void,
    marks: *const fn (*Raster, usize) callconv(.c) void,
    tile: *const fn (*Raster, usize) callconv(.c) void,
    light: *const fn (*Raster, usize) callconv(.c) void,
    spots: *const fn (*Raster, usize) callconv(.c) void,
    wires: *const fn (*Raster, usize, usize) callconv(.c) void,
    find_outline: *const fn (*Raster, usize) callconv(.c) void,
    draw_outline: *const fn (*Raster, usize) callconv(.c) void,
    /// Triángulos que han sobrevivido al descarte.
    drawn: *const fn (*const Raster) callconv(.c) usize,
};

const table: Table = .{
    .create = create,
    .destroy = destroy,
    .begin = begin,
    .vertices = projectBatch,
    .triangles = fillChunk,
    .marks = fillMarks,
    .tile = drawTile,
    .light = lightTile,
    .spots = placeSpots,
    .wires = drawWires,
    .find_outline = findOutline,
    .draw_outline = drawOutline,
    .drawn = drawn,
};

comptime {
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    @export(&table, .{ .name = if (wide) "edilpir_raster_v3" else "edilpir_raster_base" });
}

// ------------------------------------------------------------------ memoria

/// Qué elementos tocan cada baldosa. Primero se apuntan todos y luego se
/// ordenan contando, así que no hay una lista por baldosa.
const Bins = struct {
    /// Baldosas de cada elemento: primera y última columna y fila, en bytes.
    ranges: Buffer([4]u8) = .{},
    starts: Buffer(u32) = .{},
    items: Buffer(u32) = .{},

    fn sort(b: *Bins, columns: usize, tiles: usize) Error!void {
        try b.starts.resize(tiles + 2);
        const starts = b.starts.items;
        @memset(starts, 0);
        for (b.ranges.items) |r| {
            var row: usize = r[2];
            while (row <= r[3]) : (row += 1) {
                for (starts[row * columns + r[0] + 2 ..][0 .. @as(usize, r[1]) - r[0] + 1]) |*s| s.* += 1;
            }
        }
        for (2..starts.len) |i| starts[i] += starts[i - 1];
        try b.items.resize(starts[tiles + 1]);
        for (b.ranges.items, 0..) |r, i| {
            var row: usize = r[2];
            while (row <= r[3]) : (row += 1) {
                for (starts[row * columns + r[0] + 1 ..][0 .. @as(usize, r[1]) - r[0] + 1]) |*s| {
                    b.items.items[s.*] = @intCast(i);
                    s.* += 1;
                }
            }
        }
    }
    fn of(b: *const Bins, tile: usize) []const u32 {
        return b.items.items[b.starts.items[tile]..b.starts.items[tile + 1]];
    }
    fn free(b: *Bins) void {
        b.ranges.free();
        b.starts.free();
        b.items.free();
    }
};

/// Triángulos de un lote.
const Chunk = struct {
    triangles: Buffer(Triangle) = .{},
    bins: Bins = .{},
    painted: Buffer(Painted) = .{},
    painted_bins: Bins = .{},
    /// Si faltó memoria se queda vacío.
    ready: bool = false,
};

const MarkChunk = struct {
    marks: Buffer(ScreenMark) = .{},
    bins: Bins = .{},
    ready: bool = false,
};

const Visible = looks.Visible;

/// Vértices por tarea, contando seguidos los de todos los objetos.
const batch_size = 8192;
const mark_batch = 8192;

const Raster = struct {
    frame: Frame,
    view: View,
    columns: usize,
    rows: usize,
    triangle_count: usize,
    chunk_size: usize,
    vertices: Buffer(Vertex) = .{},
    visible: Buffer(Visible) = .{},
    vertex_count: usize = 0,
    chunks: Buffer(Chunk) = .{},
    mark_chunks: Buffer(MarkChunk) = .{},
    /// Por objeto, la cámara vista desde él; vacío si ninguno lleva dibujo.
    places: Buffer(Place) = .{},
    /// Un bit por píxel, por filas de palabras completas.
    outline: Buffer(u64) = .{},
    /// Solo con alambre: la profundidad de la imagen, y la más lejana de cada celda.
    depth: Buffer(f32) = .{},
    farthest: Buffer(f32) = .{},
    /// Dónde hay alambre sin elegir, y cómo se funde.
    woven: Buffer(u32) = .{},
    weave: Weave = .{},
    spots: Buffer(P) = .{},
    /// Para iluminar después: qué triángulo se ve en cada píxel, y lo mismo con el cristal.
    refs: [2]Buffer(u32) = .{ .{}, .{} },
    glass: Buffer(f32) = .{},
    has_glass: bool = false,
    cover: looks.Cover = undefined,

    fn lit(r: *const Raster) ?*const looks.Lit {
        return if (r.frame.ids == 0) r.frame.lit else null;
    }

    fn wires(r: *const Raster) ?*const Wires {
        return if (r.frame.ids == 0) r.frame.wires else null;
    }

    fn shape(r: *const Raster, i: u32) *const Shape {
        return &r.frame.shapes[i];
    }

    /// Posición en `visible` del objeto al que pertenece el elemento `at`.
    fn holder(r: *const Raster, comptime first: []const u8, at: usize) usize {
        var low: usize = 0;
        var high = r.visible.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (@field(r.visible.items[middle], first) <= at) low = middle + 1 else high = middle;
        }
        return low -| 1;
    }
};

fn create() callconv(.c) ?*Raster {
    const r = page.create(Raster) catch return null;
    r.* = .{ .frame = undefined, .view = undefined, .columns = 0, .rows = 0, .triangle_count = 0, .chunk_size = 1 };
    return r;
}

fn destroy(r: *Raster) callconv(.c) void {
    for (r.chunks.room) |*c| {
        c.triangles.free();
        c.bins.free();
        c.painted.free();
        c.painted_bins.free();
    }
    for (r.mark_chunks.room) |*c| {
        c.marks.free();
        c.bins.free();
    }
    r.vertices.free();
    r.visible.free();
    r.chunks.free();
    r.mark_chunks.free();
    r.places.free();
    r.outline.free();
    r.woven.free();
    r.depth.free();
    r.farthest.free();
    r.spots.free();
    for (&r.refs) |*b| b.free();
    r.glass.free();
    page.destroy(r);
}

/// Los elementos nuevos de una lista de lotes empiezan vacíos; los de antes
/// conservan su memoria aunque ahora sobren.
fn lots(comptime T: type, list: *Buffer(T), count: usize) Error!void {
    const old = list.room.len;
    list.items = list.room;
    try list.reserve(count);
    for (list.room[old..]) |*c| c.* = .{};
    list.items = list.room[0..count];
}

fn begin(r: *Raster, frame: *const Frame, plan: *Plan) callconv(.c) bool {
    prepare(r, frame, plan) catch return false;
    return true;
}

fn prepare(r: *Raster, frame: *const Frame, plan: *Plan) Error!void {
    r.frame = frame.*;
    r.view = View.init(frame);
    r.columns = std.math.divCeil(usize, frame.width, tile_size) catch unreachable;
    r.rows = std.math.divCeil(usize, frame.height, tile_size) catch unreachable;
    r.visible.clear();
    var vertices: usize = 0;
    var triangles: usize = 0;
    var painted = false;
    var outlined = false;
    var glass = false;
    for (frame.shapes[0..frame.shape_count], 0..) |*s, i| {
        painted = painted or s.painted;
        outlined = outlined or s.selected;
        glass = glass or s.glass > 0;
        if (s.position_count == 0 or !r.view.maySee(s)) continue;
        try r.visible.push(.{ .index = @intCast(i), .first_vertex = vertices, .first_triangle = triangles });
        vertices += s.position_count;
        triangles += s.triangle_count;
    }
    try r.vertices.resize(vertices);
    r.vertex_count = vertices;
    r.triangle_count = triangles;
    const count = @max(@min(frame.threads * 4, (triangles + 511) / 512), 1);
    r.chunk_size = @max((triangles + count - 1) / count, 1);
    try lots(Chunk, &r.chunks, count);
    try lots(MarkChunk, &r.mark_chunks, (frame.mark_count + mark_batch - 1) / mark_batch);
    @memset(frame.seen[0..frame.mark_count], 0);
    r.places.clear();
    if (painted and frame.ids == 0 and frame.lit == null) {
        try r.places.reserve(frame.shape_count);
        const base = Place.Rays.init(&r.view);
        for (frame.shapes[0..frame.shape_count]) |*s| try r.places.push(Place.init(s, &base));
    }
    const has_outline = outlined and frame.ids == 0;
    const words = (@as(usize, frame.width) + 63) / 64;
    if (has_outline) try r.outline.resize(words * frame.height);
    var kinds: [wire_steps]usize = @splat(0);
    var spots: usize = 0;
    const size = @as(usize, frame.width) * frame.height;
    if (r.wires() != null or r.lit() != null) try r.depth.resize(size);
    if (r.lit()) |lit| {
        r.has_glass = glass and lit.glow != null;
        try r.refs[0].resize(size);
        if (lit.glow != null) try r.refs[1].resize(size);
        if (r.has_glass) try r.glass.resize(size) else if (lit.glow != null) @memset(r.refs[1].items, 0);
        r.view.shift = .{ fixed(-lit.shift[0] * one), fixed(-lit.shift[1] * one) };
        const rays = Place.Rays.init(&r.view);
        r.cover = .{
            .shapes = frame.shapes,
            .visible = r.visible.items.ptr,
            .visible_count = r.visible.items.len,
            .refs = .{ r.refs[0].items.ptr, r.refs[1].items.ptr },
            .depth = .{ r.depth.items.ptr, r.glass.items.ptr },
            .width = frame.width,
            .height = frame.height,
            .near = frame.near,
            .eye = frame.eye,
            .corner = rays.corner + rays.across * splat(lit.shift[0]) + rays.down * splat(lit.shift[1]),
            .across = rays.across,
            .down = rays.down,
            .pixels = frame.pixels,
            .lit = lit,
        };
    }
    if (r.wires()) |w| {
        try r.farthest.resize(cells(frame.width) * cells(frame.height));
        try r.spots.resize(w.count);
        spots = batches(w.count);
        try r.woven.resize(size);
        r.weave = Weave.init(r, w);
        for (&kinds, 0..) |*k, i| {
            if (i == melt_step) {
                k.* = (frame.height + outline_rows - 1) / outline_rows;
                continue;
            }
            const kind = wire_kinds[i - @intFromBool(i > melt_step)];
            k.* = if (!kind.points) batches(w.edge_count) else if (w.points_on != null and (kind.chosen or r.weave.points)) spots else 0;
        }
    }
    plan.* = .{
        .vertices = (vertices + batch_size - 1) / batch_size,
        .triangles = count,
        .marks = r.mark_chunks.items.len,
        .tiles = r.columns * r.rows,
        .lights = if (r.lit() != null) r.columns * r.rows else 0,
        .spots = spots,
        .wires = kinds,
        .outline = if (has_outline) (frame.height + outline_rows - 1) / outline_rows else 0,
    };
}

fn drawn(r: *const Raster) callconv(.c) usize {
    var count: usize = 0;
    for (r.chunks.items) |c| count += c.triangles.items.len;
    return count;
}

// ------------------------------------------------------------------ proyección

const subpixel_bits = 8;
const one = 1 << subpixel_bits;
const half_pixel = one / 2;

/// Un triángulo solo se recorta por los lados si sobresale más de `guard` veces
/// de la vista. Con `max_size` acota las coordenadas a 2^27, de modo que las
/// funciones de arista caben de sobra en 64 bits.
const guard = 64.0;

const code_left = 1;
const code_right = 2;
const code_bottom = 4;
const code_top = 8;
const code_near = 16;
const code_guard = 32;
const code_outside = code_left | code_right | code_bottom | code_top | code_near;

const Vertex = struct {
    /// X, Y y W, antes de dividir.
    clip: P,
    /// Punto fijo; solo vale si `code` no exige recorte.
    x: i32,
    y: i32,
    /// `near / w`: 1 en el plano cercano, 0 en el infinito.
    z: f32,
    code: u32,
};

/// Al entero más cercano, y al par en los empates. Lo que no cabe da un número
/// cualquiera, sin más consecuencias.
inline fn fixed(v: f32) i32 {
    const shifted = @as(f64, v) + 6755399441055744.0; // 2^52 + 2^51
    return @truncate(@as(i64, @bitCast(shifted)));
}

/// De un número cualquiera a un entero entre `low` y `high`, quitando decimales.
inline fn whole(v: f32, low: i32, high: i32) i32 {
    // Al revés de lo habitual para que NaN acabe en `low`.
    return @intFromFloat(@min(@max(v, @as(f32, @floatFromInt(low))), @as(f32, @floatFromInt(high))));
}

const View = struct {
    camera: Frame,
    eye: V,
    right: V,
    up: V,
    forward: V,
    near: f32,
    light: V,
    /// Lo que se corre la imagen, en punto fijo.
    shift: [2]i32 = .{ 0, 0 },
    /// Tamaño en unidades de punto fijo.
    wide: f32,
    tall: f32,

    fn init(f: *const Frame) View {
        const aspect = @as(f32, @floatFromInt(f.width)) / @as(f32, @floatFromInt(f.height));
        const right: V = f.right;
        const up: V = f.up;
        const forward: V = f.forward;
        return .{
            .camera = f.*,
            .eye = f.eye,
            .right = right * splat(1.0 / (f.tan_half_fov * aspect)),
            .up = up * splat(1.0 / f.tan_half_fov),
            .forward = forward,
            .near = f.near,
            .light = m.normalize(up * splat(0.6) - right * splat(0.45) - forward),
            .wide = @floatFromInt(f.width * one),
            .tall = @floatFromInt(f.height * one),
        };
    }

    inline fn project(s: *const View, p: V) Vertex {
        const d = p - s.eye;
        return s.toScreen(.{ dot(d, s.right), dot(d, s.up), dot(d, s.forward) });
    }

    inline fn toScreen(s: *const View, at: P) Vertex {
        const x, const y, const w = at;
        var code: u32 = 0;
        code |= if (x < -w) code_left else 0;
        code |= if (x > w) code_right else 0;
        code |= if (y < -w) code_bottom else 0;
        code |= if (y > w) code_top else 0;
        // Negado para que un NaN también quede fuera.
        code |= if (!(w >= s.near)) code_near else 0;
        code |= if (@max(@abs(x), @abs(y)) > guard * w) code_guard else 0;
        const inv = 1.0 / w;
        return .{
            .clip = at,
            .x = fixed((0.5 + 0.5 * x * inv) * s.wide) +% s.shift[0],
            .y = fixed((0.5 - 0.5 * y * inv) * s.tall) +% s.shift[1],
            .z = s.near * inv,
            .code = code,
        };
    }

    /// Falso solo si la caja del objeto queda entera fuera de la vista.
    fn maySee(s: *const View, shape: *const Shape) bool {
        const half = (@as(V, shape.high) - @as(V, shape.low)) * splat(0.5);
        const center = m.point(&shape.transform, @as(V, shape.low) + half) - s.eye;
        const x = @as(V, shape.transform[0]) * splat(half[0]);
        const y = @as(V, shape.transform[1]) * splat(half[1]);
        const z = @as(V, shape.transform[2]) * splat(half[2]);
        // De cada plano basta la esquina que más se adentra. El margen cubre el
        // redondeo, y negar la comparación deja pasar lo que no sea un número.
        const planes = [5]V{ s.forward, s.forward + s.right, s.forward - s.right, s.forward + s.up, s.forward - s.up };
        for (planes, 0..) |plane, i| {
            const reach = @abs(dot(x, plane)) + @abs(dot(y, plane)) + @abs(dot(z, plane));
            const middle = dot(center, plane);
            const limit = if (i == 0) s.near else 0;
            if (middle + reach < limit - 1e-4 * (@abs(middle) + reach)) return false;
        }
        return true;
    }

    /// Iluminación de una cara, de 0 a 255. `normal` va sin normalizar y `at` es
    /// un punto suyo, en el mundo.
    inline fn shade(s: *const View, normal: V, at: V) f32 {
        const length2 = dot(normal, normal);
        const scale = if (length2 > 0) 1.0 / @sqrt(length2) else 0;
        const sign = if (dot(normal, s.eye - at) < 0) -scale else scale;
        const diffuse = @min(@max(dot(normal, s.light) * sign, 0), 1);
        // La raíz aproxima la codificación sRGB.
        return @sqrt(0.12 + 0.88 * diffuse) * 255.0;
    }

    const D = @Vector(3, f64);

    /// Un punto del mundo, visto desde la cámara.
    inline fn from(s: *const View, p: V) D {
        const d = p - s.eye;
        return .{ dot(d, s.right), dot(d, s.up), dot(d, s.forward) };
    }

    /// Distancias a los cinco planos: el cercano y los cuatro lados.
    inline fn sides(s: *const View, a: D) [5]f64 {
        return .{ a[2] - s.near, a[2] - a[0], a[2] + a[0], a[2] - a[1], a[2] + a[1] };
    }

    /// Si está dentro de la vista.
    inline fn holds(s: *const View, a: D) bool {
        var good = true;
        for (s.sides(a)) |x| good = good and x >= 0;
        return good;
    }

    /// Dónde cae en la imagen: x, y y profundidad.
    inline fn place(s: *const View, p: D) P {
        const near: f64 = s.near;
        const inv = 1.0 / @max(p[2], near);
        return .{
            @floatCast((0.5 + 0.5 * p[0] * inv) * @as(f64, @floatFromInt(s.camera.width))),
            @floatCast((0.5 - 0.5 * p[1] * inv) * @as(f64, @floatFromInt(s.camera.height))),
            @floatCast(near * inv),
        };
    }

    /// Segmento recortado a la vista, con extremos (x, y, profundidad) en píxeles.
    fn segment(s: *const View, start: P, end: P) ?[2]P {
        const a = s.from(start);
        const b = s.from(end);
        const da = s.sides(a);
        const db = s.sides(b);
        var t0: f64 = 0;
        var t1: f64 = 1;
        for (da, db) |p, q| {
            if (p >= 0 and q >= 0) continue;
            if (!(p >= 0) and !(q >= 0)) return null;
            const t = p / (p - q);
            if (p >= 0) t1 = @min(t1, t) else t0 = @max(t0, t);
        }
        if (t0 > t1) return null;
        var out: [2]P = undefined;
        for (&out, [2]f64{ t0, t1 }) |*o, t| o.* = s.place(a + (b - a) * @as(D, @splat(t)));
        return out;
    }
};

fn projectBatch(r: *Raster, job: usize) callconv(.c) void {
    const from = job * batch_size;
    const to = @min(from + batch_size, r.vertex_count);
    const view = r.view;
    for (r.visible.items[r.holder("first_vertex", from)..]) |v| {
        if (v.first_vertex >= to) break;
        const s = r.shape(v.index);
        const transform = s.transform;
        const first = from -| v.first_vertex;
        const end = @min(to - v.first_vertex, s.position_count);
        const out = r.vertices.items[v.first_vertex + first .. v.first_vertex + end];
        for (out, s.positions[first..end]) |*o, p| o.* = view.project(m.point(&transform, p));
    }
}

// ------------------------------------------------------------------ triángulos

/// Aristas de un triángulo evaluadas en el centro de un píxel. Un valor negativo
/// significa fuera; las tres deben ser no negativas.
const Edges = struct {
    value: [3]i64,
    /// Cambio al avanzar un píxel en X y en Y.
    step_x: [3]i64,
    step_y: [3]i64,

    inline fn at(xs: *const [3]i32, ys: *const [3]i32, x: usize, y: usize) Edges {
        const px = (@as(i64, @intCast(x)) << subpixel_bits) + half_pixel;
        const py = (@as(i64, @intCast(y)) << subpixel_bits) + half_pixel;
        var e: Edges = undefined;
        inline for (0..3) |i| {
            const j = (i + 1) % 3;
            const ax: i64 = xs[i];
            const ay: i64 = ys[i];
            const dx = xs[j] - ax;
            const dy = ys[j] - ay;
            // Un centro justo sobre la arista solo cuenta si es superior o izquierda.
            const owns = dy < 0 or (dy == 0 and dx > 0);
            e.value[i] = dx * (py - ay) - dy * (px - ax) - @intFromBool(!owns);
            e.step_x[i] = -dy << subpixel_bits;
            e.step_y[i] = dx << subpixel_bits;
        }
        return e;
    }

    inline fn inside(e: *const Edges, x: i64, y: i64) bool {
        var signs: i64 = 0;
        inline for (0..3) |i| signs |= e.value[i] + e.step_x[i] * x + e.step_y[i] * y;
        return signs >= 0;
    }

    /// Si contiene algún centro de un bloque de hasta 2x2 píxeles.
    inline fn touches(e: *const Edges, wide: bool, tall: bool) bool {
        return e.inside(0, 0) or (wide and e.inside(1, 0)) or
            (tall and (e.inside(0, 1) or (wide and e.inside(1, 1))));
    }
};

/// Triángulo listo para rasterizar, con área positiva en pantalla.
const Triangle = struct {
    x: [3]i32,
    y: [3]i32,
    /// Píxeles cubiertos por la caja envolvente, extremos incluidos.
    min_x: u16,
    min_y: u16,
    max_x: u16,
    max_y: u16,
    /// Profundidad en el centro del píxel (`min_x`, `min_y`) y sus gradientes.
    z: f32,
    dz_dx: f32,
    dz_dy: f32,
    z_min: f32,
    z_max: f32,
    color: u32,
    /// Es de cristal, y va aparte para que se sepa qué hay detrás.
    behind: bool = false,

    /// `null` si es degenerado, no cubre ningún centro de píxel o es una cara
    /// trasera que se debe descartar.
    inline fn init(a: *const Vertex, b_: *const Vertex, c_: *const Vertex, cull: bool, width: i32, height: i32) ?Triangle {
        const min_x = @max((@min(a.x, b_.x, c_.x) + half_pixel - 1) >> subpixel_bits, 0);
        const min_y = @max((@min(a.y, b_.y, c_.y) + half_pixel - 1) >> subpixel_bits, 0);
        const max_x = @min((@max(a.x, b_.x, c_.x) - half_pixel) >> subpixel_bits, width - 1);
        const max_y = @min((@max(a.y, b_.y, c_.y) - half_pixel) >> subpixel_bits, height - 1);
        if (min_x > max_x or min_y > max_y) return null;

        var area = @as(i64, b_.x - a.x) * (c_.y - a.y) - @as(i64, b_.y - a.y) * (c_.x - a.x);
        // Las caras frontales son antihorarias; con Y hacia abajo, área negativa.
        if (area == 0 or (cull and area > 0)) return null;
        const b, const c = if (area < 0) .{ c_, b_ } else .{ b_, c_ };
        area = @intCast(@abs(area));
        var t: Triangle = undefined;
        t.x = .{ a.x, b.x, c.x };
        t.y = .{ a.y, b.y, c.y };
        // En mallas densas, muchos triángulos caen entre centros de píxel.
        if (max_x - min_x <= 1 and max_y - min_y <= 1) {
            const edges = Edges.at(&t.x, &t.y, @intCast(min_x), @intCast(min_y));
            if (!edges.touches(max_x > min_x, max_y > min_y)) return null;
        }

        // En 64 bits: en triángulos enormes la referencia queda lejos de `a`.
        const scale = 1.0 / @as(f64, @floatFromInt(area));
        const z1: f64 = b.z - a.z;
        const z2: f64 = c.z - a.z;
        const dz_dx = (z1 * wideReal(c.y - a.y) - z2 * wideReal(b.y - a.y)) * scale;
        const dz_dy = (z2 * wideReal(b.x - a.x) - z1 * wideReal(c.x - a.x)) * scale;
        const z = a.z + dz_dx * wideReal(min_x * one + half_pixel - a.x) + dz_dy * wideReal(min_y * one + half_pixel - a.y);
        t.min_x = @intCast(min_x);
        t.min_y = @intCast(min_y);
        t.max_x = @intCast(max_x);
        t.max_y = @intCast(max_y);
        t.z = @floatCast(z);
        t.dz_dx = @floatCast(dz_dx * one);
        t.dz_dy = @floatCast(dz_dy * one);
        t.z_min = @min(a.z, b.z, c.z);
        t.z_max = @max(a.z, b.z, c.z);
        t.color = 0;
        t.behind = false;
        return t;
    }

    inline fn tiles(t: *const Triangle) [4]u8 {
        return .{
            @intCast(t.min_x / tile_size), @intCast(t.max_x / tile_size),
            @intCast(t.min_y / tile_size), @intCast(t.max_y / tile_size),
        };
    }
};

/// Triángulo que además lleva dibujo.
const Painted = struct {
    /// Posición en `Chunk.triangles` y en la lista de objetos.
    triangle: u32,
    shape: u32,
    /// Triángulo de la malla del que procede.
    source: u32,
    /// En el espacio del objeto, sin normalizar.
    normal: P,
    level: f32,
};

fn fillChunk(r: *Raster, job: usize) callconv(.c) void {
    const chunk = &r.chunks.items[job];
    chunk.ready = false;
    chunk.triangles.clear();
    chunk.bins.ranges.clear();
    chunk.painted.clear();
    chunk.painted_bins.ranges.clear();
    fillTriangles(r, chunk, job) catch return;
    chunk.ready = true;
}

fn fillTriangles(r: *Raster, chunk: *Chunk, job: usize) Error!void {
    // El lote cuenta los triángulos de todos los objetos seguidos.
    const from = @min(job * r.chunk_size, r.triangle_count);
    const to = @min(from + r.chunk_size, r.triangle_count);
    try chunk.triangles.reserve((to - from) / 2);
    for (r.visible.items[r.holder("first_triangle", from)..]) |v| {
        const s = r.shape(v.index);
        if (v.first_triangle >= to) break;
        if (v.first_triangle + s.triangle_count <= from) continue;
        const first = from -| v.first_triangle;
        const end = @min(to - v.first_triangle, s.triangle_count);
        try fillShape(r, chunk, s, v, first, end);
    }
    try chunk.bins.sort(r.columns, r.columns * r.rows);
    if (r.places.items.len > 0) try chunk.painted_bins.sort(r.columns, r.columns * r.rows);
}

const highlight = [3]f32{ 1.0, 0.62, 0.2 };

/// Lo que comparten los triángulos de un objeto.
const Coat = struct {
    index: u32,
    transform: m.Affine,
    /// Cofactores: llevan normales al mundo sin invertir nada.
    normals: [3]V,
    mirrored: bool,
    color: V,
    bright: V,
    mark: u32,
    cull: bool,
    ids: bool,
    /// Se ilumina después: basta saber qué triángulo es. El primero del objeto.
    later: bool,
    first: usize,
    paint: bool,
    width: i32,
    height: i32,
};

fn fillShape(r: *Raster, chunk: *Chunk, s: *const Shape, v: Visible, first: usize, end: usize) Error!void {
    const x: V = s.transform[0];
    const y: V = s.transform[1];
    const z: V = s.transform[2];
    const f = &r.frame;
    const color = @sqrt(@min(@max(@as(V, s.color), splat(0)), splat(1)));
    const coat: Coat = .{
        .index = v.index,
        .transform = s.transform,
        .normals = .{ cross(y, z), cross(z, x), cross(x, y) },
        .mirrored = dot(x, cross(y, z)) < 0,
        .color = color,
        .bright = color * splat(0.35) + @as(V, highlight) * splat(0.65),
        // Dos objetos seleccionados vecinos deben distinguirse.
        .mark = if (s.selected) (v.index % 255 + 1) * selected_unit else 0,
        .cull = f.cull != 0,
        .ids = f.ids != 0,
        .later = r.lit() != null,
        .first = v.first_triangle,
        .paint = s.painted,
        .width = @intCast(f.width),
        .height = @intCast(f.height),
    };
    const vertices = r.vertices.items[v.first_vertex..][0..s.position_count];
    for (s.triangles[first..end], first..) |own, number| {
        const a = &vertices[own[0]];
        const b = &vertices[own[1]];
        const c = &vertices[own[2]];
        if (a.code & b.code & c.code & code_outside != 0) continue;
        if ((a.code | b.code | c.code) & (code_near | code_guard) == 0) {
            try push(r, chunk, s, &coat, .{ a, b, c }, number);
            continue;
        }
        var polygon: [8]P = undefined;
        const count = clip(r.view.near, .{ a.clip, b.clip, c.clip }, &polygon);
        if (count < 3) continue;
        var corners: [8]Vertex = undefined;
        for (corners[0..count], polygon[0..count]) |*o, p| o.* = r.view.toScreen(p);
        for (2..count) |i| try push(r, chunk, s, &coat, .{ &corners[0], &corners[i - 1], &corners[i] }, number);
    }
}

inline fn push(r: *Raster, chunk: *Chunk, s: *const Shape, coat: *const Coat, v: [3]*const Vertex, number: usize) Error!void {
    const b, const c = if (coat.mirrored) .{ v[2], v[1] } else .{ v[1], v[2] };
    var t = Triangle.init(v[0], b, c, coat.cull, coat.width, coat.height) orelse return;
    const tiles = t.tiles();
    if (coat.ids) {
        t.color = coat.index + 1;
    } else if (coat.later) {
        t.color = @intCast(coat.first + number + 1);
        t.behind = r.has_glass and s.glass > 0;
    } else {
        const own = s.triangles[number];
        const p: V = s.positions[own[0]];
        const n = cross(@as(V, s.positions[own[1]]) - p, @as(V, s.positions[own[2]]) - p);
        const lit = number < s.highlighted_count and s.highlighted[number] != 0;
        const color = if (lit) coat.bright else coat.color;
        const world = coat.normals[0] * splat(n[0]) + coat.normals[1] * splat(n[1]) + coat.normals[2] * splat(n[2]);
        const level = r.view.shade(world, m.point(&coat.transform, p));
        if (coat.paint and !lit) {
            try chunk.painted.push(.{
                .triangle = @intCast(chunk.triangles.items.len),
                .shape = coat.index,
                .source = @intCast(number),
                .normal = n,
                .level = level,
            });
            try chunk.painted_bins.ranges.push(tiles);
        }
        // `color` ya lleva aplicada la raíz.
        const bytes: [3]u32 = @as(@Vector(3, u32), @intFromFloat(color * splat(level)));
        t.color = bytes[0] << 16 | bytes[1] << 8 | bytes[2] | coat.mark;
    }
    try chunk.triangles.push(t);
    try chunk.bins.ranges.push(tiles);
}

/// Distancia de un punto a uno de los cinco planos de recorte.
inline fn beyond(plane: usize, near: f32, v: P) f32 {
    // Algo menos que `guard`, para que el redondeo no devuelva puntos fuera.
    const limit = guard * 0.99;
    return switch (plane) {
        0 => v[2] - near,
        1 => limit * v[2] - v[0],
        2 => limit * v[2] + v[0],
        3 => limit * v[2] - v[1],
        else => limit * v[2] + v[1],
    };
}

/// Recorte de Sutherland-Hodgman. Cada plano añade como mucho un vértice, así que
/// 8 bastan.
fn clip(near: f32, triangle: [3]P, polygon: *[8]P) usize {
    polygon[0..3].* = triangle;
    var count: usize = 3;
    for (0..5) |plane| {
        const input = polygon.*;
        var out: usize = 0;
        for (0..count) |k| {
            var p = input[k];
            var q = input[(k + 1) % count];
            var dp = beyond(plane, near, p);
            var dq = beyond(plane, near, q);
            if (dp >= 0) {
                polygon[out] = p;
                out += 1;
            }
            if ((dp >= 0) == (dq >= 0)) continue;
            // Siempre de dentro a fuera: así dos triángulos que comparten arista
            // calculan exactamente el mismo punto.
            if (!(dp >= 0)) {
                std.mem.swap(P, &p, &q);
                std.mem.swap(f32, &dp, &dq);
            }
            const t = dp / (dp - dq);
            var at: P = @as(V, p) + (@as(V, q) - @as(V, p)) * splat(t);
            at[2] = if (plane == 0) near else @max(at[2], near);
            polygon[out] = at;
            out += 1;
        }
        count = out;
        if (count < 3) return 0;
    }
    return count;
}

// ------------------------------------------------------------------ marcas

/// Acerca un poco las marcas para que no las tape la superficie que recorren.
const bias = 0.004;

const ScreenMark = struct { from: P, to: P, color: u32, width: i32, index: u32 };

fn fillMarks(r: *Raster, job: usize) callconv(.c) void {
    const chunk = &r.mark_chunks.items[job];
    chunk.ready = false;
    chunk.marks.clear();
    chunk.bins.ranges.clear();
    placeMarks(r, chunk, job) catch return;
    chunk.ready = true;
}

fn placeMarks(r: *Raster, chunk: *MarkChunk, job: usize) Error!void {
    const first = job * mark_batch;
    const end = @min(first + mark_batch, r.frame.mark_count);
    const closer = closeness(r);
    for (r.frame.marks[first..end], first..) |mark, index| {
        var from, var to = r.view.segment(mark.from, mark.to) orelse continue;
        from[2] *= closer;
        to[2] *= closer;
        const margin: f32 = @floatFromInt(mark.width);
        const spot = struct {
            fn spot(v: f32, count: usize) u8 {
                return @intCast(@min(@divTrunc(whole(v, 0, max_size), tile_size), @as(i32, @intCast(count - 1))));
            }
        }.spot;
        try chunk.bins.ranges.push(.{
            spot(@min(from[0], to[0]) - margin, r.columns),
            spot(@max(from[0], to[0]) + margin, r.columns),
            spot(@min(from[1], to[1]) - margin, r.rows),
            spot(@max(from[1], to[1]) + margin, r.rows),
        });
        try chunk.marks.push(.{ .from = from, .to = to, .color = mark.color, .width = mark.width, .index = @intCast(index) });
    }
    try chunk.bins.sort(r.columns, r.columns * r.rows);
}

/// Donde se dibujan las marcas: una baldosa o la imagen entera.
const Canvas = struct {
    color: [*]u32,
    depth: [*]const f32,
    stride: usize,
    origin: [2]i32,
    size: [2]i32,
};

/// Avanza píxel a píxel por el eje más largo y evalúa en el centro de cada uno,
/// así que el redondeo no puede dejar huecos. Devuelve si algo queda a la vista.
inline fn drawMark(canvas: *const Canvas, mark: *const ScreenMark) bool {
    const far = 1 << 20;
    const delta = [2]f32{ mark.to[0] - mark.from[0], mark.to[1] - mark.from[1] };
    const long: usize = @intFromBool(@abs(delta[1]) > @abs(delta[0]));
    const origin = canvas.origin;
    const size = canvas.size;
    const width = mark.width;
    const a = whole(@min(mark.from[long], mark.to[long]), -far, far);
    const b = whole(@max(mark.from[long], mark.to[long]), -far, far);
    // Solo los píxeles cuyo grosor puede tocar la baldosa.
    var pixel = @max(a, origin[long] - width);
    const last = @min(b, origin[long] + size[long] + width);
    var seen = false;
    while (pixel <= last) : (pixel += 1) {
        const s = (@as(f32, @floatFromInt(pixel)) + 0.5 - mark.from[long]) / delta[long];
        const t = if (std.math.isFinite(s)) @min(@max(s, 0), 1) else 0;
        var at: [2]i32 = undefined;
        for (&at, 0..) |*o, i| o.* = whole(mark.from[i] + delta[i] * t, -far, far);
        at[long] = pixel;
        const z = mark.from[2] + (mark.to[2] - mark.from[2]) * t;
        const x = at[0] - @divTrunc(width, 2) - origin[0];
        const y = at[1] - @divTrunc(width, 2) - origin[1];
        var row = @max(y, 0);
        while (row < @min(y + width, size[1])) : (row += 1) {
            var column = @max(x, 0);
            while (column < @min(x + width, size[0])) : (column += 1) {
                const spot = @as(usize, @intCast(row)) * canvas.stride + @as(usize, @intCast(column));
                if (!(z >= canvas.depth[spot])) continue;
                seen = true;
                // En el alambre varios hilos pueden poner aquí lo mismo a la vez.
                const old = @atomicLoad(u32, &canvas.color[spot], .monotonic);
                const new = old & 0xFF00_0000 | mark.color;
                if (new != old) @atomicStore(u32, &canvas.color[spot], new, .monotonic);
            }
        }
    }
    return seen;
}

// ------------------------------------------------------------------ alambre

/// Las aristas de una malla densa son millones, pero solo de dos colores. Se dibujan por
/// clases, y dentro de una el orden da igual: no hace falta repartirlas en baldosas ni
/// guardarlas, y varios hilos pueden pintar a la vez con el mismo resultado siempre.
const Kind = struct { points: bool, chosen: bool, color: u32, width: i32 };

/// Cómo se dibuja una malla según lo apretadas que caigan sus aristas en la imagen: con
/// pocos píxeles entre una y otra, el alambre opaco la dejaría negra y no se vería la forma.
const Weave = struct {
    /// De 256, lo que tapa el alambre sin elegir.
    cover: u32 = 256,
    /// Lo que se le quita de grosor a cada marca.
    thin: i32 = 0,
    points: bool = true,

    /// Con el largo medio en píxeles de unas cuantas aristas.
    fn init(r: *const Raster, w: *const Wires) Weave {
        const samples = 512;
        const step = @max(w.edge_count / samples, 1);
        var sum: f32 = 0;
        var count: f32 = 0;
        var i: usize = 0;
        while (i < w.edge_count) : (i += step) {
            const a = r.view.from(m.point(&w.to_world, w.positions[w.edges[i][0]]));
            const b = r.view.from(m.point(&w.to_world, w.positions[w.edges[i][1]]));
            if (!r.view.holds(a) or !r.view.holds(b)) continue;
            const from = r.view.place(a);
            const to = r.view.place(b);
            sum += @min(std.math.hypot(from[0] - to[0], from[1] - to[1]), 100);
            count += 1;
        }
        if (count == 0) return .{};
        const long = sum / count;
        return .{
            .cover = @intFromFloat(256 * @min(@max(long / 24, 0.2), 1)),
            .thin = if (long < 9) 4 else if (long < 18) 2 else 0,
            .points = long >= 7,
        };
    }
};

/// Lo elegido va encima, y los vértices, encima de las aristas. Las aristas sin elegir se
/// apuntan aparte y se funden todas a la vez: donde se cruzan no oscurecen dos veces, y da
/// igual qué hilo llegue antes.
const wire_kinds = [_]Kind{
    .{ .points = false, .chosen = false, .color = 1, .width = 1 },
    .{ .points = false, .chosen = true, .color = 0xFFA028, .width = 2 },
    .{ .points = true, .chosen = false, .color = 0x14161A, .width = 5 },
    .{ .points = true, .chosen = true, .color = 0xFFA028, .width = 7 },
};

const wire_color = 0x14161A;
/// Entre las aristas sin elegir y lo demás va el fundido, por grupos de filas.
const wire_steps = wire_kinds.len + 1;
const melt_step = 1;

fn batches(count: usize) usize {
    return (count + mark_batch - 1) / mark_batch;
}

/// Lado en píxeles de las celdas de `farthest`. Divide al de una baldosa.
const patch = 8;

fn cells(pixels: usize) usize {
    return (pixels + patch - 1) / patch;
}

/// Guarda la profundidad de una baldosa y la más lejana de cada celda.
/// Con `ids` 2, detrás de la imagen va cada cuadro de `looks.block` píxeles: si en él solo hay
/// un plano, su altura y lo que cambia por píxel; si hay más, algo que no es un número.
fn keepPeaks(tile: *const Tile, far: [*]f32, width: usize, height: usize) void {
    const step = looks.block;
    const across = (width + step - 1) / step;
    var y: usize = 0;
    while (y < tile.h) : (y += step) {
        var x: usize = 0;
        while (x < tile.w) : (x += step) {
            const Line = @Vector(step, f32);
            const first = tile.depth[y][x];
            const dx = (tile.depth[y][x + step - 1] - first) / (step - 1);
            const dy = (tile.depth[y + step - 1][x] - first) / (step - 1);
            // Un plano, visto en perspectiva, cambia siempre lo mismo de un píxel a otro.
            const slope = @as(Line, @splat(dx)) * @as(Line, std.simd.iota(f32, step));
            var most: Line = @splat(0);
            for (tile.depth[y..][0..step], 0..) |*row, k| {
                most = @max(most, @abs(@as(Line, row[x..][0..step].*) - slope - @as(Line, @splat(first + dy * real(k)))));
            }
            const flat = @reduce(.Max, most) <= first * 2e-4;
            const out = far[width * height + ((tile.oy + y) / step * across + (tile.ox + x) / step) * 3 ..][0..3];
            out.* = .{ if (flat) first else std.math.nan(f32), dx, dy };
        }
    }
}

fn keepDepth(r: *Raster, tile: *const Tile) void {
    const width: usize = r.frame.width;
    for (tile.depth[0..tile.h], tile.oy..) |*row, y| {
        @memcpy(r.depth.items[y * width + tile.ox ..][0..tile.w], row[0..tile.w]);
        @memset(r.woven.items[y * width + tile.ox ..][0..tile.w], 0);
    }
    var y: usize = 0;
    while (y < tile.h) : (y += patch) {
        const out = r.farthest.items[(tile.oy + y) / patch * cells(width) + tile.ox / patch ..];
        var x: usize = 0;
        while (x < tile.w) : (x += patch) {
            var far = std.math.inf(f32);
            for (tile.depth[y..@min(y + patch, tile.h)]) |*row| {
                for (row[x..@min(x + patch, tile.w)]) |z| far = @min(far, z);
            }
            out[x / patch] = far;
        }
    }
}

/// Lo que se acercan las marcas.
fn closeness(r: *const Raster) f32 {
    return 1 + bias * m.narrowing(r.frame.tan_half_fov);
}

/// Dónde cae cada vértice, con profundidad negativa si está fuera de la vista.
fn placeSpots(r: *Raster, job: usize) callconv(.c) void {
    const w = r.frame.wires.?;
    const from = job * mark_batch;
    const to = @min(from + mark_batch, w.count);
    const transform = w.to_world;
    const view = r.view;
    const closer = closeness(r);
    for (r.spots.items[from..to], w.positions[from..to]) |*o, p| {
        const at = view.from(m.point(&transform, p));
        o.* = if (view.holds(at)) view.place(at) else .{ 0, 0, -1 };
        o[2] *= closer;
    }
}

/// Si algo tapa seguro todo lo que hay entre dos sitios de la imagen.
inline fn buried(r: *const Raster, from: P, to: P, width: i32) bool {
    const Q = @Vector(4, f32);
    const margin: f32 = @floatFromInt(width);
    const right: f32 = @floatFromInt(r.frame.width - 1);
    const bottom: f32 = @floatFromInt(r.frame.height - 1);
    // Izquierda, arriba, derecha y abajo, con las dos últimas en negativo.
    const a: Q = .{ from[0], from[1], -from[0], -from[1] };
    const b: Q = .{ to[0], to[1], -to[0], -to[1] };
    const box = @min(@max(@min(a, b) - @as(Q, @splat(margin)), Q{ 0, 0, -right, -bottom }), Q{ right, bottom, 0, 0 });
    const pixels: @Vector(4, u32) = @intFromFloat(@abs(box));
    const x0, const y0, const x1, const y1 = pixels / @as(@Vector(4, u32), @splat(patch));
    // Una línea larga tiene de todo a los lados: no merece la pena mirarlo.
    if (x1 - x0 > 3 or y1 - y0 > 3) return false;
    const top = @max(from[2], to[2]) * (1 + 1e-5);
    const columns = cells(r.frame.width);
    for (y0..y1 + 1) |y| {
        for (r.farthest.items[y * columns ..][x0 .. x1 + 1]) |far| if (!(top < far)) return false;
    }
    return true;
}

fn drawWires(r: *Raster, which: usize, job: usize) callconv(.c) void {
    switch (which) {
        melt_step => melt(r, job),
        inline 0, 2...wire_steps - 1 => |i| drawKind(r, wire_kinds[i - @intFromBool(i > melt_step)], job),
        else => unreachable,
    }
}

fn melt(r: *Raster, job: usize) void {
    const width: usize = r.frame.width;
    const from = job * outline_rows * width;
    const to = @min(from + outline_rows * width, width * r.frame.height);
    const cover = r.weave.cover;
    const pair: u32 = 0xFF00FF;
    for (r.frame.pixels[from..to], r.woven.items[from..to]) |*p, on| {
        const amount = on * cover;
        const rest = 256 - amount;
        const ends = ((p.* & pair) * rest + (wire_color & pair) * amount) >> 8 & pair;
        const middle = ((p.* >> 8 & 0xFF) * rest + (wire_color >> 8 & 0xFF) * amount) & 0xFF00;
        p.* = p.* & 0xFF00_0000 | ends | middle;
    }
}

fn drawKind(r: *Raster, comptime kind: Kind, job: usize) void {
    const w = r.frame.wires.?;
    const canvas: Canvas = .{
        .color = if (!kind.chosen and !kind.points) r.woven.items.ptr else r.frame.pixels,
        .depth = r.depth.items.ptr,
        .stride = r.frame.width,
        .origin = .{ 0, 0 },
        .size = .{ @intCast(r.frame.width), @intCast(r.frame.height) },
    };
    const on = if (kind.points) w.points_on.? else w.edges_on;
    const from = job * mark_batch;
    const to = @min(from + mark_batch, if (kind.points) w.count else w.edge_count);
    const spots = r.spots.items;
    const width = @max(kind.width - if (kind.points) r.weave.thin else @divTrunc(r.weave.thin, 4), 1);
    for (on[from..to], from..) |chosen, i| {
        if (chosen != kind.chosen) continue;
        const ends: [2]u32 = if (kind.points) @splat(@intCast(i)) else w.edges[i];
        var a = spots[ends[0]];
        var b = spots[ends[1]];
        if (a[2] < 0 or b[2] < 0) {
            if (kind.points) continue;
            a, b = r.view.segment(m.point(&w.to_world, w.positions[ends[0]]), m.point(&w.to_world, w.positions[ends[1]])) orelse continue;
            a[2] *= closeness(r);
            b[2] *= closeness(r);
        }
        if (buried(r, a, b, width)) continue;
        _ = drawMark(&canvas, &.{ .from = a, .to = b, .color = kind.color, .width = width, .index = 0 });
    }
}

// ------------------------------------------------------------------ baldosas

const Tile = struct {
    ox: usize,
    oy: usize,
    w: usize,
    h: usize,
    color: [tile_size][tile_size]u32,
    /// `near / w`: mayor es más cerca.
    depth: [tile_size][tile_size]f32,
};

fn openTile(r: *const Raster, index: usize) Tile {
    var tile: Tile = undefined;
    tile.ox = index % r.columns * tile_size;
    tile.oy = index / r.columns * tile_size;
    tile.w = @min(tile_size, r.frame.width - tile.ox);
    tile.h = @min(tile_size, r.frame.height - tile.oy);
    return tile;
}

/// Copia una lista de la baldosa a la imagen, o al revés.
inline fn keep(comptime T: type, r: *const Raster, tile: *const Tile, own: *const [tile_size][tile_size]T, out: [*]T) void {
    for (own[0..tile.h], tile.oy..) |*row, y| @memcpy(out[y * r.frame.width + tile.ox ..][0..tile.w], row[0..tile.w]);
}

fn drawTile(r: *Raster, index: usize) callconv(.c) void {
    const f = &r.frame;
    if (f.ids == 2) if (f.stale) |stale| if (stale[index] == 0) return;
    var tile = openTile(r, index);
    const later = r.lit() != null;
    for (&tile.color, 0..) |*row, y| @memset(row, if (f.ids != 0 or later) 0 else lights.backdrop(tile.oy + y, f.height));
    @memset(std.mem.asBytes(&tile.depth), 0);
    if (later) {
        fillTile(r, &tile, index, false);
        keep(u32, r, &tile, &tile.color, r.refs[0].items.ptr);
        keep(f32, r, &tile, &tile.depth, r.depth.items.ptr);
        if (f.far) |far| keep(f32, r, &tile, &tile.depth, far);
        if (!r.has_glass) return;
        // El cristal, solo donde nada lo tapa.
        @memset(std.mem.asBytes(&tile.color), 0);
        fillTile(r, &tile, index, true);
        keep(u32, r, &tile, &tile.color, r.refs[1].items.ptr);
        keep(f32, r, &tile, &tile.depth, r.glass.items.ptr);
        return;
    }
    fillTile(r, &tile, index, false);
    if (r.places.items.len > 0) for (r.chunks.items) |*chunk| {
        if (!chunk.ready) continue;
        for (chunk.painted_bins.of(index)) |i| {
            const painted = &chunk.painted.items[i];
            paintTriangle(r, &tile, &chunk.triangles.items[painted.triangle], painted);
        }
    };
    finishTile(r, &tile, index);
}

fn fillTile(r: *const Raster, tile: *Tile, index: usize, behind: bool) void {
    for (r.chunks.items) |*chunk| {
        if (!chunk.ready) continue;
        for (chunk.bins.of(index)) |i| {
            const t = &chunk.triangles.items[i];
            if (t.behind == behind) fillTriangle(tile, t);
        }
    }
}

/// Ilumina una baldosa cuando ya se sabe lo que hay en las demás, y le pone lo de encima.
fn lightTile(r: *Raster, index: usize) callconv(.c) void {
    const f = &r.frame;
    var tile = openTile(r, index);
    const x: u32 = @intCast(tile.ox);
    const y: u32 = @intCast(tile.oy);
    f.lit.?.draw(&r.cover, x, y, x + @as(u32, @intCast(tile.w)), y + @as(u32, @intCast(tile.h)));
    for (tile.color[0..tile.h], tile.depth[0..tile.h], tile.oy..) |*color, *depth, row| {
        const at = row * f.width + tile.ox;
        @memcpy(color[0..tile.w], f.pixels[at..][0..tile.w]);
        @memset(depth, 0);
        @memcpy(depth[0..tile.w], (if (r.has_glass) r.glass.items else r.depth.items)[at..][0..tile.w]);
    }
    finishTile(r, &tile, index);
}

/// Pone la cuadrícula y las marcas, y lleva la baldosa a la imagen.
fn finishTile(r: *Raster, tile: *Tile, index: usize) void {
    const f = &r.frame;
    if (f.grid != 0 and f.ids == 0) drawGrid(tile, &r.view);
    if (r.wires() != null) keepDepth(r, tile);
    if (f.lit == null or f.ids != 0) if (f.far) |far| keep(f32, r, tile, &tile.depth, far);
    if (f.ids == 2) return keepPeaks(tile, f.far.?, f.width, f.height);
    const canvas: Canvas = .{
        .color = @ptrCast(&tile.color),
        .depth = @ptrCast(&tile.depth),
        .stride = tile_size,
        .origin = .{ @intCast(tile.ox), @intCast(tile.oy) },
        .size = .{ @intCast(tile.w), @intCast(tile.h) },
    };
    for (r.mark_chunks.items) |*chunk| {
        if (!chunk.ready) continue;
        for (chunk.bins.of(index)) |i| {
            const mark = &chunk.marks.items[i];
            // Varias baldosas pueden ver la misma marca a la vez.
            if (drawMark(&canvas, mark)) @atomicStore(u8, &f.seen[mark.index], 1, .monotonic);
        }
    }
    keep(u32, r, tile, &tile.color, f.pixels);
}

/// Tramo exacto de `0..=last` en el que las tres aristas son no negativas.
inline fn span(edge: *const [3]i64, step: *const [3]i64, last: i64) ?[2]usize {
    var lo: i64 = 0;
    var hi = last;
    inline for (0..3) |i| {
        const e = edge[i];
        const s = step[i];
        const starts = e >= 0;
        const ends = e + s * last >= 0;
        if (!starts and !ends) return null;
        if (!starts) lo = @max(lo, @divTrunc(-e + s - 1, s));
        if (!ends) hi = @min(hi, @divTrunc(e, -s));
    }
    return if (lo <= hi) .{ @intCast(lo), @intCast(hi) } else null;
}

/// Parte de un triángulo dentro de una baldosa, en píxeles de la imagen.
const Box = struct {
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,

    inline fn init(tile: *const Tile, t: *const Triangle) ?Box {
        const b: Box = .{
            .x0 = @max(t.min_x, tile.ox),
            .x1 = @min(t.max_x, tile.ox + tile.w - 1),
            .y0 = @max(t.min_y, tile.oy),
            .y1 = @min(t.max_y, tile.oy + tile.h - 1),
        };
        return if (b.x0 > b.x1 or b.y0 > b.y1) null else b;
    }
};

inline fn wideReal(i: i32) f64 {
    return @floatFromInt(i);
}

inline fn real(i: usize) f32 {
    return @floatFromInt(@as(i32, @intCast(i)));
}

fn fillTriangle(tile: *Tile, t: *const Triangle) void {
    const box = Box.init(tile, t) orelse return;
    var e = Edges.at(&t.x, &t.y, box.x0, box.y0);
    const z_left = t.z + t.dz_dx * real(box.x0 - t.min_x);
    const left = box.x0 - tile.ox;
    const last = box.x1 - box.x0;
    if (last < lanes) {
        const reach = 1 << 14;
        const extent = @max(
            @max(t.x[0], t.x[1], t.x[2]) - @min(t.x[0], t.x[1], t.x[2]),
            @max(t.y[0], t.y[1], t.y[2]) - @min(t.y[0], t.y[1], t.y[2]),
        );
        if (extent <= reach) return fillSmall(tile, t, box, &e, z_left);
    }
    for (box.y0..box.y1 + 1) |y| {
        defer inline for (0..3) |k| {
            e.value[k] += e.step_y[k];
        };
        const lo, const hi = span(&e.value, &e.step_x, @intCast(last)) orelse continue;
        const z = z_left + t.dz_dy * real(y - t.min_y);
        const depth = &tile.depth[y - tile.oy];
        const color = &tile.color[y - tile.oy];
        const from = left + lo;
        const to = left + hi;
        // Bloques alineados: nunca se salen de la fila.
        var at = from / lanes * lanes;
        while (at <= to) : (at += lanes) {
            const column = ramp + all(real(at));
            const steps = column - all(real(left));
            const inside = both(column >= all(real(from)), column <= all(real(to)));
            writeLanes(depth[at..][0..lanes], color[at..][0..lanes], t, z, steps, inside);
        }
    }
}

const Lane = @Vector(lanes, bool);

inline fn both(a: Lane, b: Lane) Lane {
    return @select(bool, a, b, @as(Lane, @splat(false)));
}

inline fn writeLanes(depth: *[lanes]f32, color: *[lanes]u32, t: *const Triangle, z: f32, steps: F, inside: Lane) void {
    const own = @min(@max(all(z) + all(t.dz_dx) * steps, all(t.z_min)), all(t.z_max));
    const old: F = depth.*;
    const visible = both(inside, own > old);
    depth.* = @select(f32, visible, own, old);
    color.* = @select(u32, visible, @as(U, @splat(t.color)), @as(U, color.*));
}

/// Hasta 8 píxeles de ancho y con aristas que caben en 32 bits: se prueban todos
/// los de una fila a la vez. Es el caso de casi todos los de una malla densa.
fn fillSmall(tile: *Tile, t: *const Triangle, box: Box, e: *const Edges, z_left: f32) void {
    const left = box.x0 - tile.ox;
    const start = @min(left, tile_size - lanes);
    const offset: i32 = @as(i32, @intCast(start)) - @as(i32, @intCast(left));
    const columns = ramp_i + @as(I, @splat(offset));
    const steps: F = @floatFromInt(columns);
    var value: [3]I = undefined;
    var step: [3]I = undefined;
    inline for (0..3) |k| {
        value[k] = @as(I, @splat(@intCast(e.value[k]))) + @as(I, @splat(@intCast(e.step_x[k]))) * columns;
        step[k] = @splat(@intCast(e.step_y[k]));
    }
    // Fuera de la caja las aristas ya son negativas, salvo si la corta la baldosa.
    const last: i32 = @intCast(box.x1 - box.x0);
    const inside = both(columns >= @as(I, @splat(0)), columns <= @as(I, @splat(last)));
    for (box.y0..box.y1 + 1) |y| {
        const covered = both(inside, (value[0] | value[1] | value[2]) >= @as(I, @splat(0)));
        if (@reduce(.Or, covered)) {
            const z = z_left + t.dz_dy * real(y - t.min_y);
            const row = y - tile.oy;
            writeLanes(tile.depth[row][start..][0..lanes], tile.color[row][start..][0..lanes], t, z, steps, covered);
        }
        inline for (0..3) |k| value[k] +%= step[k];
    }
}

// ------------------------------------------------------------------ cuadrícula

/// Mezcla la cuadrícula del suelo donde queda delante de lo ya dibujado. Se
/// calcula por píxel, así que es infinita y no genera geometría.
fn drawGrid(tile: *Tile, view: *const View) void {
    const c = &view.camera;
    const height: f32 = @floatFromInt(c.height);
    const width: f32 = @floatFromInt(c.width);
    const step_x = @as(V, c.right) * splat(2.0 * c.tan_half_fov / height);
    const step_y = @as(V, c.up) * splat(-2.0 * c.tan_half_fov / height);
    const lens = m.narrowing(c.tan_half_fov);
    // La del suelo o, sin perspectiva y de frente a un eje, la que queda de cara: las
    // coordenadas de sus líneas y la que no cambia.
    const flat = m.isFlat(c.tan_half_fov);
    const n: usize = if (flat and @abs(c.forward[2]) > 0.99999) 2 else if (flat and @abs(c.forward[0]) > 0.99999) 0 else 1;
    const u: usize = if (n == 0) 2 else 0;
    const v: usize = if (n == 1) 2 else 1;
    const colors = [3]P{ .{ 235, 70, 85 }, .{ 125, 195, 75 }, .{ 70, 130, 245 } };
    for (0..tile.h) |y| {
        const row = @as(V, c.forward) + step_y * splat(real(tile.oy + y) + 0.5 - height * 0.5);
        var x: usize = 0;
        while (x < tile.w) : (x += lanes) {
            const at = ramp + all(real(tile.ox + x)) + all(0.5) - all(width * 0.5);
            // `d` avanza 1 en profundidad, por lo que `t` es la profundidad.
            const dx = all(row[u]) + all(step_x[u]) * at;
            const dy = all(row[n]) + all(step_x[n]) * at;
            const dz = all(row[v]) + all(step_x[v]) * at;
            const t = all(-c.eye[n]) / dy;
            const depth: F = tile.depth[y][x..][0..lanes].*;
            // El margen evita que parpadee sobre un suelo a la misma altura.
            const reached = both(t > all(c.near), t < all(1e6 / lens));
            // La que queda de cara va detrás de todo.
            const shown = both(reached, if (n == 1) all(c.near) / t > depth * all(1 + 0.001 * lens) else depth == all(0));
            if (!@reduce(.Or, shown)) continue;
            const px = all(c.eye[u]) + dx * t;
            const pz = all(c.eye[v]) + dz * t;
            // Cuánto cambia cada coordenada al moverse un píxel.
            const kx = dx / dy;
            const kz = dz / dy;
            const fx = t * (@abs(all(step_x[u]) - kx * all(step_x[n])) + @abs(all(step_y[u]) - kx * all(step_y[n])));
            const fz = t * (@abs(all(step_x[v]) - kz * all(step_x[n])) + @abs(all(step_y[v]) - kz * all(step_y[n])));
            const fine = @max(line(px, fx, 1), line(pz, fz, 1)) * all(0.16);
            const coarse = @max(line(px, fx, 10), line(pz, fz, 10)) * all(0.3);
            var alpha = @max(fine, coarse);
            var color = [3]F{ all(190), all(195), all(205) };
            for ([2]F{ pz, px }, [2]F{ fz, fx }, [2]P{ colors[u], colors[v] }) |p, f, axis| {
                const a = @max(all(1) - @abs(p) / f, all(0)) * all(0.8);
                const over = a > alpha;
                alpha = @select(f32, over, a, alpha);
                for (&color, axis) |*channel, own| channel.* = @select(f32, over, all(own), channel.*);
            }
            const visible = both(shown, alpha > all(0));
            if (!@reduce(.Or, visible)) continue;
            // Donde no se ve puede no ser un número.
            alpha = @select(f32, visible, alpha, all(0));
            const old: U = tile.color[y][x..][0..lanes].*;
            var mixed = old & @as(U, @splat(0xFF00_0000));
            inline for (.{ 16, 8, 0 }, color) |shift, own| {
                const o: F = @floatFromInt(old >> @splat(shift) & @as(U, @splat(255)));
                mixed |= @as(U, @intFromFloat(o + (own - o) * alpha)) << @splat(shift);
            }
            tile.color[y][x..][0..lanes].* = @select(u32, visible, mixed, old);
        }
    }
}

/// Intensidad de las líneas separadas `cell` en un punto, según lo que ocupa allí
/// un píxel.
inline fn line(p: F, f: F, cell: f32) F {
    const place = p / all(cell);
    const distance = @abs(place - @floor(place + all(0.5))) * all(cell);
    return @max(all(1) - distance / f, all(0)) * @max(all(1) - all(2.5) * f / all(cell), all(0));
}

// ------------------------------------------------------------------ dibujos

/// La cámara en el espacio de un objeto con dibujo. El rayo del píxel (x, y) es
/// `corner + across * x + down * y` y avanza 1 en profundidad.
const Place = struct {
    usable: bool,
    eye: V,
    corner: V,
    across: V,
    down: V,

    const Rays = struct {
        eye: V,
        corner: V,
        across: V,
        down: V,

        fn init(view: *const View) Rays {
            const c = &view.camera;
            const pixel = 2.0 * c.tan_half_fov / @as(f32, @floatFromInt(c.height));
            const across = @as(V, c.right) * splat(pixel);
            const down = @as(V, c.up) * splat(-pixel);
            const w: f32 = @floatFromInt(c.width);
            const h: f32 = @floatFromInt(c.height);
            return .{
                .eye = c.eye,
                .corner = @as(V, c.forward) + across * splat(0.5 - w * 0.5) + down * splat(0.5 - h * 0.5),
                .across = across,
                .down = down,
            };
        }
    };

    fn init(s: *const Shape, rays: *const Rays) Place {
        var inverse: m.Affine = undefined;
        if (!s.painted or !m.inverse(&s.transform, &inverse)) {
            return .{ .usable = false, .eye = m.zero, .corner = m.zero, .across = m.zero, .down = m.zero };
        }
        return .{
            .usable = true,
            .eye = m.point(&inverse, rays.eye),
            .corner = m.vector(&inverse, rays.corner),
            .across = m.vector(&inverse, rays.across),
            .down = m.vector(&inverse, rays.down),
        };
    }
};

/// Pinta un triángulo ya rellenado, solo donde quedó visible: lo que no lleva
/// dibujo no paga nada. El color lo calcula el mismo núcleo que usa el render.
fn paintTriangle(r: *const Raster, tile: *Tile, t: *const Triangle, painted: *const Painted) void {
    const place = &r.places.items[painted.shape];
    if (!place.usable) return;
    const s = r.shape(painted.shape);
    const box = Box.init(tile, t) orelse return;
    var e = Edges.at(&t.x, &t.y, box.x0, box.y0);
    // Las mismas cuentas que al rellenar: la profundidad debe salir idéntica.
    const z_left = t.z + t.dz_dx * real(box.x0 - t.min_x);
    const normal: V = painted.normal;
    var uv = std.mem.zeroes([2][4]f32); // sin área apenas se ve
    const mapped = s.look.mapped != 0;
    if (mapped) if (s.uvs) |uvs| {
        var corners: [3]P = undefined;
        for (&corners, s.triangles[painted.source]) |*c, v| c.* = s.positions[v];
        _ = surface.uvPlane(&corners, &uvs[painted.source], &uv);
    };
    for (box.y0..box.y1 + 1) |y| {
        defer inline for (0..3) |k| {
            e.value[k] += e.step_y[k];
        };
        const lo, const hi = span(&e.value, &e.step_x, @intCast(box.x1 - box.x0)) orelse continue;
        const z_row = z_left + t.dz_dy * real(y - t.min_y);
        const first = box.x0 - tile.ox + lo;
        const colors = tile.color[y - tile.oy][first..][0 .. hi - lo + 1];
        const depths = tile.depth[y - tile.oy][first..][0 .. hi - lo + 1];
        var distances: [tile_size]f32 = undefined;
        var seen: [tile_size]bool = undefined;
        var from: usize = tile_size;
        var to: usize = 0;
        for (colors, depths, 0..) |color, depth, i| {
            const z = @min(@max(z_row + t.dz_dx * real(lo + i), t.z_min), t.z_max);
            distances[i] = r.frame.near / z;
            // El color descarta otra superficie que coincida en el mismo sitio.
            seen[i] = z == depth and color == t.color;
            if (seen[i]) {
                from = @min(from, i);
                to = i + 1;
            }
        }
        if (from >= to) continue;
        const start = place.corner + place.down * splat(real(y));
        const ray = struct {
            inline fn ray(base: V, across: V, x: usize) V {
                return base + across * splat(real(x));
            }
        }.ray;
        const middle = (from + to) / 2;
        // Cuánto se mueve el punto sobre la cara al pasar al píxel vecino.
        const d = ray(start, place.across, box.x0 + lo + middle);
        const facing = dot(d, normal);
        var footprint: f32 = 0;
        for ([2]V{ place.across, place.down }) |step| {
            const moved = step - d * splat(dot(step, normal) / facing);
            footprint += if (mapped) blk: {
                const u = dot(moved, .{ uv[0][0], uv[0][1], uv[0][2] });
                const v = dot(moved, .{ uv[1][0], uv[1][1], uv[1][2] });
                break :blk @sqrt(u * u + v * v);
            } else m.length(moved);
        }
        const nodes = s.look.count != 0;
        footprint *= distances[middle] * 0.5 * (if (nodes) 1 else @abs(s.look.scale));
        var level: usize = 0;
        var fade: f32 = 0;
        if (s.look.pattern == looks.pattern_image) {
            const size = @as(f32, @floatFromInt(@max(s.look.width, s.look.height))) * (if (nodes) @abs(s.look.scale) else 1);
            // Se redondea; de infinito o NaN sale un nivel válido.
            level = @intCast(whole(@log2(footprint * size) + 0.5, 0, 64));
        }
        if (nodes or s.look.pattern != 0 and s.look.pattern != looks.pattern_image) {
            fade = ((if (nodes) footprint * s.look.fine else footprint) - 0.4) / 0.8;
            fade = if (std.math.isNan(fade)) 1 else @min(@max(fade, 0), 1);
        }
        const own: Span = .{
            .look = s.at(level),
            .eye = place.eye,
            .direction = ray(start, place.across, box.x0 + lo + from),
            .step = place.across,
            .normal = normal,
            .uv = uv,
            .average = s.average,
            .fade = fade,
            .level = painted.level,
        };
        var out: [tile_size]u32 = undefined;
        r.frame.paint(&own, distances[from..].ptr, @intCast(to - from), &out);
        for (from..to) |i| {
            if (seen[i]) colors[i] = colors[i] & 0xFF00_0000 | out[i - from];
        }
    }
}

// ------------------------------------------------------------------ contorno

const outline_rows = 16;
const reach_x = [8]isize{ -1, 1, 0, 0, -2, 2, 0, 0 };
const reach_y = [8]isize{ 0, 0, -1, 1, 0, 0, -2, 2 };

/// Marca los píxeles que tocan un objeto seleccionado distinto del suyo. Entre
/// dos seleccionados, la línea va solo por uno de los lados. Lo que está delante de
/// lo elegido no lleva línea: solo rodea al que tapa, no al tapado.
fn findOutline(r: *Raster, job: usize) callconv(.c) void {
    if (r.wires() != null or r.lit() != null) {
        findEdges(true, r, job);
    } else {
        findEdges(false, r, job);
    }
}

/// Cuánto más cerca ha de estar un píxel para darlo por «delante». Lo que se toca
/// (la base de un cubo y su suelo) queda por debajo y conserva la línea.
const before: f32 = 1.01;

fn findEdges(comptime deep: bool, r: *Raster, job: usize) void {
    const depth: []const f32 = if (r.has_glass) r.glass.items else r.depth.items;
    const width: usize = r.frame.width;
    const height: usize = r.frame.height;
    const words = (width + 63) / 64;
    const pixels = r.frame.pixels[0 .. width * height];
    for (job * outline_rows..@min((job + 1) * outline_rows, height)) |y| {
        const found = r.outline.items[y * words ..][0..words];
        @memset(found, 0);
        const inner = y >= 2 and y + 2 < height;
        var x: usize = 0;
        while (x < width) {
            if (inner and x >= 2 and x + lanes + 2 <= width) {
                const at = y * width + x;
                const own = @as(U, pixels[at..][0..lanes].*) >> @splat(24);
                var top: U = @splat(0);
                inline for (reach_x, reach_y) |dx, dy| {
                    const near = @as(isize, @intCast(at)) + dy * @as(isize, @intCast(width)) + dx;
                    var other = @as(U, pixels[@intCast(near)..][0..lanes].*) >> @splat(24);
                    if (deep) {
                        const mine: F = depth[at..][0..lanes].*;
                        const theirs: F = depth[@intCast(near)..][0..lanes].*;
                        other = @select(u32, theirs * @as(F, @splat(before)) >= mine, other, @as(U, @splat(0)));
                    }
                    top = @max(top, other);
                }
                const bits: u64 = @as(std.meta.Int(.unsigned, lanes), @bitCast(top > own));
                const low = x % 64;
                found[x / 64] |= bits << @intCast(low);
                if (low > 64 - lanes) found[x / 64 + 1] |= bits >> @intCast(64 - low);
                x += lanes;
                continue;
            }
            const own = pixels[y * width + x] >> 24;
            for (reach_x, reach_y) |dx, dy| {
                const nx = @as(isize, @intCast(x)) + dx;
                const ny = @as(isize, @intCast(y)) + dy;
                if (nx < 0 or ny < 0 or nx >= width or ny >= height) continue;
                const near = @as(usize, @intCast(ny)) * width + @as(usize, @intCast(nx));
                if (deep and depth[near] * before < depth[y * width + x]) continue;
                if (pixels[near] >> 24 > own) {
                    found[x / 64] |= @as(u64, 1) << @intCast(x % 64);
                    break;
                }
            }
            x += 1;
        }
    }
}

fn drawOutline(r: *Raster, job: usize) callconv(.c) void {
    const width: usize = r.frame.width;
    const words = (width + 63) / 64;
    for (job * outline_rows..@min((job + 1) * outline_rows, r.frame.height)) |y| {
        for (r.outline.items[y * words ..][0..words], 0..) |word, i| {
            var rest = word;
            while (rest != 0) : (rest &= rest - 1) {
                r.frame.pixels[y * width + i * 64 + @ctz(rest)] = outline_color;
            }
        }
    }
}

// ------------------------------------------------------------------ pruebas

// Abanicos que cubren la baldosa: cada píxel debe pintarse exactamente una vez,
// con triángulos estrechos, anchos y vértices sobre centros de píxel.
test "las aristas compartidas no dejan huecos ni se pintan dos veces" {
    const end = tile_size << subpixel_bits;
    var random = std.Random.DefaultPrng.init(12345);
    const rng = random.random();
    for (0..300) |round| {
        var rim: [64][2]i32 = undefined;
        var count: usize = 0;
        for (0..4) |side| {
            var stops: [12]i32 = undefined;
            const used = rng.uintLessThan(usize, 12) + 1;
            for (stops[0..used]) |*s| s.* = rng.uintLessThan(u31, end);
            stops[0] = 0;
            std.mem.sort(i32, stops[0..used], {}, std.sort.asc(i32));
            for (stops[0..used]) |s| {
                rim[count] = switch (side) {
                    0 => .{ s, 0 },
                    1 => .{ end, s },
                    2 => .{ end - s, end },
                    else => .{ 0, end - s },
                };
                count += 1;
            }
        }
        var hub = [2]i32{ rng.uintLessThan(u31, end), rng.uintLessThan(u31, end) };
        if (round % 2 == 0) hub = .{ hub[0] & ~@as(i32, 255) | 128, hub[1] & ~@as(i32, 255) | 128 };
        var hits = std.mem.zeroes([tile_size][tile_size]u32);
        for (0..count) |i| {
            const vertex = struct {
                fn vertex(p: [2]i32) Vertex {
                    return .{ .clip = .{ 0, 0, 0 }, .x = p[0], .y = p[1], .z = 0.5, .code = 0 };
                }
            }.vertex;
            const a = vertex(hub);
            const b = vertex(rim[i]);
            const c = vertex(rim[(i + 1) % count]);
            var t = Triangle.init(&a, &b, &c, false, tile_size, tile_size) orelse continue;
            t.color = 1;
            var tile = std.mem.zeroes(Tile);
            tile.w = tile_size;
            tile.h = tile_size;
            fillTriangle(&tile, &t);
            for (&hits, tile.color) |*row, colors| {
                for (row, colors) |*h, color| h.* += color;
            }
        }
        for (hits) |row| for (row) |h| try std.testing.expectEqual(@as(u32, 1), h);
    }
}
