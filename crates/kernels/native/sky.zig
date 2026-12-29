//! Luz del cielo calculada a partir de la composición de la atmósfera.
//!
//! El aire dispersa sobre todo el azul (Rayleigh); las partículas, todos los colores y
//! hacia delante (Mie); el ozono absorbe el verde y el rojo. La luz que rebota varias
//! veces se resume en una tabla, como propone Hillaire (2020), y lo que se pierde por el
//! camino, en otra repartida como la de Bruneton y Neyret (2008).
//!
//! Se siguen ocho rayos a la vez. `tools/cielo.f90` hace las mismas cuentas despacio y
//! con mucha más precisión, para saber cuánto se equivocan estas.

const std = @import("std");
const tasks = @import("tasks.zig");
const pi = std.math.pi;

const lanes = 8;
const F = @Vector(lanes, f32);
const B = @Vector(lanes, bool);
const Rgb = [3]f32;
/// Tres colores de ocho rayos.
const Wide = [3]F;

/// Radio de la Tierra y grosor de la atmósfera, en kilómetros.
const ground = 6360.0;
const thick = 100.0;
/// Cuadrado de lo que se ve desde el suelo hasta el final de la atmósfera.
const reach2 = thick * (2 * ground + thick);
/// Altura desde la que se mira.
const eye = 0.2;
/// Por kilómetro, a nivel del mar.
const rayleigh = Rgb{ 5.802e-3, 13.558e-3, 33.1e-3 };
const mie = 3.996e-3;
const mie_absorbed = 4.4e-4;
const ozone = Rgb{ 0.65e-3, 1.881e-3, 0.085e-3 };
/// Luz que devuelve el suelo.
const albedo = 0.3;
/// Preferencia de las partículas por dispersar hacia delante.
const forward = 0.8;

/// Lado de la imagen; debe coincidir con `SKY_SIZE` en Rust.
const size = 64;

inline fn all(x: f32) F {
    return @splat(x);
}
inline fn pick(c: B, a: F, b: F) F {
    return @select(f32, c, a, b);
}
inline fn both(a: B, b: B) B {
    return @select(bool, a, b, @as(B, @splat(false)));
}
inline fn root(x: F) F {
    return @sqrt(@max(x, all(0)));
}
/// 0, 1, 2...
const ramp: F = blk: {
    var r: [lanes]f32 = undefined;
    for (&r, 0..) |*x, i| x.* = i;
    break :blk r;
};

/// e^x para x no positivo, con un error relativo de 3e-7.
inline fn exp(x: F) F {
    const low = @max(x, all(-87));
    // Sumar y restar este número redondea al entero más cercano.
    const magic = all(12582912.0);
    const n = low * all(1.44269504) + magic - magic;
    const r = low - n * all(0.693359375) + n * all(2.12194440e-4);
    var p = all(1.0 / 720.0);
    inline for (.{ 1.0 / 120.0, 1.0 / 24.0, 1.0 / 6.0, 0.5, 1.0, 1.0 }) |c| p = p * r + all(c);
    const e: @Vector(lanes, i32) = @intFromFloat(n);
    return p * @as(F, @bitCast((e + @as(@Vector(lanes, i32), @splat(127))) << @splat(23)));
}

const Medium = struct { air: F, dust: F, lost: Wide };

/// Lo que dispersan el aire y las partículas a una altura, y lo que se pierde.
inline fn medium(height: F, haze: f32) Medium {
    const h = @max(height, all(0));
    const air = exp(h * all(-1.0 / 8.0));
    const dust = exp(h * all(-1.0 / 1.2)) * all(haze);
    const third = @max(all(1) - @abs(h - all(25)) * all(1.0 / 15.0), all(0));
    var lost: Wide = undefined;
    inline for (&lost, rayleigh, ozone) |*l, r, o| {
        l.* = all(r) * air + all(mie + mie_absorbed) * dust + all(o) * third;
    }
    return .{ .air = air, .dust = all(mie) * dust, .lost = lost };
}

/// Un punto de cada rayo. Todo se mide desde el suelo y no desde el centro de la Tierra,
/// que con siete cifras dejaría la altura en nada.
const Place = struct {
    height: F,
    radius: F,
    /// Cuadrado de lo que se ve hasta el horizonte.
    far2: F,
    /// Lo que avanza hacia el sol desde el centro de la Tierra.
    along: F,

    inline fn at(ray: *const Ray, t: F) Place {
        const far2 = @max(ray.far2 + t * (t + all(2) * ray.half), all(0));
        const radius = @sqrt(far2 + all(ground * ground));
        return .{ .height = far2 / (radius + all(ground)), .radius = radius, .far2 = far2, .along = ray.sun + t * ray.aligned };
    }
};

