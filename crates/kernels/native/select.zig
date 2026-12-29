//! Modo edición: qué vértices, aristas y caras están elegidos, cuál hay bajo el ratón
//! y con qué marcas se dibujan.
//!
//! Las listas de elegidos van en orden y sin repetidos. Las aristas se guardan por sus
//! vértices, el menor primero, para que sigan valiendo si cambia la malla.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const Camera = @import("view.zig").Camera;
const F2 = @import("view.zig").F2;
const V = m.V;
const P = m.P;
const splat = m.splat;
const a = memory.a;
const must = memory.must;

/// Elementos que hace cada parte cuando hay muchos.
const grain = 1 << 14;

/// `body(context, parte, desde, hasta)` con todos, repartidos entre hilos.
fn split(n: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) void {
    tasks.split(tasks.Pool.shared(), n, grain, context, body);
}

const Edge = [2]u32;
const Mode = enum(u32) { vertex, edge, face };

/// Distancia en píxeles a la que se puede acertar un vértice o arista.
const reach = 12;
/// Parte de cada extremo de una arista que no cuenta para saber si se ve.
const edge_tip = 0.1;
const chosen_color = 0xFFA028;
const wire_color = 0x14161A;

/// `Mark` de `raster.zig`.
const Mark = extern struct {
    from: P,
    to: P,
    color: u32,
    width: u8,

    fn dot(at: V, color: u32, width: u8) Mark {
        return .{ .from = at, .to = at, .color = color, .width = width };
    }
};

/// La malla que se edita y sus elementos.
const Model = extern struct {
    positions: [*]const P,
    count: usize,
    /// Vértices de todas las caras, seguidos, y dónde acaba cada una.
    corners: [*]const u32,
    ends: [*]const u32,
    face_count: usize,
    /// En orden.
    edges: [*]const Edge,
    edge_count: usize,
    /// Cada cara de `n` lados ocupa `n - 2` seguidos.
    triangles: [*]const [3]u32,
    triangle_count: usize,
    to_world: m.Affine,

    fn at(s: *const Model, v: u32) V {
        return m.point(&s.to_world, s.positions[v]);
    }

    fn firstTriangle(s: *const Model, f: usize) usize {
        return if (f == 0) 0 else s.ends[f - 1] - 2 * f;
    }

    fn face(s: *const Model, f: usize) []const u32 {
        return s.corners[if (f == 0) 0 else s.ends[f - 1]..s.ends[f]];
    }

    /// Dónde empiezan en `edges` las de cada vértice menor.
    fn edgeStarts(s: *const Model) []const u32 {
        const starts = must(a.alloc(u32, s.count + 1));
        var next: usize = 0;
        for (s.edges[0..s.edge_count], 0..) |e, i| {
            while (next <= e[0]) : (next += 1) starts[next] = @intCast(i);
        }
        @memset(starts[next..], @intCast(s.edge_count));
        return starts;
    }

    /// El número de una arista. Las de cada vértice son casi siempre muy pocas.
    inline fn edgeNear(s: *const Model, starts: []const u32, e: Edge) ?usize {
        for (starts[e[0]]..starts[e[0] + 1]) |i| if (s.edges[i][1] == e[1]) return i;
        return null;
    }

    fn order(x: Edge, y: Edge) std.math.Order {
        const first = std.math.order(x[0], y[0]);
        return if (first == .eq) std.math.order(x[1], y[1]) else first;
    }

    /// Lado de una cara, como se guardan las aristas.
    fn side(own: []const u32, i: usize) Edge {
        const x = own[i];
        const y = own[if (i + 1 == own.len) 0 else i + 1];
        return .{ @min(x, y), @max(x, y) };
    }

    fn size(s: *const Model, mode: Mode) usize {
        return switch (mode) {
            .vertex => s.count,
            .edge => s.edge_count,
            .face => s.face_count,
        };
    }
};

