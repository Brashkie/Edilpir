//! Prepara la luz de la vista de materiales: resume el cielo en tablas pequeñas, busca los
//! objetos que dan luz y coloca la cámara que mira desde el sol. `lit.zig` la usa.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const stage = @import("stage.zig");
const looks = @import("look.zig");
const Daylight = @import("daylight.zig").Daylight;
const World = @import("scene.zig").World;

const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const around = stage.around;

const Glow = struct {
    shown: stage.Glow,
    pool: *tasks.Pool,
    daylight: Daylight = .{},
    /// Para qué sol y cielo valen las tablas.
    known: ?[6]f32 = null,
    soft: [around * around]P = undefined,
    shine: [stage.shines][around * around]P = undefined,

    fn of(shown: *stage.Glow) *Glow {
        return @fieldParentPtr("shown", shown);
    }

    fn update(g: *Glow, world: *const World) void {
        const key = [6]f32{ world.sun[0], world.sun[1], world.sun[2], world.sky_strength, @floatFromInt(world.sky), world.haze };
        if (g.known) |old| if (std.mem.eql(f32, &old, &key)) return;
        g.known = key;
        g.shown.light = g.daylight.update(g.pool, world);
        g.shown.table = g.daylight.table();
        g.shown.soft = &g.soft;
        g.shown.shine = &g.shine;
        tasks.split(g.pool, around, 1, g, struct {
            fn part(own: *Glow, _: usize, from: usize, to: usize) void {
                for (from..to) |y| for (0..around) |x| own.sum(x, y);
            }
        }.part);
    }

    /// Lo que llega de cada dirección a una superficie que mira hacia `n`.
    fn sum(g: *Glow, x: usize, y: usize) void {
        const last: f32 = around - 1;
        const n = stage.fold(@as(f32, @floatFromInt(x)) / last, @as(f32, @floatFromInt(y)) / last);
        const side = m.normalize(m.cross(n, if (@abs(n[1]) < 0.9) V{ 0, 1, 0 } else V{ 1, 0, 0 }));
        const other = m.cross(n, side);
        const at = y * around + x;
        const count = 96;
        for (0..stage.shines + 1) |level| {
            const soft = level == stage.shines;
            const rough = @as(f32, @floatFromInt(level)) / (stage.shines - 1);
            const alpha = @max(rough * rough, 1e-3);
            var total = splat(0);
            var weight: f32 = 0;
            for (0..count) |i| {
                // Puntos repartidos por igual: con el ángulo áureo no se alinean.
                const u = (@as(f32, @floatFromInt(i)) + 0.5) / count;
                const turn = @as(f32, @floatFromInt(i)) * 2.39996323;
                var d: V = undefined;
                var share: f32 = 1;
                if (soft) {
                    const r = @sqrt(u);
                    d = side * splat(r * @cos(turn)) + other * splat(r * @sin(turn)) + n * splat(@sqrt(1 - u));
                } else {
                    // Las microfacetas que se ven de frente.
                    const c = @sqrt((1 - u) / (1 + (alpha * alpha - 1) * u));
                    const s = @sqrt(@max(1 - c * c, 0));
                    const h = side * splat(s * @cos(turn)) + other * splat(s * @sin(turn)) + n * splat(c);
                    d = h * splat(2 * c) - n;
                    share = @max(dot(d, n), 0);
                }
                total += stage.sky(&g.shown.light, g.shown.table, m.normalize(d)) * splat(share);
                weight += share;
            }
            const mean = total * splat(1 / @max(weight, 1e-6));
            if (soft) g.soft[at] = mean else g.shine[level][at] = mean;
        }
    }

    /// Los objetos que más luz dan, como bolas.
    fn bulbs(g: *Glow, shapes: []const looks.Shape, eye: V) void {
        g.shown.bulb_count = 0;
        var powers: [stage.most_bulbs]f32 = @splat(0);
        for (shapes) |*s| {
            if (!(s.emission > 0) or s.triangle_count == 0) continue;
            const center, const radius = sphere(s);
            const light = @as(V, s.average) * splat(s.emission);
            const away = center - eye;
            // Lo que alumbra, y algo menos si queda lejos de quien mira.
            const power = dot(light, .{ 0.2126, 0.7152, 0.0722 }) * radius * radius / (1 + dot(away, away) * 1e-3);
            var i: usize = g.shown.bulb_count;
            if (i == powers.len) {
                i -= 1;
                if (!(power > powers[i])) continue;
            } else g.shown.bulb_count += 1;
            while (i > 0 and powers[i - 1] < power) : (i -= 1) {
                powers[i] = powers[i - 1];
                g.shown.bulbs[i] = g.shown.bulbs[i - 1];
            }
            powers[i] = power;
            g.shown.bulbs[i] = .{ .at = center, .radius = radius, .light = light };
        }
    }

    /// Coloca la cámara del sol de modo que abarque la escena. Lo que es muchísimo mayor que
    /// lo demás, como un suelo, recibe sombras pero no cuenta para el tamaño.
    fn aim(g: *Glow, shapes: []const looks.Shape, size: u32, out: *Sun) bool {
        g.shown.shade_size = 0;
        const light = &g.shown.light;
        if (light.sun[0] + light.sun[1] + light.sun[2] <= 0) return false;
        var sizes: [256]f32 = undefined;
        var count: usize = 0;
        // Con muchos objetos basta una muestra repartida.
        const step = @max(shapes.len / sizes.len, 1);
        var i: usize = 0;
        while (i < shapes.len and count < sizes.len) : (i += step) {
            if (shapes[i].triangle_count == 0) continue;
            sizes[count] = sphere(&shapes[i])[1];
            count += 1;
        }
        if (count == 0) return false;
        std.mem.sort(f32, sizes[0..count], {}, std.sort.asc(f32));
        const limit = sizes[count / 2] * 12;
        const d: V = light.sun_direction;
        const right = m.normalize(m.cross(if (@abs(d[1]) < 0.99) V{ 0, 1, 0 } else V{ 0, 0, 1 }, d));
        const up = m.cross(d, right);
        var low = splat(std.math.inf(f32));
        var high = splat(-std.math.inf(f32));
        for (shapes) |*s| {
            if (s.triangle_count == 0) continue;
            const center, const radius = sphere(s);
            const own = V{ dot(center, right), dot(center, up), dot(center, d) };
            if (radius <= limit) {
                low = @min(low, own - splat(radius));
                high = @max(high, own + splat(radius));
            }
        }
        if (!(high[0] >= low[0])) return false;
        const middle = (low + high) * splat(0.5);
        const half = @max(@max(high[0] - low[0], high[1] - low[1]) * 0.5, 1e-3) * 1.02;
        // Casi sin perspectiva: desde muy lejos y con un ángulo muy pequeño.
        const tangent: f32 = 0.01;
        const distance = half / tangent;
        const eye = right * splat(middle[0]) + up * splat(middle[1]) + d * splat(high[2] + distance);
        out.* = .{ .eye = eye, .right = right, .up = up, .forward = -d, .tan_half_fov = tangent, .near = distance * 0.5 };
        g.shown.sun_eye = eye;
        g.shown.sun_right = right * splat(1 / tangent);
        g.shown.sun_up = up * splat(1 / tangent);
        g.shown.sun_near = out.near;
        g.shown.grain = 2 * half / @as(f32, @floatFromInt(size));
        return true;
    }
};

