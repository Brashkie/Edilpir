//! Esqueletos: colocar los huesos, repartir la malla entre ellos, deformarla y
//! doblar una cadena de huesos para que llegue a un punto.

const std = @import("std");
const m = @import("math.zig");
const P = m.P;
const V = m.V;
const Affine = m.Affine;
const dot = m.dot;
const splat = m.splat;

const none = std.math.maxInt(u32);

/// Todos los puntos son del cuerpo en reposo; `turn` lo gira alrededor de `head`.
/// Un hueso va siempre detrás de su padre.
pub const Joint = extern struct { parent: u32, head: P, tail: P, turn: P };

/// Huesos que mueven un vértice y cuánto; las partes suman 1.
pub const Weight = extern struct { bones: [4]u8, parts: [4]f32 };

fn compose(a: *const Affine, b: *const Affine) Affine {
    return .{ m.vector(a, b[0]), m.vector(a, b[1]), m.vector(a, b[2]), m.point(a, b[3]) };
}

/// Transformación de un hueso respecto a su padre, en el espacio del objeto.
fn local(j: *const Joint) Affine {
    var r: Affine = undefined;
    m.rotation(&j.turn, &r);
    r[3] = @as(V, j.head) - m.vector(&r, j.head);
    return r;
}

/// Transformación de cada hueso desde el reposo hasta su postura.
pub export fn edilpir_bones_pose(joints: [*]const Joint, count: usize, out: [*]Affine) void {
    for (joints[0..count], out[0..count]) |*j, *o| {
        o.* = local(j);
        if (j.parent != none) o.* = compose(&out[j.parent], o);
    }
}

/// Coloca cada vértice según sus huesos.
export fn edilpir_skin(from: [*]const P, weights: [*]const Weight, count: usize, bones: [*]const Affine, out: [*]P) void {
    for (from[0..count], weights[0..count], out[0..count]) |p, *w, *o| {
        var sum = m.point(&bones[w.bones[0]], p) * splat(w.parts[0]);
        // Van de mayor a menor.
        for (w.bones[1..], w.parts[1..]) |bone, part| {
            if (part == 0) break;
            sum += m.point(&bones[bone], p) * splat(part);
        }
        o.* = sum;
    }
}

// ------------------------------------------------------------------- reparto

/// Por debajo de esto un hueso no cuenta.
const least = 0.01;

/// Se queda con los cuatro huesos de más peso y los reparte para que sumen 1.
fn choose(found: []const u8, parts: *const [256]f32) Weight {
    var best: Weight = .{ .bones = @splat(0), .parts = @splat(0) };
    for (found) |bone| {
        var value = parts[bone];
        var own = bone;
        for (&best.bones, &best.parts) |*b, *p| {
            if (value > p.*) {
                std.mem.swap(f32, &value, p);
                std.mem.swap(u8, &own, b);
            }
        }
    }
    var total: f32 = 0;
    for (best.parts) |p| total += p;
    if (!(total > 0) or !std.math.isFinite(total)) {
        return .{ .bones = .{ if (found.len > 0) found[0] else 0, 0, 0, 0 }, .parts = .{ 1, 0, 0, 0 } };
    }
    var kept: f32 = 0;
    for (&best.parts) |*p| {
        p.* = if (p.* < total * least) 0 else p.*;
        kept += p.*;
    }
    for (&best.parts) |*p| p.* /= kept;
    return best;
}

/// Reparte cada vértice entre los huesos que tiene cerca y suaviza el reparto a lo
/// largo de la superficie. Falso si no hay memoria.
export fn edilpir_bind(
    positions: [*]const P,
    count: usize,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    joints: [*]const Joint,
    joint_count: usize,
    out: [*]Weight,
) bool {
    return bind(positions[0..count], triangles[0..triangle_count], joints[0..joint_count], out[0..count]) catch false;
}

