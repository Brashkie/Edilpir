//! Modo edición: llegar de lo elegido a lo que tiene alrededor. Crecer, encoger, la pieza
//! entera, bucles y anillos; cuánto se lleva consigo lo que se mueve; relajar; y ajustar unos
//! puntos a la superficie de otro objeto o dejar caer uno sobre lo que tiene debajo.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const select = @import("select.zig");
const Shape = @import("collide.zig").Shape;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const a = memory.a;
const must = memory.must;
const Edge = select.Edge;
const Mode = select.Mode;
const Model = select.Model;
const Chosen = select.Chosen;
const none = std.math.maxInt(u32);

/// En el orden de los menús.
const How = enum(u32) { grow, shrink, linked, invert, loop, ring };

/// Las aristas de cada vértice y las caras de cada arista.
const Around = struct {
    starts: []u32,
    edges: []u32,
    /// Las dos primeras; `none` si no hay. Con más de dos, `many`.
    faces: [][2]u32,
    many: []bool,
    near: []const u32,

    fn of(s: *const Model) Around {
        const list = s.edges[0..s.edge_count];
        const starts = must(a.alloc(u32, s.count + 2));
        @memset(starts, 0);
        for (list) |e| for (e) |v| {
            starts[v + 2] += 1;
        };
        for (2..starts.len) |i| starts[i] += starts[i - 1];
        const edges = must(a.alloc(u32, list.len * 2));
        for (list, 0..) |e, i| for (e) |v| {
            edges[starts[v + 1]] = @intCast(i);
            starts[v + 1] += 1;
        };
        const faces = must(a.alloc([2]u32, list.len));
        @memset(faces, .{ none, none });
        const near = s.edgeStarts();
        const many = select.flags(list.len);
        for (0..s.face_count) |f| {
            const face = s.face(f);
            for (0..face.len) |i| if (s.edgeNear(near, Model.side(face, i))) |e| {
                const own = &faces[e];
                if (own[0] == none) own[0] = @intCast(f) else if (own[1] == none) own[1] = @intCast(f) else many[e] = true;
            };
        }
        return .{ .starts = starts, .edges = edges, .faces = faces, .many = many, .near = near };
    }

    fn free(o: *const Around) void {
        a.free(o.starts);
        a.free(o.edges);
        a.free(o.faces);
        a.free(o.many);
        a.free(o.near);
    }

    fn at(o: *const Around, v: u32) []const u32 {
        return o.edges[o.starts[v]..o.starts[v + 1]];
    }

    fn share(o: *const Around, x: u32, y: u32) bool {
        for (o.faces[x]) |f| if (f != none) for (o.faces[y]) |g| if (f == g) return true;
        return false;
    }

    /// Por dónde sigue una arista al pasar por un vértice: la de enfrente si se cruzan cuatro,
    /// y por el borde la otra del borde.
    fn onward(o: *const Around, e: u32, v: u32) ?u32 {
        const all = o.at(v);
        if (o.faces[e][1] == none) {
            var found: ?u32 = null;
            for (all) |x| if (x != e and o.faces[x][1] == none) {
                if (found != null) return null;
                found = x;
            };
            return found;
        }
        if (all.len != 4) return null;
        var found: ?u32 = null;
        for (all) |x| if (x != e and !o.share(x, e)) {
            if (found != null) return null;
            found = x;
        };
        return found;
    }
};

/// Aristas marcadas que aún no se han seguido.
const Walk = struct {
    on: []bool,
    list: std.ArrayListUnmanaged(u32) = .empty,

    fn of(on: []bool) Walk {
        var w: Walk = .{ .on = on };
        for (on, 0..) |x, i| if (x) must(w.list.append(a, @intCast(i)));
        return w;
    }
    fn add(w: *Walk, e: u32) void {
        if (w.on[e]) return;
        w.on[e] = true;
        must(w.list.append(a, e));
    }
};

