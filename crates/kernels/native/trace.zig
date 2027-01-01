//! Núcleo de path tracing. Se compila una vez por nivel de CPU; el sufijo del
//! símbolo exportado indica cuál.
//!
//! Recorre dos niveles de BVH de 8 hijos: uno de instancias y otro por malla.
//! `render.zig` prepara lo que recorre y le encarga cada baldosa.

const std = @import("std");
const builtin = @import("builtin");

const math = @import("math.zig");
const V = math.V;
const splat = math.splat;
const dot = math.dot;
const cross = math.cross;
const F4 = @Vector(4, f32);

const nodes_ = @import("nodes.zig");
const Node = nodes_.Node;
const Tri4 = nodes_.Tri4;
const leaf_bit = nodes_.leaf_bit;
const empty_child = nodes_.empty_child;
const width = nodes_.width;
const Lanes = @Vector(width, f32);
const Refs = @Vector(width, u32);
const Mask = std.meta.Int(.unsigned, width);

const stage = @import("stage.zig");
const frosted = @import("glass.zig");
const Blas = stage.Blas;
const looks = @import("look.zig");
const Look = looks.Look;
const Span = looks.Span;
const Map = stage.Map;
const Instance = stage.Instance;
const Scene = stage.Scene;
const Pixel = stage.Pixel;

const shader = @import("shader.zig");
const normalize = shader.normalize;
const mix = shader.mix;
const luminance = shader.luminance;
const picture = shader.picture;
const Side = shader.Side;
const uvPlane = @import("plane.zig").uvPlane;
const Point = shader.Point;

// ------------------------------------------------------------- intersección

const Ray = struct {
    o: V,
    d: V,
    inv: V,

    fn init(o: V, d: V) Ray {
        var inv: V = undefined;
        inline for (0..3) |i| {
            // Evita dividir por cero y, con ello, los NaN en la prueba de cajas.
            const c = if (@abs(d[i]) < 1e-20) std.math.copysign(@as(f32, 1e-20), d[i]) else d[i];
            inv[i] = 1.0 / c;
        }
        return .{ .o = o, .d = d, .inv = inv };
    }
};

const Hit = struct {
    t: f32,
    u: f32 = 0,
    v: f32 = 0,
    instance: u32 = empty_child,
    packet: u32 = 0,
    lane: u32 = 0,
};

const max_stack = nodes_.max_depth * (width - 1) + 1;
const Entry = struct { ref: u32, t: f32 };

/// Recorre un BVH de cerca a lejos. `leaf` devuelve true para terminar.
/// El constructor limita la profundidad a 80 y cada nivel deja como mucho
/// `width - 1` entradas pendientes, así que la pila nunca se llena.
inline fn walk(
    nodes: [*]const Node,
    ray: *const Ray,
    limit: *const f32,
    context: anytype,
    comptime leaf: anytype,
) bool {
    var stack: [max_stack]Entry = undefined;
    stack[0] = .{ .ref = 0, .t = 0 };
    var size: usize = 1;
    while (size > 0) {
        size -= 1;
        const entry = stack[size];
        if (entry.t > limit.*) continue;
        if (entry.ref & leaf_bit != 0) {
            if (leaf(context, entry.ref & ~leaf_bit)) return true;
            continue;
        }
        const node = &nodes[entry.ref];
        var near: Lanes = @splat(0);
        var far: Lanes = @splat(limit.*);
        inline for (0..3) |axis| {
            const o: Lanes = @splat(ray.o[axis]);
            const inv: Lanes = @splat(ray.inv[axis]);
            const a = (@as(Lanes, node.lo[axis]) - o) * inv;
            const b = (@as(Lanes, node.hi[axis]) - o) * inv;
            near = @max(near, @min(a, b));
            far = @min(far, @max(a, b));
        }
        // Margen para el redondeo: ningún triángulo del borde se pierde.
        far *= @splat(1.000001);
        const inside: Mask = @bitCast(near <= far);
        const used: Mask = @bitCast(@as(Refs, node.child) != @as(Refs, @splat(empty_child)));
        var mask = inside & used;
        const base = size;
        const distance: [width]f32 = near;
        while (mask != 0) : (mask &= mask - 1) {
            const i = @ctz(mask);
            const t = distance[i];
            var at = size;
            while (at > base and stack[at - 1].t < t) : (at -= 1) stack[at] = stack[at - 1];
            stack[at] = .{ .ref = node.child[i], .t = t };
            size += 1;
        }
    }
    return false;
}

const V4 = [3]F4;
inline fn dot4(a: V4, b: V4) F4 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
inline fn cross4(a: V4, b: V4) V4 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn Search(comptime any: bool) type {
    return struct {
        scene: *const Scene,
        world: Ray,
        local: Ray = undefined,
        hit: Hit,
        instance: u32 = 0,
        blas: *const Blas = undefined,

        const Self = @This();

        fn run(self: *Self) bool {
            return walk(self.scene.tlas, &self.world, &self.hit.t, self, enter);
        }

        fn enter(self: *Self, index: u32) bool {
            const instance = &self.scene.instances[index];
            const m = &instance.to_local;
            const o = self.world.o;
            const d = self.world.d;
            const rotated = turned(m, d);
            const moved = turned(m, o) + @as(V, m[3]);
            // Sin normalizar: así `t` vale lo mismo en ambos espacios.
            self.local = Ray.init(moved, rotated);
            self.instance = index;
            self.blas = instance.blas;
            return walk(self.blas.nodes, &self.local, &self.hit.t, self, packet);
        }

        /// Möller-Trumbore con cuatro triángulos a la vez.
        inline fn packet(self: *Self, index: u32) bool {
            const tri = &self.blas.tris[index];
            var v0: V4 = undefined;
            var e1: V4 = undefined;
            var e2: V4 = undefined;
            var o: V4 = undefined;
            var d: V4 = undefined;
            inline for (0..3) |i| {
                v0[i] = tri.v0[i];
                e1[i] = tri.e1[i];
                e2[i] = tri.e2[i];
                o[i] = @splat(self.local.o[i]);
                d[i] = @splat(self.local.d[i]);
            }
            const zero: F4 = @splat(0);
            const one: F4 = @splat(1);
            const p = cross4(d, e2);
            const inv = one / dot4(e1, p);
            const s = V4{ o[0] - v0[0], o[1] - v0[1], o[2] - v0[2] };
            const u = dot4(s, p) * inv;
            const q = cross4(s, e1);
            const v = dot4(d, q) * inv;
            const t = dot4(e2, q) * inv;
            // Los degenerados dan NaN o infinito y no superan las comparaciones.
            var mask: u4 = @bitCast(u >= zero);
            mask &= @bitCast(v >= zero);
            mask &= @bitCast(u + v <= one);
            mask &= @bitCast(t > zero);
            mask &= @bitCast(t < @as(F4, @splat(self.hit.t)));
            if (mask == 0) return false;
            if (any) return true;
            while (mask != 0) : (mask &= mask - 1) {
                const i = @ctz(mask);
                const ti = @as([4]f32, t)[i];
                if (ti < self.hit.t) {
                    self.hit = .{
                        .t = ti,
                        .u = @as([4]f32, u)[i],
                        .v = @as([4]f32, v)[i],
                        .instance = self.instance,
                        .packet = index,
                        .lane = i,
                    };
                }
            }
            return false;
        }
    };
}

