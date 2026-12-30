//! Choques entre cuerpos convexos de pocas caras: cajas, cuñas, prismas.
//!
//! Dos convexos están separados si hay un plano entre los dos, y basta probar los de sus
//! caras y los que marcan sus aristas cruzadas. El que más los separa dice hacia dónde
//! empujar. Si es el de una cara, se recorta contra ella la cara de enfrente del otro y
//! lo que queda son los puntos en los que se apoyan. Cuesta una décima parte que mirar
//! una a una las muestras de la superficie, y salen menos puntos para el mismo apoyo.
//!
//! Cuando se tocan de otra manera, esquina con arista o arista con arista, se dice y se
//! hace como con cualquier malla.

const std = @import("std");
const m = @import("math.zig");
const collide = @import("collide.zig");
const V = m.V;
const P = m.P;
const dot = m.dot;
const cross = m.cross;
const splat = m.splat;
const Allocator = std.mem.Allocator;
const lanes = collide.lanes;
const F = @Vector(lanes, f32);

const most_corners = 24;
const most_planes = 14;
const most_ways = 6;
const blocks = most_corners / lanes;

const Plane = struct { normal: V, far: f32, first: u32, count: u32 };

pub const Hull = struct {
    corners: []const V,
    /// Lo mismo, por ejes. Lo que sobra repite la última.
    wide: [blocks][3]F,
    used: usize,
    planes: []const Plane,
    /// Esquinas de cada cara, en orden.
    loops: []const u8,
    /// Direcciones distintas de las aristas.
    ways: []const V,
    size: f32,

    /// Nulo si no es convexo, o tiene demasiadas caras.
    pub fn of(a: Allocator, s: *const collide.Shape) Allocator.Error!?Hull {
        if (!s.closed or s.triangles.len > 200) return null;
        const size = m.length(s.high - s.low);
        const near = size * 1e-4;
        var planes: [most_planes]Plane = undefined;
        var count: usize = 0;
        for (s.triangles, 0..) |t, i| {
            const n = s.faceNormal(@intCast(i));
            if (!(dot(n, n) > 0.5)) continue;
            const far = dot(n, s.points[t[0]]);
            for (planes[0..count]) |p| {
                if (dot(p.normal, n) > 0.99999 and @abs(p.far - far) < near) break;
            } else {
                if (count == most_planes) return null;
                planes[count] = .{ .normal = n, .far = far, .first = 0, .count = 0 };
                count += 1;
            }
        }
        if (count < 4) return null;
        var corners: [most_corners]V = undefined;
        var many: usize = 0;
        for (s.triangles) |t| for (t) |v| {
            const p = s.points[v];
            var on: usize = 0;
            for (planes[0..count]) |plane| {
                const off = dot(plane.normal, p) - plane.far;
                if (off > near) return null;
                on += @intFromBool(off > -near);
            }
            // Los que están en medio de una cara o de una arista no hacen falta.
            if (on < 3) continue;
            for (corners[0..many]) |q| {
                if (m.length(q - p) < near) break;
            } else {
                if (many == most_corners) return null;
                corners[many] = p;
                many += 1;
            }
        };
        if (many < 4) return null;
        var loops: std.ArrayListUnmanaged(u8) = .{};
        defer loops.deinit(a);
        var ways: [most_ways]V = undefined;
        var known: usize = 0;
        for (planes[0..count]) |*plane| {
            var own: [most_corners]u8 = undefined;
            var angles: [most_corners]f32 = undefined;
            var n: usize = 0;
            var middle = m.zero;
            for (corners[0..many], 0..) |p, i| if (dot(plane.normal, p) - plane.far > -near) {
                own[n] = @intCast(i);
                n += 1;
                middle += p;
            };
            if (n < 3) return null;
            middle /= splat(@floatFromInt(n));
            const u = m.normalize(corners[own[0]] - middle);
            const v = cross(plane.normal, u);
            for (own[0..n]) |i| angles[i] = std.math.atan2(dot(corners[i] - middle, v), dot(corners[i] - middle, u));
            std.sort.insertion(u8, own[0..n], &angles, struct {
                fn less(all: *const [most_corners]f32, x: u8, y: u8) bool {
                    return all[x] < all[y];
                }
            }.less);
            plane.first = @intCast(loops.items.len);
            plane.count = @intCast(n);
            try loops.appendSlice(a, own[0..n]);
            for (own[0..n], 0..) |i, k| {
                const way = m.normalize(corners[own[(k + 1) % n]] - corners[i]);
                for (ways[0..known]) |w| {
                    if (@abs(dot(w, way)) > 0.99999) break;
                } else {
                    if (known == most_ways) return null;
                    ways[known] = way;
                    known += 1;
                }
            }
        }
        var h: Hull = .{
            .corners = try a.dupe(V, corners[0..many]),
            .wide = undefined,
            .used = (many + lanes - 1) / lanes,
            .planes = try a.dupe(Plane, planes[0..count]),
            .loops = try a.dupe(u8, loops.items),
            .ways = try a.dupe(V, ways[0..known]),
            .size = size,
        };
        h.spread();
        return h;
    }

    fn spread(h: *Hull) void {
        for (&h.wide, 0..) |*b, i| {
            var axes: [3][lanes]f32 = undefined;
            for (0..lanes) |k| {
                const p = h.corners[@min(i * lanes + k, h.corners.len - 1)];
                for (&axes, 0..) |*axis, x| axis[k] = p[x];
            }
            b.* = .{ axes[0], axes[1], axes[2] };
        }
    }

    /// La esquina que más llega hacia un lado.
    fn tip(h: *const Hull, n: V) u8 {
        var best: usize = 0;
        var most = -std.math.inf(f32);
        for (h.wide[0..h.used], 0..) |*b, i| {
            const d = b[0] * @as(F, @splat(n[0])) + b[1] * @as(F, @splat(n[1])) + b[2] * @as(F, @splat(n[2]));
            const top = @reduce(.Max, d);
            if (top > most) {
                most = top;
                best = i * lanes + @ctz(@as(u8, @bitCast(d == @as(F, @splat(top)))));
            }
        }
        return @intCast(@min(best, h.corners.len - 1));
    }

    /// Lo menos y lo más que llega hacia un lado.
    inline fn along(h: *const Hull, n: V) [2]f32 {
        var low: F = @splat(std.math.inf(f32));
        var high: F = @splat(-std.math.inf(f32));
        for (h.wide[0..h.used]) |*b| {
            const d = b[0] * @as(F, @splat(n[0])) + b[1] * @as(F, @splat(n[1])) + b[2] * @as(F, @splat(n[2]));
            low = @min(low, d);
            high = @max(high, d);
        }
        return .{ @reduce(.Min, low), @reduce(.Max, high) };
    }
};