fn bind(positions: []const P, triangles: []const [3]u32, joints: []const Joint, out: []Weight) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const normals = try a.alloc(P, positions.len);
    @memset(normals, .{ 0, 0, 0 });
    // Vecinos de cada vértice, seguidos; `starts` dice dónde empiezan los suyos.
    const starts = try a.alloc(u32, positions.len + 2);
    @memset(starts, 0);
    for (triangles) |t| {
        const p: V = positions[t[0]];
        const n = m.cross(@as(V, positions[t[1]]) - p, @as(V, positions[t[2]]) - p);
        for (t) |v| {
            normals[v] = @as(V, normals[v]) + n;
            starts[v + 2] += 2;
        }
    }
    for (starts[1..], starts[0 .. starts.len - 1]) |*o, last| o.* += last;
    const near = try a.alloc(u32, triangles.len * 6);
    for (triangles) |t| for (0..3) |i| {
        const slot = &starts[t[i] + 1];
        near[slot.*] = t[(i + 1) % 3];
        near[slot.* + 1] = t[(i + 2) % 3];
        slot.* += 2;
    };

    var parts: [256]f32 = undefined;
    var found: [256]u8 = undefined;
    for (joints, 0..) |_, i| found[i] = @intCast(i);
    for (positions, normals, out) |position, normal, *o| {
        const p: V = position;
        const n = m.normalize(normal);
        for (joints, 0..) |*j, i| {
            const head: V = j.head;
            const along = @as(V, j.tail) - head;
            const t = std.math.clamp(dot(p - head, along) / @max(dot(along, along), 1e-20), 0, 1);
            const away = head + along * splat(t) - p;
            const squared = @max(dot(away, away), 1e-12);
            // Un hueso que queda por fuera de la superficie es de otra parte del cuerpo.
            const outside = dot(away, n) > 0.2 * @sqrt(squared);
            parts[i] = (if (outside) @as(f32, 0.02) else 1.0) / (squared * squared);
        }
        o.* = choose(found[0..joints.len], &parts);
    }

    // Se mezcla en un radio de una parte de la longitud de los huesos, que son más
    // pasadas cuanto más fina es la malla. En las enormes, las que dé tiempo.
    var bone: f64 = 0;
    for (joints) |j| bone += m.length(@as(V, j.tail) - @as(V, j.head));
    var edge: f64 = 0;
    for (triangles) |t| edge += m.length(@as(V, positions[t[0]]) - @as(V, positions[t[1]]));
    bone /= @floatFromInt(joints.len);
    edge /= @floatFromInt(@max(triangles.len, 1));
    const reach = 0.15 * bone / @max(edge, 1e-20);
    const most: f64 = @floatFromInt(std.math.clamp(4_000_000 / @max(positions.len, 1), 4, 40));
    const passes: usize = @intFromFloat(@min(@max(2 * reach * reach, 1), most));
    var from = out;
    var to = try a.alloc(Weight, out.len);
    @memset(&parts, 0);
    for (0..passes) |_| {
        for (to, 0..) |*o, v| {
            const own = near[starts[v]..starts[v + 1]];
            var used: usize = 0;
            const add = struct {
                inline fn add(w: *const Weight, scale: f32, sum: *[256]f32, list: *[256]u8, n: *usize) void {
                    for (w.bones, w.parts) |b, part| {
                        if (part == 0) break;
                        if (sum[b] == 0) {
                            list[n.*] = b;
                            n.* += 1;
                        }
                        sum[b] += part * scale;
                    }
                }
            }.add;
            add(&from[v], 1, &parts, &found, &used);
            const share = 1.0 / @as(f32, @floatFromInt(@max(own.len, 1)));
            for (own) |u| add(&from[u], share, &parts, &found, &used);
            o.* = choose(found[0..used], &parts);
            for (found[0..used]) |b| parts[b] = 0;
        }
        std.mem.swap([]Weight, &from, &to);
    }
    if (from.ptr != out.ptr) @memcpy(out, from);
    return true;
}

// --------------------------------------------------------------- pesos a mano

/// Qué hace el pincel con la parte de un hueso.
const Mode = enum(u32) { add, remove, even };