/// Sigue cada arista marcada de un extremo a otro.
fn loops(s: *const Model, o: *const Around, on: []bool) void {
    var w: Walk = .of(on);
    defer w.list.deinit(a);
    while (w.list.pop()) |e| for (s.edges[e]) |v| if (o.onward(e, v)) |next| w.add(next);
}

/// Las aristas paralelas, de un cuadrado al siguiente. En `crossed`, los cuadrados.
fn rings(s: *const Model, o: *const Around, on: []bool, crossed: []bool) void {
    var w: Walk = .of(on);
    defer w.list.deinit(a);
    while (w.list.pop()) |e| {
        if (o.many[e]) continue;
        for (o.faces[e]) |f| if (f != none) {
            const face = s.face(f);
            if (face.len != 4) continue;
            for (0..4) |i| if (s.edgeNear(o.near, Model.side(face, i)) == @as(usize, e)) {
                crossed[f] = true;
                if (s.edgeNear(o.near, Model.side(face, (i + 2) % 4))) |other| w.add(@intCast(other));
                break;
            };
        };
    }
}

/// El vértice que da nombre a cada pieza suelta.
fn pieces(s: *const Model) []u32 {
    const names = must(a.alloc(u32, s.count));
    for (names, 0..) |*n, i| n.* = @intCast(i);
    const find = struct {
        fn find(list: []u32, v: u32) u32 {
            var x = v;
            while (list[x] != x) {
                list[x] = list[list[x]];
                x = list[x];
            }
            return x;
        }
    }.find;
    for (s.edges[0..s.edge_count]) |e| {
        const x = find(names, e[0]);
        const y = find(names, e[1]);
        names[@max(x, y)] = @min(x, y);
    }
    for (names, 0..) |*n, i| n.* = find(names, @intCast(i));
    return names;
}

/// Marca los elementos de un modo que tocan alguno de los vértices marcados.
fn touching(s: *const Model, mode: Mode, points: []const bool, out: []bool) void {
    switch (mode) {
        .vertex => for (s.edges[0..s.edge_count]) |e| {
            if (points[e[0]]) out[e[1]] = true;
            if (points[e[1]]) out[e[0]] = true;
        },
        .edge => for (s.edges[0..s.edge_count], out) |e, *x| {
            x.* = x.* or points[e[0]] or points[e[1]];
        },
        .face => for (out, 0..) |*x, f| {
            if (x.*) continue;
            x.* = for (s.face(f)) |v| {
                if (points[v]) break true;
            } else false;
        },
    }
}

fn grown(s: *const Model, mode: Mode, on: []bool) void {
    if (mode == .vertex) {
        const old = must(a.dupe(bool, on));
        defer a.free(old);
        return touching(s, mode, old, on);
    }
    const points = select.flags(s.count);
    defer a.free(points);
    for (on, 0..) |x, i| if (x) {
        const own: []const u32 = if (mode == .edge) &s.edges[i] else s.face(i);
        for (own) |v| points[v] = true;
    };
    touching(s, mode, points, on);
}