/// Una malla que se aparta de una esfera menos de lo que se nota.
pub const Ball = struct {
    center: V,
    radius: f32,

    pub fn of(s: *const collide.Shape) ?Ball {
        if (!s.closed or s.triangles.len < 60) return null;
        const center = (s.low + s.high) * splat(0.5);
        var far: f32 = 0;
        var near = std.math.inf(f32);
        for (s.triangles, 0..) |t, i| {
            for (t) |v| far = @max(far, m.length(s.points[v] - center));
            near = @min(near, dot(s.faceNormal(@intCast(i)), s.points[t[0]] - center));
        }
        if (!(near > far * 0.95)) return null;
        return .{ .center = center, .radius = (near + far) * 0.5 };
    }
};

/// Si todo está en un mismo plano y mira hacia el mismo lado.
pub fn flat(s: *const collide.Shape) bool {
    if (s.closed or s.triangles.len == 0) return false;
    const n = s.faceNormal(0);
    const o = s.points[s.triangles[0][0]];
    const near = m.length(s.high - s.low) * 1e-5;
    for (s.triangles, 0..) |t, i| {
        if (dot(s.faceNormal(@intCast(i)), n) < 0.99999) return false;
        for (t) |v| if (@abs(dot(s.points[v] - o, n)) > near) return false;
    }
    return true;
}

