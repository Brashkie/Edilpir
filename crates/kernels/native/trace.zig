//! Núcleo de path tracing. Se compila una vez por nivel de CPU; el sufijo del
//! símbolo exportado indica cuál.
//!
//! Recorre dos niveles de BVH de 8 hijos: uno de instancias y otro por malla.
//! Las estructuras `extern` deben coincidir con las de `src/lib.rs`.

const std = @import("std");
const builtin = @import("builtin");

const V = @Vector(3, f32);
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

const Blas = extern struct {
    nodes: [*]const Node,
    tris: [*]const Tri4,
    indices: [*]const [3]u32,
    normals: [*]const [3]f32,
    /// Por triángulo, las de sus esquinas; solo si algún aspecto las usa.
    uvs: ?[*]const [3][2]f32,
};

const Look = @import("look.zig").Look;

/// Imagen con datos en vez de colores; sin ella, `texels` es nulo.
const Map = extern struct {
    texels: ?[*]const u32,
    width: u32,
    height: u32,
};

const Instance = extern struct {
    blas: *const Blas,
    look: Look,
    /// Normales, y factores de la rugosidad (verde) y del metal (azul).
    relief: Map,
    rough_map: Map,
    metal_map: Map,
    relief_strength: f32,
    /// Columnas de la transformación de mundo a local; la última es la traslación.
    to_local: [4][3]f32,
    metallic: f32,
    roughness: f32,
    emission: f32,
    glass: f32,
    ior: f32,
    /// Probabilidad por unidad de área de elegir un punto suyo como lámpara; 0
    /// si no se muestrea directamente.
    light_density: f32,
    smooth_normals: u32,
};

/// Triángulo que emite luz, en el mundo.
const Lamp = extern struct {
    v0: [3]f32,
    e1: [3]f32,
    e2: [3]f32,
    /// Probabilidad de elegir este o uno anterior, en partes de 2^32.
    until: u32,
    instance: u32,
    triangle: u32,
};

const Scene = extern struct {
    tlas: [*]const Node,
    instances: [*]const Instance,
    lamps: [*]const Lamp,
    /// Luz del cielo según el ángulo con el sol y la altura, o nulo si es un degradado.
    sky: ?[*]const [3]f32,
    eye: [3]f32,
    /// Dirección del centro de la imagen y desplazamientos hasta sus bordes.
    forward: [3]f32,
    right: [3]f32,
    up: [3]f32,
    sun_direction: [3]f32,
    sun: [3]f32,
    zenith: [3]f32,
    horizon: [3]f32,
    ground: [3]f32,
    width: u32,
    height: u32,
    max_bounces: u32,
    has_glass: u32,
    lamp_count: u32,
};

/// Sumas de todas las muestras; `count` indica cuántas hay.
const Pixel = extern struct {
    color: [3]f32,
    count: f32,
    albedo: [3]f32,
    depth: f32,
    normal: [3]f32,
    pad: f32,
};

inline fn splat(x: f32) V {
    return @splat(x);
}
inline fn dot(a: V, b: V) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
inline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
inline fn normalize(a: V) V {
    return a * splat(1.0 / @sqrt(@max(dot(a, a), 1e-30)));
}
inline fn mix(a: V, b: V, t: f32) V {
    return a + (b - a) * splat(t);
}
inline fn luminance(c: V) f32 {
    return dot(c, .{ 0.2126, 0.7152, 0.0722 });
}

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

const Random = struct {
    state: u64,

    fn init(x: u32, y: u32, sample: u32) Random {
        // splitmix64 sobre una clave única por píxel y muestra.
        var z = (@as(u64, y) << 46) ^ (@as(u64, x) << 32) ^ sample;
        z = (z +% 0x9E3779B97F4A7C15);
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return .{ .state = z ^ (z >> 31) };
    }

    /// PCG32, en [0, 1).
    fn next(self: *Random) f32 {
        return @as(f32, @floatFromInt(self.whole() >> 8)) * (1.0 / 16777216.0);
    }

    fn whole(self: *Random) u32 {
        const old = self.state;
        self.state = old *% 6364136223846793005 +% 1442695040888963407;
        const xored: u32 = @truncate(((old >> 18) ^ old) >> 27);
        return std.math.rotr(u32, xored, @as(u32, @intCast(old >> 59)));
    }
};

