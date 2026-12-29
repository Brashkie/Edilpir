//! Vectores y transformaciones que comparten los módulos del núcleo.
//! Sistema diestro, eje Y hacia arriba.

const std = @import("std");

/// Con el que se calcula.
pub const V = @Vector(3, f32);
/// Con el que se guarda: doce bytes, como en Rust.
pub const P = [3]f32;

pub const zero: V = @splat(0);

pub inline fn splat(x: f32) V {
    return @splat(x);
}
pub inline fn dot(a: V, b: V) f32 {
    return @reduce(.Add, a * b);
}
pub inline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
pub inline fn length(a: V) f32 {
    return @sqrt(dot(a, a));
}
/// El vector nulo si la longitud no es normalizable.
pub inline fn normalize(a: V) V {
    const len = length(a);
    return if (len > 0 and std.math.isFinite(len)) a * splat(1.0 / len) else zero;
}
pub inline fn finite(a: V) bool {
    return @reduce(.And, @abs(a) <= splat(std.math.floatMax(f32)));
}
/// Orden total, también con ceros con signo y valores no numéricos.
pub inline fn rank(x: f32) i32 {
    const bits: i32 = @bitCast(x);
    return bits ^ (@as(i32, bits >> 31) & 0x7fff_ffff);
}

/// Columnas X, Y y Z, y traslación.
pub const Affine = [4]P;

/// Transforma una dirección o un desplazamiento.
pub inline fn vector(m: *const Affine, v: V) V {
    return @as(V, m[0]) * splat(v[0]) + @as(V, m[1]) * splat(v[1]) + @as(V, m[2]) * splat(v[2]);
}

pub inline fn point(m: *const Affine, p: V) V {
    return vector(m, p) + @as(V, m[3]);
}

/// Ángulos en radianes; gira primero en X, luego en Y y luego en Z.
pub fn rotation(angles: *const P, out: *Affine) callconv(.c) void {
    const s = [3]f32{ @sin(angles[0]), @sin(angles[1]), @sin(angles[2]) };
    const c = [3]f32{ @cos(angles[0]), @cos(angles[1]), @cos(angles[2]) };
    out.* = .{
        .{ c[1] * c[2], c[1] * s[2], -s[1] },
        .{ s[0] * s[1] * c[2] - c[0] * s[2], s[0] * s[1] * s[2] + c[0] * c[2], s[0] * c[1] },
        .{ c[0] * s[1] * c[2] + s[0] * s[2], c[0] * s[1] * s[2] - s[0] * c[2], c[0] * c[1] },
        .{ 0, 0, 0 },
    };
}

/// Inversa de `rotation`. Supone que la parte lineal es una rotación.
pub fn euler(m: *const Affine, out: *P) callconv(.c) void {
    const atan2 = std.math.atan2;
    const cos_y = std.math.hypot(m[0][0], m[0][1]);
    const y = atan2(-m[0][2], cos_y);
    out.* = if (cos_y > 1e-5)
        .{ atan2(m[1][2], m[2][2]), y, atan2(m[0][1], m[0][0]) }
    else
        .{ atan2(-m[2][1], m[1][1]), y, 0 };
}

/// Falso si la transformación aplasta el espacio y no tiene inversa.
pub fn inverse(m: *const Affine, out: *Affine) callconv(.c) bool {
    const x: V = m[0];
    const y: V = m[1];
    const z: V = m[2];
    const inv = 1.0 / dot(x, cross(y, z));
    if (!std.math.isFinite(inv)) return false;
    const a = cross(y, z) * splat(inv);
    const b = cross(z, x) * splat(inv);
    const c = cross(x, y) * splat(inv);
    out.* = .{ .{ a[0], b[0], c[0] }, .{ a[1], b[1], c[1] }, .{ a[2], b[2], c[2] }, .{ 0, 0, 0 } };
    out[3] = -vector(out, m[3]);
    return true;
}

/// Los ángulos de Euler del mismo giro que quedan más cerca de `last`, para que
/// al pasar de unos a otros no se den vueltas de más.
pub fn nearestTurn(turn: *const P, last: *const P, out: *P) callconv(.c) void {
    const pi = std.math.pi;
    const goal: V = last.*;
    const near = struct {
        fn near(v: V, to: V) V {
            return v + @round((to - v) / splat(2.0 * pi)) * splat(2.0 * pi);
        }
    }.near;
    // Cada orientación se puede escribir de dos formas.
    const a = near(turn.*, goal);
    const b = near(.{ turn[0] + pi, pi - turn[1], turn[2] + pi }, goal);
    out.* = if (length(a - goal) <= length(b - goal)) a else b;
}

/// Tangente de la mitad del campo de visión vertical, de unos 45 grados.
pub const half_fov: f32 = 0.414;

/// Lo que se estrecha el campo de visión respecto al normal. Los márgenes que se dan en
/// proporción a la profundidad se multiplican por él para que no crezcan con la distancia.
pub fn narrowing(tan_half_fov: f32) f32 {
    return @min(tan_half_fov / half_fov, 1);
}

pub fn isFlat(tan_half_fov: f32) bool {
    return tan_half_fov < half_fov * 0.5;
}
