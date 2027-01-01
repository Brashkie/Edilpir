//! Estructuras que comparten la vista de trabajo y el render. Deben coincidir con
//! las de `src/lib.rs`.

const m = @import("math.zig");
const shader = @import("shader.zig");
const stage = @import("stage.zig");

/// Color de una superficie, con su dibujo.
pub const Look = extern struct {
    /// Solo válido con `pattern_image`: bytes R, G, B y uno libre, en sRGB.
    texels: ?[*]const u32,
    color: [3]f32,
    pattern: u32,
    second: [3]f32,
    scale: f32,
    width: u32,
    height: u32,
    /// El dibujo sigue las UV de la malla en lugar de su forma.
    mapped: u32,
    /// Nodos del material, si los hay, y cuáles hacen falta para cada cosa.
    nodes: ?[*]const shader.Node,
    count: u32,
    /// Repeticiones por unidad de lo más grande que dibujan.
    fine: f32,
    masks: shader.Masks,
};

/// Píxeles por lado de los cuadros del mapa de sombras. Coincide con `BLOCK` en
/// `src/raster.rs`.
pub const block = 32;

pub const pattern_checker = 1;
pub const pattern_noise = 2;
pub const pattern_image = 3;

/// Tramo horizontal de píxeles de un triángulo, en el espacio de su objeto. Lo prepara
/// `raster.zig` y lo colorea `trace.zig`.
pub const Span = extern struct {
    look: Look,
    eye: [3]f32,
    /// Rayo del primer píxel y cambio por píxel.
    direction: [3]f32,
    step: [3]f32,
    normal: [3]f32,
    /// De punto del objeto a U y V, si el aspecto las usa.
    uv: [2][4]f32,
    /// Color al que tiende el dibujo donde es demasiado fino para verse.
    average: [3]f32,
    fade: f32,
    /// Iluminación, de 0 a 255.
    level: f32,
};

// ------------------------------------------------------------- lo que se dibuja

/// Una imagen o una de sus reducciones.
pub const Level = extern struct { texels: [*]const u32, width: u32, height: u32 };

/// Objeto que se dibuja. Debe coincidir con `Shape` en `src/raster.rs`.
/// Lado de los cuadros en que se reparte una imagen. Coincide con `TILE` en
/// `crates/kernels/src/raster.rs`.
pub const tile_size = 64;

pub const Shape = extern struct {
    positions: [*]const m.P,
    position_count: usize,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    /// Por triángulo, o nulo.
    uvs: ?[*]const [3][2]f32,
    /// Por triángulo, si se resalta; puede tener menos.
    highlighted: [*]const u8,
    highlighted_count: usize,
    /// La imagen y sus reducciones.
    levels: [*]const Level,
    level_count: usize,
    transform: m.Affine,
    low: m.P,
    high: m.P,
    color: m.P,
    /// Aspecto con la imagen entera, si `painted`.
    look: Look,
    average: m.P,
    painted: bool,
    selected: bool,
    /// Lo que solo cuenta para la vista con luz: la normal de cada vértice, si se ven
    /// suaves, y de qué está hecho.
    normals: ?[*]const m.P,
    metallic: f32,
    roughness: f32,
    emission: f32,
    glass: f32,
    ior: f32,
    relief: stage.Map,
    rough_map: stage.Map,
    metal_map: stage.Map,
    relief_strength: f32,

    /// El aspecto con la imagen reducida `level` veces.
    pub fn at(s: *const Shape, level: usize) Look {
        var look = s.look;
        if (look.pattern == pattern_image) {
            const own = s.levels[@min(level, s.level_count - 1)];
            look.texels = own.texels;
            look.width = own.width;
            look.height = own.height;
        }
        return look;
    }
};

/// Objeto que puede verse, con dónde empiezan sus datos contando seguidos los de todos.
pub const Visible = extern struct { index: u32, first_vertex: usize, first_triangle: usize };

/// Lo que ha quedado a la vista en cada píxel. Lo prepara `raster.zig` y lo ilumina
/// `lit.zig`.
pub const Cover = extern struct {
    shapes: [*]const Shape,
    visible: [*]const Visible,
    visible_count: usize,
    /// Por píxel, el triángulo que se ve, contando seguidos los de todos los objetos, más 1;
    /// y `near / w`. Primero lo que no deja ver lo de detrás y luego el cristal.
    refs: [2][*]const u32,
    depth: [2][*]const f32,
    width: u32,
    height: u32,
    near: f32,
    /// El rayo del píxel (x, y) es `corner + across * x + down * y`, y avanza 1 en
    /// profundidad.
    eye: m.P,
    corner: m.P,
    across: m.P,
    down: m.P,
    pixels: [*]u32,
    lit: *const Lit,
};

/// Cómo se ilumina. Debe coincidir con `Lit` en `src/raster.rs`.
pub const Lit = extern struct {
    draw: *const fn (*const Cover, u32, u32, u32, u32) callconv(.c) void,
    /// Nulo si no es la de materiales.
    glow: ?*const stage.Glow,
    style: enum(u32) { solid, material, wire },
    /// Cuántas veces se ha dibujado ya la misma vista: cambia lo que se elige al azar.
    pass: u32,
    /// Lo que se aparta del centro del píxel el punto que se mira.
    shift: [2]f32,
    /// Si lo que tiene cerca lo oscurece.
    creases: bool,
};