/// Dónde está uno visto desde el otro: `x` en los ejes del primero es
/// `axes · y + offset` en los del segundo.
pub const Pose = struct {
    axes: [3]V,
    offset: V,

    fn way(p: *const Pose, v: V) V {
        return p.axes[0] * splat(v[0]) + p.axes[1] * splat(v[1]) + p.axes[2] * splat(v[2]);
    }
    /// Al revés.
    fn back(p: *const Pose, v: V) V {
        return .{ dot(p.axes[0], v), dot(p.axes[1], v), dot(p.axes[2], v) };
    }
};

pub const Meeting = struct {
    /// Si la cara que manda es de la segunda, y los puntos de la primera.
    second: bool,
    /// En los ejes de quien tiene la cara.
    normal: V,
    count: usize,
    /// En los ejes de cada uno: en el que se apoya, y en el de la cara.
    points: [4][2]V,
};

/// Dos aristas que se cruzan: el punto de cada una, y hacia dónde queda el segundo cuerpo.
/// Lo del primero y la dirección van en los ejes del primero; lo del segundo, en los suyos.
pub const Crossing = struct { normal: V, points: [2]V };

/// Qué pasa entre dos cuerpos. `other`: se tocan, o casi, de otra manera.
pub const Answer = union(enum) { apart, other, edge: Crossing, face: [2]?Meeting };

/// La arista que más llega hacia `n`, de las que van en la dirección `way`.
fn ridge(h: *const Hull, n: V, way: V) ?[2]V {
    const top = h.along(n)[1] - h.size * 1e-3;
    var out: [2]V = undefined;
    var ends = [2]f32{ std.math.inf(f32), -std.math.inf(f32) };
    for (h.corners) |p| if (dot(p, n) >= top) {
        const x = dot(p, way);
        if (x < ends[0]) {
            ends[0] = x;
            out[0] = p;
        }
        if (x > ends[1]) {
            ends[1] = x;
            out[1] = p;
        }
    };
    return if (ends[1] - ends[0] > h.size * 1e-3) out else null;
}

/// Lo más cercano de dos aristas, si no cae en ninguna punta.
fn crossing(a: *const Hull, b: *const Hull, pose: *const Pose, n: V, u: V, w: V) ?Crossing {
    const x = ridge(a, n, u) orelse return null;
    const y = ridge(b, pose.back(-n), w) orelse return null;
    const o = pose.way(y[0]) + pose.offset;
    const along_x = x[1] - x[0];
    const along_y = pose.way(y[1] - y[0]);
    const xx = dot(along_x, along_x);
    const yy = dot(along_y, along_y);
    const xy = dot(along_x, along_y);
    const span = xx * yy - xy * xy;
    if (!(span > 1e-6 * xx * yy)) return null;
    const from = x[0] - o;
    const s = (xy * dot(along_y, from) - yy * dot(along_x, from)) / span;
    const t = (xx * dot(along_y, from) - xy * dot(along_x, from)) / span;
    if (!(s >= 0 and s <= 1 and t >= 0 and t <= 1)) return null;
    return .{ .normal = n, .points = .{ x[0] + along_x * splat(s), y[0] + (y[1] - y[0]) * splat(t) } };
}

