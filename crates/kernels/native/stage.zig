//! Lo que `render.zig` prepara y `trace.zig` recorre. Las estructuras deben coincidir con
//! las de `src/lib.rs`.

const std = @import("std");
const m = @import("math.zig");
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
    /// Suma de los cuadrados de la luminosidad de cada muestra: cuánto varían.
    square: f32,

    pub const none: Pixel = .{ .color = @splat(0), .count = 0, .albedo = @splat(0), .depth = 0, .normal = @splat(0), .hits = 0, .square = 0 };
};

const V = m.V;

inline fn mix(a: V, b: V, t: f32) V {
    return a + (b - a) * m.splat(t);
}

/// Lado de la tabla del cielo; debe coincidir con `SKY_SIZE` en Rust.
const sky_size = 64;

/// Tabla del cielo: en horizontal, el seno de medio giro desde el sol; en
/// vertical, la raíz de la altura, para que haya detalle junto al horizonte.
noinline fn air(light: *const Light, table: [*]const [3]f32, d: V) V {
    const s: V = light.sun_direction;
    const flat = @sqrt(@max((d[0] * d[0] + d[2] * d[2]) * (s[0] * s[0] + s[2] * s[2]), 1e-12));
    const turn = std.math.clamp((d[0] * s[0] + d[2] * s[2]) / flat, -1.0, 1.0);
    const last: f32 = sky_size - 1;
    const x = @sqrt((1.0 - turn) * 0.5) * last;
    const y = @sqrt(std.math.clamp(d[1], 0.0, 1.0)) * last;
    const x0: usize = @min(@as(usize, @intFromFloat(x)), sky_size - 2);
    const y0: usize = @min(@as(usize, @intFromFloat(y)), sky_size - 2);
    const fx = x - @as(f32, @floatFromInt(x0));
    const row = table + y0 * sky_size + x0;
    const above = mix(row[0], row[1], fx);
    return mix(above, mix(row[sky_size], row[sky_size + 1], fx), y - @as(f32, @floatFromInt(y0)));
}

/// La luz que llega del cielo, o del suelo que rodea la escena, en una dirección.
pub fn sky(light: *const Light, table: ?[*]const [3]f32, d: V) V {
    if (table) |known| {
        const color = air(light, known, d);
        return if (d[1] < 0) mix(color, light.ground, @min(-d[1] * 4.0, 1.0)) else color;
    }
    if (d[1] < 0) return mix(light.horizon, light.ground, @min(-d[1] * 4.0, 1.0));
    return mix(light.horizon, light.zenith, @sqrt(d[1]));
}

const F = @Vector(4, f32);

inline fn all4(x: f32) F {
    return @splat(x);
}

/// De luz a lo que se ve, de 0 a 1. La misma curva que `encode` en `image.c`.
pub inline fn shown(light: F) F {
    var x = @min(light * all4(0.6), all4(1e4));
    x = x * (all4(2.51) * x + all4(0.03)) / (x * (all4(2.43) * x + all4(0.59)) + all4(0.14));
    x = @min(x, all4(1));
    const p = @sqrt(x);
    const q = @sqrt(p);
    const r = @sqrt(q);
    const s = all4(0.662002687) * p + all4(0.684122060) * q - all4(0.323583601) * r - all4(0.0225411470) * x;
    return @min(@max(s, all4(0)), all4(1));
}

// ------------------------------------------------------- vista de materiales

/// Lado de las tablas de `Glow`, que reparten todas las direcciones en un cuadrado.
pub const around = 16;
/// Rugosidades para las que se guarda lo que refleja el cielo, de lisa a mate.
pub const shines = 6;

/// Un objeto que da luz, visto como una bola.
pub const Bulb = extern struct { at: [3]f32, radius: f32, light: [3]f32 };
pub const most_bulbs = 8;

/// La luz que usa la vista de materiales, ya resumida. La prepara `glow.zig` y la lee
/// `lit.zig`. Debe coincidir con `Glow` en `src/raster.rs`.
pub const Glow = extern struct {
    light: Light,
    table: ?[*]const [3]f32,
    /// Lo que devuelve una superficie blanca y mate según hacia dónde mira.
    soft: *const [around * around][3]f32,
    /// Lo que devuelve un espejo cada vez más rugoso.
    shine: *const [shines][around * around][3]f32,
    bulbs: [most_bulbs]Bulb,
    bulb_count: u32,
    /// Lado del mapa de sombras, o 0 si no hay.
    shade_size: u32,
    /// `near / distancia` de lo primero que encuentra la luz del sol. Detrás, el plano
    /// que hay en cada cuadro de `looks.block` píxeles, si solo hay uno.
    shades: ?[*]const f32,
    /// La cámara que mira desde el sol; los ejes ya van divididos por lo que abarca.
    sun_eye: [3]f32,
    sun_right: [3]f32,
    sun_up: [3]f32,
    sun_near: f32,
    /// Lo que mide un píxel suyo en el mundo.
    grain: f32,
};

/// De una dirección a su sitio en esas tablas, de 0 a 1.
pub inline fn unfold(d: V) [2]f32 {
    const sum = @abs(d[0]) + @abs(d[1]) + @abs(d[2]);
    const x = d[0] / sum;
    const z = d[2] / sum;
    // El eje Y va en el centro; lo de abajo, doblado en las esquinas.
    const a = if (d[1] >= 0) x else std.math.copysign(1 - @abs(z), x);
    const b = if (d[1] >= 0) z else std.math.copysign(1 - @abs(x), z);
    return .{ a * 0.5 + 0.5, b * 0.5 + 0.5 };
}

/// Al revés.
pub fn fold(a: f32, b: f32) V {
    const x = a * 2 - 1;
    const z = b * 2 - 1;
    const y = 1 - @abs(x) - @abs(z);
    if (y >= 0) return m.normalize(.{ x, y, z });
    return m.normalize(.{ std.math.copysign(1 - @abs(z), x), y, std.math.copysign(1 - @abs(x), z) });
}

/// Lee una de esas tablas entre sus cuatro valores más cercanos.
pub inline fn gather(table: *const [around * around][3]f32, d: V) V {
    const p = unfold(d);
    const last: f32 = around - 1;
    const x = std.math.clamp(p[0], 0, 1) * last;
    const y = std.math.clamp(p[1], 0, 1) * last;
    const x0: usize = @min(@as(usize, @intFromFloat(x)), around - 2);
    const y0: usize = @min(@as(usize, @intFromFloat(y)), around - 2);
    const fx = x - @as(f32, @floatFromInt(x0));
    const at = y0 * around + x0;
    const above = mix(table[at], table[at + 1], fx);
    return mix(above, mix(table[at + around], table[at + around + 1], fx), y - @as(f32, @floatFromInt(y0)));
}

test "las direcciones van y vuelven de su cuadrado" {
    for (0..40) |i| for (0..40) |j| {
        const a = (@as(f32, @floatFromInt(i)) + 0.5) / 40;
        const b = (@as(f32, @floatFromInt(j)) + 0.5) / 40;
        const p = unfold(fold(a, b));
        try std.testing.expectApproxEqAbs(a, p[0], 1e-4);
        try std.testing.expectApproxEqAbs(b, p[1], 1e-4);
    };
}