/// Lo que sale de extender lo elegido, como elementos de `want`. Devuelve cuántos; caben
/// todos los de la malla.
export fn edilpir_select_spread(s: *const Model, c: *const Chosen, how: How, want: Mode, out: [*]u32) usize {
    const on = switch (how) {
        .grow, .shrink, .invert => blk: {
            const own = select.converted(s, c, want);
            if (how != .grow) for (own) |*x| {
                x.* = !x.*;
            };
            if (how != .invert) grown(s, want, own);
            if (how == .shrink) for (own) |*x| {
                x.* = !x.*;
            };
            break :blk own;
        },
        .linked => blk: {
            const points = select.converted(s, c, .vertex);
            defer a.free(points);
            const names = pieces(s);
            defer a.free(names);
            const whole = select.flags(s.count);
            defer a.free(whole);
            for (points, names) |x, n| if (x) {
                whole[n] = true;
            };
            for (points, names) |*x, n| x.* = whole[n];
            const own = select.flags(switch (want) {
                .vertex => s.count,
                .edge => s.edge_count,
                .face => s.face_count,
            });
            if (want == .vertex) @memcpy(own, points) else touching(s, want, points, own);
            break :blk own;
        },
        .loop, .ring => blk: {
            const around: Around = .of(s);
            defer around.free();
            const edges = select.converted(s, c, .edge);
            // Entre caras, la dirección la dan las aristas que comparten las elegidas.
            if (c.mode == .face) {
                const faces = c.marks(s);
                defer a.free(faces);
                var shared = false;
                for (edges, around.faces) |*x, f| {
                    x.* = x.* and f[1] != none and faces[f[0]] and faces[f[1]];
                    shared = shared or x.*;
                }
                // De una sola salen las dos tiras que se cruzan en ella.
                if (!shared) for (edges, around.faces) |*x, f| {
                    x.* = f[0] != none and faces[f[0]] or f[1] != none and faces[f[1]];
                };
            }
            if (want == .face) {
                defer a.free(edges);
                const crossed = select.flags(s.face_count);
                rings(s, &around, edges, crossed);
                break :blk crossed;
            }
            if (how == .loop) loops(s, &around, edges) else {
                const crossed = select.flags(s.face_count);
                defer a.free(crossed);
                rings(s, &around, edges, crossed);
            }
            if (want == .edge) break :blk edges;
            defer a.free(edges);
            const points = select.flags(s.count);
            for (edges, s.edges[0..s.edge_count]) |x, e| if (x) for (e) |v| {
                points[v] = true;
            };
            break :blk points;
        },
    };
    defer a.free(on);
    return select.gather(on, out);
}

/// El lado de una cara que está más cerca del ratón.
export fn edilpir_select_side(s: *const Model, p: *const select.Pointer, face: usize, out: *u32) bool {
    const near = s.edgeStarts();
    defer a.free(near);
    const own = s.face(face);
    var best = std.math.inf(f32);
    for (0..own.len) |i| {
        const e = Model.side(own, i);
        const from = p.camera.project(s.at(e[0]), p.size) orelse continue;
        const to = p.camera.project(s.at(e[1]), p.size) orelse continue;
        const dx = to[0] - from[0];
        const dy = to[1] - from[1];
        const t = std.math.clamp(((p.mouse[0] - from[0]) * dx + (p.mouse[1] - from[1]) * dy) / @max(dx * dx + dy * dy, 1e-6), 0, 1);
        const distance = std.math.hypot(from[0] + dx * t - p.mouse[0], from[1] + dy * t - p.mouse[1]);
        if (distance < best) if (s.edgeNear(near, e)) |x| {
            best = distance;
            out.* = @intCast(x);
        };
    }
    return best < std.math.inf(f32);
}

// ------------------------------------------------------------------ influencia

/// Hasta dónde llega lo que se mueve: los vértices a menos de `radius` de alguno elegido, en
/// el mundo, y cuánto le siguen (1 los elegidos, 0 en el borde). Solo cuentan los que están
/// unidos por la malla: mover un dedo no se lleva el de al lado. En orden; devuelve cuántos.
export fn edilpir_select_soft(s: *const Model, chosen: [*]const u32, count: usize, radius: f32, vertices: [*]u32, weights: [*]f32) usize {
    const Step = struct { far: f32, vertex: u32, from: u32 };
    const far = must(a.alloc(f32, s.count));
    defer a.free(far);
    @memset(far, std.math.inf(f32));
    const around = neighbors(s);
    defer around.free();
    var queue: std.PriorityQueue(Step, void, struct {
        fn order(_: void, x: Step, y: Step) std.math.Order {
            return std.math.order(x.far, y.far);
        }
    }.order) = .init(a, {});
    defer queue.deinit();
    for (chosen[0..count]) |v| {
        far[v] = 0;
        must(queue.add(.{ .far = 0, .vertex = v, .from = v }));
    }
    // Cada vértice hereda de un vecino el elegido que tiene más cerca, y mide hasta él en
    // línea recta: por las aristas saldría un rombo en vez de un círculo.
    while (queue.removeOrNull()) |x| {
        if (x.far > far[x.vertex]) continue;
        const start = s.at(x.from);
        for (around.of(x.vertex)) |v| {
            const d = m.length(s.at(v) - start);
            if (!(d < radius and d < far[v])) continue;
            far[v] = d;
            must(queue.add(.{ .far = d, .vertex = v, .from = x.from }));
        }
    }
    var n: usize = 0;
    for (far, 0..) |d, v| if (d < std.math.inf(f32)) {
        const t = if (d > 0) 1 - d / radius else 1;
        vertices[n] = @intCast(v);
        weights[n] = t * t * (3 - 2 * t);
        n += 1;
    };
    return n;
}

