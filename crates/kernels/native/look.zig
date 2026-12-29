//! Estructuras que comparten la vista de trabajo y el render. Deben coincidir con
//! las de `src/lib.rs`.

const shader = @import("shader.zig");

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