/// Dirección del mundo en el espacio del objeto.
inline fn turned(m: *const [4][3]f32, d: V) V {
    return @as(V, m[0]) * splat(d[0]) + @as(V, m[1]) * splat(d[1]) + @as(V, m[2]) * splat(d[2]);
}

const infinity: f32 = 1e30;

fn closest(scene: *const Scene, o: V, d: V) ?Hit {
    var search = Search(false){ .scene = scene, .world = Ray.init(o, d), .hit = .{ .t = infinity } };
    _ = search.run();
    return if (search.hit.instance == empty_child) null else search.hit;
}

fn occluded(scene: *const Scene, o: V, d: V, limit: f32) bool {
    var search = Search(true){ .scene = scene, .world = Ray.init(o, d), .hit = .{ .t = limit } };
    return search.run();
}

// ----------------------------------------------------------------- muestreo

/// Para qué es cada número de un rebote.
const Use = enum(u32) { film, lens, sun, lamp, spot, faint, glass, lobe, way, side, keep };

/// Los puntos de una muestra, los mismos para todos los píxeles.
///
/// Los primeros rebotes usan la sucesión de Sobol revuelta a la manera de Owen: las
/// muestras de un píxel se reparten solas por todo lo que se sortea, en vez de
/// amontonarse, y hay menos ruido con las mismas (Burley, 2020).
const Points = struct {
    at: [even][std.enums.values(Use).len][2]u32,

    /// Rebotes que se reparten. En los demás no se nota, y van al azar.
    const even = 4;

    fn init(sample: u32) Points {
        var points: Points = undefined;
        for (&points.at, 0..) |*row, bounce| for (row, 0..) |*p, use| {
            // Otro orden y otro revuelto en cada uso, para que no vayan a la par.
            const key = scatter(bounce * 16 + use);
            const more = scatter(key);
            const place = stir(@bitReverse(sample), @truncate(key));
            // La segunda coordenada de Sobol es el triángulo de Pascal en binario, y ese
            // producto se hace por mitades.
            var other = place;
            inline for (.{ 0x55555555, 0x33333333, 0x0F0F0F0F, 0x00FF00FF, 0x0000FFFF }, 0..) |mask, i| other ^= (other >> (1 << i)) & mask;
            p.* = .{ stir(place, @truncate(key >> 32)), stir(other, @truncate(more)) };
        };
        return points;
    }

    /// Cambia cada bit según los que tiene por debajo y les da la vuelta: es el revuelto
    /// de Owen (Laine y Karras, 2011; constantes de Vegdahl).
    fn stir(value: u32, key: u32) u32 {
        var x = value;
        x ^= x *% 0x3d20adea;
        x +%= key;
        x *%= (key >> 16) | 1;
        x ^= x *% 0x05526c56;
        x ^= x *% 0x53a22864;
        return @bitReverse(x);
    }
};