const Frame = struct {
    t: V,
    b: V,
    n: V,

    fn init(n: V) Frame {
        const sign: f32 = if (n[2] >= 0) 1 else -1;
        const a = -1.0 / (sign + n[2]);
        const b = n[0] * n[1] * a;
        return .{
            .t = .{ 1.0 + sign * n[0] * n[0] * a, sign * b, -sign * n[0] },
            .b = .{ b, sign + n[1] * n[1] * a, -n[1] },
            .n = n,
        };
    }
    fn toLocal(f: Frame, v: V) V {
        return .{ dot(v, f.t), dot(v, f.b), dot(v, f.n) };
    }
    fn toWorld(f: Frame, v: V) V {
        return f.t * splat(v[0]) + f.b * splat(v[1]) + f.n * splat(v[2]);
    }
};

fn disk(r: *Random) [2]f32 {
    const radius = @sqrt(r.next());
    const angle = r.next() * std.math.tau;
    return .{ radius * @cos(angle), radius * @sin(angle) };
}

// ------------------------------------------------------------------ textura

/// De byte sRGB a valor lineal.
const linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*out, i| {
        const c = @as(f64, @floatFromInt(i)) / 255.0;
        out.* = @floatCast(if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4));
    }
    break :blk table;
};

/// Imagen repetida hasta el infinito, con interpolación bilineal. Está centrada
/// en el origen del objeto: un cubo de lado 1 la muestra entera en cada cara.
fn image(look: *const Look, s: f32, t: f32) V {
    return picture(look.texels.?, look.width, look.height, look.mapped != 0, true, s, t);
}

/// Con `is_color` pasa de sRGB a valores lineales; si no, deja de 0 a 1.
fn picture(texels: [*]const u32, columns: u32, rows: u32, mapped: bool, comptime is_color: bool, s: f32, t: f32) V {
    const center: f32 = if (mapped) 0 else 0.5;
    const u = s + center;
    const v = t + center;
    const w: f32 = @floatFromInt(columns);
    const h: f32 = @floatFromInt(rows);
    const x = (u - @floor(u)) * w - 0.5;
    const y = (1.0 - (v - @floor(v))) * h - 0.5;
    const fx = @floor(x);
    const fy = @floor(y);
    const x0 = wrap(fx, columns);
    const y0 = wrap(fy, rows);
    const x1 = if (x0 + 1 == columns) 0 else x0 + 1;
    const y1 = if (y0 + 1 == rows) 0 else y0 + 1;
    const top = mix(texel(texels[@as(usize, y0) * columns + x0], is_color), texel(texels[@as(usize, y0) * columns + x1], is_color), x - fx);
    const bottom = mix(texel(texels[@as(usize, y1) * columns + x0], is_color), texel(texels[@as(usize, y1) * columns + x1], is_color), x - fx);
    return mix(top, bottom, y - fy);
}

/// `i` está entre -1 y `size`; un valor no finito acaba en 0.
inline fn wrap(i: f32, size: u32) u32 {
    if (i < 0) return size - 1;
    if (!(i < @as(f32, @floatFromInt(size)))) return 0;
    return @intFromFloat(i);
}

inline fn texel(p: u32, comptime is_color: bool) V {
    if (!is_color) {
        const bytes: V = .{ @floatFromInt(p & 255), @floatFromInt(p >> 8 & 255), @floatFromInt(p >> 16 & 255) };
        return bytes * splat(1.0 / 255.0);
    }
    return .{ linear[p & 255], linear[p >> 8 & 255], linear[p >> 16 & 255] };
}

fn hash(x: i32, y: i32, z: i32) f32 {
    var h = @as(u32, @bitCast(x)) *% 0x8DA6B343 ^ @as(u32, @bitCast(y)) *% 0xD8163841 ^ @as(u32, @bitCast(z)) *% 0xCB1AB31F;
    h = (h ^ (h >> 15)) *% 0x2C1B3C6D;
    h = (h ^ (h >> 12)) *% 0x297A2D39;
    return @as(f32, @floatFromInt((h ^ (h >> 15)) >> 8)) * (1.0 / 16777216.0);
}

