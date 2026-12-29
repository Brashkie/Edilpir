//! Cómo se repite un objeto. Dónde queda cada copia lo calcula `crowd.zig`.

const std = @import("std");

const none = std.math.maxInt(u32);

/// Más copias de un objeto no se pueden pedir.
pub const most = 20_000;

/// Cómo se reparten.
pub const Way = enum(u32) { grid, ring, spiral, surface, along };

/// De dónde sale el color de cada una.
pub const Tint = enum(u32) { own, steps, random, field };

/// Debe coincidir con `Clones` en `src/clones.rs`.
pub const Clones = extern struct {
    way: u32 = 0,
    /// En reja, a lo largo de cada eje. En corona, por vuelta y pisos. En lo demás, el
    /// primero.
    counts: [3]u32 = .{ 5, 1, 5 },
    /// Objeto sobre el que se reparten, y el que hace de campo, o `none`.
    onto: u32 = none,
    field: u32 = none,
    seed: u32 = 1,
    tint: u32 = 0,
    /// Entre una y la siguiente. En corona, `gap[1]` separa los pisos; en espiral, es la
    /// altura entera, y sobre un objeto, lo que se levantan.
    gap: [3]f32 = .{ 1.5, 1.5, 1.5 },
    radius: f32 = 3,
    /// Vueltas de la espiral.
    laps: f32 = 3,
    /// Lo que ha girado la última respecto a la primera, en radianes, y su tamaño.
    turn: [3]f32 = @splat(0),
    grow: f32 = 1,
    /// Al azar: hasta dónde se mueven, cuánto giran y cuánto encogen, de 0 a 1.
    shake: [3]f32 = @splat(0),
    spin: f32 = 0,
    vary: f32 = 0,
    /// Onda que sale del centro: alto, distancia entre crestas, crestas por segundo y
    /// cuánto cambia el tamaño.
    wave: f32 = 0,
    long: f32 = 4,
    pace: f32 = 0.5,
    swell: f32 = 0,
    /// Fotogramas entre los que aparecen, una detrás de otra. Iguales: están siempre.
    from: f32 = 0,
    to: f32 = 0,
    /// Lo que alcanza el campo, lo que aparta, a qué tamaño deja las más cercanas y cuánto
    /// las gira.
    reach: f32 = 2,
    push: f32 = 0,
    size: f32 = 1,
    twist: f32 = 0,
    /// Colores lineales.
    start: [3]f32 = .{ 0.02, 0.15, 0.8 },
    end: [3]f32 = .{ 1, 0.25, 0.02 },

    /// Con cada valor dentro de lo que se puede calcular.
    pub fn clean(c: Clones) Clones {
        var o = c;
        if (c.way > 4) o.way = 0;
        if (c.tint > 3) o.tint = 0;
        for (&o.counts) |*n| n.* = std.math.clamp(n.*, 1, most);
        // De la que más hay se quita hasta que caben.
        while (@as(u64, o.counts[0]) * o.counts[1] * o.counts[2] > most) {
            var big: usize = 0;
            for (o.counts, 0..) |n, i| if (n > o.counts[big]) {
                big = i;
            };
            const others: u64 = @as(u64, o.counts[0]) * o.counts[1] * o.counts[2] / o.counts[big];
            o.counts[big] = if (others <= most) @max(@as(u32, @intCast(most / others)), 1) else o.counts[big] / 2;
        }
        inline for (.{ "gap", "turn", "shake" }) |f| for (&@field(o, f)) |*v| {
            v.* = within(v.*, -10_000, 10_000);
        };
        inline for (.{ "wave", "push", "twist", "laps", "spin", "pace" }) |f| @field(o, f) = within(@field(c, f), -10_000, 10_000);
        inline for (.{ "radius", "grow", "size", "swell" }) |f| @field(o, f) = within(@field(c, f), 0, 10_000);
        inline for (.{ "long", "reach" }) |f| @field(o, f) = within(@field(c, f), 0.001, 100_000);
        inline for (.{ "from", "to" }) |f| @field(o, f) = within(@field(c, f), -100_000, 100_000);
        o.vary = within(c.vary, 0, 1);
        inline for (.{ "start", "end" }) |f| for (&@field(o, f)) |*v| {
            v.* = within(v.*, 0, 1);
        };
        return o;
    }

    pub fn total(c: *const Clones) u32 {
        return switch (@as(Way, @enumFromInt(c.way))) {
            .grid => c.counts[0] * c.counts[1] * c.counts[2],
            .ring => c.counts[0] * c.counts[1],
            .spiral, .surface, .along => c.counts[0],
        };
    }
};

/// `x` no numérico acaba en `low`.
fn within(x: f32, low: f32, high: f32) f32 {
    return @min(@max(x, low), high);
}
