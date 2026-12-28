//! Reparto de una imagen en el plano de una cara.

const std = @import("std");
const m = @import("math.zig");

const V = m.V;
const P = m.P;
const Uv = [2]f32;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const length = m.length;
const rank = m.rank;

pub inline fn plus(a: Uv, b: Uv, t: f32) Uv {
    return .{ a[0] + b[0] * t, a[1] + b[1] * t };
}

/// Reparto de la imagen en el plano de una cara: `uv = value + gradient · (p - origin)`.
pub const Plane = struct {
    origin: V,
    value: Uv,
    gradient: [2]V,

    /// Del mayor triángulo en abanico; `null` si la cara no tiene área.
    pub fn init(corners: []const V, uvs: []const Uv) ?Plane {
        const origin = corners[0];
        var best: usize = 1;
        var n = m.zero;
        for (1..corners.len - 1) |i| {
            const c = cross(corners[i] - origin, corners[i + 1] - origin);
            if (rank(length(c)) < rank(length(n))) continue;
            best = i;
            n = c;
        }
        const scale = 1.0 / dot(n, n);
        if (!std.math.isFinite(scale)) return null;
        // Base dual de los dos lados dentro del plano.
        const da = cross(corners[best + 1] - origin, n) * splat(scale);
        const db = cross(n, corners[best] - origin) * splat(scale);
        var plane: Plane = .{ .origin = origin, .value = uvs[0], .gradient = undefined };
        for (&plane.gradient, 0..) |*g, k| {
            g.* = da * splat(uvs[best][k] - uvs[0][k]) + db * splat(uvs[best + 1][k] - uvs[0][k]);
        }
        return plane;
    }
    pub fn at(s: Plane, p: V) Uv {
        return plus(s.value, s.along(p - s.origin), 1.0);
    }
    pub fn along(s: Plane, d: V) Uv {
        return .{ dot(s.gradient[0], d), dot(s.gradient[1], d) };
    }
};

/// U y V como función de la posición dentro de un triángulo: tres factores y un
/// término cada una. Falso si el triángulo no tiene área.
pub fn uvPlane(corners: *const [3]P, uvs: *const [3]Uv, out: *[2][4]f32) bool {
    const plane = Plane.init(&.{ corners[0], corners[1], corners[2] }, uvs) orelse return false;
    for (out, plane.gradient, plane.value) |*o, g, value| {
        o.* = .{ g[0], g[1], g[2], value - dot(g, plane.origin) };
    }
    return true;
}