/// Ruido suave en [0, 1): valores al azar en una rejilla, interpolados.
fn noise(p: V) f32 {
    const cell = @floor(p);
    const f = p - cell;
    const s = f * f * (splat(3) - splat(2) * f);
    var i: [3]i32 = undefined;
    inline for (0..3) |k| {
        // Muy lejos ya no hay decimales que valgan; así nunca se desborda.
        i[k] = @intFromFloat(@min(@max(cell[k], -1e9), 1e9));
    }
    var planes: [2]f32 = undefined;
    inline for (0..2) |k| {
        const dz: i32 = k;
        var rows: [2]f32 = undefined;
        inline for (0..2) |j| {
            const dy: i32 = j;
            const a = hash(i[0], i[1] + dy, i[2] + dz);
            const b = hash(i[0] + 1, i[1] + dy, i[2] + dz);
            rows[j] = a + (b - a) * s[0];
        }
        planes[k] = rows[0] + (rows[1] - rows[0]) * s[1];
    }
    return planes[0] + (planes[1] - planes[0]) * s[2];
}

const pattern_checker = @import("look.zig").pattern_checker;
const pattern_noise = @import("look.zig").pattern_noise;
const pattern_image = @import("look.zig").pattern_image;

/// Color en un punto. `p` y `n` están en el espacio del objeto, de modo que el
/// dibujo se mueve con él y no hacen falta coordenadas UV.
noinline fn colorAt(look: *const Look, p: V, n: V) V {
    const base: V = look.color;
    const q = p * splat(look.scale);
    switch (look.pattern) {
        pattern_checker => {
            // Un poco hacia dentro, para que una cara justo en el límite entre
            // dos cubos no parpadee.
            const c = @floor(q - normalize(n) * splat(1e-3));
            const sum = c[0] + c[1] + c[2];
            const odd = sum - 2.0 * @floor(sum * 0.5) > 0.5;
            return if (odd) look.second else base;
        },
        pattern_noise => {
            var total: f32 = 0;
            var at = q;
            var weight: f32 = 0.5;
            for (0..5) |_| {
                total += noise(at) * weight;
                at = at * splat(2.03) + splat(17.7);
                weight *= 0.5;
            }
            const t = std.math.clamp((total - 0.3) * 2.6, 0.0, 1.0);
            return mix(base, look.second, t * t * (3.0 - 2.0 * t));
        },
        pattern_image => {
            // Proyección en caja: desde los tres ejes, según hacia dónde mire la
            // superficie, con una transición estrecha entre ellos.
            const a = @abs(normalize(n));
            var weights = a * a;
            weights *= weights;
            weights *= weights;
            weights *= splat(1.0 / (weights[0] + weights[1] + weights[2]));
            var color = splat(0);
            // Con el signo, la imagen nunca sale reflejada.
            if (weights[0] > 0.01) color += image(look, -std.math.sign(n[0]) * q[2], q[1]) * splat(weights[0]);
            if (weights[1] > 0.01) color += image(look, q[0], -std.math.sign(n[1]) * q[2]) * splat(weights[1]);
            if (weights[2] > 0.01) color += image(look, std.math.sign(n[2]) * q[0], q[1]) * splat(weights[2]);
            return base * color;
        },
        else => return base,
    }
}

/// Color en el punto (u, v) de un triángulo, o en `p` si no usa sus UV.
inline fn colorOn(instance: *const Instance, triangle: u32, u: f32, v: f32, p: V, n: V) V {
    const look = &instance.look;
    if (look.mapped != 0) {
        if (instance.blas.uvs) |uvs| {
            const c = uvs[triangle];
            const w = 1.0 - u - v;
            return colorAt(look, .{
                c[0][0] * w + c[1][0] * u + c[2][0] * v,
                c[0][1] * w + c[1][1] * u + c[2][1] * v,
                0,
            }, .{ 0, 0, 1 });
        }
    }
    return colorAt(look, p, n);
}

// ------------------------------------------------------------------- mapas