/// Cambia la parte de `bone` sin que dejen de sumar 1. Lo que pierde lo ganan los
/// demás, o `spare` si no hay otros.
fn change(w: *Weight, bone: u8, spare: u8, part: f32) void {
    var slot: ?usize = null;
    var rest: f32 = 0;
    for (w.bones, w.parts, 0..) |b, p, i| {
        if (p > 0 and b == bone) slot = i else rest += p;
    }
    if (slot == null) {
        if (!(part > 0)) return;
        // Van de mayor a menor: el último es el que menos se nota.
        rest -= w.parts[3];
        slot = 3;
    }
    const at = slot.?;
    if (rest > 1e-6) {
        for (&w.parts, 0..) |*p, i| if (i != at) {
            p.* *= (1 - part) / rest;
        };
        w.bones[at] = bone;
        w.parts[at] = part;
    } else {
        w.* = .{ .bones = .{ bone, spare, 0, 0 }, .parts = .{ part, 1 - part, 0, 0 } };
        if (bone == spare) w.parts = .{ 1, 0, 0, 0 };
    }
    var total: f32 = 0;
    for (&w.parts) |*p| {
        if (p.* < least) p.* = 0;
        total += p.*;
    }
    // De mayor a menor otra vez.
    for (0..3) |i| for (i + 1..4) |k| if (w.parts[k] > w.parts[i]) {
        std.mem.swap(f32, &w.parts[i], &w.parts[k]);
        std.mem.swap(u8, &w.bones[i], &w.bones[k]);
    };
    for (&w.parts) |*p| p.* /= total;
}

fn partOf(w: *const Weight, bone: u8) f32 {
    var sum: f32 = 0;
    for (w.bones, w.parts) |b, p| sum += if (b == bone) p else 0;
    return sum;
}

/// Un toque de pincel: `amount`, de 0 a 1, en el centro y nada en el borde. `spare`
/// recibe lo que se quita donde no hay otro hueso. Falso si no toca ningún vértice.
export fn edilpir_paint(
    weights: [*]Weight,
    positions: [*]const P,
    count: usize,
    center: *const P,
    radius: f32,
    bone: u8,
    spare: u8,
    amount: f32,
    mode: Mode,
) bool {
    const c: V = center.*;
    const inverse = 1 / (radius * radius);
    const near = struct {
        /// Cuánto le llega a un punto.
        inline fn near(p: P, at: V, scale: f32) f32 {
            const d = @as(V, p) - at;
            const x = 1 - dot(d, d) * scale;
            return if (x > 0) x * x else 0;
        }
    }.near;
    var sum: f32 = 0;
    var total: f32 = 0;
    for (weights[0..count], positions[0..count]) |*w, p| {
        const f = near(p, c, inverse);
        if (f == 0) continue;
        total += f;
        if (mode == .even) sum += f * partOf(w, bone);
    }
    if (!(total > 0)) return false;
    for (weights[0..count], positions[0..count]) |*w, p| {
        const f = near(p, c, inverse) * amount;
        if (f == 0) continue;
        const now = partOf(w, bone);
        const goal: f32 = switch (mode) {
            .add => 1,
            .remove => 0,
            .even => sum / total,
        };
        change(w, bone, spare, std.math.clamp(now + (goal - now) * f, 0, 1));
    }
    return true;
}

/// Para cada punto de `to`, cuál de `from` tiene más cerca. Falso sin memoria.
export fn edilpir_nearest(from: [*]const P, from_count: usize, to: [*]const P, to_count: usize, out: [*]u32) bool {
    return nearest(from[0..from_count], to[0..to_count], out[0..to_count]) catch false;
}