/// El centro y el radio de un objeto en el mundo.
fn sphere(s: *const looks.Shape) struct { V, f32 } {
    const half = (@as(V, s.high) - @as(V, s.low)) * splat(0.5);
    const center = m.point(&s.transform, @as(V, s.low) + half);
    var square: f32 = 0;
    for (s.transform[0..3], 0..) |axis, i| square += dot(axis, axis) * half[i] * half[i];
    return .{ center, @sqrt(square) };
}

/// La cámara desde la que se hace el mapa de sombras.
const Sun = extern struct { eye: P, right: P, up: P, forward: P, tan_half_fov: f32, near: f32 };

export fn edilpir_glow_open(pool: *tasks.Pool) *stage.Glow {
    const g = memory.create(Glow);
    g.* = .{ .shown = std.mem.zeroInit(stage.Glow, .{ .soft = &g.soft, .shine = &g.shine }), .pool = pool };
    return &g.shown;
}

export fn edilpir_glow_close(shown: *stage.Glow) void {
    const g = Glow.of(shown);
    g.daylight.free();
    memory.a.destroy(g);
}

/// Pone al día la luz. Devuelve si hace falta un mapa de sombras, y en `sun`, desde dónde.
export fn edilpir_glow_update(shown: *stage.Glow, world: *const World, shapes: [*]const looks.Shape, count: usize, eye: *const P, size: u32, sun: *Sun) bool {
    const g = Glow.of(shown);
    g.update(world);
    g.bulbs(shapes[0..count], eye.*);
    return g.aim(shapes[0..count], size, sun);
}