/// Hasta cuatro puntos de la diferencia entre los dos cuerpos, y cuánto pesa cada uno en el
/// más cercano al cero.
const Simplex = struct {
    spots: [4]V = undefined,
    from: [4][2]u8 = undefined,
    by: [4]f32 = undefined,
    count: usize = 0,

    fn at(s: *const Simplex) V {
        var out = m.zero;
        for (s.spots[0..s.count], s.by[0..s.count]) |p, b| out += p * splat(b);
        return out;
    }

    fn keep(s: *const Simplex, which: []const u8, by: []const f32) Simplex {
        var out: Simplex = .{ .count = which.len };
        for (which, by, 0..) |i, b, k| {
            out.spots[k] = s.spots[i];
            out.from[k] = s.from[i];
            out.by[k] = b;
        }
        return out;
    }

    fn two(s: *const Simplex, i: u8, j: u8) Simplex {
        const a = s.spots[i];
        const d = s.spots[j] - a;
        const all = dot(d, d);
        const x = -dot(a, d);
        if (!(x > 0) or !(all > 0)) return s.keep(&.{i}, &.{1});
        if (x >= all) return s.keep(&.{j}, &.{1});
        return s.keep(&.{ i, j }, &.{ 1 - x / all, x / all });
    }

    fn three(s: *const Simplex, i: u8, j: u8, k: u8) Simplex {
        const a = s.spots[i];
        const b = s.spots[j];
        const c = s.spots[k];
        const n = cross(b - a, c - a);
        const all = dot(n, n);
        const u = dot(cross(b, c), n);
        const v = dot(cross(c, a), n);
        const w = dot(cross(a, b), n);
        if (all > 0 and u > 0 and v > 0 and w > 0) {
            const sum = u + v + w;
            return s.keep(&.{ i, j, k }, &.{ u / sum, v / sum, w / sum });
        }
        // Fuera del triángulo, lo más cercano está en alguno de sus lados.
        var best = s.two(i, j);
        for ([2]Simplex{ s.two(j, k), s.two(i, k) }) |o| if (closer(&o, &best)) {
            best = o;
        };
        return best;
    }

    fn closer(x: *const Simplex, y: *const Simplex) bool {
        const p = x.at();
        const q = y.at();
        return dot(p, p) < dot(q, q);
    }

    /// Se queda con lo que hace falta. Nulo si el cero está dentro.
    fn solved(s: *const Simplex) ?Simplex {
        switch (s.count) {
            1 => return s.keep(&.{0}, &.{1}),
            2 => return s.two(0, 1),
            3 => return s.three(0, 1, 2),
            else => {
                var best: ?Simplex = null;
                for ([4][4]u8{ .{ 0, 1, 2, 3 }, .{ 0, 3, 1, 2 }, .{ 0, 2, 3, 1 }, .{ 1, 3, 2, 0 } }) |f| {
                    const a = s.spots[f[0]];
                    const n = cross(s.spots[f[1]] - a, s.spots[f[2]] - a);
                    // Solo las caras que dejan el cero al otro lado que el cuarto punto.
                    if (dot(-a, n) * dot(s.spots[f[3]] - a, n) > 0) continue;
                    const o = s.three(f[0], f[1], f[2]);
                    if (best == null or closer(&o, &best.?)) best = o;
                }
                return best;
            },
        }
    }
};

/// Los puntos más cercanos de dos que no se tocan (algoritmo de Gilbert, Johnson y Keerthi).
fn nearest(a: *const Hull, b: *const Hull, pose: *const Pose) ?Crossing {
    var s: Simplex = .{};
    var v = -pose.offset;
    const tiny = (a.size + b.size) * 1e-4;
    for (0..24) |round| {
        const from = [2]u8{ a.tip(-v), b.tip(pose.back(v)) };
        const w = a.corners[from[0]] - pose.way(b.corners[from[1]]) - pose.offset;
        if (round > 0) {
            const known = for (s.from[0..s.count]) |o| {
                if (std.meta.eql(o, from)) break true;
            } else false;
            const square = dot(v, v);
            if (known or square - dot(v, w) <= 1e-4 * square) break;
        }
        s.spots[s.count] = w;
        s.from[s.count] = from;
        s.count += 1;
        s = s.solved() orelse return null;
        v = s.at();
        if (dot(v, v) < tiny * tiny) return null;
    }
    var out: Crossing = .{ .normal = -m.normalize(v), .points = @splat(m.zero) };
    for (s.from[0..s.count], s.by[0..s.count]) |from, by| {
        out.points[0] += a.corners[from[0]] * splat(by);
        out.points[1] += b.corners[from[1]] * splat(by);
    }
    return out;
}