/// splitmix64.
inline fn scatter(key: u64) u64 {
    var z = key +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

/// Los números con los que se sortea una muestra de un píxel.
const Random = struct {
    state: u64,
    /// Propia del píxel, igual en todas sus muestras.
    pixel: u64,
    points: *const Points,
    bounce: u32 = 0,

    fn init(x: u32, y: u32, sample: u32, points: *const Points) Random {
        // Una clave única por píxel y muestra.
        const key = (@as(u64, y) << 46) ^ (@as(u64, x) << 32);
        return .{ .state = scatter(key ^ sample), .pixel = scatter(~key), .points = points };
    }

    /// El punto de este uso, movido en cada píxel de otra manera: cambiar siempre los
    /// mismos bits lo deja igual de repartido.
    inline fn place(self: *const Random, use: Use) [2]u32 {
        const i: u64 = self.bounce * 16 + @intFromEnum(use);
        const z = (self.pixel +% i *% 0x9E3779B97F4A7C15) *% 0xD6E8FEB86659FD93;
        const key = (z ^ (z >> 32)) *% 0xD6E8FEB86659FD93;
        const p = &self.points.at[self.bounce][@intFromEnum(use)];
        return .{ p[0] ^ @as(u32, @truncate(key >> 32)), p[1] ^ @as(u32, @truncate(key >> 8)) };
    }

    /// Entre 0 y 1, sin llegar a 1.
    inline fn part(bits: u32) f32 {
        return @as(f32, @floatFromInt(bits >> 8)) * (1.0 / 16777216.0);
    }

    /// Un número entero repartido.
    fn all(self: *Random, use: Use) u32 {
        return if (self.bounce < Points.even) self.place(use)[0] else self.whole();
    }

    /// Un número repartido, en [0, 1).
    fn one(self: *Random, use: Use) f32 {
        return part(self.all(use));
    }

    /// Dos números repartidos a la vez: llenan el cuadrado por igual.
    fn two(self: *Random, use: Use) [2]f32 {
        if (self.bounce >= Points.even) return .{ part(self.whole()), part(self.whole()) };
        const at = self.place(use);
        return .{ part(at[0]), part(at[1]) };
    }

    /// PCG32.
    fn whole(self: *Random) u32 {
        const old = self.state;
        self.state = old *% 6364136223846793005 +% 1442695040888963407;
        const xored: u32 = @truncate(((old >> 18) ^ old) >> 27);
        return std.math.rotr(u32, xored, @as(u32, @intCast(old >> 59)));
    }
};

pub const Frame = struct {
    t: V,
    b: V,
    n: V,

    pub fn init(n: V) Frame {
        const sign: f32 = if (n[2] >= 0) 1 else -1;
        const a = -1.0 / (sign + n[2]);
        const b = n[0] * n[1] * a;
        return .{
            .t = .{ 1.0 + sign * n[0] * n[0] * a, sign * b, -sign * n[0] },
            .b = .{ b, sign + n[1] * n[1] * a, -n[1] },
            .n = n,
        };
    }
    pub fn toLocal(f: Frame, v: V) V {
        return .{ dot(v, f.t), dot(v, f.b), dot(v, f.n) };
    }
    pub fn toWorld(f: Frame, v: V) V {
        return f.t * splat(v[0]) + f.b * splat(v[1]) + f.n * splat(v[2]);
    }
};

fn disk(r: *Random, use: Use) [2]f32 {
    const at = r.two(use);
    const radius = @sqrt(at[0]);
    const angle = at[1] * std.math.tau;
    return .{ radius * @cos(angle), radius * @sin(angle) };
}

/// Dónde se calcula el material del punto (u, v) de un triángulo: en sus UV, o en `p`.
inline fn pointOn(instance: *const Instance, triangle: u32, u: f32, v: f32, p: V, n: V, facing: f32) Point {
    const look = &instance.look;
    if (look.mapped != 0) {
        if (instance.blas.uvs) |uvs| {
            const c = uvs[triangle];
            const w = 1.0 - u - v;
            return .{ .q = .{
                c[0][0] * w + c[1][0] * u + c[2][0] * v,
                c[0][1] * w + c[1][1] * u + c[2][1] * v,
                0,
            }, .n = .{ 0, 0, 1 }, .facing = facing };
        }
    }
    return .{ .q = p, .n = n, .facing = facing };
}

/// Lo que vale el material sin nodos.
inline fn plain(instance: *const Instance) shader.Shade {
    return .{
        .color = instance.look.color,
        .roughness = instance.roughness,
        .metallic = instance.metallic,
        .glass = instance.glass,
    };
}

/// Un triángulo en el espacio de su objeto: una esquina y lo que hay hasta las otras.
pub const Corners = struct {
    v0: V,
    e1: V,
    e2: V,
    uvs: ?*const [3][2]f32,

    fn of(instance: *const Instance, hit: *const Hit) Corners {
        const tri = &instance.blas.tris[hit.packet];
        const l = hit.lane;
        return .{
            .v0 = .{ tri.v0[0][l], tri.v0[1][l], tri.v0[2][l] },
            .e1 = .{ tri.e1[0][l], tri.e1[1][l], tri.e1[2][l] },
            .e2 = .{ tri.e2[0][l], tri.e2[1][l], tri.e2[2][l] },
            .uvs = if (instance.blas.uvs) |uvs| &uvs[tri.id[l]] else null,
        };
    }
};

/// Normal inclinada por el relieve de los nodos, en el objeto. La altura se mide en el
/// punto y en otros dos a `step`.
pub noinline fn raised(look: *const Look, face: *const Corners, place: V, normal: V, at: Point, step: f32) V {
    const n = normalize(normal);
    const frame = Frame.init(n);
    var uv: ?[2][4]f32 = null;
    if (look.mapped != 0) if (face.uvs) |uvs| {
        var plane: [2][4]f32 = undefined;
        if (!uvPlane(&.{ face.v0, face.v0 + face.e1, face.v0 + face.e2 }, uvs, &plane)) return n;
        uv = plane;
    };
    const here = shader.height(look, at);
    var slope = splat(0);
    for ([2]V{ frame.t, frame.b }) |way| {
        var other = at;
        other.q = if (uv) |m| at.q + V{
            (way[0] * m[0][0] + way[1] * m[0][1] + way[2] * m[0][2]) * step,
            (way[0] * m[1][0] + way[1] * m[1][1] + way[2] * m[1][2]) * step,
            0,
        } else place + way * splat(step);
        slope += way * splat((shader.height(look, other) - here) / step);
    }
    return normalize(n - slope);
}

// ------------------------------------------------------------------- mapas

/// Sitio de una superficie en el que se leen sus mapas, en el objeto.
pub const Spot = struct {
    look: *const Look,
    /// Punto, ya con las repeticiones, o sus UV si `mapped`.
    q: V,
    /// Normal de la superficie, con longitud 1.
    n: V,
    /// Hacia dónde crecen U y V, si `mapped`.
    tangents: [2]V = undefined,
    mapped: bool,

    /// `u` y `v` son lo que pesan la segunda y la tercera esquina.
    pub noinline fn init(look: *const Look, face: *const Corners, u: f32, v: f32, p: V, n: V) Spot {
        var spot = Spot{ .look = look, .q = p * splat(look.scale), .n = normalize(n), .mapped = false };
        if (look.mapped == 0) return spot;
        const c = (face.uvs orelse return spot).*;
        const w = 1.0 - u - v;
        spot.q = splat(look.scale) * V{
            c[0][0] * w + c[1][0] * u + c[2][0] * v,
            c[0][1] * w + c[1][1] * u + c[2][1] * v,
            0,
        };
        spot.mapped = true;
        const du1 = c[1][0] - c[0][0];
        const dv1 = c[1][1] - c[0][1];
        const du2 = c[2][0] - c[0][0];
        const dv2 = c[2][1] - c[0][1];
        const sign: f32 = if (du1 * dv2 - du2 * dv1 < 0) -1 else 1;
        spot.tangents = .{
            (face.e1 * splat(dv2) - face.e2 * splat(dv1)) * splat(sign),
            (face.e2 * splat(du1) - face.e1 * splat(du2)) * splat(sign),
        };
        return spot;
    }

    fn sides(spot: *const Spot) [3]Side {
        const q = spot.q;
        if (spot.mapped) {
            const none = Side{ .u = splat(0), .v = splat(0), .s = 0, .t = 0, .weight = 0 };
            return .{ .{ .u = spot.tangents[0], .v = spot.tangents[1], .s = q[0], .t = q[1], .weight = 1 }, none, none };
        }
        return shader.boxed(q, spot.n);
    }

    pub fn read(spot: *const Spot, map: *const Map) V {
        var sum = splat(0);
        for (spot.sides()) |side| {
            if (side.weight > 0.01)
                sum += picture(map.texels.?, map.width, map.height, spot.mapped, false, side.s, side.t) * splat(side.weight);
        }
        return sum;
    }

    /// Normal inclinada por el mapa de relieve, en el objeto.
    pub fn bent(spot: *const Spot, map: *const Map, strength: f32) V {
        var tilt = splat(0);
        for (spot.sides()) |side| {
            if (side.weight <= 0.01) continue;
            const c = picture(map.texels.?, map.width, map.height, spot.mapped, false, side.s, side.t) * splat(255.0 / 127.0) - splat(128.0 / 127.0);
            const slope = strength * side.weight / @max(c[2], 0.05);
            // Las dos direcciones, sobre la superficie y con longitud 1.
            const u = normalize(side.u - spot.n * splat(dot(side.u, spot.n)));
            const v = normalize(side.v - spot.n * splat(dot(side.v, spot.n)));
            tilt += u * splat(c[0] * slope) + v * splat(c[1] * slope);
        }
        return normalize(spot.n + tilt);
    }
};

// ----------------------------------------------------------------- material

/// Parte de la luz que devuelve un espejo rugoso perfecto con un solo rebote entre sus
/// microfacetas: por filas, la rugosidad, y por columnas, la raíz del coseno con el que se
/// mira. La escribe `tools/metal.f90`.
const returned = [16][16]f32{
    .{ 0.9526, 0.9953, 0.9999, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 },
    .{ 0.9953, 0.8921, 0.9646, 0.9928, 0.9979, 0.9992, 0.9998, 0.9999, 0.9999, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 },
    .{ 0.9988, 0.9525, 0.8920, 0.9221, 0.9645, 0.9846, 0.9927, 0.9962, 0.9979, 0.9987, 0.9992, 0.9994, 0.9998, 0.9999, 1.0, 1.0 },
    .{ 0.9995, 0.9771, 0.9239, 0.8907, 0.9046, 0.9374, 0.9634, 0.9788, 0.9872, 0.9918, 0.9944, 0.9960, 0.9970, 0.9976, 0.9981, 0.9983 },
    .{ 0.9997, 0.9860, 0.9499, 0.9091, 0.8876, 0.8946, 0.9177, 0.9420, 0.9608, 0.9733, 0.9814, 0.9865, 0.9898, 0.9920, 0.9935, 0.9945 },
    .{ 0.9998, 0.9896, 0.9632, 0.9282, 0.8970, 0.8815, 0.8848, 0.9011, 0.9215, 0.9403, 0.9551, 0.9660, 0.9736, 0.9789, 0.9827, 0.9853 },
    .{ 0.9998, 0.9912, 0.9692, 0.9393, 0.9079, 0.8829, 0.8703, 0.8714, 0.8828, 0.8994, 0.9167, 0.9322, 0.9449, 0.9547, 0.9622, 0.9677 },
    .{ 0.9998, 0.9914, 0.9709, 0.9435, 0.9132, 0.8850, 0.8637, 0.8523, 0.8515, 0.8592, 0.8723, 0.8876, 0.9027, 0.9163, 0.9278, 0.9372 },
    .{ 0.9998, 0.9907, 0.9700, 0.9427, 0.9124, 0.8825, 0.8563, 0.8367, 0.8253, 0.8225, 0.8270, 0.8368, 0.8497, 0.8637, 0.8774, 0.8900 },
    .{ 0.9997, 0.9896, 0.9671, 0.9383, 0.9064, 0.8743, 0.8444, 0.8189, 0.7995, 0.7872, 0.7821, 0.7833, 0.7896, 0.7996, 0.8116, 0.8245 },
    .{ 0.9996, 0.9880, 0.9628, 0.9310, 0.8962, 0.8608, 0.8271, 0.7966, 0.7707, 0.7504, 0.7361, 0.7280, 0.7255, 0.7278, 0.7340, 0.7430 },
    .{ 0.9996, 0.9861, 0.9574, 0.9216, 0.8826, 0.8430, 0.8047, 0.7692, 0.7374, 0.7101, 0.6879, 0.6708, 0.6590, 0.6520, 0.6495, 0.6508 },
    .{ 0.9995, 0.9839, 0.9511, 0.9104, 0.8663, 0.8216, 0.7782, 0.7373, 0.6998, 0.6662, 0.6368, 0.6120, 0.5915, 0.5754, 0.5634, 0.5552 },
    .{ 0.9994, 0.9814, 0.9440, 0.8979, 0.8481, 0.7976, 0.7485, 0.7019, 0.6587, 0.6192, 0.5837, 0.5521, 0.5244, 0.5005, 0.4801, 0.4631 },
    .{ 0.9993, 0.9788, 0.9363, 0.8842, 0.8282, 0.7716, 0.7165, 0.6642, 0.6154, 0.5706, 0.5296, 0.4926, 0.4593, 0.4295, 0.4030, 0.3794 },
    .{ 0.9992, 0.9760, 0.9281, 0.8697, 0.8071, 0.7442, 0.6830, 0.6251, 0.5712, 0.5215, 0.4762, 0.4350, 0.3978, 0.3642, 0.3340, 0.3069 },
};

/// Capa especular GGX sobre base difusa. Vectores en el espacio de la normal.
pub const Surface = struct {
    diffuse: V,
    f0: V,
    alpha: f32,
    /// Lo que crece el brillo por los rebotes entre microfacetas que no se siguen.
    gain: V = splat(1),

    /// `up` es el coseno con el que se mira.
    pub fn init(rough: f32, metallic: f32, color: V, up: f32) Surface {
        const roughness = @max(rough, 0.08);
        const f0 = mix(splat(0.04), color, metallic);
        // La luz que falta sale teñida otra vez por el metal (Turquin, 2019).
        const back = share(@min(roughness, 1), @sqrt(std.math.clamp(up, 0, 1)));
        return .{
            .diffuse = color * splat(1.0 - metallic),
            .f0 = f0,
            .alpha = roughness * roughness,
            .gain = splat(1) + f0 * splat(1.0 / back - 1.0),
        };
    }

    fn share(roughness: f32, root: f32) f32 {
        const x = root * 15;
        const y = roughness * 15;
        const i: usize = @min(@as(usize, @intFromFloat(x)), 14);
        const j: usize = @min(@as(usize, @intFromFloat(y)), 14);
        const u = x - @as(f32, @floatFromInt(i));
        const low = returned[j][i] * (1 - u) + returned[j][i + 1] * u;
        const high = returned[j + 1][i] * (1 - u) + returned[j + 1][i + 1] * u;
        return low + (high - low) * (y - @as(f32, @floatFromInt(j)));
    }

    fn fresnel(s: Surface, cosine: f32) V {
        const m = std.math.clamp(1.0 - cosine, 0.0, 1.0);
        const m2 = m * m;
        return s.f0 + (splat(1) - s.f0) * splat(m2 * m2 * m);
    }

    fn lambda(s: Surface, w: V) f32 {
        const c2 = w[2] * w[2];
        const tan2 = @max(1.0 - c2, 0.0) / @max(c2, 1e-12);
        return 0.5 * (@sqrt(1.0 + s.alpha * s.alpha * tan2) - 1.0);
    }

    const Lobes = struct {
        /// BSDF por coseno de cada parte.
        specular: V = splat(0),
        diffuse: V = splat(0),
        /// Densidad con la que `sample` elige esa dirección por cada parte.
        specular_pdf: f32 = 0,
        diffuse_pdf: f32 = 0,
    };

    /// Probabilidad de muestrear el brillo en lugar de la base.
    inline fn chance(s: Surface, f: V) f32 {
        const specular = luminance(f);
        const diffuse = luminance(s.diffuse * (splat(1) - f));
        return if (diffuse <= 0) 1.0 else std.math.clamp(specular / (specular + diffuse), 0.1, 0.9);
    }

    pub inline fn eval(s: Surface, wo: V, wi: V) V {
        const l = s.lobes(wo, wi);
        return l.specular + l.diffuse;
    }

    inline fn lobes(s: Surface, wo: V, wi: V) Lobes {
        if (wi[2] <= 0) return .{};
        const h = normalize(wo + wi);
        const a2 = s.alpha * s.alpha;
        const k = h[2] * h[2] * (a2 - 1.0) + 1.0;
        const d = a2 / (std.math.pi * k * k);
        const lo = s.lambda(wo);
        const g = 1.0 / (1.0 + lo + s.lambda(wi));
        const f = s.fresnel(wo[2]);
        const p = s.chance(f);
        const shine = d / (4.0 * wo[2]);
        const cosine = wi[2] / std.math.pi;
        return .{
            .specular = s.fresnel(dot(wo, h)) * s.gain * splat(shine * g),
            .diffuse = s.diffuse * (splat(1) - f) * splat(cosine),
            .specular_pdf = p * shine / (1.0 + lo),
            .diffuse_pdf = (1.0 - p) * cosine,
        };
    }

    /// Normales visibles de GGX (Heitz 2018), a partir de un punto del disco.
    fn visibleNormal(s: Surface, wo: V, point: [2]f32) V {
        const vh = normalize(.{ s.alpha * wo[0], s.alpha * wo[1], wo[2] });
        const len2 = vh[0] * vh[0] + vh[1] * vh[1];
        const t1: V = if (len2 > 1e-12) V{ -vh[1], vh[0], 0 } * splat(1.0 / @sqrt(len2)) else .{ 1, 0, 0 };
        const t2 = cross(vh, t1);
        const blend = 0.5 * (1.0 + vh[2]);
        const x = point[0];
        const y = (1.0 - blend) * @sqrt(@max(1.0 - x * x, 0.0)) + blend * point[1];
        const z = @sqrt(@max(1.0 - x * x - y * y, 0.0));
        const nh = t1 * splat(x) + t2 * splat(y) + vh * splat(z);
        return normalize(.{ s.alpha * nh[0], s.alpha * nh[1], @max(nh[2], 1e-6) });
    }

    /// `pdf` es la densidad de `wi` por la parte elegida, contando la elección.
    /// 0 si no se calcula, como en los cristales.
    const Sample = struct { wi: V, weight: V, pdf: f32 = 0 };

    /// Elige un lóbulo y muestrea su dirección. `weight` es bsdf*cos/pdf.
    fn sample(s: Surface, wo: V, r: *Random) ?Sample {
        const f = s.fresnel(wo[2]);
        const p = s.chance(f);
        const choice = r.one(.lobe);
        const point = disk(r, .way);
        if (choice >= p) {
            const z = @sqrt(@max(1.0 - point[0] * point[0] - point[1] * point[1], 1e-6));
            return .{
                .wi = .{ point[0], point[1], z },
                .weight = s.diffuse * (splat(1) - f) * splat(1.0 / (1.0 - p)),
                .pdf = (1.0 - p) * z / std.math.pi,
            };
        }
        const h = s.visibleNormal(wo, point);
        const wi = h * splat(2.0 * dot(wo, h)) - wo;
        if (wi[2] <= 0) return null;
        const lo = s.lambda(wo);
        const visible = (1.0 + lo) / (1.0 + lo + s.lambda(wi));
        const a2 = s.alpha * s.alpha;
        const k = h[2] * h[2] * (a2 - 1.0) + 1.0;
        const shine = a2 / (std.math.pi * k * k) / (4.0 * wo[2]);
        return .{
            .wi = wi,
            .weight = s.fresnel(dot(wo, h)) * s.gain * splat(visible / p),
            .pdf = p * shine / (1.0 + lo),
        };
    }
};

/// Parte de la luz que refleja un cristal, según Fresnel. `eta` es el cociente
/// de índices al entrar y `cosine`, el del rayo con la normal.
pub fn dielectric(cosine: f32, eta: f32) f32 {
    const sin2 = eta * eta * @max(1.0 - cosine * cosine, 0.0);
    if (sin2 >= 1.0) return 1.0; // reflexión total
    const inner = @sqrt(1.0 - sin2);
    const a = (eta * cosine - inner) / (eta * cosine + inner);
    const b = (cosine - eta * inner) / (cosine + eta * inner);
    return 0.5 * (a * a + b * b);
}

/// Lo que crece la luz de un cristal esmerilado por los rebotes entre microfacetas que no
/// se siguen. `up` es el coseno con el que se mira.
fn glassGain(rough: f32, eta: f32, up: f32) f32 {
    const x = (eta - 1.0) / (eta + 1.0) / frosted.limit;
    const bent = std.math.copysign(@sqrt(@min(@abs(x), 1.0)), x);
    const at = [3]f32{ (bent + 1.0) * 0.5, std.math.clamp(rough, 0, 1), @sqrt(std.math.clamp(up, 0, 1)) };
    const last = [3]f32{ frosted.kept.len - 1, frosted.kept[0].len - 1, frosted.kept[0][0].len - 1 };
    var cell: [3]usize = undefined;
    var part: [3]f32 = undefined;
    for (&cell, &part, at, last) |*i, *p, a, l| {
        const place = a * l;
        const floor = @min(@floor(place), l - 1.0);
        i.* = @intFromFloat(floor);
        p.* = place - floor;
    }
    var sum: f32 = 0;
    for (0..8) |corner| {
        var share: f32 = 1;
        var i = cell;
        inline for (0..3) |axis| {
            const high = corner >> axis & 1;
            i[axis] += high;
            share *= if (high == 1) part[axis] else 1.0 - part[axis];
        }
        sum += share * frosted.kept[i[0]][i[1]][i[2]];
    }
    return 1.0 / sum;
}

/// Refleja o refracta en un cristal, liso o esmerilado. `wi[2]` negativo indica
/// que la luz lo atraviesa.
noinline fn sampleGlass(tint: V, roughness: f32, eta: f32, wo: V, r: *Random) ?Surface.Sample {
    const rough = @max(roughness, 0.02);
    const s = Surface{ .diffuse = splat(0), .f0 = splat(0), .alpha = rough * rough };
    const h = s.visibleNormal(wo, disk(r, .way));
    const c = dot(wo, h);
    const lo = s.lambda(wo);
    const gain = glassGain(rough, eta, wo[2]);
    if (r.one(.side) < dielectric(c, eta)) {
        const wi = h * splat(2.0 * c) - wo;
        if (wi[2] <= 0) return null;
        return .{ .wi = wi, .weight = splat(gain * (1.0 + lo) / (1.0 + lo + s.lambda(wi))) };
    }
    const inner = @sqrt(@max(1.0 - eta * eta * (1.0 - c * c), 0.0));
    const wi = h * splat(eta * c - inner) - wo * splat(eta);
    if (wi[2] >= 0) return null;
    return .{ .wi = wi, .weight = tint * splat(gain / (1.0 + s.lambda(wi))) };
}

/// Luz que llega desde `d`. Los cristales la dejan pasar en línea recta, teñida:
/// es una aproximación, pero evita sombras negras bajo ellos.
noinline fn transmitted(scene: *const Scene, origin: V, d: V) V {
    var o = origin;
    var light = splat(1);
    for (0..16) |_| {
        const hit = closest(scene, o, d) orelse return light;
        const instance = &scene.instances[hit.instance];
        if (instance.glass * (1.0 - instance.metallic) <= 0) return splat(0);
        const flat = flatNormal(instance, &hit);
        const n = worldNormal(instance, flat);
        const at = o + d * splat(hit.t);
        const shade = clearness(instance, &hit, at, flat, dot(n, d));
        const clear = shade.glass * (1.0 - shade.metallic);
        const pass = clear * (1.0 - dielectric(@abs(dot(n, d)), 1.0 / instance.ior));
        light *= @sqrt(shade.color) * splat(pass);
        if (luminance(light) < 1e-3) return splat(0);
        o = at + d * splat(margin(at, hit.t));
    }
    return splat(0);
}

/// Distancia para que un rayo no choque con la superficie de la que sale.
inline fn margin(at: V, t: f32) f32 {
    return (@max(@abs(at[0]), @max(@abs(at[1]), @abs(at[2]))) + t) * 1e-5;
}

/// Normal del triángulo en el espacio del objeto, sin normalizar.
inline fn flatNormal(instance: *const Instance, hit: *const Hit) V {
    const tri = &instance.blas.tris[hit.packet];
    const l = hit.lane;
    return cross(
        .{ tri.e1[0][l], tri.e1[1][l], tri.e1[2][l] },
        .{ tri.e2[0][l], tri.e2[1][l], tri.e2[2][l] },
    );
}

/// Las normales se transforman con la traspuesta de la inversa.
inline fn worldNormal(instance: *const Instance, n: V) V {
    const m = &instance.to_local;
    return normalize(.{ dot(m[0], n), dot(m[1], n), dot(m[2], n) });
}

// ------------------------------------------------------------------- camino

/// Coseno de lo que se puede apartar una normal suave de la de su cara: unos 40 grados.
pub const crease = 0.77;
/// Tamaño del sol en radianes.
const sun_radius = 0.02;

fn sky(scene: *const Scene, d: V) V {
    return stage.sky(&scene.light, scene.sky, d);
}

/// Limita la luz indirecta para evitar puntos sueltos muy brillantes, a costa
/// de perder algo de energía en casos extremos.
fn limited(c: V, bounce: u32) V {
    const top = @max(c[0], @max(c[1], c[2]));
    return if (bounce > 0 and top > 12.0) c * splat(12.0 / top) else c;
}

/// Parte de la luz del mundo por debajo de la cual una lámpara aporta poco.
const faint = 0.05;

/// Luz de un punto al azar de una lámpara. El mismo rayo también puede salir de
/// `Surface.sample`: cada método pesa según lo probable que era ese camino
/// (muestreo por importancia múltiple). `opaque_part` es lo que no es cristal.
noinline fn lampLight(
    scene: *const Scene,
    at: V,
    ng: V,
    frame: *const Frame,
    surface: *const Surface,
    wo: V,
    opaque_part: f32,
    throughput: V,
    r: *Random,
) V {
    const choice = r.all(.lamp);
    const start = choice >> @intCast(scene.guide_shift);
    var low = scene.guide[start];
    var high = scene.guide[start + 1];
    while (low < high) {
        const middle = (low + high) / 2;
        if (scene.lamps[middle].until > choice) high = middle else low = middle + 1;
    }
    const lamp = &scene.lamps[low];
    const spot = r.two(.spot);
    const root = @sqrt(spot[0]);
    const v = spot[1] * root;
    const e1: V = lamp.e1;
    const e2: V = lamp.e2;
    const point = @as(V, lamp.v0) + e1 * splat(1.0 - root) + e2 * splat(v);
    const to = point - at;
    const square = @max(dot(to, to), 1e-12);
    const distance = @sqrt(square);
    const wi = to * splat(1.0 / distance);
    const normal = normalize(cross(e1, e2));
    const facing = @abs(dot(normal, wi));
    if (dot(wi, ng) <= 0 or facing < 1e-6) return splat(0);

    const instance = &scene.instances[lamp.instance];
    const pdf = instance.light_density * square / facing;
    const l = surface.lobes(wo, frame.toLocal(wi));
    const f = l.specular * splat(opaque_part / (pdf + opaque_part * l.specular_pdf)) +
        l.diffuse * splat(opaque_part / (pdf + opaque_part * l.diffuse_pdf));
    if (!(luminance(f) > 0)) return splat(0);
    var shade = plain(instance);
    if (instance.look.pattern != 0 or instance.look.count != 0) {
        const m = &instance.to_local;
        const local = turned(m, point) + @as(V, m[3]);
        shade = shader.shade(&instance.look, pointOn(instance, lamp.triangle, 1.0 - root, v, local, cross(turned(m, e1), turned(m, e2)), facing), shade);
    }
    var light = f * shade.color * splat(instance.emission * shade.glow);
    // Bajo el sol, lo que aporta poco se sortea: el rayo solo se lanza a veces y
    // entonces cuenta más, de modo que la media no cambia.
    const chance = luminance(throughput * light) / (faint * (luminance(scene.light.sun) + luminance(scene.light.horizon)) + 1e-9);
    if (chance < 1) {
        if (r.one(.faint) >= chance) return splat(0);
        light *= splat(1.0 / chance);
    }
    // Se detiene antes de llegar para no chocar con la propia lámpara. Aquí los
    // cristales sí hacen sombra: su luz llega por los caminos que los atraviesan.
    if (occluded(scene, at, wi, distance - 2.0 * margin(point, distance))) return splat(0);
    return light;
}

/// Una normal inclinada, hacia el lado de `ng`. Lo que quedaría de espaldas a quien mira
/// se endereza lo justo.
inline fn seen(bent: V, ng: V, d: V) V {
    const b = if (dot(bent, ng) < 0) -bent else bent;
    const back = dot(b, d) + 0.02;
    return if (back > 0) normalize(b - d * splat(back)) else b;
}

/// Las normales de una superficie donde da un rayo.
const Facing = struct {
    /// Hacia dónde mira en el objeto, y la de su cara, sin suavizar.
    own: V,
    flat: V,
    /// En el mundo, vueltas hacia quien mira: la de su cara y la suavizada.
    ng: V,
    n: V,
    inside: bool,

    inline fn init(instance: *const Instance, hit: *const Hit, d: V) Facing {
        const flat = flatNormal(instance, hit);
        var f: Facing = .{ .own = flat, .flat = flat, .ng = worldNormal(instance, flat), .n = undefined, .inside = undefined };
        f.inside = dot(f.ng, d) > 0;
        if (f.inside) f.ng = -f.ng;
        f.n = f.ng;
        if (instance.smooth_normals == 0) return f;
        const index = instance.blas.indices[instance.blas.tris[hit.packet].id[hit.lane]];
        // Donde la superficie hace esquina, como en un corte, no se suaviza.
        const own = normalize(flat);
        var s = splat(0);
        for (index, [3]f32{ 1.0 - hit.u - hit.v, hit.u, hit.v }) |v, part| {
            const corner: V = instance.blas.normals[v];
            s += (if (dot(corner, own) > crease) corner else own) * splat(part);
        }
        f.own = s;
        var smooth = worldNormal(instance, s);
        if (dot(smooth, f.ng) < 0) smooth = -smooth;
        if (dot(smooth, d) < -0.01) f.n = smooth;
        return f;
    }
};

/// Suma en `out` qué siluetas ve un rayo: la de aquello con lo que da y, si es cristal, la de lo
/// que hay detrás, tan torcido como se ve. Las enteras se buscan en línea recta.
noinline fn outline(scene: *const Scene, origin: V, direction: V, r: *Random, out: [*]f32) void {
    var found: u64 = 0;
    var o = origin;
    var d = direction;
    for (0..16) |depth| {
        r.bounce = @intCast(depth);
        const hit = closest(scene, o, d) orelse break;
        found |= scene.marks[hit.instance] & ~scene.entire;
        const instance = &scene.instances[hit.instance];
        if (instance.glass <= 0) break;
        const at = o + d * splat(hit.t);
        const f = Facing.init(instance, &hit, d);
        const shade = clearness(instance, &hit, at, f.flat, dot(f.n, d));
        if (r.one(.glass) >= shade.glass * (1.0 - shade.metallic)) break;
        const frame = Frame.init(f.n);
        var wo = frame.toLocal(-d);
        wo[2] = @max(wo[2], 1e-4);
        const next = sampleGlass(splat(1), shade.roughness, if (f.inside) instance.ior else 1.0 / instance.ior, wo, r) orelse break;
        d = normalize(frame.toWorld(next.wi));
        // Lo que se refleja no es lo que hay detrás.
        if (next.wi[2] > 0 or dot(d, f.ng) > 0) break;
        o = at - f.ng * splat(margin(at, hit.t));
    }
    o = origin;
    for (0..64) |_| {
        if (scene.entire & ~found == 0) break;
        const hit = closest(scene, o, direction) orelse break;
        found |= scene.marks[hit.instance] & scene.entire;
        const at = o + direction * splat(hit.t);
        o = at + direction * splat(margin(at, hit.t));
    }
    while (found != 0) : (found &= found - 1) out[@ctz(found)] += 1;
}

/// Lo que vale el material donde da un rayo, para saber cuánto deja pasar.
inline fn clearness(instance: *const Instance, hit: *const Hit, at: V, flat: V, cosine: f32) shader.Shade {
    const shade = plain(instance);
    if (instance.look.count == 0) return shade;
    const m = &instance.to_local;
    const triangle = instance.blas.tris[hit.packet].id[hit.lane];
    const point = pointOn(instance, triangle, hit.u, hit.v, turned(m, at) + @as(V, m[3]), flat, @abs(cosine));
    return shader.shade(&instance.look, point, shade);
}

fn path(scene: *const Scene, origin: V, direction: V, r: *Random, pixel: *Pixel) V {
    var o = origin;
    var d = direction;
    var light = splat(0);
    var throughput = splat(1);
    var bounce: u32 = 0;
    var pdf: f32 = 0; // de la última dirección, si también pudo ser de lampLight
    while (true) : (bounce += 1) {
        r.bounce = bounce;
        const hit = closest(scene, o, d) orelse {
            var color = sky(scene, d);
            if (bounce == 0) {
                pixel.albedo = @as(V, pixel.albedo) + splat(1);
                // Solo de forma directa: su luz ya se muestrea en cada superficie.
                if (scene.sky != null and dot(d, scene.light.sun_direction) > 1.0 - 0.5 * sun_radius * sun_radius)
                    color += @as(V, scene.light.sun) * splat(30);
            }
            return light + limited(throughput * color, bounce);
        };
        const instance = &scene.instances[hit.instance];
        const m = &instance.to_local;
        const side_ = Facing.init(instance, &hit, d);
        const facing = side_.own;
        const ng = side_.ng;
        const inside = side_.inside;
        var n = side_.n;

        const at = o + d * splat(hit.t);
        const place = turned(m, at) + @as(V, m[3]);
        var shade = plain(instance);
        if (instance.look.pattern != 0 or instance.look.count != 0) {
            const triangle = instance.blas.tris[hit.packet].id[hit.lane];
            const point = pointOn(instance, triangle, hit.u, hit.v, place, facing, @abs(dot(n, d)));
            shade = shader.shade(&instance.look, point, shade);
            if (instance.look.masks.relief != 0) {
                // Más lejos no se distinguen los detalles, y así tampoco bailan.
                n = seen(worldNormal(instance, raised(&instance.look, &Corners.of(instance, &hit), place, facing, point, @max(hit.t * 5e-4, 1e-4))), ng, d);
            }
        }
        const color = shade.color;
        var roughness = shade.roughness;
        var metallic = shade.metallic;
        if (instance.relief.texels != null or instance.rough_map.texels != null or instance.metal_map.texels != null) {
            const spot = Spot.init(&instance.look, &Corners.of(instance, &hit), hit.u, hit.v, place, facing);
            if (instance.rough_map.texels != null) roughness *= spot.read(&instance.rough_map)[1];
            if (instance.metal_map.texels != null) metallic *= spot.read(&instance.metal_map)[2];
            if (instance.relief.texels != null) {
                n = seen(worldNormal(instance, spot.bent(&instance.relief, instance.relief_strength)), ng, d);
            }
        }
        const clear = shade.glass * (1.0 - metallic);

        const emitted = color * splat(instance.emission * shade.glow);
        if (bounce == 0) {
            const albedo = if (instance.emission > 0) splat(1) else mix(color, splat(1), clear);
            pixel.albedo = @as(V, pixel.albedo) + albedo;
            pixel.normal = @as(V, pixel.normal) + n;
            pixel.depth += hit.t;
            pixel.hits += 1;
        }
        if (instance.emission > 0) {
            // Los puntos de lámpara se eligen por área; aquí, por ángulo.
            const other = instance.light_density * hit.t * hit.t / @max(@abs(dot(ng, d)), 1e-6);
            const share = if (pdf > 0) pdf / (pdf + other) else 1.0;
            light += limited(throughput * emitted * splat(share), bounce);
        }
        if (bounce >= scene.max_bounces) return light;

        const frame = Frame.init(n);
        var wo = frame.toLocal(-d);
        wo[2] = @max(wo[2], 1e-4);
        const surface = Surface.init(roughness, metallic, color, wo[2]);
        const offset = ng * splat(margin(at, hit.t));
        const outside = at + offset;

        const around = disk(r, .sun);
        if (scene.light.sun[0] + scene.light.sun[1] + scene.light.sun[2] > 0) {
            const sun_frame = Frame.init(scene.light.sun_direction);
            const wi = normalize(sun_frame.toWorld(.{ around[0] * sun_radius, around[1] * sun_radius, 1.0 }));
            if (dot(wi, ng) > 0) {
                const local = frame.toLocal(wi);
                var f = surface.eval(wo, local);
                if (clear > 0) {
                    // El cristal solo devuelve el brillo, y desde dentro nada.
                    const base = (instance.ior - 1.0) / (instance.ior + 1.0);
                    const gain = if (inside) 1.0 else glassGain(roughness, 1.0 / instance.ior, wo[2]);
                    const shine = Surface{ .diffuse = splat(0), .f0 = splat(base * base), .alpha = surface.alpha, .gain = splat(gain) };
                    f = mix(f, if (inside) splat(0) else shine.eval(wo, local), clear);
                }
                if (luminance(f) > 0) {
                    const arriving = (if (scene.has_glass != 0)
                        transmitted(scene, outside, wi)
                    else if (occluded(scene, outside, wi, infinity)) splat(0) else splat(1)) * @as(V, scene.light.sun);
                    light += limited(throughput * f * arriving, bounce);
                }
            }
        }

        if (scene.lamp_count > 0 and clear < 1) {
            const arriving = lampLight(scene, outside, ng, &frame, &surface, wo, 1.0 - clear, throughput, r);
            light += limited(throughput * arriving, bounce);
        }

        const glass = clear > 0 and r.one(.glass) < clear;
        const next = (if (glass)
            sampleGlass(@sqrt(color), roughness, if (inside) instance.ior else 1.0 / instance.ior, wo, r)
        else
            surface.sample(wo, r)) orelse return light;
        const through = next.wi[2] < 0;
        d = normalize(frame.toWorld(next.wi));
        if ((dot(d, ng) < 0) != through) return light;
        o = if (through) at - offset else outside;
        throughput *= next.weight;
        pdf = next.pdf * (1.0 - clear);

        if (bounce >= 2) { // ruleta rusa
            const keep = @min(@max(throughput[0], @max(throughput[1], throughput[2])), 0.95);
            if (r.one(.keep) >= keep) return light;
            throughput *= splat(1.0 / keep);
        }
    }
}

/// Tramo vacío que se puede saltar entre el ojo y la escena. Con un teleobjetivo, los
/// márgenes en proporción a la distancia recorrida serían mayores que los objetos.
fn lead(scene: *const Scene) f32 {
    const root = &scene.tlas[0];
    var low: V = splat(infinity);
    var high: V = splat(-infinity);
    for (root.child, 0..) |child, i| if (child != empty_child) {
        low = @min(low, V{ root.lo[0][i], root.lo[1][i], root.lo[2][i] });
        high = @max(high, V{ root.hi[0][i], root.hi[1][i], root.hi[2][i] });
    };
    const half = (high - low) * splat(0.5);
    const radius = @sqrt(dot(half, half));
    const away = dot(low + half - @as(V, scene.eye), scene.forward) - radius * 1.01;
    return if (away > radius * 20) away else 0;
}

/// A qué distancia se enfoca. Sin nada en el centro, muy lejos.
fn focused(scene: *const Scene, skipped: f32) f32 {
    if (scene.focus > 0) return scene.focus;
    const d: V = normalize(scene.forward);
    const hit = closest(scene, @as(V, scene.eye) + d * splat(skipped), d) orelse return 1e5;
    return @max(hit.t + skipped, 1e-3);
}

/// Suma una muestra a cada píxel del rectángulo [x0, x1) x [y0, y1).
fn trace(scene: *const Scene, x0: u32, y0: u32, x1: u32, y1: u32, sample: u32, pixels: [*]Pixel) callconv(.c) void {
    const w: f32 = @floatFromInt(scene.width);
    const h: f32 = @floatFromInt(scene.height);
    const skipped = lead(scene);
    // El plano enfocado se mide hacia delante, no a lo largo de cada rayo.
    const focus = if (scene.aperture > 0) focused(scene, skipped) else 0;
    const side = normalize(scene.right) * splat(scene.aperture);
    const rise = normalize(scene.up) * splat(scene.aperture);
    const Eye = struct {
        /// Un rayo al azar por el píxel `(x, y)`: de dónde sale y hacia dónde.
        inline fn ray(s: *const Scene, size: [2]f32, x: u32, y: u32, plane: f32, ways: [2]V, start: f32, r: *Random) [2]V {
            const spot = r.two(.film);
            const sx = (@as(f32, @floatFromInt(x)) + spot[0]) / size[0] * 2.0 - 1.0;
            const sy = 1.0 - (@as(f32, @floatFromInt(y)) + spot[1]) / size[1] * 2.0;
            const aim = @as(V, s.forward) + @as(V, s.right) * splat(sx) + @as(V, s.up) * splat(sy);
            var eye: V = s.eye;
            var d = normalize(aim);
            if (plane > 0) {
                const at = disk(r, .lens);
                const shift = ways[0] * splat(at[0]) + ways[1] * splat(at[1]);
                eye += shift;
                d = normalize(aim * splat(plane) - shift);
            }
            return .{ eye + d * splat(start), d };
        }
    };
    const outlines = scene.outline_count;
    const points = Points.init(sample);
    var around: [stage.outline_rays]Points = undefined;
    if (outlines > 0) for (&around, 0..) |*p, turn| {
        p.* = .init(sample *% stage.outline_rays +% @as(u32, @intCast(turn)));
    };
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            var r = Random.init(x, y, sample, &points);
            const o, const d = Eye.ray(scene, .{ w, h }, x, y, focus, .{ side, rise }, skipped, &r);
            const i = @as(usize, y) * scene.width + x;
            const pixel = &pixels[i];
            if (sample == 0) pixel.* = .none;
            if (outlines > 0) {
                const out = scene.outlines + i * outlines;
                if (sample == 0) @memset(out[0..outlines], 0);
                // Con otros números, para que la imagen salga igual se pidan o no.
                for (0..stage.outline_rays) |turn| {
                    var other = Random.init(x +% 0x8000, y, sample *% stage.outline_rays +% @as(u32, @intCast(turn)), &around[turn]);
                    const from, const to = Eye.ray(scene, .{ w, h }, x, y, focus, .{ side, rise }, skipped, &other);
                    outline(scene, from, to, &other, out);
                }
            }
            const color = path(scene, o, d, &r, pixel);
            // Un NaN aislado estropearía el píxel para siempre.
            const bright = luminance(color);
            if (bright < infinity) {
                pixel.color = @as(V, pixel.color) + color;
                pixel.square += bright * bright;
            }
            pixel.count += 1;
        }
    }
}

