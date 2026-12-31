//! Ilumina lo que `raster.zig` ha dejado a la vista en cada píxel. El coste depende del tamaño
//! de la imagen y no de los triángulos que tenga la escena.
//!
//! Hay tres maneras de verla: la de trabajo, con luces de estudio que siguen a la cámara; la
//! de materiales, que imita al render con el sol, el cielo, sombras, reflejos y cristal; y la
//! de alambre. Lo que se elige al azar cambia con `pass`: dibujando varias veces la misma
//! vista y haciendo la media, se quedan suaves los bordes, las sombras y los rincones.

const std = @import("std");
const m = @import("math.zig");
const looks = @import("look.zig");
const stage = @import("stage.zig");
const shader = @import("shader.zig");
const trace = @import("trace.zig");
const backdrop = @import("backdrop.zig").backdrop;
const Cover = looks.Cover;
const Shape = looks.Shape;
const Glow = stage.Glow;
const Surface = trace.Surface;

const V = m.V;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const mix = shader.mix;

const highlight = V{ 1.0, 0.36, 0.04 };

/// Ocho muestras a la vez.
const F = @Vector(8, f32);
const I = @Vector(8, u32);

inline fn all(x: f32) F {
    return @splat(x);
}

inline fn both(a: @Vector(8, bool), b: @Vector(8, bool)) @Vector(8, bool) {
    return @select(bool, a, b, @as(@Vector(8, bool), @splat(false)));
}

/// Las ocho direcciones, y lo que se adelanta cada una para que no vayan a la par.
const rose: [3]F = found: {
    var out: [3][8]f32 = undefined;
    for (0..8) |i| {
        const angle = @as(f32, i) * std.math.tau / 8.0;
        out[0][i] = @cos(angle);
        out[1][i] = @sin(angle);
        out[2][i] = @as(f32, i % 4) * 0.37 + @as(f32, i / 4) * 0.19;
    }
    break :found .{ out[0], out[1], out[2] };
};

/// Ocho puntos bien repartidos en un círculo, como las pipas de un girasol.
const sunflower: [2]F = found: {
    var out: [2][8]f32 = undefined;
    for (0..8) |i| {
        const angle = @as(f32, i) * 0.38196601 * std.math.tau;
        const r = @sqrt((@as(f32, i) + 0.5) / 8.0);
        out[0][i] = r * @cos(angle);
        out[1][i] = r * @sin(angle);
    }
    break :found .{ out[0], out[1] };
};

/// Un triángulo de la escena, listo para saber qué hay en cualquiera de sus puntos. Los
/// píxeles vecinos suelen ser del mismo.
const Face = struct {
    ref: u32 = 0,
    shape: *const Shape = undefined,
    index: u32 = 0,
    number: usize = 0,
    /// En el mundo: una esquina, la normal, y la base que da las coordenadas de un punto.
    a: V = undefined,
    ng: V = undefined,
    da: V = undefined,
    db: V = undefined,
    /// En el objeto.
    local: [3]V = undefined,
    flat: V = undefined,
    /// Las normales de sus esquinas en el mundo, si se ve suave.
    corners: ?[3]V = null,
    /// Las mismas en el objeto, y lo que las lleva al mundo.
    own: [3]V = undefined,
    turn: [3]V = undefined,
    /// Cuánto del dibujo pasa por cada unidad del mundo.
    density: f32 = 0,

    fn load(f: *Face, c: *const Cover, ref: u32) void {
        if (f.ref == ref) return;
        f.ref = ref;
        const global: usize = ref - 1;
        var low: usize = 0;
        var high = c.visible_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (c.visible[middle].first_triangle <= global) low = middle + 1 else high = middle;
        }
        const own = c.visible[low - 1];
        const s = &c.shapes[own.index];
        f.shape = s;
        f.index = own.index;
        f.number = global - own.first_triangle;
        const t = s.triangles[f.number];
        var world: [3]V = undefined;
        for (&f.local, &world, t) |*l, *w, v| {
            l.* = s.positions[v];
            w.* = m.point(&s.transform, l.*);
        }
        const e1 = world[1] - world[0];
        const e2 = world[2] - world[0];
        const n = cross(e1, e2);
        const square = dot(n, n);
        const scale = if (square > 0) 1 / square else 0;
        f.a = world[0];
        f.ng = n * splat(@sqrt(scale));
        f.da = cross(e2, n) * splat(scale);
        f.db = cross(n, e1) * splat(scale);
        f.flat = cross(f.local[1] - f.local[0], f.local[2] - f.local[0]);
        f.corners = null;
        const x: V = s.transform[0];
        const y: V = s.transform[1];
        const z: V = s.transform[2];
        // Cofactores: llevan normales al mundo sin invertir nada.
        f.turn = .{ cross(y, z), cross(z, x), cross(x, y) };
        const side = splat(if (dot(x, f.turn[0]) < 0) -1 else 1);
        for (&f.turn) |*way| way.* *= side;
        if (s.normals) |normals| {
            const flat = m.normalize(f.flat);
            var out: [3]V = undefined;
            for (&out, &f.own, t) |*o, *kept, v| {
                const smooth: V = normals[v];
                // Donde hace esquina no se suaviza, como en el render.
                kept.* = if (dot(smooth, flat) > trace.crease) smooth else flat;
                o.* = f.toWorld(kept.*);
            }
            f.corners = out;
        }
        f.density = 0;
        if (s.painted) {
            const wide = @sqrt(@sqrt(square));
            if (s.look.mapped != 0) {
                if (s.uvs) |uvs| {
                    const q = uvs[f.number];
                    const area = @abs((q[1][0] - q[0][0]) * (q[2][1] - q[0][1]) - (q[1][1] - q[0][1]) * (q[2][0] - q[0][0]));
                    f.density = if (wide > 0) @sqrt(area) / wide else 0;
                }
            } else f.density = if (wide > 0) @sqrt(m.length(f.flat)) / wide else 0;
        }
    }

    inline fn toWorld(f: *const Face, n: V) V {
        return m.normalize(f.turn[0] * splat(n[0]) + f.turn[1] * splat(n[1]) + f.turn[2] * splat(n[2]));
    }

    /// Un punto, y la normal que se ve en él, en el objeto.
    fn at(f: *const Face, k: [3]f32) V {
        return f.local[0] * splat(k[0]) + f.local[1] * splat(k[1]) + f.local[2] * splat(k[2]);
    }
    fn normal(f: *const Face, k: [3]f32) V {
        if (f.corners == null) return m.normalize(f.flat);
        return m.normalize(f.own[0] * splat(k[0]) + f.own[1] * splat(k[1]) + f.own[2] * splat(k[2]));
    }

    fn sides(f: *const Face) trace.Corners {
        const uvs = if (f.shape.uvs) |all_uvs| &all_uvs[f.number] else null;
        return .{ .v0 = f.local[0], .e1 = f.local[1] - f.local[0], .e2 = f.local[2] - f.local[0], .uvs = uvs };
    }

    /// Las coordenadas de un punto del triángulo.
    inline fn place(f: *const Face, p: V) [3]f32 {
        const u = std.math.clamp(dot(p - f.a, f.da), 0, 1);
        const v = std.math.clamp(dot(p - f.a, f.db), 0, 1 - u);
        return .{ 1 - u - v, u, v };
    }
};