fn nearest(from: []const P, to: []const P, out: []u32) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lo = m.splat(std.math.inf(f32));
    var hi = m.splat(-std.math.inf(f32));
    for (from) |p| {
        lo = @min(lo, @as(V, p));
        hi = @max(hi, @as(V, p));
    }
    // Una rejilla con unos dos puntos por celda si son una superficie.
    const most: f32 = 128;
    const across = @max(@reduce(.Max, hi - lo), 1e-20);
    const side = across / std.math.clamp(@sqrt(@as(f32, @floatFromInt(from.len)) / 6), 1, most);
    var size: [3]i32 = undefined;
    for (0..3) |k| size[k] = @as(i32, @intFromFloat(@min((hi[k] - lo[k]) / side, most))) + 1;
    const cell = struct {
        fn cell(p: P, low: V, width: f32, n: [3]i32) [3]i32 {
            var c: [3]i32 = undefined;
            for (0..3) |k| c[k] = @intFromFloat(std.math.clamp((p[k] - low[k]) / width, 0, @as(f32, @floatFromInt(n[k] - 1))));
            return c;
        }
    }.cell;
    const index = struct {
        fn index(c: [3]i32, n: [3]i32) usize {
            return @intCast((c[2] * n[1] + c[1]) * n[0] + c[0]);
        }
    }.index;
    const starts = try a.alloc(u32, @intCast(size[0] * size[1] * size[2] + 2));
    @memset(starts, 0);
    for (from) |p| starts[index(cell(p, lo, side, size), size) + 2] += 1;
    for (starts[1..], starts[0 .. starts.len - 1]) |*s, last| s.* += last;
    const list = try a.alloc(u32, from.len);
    for (from, 0..) |p, i| {
        const slot = &starts[index(cell(p, lo, side, size), size) + 1];
        list[slot.*] = @intCast(i);
        slot.* += 1;
    }
    const rings = @max(size[0], size[1], size[2]);
    for (to, out) |p, *o| {
        const home = cell(p, lo, side, size);
        // Un punto de fuera está más lejos de todo que su sitio en la rejilla.
        const inside = std.math.clamp(@as(V, p), lo, hi);
        var best = std.math.inf(f32);
        o.* = 0;
        var ring: i32 = 0;
        while (ring < rings) : (ring += 1) {
            var z = @max(home[2] - ring, 0);
            while (z <= @min(home[2] + ring, size[2] - 1)) : (z += 1) {
                var y = @max(home[1] - ring, 0);
                while (y <= @min(home[1] + ring, size[1] - 1)) : (y += 1) {
                    // Solo la cáscara: lo de dentro ya se ha mirado.
                    const edge = @abs(z - home[2]) == ring or @abs(y - home[1]) == ring;
                    var x = home[0] - ring;
                    const step = if (edge or ring == 0) 1 else ring * 2;
                    while (x <= home[0] + ring) : (x += step) {
                        if (x < 0 or x >= size[0]) continue;
                        const c = index(.{ x, y, z }, size);
                        for (list[starts[c]..starts[c + 1]]) |i| {
                            const d = @as(V, from[i]) - inside;
                            if (dot(d, d) < best) {
                                best = dot(d, d);
                                o.* = i;
                            }
                        }
                    }
                }
            }
            const reached = @as(f32, @floatFromInt(ring)) * side;
            if (best <= reached * reached) break;
        }
    }
    return true;
}

/// Dónde entra una recta en una malla y dónde sale, en veces `direction`: por la
/// mitad pasaría un hueso. Sin salida, los dos son la entrada.
export fn edilpir_through(
    positions: [*]const P,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    origin: *const P,
    direction: *const P,
    out: *[2]f32,
) bool {
    const o: V = origin.*;
    const d: V = direction.*;
    const inf = std.math.inf(f32);
    // Lo más cercano por delante y por detrás de la superficie: [entra, sale].
    var best: [2][2]f32 = .{ .{ inf, inf }, .{ inf, inf } };
    var low: V = splat(inf);
    var high: V = splat(-inf);
    for (triangles[0..triangle_count]) |t| for (t) |i| {
        low = @min(low, @as(V, positions[i]));
        high = @max(high, @as(V, positions[i]));
    };
    const reach = 3e-4 * m.length(high - low) / @max(m.length(d), 1e-30);
    // La segunda vuelta busca la salida, ya con la entrada decidida.
    for (0..2) |round| {
        const start = @min(best[0][0], best[0][1]);
        if (round == 1 and start == inf) return false;
        // Con el ojo muy lejos cuenta el tamaño de la malla, no la distancia.
        const from = if (round == 0) 0 else start + @min(start * 1e-4, reach);
        for (triangles[0..triangle_count]) |t| {
            const a: V = positions[t[0]];
            const e1 = @as(V, positions[t[1]]) - a;
            const e2 = @as(V, positions[t[2]]) - a;
            const q = m.cross(d, e2);
            const det = dot(e1, q);
            if (det == 0) continue;
            const s = o - a;
            const u = dot(s, q) / det;
            const r = m.cross(s, e1);
            const v = dot(d, r) / det;
            const at = dot(e2, r) / det;
            if (u < 0 or v < 0 or u + v > 1 or !(at > from)) continue;
            const side = @intFromBool(det < 0);
            best[round][side] = @min(best[round][side], at);
        }
    }
    const side = @intFromBool(best[0][1] < best[0][0]);
    const end = best[1][1 - @as(usize, side)];
    out.* = .{ best[0][side], if (end == inf) best[0][side] else end };
    return true;
}

// ------------------------------------------------------------------- alcanzar

const longest = 32;

