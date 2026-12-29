//! Cómo son las letras de un texto con volumen. Las hace `type.zig`.

const std = @import("std");

/// Debe coincidir con `Letters` en `src/files.rs`.
pub const Letters = extern struct {
    /// Tamaño de la letra y grosor.
    size: f32 = 1,
    depth: f32 = 0.25,
    /// Lo que se separan de más, en tamaños.
    gap: f32 = 0,
    /// Ancho del canto biselado.
    bevel: f32 = 0.01,
    /// Tramos de cada curva.
    steps: u32 = 6,

    pub fn clean(l: Letters) Letters {
        var o = l;
        o.size = within(l.size, 0.001, 1000);
        o.depth = within(l.depth, 0, 1000);
        o.gap = within(l.gap, -0.5, 10);
        // Más ancho, los lados de los trazos finos se cruzarían.
        o.bevel = within(l.bevel, 0, @min(o.size * 0.03, o.depth * 0.5));
        o.steps = std.math.clamp(l.steps, 1, 16);
        return o;
    }
};

fn within(x: f32, low: f32, high: f32) f32 {
    return @min(@max(x, low), high);
}
