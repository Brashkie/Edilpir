//! Cómo es una curva y por dónde pasa. La malla la hace `curve.zig`.

const std = @import("std");

pub const Kind = enum(u32) { tube, ribbon, lathe, solid };

/// Debe coincidir con `Curve` en `src/curve.rs`.
pub const Curve = extern struct {
    kind: u32 = 0,
    closed: u32 = 0,
    /// Del tubo, o media cinta.
    radius: f32 = 0.1,
    /// Grosor de la cinta o del perfil.
    depth: f32 = 0.02,
    /// Canto del perfil.
    bevel: f32 = 0,
    /// Vueltas que da el corte sobre sí mismo de punta a punta.
    twist: f32 = 0,
    /// Lo que gira el torno, en grados.
    angle: f32 = 360,
    /// Lados del tubo o del torno, y tramos entre cada dos puntos.
    sides: u32 = 16,
    steps: u32 = 8,

    pub fn clean(c: Curve) Curve {
        return .{
            .kind = @min(c.kind, 3),
            .closed = @min(c.closed, 1),
            .radius = within(c.radius, 1e-4, 1e4),
            .depth = within(c.depth, 0, 1e4),
            .bevel = within(c.bevel, 0, 1e4),
            .twist = within(c.twist, -100, 100),
            .angle = within(c.angle, 1, 360),
            .sides = std.math.clamp(c.sides, 3, 128),
            .steps = std.math.clamp(c.steps, 1, 64),
        };
    }

    /// Si la línea vuelve al principio. Un perfil siempre encierra algo.
    pub fn loops(c: Curve) bool {
        return c.closed != 0 or c.kind == @intFromEnum(Kind.solid);
    }

    /// Las que solo miran a lo ancho y a lo alto de sus puntos.
    pub fn isFlat(c: Curve) bool {
        return c.kind >= @intFromEnum(Kind.lathe);
    }
};

/// Punto por el que pasa. Debe coincidir con `Knot` en `src/curve.rs`.
pub const Knot = extern struct {
    at: [3]f32 = .{ 0, 0, 0 },
    /// Por cuánto se multiplica ahí el radio.
    width: f32 = 1,
    /// Si hace esquina en vez de pasar con suavidad.
    sharp: u32 = 0,

    pub fn clean(k: Knot) Knot {
        var o = k;
        for (&o.at) |*x| x.* = within(x.*, -1e6, 1e6);
        o.width = within(k.width, 0, 1000);
        o.sharp = @min(k.sharp, 1);
        return o;
    }
};

pub const most_knots = 2000;
/// Lo que no es un número pasa a ser el mínimo.
fn within(x: f32, low: f32, high: f32) f32 {
    return @min(@max(x, low), high);
}