/// Sitio de una superficie en el que se leen sus mapas, en el objeto.
const Spot = struct {
    look: *const Look,
    /// Punto, ya con las repeticiones, o sus UV si `mapped`.
    q: V,
    /// Normal de la superficie, con longitud 1.
    n: V,
    /// Hacia dónde crecen U y V, si `mapped`.
    tangents: [2]V = undefined,
    mapped: bool,

    noinline fn init(instance: *const Instance, hit: *const Hit, p: V, n: V) Spot {
        const look = &instance.look;
        var spot = Spot{ .look = look, .q = p * splat(look.scale), .n = normalize(n), .mapped = false };
        if (look.mapped == 0) return spot;
        const uvs = instance.blas.uvs orelse return spot;
        const tri = &instance.blas.tris[hit.packet];
        const l = hit.lane;
        const c = uvs[tri.id[l]];
        const w = 1.0 - hit.u - hit.v;
        spot.q = splat(look.scale) * V{
            c[0][0] * w + c[1][0] * hit.u + c[2][0] * hit.v,
            c[0][1] * w + c[1][1] * hit.u + c[2][1] * hit.v,
            0,
        };
        spot.mapped = true;
        const e1: V = .{ tri.e1[0][l], tri.e1[1][l], tri.e1[2][l] };
        const e2: V = .{ tri.e2[0][l], tri.e2[1][l], tri.e2[2][l] };
        const du1 = c[1][0] - c[0][0];
        const dv1 = c[1][1] - c[0][1];
        const du2 = c[2][0] - c[0][0];
        const dv2 = c[2][1] - c[0][1];
        const sign: f32 = if (du1 * dv2 - du2 * dv1 < 0) -1 else 1;
        spot.tangents = .{
            (e1 * splat(dv2) - e2 * splat(dv1)) * splat(sign),
            (e2 * splat(du1) - e1 * splat(du2)) * splat(sign),
        };
        return spot;
    }

    /// Ejes desde los que se proyecta: dirección de U, de V y peso.
    const Side = struct { u: V, v: V, s: f32, t: f32, weight: f32 };

    fn sides(spot: *const Spot) [3]Side {
        const q = spot.q;
        const n = spot.n;
        if (spot.mapped) {
            const none = Side{ .u = splat(0), .v = splat(0), .s = 0, .t = 0, .weight = 0 };
            return .{ .{ .u = spot.tangents[0], .v = spot.tangents[1], .s = q[0], .t = q[1], .weight = 1 }, none, none };
        }
        // Las mismas proyecciones que `colorAt`.
        var weights = n * n;
        weights *= weights;
        weights *= weights;
        weights *= splat(1.0 / (weights[0] + weights[1] + weights[2]));
        const x = -std.math.sign(n[0]);
        const y = -std.math.sign(n[1]);
        const z = std.math.sign(n[2]);
        return .{
            .{ .u = .{ 0, 0, x }, .v = .{ 0, 1, 0 }, .s = x * q[2], .t = q[1], .weight = weights[0] },
            .{ .u = .{ 1, 0, 0 }, .v = .{ 0, 0, y }, .s = q[0], .t = y * q[2], .weight = weights[1] },
            .{ .u = .{ z, 0, 0 }, .v = .{ 0, 1, 0 }, .s = z * q[0], .t = q[1], .weight = weights[2] },
        };
    }

    fn read(spot: *const Spot, map: *const Map) V {
        var sum = splat(0);
        for (spot.sides()) |side| {
            if (side.weight > 0.01)
                sum += picture(map.texels.?, map.width, map.height, spot.mapped, false, side.s, side.t) * splat(side.weight);
        }
        return sum;
    }

    /// Normal inclinada por el mapa de relieve, en el objeto.
    fn bent(spot: *const Spot, map: *const Map, strength: f32) V {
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
const Surface = struct {
    diffuse: V,
    f0: V,
    alpha: f32,
    /// Lo que crece el brillo por los rebotes entre microfacetas que no se siguen.
    gain: V = splat(1),

    /// `up` es el coseno con el que se mira.
    fn init(rough: f32, metallic: f32, color: V, up: f32) Surface {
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

    inline fn eval(s: Surface, wo: V, wi: V) V {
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
        const choice = r.next();
        const point = disk(r);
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
fn dielectric(cosine: f32, eta: f32) f32 {
    const sin2 = eta * eta * @max(1.0 - cosine * cosine, 0.0);
    if (sin2 >= 1.0) return 1.0; // reflexión total
    const inner = @sqrt(1.0 - sin2);
    const a = (eta * cosine - inner) / (eta * cosine + inner);
    const b = (cosine - eta * inner) / (cosine + eta * inner);
    return 0.5 * (a * a + b * b);
}

/// Refleja o refracta en un cristal, liso o esmerilado. `wi[2]` negativo indica
/// que la luz lo atraviesa.
noinline fn sampleGlass(tint: V, roughness: f32, eta: f32, wo: V, r: *Random) ?Surface.Sample {
    const rough = @max(roughness, 0.02);
    const s = Surface{ .diffuse = splat(0), .f0 = splat(0), .alpha = rough * rough };
    const h = s.visibleNormal(wo, disk(r));
    const c = dot(wo, h);
    const lo = s.lambda(wo);
    if (r.next() < dielectric(c, eta)) {
        const wi = h * splat(2.0 * c) - wo;
        if (wi[2] <= 0) return null;
        return .{ .wi = wi, .weight = splat((1.0 + lo) / (1.0 + lo + s.lambda(wi))) };
    }
    const inner = @sqrt(@max(1.0 - eta * eta * (1.0 - c * c), 0.0));
    const wi = h * splat(eta * c - inner) - wo * splat(eta);
    if (wi[2] >= 0) return null;
    return .{ .wi = wi, .weight = tint * splat(1.0 / (1.0 + s.lambda(wi))) };
}

/// Luz que llega desde `d`. Los cristales la dejan pasar en línea recta, teñida:
/// es una aproximación, pero evita sombras negras bajo ellos.
noinline fn transmitted(scene: *const Scene, origin: V, d: V) V {
    var o = origin;
    var light = splat(1);
    for (0..16) |_| {
        const hit = closest(scene, o, d) orelse return light;
        const instance = &scene.instances[hit.instance];
        const clear = instance.glass * (1.0 - instance.metallic);
        if (clear <= 0) return splat(0);
        const flat = flatNormal(instance, &hit);
        const n = worldNormal(instance, flat);
        const pass = clear * (1.0 - dielectric(@abs(dot(n, d)), 1.0 / instance.ior));
        light *= @sqrt(@as(V, instance.look.color)) * splat(pass);
        if (luminance(light) < 1e-3) return splat(0);
        const at = o + d * splat(hit.t);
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

/// Lado de la tabla del cielo; debe coincidir con `SKY_SIZE` en Rust.
const sky_size = 64;
/// Tamaño del sol en radianes.
const sun_radius = 0.02;

/// Tabla del cielo: en horizontal, el seno de medio giro desde el sol; en
/// vertical, la raíz de la altura, para que haya detalle junto al horizonte.
noinline fn air(scene: *const Scene, table: [*]const [3]f32, d: V) V {
    const s: V = scene.sun_direction;
    const flat = @sqrt(@max((d[0] * d[0] + d[2] * d[2]) * (s[0] * s[0] + s[2] * s[2]), 1e-12));
    const turn = std.math.clamp((d[0] * s[0] + d[2] * s[2]) / flat, -1.0, 1.0);
    const last: f32 = sky_size - 1;
    const x = @sqrt((1.0 - turn) * 0.5) * last;
    const y = @sqrt(std.math.clamp(d[1], 0.0, 1.0)) * last;
    const x0: usize = @min(@as(usize, @intFromFloat(x)), sky_size - 2);
    const y0: usize = @min(@as(usize, @intFromFloat(y)), sky_size - 2);
    const fx = x - @as(f32, @floatFromInt(x0));
    const row = table + y0 * sky_size + x0;
    const above = mix(row[0], row[1], fx);
    return mix(above, mix(row[sky_size], row[sky_size + 1], fx), y - @as(f32, @floatFromInt(y0)));
}

fn sky(scene: *const Scene, d: V) V {
    if (scene.sky) |table| {
        const color = air(scene, table, d);
        return if (d[1] < 0) mix(color, scene.ground, @min(-d[1] * 4.0, 1.0)) else color;
    }
    if (d[1] < 0) return mix(scene.horizon, scene.ground, @min(-d[1] * 4.0, 1.0));
    return mix(scene.horizon, scene.zenith, @sqrt(d[1]));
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
    const choice = r.whole();
    var low: u32 = 0;
    var high = scene.lamp_count - 1;
    while (low < high) {
        const middle = (low + high) / 2;
        if (scene.lamps[middle].until > choice) high = middle else low = middle + 1;
    }
    const lamp = &scene.lamps[low];
    const root = @sqrt(r.next());
    const v = r.next() * root;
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
    var color: V = instance.look.color;
    if (instance.look.pattern != 0) {
        const m = &instance.to_local;
        const local = turned(m, point) + @as(V, m[3]);
        color = colorOn(instance, lamp.triangle, 1.0 - root, v, local, cross(turned(m, e1), turned(m, e2)));
    }
    var light = f * color * splat(instance.emission);
    // Bajo el sol, lo que aporta poco se sortea: el rayo solo se lanza a veces y
    // entonces cuenta más, de modo que la media no cambia.
    const chance = luminance(throughput * light) / (faint * (luminance(scene.sun) + luminance(scene.horizon)) + 1e-9);
    if (chance < 1) {
        if (r.next() >= chance) return splat(0);
        light *= splat(1.0 / chance);
    }
    // Se detiene antes de llegar para no chocar con la propia lámpara. Aquí los
    // cristales sí hacen sombra: su luz llega por los caminos que los atraviesan.
    if (occluded(scene, at, wi, distance - 2.0 * margin(point, distance))) return splat(0);
    return light;
}

fn path(scene: *const Scene, origin: V, direction: V, r: *Random, pixel: *Pixel) V {
    var o = origin;
    var d = direction;
    var light = splat(0);
    var throughput = splat(1);
    var bounce: u32 = 0;
    var pdf: f32 = 0; // de la última dirección, si también pudo ser de lampLight
    while (true) : (bounce += 1) {
        const hit = closest(scene, o, d) orelse {
            var color = sky(scene, d);
            if (bounce == 0) {
                pixel.albedo = @as(V, pixel.albedo) + splat(1);
                // Solo de forma directa: su luz ya se muestrea en cada superficie.
                if (scene.sky != null and dot(d, scene.sun_direction) > 1.0 - 0.5 * sun_radius * sun_radius)
                    color += @as(V, scene.sun) * splat(30);
            }
            return light + limited(throughput * color, bounce);
        };
        const instance = &scene.instances[hit.instance];
        const m = &instance.to_local;
        const flat = flatNormal(instance, &hit);
        var facing = flat; // hacia dónde mira la superficie, en el objeto
        var ng = worldNormal(instance, flat);
        const inside = dot(ng, d) > 0;
        if (inside) ng = -ng;
        var n = ng;
        if (instance.smooth_normals != 0) {
            const index = instance.blas.indices[instance.blas.tris[hit.packet].id[hit.lane]];
            const normals = instance.blas.normals;
            const s = @as(V, normals[index[0]]) * splat(1.0 - hit.u - hit.v) +
                @as(V, normals[index[1]]) * splat(hit.u) + @as(V, normals[index[2]]) * splat(hit.v);
            facing = s;
            var smooth = worldNormal(instance, s);
            if (dot(smooth, ng) < 0) smooth = -smooth;
            if (dot(smooth, d) < -0.01) n = smooth;
        }

        const at = o + d * splat(hit.t);
        const place = turned(m, at) + @as(V, m[3]);
        var roughness = instance.roughness;
        var metallic = instance.metallic;
        if (instance.relief.texels != null or instance.rough_map.texels != null or instance.metal_map.texels != null) {
            const spot = Spot.init(instance, &hit, place, facing);
            if (instance.rough_map.texels != null) roughness *= spot.read(&instance.rough_map)[1];
            if (instance.metal_map.texels != null) metallic *= spot.read(&instance.metal_map)[2];
            if (instance.relief.texels != null) {
                var b = worldNormal(instance, spot.bent(&instance.relief, instance.relief_strength));
                if (dot(b, ng) < 0) b = -b;
                // Lo que quedaría de espaldas a quien mira se endereza lo justo.
                const back = dot(b, d) + 0.02;
                n = if (back > 0) normalize(b - d * splat(back)) else b;
            }
        }
        var color: V = instance.look.color;
        if (instance.look.pattern != 0) {
            const triangle = instance.blas.tris[hit.packet].id[hit.lane];
            color = colorOn(instance, triangle, hit.u, hit.v, place, facing);
        }
        const clear = instance.glass * (1.0 - metallic);

        const emitted = color * splat(instance.emission);
        if (bounce == 0) {
            const albedo = if (instance.emission > 0) splat(1) else mix(color, splat(1), clear);
            pixel.albedo = @as(V, pixel.albedo) + albedo;
            pixel.normal = @as(V, pixel.normal) + n;
            pixel.depth += hit.t;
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

        const around = disk(r);
        if (scene.sun[0] + scene.sun[1] + scene.sun[2] > 0) {
            const sun_frame = Frame.init(scene.sun_direction);
            const wi = normalize(sun_frame.toWorld(.{ around[0] * sun_radius, around[1] * sun_radius, 1.0 }));
            if (dot(wi, ng) > 0) {
                const local = frame.toLocal(wi);
                var f = surface.eval(wo, local);
                if (clear > 0) {
                    // El cristal solo devuelve el brillo, y desde dentro nada.
                    const base = (instance.ior - 1.0) / (instance.ior + 1.0);
                    const shine = Surface{ .diffuse = splat(0), .f0 = splat(base * base), .alpha = surface.alpha };
                    f = mix(f, if (inside) splat(0) else shine.eval(wo, local), clear);
                }
                if (luminance(f) > 0) {
                    const arriving = (if (scene.has_glass != 0)
                        transmitted(scene, outside, wi)
                    else if (occluded(scene, outside, wi, infinity)) splat(0) else splat(1)) * @as(V, scene.sun);
                    light += limited(throughput * f * arriving, bounce);
                }
            }
        }

        if (scene.lamp_count > 0 and clear < 1) {
            const arriving = lampLight(scene, outside, ng, &frame, &surface, wo, 1.0 - clear, throughput, r);
            light += limited(throughput * arriving, bounce);
        }

        const glass = clear > 0 and r.next() < clear;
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
            if (r.next() >= keep) return light;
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

/// Suma una muestra a cada píxel del rectángulo [x0, x1) x [y0, y1).
fn trace(scene: *const Scene, x0: u32, y0: u32, x1: u32, y1: u32, sample: u32, pixels: [*]Pixel) callconv(.c) void {
    const w: f32 = @floatFromInt(scene.width);
    const h: f32 = @floatFromInt(scene.height);
    const skipped = lead(scene);
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            var r = Random.init(x, y, sample);
            const sx = (@as(f32, @floatFromInt(x)) + r.next()) / w * 2.0 - 1.0;
            const sy = 1.0 - (@as(f32, @floatFromInt(y)) + r.next()) / h * 2.0;
            const d = normalize(@as(V, scene.forward) + @as(V, scene.right) * splat(sx) + @as(V, scene.up) * splat(sy));
            const pixel = &pixels[@as(usize, y) * scene.width + x];
            const color = path(scene, @as(V, scene.eye) + d * splat(skipped), d, &r, pixel);
            // Un NaN aislado estropearía el píxel para siempre.
            if (luminance(color) < infinity) pixel.color = @as(V, pixel.color) + color;
            pixel.count += 1;
        }
    }
}

/// Tramo horizontal de píxeles de un triángulo, en el espacio de su objeto.
const Span = extern struct {
    look: Look,
    eye: [3]f32,
    /// Rayo del primer píxel y cambio por píxel.
    direction: [3]f32,
    step: [3]f32,
    normal: [3]f32,
    /// De punto del objeto a U y V, si el aspecto las usa.
    uv: [2][4]f32,
    /// Color al que tiende el dibujo donde es demasiado fino para verse.
    average: [3]f32,
    fade: f32,
    /// Iluminación, de 0 a 255.
    level: f32,
};

/// Colorea un tramo para la vista de trabajo. `distances` es cuánto avanza el
/// rayo de cada píxel, y el color sale como 0x00RRGGBB.
fn paint(span: *const Span, distances: [*]const f32, count: u32, out: [*]u32) callconv(.c) void {
    for (0..count) |i| {
        const d = @as(V, span.direction) + @as(V, span.step) * splat(@floatFromInt(i));
        const p = @as(V, span.eye) + d * splat(distances[i]);
        const own = if (span.look.mapped != 0) blk: {
            const u = span.uv[0];
            const v = span.uv[1];
            break :blk colorAt(&span.look, .{
                p[0] * u[0] + p[1] * u[1] + p[2] * u[2] + u[3],
                p[0] * v[0] + p[1] * v[1] + p[2] * v[2] + v[3],
                0,
            }, .{ 0, 0, 1 });
        } else colorAt(&span.look, p, span.normal);
        const color = mix(own, span.average, span.fade);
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
}
