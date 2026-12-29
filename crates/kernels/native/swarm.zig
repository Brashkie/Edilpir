//! Cómo son las partículas que echa un objeto. Las mueve `sparks.zig`.

const std = @import("std");

const none = std.math.maxInt(u32);

/// Debe coincidir con `Swarm` en `src/swarm.rs`.
pub const Swarm = extern struct {
    /// Las que nacen en total, entre un fotograma y otro. Pueden empezar antes del 0.
    count: u32 = 2000,
    /// Bola, copo, chispa u otro objeto.
    shape: u32 = 0,
    /// Cuál, o `none`.
    piece: u32 = none,
    /// Si el suelo las para, y si el objeto que las echa no se ve: 0 o 1.
    floor: u32 = 1,
    alone: u32 = 0,
    from: f32 = -50,
    to: f32 = 250,
    /// En segundos.
    life: f32 = 2,
    size: f32 = 0.05,
    /// De 0 a 1: cuánto cambian de una a otra la vida, el tamaño y la velocidad.
    vary: f32 = 0.5,
    /// Al nacer, hacia fuera, en metros por segundo, y de 0 a 1 cuánto se abren.
    speed: f32 = 2,
    spread: f32 = 0.3,
    /// Parte de la gravedad que notan; negativo, suben.
    weight: f32 = 1,
    /// Cuánto las lleva el aire, y cuánto se arremolina.
    drag: f32 = 0.2,
    swirl: f32 = 0,
    /// De 0 a 1: lo que rebotan, y lo que han menguado al morir.
    bounce: f32 = 0.4,
    shrink: f32 = 0.5,
    glow: f32 = 0,
    rough: f32 = 0.5,
    /// Colores lineales al nacer y al morir.
    start: [3]f32 = .{ 0.8, 0.45, 0.1 },
    end: [3]f32 = .{ 0.4, 0.05, 0.02 },

    /// Con cada valor dentro de lo que se puede calcular.
    pub fn clean(s: Swarm) Swarm {
        var o = s;
        o.count = @min(s.count, most);
        if (s.shape > 3) o.shape = 0;
        if (o.shape != 3) o.piece = none;
        o.floor = @min(s.floor, 1);
        o.alone = @min(s.alone, 1);
        inline for (.{ "vary", "spread", "bounce", "shrink", "rough" }) |f| @field(o, f) = within(@field(s, f), 0, 1);
        inline for (.{ "from", "to" }) |f| @field(o, f) = within(@field(s, f), -100_000, 100_000);
        o.life = within(s.life, 0.01, 60);
        inline for (.{ "size", "speed", "glow" }) |f| @field(o, f) = within(@field(s, f), 0, 1000);
        o.weight = within(s.weight, -10, 10);
        inline for (.{ "drag", "swirl" }) |f| @field(o, f) = within(@field(s, f), 0, 100);
        inline for (.{ "start", "end" }) |f| for (&@field(o, f)) |*c| {
            c.* = within(c.*, 0, 1);
        };
        return o;
    }
};

/// Más no se pueden pedir.
pub const most = 100_000;

/// `x` no numérico acaba en `low`.
fn within(x: f32, low: f32, high: f32) f32 {
    return @min(@max(x, low), high);
}

/// En el orden de sus botones.
pub const recipes = [_]struct { []const u8, Swarm }{
    .{ "Fuego", .{
        .count = 18_000,
        .life = 1,
        .size = 0.09,
        .speed = 0.4,
        .spread = 0.4,
        .weight = -0.8,
        .drag = 2.5,
        .swirl = 3,
        .shrink = 1,
        .glow = 2.5,
        .floor = 0,
        .start = .{ 1, 0.28, 0.03 },
        .end = .{ 0.6, 0.03, 0 },
    } },
    .{ "Humo", .{
        .count = 5000,
        .life = 4,
        .size = 0.28,
        .speed = 0.4,
        .spread = 0.6,
        .weight = -0.12,
        .drag = 1,
        .swirl = 2,
        .shrink = 0.6,
        .floor = 0,
        .rough = 1,
        .start = .{ 0.12, 0.12, 0.12 },
        .end = .{ 0.5, 0.5, 0.52 },
    } },
    .{ "Chispas", .{
        .count = 6000,
        .shape = 2,
        .life = 1.4,
        .size = 0.025,
        .speed = 5,
        .spread = 0.7,
        .drag = 0.3,
        .bounce = 0.5,
        .shrink = 0.8,
        .glow = 12,
        .start = .{ 1, 0.7, 0.3 },
        .end = .{ 1, 0.15, 0.02 },
    } },
    .{ "Lluvia", .{
        .count = 20_000,
        .shape = 2,
        .life = 1.5,
        .size = 0.02,
        .speed = 7,
        .spread = 0.02,
        .drag = 0.1,
        .alone = 1,
        .bounce = 0.1,
        .shrink = 0,
        .rough = 0.1,
        .start = .{ 0.5, 0.6, 0.7 },
        .end = .{ 0.5, 0.6, 0.7 },
    } },
    .{ "Nieve", .{
        .count = 12_000,
        .life = 8,
        .size = 0.05,
        .speed = 0.4,
        .spread = 0.5,
        .weight = 0.15,
        .drag = 1.5,
        .swirl = 1.5,
        .bounce = 0,
        .shrink = 0,
        .alone = 1,
        .from = -200,
        .start = .{ 0.9, 0.92, 0.95 },
        .end = .{ 0.9, 0.92, 0.95 },
    } },
    .{ "Confeti", .{
        .count = 4000,
        .shape = 1,
        .life = 5,
        .size = 0.09,
        .speed = 6,
        .spread = 0.6,
        .drag = 1.6,
        .weight = 0.5,
        .swirl = 3,
        .bounce = 0,
        .shrink = 0,
        .start = .{ 0.9, 0.1, 0.2 },
        .end = .{ 0.1, 0.3, 0.9 },
    } },
};