/// Lo elegido, en el modo en el que se ha elegido.
const Chosen = extern struct {
    mode: Mode,
    /// Vértices, aristas (dos números cada una) o caras.
    items: [*]const u32,
    count: usize,

    /// Una marca por elemento del modo. Se salta los que ya no están en la malla.
    fn marks(c: *const Chosen, s: *const Model) []bool {
        const on = flags(s.size(c.mode));
        const Context = struct { c: *const Chosen, s: *const Model, on: []bool };
        split(c.count, Context{ .c = c, .s = s, .on = on }, struct {
            fn part(x: Context, _: usize, from: usize, to: usize) void {
                if (x.c.mode != .edge) {
                    for (x.c.items[from..to]) |i| if (i < x.on.len) set(&x.on[i]);
                    return;
                }
                if (from == to) return;
                // Las dos listas van en orden: se recorren a la vez.
                const items: [*]const Edge = @ptrCast(x.c.items);
                const edges = x.s.edges[0..x.s.edge_count];
                var at = std.sort.lowerBound(Edge, edges, items[from], Model.order);
                for (items[from..to]) |e| {
                    while (at < edges.len and Model.order(edges[at], e) == .lt) at += 1;
                    if (at < edges.len and Model.order(edges[at], e) == .eq) set(&x.on[at]);
                }
            }
        }.part);
        return on;
    }
};

/// Varios hilos pueden marcar lo mismo a la vez.
inline fn set(on: *bool) void {
    @atomicStore(bool, on, true, .monotonic);
}

fn flags(n: usize) []bool {
    const on = must(a.alloc(bool, n));
    @memset(on, false);
    return on;
}

/// Expresa lo elegido como elementos de otro modo. Al pasar a más detalle, los que
/// forman parte de lo elegido; a menos, los que están enteros.
fn converted(s: *const Model, c: *const Chosen, want: Mode) []bool {
    const own = c.marks(s);
    if (want == c.mode) return own;
    defer a.free(own);
    const out = flags(s.size(want));
    const sides = want == .edge and c.mode == .face or want == .face and c.mode == .edge;
    const starts: []const u32 = if (sides) s.edgeStarts() else &.{};
    defer a.free(starts);
    const Context = struct { s: *const Model, own: []const bool, out: []bool, starts: []const u32 };
    const x: Context = .{ .s = s, .own = own, .out = out, .starts = starts };
    const Parts = struct {
        fn edgePoints(k: Context, _: usize, from: usize, to: usize) void {
            for (k.own[from..to], k.s.edges[from..to]) |on, e| if (on) for (e) |v| set(&k.out[v]);
        }
        fn facePoints(k: Context, _: usize, from: usize, to: usize) void {
            for (k.own[from..to], from..) |on, f| if (on) for (k.s.face(f)) |v| set(&k.out[v]);
        }
        fn pointEdges(k: Context, _: usize, from: usize, to: usize) void {
            for (k.s.edges[from..to], k.out[from..to]) |e, *on| on.* = k.own[e[0]] and k.own[e[1]];
        }
        fn faceEdges(k: Context, _: usize, from: usize, to: usize) void {
            for (k.own[from..to], from..) |on, f| if (on) {
                const face = k.s.face(f);
                for (0..face.len) |i| if (k.s.edgeNear(k.starts, Model.side(face, i))) |e| set(&k.out[e]);
            };
        }
        fn pointFaces(k: Context, _: usize, from: usize, to: usize) void {
            for (k.out[from..to], from..) |*on, f| on.* = for (k.s.face(f)) |v| {
                if (!k.own[v]) break false;
            } else true;
        }
        fn edgeFaces(k: Context, _: usize, from: usize, to: usize) void {
            for (k.out[from..to], from..) |*on, f| {
                const face = k.s.face(f);
                on.* = for (0..face.len) |i| {
                    const e = k.s.edgeNear(k.starts, Model.side(face, i)) orelse break false;
                    if (!k.own[e]) break false;
                } else true;
            }
        }
    };
    switch (want) {
        .vertex => if (c.mode == .edge) split(own.len, x, Parts.edgePoints) else split(own.len, x, Parts.facePoints),
        .edge => if (c.mode == .vertex) split(out.len, x, Parts.pointEdges) else split(own.len, x, Parts.faceEdges),
        .face => if (c.mode == .vertex) split(out.len, x, Parts.pointFaces) else split(out.len, x, Parts.edgeFaces),
    }
    return out;
}

/// Números de los elementos de `want` que corresponden a lo elegido, en orden.
/// Devuelve cuántos. Caben todos los de la malla.
export fn edilpir_select_as(s: *const Model, c: *const Chosen, want: Mode, out: [*]u32) usize {
    const on = converted(s, c, want);
    defer a.free(on);
    return gather(on, out);
}