const Neighbors = struct {
    starts: []u32,
    list: []u32,

    fn of(n: *const Neighbors, v: u32) []const u32 {
        return n.list[n.starts[v]..n.starts[v + 1]];
    }
    fn free(n: *const Neighbors) void {
        a.free(n.starts);
        a.free(n.list);
    }
};

fn neighbors(s: *const Model) Neighbors {
    const starts = must(a.alloc(u32, s.count + 2));
    @memset(starts, 0);
    const edges = s.edges[0..s.edge_count];
    for (edges) |e| for (e) |v| {
        starts[v + 2] += 1;
    };
    for (2..starts.len) |i| starts[i] += starts[i - 1];
    const list = must(a.alloc(u32, edges.len * 2));
    for (edges) |e| for (e, 0..) |v, i| {
        list[starts[v + 1]] = e[1 - i];
        starts[v + 1] += 1;
    };
    return .{ .starts = starts, .list = list };
}

// --------------------------------------------------------------------- relajar

/// Lleva los vértices elegidos hacia la media de sus vecinos, varias veces. Después de cada
/// una se empuja un poco hacia fuera, para que la forma no encoja (Taubin, 1995). Los de un
/// borde solo miran a los del borde.
export fn edilpir_select_relax(s: *const Model, chosen: [*]const u32, count: usize, times: u32, out: [*]P) void {
    const around: Around = .of(s);
    defer around.free();
    const edge_of = select.flags(s.count);
    defer a.free(edge_of);
    for (s.edges[0..s.edge_count], around.faces) |e, f| if (f[1] == none) for (e) |v| {
        edge_of[v] = true;
    };
    @memcpy(out[0..s.count], s.positions[0..s.count]);
    const moved = must(a.alloc(V, count));
    defer a.free(moved);
    const Context = struct { s: *const Model, o: *const Around, border: []const bool, chosen: [*]const u32, from: [*]const P, moved: []V, pull: f32 };
    for (0..times * 2) |round| {
        const c: Context = .{ .s = s, .o = &around, .border = edge_of, .chosen = chosen, .from = out, .moved = moved, .pull = if (round % 2 == 0) 0.6 else -0.63 };
        tasks.split(tasks.Pool.shared(), count, 4096, &c, struct {
            fn part(k: *const Context, _: usize, from: usize, to: usize) void {
                for (k.chosen[from..to], k.moved[from..to]) |v, *o| {
                    const p: V = k.from[v];
                    var sum = m.zero;
                    var n: f32 = 0;
                    for (k.o.at(v)) |e| {
                        if (k.border[v] and k.o.faces[e][1] != none) continue;
                        const ends = k.s.edges[e];
                        sum += @as(V, k.from[if (ends[0] == v) ends[1] else ends[0]]);
                        n += 1;
                    }
                    o.* = if (n > 0) p + (sum / splat(n) - p) * splat(k.pull) else p;
                }
            }
        }.part);
        for (chosen[0..count], moved) |v, p| out[v] = p;
    }
}

// --------------------------------------------------------- sobre otros objetos

/// Un objeto entero, tal como está puesto.
const Piece = extern struct { positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize, to_world: m.Affine };