/// Colorea un tramo para la vista de trabajo. `distances` es cuánto avanza el
/// rayo de cada píxel, y el color sale como 0x00RRGGBB.
fn paint(span: *const Span, distances: [*]const f32, count: u32, out: [*]u32) callconv(.c) void {
    for (0..count) |i| {
        const d = @as(V, span.direction) + @as(V, span.step) * splat(@floatFromInt(i));
        const p = @as(V, span.eye) + d * splat(distances[i]);
        const facing = if (span.look.count != 0) @abs(dot(normalize(d), normalize(span.normal))) else 1;
        const own: Point = if (span.look.mapped != 0) blk: {
            const u = span.uv[0];
            const v = span.uv[1];
            break :blk .{ .q = .{
                p[0] * u[0] + p[1] * u[1] + p[2] * u[2] + u[3],
                p[0] * v[0] + p[1] * v[1] + p[2] * v[2] + v[3],
                0,
            }, .n = .{ 0, 0, 1 }, .facing = facing };
        } else .{ .q = p, .n = span.normal, .facing = facing };
        const color = mix(shader.tone(&span.look, own), span.average, span.fade);
        // La raíz aproxima la codificación sRGB, como en el resto de la vista.
        const bytes = @sqrt(@min(@max(color, splat(0)), splat(1))) * splat(span.level);
        const c: @Vector(3, u32) = @intFromFloat(bytes);
        out[i] = c[0] << 16 | c[1] << 8 | c[2];
    }
}