/// Qué cuadros del mapa de sombras hay que rehacer al pasar de unos objetos a otros con el
/// mismo sol, y en `keep`, qué objetos dan en alguno. Falso si no hay ninguno.
export fn edilpir_glow_stale(sun: *const Sun, size: u32, old: [*]const looks.Shape, old_count: usize, new: [*]const looks.Shape, count: usize, tiles: [*]u8, keep: [*]u8) bool {
    const side = size / looks.tile_size;
    @memset(tiles[0 .. side * side], 0);
    var any = false;
    for (0..@max(old_count, count)) |i| {
        if (i < old_count and i < count and same(&old[i], &new[i])) continue;
        any = true;
        // De donde se ha ido y adonde ha llegado.
        if (i < old_count) mark(tiles, side, over(sun, side, &old[i]));
        if (i < count) mark(tiles, side, over(sun, side, &new[i]));
    }
    if (any) for (new[0..count], keep[0..count]) |*s, *k| {
        const box = over(sun, side, s);
        k.* = 0;
        for (box[1]..box[3]) |y| for (tiles[y * side + box[0] .. y * side + box[2]]) |t| {
            k.* |= t;
        };
    };
    return any;
}

fn same(s: *const looks.Shape, t: *const looks.Shape) bool {
    return s.positions == t.positions and s.triangle_count == t.triangle_count and std.meta.eql(s.transform, t.transform);
}

fn mark(tiles: [*]u8, side: usize, box: [4]usize) void {
    for (box[1]..box[3]) |y| @memset(tiles[y * side + box[0] .. y * side + box[2]], 1);
}

/// Los cuadros del mapa que puede tocar un objeto: desde qué columna y fila, y hasta cuáles.
fn over(sun: *const Sun, side: usize, s: *const looks.Shape) [4]usize {
    const half = (@as(V, s.high) - @as(V, s.low)) * splat(0.5);
    const center = m.point(&s.transform, @as(V, s.low) + half) - @as(V, sun.eye);
    const count: f32 = @floatFromInt(side);
    var box: [4]usize = undefined;
    const Reach = struct {
        fn along(t: *const m.Affine, h: V, way: V) f32 {
            return @abs(dot(t[0], way)) * h[0] + @abs(dot(t[1], way)) * h[1] + @abs(dot(t[2], way)) * h[2];
        }
    };
    const near = dot(center, sun.forward) - Reach.along(&s.transform, half, sun.forward);
    // Tan cerca del ojo no se sabe cuánto ocupa.
    if (!(near > sun.near)) return .{ 0, 0, side, side };
    for ([2]V{ sun.right, -@as(V, sun.up) }, 0..) |way, i| {
        const middle = dot(center, way);
        const reach = Reach.along(&s.transform, half, way);
        const scale = 0.5 * count / (near * sun.tan_half_fov);
        const far = 0.5 * count / ((near + 2 * Reach.along(&s.transform, half, sun.forward)) * sun.tan_half_fov);
        const low = middle - reach;
        const high = middle + reach;
        // Lo más a un lado que puede caer, esté cerca o lejos, y un píxel de más.
        const from = @min(low * scale, low * far) + count * 0.5 - 0.05;
        const to = @max(high * scale, high * far) + count * 0.5 + 0.05;
        box[i] = @intFromFloat(std.math.clamp(@floor(from), 0, count));
        box[i + 2] = @max(box[i], @as(usize, @intFromFloat(std.math.clamp(@ceil(to), 0, count))));
    }
    return box;
}

/// El mapa de sombras ya está hecho.
export fn edilpir_glow_shade(shown: *stage.Glow, shades: [*]const f32, size: u32) void {
    shown.shades = shades;
    shown.shade_size = size;
}