/// Lleva cada punto de un objeto al sitio más cercano de la superficie de otro, y lo deja a
/// `gap` de ella. Falso si el otro no tiene superficie.
export fn edilpir_reach_fit(own: *const Piece, to_local: *const m.Affine, other: *const Piece, gap: f32, out: [*]P) bool {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const points = must(arena.allocator().alloc(P, other.count));
    for (points, other.positions[0..other.count]) |*p, q| p.* = m.point(&other.to_world, q);
    const shape = must(Shape.init(arena.allocator(), points, other.triangles[0..other.triangle_count]));
    if (shape.triangles.len == 0) return false;
    const Context = struct { own: *const Piece, to_local: *const m.Affine, shape: *const Shape, gap: f32, out: [*]P, lost: std.atomic.Value(bool) = .init(false) };
    var c: Context = .{ .own = own, .to_local = to_local, .shape = &shape, .gap = gap, .out = out };
    tasks.split(tasks.Pool.shared(), own.count, 256, &c, struct {
        fn part(k: *Context, _: usize, from: usize, to: usize) void {
            for (k.own.positions[from..to], k.out[from..to]) |q, *o| {
                const p = m.point(&k.own.to_world, q);
                const found = k.shape.touch(p, p, std.math.floatMax(f32)) orelse {
                    k.lost.store(true, .monotonic);
                    o.* = q;
                    continue;
                };
                o.* = m.point(k.to_local, found.at + found.normal * splat(k.gap));
            }
        }
    }.part);
    return !c.lost.raw;
}

/// Cuánto puede bajar lo que forman unas piezas hasta tocar otras o el suelo (Y = 0). Si
/// está metido en el suelo y no hay nada más, es negativo: hay que subirlo.
///
/// Se dibujan vistas desde abajo y las otras desde arriba, y gana el sitio con menos hueco.
export fn edilpir_reach_drop(own: [*]const Piece, count: usize, others: [*]const Piece, other_count: usize) f32 {
    var low: V = splat(std.math.inf(f32));
    var high: V = -low;
    for (own[0..count]) |*piece| for (piece.positions[0..piece.count]) |p| {
        const q = m.point(&piece.to_world, p);
        low = @min(low, q);
        high = @max(high, q);
    };
    if (!(low[1] < std.math.inf(f32))) return 0;
    const map = must(a.create(Map));
    defer a.destroy(map);
    // Campo a campo: de una vez, la tabla llena iría dentro del programa.
    map.low = low;
    map.scale = splat(Map.side - 1) / @max(high - low, splat(1e-9));
    map.gap = std.math.inf(f32);
    map.slack = 0;
    @memset(&map.under, std.math.inf(f32));
    for (own[0..count]) |*piece| map.draw(piece, .under);
    map.slack = @max(high[1] - low[1], 1e-6) * 0.02;
    for (others[0..other_count]) |*piece| map.draw(piece, .over);
    const gap = map.gap;
    // Por debajo del suelo solo se apoya en lo que haya; si no hay nada, sube hasta él.
    if (low[1] >= -map.slack) return @min(gap, low[1]);
    return if (gap < std.math.inf(f32)) gap else low[1];
}