/// Lo mismo, si están a menos de `reach`.
fn beside(a: *const Hull, b: *const Hull, pose: *const Pose, reach: f32) Answer {
    const e = nearest(a, b, pose) orelse return .other;
    return if (dot(pose.way(e.points[1]) + pose.offset - e.points[0], e.normal) > reach) .apart else .{ .edge = e };
}

/// `pose` pasa lo de `b` a los ejes de `a`. Cuando las caras de los dos separan casi lo
/// mismo, van los puntos mirando por los dos lados.
pub fn meet(a: *const Hull, b: *const Hull, pose: *const Pose, reach: f32) Answer {
    // La cara que más los separa, de cada uno.
    var best: [2]f32 = @splat(-std.math.inf(f32));
    var which: [2]usize = @splat(0);
    for (a.planes, 0..) |p, i| {
        const gap = b.along(pose.back(p.normal))[0] + dot(p.normal, pose.offset) - p.far;
        if (gap > reach) return .apart;
        if (gap > best[0]) {
            best[0] = gap;
            which[0] = i;
        }
    }
    for (b.planes, 0..) |p, i| {
        const n = pose.way(p.normal);
        const gap = a.along(n)[0] - dot(n, pose.offset) - p.far;
        if (gap > reach) return .apart;
        if (gap > best[1]) {
            best[1] = gap;
            which[1] = i;
        }
    }
    const small = @min(a.size, b.size) * 0.01;
    // Con algo de margen, para que no vaya cambiando.
    const second = best[1] > best[0] + small;
    const face = best[@intFromBool(second)];
    // Las aristas cruzadas.
    var sharp = face + small;
    var cross_: ?[3]V = null;
    for (b.ways) |w| {
        const o = pose.way(w);
        for (a.ways) |u| {
            const axis = cross(u, o);
            const l = m.length(axis);
            if (l < 0.05) continue;
            const n = axis / splat(l);
            const x = a.along(n);
            const y = b.along(pose.back(n));
            const off = dot(n, pose.offset);
            const ahead = y[0] + off - x[1];
            const behind = x[0] - y[1] - off;
            const gap = @max(ahead, behind);
            if (gap > reach) return .apart;
            if (gap > sharp) {
                sharp = gap;
                cross_ = .{ if (ahead > behind) n else -n, u, w };
            }
        }
    }
    if (cross_) |c| return if (crossing(a, b, pose, c[0], c[1], c[2])) |e| .{ .edge = e } else if (sharp > small) beside(a, b, pose, reach) else .other;

    var out: [2]?Meeting = .{ clipped(a, b, pose, reach, second, which[@intFromBool(second)]), null };
    // Ninguna parte de la cara de enfrente cae sobre esta.
    if (out[0] == null) return if (face > small) beside(a, b, pose, reach) else .other;
    if (!second and best[1] + small > best[0]) out[1] = clipped(a, b, pose, reach, true, which[1]);
    return .{ .face = out };
}