/// Un punto de la escena y de qué está hecho.
const Hit = struct {
    p: V,
    /// Vueltas hacia quien mira: la de la cara y la que se ve.
    ng: V,
    n: V,
    color: V,
    roughness: f32,
    metallic: f32,
    glow: f32,
    glass: f32,
};

const Painter = struct {
    c: *const Cover,
    /// Direcciones de la pantalla, sin su tamaño, y lo que mide un píxel a distancia 1.
    right: V,
    up: V,
    ahead: V,
    pixel: f32,
    /// El último triángulo de cada clase: el que se ve, el de cristal, y con el que se da al
    /// seguir un reflejo.
    faces: [3]Face = @splat(.{}),
    /// El último píxel de la fila del que se calcularon los rincones, para `corners`.
    last: struct { x: usize = none, w: f32 = 0, n: V = splat(0), free: f32 = 0 } = .{},

    /// Ningún píxel.
    const none = std.math.maxInt(u32);

    fn init(c: *const Cover) Painter {
        const pixel = m.length(c.across);
        const middle = @as(V, c.corner) + @as(V, c.across) * splat(real(c.width) * 0.5 - 0.5) + @as(V, c.down) * splat(real(c.height) * 0.5 - 0.5);
        return .{ .c = c, .right = m.normalize(c.across), .up = -m.normalize(c.down), .ahead = m.normalize(middle), .pixel = pixel };
    }

    /// El rayo de un sitio de la imagen, que avanza 1 en profundidad.
    inline fn ray(b: *const Painter, x: f32, y: f32) V {
        return @as(V, b.c.corner) + @as(V, b.c.across) * splat(x) + @as(V, b.c.down) * splat(y);
    }

    /// Una normal vuelta hacia el lado de la cara. Lo que quedaría de espaldas se endereza lo
    /// justo.
    inline fn upright(n: V, ng: V, d: V) V {
        const toward = if (dot(n, ng) < 0) -n else n;
        const back = dot(toward, d) / m.length(d) + 0.02;
        return if (back > 0) m.normalize(toward - d * splat(back / m.length(d))) else toward;
    }

    /// Lo que hay en el triángulo de `f` al mirar desde `d`, a distancia `w`.
    fn hit(b: *Painter, f: *const Face, p: V, d: V, w: f32) Hit {
        const s = f.shape;
        const at = f.place(p);
        const behind = dot(f.ng, d) > 0;
        const ng = if (behind) -f.ng else f.ng;
        var n = ng;
        if (f.corners) |k| {
            n = upright(m.normalize(k[0] * splat(at[0]) + k[1] * splat(at[1]) + k[2] * splat(at[2])), ng, d);
        }
        var shade: shader.Shade = .{ .color = s.color, .roughness = s.roughness, .metallic = s.metallic, .glass = s.glass };
        if (s.painted) {
            const look = &s.look;
            const cosine = @max(@abs(dot(f.ng, d)) / m.length(d), 0.05);
            const nodes = look.count != 0;
            const footprint = w * b.pixel * f.density / @sqrt(cosine) * (if (nodes) 1 else @abs(look.scale));
            var level: usize = 0;
            if (look.pattern == looks.pattern_image) {
                const size = @as(f32, @floatFromInt(@max(look.width, look.height))) * (if (nodes) @abs(look.scale) else 1);
                const finer = @log2(footprint * size) + 0.3;
                level = if (finer > 0) @intFromFloat(@min(finer, 32)) else 0;
            }
            var q = f.local[0] * splat(at[0]) + f.local[1] * splat(at[1]) + f.local[2] * splat(at[2]);
            var facing = f.flat;
            if (look.mapped != 0) if (s.uvs) |uvs| {
                const c = uvs[f.number];
                q = .{ c[0][0] * at[0] + c[1][0] * at[1] + c[2][0] * at[2], c[0][1] * at[0] + c[1][1] * at[1] + c[2][1] * at[2], 0 };
                facing = .{ 0, 0, 1 };
            };
            const own = s.at(level);
            const point: shader.Point = .{ .q = q, .n = facing, .facing = @abs(dot(n, d)) / m.length(d) };
            shade = shader.shade(&own, point, shade);
            if (look.masks.relief != 0 and b.c.lit.style == .material) {
                // Más lejos no se distinguen los detalles, y así tampoco bailan.
                const step = @max(w * m.length(d) * 5e-4, 1e-4);
                n = upright(f.toWorld(trace.raised(&own, &f.sides(), f.at(at), f.normal(at), point, step)), ng, d);
            }
            if (nodes or look.pattern != 0 and look.pattern != looks.pattern_image) {
                // Lo que es demasiado fino para verse queda en su color medio.
                const fade = ((if (nodes) footprint * look.fine else footprint) - 0.4) / 0.8;
                if (!(fade <= 0)) shade.color = mix(shade.color, s.average, if (fade < 1) fade else 1);
            }
        }
        if (b.c.lit.style == .material and (s.relief.texels != null or s.rough_map.texels != null or s.metal_map.texels != null)) {
            const spot = trace.Spot.init(&s.look, &f.sides(), at[1], at[2], f.at(at), f.normal(at));
            if (s.rough_map.texels != null) shade.roughness *= spot.read(&s.rough_map)[1];
            if (s.metal_map.texels != null) shade.metallic *= spot.read(&s.metal_map)[2];
            if (s.relief.texels != null) n = upright(f.toWorld(spot.bent(&s.relief, s.relief_strength)), ng, d);
        }
        if (f.number < s.highlighted_count and s.highlighted[f.number] != 0) shade.color = mix(shade.color, highlight, 0.65);
        return .{
            .p = p,
            .ng = ng,
            .n = n,
            .color = shade.color,
            .roughness = shade.roughness,
            .metallic = shade.metallic,
            .glow = s.emission * shade.glow,
            .glass = shade.glass * (1 - shade.metallic),
        };
    }

    // ----------------------------------------------------------- lo cercano

    /// Qué parte del entorno ve un punto: menos en los rincones. Mira lo que hay alrededor en
    /// la propia imagen, hasta `reach` partes de su altura.
    fn open(b: *const Painter, h: *const Hit, x: usize, y: usize, w: f32, reach: f32, noise: f32) f32 {
        const c = b.c;
        const pixels = @max(reach * real(c.height), 4);
        const far = pixels * b.pixel * w;
        const inverse = all(1 / (far * far));
        // Moviéndose no se distingue si se ha mirado más.
        const steps: usize = if (c.lit.pass == 0) 3 else 4;
        // Ocho direcciones a la vez, giradas al azar.
        const turn = noise * (std.math.tau / 8.0);
        const cosine = @cos(turn);
        const sine = @sin(turn);
        const dx = rose[0] * all(cosine) - rose[1] * all(sine);
        const dy = rose[0] * all(sine) + rose[1] * all(cosine);
        const right = all(real(c.width - 1));
        const bottom = all(real(c.height - 1));
        const from = h.p + h.ng * splat(b.pixel * w * 0.5) - @as(V, c.eye);
        var most: F = all(0);
        for (0..steps) |k| {
            const part = (@as(F, @splat(real(k) + 0.35)) + all(0.65) * fract(all(noise * 7.13) + rose[2])) * all(1.0 / real(steps));
            const r = @max(part * part * all(pixels), all(1.5 + real(k)));
            const px = all(real(x)) + dx * r;
            const py = all(real(y)) + dy * r;
            const good = both(both(px >= all(0), py >= all(0)), both(px <= right, py <= bottom));
            const sx: I = @intFromFloat(@select(f32, good, px, all(0)) + all(0.5));
            const sy: I = @intFromFloat(@select(f32, good, py, all(0)) + all(0.5));
            const at = sy * @as(I, @splat(@intCast(c.width))) + sx;
            var depth: [8]f32 = undefined;
            for (&depth, @as([8]u32, at)) |*z, i| z.* = c.depth[0][i];
            const z: F = depth;
            const some = both(good, z > all(0));
            const away = all(c.near) / @select(f32, some, z, all(1));
            const fx: F = @floatFromInt(sx);
            const fy: F = @floatFromInt(sy);
            var square: F = all(0);
            var along: F = all(0);
            inline for (0..3) |axis| {
                const v = (all(c.corner[axis]) + all(c.across[axis]) * fx + all(c.down[axis]) * fy) * away - all(from[axis]);
                square += v * v;
                along += v * all(h.n[axis]);
            }
            const near = all(1) - square * inverse;
            const dark = (along / @sqrt(@max(square, all(1e-20))) - all(0.08)) * near;
            most = @max(most, @select(f32, both(some, near > all(0)), dark, all(0)));
        }
        return @max(1 - @reduce(.Add, most) / 8 * 1.35, 0);
    }

    /// Como `open`. En la primera pasada, que es la única mientras la vista se mueve, cada dos
    /// píxeles calculados de la misma superficie comparten la cuenta.
    fn corners(b: *Painter, h: *const Hit, x: usize, y: usize, w: f32, reach: f32, noise: f32) f32 {
        const last = &b.last;
        if (b.c.lit.pass == 0 and last.x + 2 == x and @abs(w - last.w) < 0.01 * w and dot(h.n, last.n) > 0.97) {
            last.x = none;
            return last.free;
        }
        const free = b.open(h, x, y, w, reach, noise);
        last.* = .{ .x = x, .w = w, .n = h.n, .free = free };
        return free;
    }

    /// Qué parte del sol se ve desde un punto. La sombra se va difuminando según se aleja de lo
    /// que la hace, como la de verdad.
    fn sunlit(_: *const Painter, g: *const Glow, h: *const Hit, noise: f32) f32 {
        const shades = g.shades orelse return 1;
        if (g.shade_size == 0) return 1;
        const facing = dot(h.ng, @as(V, g.light.sun_direction));
        const slant = @min(1.5 * @sqrt(@max(1 - facing * facing, 0)) / @max(facing, 0.05), 6) + 1;
        const from = h.p + h.ng * splat(g.grain * 1.2) - @as(V, g.sun_eye);
        const forward = -@as(V, g.light.sun_direction);
        const w = dot(from, forward);
        const size: f32 = @floatFromInt(g.shade_size);
        const cx = (0.5 + 0.5 * dot(from, g.sun_right) / w) * size;
        const cy = (0.5 - 0.5 * dot(from, g.sun_up) / w) * size;
        if (!(cx > 2 and cy > 2 and cx < size - 3 and cy < size - 3)) return 1;
        const limit = g.sun_near / (w - g.grain * slant);
        // Lo ancho que se ve el sol, en radianes: algo más que en el render, para que se note.
        const wide = 0.025;
        const search = 10.0;
        // Si alrededor solo hay planos que no tapan el sol, bastan cuatro cuadros.
        const across = (g.shade_size + looks.block - 1) / looks.block;
        const planes = shades + @as(usize, g.shade_size) * g.shade_size;
        const last_place = size - 1;
        var most: f32 = 0;
        for ([2]f32{ cy - search, cy + search }) |py| for ([2]f32{ cx - search, cx + search }) |px| {
            const bx = @as(usize, @intFromFloat(std.math.clamp(px, 0, last_place))) / looks.block;
            const by = @as(usize, @intFromFloat(std.math.clamp(py, 0, last_place))) / looks.block;
            const plane = planes[(by * across + bx) * 3 ..][0..3];
            const z = plane[0] + (cx - 0.5 - real(bx * looks.block)) * plane[1] + (cy - 0.5 - real(by * looks.block)) * plane[2];
            // Si hay algo más que un plano, no es un número.
            most = if (z >= 0) @max(most, z) else std.math.inf(f32);
        };
        if (most <= limit) return 1;
        const turn = noise * std.math.tau;
        const cosine = all(@cos(turn));
        const sine = all(@sin(turn));
        const Map = struct {
            shades: [*]const f32,
            size: u32,
            x: F,
            y: F,

            fn at(map: @This(), dx: F, dy: F, r: F) F {
                const last = all(real(map.size - 1));
                const sx: I = @intFromFloat(@min(@max(map.x + dx * r, all(0)), last));
                const sy: I = @intFromFloat(@min(@max(map.y + dy * r, all(0)), last));
                var out: [8]f32 = undefined;
                for (&out, @as([8]u32, sy * @as(I, @splat(map.size)) + sx)) |*z, i| z.* = map.shades[i];
                return out;
            }
        };
        const map: Map = .{ .shades = shades, .size = g.shade_size, .x = all(cx), .y = all(cy) };
        const dx = sunflower[0] * cosine - sunflower[1] * sine;
        const dy = sunflower[0] * sine + sunflower[1] * cosine;
        const found = map.at(dx, dy, all(search));
        const hides = found > all(limit);
        const blockers: f32 = @floatFromInt(@popCount(@as(u8, @bitCast(hides))));
        if (blockers == 0) return 1;
        const sum = @reduce(.Add, @select(f32, hides, all(g.sun_near) / @max(found, all(1e-30)), all(0)));
        const spread = std.math.clamp((w - sum / blockers) * wide / g.grain, 0.8, search * 2.5);
        if (blockers == 8 and spread < search * 0.5) return 0;
        // Otro giro: si no, se verían las mismas ocho.
        const again = map.at(dx * all(0.6) - dy * all(0.8), dx * all(0.8) + dy * all(0.6), all(spread));
        return 1 - @as(f32, @floatFromInt(@popCount(@as(u8, @bitCast(again > all(limit)))))) / 8;
    }

    /// Sigue un rayo por la imagen. Devuelve con qué da, si se ve en ella, y cuánto fiarse.
    fn follow(b: *Painter, from: V, d: V, start: f32, noise: f32) ?struct { hit: Hit, trust: f32 } {
        const c = b.c;
        const forward = b.ahead;
        const eye: V = c.eye;
        const w0 = dot(from - eye, forward);
        const slope = dot(d, forward);
        const right: f32 = @floatFromInt(c.width);
        const bottom: f32 = @floatFromInt(c.height);
        const down = -b.up;
        const inverse = 1 / b.pixel;
        // Avanza cada vez más deprisa: cerca hace falta más cuidado.
        var last: f32 = 0;
        var t = start * (0.6 + 0.8 * noise);
        for (0..22) |_| {
            const w = w0 + slope * t;
            if (w <= c.near) return null;
            const q = from + d * splat(t) - eye;
            const x = dot(q, b.right) / w * inverse + right * 0.5;
            const y = dot(q, down) / w * inverse + bottom * 0.5;
            if (!(x >= 0 and y >= 0 and x < right and y < bottom)) return null;
            const z = c.depth[0][@as(usize, @intFromFloat(y)) * c.width + @as(usize, @intFromFloat(x))];
            if (z > 0) {
                const wide = c.near / z;
                const thick = (t - last) * (1 + @abs(slope)) + wide * 0.01;
                if (w > wide and w - wide < thick) {
                    // Afina entre el último paso y este.
                    var low = last;
                    var high = t;
                    for (0..5) |_| {
                        const middle = (low + high) * 0.5;
                        const e = b.land(from + d * splat(middle)) orelse break;
                        if (e.w > c.near / @max(c.depth[0][e.i], 1e-30)) high = middle else low = middle;
                    }
                    const e = b.land(from + d * splat(high)) orelse return null;
                    const ref = c.refs[0][e.i];
                    if (ref == 0) return null;
                    const f = &b.faces[2];
                    f.load(c, ref);
                    // Por detrás no se sabe qué hay.
                    if (dot(f.ng, d) > 0 and f.shape.glass == 0 and dot(f.ng, eye - f.a) > 0) return null;
                    const own = c.near / c.depth[0][e.i];
                    const ex: f32 = @floatFromInt(e.i % c.width);
                    const ey: f32 = @floatFromInt(e.i / c.width);
                    const way = b.ray(ex, ey);
                    const border = @min(@min(x, right - x) / (right * 0.08), @min(y, bottom - y) / (bottom * 0.08));
                    return .{ .hit = b.hit(f, eye + way * splat(own), way, own), .trust = std.math.clamp(border, 0, 1) };
                }
            }
            last = t;
            t = t * 1.35 + start * 0.5;
        }
        return null;
    }

    inline fn land(b: *const Painter, p: V) ?struct { i: usize, w: f32 } {
        const c = b.c;
        const q = p - @as(V, c.eye);
        const w = dot(q, b.ahead);
        if (w <= c.near) return null;
        const right: f32 = @floatFromInt(c.width);
        const bottom: f32 = @floatFromInt(c.height);
        const x = dot(q, b.right) / (w * b.pixel) + right * 0.5;
        const y = -dot(q, b.up) / (w * b.pixel) + bottom * 0.5;
        if (!(x >= 0 and y >= 0 and x < right and y < bottom)) return null;
        return .{ .i = @as(usize, @intFromFloat(y)) * c.width + @as(usize, @intFromFloat(x)), .w = w };
    }

    // ------------------------------------------------------------ materiales

    /// Lo que se ve en un punto sin seguir más reflejos.
    fn simple(b: *const Painter, g: *const Glow, h: *const Hit, d: V, noise: f32) V {
        const facing = dot(h.n, @as(V, g.light.sun_direction));
        var light = stage.gather(g.soft, h.n);
        if (facing > 0) light += @as(V, g.light.sun) * splat(facing / std.math.pi * b.sunlit(g, h, noise));
        var out = h.color * light * splat((1 - h.metallic) * (1 - h.glass));
        const mirror = h.metallic + h.glass;
        if (mirror > 0) out += h.color * shiny(g, reflect(d, h.n), @max(h.roughness, 0.3)) * splat(mirror);
        return out + h.color * splat(h.glow);
    }

    /// Lo que refleja el cielo una superficie más o menos lisa.
    fn shiny(g: *const Glow, d: V, roughness: f32) V {
        if (roughness < 0.12) return stage.sky(&g.light, g.table, d);
        const x = std.math.clamp(roughness, 0, 1) * (stage.shines - 1);
        const i: usize = @min(@as(usize, @intFromFloat(x)), stage.shines - 2);
        return mix(stage.gather(&g.shine[i], d), stage.gather(&g.shine[i + 1], d), x - @as(f32, @floatFromInt(i)));
    }

    fn material(b: *Painter, g: *const Glow, h: *const Hit, d: V, x: usize, y: usize, w: f32, noise: f32) V {
        const c = b.c;
        const back = -d;
        const frame = trace.Frame.init(h.n);
        var wo = frame.toLocal(back);
        wo[2] = @max(wo[2], 1e-3);
        const surface = Surface.init(h.roughness, h.metallic, h.color, wo[2]);
        const free = if (c.lit.creases) b.corners(h, x, y, w, 0.14, noise) else 1;
        // En un material claro la luz rebota y los rincones se oscurecen menos.
        const soft = splat(free) + (splat(1) - splat(free)) * h.color * splat(0.45 * free);
        var out = h.color * splat(h.glow);
        const sun: V = g.light.sun_direction;
        if (dot(sun, h.ng) > 0 and dot(sun, h.n) > 0) {
            const f = surface.eval(wo, frame.toLocal(sun));
            out += f * @as(V, g.light.sun) * splat(b.sunlit(g, h, noise));
        }
        const kept = splat(1) - surface.f0 * splat(0.9);
        out += surface.diffuse * kept * stage.gather(g.soft, h.n) * soft;
        out += b.bulbs(g, h, &surface, &frame, wo, back, free);
        // Lo que se refleja: lo que se ve en la imagen y, si no, el cielo.
        const strength = gloss(surface.f0, h.roughness, wo[2]);
        const way = reflect(d, h.n);
        var seen = shiny(g, way, h.roughness);
        const bright = shader.luminance(strength);
        const mirror = std.math.clamp((0.65 - h.roughness) * 4, 0, 1);
        // Un rincón tampoco refleja el cielo.
        var hidden = std.math.clamp(std.math.pow(f32, wo[2] + free, 1 + h.roughness * 8) - 1 + free, 0, 1);
        if (bright > 0.05 and mirror > 0 and dot(way, h.ng) > 0) {
            if (b.follow(h.p + h.ng * splat(w * 2e-3), way, w * 0.012, noise)) |other| {
                const part = other.trust * mirror;
                seen = mix(seen * splat(hidden), b.simple(g, &other.hit, way, noise), part);
                hidden = 1;
            }
        }
        return out + strength * seen * splat(hidden);
    }

    /// La luz de los objetos que alumbran.
    fn bulbs(_: *const Painter, g: *const Glow, h: *const Hit, surface: *const Surface, frame: *const trace.Frame, wo: V, back: V, free: f32) V {
        var out = splat(0);
        for (g.bulbs[0..g.bulb_count]) |*bulb| {
            const to = @as(V, bulb.at) - h.p;
            const square = dot(to, to);
            const radius = bulb.radius;
            // A ella misma no se alumbra.
            if (h.glow > 0) continue;
            const distance = @sqrt(square);
            const part = radius * radius / square;
            // Tan lejos no se nota.
            if (@reduce(.Max, @as(V, bulb.light)) * part < 1e-3) continue;
            const way = to * splat(1 / distance);
            const bent = radius / distance * 0.5;
            const facing = std.math.clamp((dot(h.n, way) + bent) / (1 + bent), 0, 1);
            const light = @as(V, bulb.light) * splat(part);
            out += surface.diffuse * light * splat(facing * (0.35 + 0.65 * free));
            if (facing <= 0) continue;
            // El brillo sale del punto de la bola que más cerca pasa del reflejo.
            const mirror = reflect(-back, h.n);
            const aside = mirror * splat(dot(to, mirror)) - to;
            const near = to + aside * splat(@min(radius / @max(m.length(aside), 1e-6), 1));
            const local = frame.toLocal(m.normalize(near));
            const wide = @min(surface.alpha + radius / (2 * distance), 1);
            const less = surface.alpha / wide;
            const shine: Surface = .{ .diffuse = splat(0), .f0 = surface.f0, .alpha = surface.alpha, .gain = surface.gain };
            out += shine.eval(wo, local) * light * splat(std.math.pi * less * less * free);
        }
        return out;
    }

    /// Un cristal: lo que refleja y, torcido, lo que hay detrás.
    fn crystal(b: *Painter, g: *const Glow, h: *const Hit, f: *const Face, d: V, w: f32, noise: f32) V {
        const s = f.shape;
        const eta = 1 / @max(s.ior, 1.0001);
        const cosine = std.math.clamp(-dot(d, h.n), 1e-3, 1);
        const kept = trace.dielectric(cosine, eta);
        const start = w * 0.012;
        const way = reflect(d, h.n);
        var front = shiny(g, way, h.roughness);
        if (h.roughness < 0.5) if (b.follow(h.p + h.ng * splat(w * 2e-3), way, start, noise)) |other| {
            front = mix(front, b.simple(g, &other.hit, way, noise), other.trust);
        };
        const inner = @sqrt(@max(1 - eta * eta * (1 - cosine * cosine), 0));
        const bent = m.normalize(d * splat(eta) + h.n * splat(eta * cosine - inner));
        // Sale por el otro lado torcido otra vez, como en una bola.
        const half = (@as(V, s.high) - @as(V, s.low)) * splat(0.5);
        var thin = std.math.inf(f32);
        for (s.transform[0..3], 0..) |axis, i| thin = @min(thin, m.length(axis) * half[i]);
        const through = m.normalize(d + (bent - d) * splat(2));
        const out = h.p + bent * splat(2 * thin * inner);
        var behind = shiny(g, through, h.roughness * 0.5);
        if (b.follow(out, through, start, noise)) |other| {
            behind = mix(behind, b.simple(g, &other.hit, through, noise), other.trust);
        } else if (b.follow(h.p, d, start, noise)) |other| {
            behind = mix(behind, b.simple(g, &other.hit, d, noise), other.trust * 0.6);
        }
        var color = front * splat(kept) + behind * h.color * splat(1 - kept);
        const sun: V = g.light.sun_direction;
        if (dot(sun, h.ng) > 0) {
            const frame = trace.Frame.init(h.n);
            var wo = frame.toLocal(-d);
            wo[2] = @max(wo[2], 1e-3);
            const base = (s.ior - 1) / (s.ior + 1);
            const rough = @max(h.roughness, 0.08);
            const shine: Surface = .{ .diffuse = splat(0), .f0 = splat(base * base), .alpha = rough * rough };
            color += shine.eval(wo, frame.toLocal(sun)) * @as(V, g.light.sun) * splat(b.sunlit(g, h, noise));
        }
        return color;
    }

    // --------------------------------------------------------------- trabajo

    /// Luces de estudio que siguen a la cámara. Se ven bien todas las formas desde cualquier
    /// lado, y el color es el del objeto.
    fn studio(b: *const Painter, h: *const Hit, d: V, free: f32) V {
        const n = V{ dot(h.n, b.right), dot(h.n, b.up), -dot(h.n, b.ahead) };
        const key = comptime direction(.{ -0.45, 0.62, 0.75 });
        const fill = comptime direction(.{ 0.85, -0.05, 0.45 });
        const rim = comptime direction(.{ 0.3, 0.55, -0.75 });
        const main = @max(dot(n, key), 0);
        const second = @max(dot(n, fill), 0);
        const third = @max(dot(n, rim), 0);
        const above = n[1] * 0.5 + 0.5;
        const light = V{ 0.150, 0.158, 0.175 } * splat(0.55 + 0.45 * above) + V{ 0.80, 0.79, 0.77 } * splat(main) +
            V{ 0.115, 0.130, 0.160 } * splat(second) + V{ 0.24, 0.26, 0.30 } * splat(third);
        const back = V{ -dot(d, b.right), -dot(d, b.up), dot(d, b.ahead) };
        const half = m.normalize(key + back);
        const grazing = 1 - std.math.clamp(dot(n, back), 0, 1);
        const smooth = std.math.clamp(1 - h.roughness, 0, 1);
        const sharp = 12 + 90 * smooth * smooth;
        const shine = std.math.pow(f32, @max(dot(n, half), 0), sharp) * (0.05 + 0.25 * smooth);
        const tint = mix(splat(1), h.color, h.metallic);
        const dark = splat(free) + (splat(1) - splat(free)) * h.color * splat(0.3);
        return h.color * light * dark + tint * splat(shine * free + grazing * grazing * grazing * 0.035) + h.color * splat(@min(h.glow, 1) * 0.6);
    }

    /// Lo lejos que está un punto de la arista más cercana, en píxeles.
    fn edge(b: *const Painter, f: *const Face, p: V, d: V, w: f32) f32 {
        const facing = dot(d, f.ng);
        if (@abs(facing) < 1e-9) return 0;
        const u = dot(p - f.a, f.da);
        const v = dot(p - f.a, f.db);
        var nearest = std.math.inf(f32);
        for ([3]V{ f.da, f.db, -(f.da + f.db) }, [3]f32{ u, v, 1 - u - v }) |slope, part| {
            var change: f32 = 0;
            for ([2]V{ b.c.across, b.c.down }) |step| {
                const moved = (step - d * splat(dot(step, f.ng) / facing)) * splat(w);
                const k = dot(moved, slope);
                change += k * k;
            }
            nearest = @min(nearest, part / @sqrt(@max(change, 1e-20)));
        }
        return nearest;
    }

    fn row(b: *Painter, x0: usize, x1: usize, y: usize) void {
        const c = b.c;
        const line = y * c.width;
        b.last.x = none;
        b.paint(x0, x1, 1, line, y, backdrop(y, c.height));
    }

    /// Mientras la vista se mueve se calcula un píxel de cada cuatro; los de en medio salen de
    /// sus vecinos, salvo donde hay un borde.
    fn quick(b: *Painter, x0: usize, y0: usize, x1: usize, y1: usize) void {
        const c = b.c;
        var y = y0;
        while (y < y1) : (y += 2) {
            const line = y * c.width;
            const behind = backdrop(y, c.height);
            b.last.x = none;
            b.paint(x0, x1, 2, line, y, behind);
            var x = x0 + 1;
            while (x < x1) : (x += 2) {
                if (x + 1 >= x1 or !b.between(line + x, 1)) b.paint(x, x + 1, 1, line, y, behind);
            }
        }
        y = y0 + 1;
        while (y < y1) : (y += 2) {
            const line = y * c.width;
            const behind = backdrop(y, c.height);
            b.last.x = none;
            for (x0..x1) |x| {
                if (y + 1 >= y1 or !b.between(line + x, c.width)) b.paint(x, x + 1, 1, line, y, behind);
            }
        }
    }

    /// Si un píxel es de la misma superficie que los de sus lados, a `step` de él, le pone su
    /// media.
    inline fn between(b: *const Painter, i: usize, step: usize) bool {
        const c = b.c;
        const clear = c.lit.style == .material and c.refs[1][i] != 0;
        for ([2]usize{ i - step, i + step }) |k| {
            if ((c.lit.style == .material and c.refs[1][k] != 0) != clear) return false;
        }
        const layer = @intFromBool(clear);
        const refs = c.refs[layer];
        const some_here = refs[i] != 0;
        if ((refs[i - step] != 0) != some_here or (refs[i + step] != 0) != some_here) return false;
        const left = c.pixels[i - step];
        const right = c.pixels[i + step];
        if (some_here) {
            // En un plano, lo que se guarda como profundidad avanza siempre lo mismo.
            const z = c.depth[layer];
            if (!(@abs(z[i - step] + z[i + step] - 2 * z[i]) < 4e-4 * z[i])) return false;
            if ((left ^ right) >> 24 != 0) return false;
            // Dos colores muy distintos son un borde del dibujo, o dos objetos que se tocan.
            if (apart(left, right)) return false;
        }
        c.pixels[i] = (left & right) + ((left ^ right) >> 1 & 0x7F7F7F7F);
        return true;
    }

    fn apart(p: u32, q: u32) bool {
        const Bytes = @Vector(4, u8);
        const a: Bytes = @bitCast(p);
        const e: Bytes = @bitCast(q);
        return @reduce(.Max, @max(a, e) - @min(a, e)) > 24;
    }

    /// Ilumina uno de cada `step` píxeles de un trozo de una fila.
    fn paint(b: *Painter, x0: usize, x1: usize, step: usize, line: usize, y: usize, behind: u32) void {
        const c = b.c;
        const lit = c.lit;
        var next = x0;
        while (next < x1) : (next += step) {
            const x = next;
            const i = line + x;
            const out = &c.pixels[i];
            const ref = c.refs[0][i];
            if (ref == 0 and lit.style != .material) {
                out.* = behind;
                continue;
            }
            const noise = grain(x, y, lit.pass);
            const d = b.ray(real(x), real(y));
            const glow = if (lit.style == .material) lit.glow else null;
            const glass_ref = if (glow != null) c.refs[1][i] else 0;
            if (glass_ref != 0) {
                const w = c.near / c.depth[1][i];
                const f = &b.faces[1];
                f.load(c, glass_ref);
                const unit = m.normalize(d);
                const h = b.hit(f, @as(V, c.eye) + d * splat(w), d, w);
                var color = b.crystal(glow.?, &h, f, unit, w, noise);
                if (h.glass < 1) color = mix(b.material(glow.?, &h, unit, x, y, w, noise), color, h.glass);
                out.* = coded(color) | mark(f);
                continue;
            }
            if (ref == 0) {
                out.* = if (glow) |g| coded(stage.sky(&g.light, g.table, m.normalize(d))) else behind;
                continue;
            }
            const w = c.near / c.depth[0][i];
            const f = &b.faces[0];
            f.load(c, ref);
            const h = b.hit(f, @as(V, c.eye) + d * splat(w), d, w);
            const unit = m.normalize(d);
            if (glow) |g| {
                out.* = coded(b.material(g, &h, unit, x, y, w, noise)) | mark(f);
                continue;
            }
            const free = if (lit.creases) b.corners(&h, x, y, w, 0.09, noise) else 1;
            var color = @sqrt(@max(b.studio(&h, unit, free), splat(0)));
            if (lit.style == .wire) {
                const away = b.edge(f, h.p, d, w);
                const under = unpack(behind);
                const own = mix(splat(0.62), @sqrt(@max(h.color, splat(0))), 0.55);
                color = mix(mix(under, color, 0.22), own, std.math.clamp(1.1 - away, 0, 1));
            }
            out.* = pack(color) | mark(f);
        }
    }

    /// De qué objeto elegido es, para el contorno.
    inline fn mark(f: *const Face) u32 {
        return if (f.shape.selected) (f.index % 255 + 1) << 24 else 0;
    }
};