const Map = struct {
    const side = 384;
    low: V,
    scale: V,
    under: [side * side]f32,
    gap: f32,
    /// Lo que puede estar ya metido uno en otro.
    slack: f32,

    fn draw(o: *Map, piece: *const Piece, what: enum { under, over }) void {
        for (piece.triangles[0..piece.triangle_count]) |t| {
            var x: [3]f32 = undefined;
            var z: [3]f32 = undefined;
            var y: [3]f32 = undefined;
            for (t, 0..) |v, i| {
                const p = m.point(&piece.to_world, piece.positions[v]);
                const q = (p - o.low) * o.scale;
                x[i] = q[0];
                z[i] = q[2];
                y[i] = p[1];
            }
            const top: f32 = side - 1;
            // Lo que no llega a ninguna casilla cuenta en la que tiene más cerca.
            if (what == .under) for (0..3) |i| o.put(@round(x[i]), @round(z[i]), y[i], .under);
            const from_x = @max(@ceil(@min(x[0], x[1], x[2])), 0);
            const to_x = @min(@floor(@max(x[0], x[1], x[2])), top);
            const from_z = @max(@ceil(@min(z[0], z[1], z[2])), 0);
            const to_z = @min(@floor(@max(z[0], z[1], z[2])), top);
            const whole = (x[1] - x[0]) * (z[2] - z[0]) - (x[2] - x[0]) * (z[1] - z[0]);
            if (!(@abs(whole) > 1e-9) or !(from_x <= to_x and from_z <= to_z)) continue;
            var k = from_z;
            while (k <= to_z) : (k += 1) {
                var i = from_x;
                while (i <= to_x) : (i += 1) {
                    const second = ((i - x[0]) * (z[2] - z[0]) - (x[2] - x[0]) * (k - z[0])) / whole;
                    const third = ((x[1] - x[0]) * (k - z[0]) - (i - x[0]) * (z[1] - z[0])) / whole;
                    if (second < -1e-5 or third < -1e-5 or second + third > 1.00001) continue;
                    const height = y[0] + (y[1] - y[0]) * second + (y[2] - y[0]) * third;
                    if (what == .under) o.put(i, k, height, .under) else o.put(i, k, height, .over);
                }
            }
        }
    }

    fn put(o: *Map, x: f32, z: f32, height: f32, comptime what: enum { under, over }) void {
        if (!(x >= 0 and z >= 0 and x < side and z < side)) return;
        const cell = &o.under[@as(usize, @intFromFloat(x)) + side * @as(usize, @intFromFloat(z))];
        if (what == .under) {
            cell.* = @min(cell.*, height);
        } else if (height <= cell.* + o.slack) {
            o.gap = @min(o.gap, cell.* - height);
        }
    }
};

// ------------------------------------------------------------------ pruebas

const testing = std.testing;
const cube = @import("collide.zig");

/// Una rejilla de `n` por `n` cuadrados.
fn Sheet(comptime n: usize) type {
    return struct {
        positions: [(n + 1) * (n + 1)]P,
        corners: [n * n * 4]u32,
        ends: [n * n]u32,
        edges: [2 * n * (n + 1)]Edge,

        fn at(x: usize, y: usize) u32 {
            return @intCast(x + y * (n + 1));
        }
        fn init() @This() {
            var s: @This() = undefined;
            for (0..n + 1) |y| for (0..n + 1) |x| {
                s.positions[at(x, y)] = .{ @floatFromInt(x), @floatFromInt(y), 0 };
            };
            var e: usize = 0;
            for (0..n) |y| for (0..n) |x| {
                const f = x + y * n;
                s.corners[f * 4 ..][0..4].* = .{ at(x, y), at(x + 1, y), at(x + 1, y + 1), at(x, y + 1) };
                s.ends[f] = @intCast(f * 4 + 4);
            };
            for (0..n + 1) |y| for (0..n + 1) |x| {
                if (x < n) {
                    s.edges[e] = .{ at(x, y), at(x + 1, y) };
                    e += 1;
                }
                if (y < n) {
                    s.edges[e] = .{ at(x, y), at(x, y + 1) };
                    e += 1;
                }
            };
            return s;
        }
        fn model(s: *const @This()) Model {
            return .{ .positions = &s.positions, .count = s.positions.len, .corners = &s.corners, .ends = &s.ends, .face_count = s.ends.len, .edges = &s.edges, .edge_count = s.edges.len, .triangles = undefined, .triangle_count = 0, .to_world = select.sample.to_world };
        }
    };
}

fn expectSpread(s: *const Model, how: How, mode: Mode, items: []const u32, want: Mode, goal: []const u32) !void {
    var out: [200]u32 = undefined;
    const count = if (mode == .edge) items.len / 2 else items.len;
    const n = edilpir_select_spread(s, &.{ .mode = mode, .items = items.ptr, .count = count }, how, want, &out);
    try testing.expectEqualSlices(u32, goal, out[0..n]);
}