fn gather(on: []const bool, out: [*]u32) usize {
    var n: usize = 0;
    for (on, 0..) |x, i| if (x) {
        out[n] = @intCast(i);
        n += 1;
    };
    return n;
}

// ------------------------------------------------------------------- acertar

/// Desde dónde se señala, en píxeles.
const Pointer = extern struct { camera: Camera, size: F2, mouse: F2 };

/// Cuánto hay que avanzar por un rayo para tocar un triángulo.
fn hit(s: *const Model, t: [3]u32, origin: V, ray: V) ?f32 {
    const x = s.at(t[0]);
    const e1 = s.at(t[1]) - x;
    const e2 = s.at(t[2]) - x;
    const o = origin - x;
    const p = m.cross(ray, e2);
    const inverse = 1 / m.dot(e1, p);
    const u = m.dot(o, p) * inverse;
    const q = m.cross(o, e1);
    const v = m.dot(ray, q) * inverse;
    const far = m.dot(e2, q) * inverse;
    return if (u >= 0 and v >= 0 and u + v <= 1 and far > 0) far else null;
}

/// Si desde el ojo se ve un punto que está en la propia malla.
fn visible(s: *const Model, c: *const Camera, p: V) bool {
    const eye: V = c.eye;
    const before = 1 - 0.002 * m.narrowing(c.tan_half_fov);
    // El propio elemento está en 1.
    const Context = struct { s: *const Model, eye: V, ray: V, before: f32, hidden: std.atomic.Value(bool) = .init(false) };
    var x: Context = .{ .s = s, .eye = eye, .ray = p - eye, .before = before };
    split(s.triangle_count, &x, struct {
        fn part(k: *Context, _: usize, from: usize, to: usize) void {
            if (k.hidden.load(.monotonic)) return;
            for (k.s.triangles[from..to]) |t| if (hit(k.s, t, k.eye, k.ray)) |far| {
                if (far <= k.before) return k.hidden.store(true, .monotonic);
            };
        }
    }.part);
    return !x.hidden.raw;
}

const Near = struct { distance: f32, point: V, index: u32 };

/// Los más cercanos al ratón, en orden.
const Nearest = struct {
    list: [24]Near = undefined,
    count: usize = 0,

    fn add(n: *Nearest, new: Near) void {
        if (!(new.distance < reach)) return;
        var i = n.count;
        while (i > 0 and n.list[i - 1].distance > new.distance) i -= 1;
        if (i == n.list.len) return;
        if (n.count < n.list.len) n.count += 1;
        std.mem.copyBackwards(Near, n.list[i + 1 .. n.count], n.list[i .. n.count - 1]);
        n.list[i] = new;
    }
};

/// Lo que se ve bajo el ratón. Falso si no hay nada.
export fn edilpir_select_pick(s: *const Model, p: *const Pointer, mode: Mode, out: *u32) bool {
    const c = &p.camera;
    const mouse = p.mouse;
    var near: Nearest = .{};
    switch (mode) {
        .vertex => for (0..s.count) |i| {
            const at = s.at(@intCast(i));
            const on = c.project(at, p.size) orelse continue;
            const distance = std.math.hypot(on[0] - mouse[0], on[1] - mouse[1]);
            near.add(.{ .distance = distance, .point = at, .index = @intCast(i) });
        },
        .edge => for (s.edges[0..s.edge_count], 0..) |e, i| {
            const x = s.at(e[0]);
            const y = s.at(e[1]);
            const from = c.project(x, p.size) orelse continue;
            const to = c.project(y, p.size) orelse continue;
            const dx = to[0] - from[0];
            const dy = to[1] - from[1];
            const along = ((mouse[0] - from[0]) * dx + (mouse[1] - from[1]) * dy) / @max(dx * dx + dy * dy, 1e-6);
            const t = std.math.clamp(along, 0, 1);
            const distance = std.math.hypot(from[0] + dx * t - mouse[0], from[1] + dy * t - mouse[1]);
            // De proporción en pantalla a proporción en el espacio.
            const close = t * c.depth(x);
            const far = (1 - t) * c.depth(y);
            near.add(.{ .distance = distance, .point = x + (y - x) * splat(close / (close + far)), .index = @intCast(i) });
        },
        .face => {
            const unit = 2 * c.tan_half_fov / p.size[1];
            const ray = @as(V, c.forward) + @as(V, c.right) * splat((mouse[0] - p.size[0] * 0.5) * unit) -
                @as(V, c.up) * splat((mouse[1] - p.size[1] * 0.5) * unit);
            var least = std.math.inf(f32);
            var first: ?usize = null;
            for (s.triangles[0..s.triangle_count], 0..) |t, i| if (hit(s, t, c.eye, ray)) |far| {
                if (far < least) {
                    least = far;
                    first = i;
                }
            };
            const triangle = first orelse return false;
            var end: usize = 0;
            for (0..s.face_count) |f| {
                end += s.face(f).len - 2;
                if (triangle < end) {
                    out.* = @intCast(f);
                    return true;
                }
            }
            return false;
        },
    }
    for (near.list[0..near.count]) |n| if (visible(s, c, n.point)) {
        out.* = n.index;
        return true;
    };
    return false;
}

