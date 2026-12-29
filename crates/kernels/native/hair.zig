//! Cómo es el pelo de un objeto. Lo hace crecer `strands.zig`.

const std = @import("std");

/// Cómo es el pelo de un objeto. Debe coincidir con `Hair` en `src/hair.rs`.
pub const Hair = extern struct {
    /// Pelos en total y tramos de cada uno.
    count: u32 = 8000,
    steps: u32 = 6,
    length: f32 = 0.2,
    /// Grosor en la raíz.
    width: f32 = 0.003,
    /// De 0 a 1: cuánto se separan unos de otros, y cuánto les puede su peso.
    mess: f32 = 0.3,
    fall: f32 = 0.3,
    /// Tamaño de los rizos y vueltas que dan.
    curl: f32 = 0,
    turns: f32 = 3,
    /// De 0 a 1: cuánto se juntan las puntas en mechones.
    clump: f32 = 0.2,
    root: [3]f32 = .{ 0.06, 0.025, 0.01 },
    tip: [3]f32 = .{ 0.35, 0.17, 0.07 },
    /// De 0 a 1: cuánto cambia el tono de un pelo a otro, y rugosidad.
    vary: f32 = 0.3,
    rough: f32 = 0.35,
    /// De 0 a 1: cuánto se queda atrás cuando el objeto se mueve, y cuánto lo lleva el aire.
    sway: f32 = 0,

    /// Con cada valor dentro de lo que se puede calcular.
    pub fn clean(h: Hair) Hair {
        var o = h;
        o.steps = std.math.clamp(h.steps, 1, most_steps);
        o.count = @min(h.count, most_triangles / trianglesOf(o.steps));
        inline for (.{ "mess", "fall", "clump", "vary", "rough", "sway" }) |f| @field(o, f) = within(@field(h, f), 0, 1);
        inline for (.{ "length", "width" }) |f| @field(o, f) = within(@field(h, f), 0, 1000);
        o.curl = within(h.curl, 0, 2);
        o.turns = within(h.turns, 0, 20);
        inline for (.{ "root", "tip" }) |f| for (&@field(o, f)) |*c| {
            c.* = within(c.*, 0, 1);
        };
        return o;
    }
};

/// Lo peinado a mano alrededor de un punto de la malla en reposo. Debe coincidir con
/// `Guide` en `src/hair.rs`.
pub const Guide = extern struct {
    at: [3]f32,
    normal: [3]f32,
    /// Hacia dónde se inclina al salir, a ras de la superficie. Con 1 son 45 grados.
    lean: [3]f32 = .{ 0, 0, 0 },
    /// Veces su largo.
    length: f32 = 1,
    /// Hasta dónde se nota.
    reach: f32,

    pub fn clean(g: Guide) Guide {
        var o = g;
        for (&o.lean) |*x| x.* = within(x.*, -most_lean, most_lean);
        o.length = within(g.length, 0, 4);
        o.reach = within(g.reach, 0, 1e6);
        return o;
    }
};

const most_lean = 5;

pub const most_steps = 24;
const most_triangles = 4_000_000;
/// Lados de cada pelo.
pub const sides = 3;

/// `x` no numérico acaba en `low`.
fn within(x: f32, low: f32, high: f32) f32 {
    return @min(@max(x, low), high);
}

pub fn trianglesOf(steps: u32) u32 {
    return 2 * sides * (steps - 1) + sides;
}

pub fn verticesOf(steps: u32) u32 {
    return sides * steps + 1;
}