/// Recorta la cara de uno que da a la número `face` del otro, y se queda con los puntos en
/// los que se apoya. Nulo si no cae ninguno encima.
fn clipped(a: *const Hull, b: *const Hull, pose: *const Pose, reach: f32, second: bool, face: usize) ?Meeting {
    const small = @min(a.size, b.size) * 0.01;
    const own = if (second) b else a;
    const other = if (second) a else b;
    const plane = own.planes[face];
    const Turn = struct {
        /// Del otro a los ejes del de la cara, y al revés.
        fn in(p: *const Pose, two: bool, v: V) V {
            return if (two) p.back(v - p.offset) else p.way(v) + p.offset;
        }
        fn out(p: *const Pose, two: bool, v: V) V {
            return if (two) p.way(v) + p.offset else p.back(v - p.offset);
        }
    };
    // La cara del otro que más mira hacia esta.
    const facing = if (second) pose.way(plane.normal) else pose.back(plane.normal);
    var least = std.math.inf(f32);
    var chosen: usize = 0;
    for (other.planes, 0..) |p, i| {
        const d = dot(p.normal, facing);
        if (d < least) {
            least = d;
            chosen = i;
        }
    }
    const met = other.planes[chosen];
    var room: [2][most_corners * 2]V = undefined;
    var from: []V = room[0][0..met.count];
    for (from, other.loops[met.first..][0..met.count]) |*q, i| q.* = Turn.in(pose, second, other.corners[i]);
    // Se recorta por cada arista.
    var turn: usize = 1;
    const loop = own.loops[plane.first..][0..plane.count];
    for (loop, 0..) |i, k| {
        const start = own.corners[i];
        const wall = cross(own.corners[loop[(k + 1) % loop.len]] - start, plane.normal);
        const to = &room[turn];
        var n: usize = 0;
        for (from, 0..) |p, j| {
            const q = from[(j + 1) % from.len];
            const x = dot(p - start, wall);
            const y = dot(q - start, wall);
            if (x <= 0) {
                to[n] = p;
                n += 1;
            }
            if ((x <= 0) != (y <= 0)) {
                to[n] = p + (q - p) * splat(x / (x - y));
                n += 1;
            }
            // Cada corte de un convexo añade uno como mucho.
            if (n + 2 > to.len) return null;
        }
        if (n == 0) return null;
        from = to[0..n];
        turn = 1 - turn;
    }

    // Los que quedan cerca, y de ellos cuatro bien repartidos.
    var close: [most_corners * 2]struct { p: V, gap: f32 } = undefined;
    var n: usize = 0;
    for (from) |p| {
        const gap = dot(p, plane.normal) - plane.far;
        if (gap > reach) continue;
        close[n] = .{ .p = p, .gap = gap };
        n += 1;
    }
    if (n == 0) return null;
    var out: Meeting = .{ .second = second, .normal = plane.normal, .count = 0, .points = undefined };
    var picked: [4]usize = undefined;
    if (n <= 4) {
        const crossed = [4]usize{ 0, 2, 1, 3 };
        for (0..n) |i| picked[i] = if (n == 4) crossed[i] else i;
        out.count = n;
    } else {
        var deep: usize = 0;
        for (close[0..n], 0..) |c, i| if (c.gap < close[deep].gap - small * 0.1) {
            deep = i;
        };
        const o = close[deep].p;
        var far: usize = deep;
        for (close[0..n], 0..) |c, i| if (dot(c.p - o, c.p - o) > dot(close[far].p - o, close[far].p - o)) {
            far = i;
        };
        const side = cross(plane.normal, close[far].p - o);
        var left = deep;
        var right = deep;
        for (close[0..n], 0..) |c, i| {
            const d = dot(c.p - o, side);
            if (d > dot(close[left].p - o, side)) left = i;
            if (d < dot(close[right].p - o, side)) right = i;
        }
        for ([_]usize{ deep, far, left, right }) |i| {
            if (std.mem.indexOfScalar(usize, picked[0..out.count], i) != null) continue;
            picked[out.count] = i;
            out.count += 1;
        }
    }
    for (picked[0..out.count], out.points[0..out.count]) |i, *p| {
        const c = close[i];
        p.* = .{ Turn.out(pose, second, c.p), c.p - plane.normal * splat(c.gap) };
    }
    return out;
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;
const cube_points = [_]P{ .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, -1, 1 }, .{ -1, -1, 1 }, .{ -1, 1, -1 }, .{ 1, 1, -1 }, .{ 1, 1, 1 }, .{ -1, 1, 1 } };
const cube_triangles = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 }, .{ 4, 6, 5 }, .{ 4, 7, 6 }, .{ 0, 5, 1 }, .{ 0, 4, 5 }, .{ 1, 6, 2 }, .{ 1, 5, 6 }, .{ 2, 7, 3 }, .{ 2, 6, 7 }, .{ 3, 4, 0 }, .{ 3, 7, 4 } };