// -------------------------------------------------------------------- marcas

/// Marcas para saber qué elementos se ven: una por vértice o arista y dos por cara, en
/// su centro y en su primer triángulo, porque el centro de una cara cóncava puede
/// quedar fuera de ella.
export fn edilpir_select_probes(s: *const Model, mode: Mode, out: [*]Mark) void {
    const mean = struct {
        fn mean(own: *const Model, list: []const u32) V {
            var sum = m.zero;
            for (list) |v| sum += own.at(v);
            return sum / splat(@floatFromInt(list.len));
        }
    }.mean;
    const Context = struct { s: *const Model, out: [*]Mark };
    const x: Context = .{ .s = s, .out = out };
    switch (mode) {
        .vertex => split(s.count, x, struct {
            fn part(k: Context, _: usize, from: usize, to: usize) void {
                for (from..to) |v| k.out[v] = .dot(k.s.at(@intCast(v)), chosen_color, 3);
            }
        }.part),
        // Sin las puntas: las de una arista oculta asoman en la silueta.
        .edge => split(s.edge_count, x, struct {
            fn part(k: Context, _: usize, from: usize, to: usize) void {
                for (k.s.edges[from..to], k.out[from..to]) |e, *mark| {
                    const start = k.s.at(e[0]);
                    const end = k.s.at(e[1]);
                    const tip = (end - start) * splat(edge_tip);
                    mark.* = .{ .from = start + tip, .to = end - tip, .color = chosen_color, .width = 1 };
                }
            }
        }.part),
        .face => split(s.face_count, x, struct {
            fn part(k: Context, _: usize, from: usize, to: usize) void {
                for (from..to) |f| {
                    k.out[f * 2] = .dot(mean(k.s, k.s.face(f)), chosen_color, 3);
                    k.out[f * 2 + 1] = .dot(mean(k.s, &k.s.triangles[k.s.firstTriangle(f)]), chosen_color, 3);
                }
            }
        }.part),
    }
}

/// Números de los elementos cuyas marcas se ven y están enteras dentro de un recuadro
/// de la vista: izquierda, arriba, derecha y abajo, en píxeles enteros.
export fn edilpir_select_inside(mode: Mode, probes: [*]const Mark, seen: [*]const bool, count: usize, c: *const Camera, size: *const F2, box: *const [4]f32, out: [*]u32) usize {
    const whole = struct {
        fn in(camera: *const Camera, own: F2, r: *const [4]f32, p: V) bool {
            const at = camera.project(p, own) orelse return false;
            return at[0] >= @max(r[0], 0) and at[1] >= @max(r[1], 0) and at[0] < r[2] and at[1] < r[3];
        }
        fn whole(camera: *const Camera, own: F2, r: *const [4]f32, mark: *const Mark) bool {
            // Recupera las puntas quitadas; en un punto no hay nada que recuperar.
            const from: V = mark.from;
            const to: V = mark.to;
            const tip = (to - from) * splat(edge_tip / (1.0 - 2.0 * edge_tip));
            return in(camera, own, r, from - tip) and in(camera, own, r, to + tip);
        }
    }.whole;
    const each: usize = if (mode == .face) 2 else 1;
    var n: usize = 0;
    for (0..count / each) |i| {
        const shown = seen[i * each] or (each == 2 and seen[i * 2 + 1]);
        if (shown and whole(c, size.*, box, &probes[i * each])) {
            out[n] = @intCast(i);
            n += 1;
        }
    }
    return n;
}

