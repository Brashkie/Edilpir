//! Lo que `render.zig` prepara y `trace.zig` recorre. Las estructuras deben coincidir con
//! las de `src/lib.rs`.

const nodes = @import("nodes.zig");
const Look = @import("look.zig").Look;

pub const Blas = extern struct {
    nodes: [*]const nodes.Node,
    tris: [*]const nodes.Tri4,
    indices: [*]const [3]u32,
    normals: [*]const [3]f32,
    /// Por triángulo, las de sus esquinas; solo si algún aspecto las usa.
    uvs: ?[*]const [3][2]f32,
};

/// Imagen con datos en vez de colores; sin ella, `texels` es nulo.
pub const Map = extern struct {
    texels: ?[*]const u32,
    width: u32,
    height: u32,
};

pub const Instance = extern struct {
    blas: *const Blas,
    look: Look,
    /// Normales, y factores de la rugosidad (verde) y del metal (azul).
    relief: Map,
    rough_map: Map,
    metal_map: Map,
    relief_strength: f32,
    /// Columnas de la transformación de mundo a local; la última es la traslación.
    to_local: [4][3]f32,
    metallic: f32,
    roughness: f32,
    emission: f32,
    glass: f32,
    ior: f32,
    /// Probabilidad por unidad de área de elegir un punto suyo como lámpara; 0
    /// si no se muestrea directamente.
    light_density: f32,
    smooth_normals: u32,
};

/// Triángulo que emite luz, en el mundo.
pub const Lamp = extern struct {
    v0: [3]f32,
    e1: [3]f32,
    e2: [3]f32,
    /// Probabilidad de elegir este o uno anterior, en partes de 2^32.
    until: u32,
    instance: u32,
    triangle: u32,
};

pub const Scene = extern struct {
    tlas: [*]const nodes.Node,
    instances: [*]const Instance,
    lamps: [*]const Lamp,
    /// Por dónde empezar a buscar en `lamps`: la primera que puede salir con cada
    /// comienzo de número al azar, y una más al final.
    guide: [*]const u32,
    /// Luz del cielo según el ángulo con el sol y la altura, o nulo si es un degradado.
    sky: ?[*]const [3]f32,
    eye: [3]f32,
    /// Dirección del centro de la imagen y desplazamientos hasta sus bordes.
    forward: [3]f32,
    right: [3]f32,
    up: [3]f32,
    light: Light,
    width: u32,
    height: u32,
    max_bounces: u32,
    has_glass: u32,
    lamp_count: u32,
    /// Bits del número al azar que no miran en `guide`.
    guide_shift: u32,
    /// Radio de la abertura y distancia enfocada, o 0 para enfocar el centro.
    aperture: f32,
    focus: f32,
    /// Las siluetas que se piden: cuántas, de cuáles es cada objeto, un bit por cada una, y
    /// cuáles se quieren enteras aunque algo las tape. Se suman, juntas, las de cada píxel.
    outline_count: u32,
    marks: [*]const u64,
    entire: u64,
    outlines: [*]f32,
};

/// Rayos por muestra con los que se mide una silueta.
pub const outline_rays = 2;

pub const Light = extern struct {
    sun_direction: [3]f32,
    sun: [3]f32,
    zenith: [3]f32,
    horizon: [3]f32,
    ground: [3]f32,
};

/// Sumas de todas las muestras; `count` indica cuántas hay.
pub const Pixel = extern struct {
    color: [3]f32,
    count: f32,
    albedo: [3]f32,
    depth: f32,
    normal: [3]f32,
    /// Cuántas veces no era el cielo.
    hits: f32,

    pub const none: Pixel = .{ .color = @splat(0), .count = 0, .albedo = @splat(0), .depth = 0, .normal = @splat(0), .hits = 0 };
};