test "crecer, encoger, invertir y la pieza entera" {
    const sheet = Sheet(4).init();
    const s = sheet.model();
    try expectSpread(&s, .grow, .vertex, &.{12}, .vertex, &.{ 7, 11, 12, 13, 17 });
    try expectSpread(&s, .shrink, .vertex, &.{ 7, 11, 12, 13, 17 }, .vertex, &.{12});
    try expectSpread(&s, .grow, .face, &.{0}, .face, &.{ 0, 1, 4, 5 });
    try expectSpread(&s, .shrink, .face, &.{ 0, 1, 2, 4, 5, 6, 8, 9, 10 }, .face, &.{ 0, 1, 4, 5 });
    try expectSpread(&s, .invert, .face, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 }, .face, &.{ 14, 15 });
    try expectSpread(&s, .grow, .face, &.{}, .face, &.{});
    // Dos triángulos sueltos.
    const two: Model = .{ .positions = sheet.positions[0..6], .count = 6, .corners = &[_]u32{ 0, 1, 2, 3, 4, 5 }, .ends = &[_]u32{ 3, 6 }, .face_count = 2, .edges = &[_]Edge{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 }, .{ 3, 4 }, .{ 3, 5 }, .{ 4, 5 } }, .edge_count = 6, .triangles = undefined, .triangle_count = 0, .to_world = s.to_world };
    try expectSpread(&two, .linked, .vertex, &.{4}, .vertex, &.{ 3, 4, 5 });
    try expectSpread(&two, .linked, .vertex, &.{4}, .face, &.{1});
    try expectSpread(&two, .linked, .edge, &.{ 0, 1 }, .edge, &.{ 0, 1, 2 });
}

test "bucles y anillos" {
    const sheet = Sheet(4).init();
    const s = sheet.model();
    // De 6 a 7, hacia la derecha: el bucle es toda la segunda fila.
    try expectSpread(&s, .loop, .edge, &.{ 6, 7 }, .vertex, &.{ 5, 6, 7, 8, 9 });
    // El anillo, la columna de aristas paralelas, y las caras que cruza.
    try expectSpread(&s, .ring, .edge, &.{ 6, 7 }, .vertex, &.{ 1, 2, 6, 7, 11, 12, 16, 17, 21, 22 });
    try expectSpread(&s, .loop, .edge, &.{ 6, 7 }, .face, &.{ 1, 5, 9, 13 });
    // Por el borde se da la vuelta entera: en las esquinas solo hay otra del borde.
    try expectSpread(&s, .loop, .edge, &.{ 0, 1 }, .vertex, &.{ 0, 1, 2, 3, 4, 5, 9, 10, 14, 15, 19, 20, 21, 22, 23, 24 });
    // Dos caras seguidas dicen hacia dónde; una sola, hacia los dos lados.
    try expectSpread(&s, .loop, .face, &.{ 5, 6 }, .face, &.{ 4, 5, 6, 7 });
    try expectSpread(&s, .loop, .face, &.{5}, .face, &.{ 1, 4, 5, 6, 7, 9, 13 });
}

test "la influencia baja con la distancia y no salta a otra pieza" {
    const sheet = Sheet(8).init();
    const s = sheet.model();
    var list: [81]u32 = undefined;
    var weights: [81]f32 = undefined;
    const n = edilpir_select_soft(&s, &.{40}, 1, 2.5, &list, &weights);
    // Los puntos enteros a menos de 2,5 del centro.
    try testing.expectEqual(21, n);
    for (list[0..n], weights[0..n]) |v, w| {
        const d = m.length(@as(V, s.positions[v]) - @as(V, s.positions[40]));
        const t = 1 - d / 2.5;
        try testing.expectApproxEqAbs(t * t * (3 - 2 * t), w, 1e-6);
        try testing.expect((v == 40) == (w == 1));
    }
    try testing.expectEqual(1, edilpir_select_soft(&s, &.{40}, 1, 0, &list, &weights));
}