/// Gira el hueso `last` y los `length - 1` que lo preceden para que su punta
/// llegue a `goal`, o lo más cerca que pueda. Los demás conservan su giro.
export fn edilpir_reach(joints: [*]Joint, count: usize, last: usize, length: usize, goal: *const P) void {
    // Del primero al último.
    var chain: [longest]usize = undefined;
    var n: usize = 0;
    var next: u32 = @intCast(last);
    while (next != none and n < @min(length, longest)) : (next = joints[next].parent) {
        chain[longest - 1 - n] = next;
        n += 1;
    }
    const bones = chain[longest - n ..];
    std.debug.assert(count > last and n > 0);

    // Dónde está ahora cada articulación, y la punta.
    var parent: Affine = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
    var above = joints[bones[0]].parent;
    while (above != none) : (above = joints[above].parent) parent = compose(&local(&joints[above]), &parent);
    var points: [longest + 1]V = undefined;
    var sizes: [longest]f32 = undefined;
    var place = parent;
    for (bones, 0..) |b, i| {
        points[i] = m.point(&place, joints[b].head);
        place = compose(&place, &local(&joints[b]));
    }
    points[n] = m.point(&place, joints[last].tail);
    var total: f32 = 0;
    for (sizes[0..n], points[0..n], points[1 .. n + 1]) |*s, a, b| {
        s.* = m.length(b - a);
        total += s.*;
    }
    const root = points[0];
    const target: V = goal.*;
    const way = target - root;
    const far = m.length(way);
    if (!(total > 0) or !std.math.isFinite(far) or far < total * 1e-6) return;

    if (far >= total) {
        // No llega: se estira hacia allí.
        for (0..n) |i| points[i + 1] = points[i] + way * splat(sizes[i] / far);
    } else {
        straight: {
            // Una cadena recta que apunta al destino no sabría hacia dónde doblarse.
            for (points[1..n]) |p| {
                const off = m.cross(p - root, way);
                if (m.length(off) > total * far * 1e-3) break :straight;
            }
            const axis: V = if (@abs(way[2]) < 0.9 * far) .{ 0, 0, 1 } else .{ 0, 1, 0 };
            const side = m.normalize(axis - way * splat(dot(axis, way) / (far * far)));
            for (points[1..n]) |*p| p.* += side * splat(total * 0.05);
        }
        for (0..40) |_| {
            points[n] = target;
            var i = n;
            while (i > 0) : (i -= 1) points[i - 1] = points[i] + m.normalize(points[i - 1] - points[i]) * splat(sizes[i - 1]);
            points[0] = root;
            for (0..n) |k| points[k + 1] = points[k] + m.normalize(points[k + 1] - points[k]) * splat(sizes[k]);
            if (m.length(points[n] - target) < total * 1e-4) break;
        }
    }

    // De las posiciones a los giros: cada hueso, lo justo para apuntar al siguiente.
    for (bones, 0..) |b, i| {
        const j = &joints[b];
        const end: P = if (i + 1 < n) joints[bones[i + 1]].head else j.tail;
        const own = local(j);
        // Todo en el espacio del padre, que no se deforma.
        const now = m.point(&own, end) - @as(V, j.head);
        var back: Affine = undefined;
        if (!m.inverse(&parent, &back)) return;
        const wanted = m.vector(&back, points[i + 1] - points[i]);
        const turned = compose(&between(now, wanted), &own);
        var angles: P = undefined;
        m.euler(&turned, &angles);
        if (m.finite(angles)) m.nearestTurn(&angles, &j.turn, &j.turn);
        parent = compose(&parent, &local(j));
    }
}

/// El menor giro que lleva una dirección a otra.
fn between(from: V, to: V) Affine {
    const a = m.normalize(from);
    const b = m.normalize(to);
    const c = dot(a, b);
    var axis = m.cross(a, b);
    var out: Affine = undefined;
    if (c < -0.9999) {
        // Media vuelta: vale cualquier eje perpendicular.
        axis = m.normalize(m.cross(a, if (@abs(a[0]) < 0.8) V{ 1, 0, 0 } else V{ 0, 1, 0 }));
        for (0..3) |k| {
            var e = m.zero;
            e[k] = 1;
            out[k] = axis * splat(2 * axis[k]) - e;
        }
    } else {
        const f = 1.0 / (1.0 + c);
        for (0..3) |k| {
            var e = m.zero;
            e[k] = 1;
            out[k] = e * splat(c) + m.cross(axis, e) + axis * splat(axis[k] * f);
        }
    }
    out[3] = .{ 0, 0, 0 };
    return out;
}