/// Por triángulo, si es de una cara elegida.
export fn edilpir_select_lit(s: *const Model, c: *const Chosen, out: [*]bool) void {
    const on = converted(s, c, .face);
    defer a.free(on);
    const Context = struct { s: *const Model, on: []const bool, out: [*]bool };
    split(on.len, Context{ .s = s, .on = on, .out = out }, struct {
        fn part(k: Context, _: usize, from: usize, to: usize) void {
            for (k.on[from..to], from..) |x, f| @memset(k.out[k.s.firstTriangle(f)..k.s.firstTriangle(f + 1)], x);
        }
    }.part);
}

/// Todas las aristas y, si se eligen vértices, también ellos. Devuelve cuántas marcas
/// son: como mucho, una por arista y otra por vértice.
export fn edilpir_select_marks(s: *const Model, c: *const Chosen, out: [*]Mark) usize {
    const on = converted(s, c, .edge);
    defer a.free(on);
    paint(on, s, out, struct {
        fn mark(own: *const Model, i: usize, x: bool) Mark {
            const e = own.edges[i];
            return .{ .from = own.at(e[0]), .to = own.at(e[1]), .color = if (x) chosen_color else wire_color, .width = if (x) 2 else 1 };
        }
    }.mark);
    if (c.mode != .vertex) return on.len;
    const points = c.marks(s);
    defer a.free(points);
    paint(points, s, out + on.len, struct {
        fn mark(own: *const Model, i: usize, x: bool) Mark {
            return .dot(own.at(@intCast(i)), if (x) chosen_color else wire_color, if (x) 7 else 5);
        }
    }.mark);
    return on.len + points.len;
}

/// Una marca por elemento. Lo elegido, al final para que quede encima.
fn paint(on: []const bool, s: *const Model, out: [*]Mark, comptime mark: fn (*const Model, usize, bool) Mark) void {
    const Context = struct { on: []const bool, s: *const Model, out: [*]Mark, chosen: [tasks.most_parts + 1]usize = @splat(0) };
    var x: Context = .{ .on = on, .s = s, .out = out };
    split(on.len, &x, struct {
        fn count(k: *Context, i: usize, from: usize, to: usize) void {
            var n: usize = 0;
            for (k.on[from..to]) |y| n += @intFromBool(y);
            k.chosen[i + 1] = n;
        }
    }.count);
    for (1..x.chosen.len) |i| x.chosen[i] += x.chosen[i - 1];
    split(on.len, &x, struct {
        fn put(k: *Context, i: usize, from: usize, to: usize) void {
            var last = k.on.len - k.chosen[tasks.most_parts] + k.chosen[i];
            var first = from - k.chosen[i];
            for (k.on[from..to], from..) |y, e| {
                const at = if (y) &last else &first;
                k.out[at.*] = mark(k.s, e, y);
                at.* += 1;
            }
        }
    }.put);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Dos cuadrados que comparten una arista: 0-1-4-3 y 1-2-5-4.
const sample: Model = .{
    .positions = &[_]P{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ -1, 1, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } },
    .count = 6,
    .corners = &[_]u32{ 0, 1, 4, 3, 1, 2, 5, 4 },
    .ends = &[_]u32{ 4, 8 },
    .face_count = 2,
    .edges = &[_]Edge{ .{ 0, 1 }, .{ 0, 3 }, .{ 1, 2 }, .{ 1, 4 }, .{ 2, 5 }, .{ 3, 4 }, .{ 4, 5 } },
    .edge_count = 7,
    .triangles = &[_][3]u32{ .{ 0, 1, 4 }, .{ 0, 4, 3 }, .{ 1, 2, 5 }, .{ 1, 5, 4 } },
    .triangle_count = 4,
    .to_world = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } },
};

const front: Camera = .{ .eye = .{ 0, 0.5, 4 }, .right = .{ 1, 0, 0 }, .up = .{ 0, 1, 0 }, .forward = .{ 0, 0, -1 }, .tan_half_fov = 0.5, .near = 0.01 };