test "relajar quita el ruido sin encoger ni meter el borde" {
    var sheet = Sheet(8).init();
    for (&sheet.positions, 0..) |*p, i| p[2] = if (i % 2 == 0) 0.2 else -0.2;
    const s = sheet.model();
    var all: [81]u32 = undefined;
    for (&all, 0..) |*v, i| v.* = @intCast(i);
    var out: [81]P = undefined;
    edilpir_select_relax(&s, &all, 81, 10, &out);
    var rough: f32 = 0;
    for (out) |p| rough = @max(rough, @abs(p[2]));
    try testing.expect(rough < 0.02);
    // El medio de cada lado sigue en su lado, y solo lo elegido se mueve.
    try testing.expectApproxEqAbs(0, out[4][1], 0.05);
    edilpir_select_relax(&s, all[40..41], 1, 1, &out);
    for (out, sheet.positions, 0..) |p, q, i| try testing.expect(std.meta.eql(p, q) == (i != 40));
}

test "se cae hasta tocar lo de debajo, o hasta el suelo" {
    const at = struct {
        fn at(p: P, size: f32) Piece {
            return .{ .positions = &cube.cube_points, .count = 8, .triangles = &cube.cube_triangles, .triangle_count = 12, .to_world = .{ .{ size, 0, 0 }, .{ 0, size, 0 }, .{ 0, 0, size }, p } };
        }
    }.at;
    const floor = at(.{ 0, 1, 0 }, 1);
    try testing.expectApproxEqAbs(3, edilpir_reach_drop(&.{at(.{ 0.5, 5.5, 0.3 }, 0.5)}, 1, &.{floor}, 1), 1e-4);
    // Al lado no hay nada: hasta Y = 0.
    try testing.expectApproxEqAbs(5, edilpir_reach_drop(&.{at(.{ 3, 5.5, 0 }, 0.5)}, 1, &.{floor}, 1), 1e-4);
    try testing.expectApproxEqAbs(-1.5, edilpir_reach_drop(&.{at(.{ 3, -1, 0 }, 0.5)}, 1, &.{floor}, 1), 1e-4);
    // Dos vigas cruzadas: ningún vértice queda encima de la otra.
    var beam = at(.{ 0, 4, 0 }, 1);
    beam.to_world[0][0] = 5;
    beam.to_world[2][2] = 0.2;
    var under = at(.{ 0, 1, 0 }, 1);
    under.to_world[0][0] = 0.2;
    under.to_world[2][2] = 5;
    try testing.expectApproxEqAbs(1, edilpir_reach_drop(&.{beam}, 1, &.{under}, 1), 1e-4);
    // Debajo de un techo no sube.
    try testing.expectApproxEqAbs(1, edilpir_reach_drop(&.{at(.{ 0, 1.5, 0 }, 0.5)}, 1, &.{at(.{ 0, 9, 0 }, 1)}, 1), 1e-4);
}

test "los puntos se ajustan a otra superficie" {
    const same: m.Affine = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
    const points = [_]P{ .{ 3, 0.2, 0.1 }, .{ 0, -5, 0 }, .{ 0.4, 0.2, 1.7 } };
    const own: Piece = .{ .positions = &points, .count = 3, .triangles = undefined, .triangle_count = 0, .to_world = same };
    const other: Piece = .{ .positions = &cube.cube_points, .count = 8, .triangles = &cube.cube_triangles, .triangle_count = 12, .to_world = same };
    var out: [3]P = undefined;
    try testing.expect(edilpir_reach_fit(&own, &same, &other, 0.1, &out));
    for (out, [_]P{ .{ 1.1, 0.2, 0.1 }, .{ 0, -1.1, 0 }, .{ 0.4, 0.2, 1.1 } }) |p, q| {
        for (p, q) |x, y| try testing.expectApproxEqAbs(y, x, 1e-5);
    }
}