test "un cubo tiene seis caras y tres direcciones, y una malla con un hueco no vale" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try collide.Shape.init(a, &cube_points, &cube_triangles);
    const h = (try Hull.of(a, &s)).?;
    try testing.expectEqual([4]usize{ 6, 3, 8, 24 }, .{ h.planes.len, h.ways.len, h.corners.len, h.loops.len });
    var dented = cube_points;
    dented[6] = .{ 0.2, 0.2, 0.2 };
    s = try collide.Shape.init(a, &dented, &cube_triangles);
    try testing.expect(try Hull.of(a, &s) == null);
}

test "dos cubos en cualquier postura: lo que se dice separado lo está, y los puntos están donde dicen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try collide.Shape.init(a, &cube_points, &cube_triangles);
    const h = (try Hull.of(a, &s)).?;
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    var seen: [4]usize = @splat(0);
    for (0..20000) |round| {
        const lean: f32 = if (round % 2 == 0) 0.05 else 3;
        const x = m.normalize(V{ 1, (r.float(f32) - 0.5) * lean, (r.float(f32) - 0.5) * lean });
        const z = m.normalize(cross(x, m.normalize(V{ (r.float(f32) - 0.5) * lean, 1, (r.float(f32) - 0.5) * lean })));
        const pose: Pose = .{ .axes = .{ x, cross(z, x), z }, .offset = .{ r.float(f32) * 5 - 2.5, r.float(f32) * 5 - 2.5, r.float(f32) * 5 - 2.5 } };
        const reach = 0.1;
        // Lo cerca que están de verdad, mirando muchos puntos de uno contra el otro.
        var close_by = std.math.inf(f32);
        for (0..64) |i| {
            const p = pose.way(.{ @as(f32, @floatFromInt(i % 4)) / 1.5 - 1, @as(f32, @floatFromInt(i / 4 % 4)) / 1.5 - 1, @as(f32, @floatFromInt(i / 16)) / 1.5 - 1 }) + pose.offset;
            const d = @abs(p) - splat(1);
            close_by = @min(close_by, m.length(@max(d, m.zero)) + @min(@reduce(.Max, d), 0));
        }
        const answer = meet(&h, &h, &pose, reach);
        seen[@intFromEnum(answer)] += 1;
        switch (answer) {
            .apart => try testing.expect(close_by > reach - 1e-4),
            .other => {},
            .edge => |e| {
                // El vector entre los dos puntos va en la dirección que se dice.
                const by = pose.way(e.points[1]) + pose.offset - e.points[0];
                try testing.expect(m.length(by - e.normal * splat(dot(by, e.normal))) < 2e-3 and dot(by, e.normal) <= reach + 1e-3);
                for (e.points) |q| try testing.expect(@reduce(.Max, @abs(q)) < 1.001);
            },
            .face => |both| for (both) |maybe| if (maybe) |f| {
                try testing.expect(f.count > 0);
                for (f.points[0..f.count]) |p| {
                    for (p) |q| try testing.expect(@reduce(.Max, @abs(q)) < 1.001);
                    // Los dos, uno enfrente del otro.
                    const one = if (f.second) p[0] else p[1];
                    const two = pose.way(if (f.second) p[1] else p[0]) + pose.offset;
                    const n = if (f.second) pose.way(f.normal) else f.normal;
                    const by = if (f.second) one - two else two - one;
                    try testing.expect(m.length(by - n * splat(dot(by, n))) < 1e-4 and dot(by, n) <= reach + 1e-4);
                }
            },
        }
    }
    // Casi nada se queda sin resolver.
    try testing.expect(seen[0] > 500 and seen[1] < 100 and seen[2] > 500 and seen[3] > 500);
}