const Ray = struct {
    far2: F,
    /// Radio por coseno del rayo con la vertical.
    half: F,
    /// Radio por coseno del sol con la vertical, y coseno del sol con el rayo.
    sun: F,
    aligned: F,

    fn from(height: F, up: F, sun: F, aligned: F) Ray {
        const radius = height + all(ground);
        return .{ .far2 = height * (height + all(2 * ground)), .half = radius * up, .sun = radius * sun, .aligned = aligned };
    }

    /// Dónde acaba, y si es en el suelo.
    fn end(r: *const Ray) struct { F, B } {
        const inside = r.half * r.half - r.far2;
        const hits = both(r.half < all(0), inside >= all(0));
        const top = root(r.half * r.half + all(reach2) - r.far2);
        return .{ pick(hits, r.far2 / @max(root(inside) - r.half, all(1e-6)), top - r.half), hits };
    }

    /// Dónde entra o sale por primera vez de la sombra de la Tierra, que es un cilindro.
    /// Lo que valga más que el rayo es que no lo hace.
    fn shade(r: *const Ray) F {
        const never = all(1e9);
        const a = all(1) - r.aligned * r.aligned;
        const b = r.half - r.sun * r.aligned;
        const c = r.far2 - r.sun * r.sun;
        const square = b * b - a * c;
        const around = both(square > all(0), a > all(1e-6));
        const s = root(square);
        var first = never;
        for ([2]F{ -s, s }) |way| {
            const t = (way - b) / @max(a, all(1e-6));
            const real = both(around, both(t > all(0), r.sun + t * r.aligned < all(0)));
            first = @min(first, pick(real, t, never));
        }
        // O por la tapa.
        const t = -r.sun / pick(@abs(r.aligned) > all(1e-6), r.aligned, all(1e-6));
        const within = t * (t * a + all(2) * b) + c < all(0);
        return @min(first, pick(both(within, t > all(0)), t, never));
    }
};

/// Sitio en una tabla, para interpolar.
fn Table(comptime width: usize, comptime rows: usize) type {
    return struct {
        cells: [width * rows]Rgb,

        /// `x` e `y`, entre 0 y 1.
        inline fn get(t: *const @This(), x: F, y: F) Wide {
            const u = @min(@max(x, all(0)), all(1)) * all(width - 1);
            const v = @min(@max(y, all(0)), all(1)) * all(rows - 1);
            const i: @Vector(lanes, i32) = @intFromFloat(@min(u, all(width - 2)));
            const j: @Vector(lanes, i32) = @intFromFloat(@min(v, all(rows - 2)));
            const fx = u - @as(F, @floatFromInt(i));
            const fy = v - @as(F, @floatFromInt(j));
            const corners = [4]F{ (all(1) - fx) * (all(1) - fy), fx * (all(1) - fy), (all(1) - fx) * fy, fx * fy };
            const first: [lanes]i32 = j * @as(@Vector(lanes, i32), @splat(width)) + i;
            var out: Wide = @splat(all(0));
            inline for (corners, .{ 0, 1, width, width + 1 }) |share, step| {
                var values: [3][lanes]f32 = undefined;
                inline for (0..lanes) |k| {
                    const cell = &t.cells[@as(usize, @intCast(first[k])) + step];
                    inline for (0..3) |c| values[c][k] = cell[c];
                }
                inline for (0..3) |c| out[c] += share * @as(F, values[c]);
            }
            return out;
        }

        inline fn put(t: *@This(), first: usize, colors: Wide) void {
            inline for (0..lanes) |k| {
                inline for (0..3) |c| t.cells[first + k][c] = colors[c][k];
            }
        }
    };
}