fn expectAs(mode: Mode, items: []const u32, want: Mode, goal: []const u32) !void {
    var out: [7]u32 = undefined;
    const count = if (mode == .edge) items.len / 2 else items.len;
    const n = edilpir_select_as(&sample, &.{ .mode = mode, .items = items.ptr, .count = count }, want, &out);
    try testing.expectEqualSlices(u32, goal, out[0..n]);
}

test "lo elegido se pasa de un modo a otro" {
    try expectAs(.face, &.{0}, .vertex, &.{ 0, 1, 3, 4 });
    try expectAs(.face, &.{1}, .edge, &.{ 2, 3, 4, 6 });
    try expectAs(.vertex, &.{ 0, 1, 3, 4, 5 }, .face, &.{0});
    try expectAs(.vertex, &.{ 1, 4, 5 }, .edge, &.{ 3, 6 });
    try expectAs(.edge, &.{ 0, 1, 0, 3, 1, 4, 3, 4 }, .face, &.{0});
    try expectAs(.edge, &.{ 1, 4 }, .vertex, &.{ 1, 4 });
    try expectAs(.edge, &.{}, .vertex, &.{});
    // Lo que ya no existe no cuenta.
    try expectAs(.edge, &.{ 0, 5, 1, 4 }, .edge, &.{3});
    try expectAs(.vertex, &.{ 2, 99 }, .vertex, &.{2});
}

test "se acierta lo que está bajo el ratón y no lo que está tapado" {
    var p: Pointer = .{ .camera = front, .size = .{ 400, 400 }, .mouse = undefined };
    var found: u32 = undefined;
    const middle = front.project(.{ 0, 0, 0 }, p.size).?;
    p.mouse = .{ middle[0] + 3, middle[1] - 2 };
    try testing.expect(edilpir_select_pick(&sample, &p, .vertex, &found) and found == 1);
    p.mouse[1] -= 40;
    try testing.expect(!edilpir_select_pick(&sample, &p, .vertex, &found));
    try testing.expect(edilpir_select_pick(&sample, &p, .edge, &found) and found == 3);
    try testing.expect(edilpir_select_pick(&sample, &p, .face, &found) and found == 1);
    p.mouse = .{ 5, 5 };
    for ([_]Mode{ .vertex, .edge, .face }) |mode| try testing.expect(!edilpir_select_pick(&sample, &p, mode, &found));

    // Un vértice detrás de las caras.
    var hidden = sample;
    var points: [7]P = undefined;
    @memcpy(points[0..6], sample.positions[0..6]);
    points[6] = .{ 0.5, 0.5, -1 };
    hidden.positions = &points;
    hidden.count = 7;
    p.mouse = front.project(points[6], p.size).?;
    try testing.expect(!edilpir_select_pick(&hidden, &p, .vertex, &found));
}

test "el recuadro coge lo que está entero dentro, y las marcas son las justas" {
    var marks: [13]Mark = undefined;
    var out: [7]u32 = undefined;
    edilpir_select_probes(&sample, .edge, &marks);
    const size: F2 = .{ 400, 400 };
    // La mitad izquierda.
    const box = [4]f32{ 0, 0, 205, 400 };
    const n = edilpir_select_inside(.edge, &marks, &@as([7]bool, @splat(true)), 7, &front, &size, &box, &out);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 3, 5 }, out[0..n]);
    edilpir_select_probes(&sample, .face, &marks);
    try testing.expectEqual(1, edilpir_select_inside(.face, &marks, &.{ false, true, false, false }, 4, &front, &size, &box, &out));

    const chosen: Chosen = .{ .mode = .vertex, .items = &[_]u32{ 1, 4 }, .count = 2 };
    try testing.expectEqual(13, edilpir_select_marks(&sample, &chosen, &marks));
    try testing.expect(marks[6].width == 2 and marks[5].width == 1 and marks[12].width == 7 and marks[7].width == 5);
    var lit: [4]bool = undefined;
    edilpir_select_lit(&sample, &.{ .mode = .face, .items = &[_]u32{1}, .count = 1 }, &lit);
    try testing.expectEqualSlices(bool, &.{ false, false, true, true }, &lit);
}