/// Lo que devuelve un brillo iluminado por igual desde todas partes (Karis, 2014).
fn gloss(f0: V, roughness: f32, facing: f32) V {
    const r = [4]f32{ 1 - roughness, 0.0425 - 0.0275 * roughness, 1.04 - 0.572 * roughness, 0.022 * roughness - 0.04 };
    const a = @min(r[0] * r[0], std.math.exp2(-9.28 * facing)) * r[0] + r[1];
    return f0 * splat(-1.04 * a + r[2]) + splat(@max(1.04 * a + r[3], 0));
}

inline fn reflect(d: V, n: V) V {
    return d - n * splat(2 * dot(d, n));
}

fn direction(comptime v: V) V {
    return v / splat(@sqrt(@reduce(.Add, v * v)));
}

inline fn real(i: usize) f32 {
    return @floatFromInt(@as(u32, @intCast(i)));
}

inline fn fract(x: anytype) @TypeOf(x) {
    return x - @floor(x);
}

/// Azar repartido de modo que los píxeles vecinos salen distintos (Jiménez, 2014), y también
/// el mismo de una pasada a otra.
inline fn grain(x: usize, y: usize, pass: u32) f32 {
    const base = fract(52.9829189 * fract(0.06711056 * real(x) + 0.00583715 * real(y)));
    return fract(base + real(pass) * 0.61803399);
}