pub const Model = extern struct {
    haze: f32,
    /// Lo que se pierde desde cada punto hasta salir de la atmósfera hacia el sol. En
    /// horizontal, la distancia hasta el final, entre la menor y la mayor posible; en
    /// vertical, lo que se ve hasta el horizonte. Así hay detalle donde hace falta: junto
    /// al suelo y con el sol bajo.
    depths: [suns * heights]Rgb,
    /// Luz de los rebotes a partir del segundo, por altura del sol y del punto.
    bounces: [turns * levels]Rgb,

    const suns = 128;
    const heights = 64;
    const turns = 64;
    const levels = 32;
    comptime {
        std.debug.assert(suns % lanes == 0 and turns % lanes == 0 and size % lanes == 0);
    }

    /// Parte de la luz del sol que llega a un punto.
    inline fn arriving(m: *const Model, p: *const Place) Wide {
        const lit = @select(bool, p.along >= all(0), @as(B, @splat(true)), p.far2 >= p.along * p.along);
        const above = @max(all(reach2) - p.far2, all(0));
        const least = above / (p.radius + all(ground + thick));
        const far = root(p.far2);
        const most = far + all(@sqrt(reach2));
        const left = @sqrt(p.along * p.along + above) - p.along;
        const table: *const Table(suns, heights) = @ptrCast(&m.depths);
        var out = table.get((left - least) / (most - least), far * all(1.0 / @sqrt(reach2)));
        inline for (&out) |*c| c.* = pick(lit, exp(-c.*), all(0));
        return out;
    }

    /// Los rebotes cambian deprisa cuando el sol está en el horizonte: ahí hay más detalle.
    inline fn ambient(m: *const Model, p: *const Place) Wide {
        const sun = p.along / p.radius;
        const bent = root(@abs(sun)) * all(0.5);
        const table: *const Table(turns, levels) = @ptrCast(&m.bounces);
        return table.get(all(0.5) + pick(sun < all(0), -bent, bent), root(p.height * all(1.0 / thick)));
    }

    fn depthRow(m: *Model, _: usize, from: usize, to: usize) void {
        const steps = 48;
        for (from..to) |j| {
            const far = @as(f32, @floatFromInt(j)) / (heights - 1) * @sqrt(@as(f32, reach2));
            const height = far * far / (@sqrt(far * far + ground * ground) + ground);
            const least = thick - height;
            const most = far + @sqrt(@as(f32, reach2));
            var i: usize = 0;
            while (i < suns) : (i += lanes) {
                const x = (ramp + all(@floatFromInt(i))) / all(suns - 1);
                const length = @max(all(least) + x * all(most - least), all(1e-3));
                // Radio por coseno, despejado de la distancia.
                const half = (all(reach2 - far * far) - length * length) / (all(2) * length);
                const ray: Ray = .{ .far2 = all(far * far), .half = half, .sun = all(0), .aligned = all(0) };
                // Pasos cortos junto al punto del rayo más cercano al suelo, que es donde
                // el aire es más denso.
                const near = @min(@max(-half, all(0)), length);
                var sum: Wide = @splat(all(0));
                inline for (.{ -1.0, 1.0 }) |way| {
                    const part = if (way < 0) near else length - near;
                    for (0..steps) |k| {
                        const s = (@as(f32, @floatFromInt(k)) + 0.5) / steps;
                        const lost = medium(Place.at(&ray, near + all(way * s * s) * part).height, m.haze).lost;
                        inline for (&sum, lost) |*o, l| o.* += l * part * all(2 * s / @as(f32, steps));
                    }
                }
                const table: *Table(suns, heights) = @ptrCast(&m.depths);
                table.put(j * suns + i, sum);
            }
        }
    }

    fn bounceRow(m: *Model, _: usize, from: usize, to: usize) void {
        const rows = 12;
        const around = 8;
        for (from..to) |j| {
            const y = @as(f32, @floatFromInt(j)) / (levels - 1);
            const height = all(@max(y * y * thick, 0.01));
            var i: usize = 0;
            while (i < turns) : (i += lanes) {
                const x = (ramp + all(@floatFromInt(i))) / all(turns - 1) * all(2) - all(1);
                const sun = x * @abs(x);
                var light: Wide = @splat(all(0));
                var again: Wide = @splat(all(0));
                for (0..rows * around) |k| {
                    // Direcciones repartidas por igual en la esfera.
                    const up = (@as(f32, @floatFromInt(k / around)) + 0.5) / rows * 2 - 1;
                    const turn = @cos((@as(f32, @floatFromInt(k % around)) + 0.5) / around * pi);
                    const aligned = all(up) * sun + root(all(1 - up * up) * (all(1) - sun * sun)) * all(turn);
                    const l, const a = m.gather(.from(height, all(up), sun, aligned), false);
                    inline for (&light, &again, l, a) |*o, *p, lc, ac| {
                        o.* += lc;
                        p.* += ac;
                    }
                }
                const share = all(1.0 / @as(f32, rows * around));
                // Suma de la serie infinita de rebotes.
                inline for (&light, again) |*l, a| l.* = l.* * share / (all(1) - @min(a * share, all(0.99)));
                const table: *Table(turns, levels) = @ptrCast(&m.bounces);
                table.put(j * turns + i, light);
            }
        }
    }

    /// Luz que llega por unos rayos, para un sol de intensidad 1. Si no es `final` se supone
    /// que se dispersa por igual en todas direcciones y no se cuentan los rebotes, y se
    /// devuelve además qué parte volvería a dispersarse.
    inline fn gather(m: *const Model, ray: Ray, comptime final: bool) struct { Wide, Wide } {
        const length, const hits = ray.end();
        // El borde de la sombra parte el rayo en dos, y a cada lado la luz es suave.
        const edge = ray.shade();
        const cut = edge < length;
        const half = if (final) 20 else 10;
        const uniform = 1.0 / (4.0 * pi);
        var air_phase = all(uniform);
        var dust_phase = all(uniform);
        if (final) {
            const g = forward;
            const wide = all(1 + g * g) - all(2 * g) * ray.aligned;
            air_phase = all(3.0 / (16.0 * pi)) * (all(1) + ray.aligned * ray.aligned);
            dust_phase = all((1 - g * g) * uniform) / (wide * @sqrt(wide));
        }
        var light: Wide = @splat(all(0));
        var again: Wide = @splat(all(0));
        var through: Wide = @splat(all(1));
        var last = all(0);
        for (1..2 * half + 1) |i| {
            // Pasos cortos al principio, donde el aire es más denso.
            const whole = @as(f32, @floatFromInt(i)) / (2 * half);
            const part = @as(f32, @floatFromInt(if (i > half) i - half else i)) / half;
            const split = if (i > half) edge + all(part * part) * (length - edge) else all(part * part) * edge;
            const next = pick(cut, split, all(whole * whole) * length);
            const step = next - last;
            const p: Place = .at(&ray, (next + last) * all(0.5));
            last = next;
            const here = medium(p.height, m.haze);
            const direct = m.arriving(&p);
            const extra = if (final) m.ambient(&p) else undefined;
            inline for (0..3) |c| {
                const air = all(rayleigh[c]) * here.air;
                const scattered = air + here.dust;
                var source = direct[c] * (air * air_phase + here.dust * dust_phase);
                if (final) source += scattered * extra[c];
                // Integral exacta del tramo si el medio no cambia en él.
                const kept = exp(-here.lost[c] * step);
                const share = through[c] * (all(1) - kept) / @max(here.lost[c], all(1e-12));
                light[c] += source * share;
                again[c] += scattered * share;
                through[c] *= kept;
            }
        }
        if (@reduce(.Or, hits)) {
            const p: Place = .at(&ray, length);
            const direct = m.arriving(&p);
            const lift = pick(hits, @max(p.along / p.radius, all(0)) * all(albedo / pi), all(0));
            inline for (&light, through, direct) |*l, t, d| l.* += t * d * lift;
        }
        return .{ light, again };
    }
};

