//! Estructuras que comparten la vista de trabajo y el render. Deben coincidir con
//! las de `src/lib.rs`.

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
};

pub const pattern_checker = 1;
pub const pattern_noise = 2;
pub const pattern_image = 3;