// -------------------------------------------------------------------- pruebas

const testing = std.testing;

fn arm() [3]Joint {
    return .{
        .{ .parent = none, .head = .{ 0, 0, 0 }, .tail = .{ 1, 0, 0 }, .turn = .{ 0, 0, 0 } },
        .{ .parent = 0, .head = .{ 1, 0, 0 }, .tail = .{ 2, 0, 0 }, .turn = .{ 0, 0, 0 } },
        .{ .parent = 1, .head = .{ 2, 0, 0 }, .tail = .{ 2.5, 0, 0 }, .turn = .{ 0, 0, 0 } },
    };
}

fn tip(joints: []const Joint) V {
    var all: [8]Affine = undefined;
    edilpir_bones_pose(joints.ptr, joints.len, &all);
    return m.point(&all[joints.len - 1], joints[joints.len - 1].tail);
}

test "los hijos siguen al padre" {
    var a = arm();
    a[0].turn[2] = std.math.pi / 2.0;
    try testing.expect(m.length(tip(&a) - V{ 0, 2.5, 0 }) < 1e-5);
    a[1].turn[2] = -std.math.pi / 2.0;
    try testing.expect(m.length(tip(&a) - V{ 1.5, 1, 0 }) < 1e-5);
}

test "la punta llega a donde se le pide" {
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for (0..500) |round| {
        var a = arm();
        if (round % 2 == 0) for (&a) |*j| {
            for (&j.turn) |*t| t.* = r.float(f32) - 0.5;
        };
        const goal: P = .{ r.float(f32) * 2 - 1, r.float(f32) * 2 - 1, r.float(f32) * 2 - 1 };
        const first = a[0].turn;
        const length = 2 + round % 2;
        edilpir_reach(&a, 3, 2, length, &goal);
        if (length == 2) {
            try testing.expectEqual(first, a[0].turn);
        } else if (m.length(goal) > 0.6) {
            try testing.expect(m.length(tip(&a) - @as(V, goal)) < 0.02);
        }
    }
    // En línea recta con el destino, por detrás y fuera de su alcance.
    for ([_]P{ .{ 1.8, 0, 0 }, .{ -2, 0, 0 } }) |goal| {
        var a = arm();
        edilpir_reach(&a, 3, 2, 3, &goal);
        try testing.expect(m.length(tip(&a) - @as(V, goal)) < 0.02);
    }
    var a = arm();
    edilpir_reach(&a, 3, 2, 3, &.{ 0, 100, 0 });
    try testing.expect(m.length(tip(&a) - V{ 0, 2.5, 0 }) < 1e-3);
}

test "reparto y deformación de un tubo" {
    // Un tubo cuadrado a lo largo de X con anillos cada 0,1.
    var positions: [26 * 4]P = undefined;
    var triangles: [25 * 8][3]u32 = undefined;
    for (0..26) |i| for (0..4) |k| {
        const x = @as(f32, @floatFromInt(i)) * 0.1;
        const y: f32 = if (k == 1 or k == 2) 0.2 else -0.2;
        const z: f32 = if (k >= 2) 0.2 else -0.2;
        positions[i * 4 + k] = .{ x, y, z };
        if (i == 25) continue;
        const v: u32 = @intCast(i * 4);
        const s: u32 = @intCast(k);
        const e = (s + 1) % 4;
        triangles[(i * 4 + k) * 2] = .{ v + s, v + s + 4, v + e };
        triangles[(i * 4 + k) * 2 + 1] = .{ v + e, v + s + 4, v + e + 4 };
    };
    var ends: [2]f32 = undefined;
    try testing.expect(edilpir_through(&positions, &triangles, triangles.len, &.{ 1.23, 0.05, 5 }, &.{ 0, 0, -1 }, &ends));
    try testing.expect(@abs(ends[0] - 4.8) < 1e-5 and @abs(ends[1] - 5.2) < 1e-5);
    try testing.expect(!edilpir_through(&positions, &triangles, triangles.len, &.{ 1.23, 0.5, 5 }, &.{ 0, 0, -1 }, &ends));
    var weights: [positions.len]Weight = undefined;
    var a = arm();
    try testing.expect(edilpir_bind(&positions, positions.len, &triangles, triangles.len, &a, 3, &weights));
    for (weights, 0..) |w, v| {
        try testing.expectApproxEqAbs(1, @reduce(.Add, @as(@Vector(4, f32), w.parts)), 1e-5);
        const x = positions[v][0];
        if (x < 0.4) try testing.expect(w.bones[0] == 0 and w.parts[0] > 0.8);
        if (x > 1.45 and x < 1.55) try testing.expect(w.bones[0] == 1);
        if (x > 2.4) try testing.expect(w.bones[0] == 2);
    }
    var matrices: [3]Affine = undefined;
    var moved: [positions.len]P = undefined;
    edilpir_bones_pose(&a, 3, &matrices);
    edilpir_skin(&positions, &weights, positions.len, &matrices, &moved);
    for (moved, positions) |p, q| try testing.expect(m.length(@as(V, p) - @as(V, q)) < 1e-5);
    a[1].turn[2] = std.math.pi / 2.0;
    edilpir_bones_pose(&a, 3, &matrices);
    edilpir_skin(&positions, &weights, positions.len, &matrices, &moved);
    try testing.expect(m.length(@as(V, moved[0]) - @as(V, positions[0])) < 0.05);
    try testing.expect(moved[positions.len - 1][1] > 1.3);
}