export fn edilpir_sky_model() usize {
    return @sizeOf(Model) / 4;
}

/// Filas de abajo arriba, con el sol a la izquierda; `trace.zig` describe el reparto.
/// Con `known`, `model` ya sirve para esa bruma y se ahorra casi todo el trabajo. En `sun`
/// queda la parte de la luz del sol que llega al suelo.
export fn edilpir_sky(model: *Model, known: bool, elevation: f32, haze: f32, pool: *tasks.Pool, colors: *Colors, sun: *Rgb) void {
    compute(model, known, elevation, haze, pool, colors, sun);
}

pub const Colors = [size * size]Rgb;

pub fn compute(model: *Model, known: bool, elevation: f32, haze: f32, pool: *tasks.Pool, colors: *Colors, sun: *Rgb) void {
    if (!known) {
        model.haze = std.math.clamp(haze, 0, 20);
        tasks.split(pool, Model.heights, 1, model, Model.depthRow);
        tasks.split(pool, Model.levels, 1, model, Model.bounceRow);
    }
    const angle = std.math.clamp(elevation, -0.1, pi / 2.0);
    const Context = struct { model: *const Model, sun: f32, flat: f32, colors: *[size * size]Rgb };
    const context: Context = .{ .model = model, .sun = @sin(angle), .flat = @cos(angle), .colors = colors };
    tasks.split(pool, size, 1, context, struct {
        fn part(c: Context, _: usize, from: usize, to: usize) void {
            for (from..to) |y| {
                const h = @as(f32, @floatFromInt(y)) / (size - 1);
                const up = h * h;
                var x: usize = 0;
                while (x < size) : (x += lanes) {
                    const half_turn = (ramp + all(@floatFromInt(x))) / all(size - 1);
                    const turn = all(1) - all(2) * half_turn * half_turn; // coseno del giro
                    const aligned = all(up * c.sun) + all(@sqrt(@max(1 - up * up, 0)) * c.flat) * turn;
                    const light, _ = c.model.gather(.from(all(eye), all(up), all(c.sun), aligned), true);
                    inline for (0..lanes) |k| {
                        inline for (0..3) |i| c.colors[y * size + x + k][i] = light[i][k];
                    }
                }
            }
        }
    }.part);
    const ray: Ray = .from(all(eye), all(1), all(context.sun), all(context.sun));
    const light = model.arriving(&.at(&ray, all(0)));
    for (sun, light) |*s, l| s.* = l[0];
}

test "la exponencial rápida" {
    var x: f32 = 0;
    while (x > -86) : (x -= 0.0137) {
        const e = @exp(x);
        try std.testing.expectApproxEqRel(e, exp(all(x))[3], 1e-6);
    }
    try std.testing.expect(exp(all(-1e30))[0] < 1e-37);
}