inline fn coded(light: V) u32 {
    const s = stage.shown(@max(@Vector(4, f32){ light[0], light[1], light[2], 0 }, @as(@Vector(4, f32), @splat(0))));
    return pack(.{ s[0], s[1], s[2] });
}

inline fn pack(color: V) u32 {
    const c: @Vector(3, u32) = @intFromFloat(@min(@max(color, splat(0)), splat(1)) * splat(255) + splat(0.5));
    return c[0] << 16 | c[1] << 8 | c[2];
}

inline fn unpack(p: u32) V {
    return V{ @floatFromInt(p >> 16 & 255), @floatFromInt(p >> 8 & 255), @floatFromInt(p & 255) } * splat(1.0 / 255.0);
}

/// Ilumina un recuadro de la imagen.
pub fn draw(c: *const Cover, x0: u32, y0: u32, x1: u32, y1: u32) callconv(.c) void {
    var b = Painter.init(c);
    if (c.lit.pass == 0 and c.lit.style != .wire) b.quick(x0, y0, x1, y1) else for (y0..y1) |y| b.row(x0, x1, y);
}

test "la suma de brillos no inventa luz" {
    for (0..11) |i| for (0..11) |j| {
        const s = gloss(splat(1), real(i) / 10, real(j) / 10);
        try std.testing.expect(s[0] >= 0 and s[0] <= 1.05);
    };
}