comptime {
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    @export(&trace, .{ .name = if (wide) "edilpir_trace_v3" else "edilpir_trace_base" });
    @export(&paint, .{ .name = if (wide) "edilpir_paint_v3" else "edilpir_paint_base" });
    @export(&@import("lit.zig").draw, .{ .name = if (wide) "edilpir_lit_v3" else "edilpir_lit_base" });
}

const testing = std.testing;

test "las muestras se reparten solas" {
    // Las 2^k primeras dejan una en cada rectángulo de área 2^-k, tenga la forma que tenga,
    // en cualquier píxel y para cualquier uso.
    for ([_]Use{ .film, .way, .spot }, [_]u32{ 0, 7, 900 }) |use, x| for (0..Points.even) |bounce| for ([_]u5{ 4, 6, 8 }) |k| {
        const many = @as(u32, 1) << k;
        for (0..k + 1) |wide| {
            var taken = [1]bool{false} ** 256;
            const columns = @as(f32, @floatFromInt(@as(u32, 1) << @intCast(wide)));
            const rows = @as(f32, @floatFromInt(many)) / columns;
            for (0..many) |sample| {
                const points = Points.init(@intCast(sample));
                var r = Random.init(x, 3, @intCast(sample), &points);
                r.bounce = @intCast(bounce);
                const at = r.two(use);
                const cell: usize = @intFromFloat(@floor(at[0] * columns) + @floor(at[1] * rows) * columns);
                try testing.expect(!taken[cell]);
                taken[cell] = true;
            }
        }
        var sum: f32 = 0;
        for (0..many) |sample| {
            const points = Points.init(@intCast(sample));
            var r = Random.init(x, 3, @intCast(sample), &points);
            sum += r.one(use);
        }
        try testing.expectApproxEqAbs(0.5, sum / @as(f32, @floatFromInt(many)), 1 / @as(f32, @floatFromInt(many)));
    };
}