test "pintar conserva la suma y el orden, y borra del todo" {
    var weights: [40]Weight = undefined;
    var positions: [40]P = undefined;
    for (&weights, &positions, 0..) |*w, *p, i| {
        w.* = .{ .bones = .{ 0, 1, 2, 3 }, .parts = .{ 0.4, 0.3, 0.2, 0.1 } };
        p.* = .{ @as(f32, @floatFromInt(i)) * 0.1, 0, 0 };
    }
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..4000) |_| {
        const center: P = .{ r.float(f32) * 4, 0, 0 };
        _ = edilpir_paint(&weights, &positions, 40, &center, 0.5, r.uintLessThan(u8, 6), r.uintLessThan(u8, 6), r.float(f32), r.enumValue(Mode));
        for (weights) |w| {
            var sum: f32 = 0;
            for (w.parts, 0..) |p, i| {
                sum += p;
                try std.testing.expect(p >= 0 and (i == 0 or p <= w.parts[i - 1]) and w.bones[i] < 6);
            }
            try std.testing.expectApproxEqAbs(1, sum, 1e-5);
        }
    }
    const center: P = .{ 2, 0, 0 };
    try std.testing.expect(edilpir_paint(&weights, &positions, 40, &center, 0.05, 5, 0, 1, .add));
    try std.testing.expectApproxEqAbs(1, partOf(&weights[20], 5), 1e-6);
    try std.testing.expect(edilpir_paint(&weights, &positions, 40, &center, 0.05, 5, 0, 1, .remove));
    try std.testing.expectApproxEqAbs(1, partOf(&weights[20], 0), 1e-6);
    try std.testing.expect(!edilpir_paint(&weights, &positions, 40, &.{ 9, 0, 0 }, 0.05, 5, 0, 1, .add));
}

test "el vértice más cercano es el de la búsqueda completa" {
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    for ([_]usize{ 1, 2, 30, 700 }) |count| {
        var from: [700]P = undefined;
        for (&from) |*p| p.* = .{ r.floatNorm(f32), r.float(f32) * 0.01, r.floatNorm(f32) };
        var to: [200]P = undefined;
        for (&to) |*p| p.* = .{ r.floatNorm(f32) * 2, r.float(f32), r.floatNorm(f32) };
        var out: [200]u32 = undefined;
        try std.testing.expect(edilpir_nearest(&from, count, &to, 200, &out));
        const away = struct {
            fn away(a: P, b: P) f32 {
                return m.length(@as(V, a) - @as(V, b));
            }
        }.away;
        for (to, out) |p, found| {
            var best = std.math.inf(f32);
            for (from[0..count]) |q| best = @min(best, away(p, q));
            // Los de fuera de la caja se acercan antes a ella, así que son aproximados.
            const slack: f32 = if (p[1] <= 0.01 and @abs(p[0]) < 1 and @abs(p[2]) < 1 and count == 700) 1e-6 else 3;
            try std.testing.expect(away(p, from[found]) <= best + slack);
        }
    }
}
