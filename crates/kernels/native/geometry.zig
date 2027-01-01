//! Mallas de polígonos: edición, UV, subdivisión, modificadores y primitivas.
//!
//! Todo entra por `edilpir_geometry`: recibe una malla y los datos de una
//! operación, comprueba los límites y devuelve otra malla o un mensaje. Lo que
//! se pide por el camino vive en una arena, que `edilpir_release` suelta entera.
//! La malla de entrada nunca se toca, así que un error no deja nada a medias.
//!
//! Las caras existentes conservan su índice y las nuevas se añaden al final.

const std = @import("std");
const Slice = @import("buffer.zig").Slice;
const m = @import("math.zig");
const Plane = @import("plane.zig").Plane;
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const shape = @import("shape.zig");

const V = m.V;
const P = m.P;
const Uv = [2]f32;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const length = m.length;
const normalize = m.normalize;
const rank = m.rank;
const plus = @import("plane.zig").plus;

const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const List = std.ArrayListUnmanaged;
const Error = error{ OutOfMemory, Failed };

/// Índice que no apunta a nada.
const none: u32 = std.math.maxInt(u32);
const tau = 2.0 * std.math.pi;

// ------------------------------------------------------------------ frontera

/// Debe coincidir con `Op` en `src/geometry.rs`.
const Op = enum(u32) {
    finish,
    corner_uvs,
    subdivide,
    modify,
    primitive,
    edges,
    extrude_faces,
    extrude_edges,
    inset,
    bevel,
    loop_cut,
    merge,
    fill,
    delete_faces,
    crossings,
    cut,
    unfold_flat,
    unwrap,
    project,
    solid,
    still,
    reduce,
    remesh,
    bridge,
    flip,
    orient,
    _,
};

pub const Input = extern struct {
    positions: Slice(P),
    corners: Slice(u32),
    /// Final de cada cara en `corners`; vacío si todas son triángulos.
    ends: Slice(u32),
    /// Por esquina, o vacío.
    uvs: Slice(Uv),
    /// Caras, vértices o aristas de la operación.
    list: Slice(u32),
    values: Slice(f32),
    op: u32,
    counts: [5]u32,
    numbers: [4]f32,
};

pub const Output = extern struct {
    positions: Slice(P),
    corners: Slice(u32),
    ends: Slice(u32),
    uvs: Slice(Uv),
    triangles: Slice([3]u32),
    /// Por triángulo, las de sus tres esquinas.
    triangle_uvs: Slice([3]Uv),
    picked: Slice(u32),
    /// Vacío si todo ha ido bien.
    message: Slice(u8),
    low: P,
    high: P,
    number: u32,
    /// Si hay una malla nueva en la salida.
    changed: u32,
    arena: ?*Arena,

    const empty: Output = .{
        .positions = .of(&.{}),
        .corners = .of(&.{}),
        .ends = .of(&.{}),
        .uvs = .of(&.{}),
        .triangles = .of(&.{}),
        .triangle_uvs = .of(&.{}),
        .picked = .of(&.{}),
        .message = .of(&.{}),
        .low = .{ 0, 0, 0 },
        .high = .{ 0, 0, 0 },
        .number = none,
        .changed = 0,
        .arena = null,
    };

    fn put(out: *Output, mesh: View) void {
        out.positions = .of(mesh.positions);
        out.corners = .of(mesh.corners);
        out.ends = .of(mesh.ends);
        out.uvs = .of(mesh.uvs);
        out.changed = 1;
    }
};

/// Memoria de una operación y, si falla, el motivo.
const Work = struct {
    a: Allocator,
    message: []const u8 = "",

    fn fail(w: *Work, message: []const u8) Error {
        w.message = message;
        return error.Failed;
    }
};

export fn edilpir_geometry(in: *const Input, out: *Output) void {
    out.* = .empty;
    var arena = Arena.init(std.heap.page_allocator);
    var work: Work = .{ .a = undefined };
    if (arena.allocator().create(Arena)) |home| {
        home.* = arena;
        work.a = home.allocator();
        out.arena = home;
        run(&work, in, out) catch |e| {
            if (e == error.OutOfMemory) work.message = "no hay memoria suficiente";
            out.message = .of(work.message);
        };
    } else |_| out.message = .of("no hay memoria suficiente");
}

export fn edilpir_release(arena: *Arena) void {
    // La arena está dentro de su propia memoria: se saca antes de soltarla.
    const copy = arena.*;
    copy.deinit();
}

/// Normal de un polígono, con longitud igual al doble de su área.
export fn edilpir_polygon_normal(positions: [*]const P, count: usize, face: [*]const u32, sides: usize, out: *P) void {
    out.* = newell(positions[0..count], face[0..sides]);
}

/// Caja que envuelve los puntos. Devuelve el primero que no es finito, o `count`.
export fn edilpir_extent(positions: [*]const P, count: usize, low: *P, high: *P) usize {
    return extent(positions[0..count], low, high);
}

/// Normales por vértice, ponderadas por el área de cada triángulo.
export fn edilpir_vertex_normals(positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize, out: [*]P) void {
    @memset(out[0..count], .{ 0, 0, 0 });
    for (triangles[0..triangle_count]) |t| {
        const a: V = positions[t[0]];
        const n: P = cross(@as(V, positions[t[1]]) - a, @as(V, positions[t[2]]) - a);
        // Suelto, para no juntar y separar un vector en cada suma.
        inline for (0..3) |i| {
            inline for (0..3) |k| out[t[i]][k] += n[k];
        }
    }
    for (out[0..count]) |*n| n.* = normalize(n.*);
}

/// U y V como función de la posición dentro de un triángulo: tres factores y un
/// término cada una. Falso si el triángulo no tiene área.
export fn edilpir_uv_plane(corners: *const [3]P, uvs: *const [3]Uv, out: *[2][4]f32) bool {
    return @import("plane.zig").uvPlane(corners, uvs, out);
}

fn run(w: *Work, in: *const Input, out: *Output) Error!void {
    const mesh = try View.checked(w, in);
    const list = in.list.get();
    const faces = mesh.ends.len;
    switch (@as(Op, @enumFromInt(in.op))) {
        .finish => return finish(w, mesh, in.ends.len > 0, out),
        .still => {
            try measured(w, mesh, out);
            out.number = @intFromBool(still(mesh, list));
        },
        .corner_uvs => out.uvs = .of(try cornerUvs(w, mesh, list, in.values.get())),
        .subdivide => return finishNew(w, try subdivide(w, mesh), out),
        .modify => return finishNew(w, try modify(w, mesh, in.counts, in.numbers[0..3].*, list, in.values.get()), out),
        .primitive => {
            const built = try primitive(w, in.counts[0], in.numbers[0], in.numbers[1], in.counts[1], in.counts[2]);
            return finishNew(w, built, out);
        },
        .edges => out.picked = .of(@ptrCast(try uniqueEdges(w.a, mesh))),
        .extrude_faces => out.put(try extrudeFaces(w, mesh, try region(w, list, faces))),
        .extrude_edges => {
            var lines: List([2]u32) = .empty;
            out.put(try extrudeEdges(w, mesh, try pairs(w, mesh, list), &lines));
            out.picked = .of(@ptrCast(lines.items));
        },
        .inset => {
            const chosen = try region(w, list, faces);
            if (in.counts[0] == 0) {
                out.put(try inset(w, mesh, chosen, in.numbers[0]));
            } else out.positions = .of(try insetPoints(w, mesh, chosen, in.numbers[0]));
        },
        .bevel => {
            out.put(try bevel(w, mesh, try pairs(w, mesh, list), in.numbers[0], @max(in.counts[0], 1)));
            out.number = @intCast(faces);
        },
        .loop_cut => {
            const start = try pairs(w, mesh, list);
            if (start.len != 1) return w.fail("hace falta una arista");
            var lines: List([2]u32) = .empty;
            out.put(try loopCut(w, mesh, start[0], &lines));
            out.picked = .of(@ptrCast(lines.items));
        },
        .merge => out.put(try merge(w, mesh, try inside(w, list, mesh.positions.len), &out.number)),
        .fill => {
            out.put(try fill(w, mesh, try inside(w, list, mesh.positions.len), in.numbers[0..3].*));
            out.number = @intCast(faces);
        },
        .delete_faces => out.put(try deleteFaces(w, mesh, try inside(w, list, faces))),
        .crossings => {
            if (in.values.len != mesh.positions.len) return w.fail("faltan distancias");
            const found = try crossings(w, mesh, in.values.get());
            const places = try w.a.alloc([2]u32, found.len);
            const points = try w.a.alloc(P, found.len);
            for (found, places, points) |c, *place, *point| {
                place.* = .{ c.a, c.b };
                point.* = c.point;
            }
            out.picked = .of(@ptrCast(places));
            out.positions = .of(points);
        },
        .cut => {
            if (list.len % 3 != 0 or in.values.len != list.len) return w.fail("los cruces no son válidos");
            const found = try w.a.alloc(Crossing, list.len / 3);
            for (found, 0..) |*c, i| {
                const place = list[i * 3 ..][0..3];
                const edge = place[1] != none;
                if (place[0] >= mesh.positions.len or (edge and place[1] >= mesh.positions.len)) {
                    return w.fail("no existe ese vértice");
                }
                c.* = .{
                    .a = place[0],
                    .b = place[1],
                    .accepted = place[2] != 0,
                    .point = in.values.get()[i * 3 ..][0..3].*,
                };
            }
            var lines: List([2]u32) = .empty;
            if (try cut(w, mesh, found, &lines)) |new| out.put(new);
            out.picked = .of(@ptrCast(lines.items));
        },
        .unfold_flat => {
            if (mesh.uvs.len > 0) out.uvs = .of(try unfoldFlat(w, mesh));
        },
        .unwrap => {
            const uvs = try ownUvs(w, mesh);
            try unwrap(w, mesh, uvs, try region(w, list, faces), in.counts[0]);
            out.uvs = .of(uvs);
        },
        .project => {
            const uvs = try ownUvs(w, mesh);
            var rest: []const Uv = @ptrCast(in.values.get()[0 .. in.values.len / 2 * 2]);
            for (try inside(w, list, faces)) |f| {
                const own = uvs[mesh.start(f)..mesh.ends[f]];
                if (rest.len < own.len) return w.fail("faltan UV");
                if (finiteUvs(rest[0..own.len])) @memcpy(own, rest[0..own.len]);
                rest = rest[own.len..];
            }
            out.uvs = .of(uvs);
        },
        .solid => return finishNew(w, try solid(w, mesh, in.counts[0], in.counts[1], in.counts[2], &out.number), out),
        .reduce => return finishNew(w, try reduce(w, mesh, in.counts[0]), out),
        .remesh => return finishNew(w, try remesh(w, mesh, in.counts[0]), out),
        .bridge => {
            const chosen = try region(w, list[0..@min(in.counts[0], list.len)], faces);
            out.put(try bridge(w, mesh, chosen, try pairs(w, mesh, list[chosen.len..]), &out.number));
        },
        .flip => {
            const turned = try flags(w.a, faces);
            for (try inside(w, list, faces)) |f| turned[f] = true;
            out.put(try flipped(w, mesh, turned));
        },
        .orient => {
            const turned = try inverted(w, mesh);
            out.put(try flipped(w, mesh, turned));
            out.number = @intCast(std.mem.count(bool, turned, &.{true}));
        },
        _ => return w.fail("operación desconocida"),
    }
}

/// Comprueba que todos los índices son menores que `count`.
fn inside(w: *Work, list: []const u32, count: usize) Error![]const u32 {
    var top: u32 = 0;
    for (list) |i| top = @max(top, i);
    if (list.len > 0 and top >= count) return w.fail("la selección no corresponde a la malla");
    return list;
}

/// Caras comprobadas y sin repetir, en el mismo orden.
fn region(w: *Work, list: []const u32, faces: usize) Error![]const u32 {
    _ = try inside(w, list, faces);
    const seen = try flags(w.a, faces);
    const own = try w.a.alloc(u32, list.len);
    var count: usize = 0;
    for (list) |f| {
        if (seen[f]) continue;
        seen[f] = true;
        own[count] = f;
        count += 1;
    }
    return own[0..count];
}

/// Aristas comprobadas, ordenadas y sin repetir.
fn pairs(w: *Work, mesh: View, list: []const u32) Error![]const u64 {
    if (list.len % 2 != 0) return w.fail("la selección no corresponde a la malla");
    _ = try inside(w, list, mesh.positions.len);
    const keys = try w.a.alloc(u64, list.len / 2);
    for (keys, 0..) |*k, i| k.* = key(list[i * 2], list[i * 2 + 1]);
    std.sort.pdq(u64, keys, {}, std.sort.asc(u64));
    var count: usize = 0;
    for (keys) |k| {
        if (count > 0 and keys[count - 1] == k) continue;
        keys[count] = k;
        count += 1;
    }
    return keys[0..count];
}

// ------------------------------------------------------------------ estructuras

/// Malla de solo lectura.
const View = struct {
    positions: []const P,
    corners: []const u32,
    ends: []const u32,
    uvs: []const Uv,

    fn checked(w: *Work, in: *const Input) Error!View {
        const positions = in.positions.get();
        const corners = in.corners.get();
        var ends = in.ends.get();
        const uvs = in.uvs.get();
        const Top = struct { corners: []const u32, tops: [tasks.most_parts]u32 = @splat(0) };
        var top: Top = .{ .corners = corners };
        tasks.split(tasks.Pool.shared(), corners.len, 1 << 17, &top, struct {
            fn part(c: *Top, i: usize, from: usize, to: usize) void {
                var own: u32 = 0;
                for (c.corners[from..to]) |v| own = @max(own, v);
                c.tops[i] = own;
            }
        }.part);
        if (corners.len > 0 and std.mem.max(u32, &top.tops) >= positions.len) return w.fail("una cara usa un vértice inexistente");
        if (uvs.len != 0 and uvs.len != corners.len) return w.fail("el número de UV no corresponde a la malla");
        if (corners.len > none / 2 or positions.len > none / 2) return w.fail("la malla es demasiado grande");
        if (ends.len == 0) {
            if (corners.len % 3 != 0) return w.fail("las caras no son válidas");
            const own = try w.a.alloc(u32, corners.len / 3);
            for (own, 1..) |*end, i| end.* = @intCast(i * 3);
            ends = own;
        } else {
            const Order = struct { ends: []const u32, bad: std.atomic.Value(bool) = .init(false) };
            var order: Order = .{ .ends = ends };
            tasks.split(tasks.Pool.shared(), ends.len, 1 << 16, &order, struct {
                fn part(c: *Order, _: usize, from: usize, to: usize) void {
                    var start_ = if (from == 0) 0 else c.ends[from - 1];
                    var good = true;
                    for (c.ends[from..to]) |end| {
                        good = good and end >= start_ +| 3;
                        start_ = end;
                    }
                    if (!good) c.bad.store(true, .monotonic);
                }
            }.part);
            if (order.bad.raw or ends[ends.len - 1] != corners.len) return w.fail("las caras no son válidas");
        }
        return .{ .positions = positions, .corners = corners, .ends = ends, .uvs = uvs };
    }

    inline fn start(s: View, f: usize) usize {
        return if (f == 0) 0 else s.ends[f - 1];
    }
    inline fn face(s: View, f: usize) []const u32 {
        return s.corners[s.start(f)..s.ends[f]];
    }
    inline fn uv(s: View, f: usize) []const Uv {
        return s.uvs[s.start(f)..s.ends[f]];
    }
    inline fn at(s: View, v: u32) V {
        return s.positions[v];
    }
    fn normal(s: View, f: usize) V {
        return newell(s.positions, s.face(f));
    }
    fn onlyTriangles(s: View) bool {
        return s.corners.len == s.ends.len * 3;
    }
    /// Posiciones de las esquinas de una cara, en `scratch`.
    fn points(s: View, a: Allocator, f: usize, scratch: *List(V)) Error![]const V {
        const own = s.face(f);
        try scratch.resize(a, own.len);
        for (scratch.items, own) |*p, v| p.* = s.at(v);
        return scratch.items;
    }
};

/// Malla que se está haciendo.
const Build = struct {
    a: Allocator,
    positions: List(P) = .empty,
    corners: List(u32) = .empty,
    ends: List(u32) = .empty,

    fn init(a: Allocator, positions: usize, faces: usize, corners: usize) Error!Build {
        var b: Build = .{ .a = a };
        try b.positions.ensureTotalCapacity(a, positions);
        try b.ends.ensureTotalCapacity(a, faces);
        try b.corners.ensureTotalCapacity(a, corners);
        return b;
    }

    fn add(b: *Build, p: V) Error!u32 {
        const index = b.positions.items.len;
        try b.positions.append(b.a, p);
        return @intCast(index);
    }
    fn push(b: *Build, corners: []const u32) Error!void {
        try b.corners.appendSlice(b.a, corners);
        try b.close();
    }
    /// Termina la cara cuyas esquinas se acaban de añadir.
    fn close(b: *Build) Error!void {
        try b.ends.append(b.a, @intCast(b.corners.items.len));
    }
    inline fn at(b: *const Build, v: u32) V {
        return b.positions.items[v];
    }
    fn view(b: *const Build) View {
        return .{ .positions = b.positions.items, .corners = b.corners.items, .ends = b.ends.items, .uvs = &.{} };
    }

    /// Quita los vértices que no usa ninguna cara. Devuelve el índice nuevo de
    /// cada vértice, o `none`.
    fn compact(b: *Build) Error![]const u32 {
        const map = try filled(b.a, b.positions.items.len);
        for (b.corners.items) |v| map[v] = 0;
        var next: u32 = 0;
        for (map, 0..) |*slot, i| {
            if (slot.* == none) continue;
            slot.* = next;
            b.positions.items[next] = b.positions.items[i];
            next += 1;
        }
        b.positions.shrinkRetainingCapacity(next);
        for (b.corners.items) |*v| v.* = map[v.*];
        return map;
    }
};

fn filled(a: Allocator, count: usize) Error![]u32 {
    const list = try a.alloc(u32, count);
    @memset(list, none);
    return list;
}

fn flags(a: Allocator, count: usize) Error![]bool {
    const list = try a.alloc(bool, count);
    @memset(list, false);
    return list;
}

/// Arista sin dirección.
inline fn key(a: u32, b: u32) u64 {
    return @as(u64, @min(a, b)) << 32 | @max(a, b);
}
inline fn ofKey(k: u64) [2]u32 {
    return .{ @intCast(k >> 32), @truncate(k) };
}
inline fn sorted(a: u32, b: u32) [2]u32 {
    return .{ @min(a, b), @max(a, b) };
}
inline fn after(face: []const u32, i: usize) u32 {
    return face[if (i + 1 == face.len) 0 else i + 1];
}
inline fn before(face: []const u32, i: usize) u32 {
    return face[if (i == 0) face.len - 1 else i - 1];
}

/// Lado de una cara, visto desde uno de sus vértices.
const Side = struct { to: u32, face: u32, corner: u32 };

/// Lados agrupados por vértice y, en cada grupo, ordenados por el otro extremo.
/// Buscar uno es mirar un grupo diminuto, sin tablas de dispersión.
const Sides = struct {
    starts: []u32,
    items: []Side,

    /// De todas las caras, o solo de algunas. Sin dirección, cada lado se guarda
    /// en su vértice menor.
    fn init(a: Allocator, mesh: View, chosen: ?[]const u32, directed: bool) Error!Sides {
        const count = if (chosen) |c| c.len else mesh.ends.len;
        const starts = try a.alloc(u32, mesh.positions.len + 2);
        @memset(starts, 0);
        for (0..count) |k| {
            const own = mesh.face(if (chosen) |c| c[k] else k);
            for (own, 0..) |v, i| starts[(if (directed) v else @min(v, after(own, i))) + 2] += 1;
        }
        for (2..starts.len) |i| starts[i] += starts[i - 1];
        // Al rellenar, el inicio de cada grupo avanza hasta ser el del siguiente.
        const items = try a.alloc(Side, starts[starts.len - 1]);
        for (0..count) |k| {
            const f = if (chosen) |c| c[k] else k;
            const own = mesh.face(f);
            for (own, mesh.start(f)..) |v, corner| {
                const w = after(own, corner - mesh.start(f));
                const from, const to = if (directed) .{ v, w } else .{ @min(v, w), @max(v, w) };
                items[starts[from + 1]] = .{ .to = to, .face = @intCast(f), .corner = @intCast(corner) };
                starts[from + 1] += 1;
            }
        }
        const s: Sides = .{ .starts = starts[0 .. starts.len - 1], .items = items };
        for (0..mesh.positions.len) |v| order(s.of(@intCast(v)));
        return s;
    }

    fn order(group: []Side) void {
        const less = struct {
            fn less(_: void, x: Side, y: Side) bool {
                return x.to < y.to;
            }
        }.less;
        if (group.len > 32) return std.mem.sort(Side, group, {}, less);
        for (1..@max(group.len, 1)) |i| {
            const item = group[i];
            var j = i;
            while (j > 0 and group[j - 1].to > item.to) : (j -= 1) group[j] = group[j - 1];
            group[j] = item;
        }
    }

    inline fn of(s: Sides, v: u32) []Side {
        return s.items[s.starts[v]..s.starts[v + 1]];
    }

    /// Lados de `a` a `b`, en el orden de las caras.
    fn find(s: Sides, a: u32, b: u32) []const Side {
        const group = s.of(a);
        var low: usize = 0;
        if (group.len > 32) {
            var high = group.len;
            while (low < high) {
                const middle = (low + high) / 2;
                if (group[middle].to < b) low = middle + 1 else high = middle;
            }
        } else while (low < group.len and group[low].to < b) low += 1;
        var end = low;
        while (end < group.len and group[end].to == b) end += 1;
        return group[low..end];
    }

    /// Falla si dos caras recorren una arista en el mismo sentido.
    fn single(w: *Work, mesh: View) Error!Sides {
        const s = try init(w.a, mesh, null, true);
        for (0..mesh.positions.len) |v| {
            const group = s.of(@intCast(v));
            for (1..@max(group.len, 1)) |i| {
                if (group[i].to == group[i - 1].to) return w.fail("hay más de dos caras en una arista");
            }
        }
        return s;
    }
};

/// Aristas únicas y ordenadas de todas las caras. Se reparten por su
/// vértice menor; ordenar grupos diminutos cuesta mucho menos que la lista entera.
fn uniqueEdges(a: Allocator, mesh: View) Error![]const [2]u32 {
    const count = mesh.ends.len;
    const starts = try a.alloc(u32, mesh.positions.len + 2);
    @memset(starts, 0);
    for (0..count) |k| {
        const own = mesh.face(k);
        for (own, 0..) |v, i| starts[@min(v, after(own, i)) + 2] += 1;
    }
    for (2..starts.len) |i| starts[i] += starts[i - 1];
    const others = try a.alloc(u32, starts[starts.len - 1]);
    for (0..count) |k| {
        const own = mesh.face(k);
        for (own, 0..) |v, i| {
            const low, const high = sorted(v, after(own, i));
            others[starts[low + 1]] = high;
            starts[low + 1] += 1;
        }
    }
    const edges = try a.alloc([2]u32, others.len);
    var used: usize = 0;
    for (0..mesh.positions.len) |v| {
        const group = others[starts[v]..starts[v + 1]];
        if (group.len > 32) {
            std.sort.pdq(u32, group, {}, std.sort.asc(u32));
        } else for (1..@max(group.len, 1)) |i| {
            const item = group[i];
            var j = i;
            while (j > 0 and group[j - 1] > item) : (j -= 1) group[j] = group[j - 1];
            group[j] = item;
        }
        for (group, 0..) |other, i| {
            if (i > 0 and group[i - 1] == other) continue;
            edges[used] = .{ @intCast(v), other };
            used += 1;
        }
    }
    return edges[0..used];
}

// ------------------------------------------------------------------ polígonos

/// Normal por el método de Newell; su longitud es el doble del área. Funciona con
/// caras cóncavas y no del todo planas.
fn newell(positions: []const P, face: []const u32) V {
    const origin: V = positions[face[0]];
    var sum = m.zero;
    var last = @as(V, positions[face[1]]) - origin;
    for (face[2..]) |v| {
        const at = @as(V, positions[v]) - origin;
        sum += cross(last, at);
        last = at;
    }
    return sum;
}

fn newellOf(points: []const V) V {
    var sum = m.zero;
    for (1..points.len - 1) |i| sum += cross(points[i] - points[0], points[i + 1] - points[0]);
    return sum;
}

fn extent(positions: []const P, low: *P, high: *P) usize {
    const Context = struct {
        positions: []const P,
        lows: [tasks.most_parts]P = undefined,
        highs: [tasks.most_parts]P = undefined,
        good: [tasks.most_parts]usize = @splat(0),
        ends: [tasks.most_parts]usize = @splat(0),

        fn part(c: *@This(), i: usize, from: usize, to: usize) void {
            c.good[i] = from + extentOf(c.positions[from..to], &c.lows[i], &c.highs[i]);
            c.ends[i] = to;
        }
    };
    if (positions.len == 0) return 0;
    var c: Context = .{ .positions = positions };
    const grain = 1 << 16;
    tasks.split(tasks.Pool.shared(), positions.len, grain, &c, Context.part);
    low.* = c.lows[0];
    high.* = c.highs[0];
    for (0..tasks.parts(positions.len, grain)) |i| {
        if (c.good[i] < c.ends[i]) return c.good[i];
        low.* = @min(@as(V, low.*), @as(V, c.lows[i]));
        high.* = @max(@as(V, high.*), @as(V, c.highs[i]));
    }
    return positions.len;
}

fn extentOf(positions: []const P, low: *P, high: *P) usize {
    var lo: V = positions[0];
    var hi = lo;
    for (positions, 0..) |p, i| {
        const v: V = p;
        if (!m.finite(v)) return i;
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    low.* = lo;
    high.* = hi;
    return positions.len;
}

const Corners = struct {
    positions: []const P,
    normal: V,

    inline fn area(s: Corners, a: u32, b: u32, c: u32) f32 {
        const p: V = s.positions[a];
        return dot(cross(@as(V, s.positions[b]) - p, @as(V, s.positions[c]) - p), s.normal);
    }

    fn isEar(s: Corners, rest: []const u32, k: usize) bool {
        const a = before(rest, k);
        const b = rest[k];
        const c = after(rest, k);
        if (!(s.area(a, b, c) > 0)) return false;
        for (rest) |q| {
            if (q == a or q == b or q == c) continue;
            if (!(s.area(a, b, q) < 0 or s.area(b, c, q) < 0 or s.area(c, a, q) < 0)) return false;
        }
        return true;
    }
};

/// Escribe exactamente `face.len - 2` triángulos, también si es degenerada.
fn triangulate(a: Allocator, positions: []const P, face: []const u32, scratch: *List(u32), out: [][3]u32) Error!void {
    if (face.len == 3) {
        out[0] = face[0..3].*;
        return;
    }
    const s: Corners = .{ .positions = positions, .normal = newell(positions, face) };
    if (face.len == 4) {
        const p, const q, const r, const t = face[0..4].*;
        const first = @min(s.area(p, q, r), s.area(p, r, t));
        const second = @min(s.area(q, r, t), s.area(q, t, p));
        // La diagonal que deja los dos triángulos más equilibrados; en un
        // cuadrilátero cóncavo, la única válida. Si empatan, siempre la misma: si no, el
        // redondeo la cambiaría al mover la malla.
        out[0..2].* = if (first >= second - 1e-3 * @abs(second)) .{ .{ p, q, r }, .{ p, r, t } } else .{ .{ q, r, t }, .{ q, t, p } };
        return;
    }
    // Recorte de orejas.
    scratch.clearRetainingCapacity();
    try scratch.appendSlice(a, face);
    var i: usize = 0;
    var done: usize = 0;
    while (scratch.items.len > 3) : (done += 1) {
        const rest = scratch.items;
        // Empezar donde quedó la anterior reparte los cortes y evita abanicos.
        // Si no hay ninguna, el polígono es degenerado y sirve cualquiera.
        const ear = for (0..rest.len) |step| {
            const k = (i + step) % rest.len;
            if (s.isEar(rest, k)) break k;
        } else i;
        out[done] = .{ before(rest, ear), rest[ear], after(rest, ear) };
        _ = scratch.orderedRemove(ear);
        i = (ear + 1) % scratch.items.len;
    }
    out[done] = scratch.items[0..3].*;
}

/// Los triángulos de todas las caras, en orden, como sitios en `corners`.
fn triangulated(a: Allocator, mesh: View) Error![][3]u32 {
    const triangles = try a.alloc([3]u32, mesh.corners.len - 2 * mesh.ends.len);
    const Context = struct { mesh: View, triangles: [][3]u32, failed: std.atomic.Value(bool) = .init(false) };
    var context: Context = .{ .mesh = mesh, .triangles = triangles };
    tasks.split(tasks.Pool.shared(), mesh.ends.len, 2048, &context, struct {
        fn part(c: *Context, _: usize, from: usize, to: usize) void {
            var scratch: List(u32) = .empty;
            defer scratch.deinit(memory.a);
            for (from..to) |f| {
                const face = c.mesh.face(f);
                const first = c.mesh.start(f);
                // Cada cara de `n` lados da `n - 2`: se sabe dónde van sin contar las demás.
                const own = c.triangles[first - 2 * f ..][0 .. face.len - 2];
                triangulate(memory.a, c.mesh.positions, face, &scratch, own) catch return c.failed.store(true, .monotonic);
                for (own) |*t| for (t) |*v| {
                    v.* = @intCast(first + std.mem.indexOfScalar(u32, face, v.*).?);
                };
            }
        }
    }.part);
    return if (context.failed.raw) error.OutOfMemory else triangles;
}

fn finiteUvs(uvs: []const Uv) bool {
    for (uvs) |uv| if (!std.math.isFinite(uv[0]) or !std.math.isFinite(uv[1])) return false;
    return true;
}

fn finishNew(w: *Work, mesh: View, out: *Output) Error!void {
    out.put(mesh);
    return finish(w, mesh, true, out);
}

/// Si las caras se siguen repartiendo en los mismos triángulos, que son los de `list`.
fn still(mesh: View, list: []const u32) bool {
    if (list.len != (mesh.corners.len - 2 * mesh.ends.len) * 3) return false;
    const Context = struct { mesh: View, old: [*]const [3]u32, changed: std.atomic.Value(bool) = .init(false) };
    var context: Context = .{ .mesh = mesh, .old = @ptrCast(list.ptr) };
    tasks.split(tasks.Pool.shared(), mesh.ends.len, 2048, &context, struct {
        fn part(c: *Context, _: usize, from: usize, to: usize) void {
            var scratch: List(u32) = .empty;
            defer scratch.deinit(memory.a);
            var new: List([3]u32) = .empty;
            defer new.deinit(memory.a);
            for (from..to) |f| {
                const face = c.mesh.face(f);
                const old = c.old[c.mesh.start(f) - 2 * f ..];
                // Casi todas, y no necesitan memoria.
                if (face.len == 4) {
                    var two: [2][3]u32 = undefined;
                    triangulate(memory.a, c.mesh.positions, face, &scratch, &two) catch unreachable;
                    // Con los mismos vértices, basta con ver por dónde se parte.
                    if (@as(u192, @bitCast(two)) != @as(u192, @bitCast(old[0..2].*))) return c.changed.store(true, .monotonic);
                    continue;
                }
                new.resize(memory.a, face.len - 2) catch return c.changed.store(true, .monotonic);
                triangulate(memory.a, c.mesh.positions, face, &scratch, new.items) catch return c.changed.store(true, .monotonic);
                for (new.items, old[0..new.items.len]) |a, b| {
                    if (a[0] != b[0] or a[1] != b[1] or a[2] != b[2]) return c.changed.store(true, .monotonic);
                }
            }
        }
    }.part);
    return !context.changed.raw;
}

fn measured(w: *Work, mesh: View, out: *Output) Error!void {
    const bad = extent(mesh.positions, &out.low, &out.high);
    if (bad < mesh.positions.len) {
        return w.fail(try std.fmt.allocPrint(w.a, "el vértice {d} no es finito", .{bad}));
    }
}

/// Comprueba la malla, mide su caja y reparte sus caras en triángulos.
fn finish(w: *Work, mesh: View, split: bool, out: *Output) Error!void {
    try measured(w, mesh, out);
    if (!finiteUvs(mesh.uvs)) return w.fail("hay UV no finitas");
    if (!split) return;
    if (mesh.onlyTriangles()) {
        out.triangles = .of(@ptrCast(mesh.corners));
        out.triangle_uvs = .of(@ptrCast(mesh.uvs));
        return;
    }
    const triangles = try triangulated(w.a, mesh);
    const uvs = try w.a.alloc([3]Uv, if (mesh.uvs.len > 0) triangles.len else 0);
    const Context = struct { mesh: View, triangles: [][3]u32, uvs: [][3]Uv };
    // De sitios en `corners` a vértices.
    tasks.split(tasks.Pool.shared(), triangles.len, 1 << 14, Context{ .mesh = mesh, .triangles = triangles, .uvs = uvs }, struct {
        fn part(c: Context, _: usize, from: usize, to: usize) void {
            if (c.uvs.len > 0) for (c.triangles[from..to], c.uvs[from..to]) |t, *o| {
                o.* = .{ c.mesh.uvs[t[0]], c.mesh.uvs[t[1]], c.mesh.uvs[t[2]] };
            };
            for (c.triangles[from..to]) |*t| {
                t.* = .{ c.mesh.corners[t[0]], c.mesh.corners[t[1]], c.mesh.corners[t[2]] };
            }
        }
    }.part);
    out.triangles = .of(triangles);
    out.triangle_uvs = .of(uvs);
}

/// UV de cada esquina de cada cara a partir de las de los triángulos.
fn cornerUvs(w: *Work, mesh: View, list: []const u32, values: []const f32) Error![]const Uv {
    if (list.len != 3 * (mesh.corners.len - 2 * mesh.ends.len) or values.len != 2 * list.len) {
        return w.fail("el número de UV no corresponde a la malla");
    }
    const uvs: []const Uv = @ptrCast(values);
    const corners = try w.a.alloc(Uv, mesh.corners.len);
    var first: usize = 0;
    for (0..mesh.ends.len) |f| {
        const face = mesh.face(f);
        const count = (face.len - 2) * 3;
        for (corners[mesh.start(f)..mesh.ends[f]], face) |*c, v| {
            const found = std.mem.indexOfScalar(u32, list[first..][0..count], v);
            c.* = if (found) |i| uvs[first + i] else .{ 0, 0 };
        }
        first += count;
    }
    return corners;
}

// ------------------------------------------------------------------ edición

fn copied(w: *Work, old: View, positions: usize, faces: usize, corners: usize) Error!Build {
    var new = try Build.init(w.a, old.positions.len + positions, old.ends.len + faces, old.corners.len + corners);
    new.positions.appendSliceAssumeCapacity(old.positions);
    new.corners.appendSliceAssumeCapacity(old.corners);
    new.ends.appendSliceAssumeCapacity(old.ends);
    return new;
}

fn cornerCount(mesh: View, chosen: []const u32) usize {
    var count: usize = 0;
    for (chosen) |f| count += mesh.face(f).len;
    return count;
}

/// Separa la región formada por las caras y la une al resto con paredes. No la
/// desplaza.
fn extrudeFaces(w: *Work, old: View, chosen: []const u32) Error!View {
    const own = try Sides.init(w.a, old, chosen, true);
    const total = cornerCount(old, chosen);
    var new = try copied(w, old, total, total, total * 4);
    const copies = try filled(w.a, old.positions.len);
    for (chosen) |f| {
        const face = old.face(f);
        const first = old.start(f);
        for (face, first..) |v, i| {
            if (copies[v] == none) copies[v] = try new.add(old.at(v));
            new.corners.items[i] = copies[v];
        }
        for (face, 0..) |a, i| {
            const b = after(face, i);
            if (own.find(b, a).len == 0) try new.push(&.{ a, b, copies[b], copies[a] });
        }
    }
    _ = try new.compact();
    return carry(w, old, &new, .{ .count = old.ends.len });
}

/// Prolonga aristas del borde con caras nuevas; `lines` recibe las aristas nuevas.
fn extrudeEdges(w: *Work, old: View, edges: []const u64, lines: *List([2]u32)) Error!View {
    const directed = try Sides.single(w, old);
    var new = try copied(w, old, edges.len * 2, edges.len, edges.len * 4);
    const copies = try filled(w.a, old.positions.len);
    for (edges) |k| {
        var a, var b = ofKey(k);
        const forward = directed.find(a, b).len > 0;
        if (forward == (directed.find(b, a).len > 0)) return w.fail("solo se extruyen caras o aristas del borde");
        if (!forward) std.mem.swap(u32, &a, &b);
        for ([2]u32{ a, b }) |v| {
            if (copies[v] == none) copies[v] = try new.add(old.at(v));
        }
        try new.push(&.{ b, a, copies[a], copies[b] });
        try lines.append(w.a, sorted(copies[a], copies[b]));
    }
    return carry(w, old, &new, .{ .count = old.ends.len });
}

/// Punto a distancia `amount` de los dos lados que forman la esquina `i`.
fn inward(mesh: View, face: []const u32, i: usize, normal: V, amount: f32) V {
    const p = mesh.at(face[i]);
    const to_before = normalize(mesh.at(before(face, i)) - p);
    const to_after = normalize(mesh.at(after(face, i)) - p);
    const sine = dot(cross(to_after, to_before), normal);
    // En una esquina cóncava el seno es negativo e invierte el sentido.
    if (@abs(sine) > 0.05) return p + (to_before + to_after) * splat(amount / sine);
    return p + cross(normal, to_after) * splat(amount);
}

/// Esquinas de las caras que se crean dentro de otras, a la distancia indicada de sus
/// lados.
fn insetPoints(w: *Work, old: View, chosen: []const u32, wanted: f32) Error![]const P {
    const starts = try w.a.alloc(u32, chosen.len);
    var used: u32 = 0;
    for (chosen, starts) |f, *first| {
        first.* = used;
        used += @intCast(old.face(f).len);
    }
    const context: Insetting = .{ .old = old, .chosen = chosen, .starts = starts, .points = try w.a.alloc(P, used), .wanted = wanted };
    tasks.split(tasks.Pool.shared(), chosen.len, 2048, context, Insetting.part);
    return context.points;
}

const Insetting = struct {
    old: View,
    chosen: []const u32,
    starts: []const u32,
    points: []P,
    wanted: f32,

    fn part(c: Insetting, _: usize, from: usize, to: usize) void {
        const old = c.old;
        for (c.chosen[from..to], c.starts[from..to]) |f, first| {
            const face = old.face(f);
            const normal = normalize(newell(old.positions, face));
            var center = m.zero;
            for (face) |v| center += old.at(v);
            center *= splat(1.0 / @as(f32, @floatFromInt(face.len)));
            // Más allá del centro la cara se daría la vuelta.
            var reach = std.math.inf(f32);
            for (face, 0..) |v, i| {
                const direction = normalize(old.at(after(face, i)) - old.at(v));
                reach = @min(reach, length(cross(center - old.at(v), direction)));
            }
            const amount = @min(@max(c.wanted, 0), reach * 0.95);
            for (c.points[first..][0..face.len], 0..) |*p, i| p.* = inward(old, face, i, normal, amount);
        }
    }
};

/// Crea dentro de cada cara otra a la distancia indicada de sus lados.
fn inset(w: *Work, old: View, chosen: []const u32, wanted: f32) Error!View {
    const points = try insetPoints(w, old, chosen, wanted);
    var new = try copied(w, old, points.len, points.len, points.len * 4);
    var first: u32 = @intCast(old.positions.len);
    new.positions.appendSliceAssumeCapacity(points);
    for (chosen) |f| {
        const face = old.face(f);
        const n: u32 = @intCast(face.len);
        for (new.corners.items[old.start(f)..old.ends[f]], first..) |*slot, i| slot.* = @intCast(i);
        for (face, 0..) |v, i| {
            const at: u32 = @intCast(i);
            try new.push(&.{ v, after(face, i), first + (at + 1) % n, first + at });
        }
        first += n;
    }
    return carry(w, old, &new, .{ .count = old.ends.len });
}

/// Corta en dos la tira de cuadrados que cruza la arista; `lines` recibe las
/// aristas nuevas.
fn loopCut(w: *Work, old: View, start: u64, lines: *List([2]u32)) Error!View {
    const a = w.a;
    const directed = try Sides.single(w, old);
    var middles: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    const cuts = try filled(a, old.ends.len);
    var count: usize = 0;
    var queue: List(u64) = .empty;
    try queue.append(a, start);
    while (queue.pop()) |k| {
        if ((try middles.getOrPut(a, k)).found_existing) continue;
        const p, const q = ofKey(k);
        for ([2][]const Side{ directed.find(p, q), directed.find(q, p) }) |found| {
            if (found.len == 0) continue;
            const f = found[0].face;
            const face = old.face(f);
            if (face.len != 4) continue; // la tira termina aquí
            const i: u32 = @intCast(found[0].corner - old.start(f));
            if (cuts[f] == none) {
                count += 1;
            } else if ((cuts[f] + i) % 2 == 1) return w.fail("el corte se cruza consigo mismo");
            cuts[f] = i;
            try queue.append(a, key(face[(i + 2) % 4], face[(i + 3) % 4]));
        }
    }
    if (count == 0) return w.fail("junto a esa arista no hay caras de cuatro lados");

    const base: u32 = @intCast(old.positions.len);
    var new = try Build.init(a, base + middles.count(), old.ends.len + count, old.corners.len + count * 6);
    new.positions.appendSliceAssumeCapacity(old.positions);
    for (middles.keys()) |k| {
        const p, const q = ofKey(k);
        _ = try new.add((old.at(p) + old.at(q)) * splat(0.5));
    }
    const middle = struct {
        fn middle(map: anytype, first: u32, p: u32, q: u32) ?u32 {
            return if (map.getIndex(key(p, q))) |i| first + @as(u32, @intCast(i)) else null;
        }
    }.middle;
    var extra: List([4]u32) = .empty;
    try extra.ensureTotalCapacity(a, count);
    for (cuts, 0..) |i, f| {
        const face = old.face(f);
        if (i != none) {
            const p, const q, const r, const s = .{ face[i], face[(i + 1) % 4], face[(i + 2) % 4], face[(i + 3) % 4] };
            const from = middle(&middles, base, p, q).?;
            const to = middle(&middles, base, r, s).?;
            try new.push(&.{ p, from, to, s });
            extra.appendAssumeCapacity(.{ from, q, r, to });
            try lines.append(a, sorted(from, to));
        } else if (face.len != 4) {
            // Vecina de otro tipo: gana un vértice y la malla sigue cerrada.
            for (face, 0..) |v, k| {
                try new.corners.append(a, v);
                if (middle(&middles, base, v, after(face, k))) |x| try new.corners.append(a, x);
            }
            try new.close();
        } else try new.push(face);
    }
    for (extra.items) |face| try new.push(&face);
    std.sort.pdq([2]u32, lines.items, {}, lessPair);
    return carry(w, old, &new, .{ .count = old.ends.len });
}

fn lessPair(_: void, a: [2]u32, b: [2]u32) bool {
    return key(a[0], a[1]) < key(b[0], b[1]);
}

/// Une vértices en su punto medio; `result` es el que queda, si lo usa alguna cara.
fn merge(w: *Work, old: View, vertices: []const u32, result: *u32) Error!View {
    if (vertices.len == 0) return w.fail("hacen falta vértices");
    const target = vertices[0];
    const group = try flags(w.a, old.positions.len);
    var sum = m.zero;
    for (vertices) |v| {
        sum += old.at(v);
        group[v] = true;
    }
    var new = try Build.init(w.a, old.positions.len, old.ends.len, old.corners.len);
    new.positions.appendSliceAssumeCapacity(old.positions);
    new.positions.items[target] = sum * splat(1.0 / @as(f32, @floatFromInt(vertices.len)));
    var kept: List(u32) = .empty;
    try kept.ensureTotalCapacity(w.a, old.ends.len);
    for (0..old.ends.len) |f| {
        const first = new.corners.items.len;
        var uses: usize = 0;
        for (old.face(f)) |v| {
            const own = if (group[v]) target else v;
            const done = new.corners.items;
            if (done.len > first and done[done.len - 1] == own) continue;
            new.corners.appendAssumeCapacity(own);
            uses += @intFromBool(own == target);
        }
        var face = new.corners.items[first..];
        if (face.len > 1 and face[0] == face[face.len - 1]) {
            uses -= @intFromBool(face[0] == target);
            face = face[0 .. face.len - 1];
        }
        // Una cara que pasa dos veces por un vértice ya no es un polígono simple.
        if (face.len < 3 or uses > 1) {
            new.corners.shrinkRetainingCapacity(first);
            continue;
        }
        new.corners.shrinkRetainingCapacity(first + face.len);
        try new.close();
        kept.appendAssumeCapacity(@intCast(f));
    }
    const map = try new.compact();
    result.* = map[target];
    return carry(w, old, &new, .{ .count = kept.items.len, .kept = kept.items });
}

/// Crea una cara con los vértices dados, en orden alrededor de su centro. Se
/// orienta como sus vecinas o, si no tiene, hacia `toward`.
fn fill(w: *Work, old: View, vertices: []const u32, toward: V) Error!View {
    const n = vertices.len;
    if (n < 3) return w.fail("hacen falta al menos 3 vértices");
    var center = m.zero;
    for (vertices) |v| center += old.at(v);
    center *= splat(1.0 / @as(f32, @floatFromInt(n)));
    const x = normalize(old.at(vertices[0]) - center);
    var widest = m.zero;
    for (vertices) |v| {
        const c = cross(x, old.at(v) - center);
        if (rank(length(c)) >= rank(length(widest))) widest = c;
    }
    const normal = normalize(widest);
    if (@reduce(.And, normal == m.zero)) return w.fail("los vértices están en línea");
    const y = cross(normal, x);

    const Turn = struct {
        angle: f32,
        v: u32,
        fn less(_: void, a: @This(), b: @This()) bool {
            return rank(a.angle) < rank(b.angle);
        }
    };
    const turns = try w.a.alloc(Turn, n);
    for (turns, vertices) |*t, v| {
        const arm = old.at(v) - center;
        t.* = .{ .v = v, .angle = std.math.atan2(dot(arm, y), dot(arm, x)) };
    }
    std.mem.sort(Turn, turns, {}, Turn.less);
    const face = try w.a.alloc(u32, n);
    for (face, turns) |*v, t| v.* = t.v;

    const directed = try Sides.single(w, old);
    var forward: usize = 0;
    var backward: usize = 0;
    for (face, 0..) |v, i| {
        forward += @intFromBool(directed.find(v, after(face, i)).len > 0);
        backward += @intFromBool(directed.find(after(face, i), v).len > 0);
    }
    if (if (forward == backward) dot(normal, toward - center) < 0 else backward < forward) {
        std.mem.reverse(u32, face);
        forward = backward;
    }
    if (forward > 0) return w.fail("ya hay caras entre esos vértices");
    var new = try copied(w, old, 0, 1, n);
    try new.push(face);
    return carry(w, old, &new, .{ .count = old.ends.len });
}

fn deleteFaces(w: *Work, old: View, list: []const u32) Error!View {
    const gone = try flags(w.a, old.ends.len);
    for (list) |f| gone[f] = true;
    var new = try Build.init(w.a, old.positions.len, old.ends.len, old.corners.len);
    new.positions.appendSliceAssumeCapacity(old.positions);
    var uvs: List(Uv) = .empty;
    try uvs.ensureTotalCapacity(w.a, old.uvs.len);
    for (gone, 0..) |skip, f| {
        if (skip) continue;
        try new.push(old.face(f));
        if (old.uvs.len > 0) uvs.appendSliceAssumeCapacity(old.uv(f));
    }
    _ = try new.compact();
    var view = new.view();
    view.uvs = uvs.items;
    return view;
}

// ------------------------------------------------------------------ biselado

/// Extremo de un bisel: del punto de una cara al de la otra, junto a `vertex`.
const End = struct {
    from: u32,
    to: u32,
    vertex: u32,
    /// Vértice del otro extremo de la arista.
    other: u32,
};

/// Puntos intermedios de los extremos, en el sentido de su arista ordenada y
/// seguidos desde `first`. Dos biseles que comparten extremo comparten los puntos.
const Arcs = struct {
    const Arc = struct { uses: u32, first: u32 };
    map: std.AutoHashMapUnmanaged(u64, Arc) = .empty,
    count: u32,

    fn has(s: *const Arcs, a: u32, b: u32) bool {
        return s.map.contains(key(a, b));
    }

    /// Añade los puntos que hay entre `from` y `to`, sin ellos.
    fn along(s: *const Arcs, a: Allocator, from: u32, to: u32, out: *List(u32)) Error!void {
        const arc = s.map.get(key(from, to)) orelse return;
        for (0..s.count) |i| {
            const k: u32 = @intCast(i);
            try out.append(a, arc.first + if (from < to) k else s.count - 1 - k);
        }
    }

    /// Las esquinas de un polígono con las curvas de sus lados.
    fn border(s: *const Arcs, a: Allocator, face: []const u32, out: *List(u32)) Error!void {
        for (face, 0..) |v, i| {
            try out.append(a, v);
            try s.along(a, v, after(face, i), out);
        }
    }
};

/// Curva entre dos puntos, tangente a las rectas que los unen con `corner`. Si
/// ambos distan lo mismo de él, es un arco de circunferencia exacto.
fn arcPoint(from: V, to: V, corner: V, t: f32) V {
    const cosine = dot(normalize(from - corner), normalize(to - corner));
    // Seno de la mitad del ángulo de la esquina.
    const weight = @sqrt(@max((1.0 - cosine) * 0.5, 0));
    const a = (1.0 - t) * (1.0 - t);
    const b = 2.0 * t * (1.0 - t) * weight;
    const c = t * t;
    return (from * splat(a) + corner * splat(b) + to * splat(c)) * splat(1.0 / (a + b + c));
}

fn part(i: usize, n: usize) f32 {
    return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
}

fn roundEnds(a: Allocator, ends: []const End, segments: u32, old: View, new: *Build) Error!Arcs {
    var arcs: Arcs = .{ .count = segments - 1 };
    try arcs.map.ensureTotalCapacity(a, @intCast(ends.len));
    for (ends) |e| {
        if (e.from == e.to) continue;
        const slot = arcs.map.getOrPutAssumeCapacity(key(e.from, e.to));
        if (!slot.found_existing) slot.value_ptr.* = .{ .uses = 0, .first = none };
        slot.value_ptr.uses += 1;
    }
    for (ends) |e| {
        if (e.from == e.to) continue;
        const arc = arcs.map.getPtr(key(e.from, e.to)).?;
        if (arc.first != none) continue;
        const from = new.at(@min(e.from, e.to));
        const to = new.at(@max(e.from, e.to));
        const vertex = old.at(e.vertex);
        const corner = if (arc.uses > 1) vertex // dos biseles unidos a inglete
            else blk: {
                const direction = normalize(old.at(e.other) - vertex);
                break :blk vertex + direction * splat(dot((from + to) * splat(0.5) - vertex, direction));
            };
        arc.first = @intCast(new.positions.items.len);
        for (1..segments) |i| _ = try new.add(arcPoint(from, to, corner, part(i, segments)));
    }
    return arcs;
}

/// Esfera que toca las caras de una esquina, o un plano si es casi plana.
const Ball = struct {
    flat: bool,
    center: V,

    /// Lleva `p` a la distancia `radius` del centro.
    fn lift(s: Ball, p: V, radius: f32) V {
        return if (s.flat) p else s.center + normalize(p - s.center) * splat(radius);
    }
    fn distance(s: Ball, p: V) f32 {
        return length(p - s.center);
    }
};

/// Triángulo curvo con rejilla. Los bordes van en orden y tienen los mismos
/// puntos; `radii` son las distancias de las tres esquinas al centro.
fn curvedTriangle(a: Allocator, borders: [3][]const u32, ball: Ball, radii: [3]f32, new: *Build) Error!void {
    const n = borders[0].len - 1;
    var corners: [3]V = undefined;
    for (&corners, borders) |*c, b| c.* = new.at(b[0]);
    // La fila `row` va del borde 2 (al revés) al borde 1, y tiene `row` tramos.
    const above = try a.alloc(u32, n + 1);
    const line = try a.alloc(u32, n + 1);
    above[0] = borders[0][0];
    for (1..n + 1) |row| {
        for (line[0 .. row + 1], 0..) |*slot, i| {
            if (i == 0) {
                slot.* = borders[2][n - row];
            } else if (i == row) {
                slot.* = borders[0][row];
            } else if (row == n) {
                slot.* = borders[1][n - i];
            } else {
                const x, const y, const z = .{ part(n - row, n), part(i, n), part(row - i, n) };
                const flat = corners[0] * splat(x) + corners[1] * splat(y) + corners[2] * splat(z);
                slot.* = try new.add(ball.lift(flat, radii[0] * x + radii[1] * y + radii[2] * z));
            }
        }
        for (0..row) |i| {
            try new.push(&.{ above[i], line[i + 1], line[i] });
            if (i + 1 < row) try new.push(&.{ above[i], above[i + 1], line[i + 1] });
        }
        @memcpy(above[0 .. row + 1], line[0 .. row + 1]);
    }
}

/// Cubre la esquina `vertex`, rodeada por `cap`. Donde se juntan tres biseles
/// perpendiculares iguales el resultado es un trozo de esfera.
fn roundCap(a: Allocator, cap: []const u32, arcs: *const Arcs, segments: u32, vertex: V, new: *Build) Error!void {
    var border: List(u32) = .empty;
    try arcs.border(a, cap, &border);
    var curved: usize = 0;
    for (cap, 0..) |v, i| curved += @intFromBool(arcs.has(v, after(cap, i)));
    // Con menos de tres arcos la esquina es casi plana.
    if (curved < 3) return new.push(border.items);

    const count: f32 = @floatFromInt(cap.len);
    var middle = m.zero;
    for (cap) |v| middle += new.at(v);
    middle *= splat(1.0 / count);
    // La esfera toca cada cara justo en su punto de `cap`, así que ese punto, su
    // centro y `vertex` forman un ángulo recto. De ahí sale dónde está el centro.
    const height = length(vertex - middle);
    var spread: f32 = 0;
    for (cap) |v| spread += dot(new.at(v) - middle, new.at(v) - middle);
    spread /= count;
    const flat = height * height <= 1e-4 * spread;
    const axis = normalize(vertex - middle);
    const depth = if (flat) 0 else spread / height;
    const ball: Ball = .{ .flat = flat, .center = middle - axis * splat(depth) };
    const reach = @sqrt(spread + depth * depth);
    const top = if (flat) middle else ball.center + axis * splat(reach);

    if (curved == cap.len) {
        const curves = try a.alloc([]const u32, cap.len);
        for (curves, cap, 0..) |*c, v, i| {
            var line: List(u32) = .empty;
            try line.append(a, v);
            try arcs.along(a, v, after(cap, i), &line);
            try line.append(a, after(cap, i));
            c.* = line.items;
        }
        if (cap.len == 3) {
            var radii: [3]f32 = undefined;
            for (&radii, cap) |*r, v| r.* = ball.distance(new.at(v));
            return curvedTriangle(a, curves[0..3].*, ball, radii, new);
        }
        // Con más lados, un triángulo por lado con la punta en el centro.
        const center = try new.add(top);
        const size = segments + 1;
        const spokes = try a.alloc(u32, cap.len * size);
        for (cap, 0..) |v, k| {
            const p = new.at(v);
            const radius = ball.distance(p);
            const spoke = spokes[k * size ..][0..size];
            spoke[0] = v;
            for (1..segments) |i| {
                const t = part(i, segments);
                spoke[i] = try new.add(ball.lift(p + (top - p) * splat(t), radius * (1.0 - t) + reach * t));
            }
            spoke[segments] = center;
        }
        const back = try a.alloc(u32, size);
        for (cap, 0..) |v, i| {
            @memcpy(back, spokes[i * size ..][0..size]);
            std.mem.reverse(u32, back);
            const next = spokes[(i + 1) % cap.len * size ..][0..size];
            const radii = [3]f32{ ball.distance(new.at(v)), ball.distance(new.at(after(cap, i))), reach };
            try curvedTriangle(a, .{ curves[i], next, back }, ball, radii, new);
        }
        return;
    }
    // Si algún lado es recto, anillos cada vez más pequeños.
    const rings = (segments + 1) / 2;
    var outer: []u32 = try a.dupe(u32, border.items);
    var inner = try a.alloc(u32, outer.len);
    for (1..rings) |ring| {
        const t = part(ring, rings);
        for (inner, border.items) |*slot, v| {
            const p = new.at(v);
            slot.* = try new.add(ball.lift(p + (top - p) * splat(t), ball.distance(p) * (1.0 - t) + reach * t));
        }
        for (outer, inner, 0..) |v, x, i| try new.push(&.{ v, after(outer, i), after(inner, i), x });
        std.mem.swap([]u32, &outer, &inner);
    }
    const tip = try new.add(top);
    for (outer, 0..) |v, i| try new.push(&.{ v, after(outer, i), tip });
}

/// Sustituye cada arista por una banda de anchura `wanted`, plana o redondeada
/// con varios `segments`.
///
/// Alrededor de cada vértice afectado, una arista sin biselar aporta un punto que
/// se desliza por ella, y una esquina entre dos biseladas, uno interior. Con esos
/// puntos se rehacen las caras, los biseles y la tapa.
fn bevel(w: *Work, old: View, edges: []const u64, wanted: f32, segments: u32) Error!View {
    const a = w.a;
    const directed = try Sides.single(w, old);
    // Por esquina, si se bisela el lado que empieza en ella.
    const beveled = try flags(a, old.corners.len);
    const touched = try flags(a, old.positions.len);
    var shortest = std.math.inf(f32);
    var around: usize = 0;
    for (edges) |k| {
        const p, const q = ofKey(k);
        for ([2][2]u32{ .{ p, q }, .{ q, p } }) |side| {
            for (directed.find(side[0], side[1])) |s| beveled[s.corner] = true;
            if (touched[side[0]]) continue;
            touched[side[0]] = true;
            // Dos biseles no deben cruzarse en mitad de una arista.
            for (directed.of(side[0])) |s| {
                shortest = @min(shortest, length(old.at(s.to) - old.at(side[0])));
                around += 1;
            }
        }
    }
    const width = @min(@max(wanted, 0), shortest * 0.45);

    var new = try Build.init(
        a,
        old.positions.len + around * segments,
        old.ends.len + edges.len * segments + around,
        old.corners.len + around + edges.len * segments * 4,
    );
    new.positions.appendSliceAssumeCapacity(old.positions);
    // Por esquina, el punto o los dos puntos que la sustituyen.
    const replacement = try a.alloc([2]u32, old.corners.len);
    @memset(replacement, .{ none, none });
    const Cap = struct { vertex: u32, end: usize };
    var caps: List(Cap) = .empty;
    var cap: List(u32) = .empty;
    var slides: List([2]u32) = .empty;
    for (touched, 0..) |is, index| {
        if (!is) continue;
        const v: u32 = @intCast(index);
        const p = old.at(v);
        const group = directed.of(v);
        if (group.len == 0) return w.fail("no se puede biselar junto a un borde abierto");
        var first = group[0];
        for (group) |s| {
            if (s.corner < first.corner) first = s;
        }
        slides.clearRetainingCapacity();
        var here = first;
        var step: usize = 0;
        while (step == 0 or here.corner != first.corner) : (step += 1) {
            const start = old.start(here.face);
            const face = old.face(here.face);
            const i = here.corner - start;
            const previous = before(face, i);
            const next = after(face, i);
            const comes = beveled[if (i == 0) start + face.len - 1 else here.corner - 1];
            const goes = beveled[here.corner];
            var points = [2]u32{ none, none };
            if (comes and goes) {
                points[0] = try new.add(inward(old, face, i, normalize(newell(old.positions, face)), width));
                try cap.append(a, points[0]);
            } else {
                var used: usize = 0;
                for ([2]u32{ previous, next }, [2]bool{ comes, goes }) |to, skip| {
                    if (skip) continue;
                    // Las caras vecinas comparten el punto; suele ser el último.
                    var k = slides.items.len;
                    points[used] = while (k > 0) {
                        k -= 1;
                        if (slides.items[k][0] == to) break slides.items[k][1];
                    } else blk: {
                        const point = try new.add(p + normalize(old.at(to) - p) * splat(width));
                        try slides.append(a, .{ to, point });
                        break :blk point;
                    };
                    used += 1;
                }
            }
            if (!goes) try cap.append(a, if (points[1] != none) points[1] else points[0]);
            replacement[here.corner] = points;
            // La cara vecina, en sentido antihorario alrededor de `v`.
            const found = directed.find(v, previous);
            if (found.len == 0) return w.fail("no se puede biselar junto a un borde abierto");
            here = found[0];
        }
        if (step != group.len) return w.fail("la malla se toca a sí misma en un vértice");
        try caps.append(a, .{ .vertex = v, .end = cap.items.len });
    }

    // Los dos extremos de cada banda.
    const ends = try a.alloc(End, edges.len * 2);
    for (edges, 0..) |k, i| {
        const p, const q = ofKey(k);
        const f = directed.find(p, q);
        const g = directed.find(q, p);
        if (f.len == 0 or g.len == 0) return w.fail("no se puede biselar una arista del borde");
        const following = struct {
            fn following(mesh: View, s: Side) usize {
                return if (s.corner + 1 == mesh.ends[s.face]) mesh.start(s.face) else s.corner + 1;
            }
        }.following;
        ends[i * 2] = .{
            .from = replacement[f[0].corner][0],
            .to = replacement[following(old, g[0])][0],
            .vertex = p,
            .other = q,
        };
        ends[i * 2 + 1] = .{
            .from = replacement[following(old, f[0])][0],
            .to = replacement[g[0].corner][0],
            .vertex = q,
            .other = p,
        };
    }
    const arcs = if (segments > 1) try roundEnds(a, ends, segments, old, &new) else Arcs{ .count = 0 };

    var scratch: List(u32) = .empty;
    for (0..old.ends.len) |f| {
        const face = old.face(f);
        const points = replacement[old.start(f)..old.ends[f]];
        const changed = for (points) |p| {
            if (p[0] != none) break true;
        } else false;
        if (!changed) {
            try new.push(face);
            continue;
        }
        scratch.clearRetainingCapacity();
        for (face, points) |v, p| {
            try scratch.append(a, if (p[0] == none) v else p[0]);
            if (p[1] != none) try scratch.append(a, p[1]);
        }
        // Las caras que terminan en un extremo siguen su curva.
        try arcs.border(a, scratch.items, &new.corners);
        try new.close();
    }
    var rows: [2]List(u32) = .{ .empty, .empty };
    for (0..edges.len) |i| {
        for (&rows, ends[i * 2 ..][0..2]) |*row, e| {
            row.clearRetainingCapacity();
            try row.append(a, e.from);
            try arcs.along(a, e.from, e.to, row);
            // Un extremo en punta no tiene curva.
            while (row.items.len < segments) try row.append(a, e.from);
            try row.append(a, e.to);
        }
        const near = rows[0].items;
        const far = rows[1].items;
        for (0..segments) |k| {
            var strip: [4]u32 = undefined;
            var n: usize = 0;
            for ([4]u32{ far[k], near[k], near[k + 1], far[k + 1] }) |v| {
                if (n > 0 and strip[n - 1] == v) continue;
                strip[n] = v;
                n += 1;
            }
            if (n > 1 and strip[0] == strip[n - 1]) n -= 1;
            // En las puntas pueden quedarse sin área.
            if (n >= 3) try new.push(strip[0..n]);
        }
    }
    var first: usize = 0;
    for (caps.items) |c| {
        const own = cap.items[first..c.end];
        first = c.end;
        if (own.len >= 3) try roundCap(a, own, &arcs, segments, old.at(c.vertex), &new);
    }
    _ = try new.compact();
    return carry(w, old, &new, .{ .count = old.ends.len });
}

// ------------------------------------------------------------------ corte

/// Dónde cruza un plano la malla: en el vértice `a` o, si `b` no es `none`, en la
/// arista que los une.
const Crossing = struct { a: u32, b: u32, point: V, accepted: bool };

/// Cruces con un plano. `side` es la distancia con signo de cada vértice a él, y
/// exactamente 0 en los que se consideran encima.
fn crossings(w: *Work, mesh: View, side: []const f32) Error![]Crossing {
    var found: List(Crossing) = .empty;
    for (side, 0..) |s, v| {
        if (s != 0) continue;
        try found.append(w.a, .{ .a = @intCast(v), .b = none, .point = mesh.positions[v], .accepted = true });
    }
    for (try uniqueEdges(w.a, mesh)) |e| {
        const s = side[e[0]];
        const t = side[e[1]];
        if (!((s < 0 and t > 0) or (s > 0 and t < 0))) continue;
        const p = mesh.at(e[0]);
        const point = p + (mesh.at(e[1]) - p) * splat(s / (s - t));
        try found.append(w.a, .{ .a = e[0], .b = e[1], .point = point, .accepted = true });
    }
    return found.items;
}

/// Si un punto del plano de la cara está dentro de ella. Se proyecta sobre el eje
/// dominante y se cuentan cruces.
fn contains(mesh: View, face: []const u32, normal: V, p: V) bool {
    const n: [3]f32 = @abs(normal);
    const x: usize, const y: usize = if (n[0] >= n[1] and n[0] >= n[2])
        .{ 1, 2 }
    else if (n[1] >= n[2]) .{ 0, 2 } else .{ 0, 1 };
    const at: P = p;
    var in = false;
    for (face, 0..) |v, i| {
        const a = mesh.positions[v];
        const b = mesh.positions[after(face, i)];
        if ((a[y] > at[y]) != (b[y] > at[y]) and
            at[x] < (b[x] - a[x]) * (at[y] - a[y]) / (b[y] - a[y]) + a[x]) in = !in;
    }
    return in;
}

/// Divide las caras por las rectas que unen cruces consecutivos, si ambos están
/// aceptados. Los cruces deben venir completos del mismo plano, para saber qué
/// tramos de una cara cóncava quedan dentro de ella. `lines` recibe las aristas
/// del corte. Devuelve `null` si no corta nada.
fn cut(w: *Work, old: View, found: []const Crossing, lines: *List([2]u32)) Error!?View {
    const a = w.a;
    const on_vertex = try filled(a, old.positions.len);
    // Descarta sin buscar casi todas las aristas que no se cruzan.
    const maybe = try flags(a, old.positions.len);
    var on_edge: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (found, 0..) |c, i| {
        if (c.b == none) {
            on_vertex[c.a] = @intCast(i);
        } else {
            maybe[@min(c.a, c.b)] = true;
            try on_edge.put(a, key(c.a, c.b), @intCast(i));
        }
    }

    // Por cara, los pares de cruces que hay que unir.
    const Chord = struct { face: u32, i: u32, j: u32 };
    var chords: List(Chord) = .empty;
    const Hit = struct {
        i: u32,
        at: f32,
        fn less(_: void, p: @This(), q: @This()) bool {
            return rank(p.at) < rank(q.at);
        }
    };
    var hits: List(Hit) = .empty;
    for (0..old.ends.len) |f| {
        const face = old.face(f);
        hits.clearRetainingCapacity();
        var accepted: usize = 0;
        for (face, 0..) |v, k| {
            const next = after(face, k);
            const edge = if (maybe[@min(v, next)]) on_edge.get(key(v, next)) orelse none else none;
            for ([2]u32{ on_vertex[v], edge }) |i| {
                if (i == none) continue;
                try hits.append(a, .{ .i = i, .at = 0 });
                accepted += @intFromBool(found[i].accepted);
            }
        }
        if (accepted < 2) continue;
        // Todos los cruces están en una recta; se ordenan a lo largo de ella.
        const start = found[hits.items[0].i].point;
        var along = m.zero;
        for (hits.items) |h| {
            const d = found[h.i].point - start;
            if (rank(length(d)) >= rank(length(along))) along = d;
        }
        for (hits.items) |*h| h.at = dot(found[h.i].point - start, along);
        std.mem.sort(Hit, hits.items, {}, Hit.less);
        const normal = newell(old.positions, face);
        for (hits.items[0 .. hits.items.len - 1], hits.items[1..]) |p, q| {
            const c = found[p.i];
            const d = found[q.i];
            if (!c.accepted or !d.accepted) continue;
            if (c.b == none and d.b == none) {
                // Puede que ya los una una arista.
                const joined = for (face, 0..) |v, k| {
                    if (key(v, after(face, k)) == key(c.a, d.a)) break true;
                } else false;
                if (joined) continue;
            }
            if (!contains(old, face, normal, (c.point + d.point) * splat(0.5))) continue;
            try chords.append(a, .{ .face = @intCast(f), .i = p.i, .j = q.i });
        }
    }
    if (chords.items.len == 0) return null;

    // Solo se añaden los vértices que usa algún corte.
    const extra = chords.items.len;
    var new = try Build.init(a, old.positions.len + extra * 2, old.ends.len + extra, old.corners.len + extra * 6);
    new.positions.appendSliceAssumeCapacity(old.positions);
    const vertices = try filled(a, found.len);
    for (chords.items) |c| {
        for ([2]u32{ c.i, c.j }) |i| {
            if (vertices[i] != none) continue;
            vertices[i] = if (found[i].b == none) found[i].a else try new.add(found[i].point);
        }
    }

    var added: List(u32) = .empty;
    var added_ends: List(usize) = .empty;
    var next_chord: usize = 0;
    for (0..old.ends.len) |f| {
        var whole: List(u32) = .empty;
        const has_chords = next_chord < extra and chords.items[next_chord].face == f;
        const face = old.face(f);
        const first = new.corners.items.len;
        const target = if (has_chords) &whole else &new.corners;
        for (face, 0..) |v, k| {
            try target.append(a, v);
            const next = after(face, k);
            if (!maybe[@min(v, next)]) continue;
            const i = on_edge.get(key(v, next)) orelse continue;
            if (vertices[i] != none) try target.append(a, vertices[i]);
        }
        if (!has_chords) {
            try new.close();
            continue;
        }
        var parts: List(List(u32)) = .empty;
        try parts.append(a, whole);
        while (next_chord < extra and chords.items[next_chord].face == f) : (next_chord += 1) {
            const u = vertices[chords.items[next_chord].i];
            const v = vertices[chords.items[next_chord].j];
            try lines.append(a, sorted(u, v));
            for (parts.items) |*piece| {
                const p = std.mem.indexOfScalar(u32, piece.items, u) orelse continue;
                const q = std.mem.indexOfScalar(u32, piece.items, v) orelse continue;
                const low = @min(p, q);
                const high = @max(p, q);
                var inner: List(u32) = .empty;
                try inner.appendSlice(a, piece.items[low .. high + 1]);
                if (high > low) piece.replaceRangeAssumeCapacity(low + 1, high - low - 1, &.{});
                try parts.append(a, inner);
                break;
            }
        }
        std.debug.assert(new.corners.items.len == first);
        try new.push(parts.items[0].items);
        for (parts.items[1..]) |piece| {
            try added.appendSlice(a, piece.items);
            try added_ends.append(a, added.items.len);
        }
    }
    var first: usize = 0;
    for (added_ends.items) |end| {
        try new.push(added.items[first..end]);
        first = end;
    }
    std.sort.pdq([2]u32, lines.items, {}, lessPair);
    var count: usize = 0;
    for (lines.items) |line| {
        if (count > 0 and lessPair({}, lines.items[count - 1], line) == false) continue;
        lines.items[count] = line;
        count += 1;
    }
    lines.shrinkRetainingCapacity(count);
    return try carry(w, old, &new, .{ .count = old.ends.len });
}

// ------------------------------------------------------------------ UV

/// Separación entre trozos, en partes de la imagen.
const gap_share = 0.01;

inline fn mix(a: Uv, b: Uv, t: f32) Uv {
    return .{ a[0] * (1.0 - t) + b[0] * t, a[1] * (1.0 - t) + b[1] * t };
}

/// Doble del área con signo.
fn uvArea(uvs: []const Uv) f32 {
    var sum: f32 = 0;
    for (uvs, 0..) |a, i| {
        const b = uvs[if (i + 1 == uvs.len) 0 else i + 1];
        sum += a[0] * b[1] - a[1] * b[0];
    }
    return sum;
}

inline fn samePlace(a: P, b: P) bool {
    return @as(u96, @bitCast(placeKey(a))) == @as(u96, @bitCast(placeKey(b)));
}
/// -0 y 0 son el mismo sitio.
inline fn placeKey(p: P) [3]u32 {
    var k: [3]u32 = undefined;
    for (&k, p) |*o, c| o.* = if (c == 0) 0 else @bitCast(c);
    return k;
}

/// Caras que tocan cada sitio, aunque lo hagan con vértices distintos.
const Near = struct {
    /// Vértice que representa a cada sitio.
    table: []u32,
    starts: []u32,
    list: []u32,

    fn slot(s: Near, mesh: View, p: P) usize {
        const k = placeKey(p);
        var h = (@as(u64, k[0]) | @as(u64, k[1]) << 32) *% 0x9E3779B97F4A7C15;
        h = (h ^ (h >> 29) ^ k[2]) *% 0xBF58476D1CE4E5B9;
        var i = (h ^ (h >> 32)) & (s.table.len - 1);
        while (s.table[i] != none and !samePlace(mesh.positions[s.table[i]], p)) i = (i + 1) & (s.table.len - 1);
        return i;
    }

    fn init(a: Allocator, mesh: View) Error!Near {
        const size = std.math.ceilPowerOfTwoAssert(usize, mesh.positions.len * 2 + 2);
        var s: Near = .{ .table = try filled(a, size), .starts = undefined, .list = undefined };
        const group = try a.alloc(u32, mesh.positions.len);
        for (mesh.positions, group, 0..) |p, *g, v| {
            const i = s.slot(mesh, p);
            if (s.table[i] == none) s.table[i] = @intCast(v);
            g.* = s.table[i];
        }
        s.starts = try a.alloc(u32, mesh.positions.len + 2);
        @memset(s.starts, 0);
        for (mesh.corners) |v| s.starts[group[v] + 2] += 1;
        for (2..s.starts.len) |i| s.starts[i] += s.starts[i - 1];
        s.list = try a.alloc(u32, mesh.corners.len);
        for (0..mesh.ends.len) |f| {
            for (mesh.face(f)) |v| {
                s.list[s.starts[group[v] + 1]] = @intCast(f);
                s.starts[group[v] + 1] += 1;
            }
        }
        return s;
    }

    fn of(s: Near, mesh: View, p: P) []const u32 {
        const v = s.table[s.slot(mesh, p)];
        return if (v == none) &.{} else s.list[s.starts[v]..s.starts[v + 1]];
    }
};

/// De qué cara anterior procede cada una de las primeras `count`.
const Origin = struct { count: usize, kept: ?[]const u32 = null };

/// Da UV a todas las caras tras una operación, si las había. Las que no proceden
/// de otra se deducen: las que son un trozo de una cara anterior siguen su dibujo,
/// y el resto continúa el de una vecina.
fn carry(w: *Work, old: View, new: *const Build, origin: Origin) Error!View {
    var mesh = new.view();
    if (old.uvs.len == 0) return mesh;
    const a = w.a;
    const uvs = try a.alloc(Uv, mesh.corners.len);
    const missing = try flags(a, mesh.ends.len);
    var near: ?Near = null;
    var points: List(V) = .empty;
    var corners: List(V) = .empty;
    var tried: List(u32) = .empty;
    for (missing, 0..) |*miss, f| {
        const face = mesh.face(f);
        const own = uvs[mesh.start(f)..mesh.ends[f]];
        if (f < origin.count) {
            const source = if (origin.kept) |k| k[f] else f;
            const was = old.face(source);
            const same = was.len == face.len and for (was, face) |x, y| {
                if (!samePlace(old.positions[x], mesh.positions[y])) break false;
            } else true;
            if (same) {
                @memcpy(own, old.uv(source));
            } else {
                const at = try mesh.points(a, f, &points);
                miss.* = !sample(old, source, try old.points(a, source, &corners), at, false, own);
            }
            continue;
        }
        if (near == null) near = try Near.init(a, old);
        const at = try mesh.points(a, f, &points);
        tried.clearRetainingCapacity();
        miss.* = search: for (face) |v| {
            for (near.?.of(old, mesh.positions[v])) |source| {
                if (std.mem.indexOfScalar(u32, tried.items, source) != null) continue;
                try tried.append(a, source);
                if (sample(old, source, try old.points(a, source, &corners), at, true, own)) break :search false;
            }
        } else true;
    }
    try unfoldMissing(w, mesh, uvs, missing);
    mesh.uvs = uvs;
    return mesh;
}

/// UV de unos puntos según la cara `source`. Con `within`, solo si todos están en
/// ella y juntos tienen área.
fn sample(old: View, source: usize, corners: []const V, points: []const V, within: bool, out: []Uv) bool {
    const uvs = old.uv(source);
    const normal = newellOf(corners);
    if (within and dot(newellOf(points), normal) <= dot(normal, normal) * 1e-9) return false;
    const plane = Plane.init(corners, uvs) orelse return false;
    const size = @sqrt(length(normal));
    const unit = normalize(normal);
    next: for (points, out) |p, *o| {
        for (corners, 0..) |c, i| {
            const j = if (i + 1 == corners.len) 0 else i + 1;
            const side = corners[j] - c;
            const t = @min(@max(dot(p - c, side) / @max(dot(side, side), 1e-30), 0), 1);
            if (length(c + side * splat(t) - p) < size * 1e-5) {
                o.* = mix(uvs[i], uvs[j], t);
                continue :next;
            }
        }
        if (within and !(@abs(dot(p - plane.origin, unit)) < size * 1e-3)) return false;
        o.* = plane.at(p);
    }
    return true;
}

/// Las caras sin UV continúan el dibujo de una vecina, como si se doblara el papel
/// por la arista común. Sin vecinas, se proyectan desde un eje.
fn unfoldMissing(w: *Work, mesh: View, uvs: []Uv, missing: []bool) Error!void {
    if (std.mem.indexOfScalar(bool, missing, true) == null) return;
    const a = w.a;
    const around = try Sides.init(a, mesh, null, false);
    var queue: List(u32) = .empty;
    for (missing, 0..) |miss, f| {
        if (miss) continue;
        const face = mesh.face(f);
        const useful = search: for (face, 0..) |v, i| {
            const next = after(face, i);
            for (around.find(@min(v, next), @max(v, next))) |s| if (missing[s.face]) break :search true;
        } else false;
        if (useful) try queue.append(a, @intCast(f));
    }
    var corners: List(V) = .empty;
    var fresh: List(Uv) = .empty;
    var done: usize = 0;
    while (done < queue.items.len) : (done += 1) {
        const f = queue.items[done];
        const face = mesh.face(f);
        const own = uvs[mesh.start(f)..mesh.ends[f]];
        const plane = Plane.init(try mesh.points(a, f, &corners), own) orelse continue;
        const normal = normalize(mesh.normal(f));
        for (face, 0..) |v, i| {
            const next = after(face, i);
            for (around.find(@min(v, next), @max(v, next))) |s| {
                const g = s.face;
                if (!missing[g]) continue;
                const from = mesh.at(v);
                const side = mesh.at(next) - from;
                const square = @max(dot(side, side), 1e-30);
                // Hacia fuera de `f`; en `g`, hacia dentro.
                const outward = plane.along(normalize(cross(side, normal)));
                const other = mesh.face(g);
                const same = for (other, 0..) |x, k| {
                    if (x == v and after(other, k) == next) break true;
                } else false;
                const turned = normalize(cross(normalize(mesh.normal(g)), side));
                const inside_ = turned * splat(if (same) 1 else -1);
                try fresh.resize(a, other.len);
                for (fresh.items, other) |*o, x| {
                    const d = mesh.at(x) - from;
                    const base = mix(own[i], own[if (i + 1 == own.len) 0 else i + 1], dot(d, side) / square);
                    o.* = plus(base, outward, dot(d, inside_));
                }
                if (!finiteUvs(fresh.items)) continue;
                @memcpy(uvs[mesh.start(g)..mesh.ends[g]], fresh.items);
                missing[g] = false;
                try queue.append(a, g);
            }
        }
    }
    for (missing, 0..) |miss, f| if (miss) boxFace(mesh, uvs, f);
}

/// Vuelve a repartir la imagen en las caras que tienen área pero ocupan una línea
/// en la imagen, como las paredes de una extrusión recién hecha.
fn unfoldFlat(w: *Work, mesh: View) Error![]Uv {
    const uvs = try w.a.dupe(Uv, mesh.uvs);
    const missing = try flags(w.a, mesh.ends.len);
    const Context = struct { mesh: View, missing: []bool };
    tasks.split(tasks.Pool.shared(), missing.len, 4096, Context{ .mesh = mesh, .missing = missing }, struct {
        fn part(c: Context, _: usize, from: usize, to: usize) void {
            for (c.missing[from..to], from..) |*miss, f| {
                miss.* = @abs(uvArea(c.mesh.uv(f))) < 1e-9 and length(c.mesh.normal(f)) > 0;
            }
        }
    }.part);
    try unfoldMissing(w, mesh, uvs, missing);
    return uvs;
}

/// Copia de las UV o, si no hay, las que salen de proyectar desde los ejes.
fn ownUvs(w: *Work, mesh: View) Error![]Uv {
    if (mesh.uvs.len > 0) return w.a.dupe(Uv, mesh.uvs);
    const uvs = try w.a.alloc(Uv, mesh.corners.len);
    for (0..mesh.ends.len) |f| boxFace(mesh, uvs, f);
    return uvs;
}

inline fn sign(x: f32) f32 {
    return std.math.copysign(@as(f32, 1), x);
}

/// Desde el eje hacia el que mira la cara. Igual que el dibujo sin UV: nunca sale
/// reflejado.
fn boxFace(mesh: View, uvs: []Uv, f: usize) void {
    const n: P = mesh.normal(f);
    const x, const y, const z = .{ @abs(n[0]), @abs(n[1]), @abs(n[2]) };
    for (uvs[mesh.start(f)..mesh.ends[f]], mesh.face(f)) |*o, v| {
        const p = mesh.positions[v];
        o.* = if (x > y and x > z)
            .{ -sign(n[0]) * p[2] + 0.5, p[1] + 0.5 }
        else if (y > z)
            .{ p[0] + 0.5, -sign(n[1]) * p[2] + 0.5 }
        else
            .{ sign(n[2]) * p[0] + 0.5, p[1] + 0.5 };
    }
}

/// Reparte la imagen sobre las caras indicadas; las demás no cambian. `how` debe
/// coincidir con `Unwrap` en Rust.
fn unwrap(w: *Work, mesh: View, uvs: []Uv, chosen: []const u32, how: u32) Error!void {
    switch (how) {
        0 => for (chosen) |f| boxFace(mesh, uvs, f),
        1 => try pieces(w, mesh, uvs, chosen),
        else => wrapAround(mesh, uvs, chosen, how == 3),
    }
}

/// Alrededor del eje Y, en un cilindro o en una esfera.
fn wrapAround(mesh: View, uvs: []Uv, chosen: []const u32, sphere: bool) void {
    if (chosen.len == 0) return;
    var lo = mesh.at(mesh.face(chosen[0])[0]);
    var hi = lo;
    for (chosen) |f| for (mesh.face(f)) |v| {
        lo = @min(lo, mesh.at(v));
        hi = @max(hi, mesh.at(v));
    };
    const center = (lo + hi) * splat(0.5);
    const size = hi - lo;
    const turn = struct {
        fn turn(d: V) f32 {
            return std.math.atan2(d[0], d[2]) / tau + 0.5;
        }
    }.turn;
    for (chosen) |f| {
        const face = mesh.face(f);
        const own = uvs[mesh.start(f)..mesh.ends[f]];
        const normal = normalize(mesh.normal(f));
        if (!sphere and @abs(normal[1]) > 0.7) {
            // Tapas: el círculo, centrado en la imagen.
            const width = @max(@max(size[0], size[2]), 1e-20);
            for (own, face) |*o, v| {
                const d = (mesh.at(v) - center) * splat(1.0 / width);
                o.* = .{ 0.5 + d[0], 0.5 - d[2] * sign(normal[1]) };
            }
            continue;
        }
        var middle = m.zero;
        for (face) |v| middle += mesh.at(v);
        const home = turn(middle * splat(1.0 / @as(f32, @floatFromInt(face.len))) - center);
        for (own, face) |*o, v| {
            const d = mesh.at(v) - center;
            const far = std.math.hypot(d[0], d[2]);
            // En el eje no hay ángulo, y una cara no debe cruzar toda la imagen.
            const u = if (far < length(size) * 1e-5) home else turn(d);
            o.* = .{
                u - @round(u - home),
                if (sphere)
                    0.5 + std.math.atan2(d[1], far) / std.math.pi
                else
                    (mesh.at(v)[1] - lo[1]) / @max(size[1], 1e-20),
            };
        }
    }
}

/// Trozo de la malla extendido en la imagen: qué caras tiene, cuánto ocupa en
/// unidades de la malla y dónde se coloca.
const Chart = struct {
    first: usize,
    end: usize,
    size: Uv,
    place: Uv = .{ 0, 0 },

    fn taller(_: void, a: Chart, b: Chart) bool {
        return rank(b.size[1]) < rank(a.size[1]);
    }
};

/// Coloca los trozos por filas en un cuadrado de lado `side`, si caben.
fn pack(charts: []Chart, side: f32) bool {
    const gap = side * gap_share;
    var x = gap;
    var y = gap;
    var row: f32 = 0;
    for (charts) |*c| {
        if (x + c.size[0] + gap > side) {
            x = gap;
            y = y + row + gap;
            row = 0;
        }
        c.place = .{ x, y };
        x += c.size[0] + gap;
        row = @max(row, c.size[1]);
        if (x > side or y + row + gap > side) return false;
    }
    return true;
}

/// Agrupa caras vecinas de orientación parecida, las proyecta sobre su plano y
/// coloca los trozos por filas dentro de la imagen.
fn pieces(w: *Work, mesh: View, uvs: []Uv, chosen: []const u32) Error!void {
    const a = w.a;
    const around = try Sides.init(a, mesh, chosen, false);
    const Seed = struct {
        size: f32,
        face: u32,
        fn less(_: void, p: @This(), q: @This()) bool {
            const x, const y = .{ rank(p.size), rank(q.size) };
            return x > y or (x == y and p.face < q.face);
        }
    };
    const seeds = try a.alloc(Seed, chosen.len);
    const normals = try a.alloc(V, mesh.ends.len);
    const free = try flags(a, mesh.ends.len);
    for (seeds, chosen) |*s, f| {
        normals[f] = mesh.normal(f);
        s.* = .{ .size = length(normals[f]), .face = f };
        free[f] = true;
    }
    std.sort.pdq(Seed, seeds, {}, Seed.less);

    var charts: List(Chart) = .empty;
    var members: List(u32) = .empty;
    try members.ensureTotalCapacity(a, chosen.len);
    for (seeds) |seed| {
        if (!free[seed.face]) continue;
        free[seed.face] = false;
        const direction = normalize(normals[seed.face]);
        const first = members.items.len;
        members.appendAssumeCapacity(seed.face);
        var next = first;
        while (next < members.items.len) : (next += 1) {
            const face = mesh.face(members.items[next]);
            for (face, 0..) |v, i| {
                const to = after(face, i);
                for (around.find(@min(v, to), @max(v, to))) |s| {
                    if (!free[s.face] or !(dot(normalize(normals[s.face]), direction) > 0.7)) continue;
                    free[s.face] = false;
                    members.appendAssumeCapacity(s.face);
                }
            }
        }
        const own = members.items[first..];
        var sum = m.zero;
        for (own) |f| sum += normals[f];
        const normal = normalize(sum);
        const side = if (@abs(normal[1]) > 0.9) V{ 1, 0, 0 } else cross(.{ 0, 1, 0 }, normal);
        const x = normalize(side - normal * splat(dot(side, normal)));
        const y = cross(normal, x);
        var low: Uv = @splat(std.math.floatMax(f32));
        for (own) |f| for (uvs[mesh.start(f)..mesh.ends[f]], mesh.face(f)) |*o, v| {
            o.* = .{ dot(mesh.at(v), x), dot(mesh.at(v), y) };
            low = .{ @min(low[0], o[0]), @min(low[1], o[1]) };
        };
        var size: Uv = .{ 0, 0 };
        for (own) |f| for (uvs[mesh.start(f)..mesh.ends[f]]) |*o| {
            o.* = plus(o.*, low, -1.0);
            size = .{ @max(size[0], o[0]), @max(size[1], o[1]) };
        };
        try charts.append(a, .{ .first = first, .end = members.items.len, .size = size });
    }
    std.mem.sort(Chart, charts.items, {}, Chart.taller);
    var total: f32 = 0;
    var widest: f32 = 0;
    for (charts.items) |c| {
        total += c.size[0] * c.size[1];
        widest = @max(widest, @max(c.size[0], c.size[1]));
    }
    // Lado de un cuadrado en el que caben todos.
    const least = @max(widest, @sqrt(total));
    var side = @max(least, 1e-20);
    while (!pack(charts.items, side)) {
        // Con muchos trozos diminutos la separación manda y no cabrían nunca.
        if (side > least * 64.0 or !std.math.isFinite(side)) {
            for (charts.items) |*c| c.place = .{ 0, 0 };
            break;
        }
        side *= 1.04;
    }
    for (charts.items) |c| for (members.items[c.first..c.end]) |f| {
        for (uvs[mesh.start(f)..mesh.ends[f]]) |*o| {
            o.* = .{ (o[0] + c.place[0]) / side, (o[1] + c.place[1]) / side };
        }
    };
}

// ------------------------------------------------------------------ subdivisión

/// Puntos sumados y cuántos son.
const Total = struct {
    sum: V = m.zero,
    count: u32 = 0,

    inline fn add(t: *Total, p: V) void {
        t.sum += p;
        t.count += 1;
    }
    fn list(a: Allocator, count: usize) Error![]Total {
        const totals = try a.alloc(Total, count);
        @memset(totals, .{});
        return totals;
    }
};

inline fn half(a: Uv, b: Uv) Uv {
    return .{ (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5 };
}

/// Un nivel de subdivisión suave: Catmull-Clark si hay polígonos, o Loop si solo
/// hay triángulos. En ambos, los bordes abiertos y las aristas con más de dos caras
/// se tratan como curvas propias.
fn subdivide(w: *Work, old: View) Error!View {
    return if (old.onlyTriangles()) subdivideTriangles(w, old) else subdividePolygons(w, old);
}

/// Recorre los grupos de lados que comparten arista.
const Shared = struct {
    sides: Sides,
    vertex: u32 = 0,
    at: usize = 0,

    fn next(s: *Shared) ?struct { a: u32, b: u32, sides: []const Side } {
        if (s.at == s.sides.items.len) return null;
        while (s.sides.starts[s.vertex + 1] <= s.at) s.vertex += 1;
        const first = s.at;
        const to = s.sides.items[first].to;
        const end = s.sides.starts[s.vertex + 1];
        while (s.at < end and s.sides.items[s.at].to == to) s.at += 1;
        return .{ .a = s.vertex, .b = to, .sides = s.sides.items[first..s.at] };
    }
};

fn subdividePolygons(w: *Work, old: View) Error!View {
    const a = w.a;
    const count = old.positions.len;
    const corners = old.corners.len;
    const centers = try a.alloc(V, old.ends.len);
    // Por vértice: suma de puntos medios, de centros de cara y de bordes.
    const middles = try Total.list(a, count);
    const around = try Total.list(a, count);
    const border = try Total.list(a, count);
    for (centers, 0..) |*c, f| {
        const face = old.face(f);
        var sum = m.zero;
        for (face) |v| sum += old.at(v);
        c.* = sum * splat(1.0 / @as(f32, @floatFromInt(face.len)));
        for (face) |v| around[v].add(c.*);
    }
    var new = try Build.init(a, count + centers.len + corners, corners, corners * 4);
    new.positions.appendSliceAssumeCapacity(old.positions);
    for (centers) |c| _ = try new.add(c);
    // Vértice nuevo en mitad del lado que empieza en cada esquina.
    const middle = try a.alloc(u32, corners);
    var shared: Shared = .{ .sides = try Sides.init(a, old, null, false) };
    while (shared.next()) |edge| {
        const p = old.at(edge.a);
        const q = old.at(edge.b);
        const center = (p + q) * splat(0.5);
        var point = center;
        if (edge.sides.len == 2) {
            point = center * splat(0.5) + (centers[edge.sides[0].face] + centers[edge.sides[1].face]) * splat(0.25);
        } else {
            border[edge.a].add(q);
            border[edge.b].add(p);
        }
        middles[edge.a].add(center);
        middles[edge.b].add(center);
        const index = try new.add(point);
        for (edge.sides) |s| middle[s.corner] = index;
    }
    for (middles, around, border, 0..) |mid, faces, open, i| {
        const was: V = old.positions[i];
        if (mid.count == 0) continue;
        if (open.count == 0) {
            const n: f32 = @floatFromInt(mid.count);
            const c = faces.sum * splat(1.0 / @as(f32, @floatFromInt(faces.count)));
            new.positions.items[i] = (c + mid.sum * splat(2.0 / n) + was * splat(n - 3.0)) * splat(1.0 / n);
        } else if (open.count == 2) {
            new.positions.items[i] = was * splat(0.75) + open.sum * splat(0.125);
        }
    }
    const uvs = try a.alloc(Uv, old.uvs.len * 4);
    for (0..old.ends.len) |f| {
        const face = old.face(f);
        const start = old.start(f);
        var center: Uv = .{ 0, 0 };
        if (uvs.len > 0) for (old.uv(f)) |u| {
            center = plus(center, u, 1.0 / @as(f32, @floatFromInt(face.len)));
        };
        for (face, start..) |v, i| {
            const previous = if (i == start) start + face.len - 1 else i - 1;
            const next = if (i + 1 == start + face.len) start else i + 1;
            try new.push(&.{ v, middle[i], @intCast(count + f), middle[previous] });
            if (uvs.len == 0) continue;
            const u = old.uvs[i];
            uvs[i * 4 ..][0..4].* = .{ u, half(u, old.uvs[next]), center, half(old.uvs[previous], u) };
        }
    }
    var view = new.view();
    view.uvs = uvs;
    return view;
}

/// Cuatro triángulos por cada uno.
fn subdivideTriangles(w: *Work, old: View) Error!View {
    const a = w.a;
    const count = old.positions.len;
    const corners = old.corners.len;
    const around = try Total.list(a, count);
    const border = try Total.list(a, count);
    var new = try Build.init(a, count + corners, corners / 3 * 4, corners * 4);
    new.positions.appendSliceAssumeCapacity(old.positions);
    const middle = try a.alloc(u32, corners);
    var shared: Shared = .{ .sides = try Sides.init(a, old, null, false) };
    while (shared.next()) |edge| {
        const p = old.at(edge.a);
        const q = old.at(edge.b);
        var point = (p + q) * splat(0.5);
        if (edge.sides.len == 2) {
            const x = old.at(before(old.face(edge.sides[0].face), edge.sides[0].corner % 3));
            const y = old.at(before(old.face(edge.sides[1].face), edge.sides[1].corner % 3));
            point = point * splat(0.75) + (x + y) * splat(0.125);
        } else {
            border[edge.a].add(q);
            border[edge.b].add(p);
        }
        around[edge.a].add(q);
        around[edge.b].add(p);
        const index = try new.add(point);
        for (edge.sides) |s| middle[s.corner] = index;
    }
    for (around, border, 0..) |near, open, i| {
        const was: V = old.positions[i];
        if (near.count == 0) continue;
        if (open.count == 0) {
            const n: f32 = @floatFromInt(near.count);
            const c = 0.375 + 0.25 * @cos(@as(f32, tau) / n);
            const beta = (0.625 - c * c) / n;
            new.positions.items[i] = was * splat(1.0 - n * beta) + near.sum * splat(beta);
        } else if (open.count == 2) {
            new.positions.items[i] = was * splat(0.75) + open.sum * splat(0.125);
        } // en una esquina entre varios bordes no se mueve
    }
    const uvs = try a.alloc(Uv, old.uvs.len * 4);
    for (0..corners / 3) |t| {
        const x, const y, const z = old.corners[t * 3 ..][0..3].*;
        const xy, const yz, const zx = middle[t * 3 ..][0..3].*;
        for ([4][3]u32{ .{ x, xy, zx }, .{ xy, y, yz }, .{ zx, yz, z }, .{ xy, yz, zx } }) |own| try new.push(&own);
        if (uvs.len == 0) continue;
        const u, const v, const s = old.uvs[t * 3 ..][0..3].*;
        const uv, const vs, const su = .{ half(u, v), half(v, s), half(s, u) };
        uvs[t * 12 ..][0..12].* = .{ u, uv, su, uv, v, vs, su, vs, s, uv, vs, su };
    }
    var view = new.view();
    view.uvs = uvs;
    return view;
}

// ------------------------------------------------------------------ modificadores

/// Triángulos que puede tener el resultado.
const limit = 4_000_000;
/// Parte del tamaño a la que un vértice cuenta como pegado al plano del espejo.
const weld = 1e-5;

/// Lo que va en `list` y en `values`: tramos del redondeo, eje y copias en corona;
/// ancho del redondeo, grosor, giro, afinado, radio de la corona, ángulo que se dobla y
/// hacia dónde, y alto y ancho del relieve.
const More = struct {
    steps: u32 = 1,
    axis: u32 = 1,
    ring: u32 = 1,
    round: f32 = 0,
    thick: f32 = 0,
    twist: f32 = 0,
    taper: f32 = 0,
    radius: f32 = 0,
    bend: f32 = 0,
    lean: f32 = 0,
    bumps: f32 = 0,
    grain: f32 = 1,
};

/// Espejos en X, Y y Z, redondeo, niveles de suavizado, relieve, grosor, torsión, afinado
/// y doblado, copias en fila y en corona, en ese orden. Falla, sin gastar memoria, si el resultado
/// sería demasiado grande.
fn modify(w: *Work, start: View, counts: [5]u32, offset: V, list: []const u32, values: []const f32) Error!View {
    var more: More = .{};
    if (list.len == 3 and values.len == 9) {
        for (values) |v| if (!std.math.isFinite(v)) return w.fail("los valores no son válidos");
        more = .{
            .steps = std.math.clamp(list[0], 1, 16),
            .axis = @min(list[1], 2),
            .ring = list[2],
            .round = values[0],
            .thick = values[1],
            .twist = values[2],
            .taper = std.math.clamp(values[3], -0.99, 0.99),
            .radius = values[4],
            .bend = values[5],
            .lean = values[6],
            .bumps = values[7],
            .grain = @max(values[8], 1e-6),
        };
    }

    var mesh = start;
    for (counts[0..3], 0..) |on, axis| {
        if (on == 0) continue;
        try room(w, mesh, 2);
        mesh = try mirrored(w, mesh, axis);
    }
    if (more.round > 0) mesh = try rounded(w, mesh, more.round, more.steps);
    for (0..counts[3]) |_| {
        try room(w, mesh, 4);
        mesh = try subdivide(w, mesh);
        // Sin caras, subdividir más veces no cambia nada.
        if (mesh.ends.len == 0) break;
    }
    if (more.bumps != 0) mesh = try bumpy(w, mesh, more.bumps, more.grain);
    if (more.thick != 0) {
        try room(w, mesh, 4);
        mesh = try thickened(w, mesh, more.thick);
    }
    if (more.twist != 0 or more.taper != 0 or more.bend != 0) mesh = try bent(w, mesh, more);
    if (counts[4] > 1) {
        try room(w, mesh, counts[4]);
        mesh = try repeated(w, mesh, counts[4], offset);
    }
    if (more.ring > 1) {
        try room(w, mesh, more.ring);
        mesh = try ringed(w, mesh, more.ring, more.radius);
    }
    return mesh;
}

fn room(w: *Work, mesh: View, times: usize) Error!void {
    const total = (mesh.corners.len - 2 * mesh.ends.len) *| times;
    if (total <= limit) return;
    const text = "El resultado tendría {d} triángulos; el máximo es {d}";
    return w.fail(try std.fmt.allocPrint(w.a, text, .{ total, @as(usize, limit) }));
}

/// Conserva la mitad positiva, o la negativa si en la positiva no hay nada, y la
/// une con su reflejo por el plano.
fn mirrored(w: *Work, mesh: View, axis: usize) Error!View {
    if (mesh.positions.len == 0) return mesh;
    const a = w.a;
    var low: P = undefined;
    var high: P = undefined;
    if (extent(mesh.positions, &low, &high) < mesh.positions.len) return w.fail("hay vértices no finitos");
    const near = @reduce(.Max, @as(V, high) - @as(V, low)) * weld;
    const Plane2 = struct {
        axis: usize,
        near: f32,
        sign: f32,
        fn side(s: @This(), p: P) f32 {
            const d = p[s.axis] * s.sign;
            return if (@abs(d) <= s.near) 0 else d;
        }
    };
    const plane: Plane2 = .{ .axis = axis, .near = near, .sign = if (high[axis] > near) 1 else -1 };
    const sides = try a.alloc(f32, mesh.positions.len);
    var crosses = false;
    for (sides, mesh.positions) |*s, p| {
        s.* = plane.side(p);
        crosses = crosses or s.* < 0;
    }
    var part_ = mesh;
    if (crosses) {
        var lines: List([2]u32) = .empty;
        if (try cut(w, mesh, try crossings(w, mesh, sides), &lines)) |new| part_ = new;
    }
    // Sobran las caras del otro lado y las que quedan justo en el plano, que
    // acabarían dentro del cuerpo.
    var extra: List(u32) = .empty;
    for (0..part_.ends.len) |f| {
        var far: f32 = 0;
        for (part_.face(f)) |v| {
            const s = plane.side(part_.positions[v]);
            if (@abs(s) >= @abs(far)) far = s;
        }
        if (far <= 0) try extra.append(a, @intCast(f));
    }
    if (extra.items.len == part_.ends.len) return mesh; // plana y sobre el espejo: ya es su reflejo
    part_ = try deleteFaces(w, part_, extra.items);

    const own = part_.positions.len;
    const corners = part_.corners.len;
    var new = try Build.init(a, own * 2, part_.ends.len * 2, corners * 2);
    new.positions.appendSliceAssumeCapacity(part_.positions);
    new.corners.appendSliceAssumeCapacity(part_.corners);
    new.ends.appendSliceAssumeCapacity(part_.ends);
    const twin = try a.alloc(u32, own);
    for (twin, 0..) |*t, v| {
        var p = part_.positions[v];
        if (plane.side(p) == 0) {
            p[axis] = 0;
            new.positions.items[v] = p;
            t.* = @intCast(v);
        } else {
            p[axis] = -p[axis];
            t.* = try new.add(p);
        }
    }
    const uvs = try a.alloc(Uv, part_.uvs.len * 2);
    @memcpy(uvs[0..part_.uvs.len], part_.uvs);
    for (0..part_.ends.len) |f| {
        const face = part_.face(f);
        for (0..face.len) |i| {
            const from = part_.ends[f] - 1 - i;
            if (uvs.len > 0) uvs[new.corners.items.len] = part_.uvs[from];
            new.corners.appendAssumeCapacity(twin[part_.corners[from]]);
        }
        try new.close();
    }
    var view = new.view();
    view.uvs = uvs;
    return view;
}

fn repeated(w: *Work, mesh: View, count: usize, offset: V) Error!View {
    const own = mesh.positions.len;
    if (own *| count > none / 2 or mesh.corners.len *| count > none / 2) {
        return w.fail("El resultado tendría demasiados vértices");
    }
    var new = try Build.init(w.a, own * count, mesh.ends.len * count, mesh.corners.len * count);
    const uvs = try w.a.alloc(Uv, mesh.uvs.len * count);
    for (0..count) |i| {
        const move = offset * splat(@floatFromInt(i));
        for (mesh.positions) |p| new.positions.appendAssumeCapacity(@as(V, p) + move);
        const vertex: u32 = @intCast(own * i);
        for (mesh.corners) |v| new.corners.appendAssumeCapacity(v + vertex);
        const corner: u32 = @intCast(mesh.corners.len * i);
        for (mesh.ends) |end| new.ends.appendAssumeCapacity(end + corner);
        @memcpy(uvs[mesh.uvs.len * i ..][0..mesh.uvs.len], mesh.uvs);
    }
    var view = new.view();
    view.uvs = uvs;
    return view;
}

/// Bisela las aristas que forman esquina. Las que tocan un borde abierto se dejan.
fn rounded(w: *Work, mesh: View, width: f32, segments: u32) Error!View {
    const sides = try Sides.single(w, mesh);
    const open = try flags(w.a, mesh.positions.len);
    for (0..mesh.positions.len) |i| {
        const v: u32 = @intCast(i);
        for (sides.of(v)) |s| if (sides.find(s.to, v).len == 0) {
            open[v] = true;
            open[s.to] = true;
        };
    }
    const normals = try w.a.alloc(P, mesh.ends.len);
    for (normals, 0..) |*n, f| n.* = normalize(mesh.normal(f));
    var chosen: List(u64) = .empty;
    for (0..mesh.positions.len) |i| {
        const v: u32 = @intCast(i);
        for (sides.of(v)) |s| {
            if (s.to < v or open[v] or open[s.to]) continue;
            const other = sides.find(s.to, v)[0];
            // Más de 30 grados.
            if (dot(@as(V, normals[s.face]), @as(V, normals[other.face])) < 0.866) try chosen.append(w.a, key(v, s.to));
        }
    }
    if (chosen.items.len == 0) return mesh;
    const parts = @as(usize, segments) * (2 * segments + 1);
    if (chosen.items.len *| parts > limit) return w.fail("El redondeo tendría demasiados triángulos");
    std.sort.pdq(u64, chosen.items, {}, std.sort.asc(u64));
    return bevel(w, mesh, chosen.items, width, segments);
}

/// Da grosor hacia dentro, o hacia fuera si es negativo: añade la otra cara y cierra
/// los bordes abiertos.
fn thickened(w: *Work, mesh: View, amount: f32) Error!View {
    const a = w.a;
    const own: u32 = @intCast(mesh.positions.len);
    const sides = try Sides.init(a, mesh, null, true);
    const normals = try a.alloc(P, mesh.ends.len);
    const ways = try a.alloc(P, own);
    @memset(ways, .{ 0, 0, 0 });
    for (normals, 0..) |*n, f| {
        n.* = normalize(mesh.normal(f));
        for (mesh.face(f)) |v| ways[v] = @as(V, ways[v]) + @as(V, n.*);
    }
    // Para que las paredes tengan el grosor pedido hay que alejarse más en las esquinas.
    const reach = try a.alloc(f32, own);
    @memset(reach, 1);
    for (ways) |*way| way.* = normalize(way.*);
    for (normals, 0..) |n, f| {
        for (mesh.face(f)) |v| reach[v] = @min(reach[v], @max(dot(@as(V, ways[v]), @as(V, n)), 0.25));
    }
    var new = try Build.init(a, own * 2, mesh.ends.len * 2, mesh.corners.len * 2);
    new.positions.appendSliceAssumeCapacity(mesh.positions);
    for (mesh.positions, ways, reach) |p, way, r| {
        new.positions.appendAssumeCapacity(@as(V, p) - @as(V, way) * splat(amount / r));
    }
    var uvs: List(Uv) = .empty;
    const mapped = mesh.uvs.len > 0;
    // Hacia fuera, la que mira hacia fuera es la nueva.
    for ([2]bool{ amount < 0, amount > 0 }, [2]u32{ 0, own }) |turn, first| for (0..mesh.ends.len) |f| {
        const face = mesh.face(f);
        for (0..face.len) |i| {
            const k = if (turn) face.len - 1 - i else i;
            try new.corners.append(a, face[k] + first);
            if (mapped) try uvs.append(a, mesh.uv(f)[k]);
        }
        try new.close();
    };
    for (0..mesh.ends.len) |f| {
        const face = mesh.face(f);
        for (face, 0..) |v, i| {
            const next = after(face, i);
            if (sides.find(next, v).len > 0) continue;
            const wall = [4]u32{ next, v, v + own, next + own };
            for (0..4) |k| {
                const at = if (amount < 0) 3 - k else k;
                try new.corners.append(a, wall[at]);
                if (mapped) try uvs.append(a, mesh.uv(f)[if (wall[at] % own == v) i else if (i + 1 == face.len) 0 else i + 1]);
            }
            try new.close();
        }
    }
    var view = new.view();
    view.uvs = uvs.items;
    if (mapped) view.uvs = try unfoldFlat(w, view);
    return view;
}

/// Levanta relieve de ruido por la normal de cada vértice.
fn bumpy(w: *Work, mesh: View, height: f32, size: f32) Error!View {
    const ways = try w.a.alloc(P, mesh.positions.len);
    @memset(ways, .{ 0, 0, 0 });
    for (0..mesh.ends.len) |f| {
        const n = normalize(mesh.normal(f));
        for (mesh.face(f)) |v| ways[v] = @as(V, ways[v]) + n;
    }
    for (ways) |*way| way.* = normalize(way.*);
    const new = try w.a.dupe(P, mesh.positions);
    shape.bumps(new, ways, height, size);
    var view = mesh;
    view.positions = new;
    return view;
}

/// Tuerce, afina y dobla a lo largo de un eje.
fn bent(w: *Work, mesh: View, more: More) Error!View {
    const axis = more.axis;
    var low: P = undefined;
    var high: P = undefined;
    if (extent(mesh.positions, &low, &high) < mesh.positions.len) return w.fail("hay vértices no finitos");
    if (mesh.positions.len == 0 or !(high[axis] > low[axis])) return mesh;
    const new = try w.a.dupe(P, mesh.positions);
    if (more.twist != 0 or more.taper != 0) shape.twist(new, axis, low[axis], high[axis], more.twist, more.taper);
    if (more.bend != 0) shape.bend(new, axis, low[axis], high[axis], more.bend, more.lean);
    var view = mesh;
    view.positions = new;
    return view;
}

/// Copias repartidas en una vuelta alrededor del eje Y.
fn ringed(w: *Work, mesh: View, count: u32, radius: f32) Error!View {
    const view = try repeated(w, mesh, count, m.zero);
    const own = mesh.positions.len;
    const new = try w.a.dupe(P, view.positions);
    for (0..count) |i| {
        const turn = tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const c = @cos(turn);
        const s = @sin(turn);
        for (new[own * i ..][0..own]) |*p| {
            const x = p[0] + radius;
            p.* = .{ x * c + p[2] * s, p[1], p[2] * c - x * s };
        }
    }
    var out = view;
    out.positions = new;
    return out;
}

// ------------------------------------------------------------------ sólidos

/// Suma, resta o parte común de dos cuerpos que vienen seguidos en la misma malla. Del
/// primero son los primeros puntos y caras. En `open` deja las aristas que no cierran.
fn solid(w: *Work, mesh: View, how: u32, own_points: u32, own_faces: u32, open: *u32) Error!View {
    if (how > 2 or own_points > mesh.positions.len or own_faces > mesh.ends.len) return w.fail("los cuerpos no son válidos");
    try room(w, mesh, 2);
    var low: P = undefined;
    var high: P = undefined;
    if (extent(mesh.positions, &low, &high) < mesh.positions.len) return w.fail("hay vértices no finitos");
    const out = @import("solid.zig").solve(w.a, &.{
        .positions = mesh.positions,
        .corners = mesh.corners,
        .ends = mesh.ends,
        .uvs = mesh.uvs,
        .triangles = try triangulated(w.a, mesh),
        .own_points = own_points,
        .own_faces = own_faces,
        .how = @enumFromInt(how),
    }, tasks.Pool.shared());
    open.* = out.open;
    var view: View = .{ .positions = out.positions, .corners = out.corners, .ends = out.ends, .uvs = out.uvs };
    if (view.uvs.len > 0) view.uvs = try unfoldFlat(w, view);
    return view;
}

// ------------------------------------------------------------------ mallas nuevas

/// Sus triángulos, con sus vértices y con sus UV si las hay.
fn pulled(w: *Work, mesh: View) Error!struct { [][3]u32, [][3]Uv } {
    const sources = try triangulated(w.a, mesh);
    const uvs = try w.a.alloc([3]Uv, if (mesh.uvs.len > 0) sources.len else 0);
    for (uvs, sources[0..uvs.len]) |*o, t| o.* = .{ mesh.uvs[t[0]], mesh.uvs[t[1]], mesh.uvs[t[2]] };
    for (sources) |*t| t.* = .{ mesh.corners[t[0]], mesh.corners[t[1]], mesh.corners[t[2]] };
    return .{ sources, uvs };
}

/// Con menos triángulos, hasta unos `target`.
fn reduce(w: *Work, mesh: View, target: u32) Error!View {
    var low: P = undefined;
    var high: P = undefined;
    if (extent(mesh.positions, &low, &high) < mesh.positions.len) return w.fail("hay vértices no finitos");
    if (!finiteUvs(mesh.uvs)) return w.fail("hay UV no finitas");
    const sources, const uvs = try pulled(w, mesh);
    const done = try @import("reduce.zig").reduce(w.a, mesh.positions, sources, uvs, target);
    const ends = try w.a.alloc(u32, done.triangles.len);
    for (ends, 1..) |*e, i| e.* = @intCast(i * 3);
    return .{ .positions = done.positions, .corners = @ptrCast(done.triangles), .ends = ends, .uvs = @ptrCast(done.uvs) };
}

/// De nuevo con cuadrados iguales, `cells` a lo largo del lado mayor.
fn remesh(w: *Work, mesh: View, cells: u32) Error!View {
    var low: P = undefined;
    var high: P = undefined;
    if (extent(mesh.positions, &low, &high) < mesh.positions.len) return w.fail("hay vértices no finitos");
    if (!finiteUvs(mesh.uvs)) return w.fail("hay UV no finitas");
    const sources, const uvs = try pulled(w, mesh);
    const done = try @import("remesh.zig").remesh(w.a, mesh.positions, sources, uvs, cells);
    if (done.huge) return w.fail("demasiado detalle: prueba con menos");
    if (done.corners.len == 0) return w.fail("no encierra ningún volumen: una superficie suelta no se puede rehacer");
    const ends = try w.a.alloc(u32, done.corners.len / 4);
    for (ends, 1..) |*e, i| e.* = @intCast(i * 4);
    return .{ .positions = done.positions, .corners = done.corners, .ends = ends, .uvs = done.uvs };
}

/// Con algunas caras mirando al otro lado. Cada una empieza en el mismo vértice.
fn flipped(w: *Work, mesh: View, turned: []const bool) Error!View {
    const corners = try w.a.dupe(u32, mesh.corners);
    const uvs = try w.a.dupe(Uv, mesh.uvs);
    for (turned, 0..) |t, f| if (t) {
        const from = mesh.start(f) + 1;
        std.mem.reverse(u32, corners[from..mesh.ends[f]]);
        if (uvs.len > 0) std.mem.reverse(Uv, uvs[from..mesh.ends[f]]);
    };
    return .{ .positions = mesh.positions, .corners = corners, .ends = mesh.ends, .uvs = uvs };
}

/// Qué caras hay que girar para que todas las de cada pieza miren hacia fuera. Dos vecinas
/// miran al mismo lado si recorren su arista en sentidos contrarios.
fn inverted(w: *Work, mesh: View) Error![]bool {
    const count = mesh.ends.len;
    const sides = try Sides.init(w.a, mesh, null, true);
    const turned = try flags(w.a, count);
    const seen = try flags(w.a, count);
    var middle: [3]f64 = @splat(0);
    for (mesh.positions) |p| for (&middle, p) |*s, x| {
        s.* += x / @as(f64, @floatFromInt(mesh.positions.len));
    };
    var piece: List(u32) = .empty;
    for (0..count) |first| {
        if (seen[first]) continue;
        piece.clearRetainingCapacity();
        try piece.append(w.a, @intCast(first));
        seen[first] = true;
        var volume: f64 = 0;
        var next: usize = 0;
        while (next < piece.items.len) : (next += 1) {
            const f = piece.items[next];
            const face = mesh.face(f);
            const base: @Vector(3, f64) = @as(V, mesh.positions[face[0]]);
            const from = base - @as(@Vector(3, f64), middle);
            for (1..face.len - 1) |i| {
                const x = @as(@Vector(3, f64), @as(V, mesh.positions[face[i]])) - base;
                const y = @as(@Vector(3, f64), @as(V, mesh.positions[face[i + 1]])) - base;
                const own = from[0] * (x[1] * y[2] - x[2] * y[1]) + from[1] * (x[2] * y[0] - x[0] * y[2]) + from[2] * (x[0] * y[1] - x[1] * y[0]);
                volume += if (turned[f]) -own else own;
            }
            for (face, 0..) |v, i| {
                const u = after(face, i);
                const same = sides.find(v, u);
                const other = sides.find(u, v);
                // Con más de dos caras no hay un lado bueno.
                if (same.len + other.len != 2) continue;
                for (same) |s| if (!seen[s.face]) {
                    seen[s.face] = true;
                    turned[s.face] = !turned[f];
                    try piece.append(w.a, s.face);
                };
                for (other) |s| if (!seen[s.face]) {
                    seen[s.face] = true;
                    turned[s.face] = turned[f];
                    try piece.append(w.a, s.face);
                };
            }
        }
        if (volume < 0) for (piece.items) |f| {
            turned[f] = !turned[f];
        };
    }
    return turned;
}

/// Una tira de caras entre dos bordes: los de unas caras, que se quitan, o los de unas
/// aristas. En `first`, la primera cara nueva.
fn bridge(w: *Work, whole: View, chosen: []const u32, edges: []const u64, first: *u32) Error!View {
    const a = w.a;
    var old = whole;
    var lines: List([2]u32) = .empty;
    if (chosen.len > 0) {
        // Por dónde acababan las caras que se quitan, en el sentido que tenían.
        const sides = try Sides.init(a, whole, chosen, true);
        for (chosen) |f| {
            const face = whole.face(f);
            for (face, 0..) |v, i| {
                if (sides.find(after(face, i), v).len == 0) try lines.append(a, .{ v, after(face, i) });
            }
        }
        old = try withoutFaces(w, whole, chosen);
    } else {
        const sides = try Sides.single(w, whole);
        for (edges) |k| {
            const x, const y = ofKey(k);
            const there = sides.find(x, y).len > 0;
            if (there and sides.find(y, x).len > 0) return w.fail("elige bordes abiertos, o las caras de los dos extremos");
            // La tira recorre cada arista al revés que la cara que ya está.
            try lines.append(a, if (there) .{ y, x } else .{ x, y });
        }
    }
    // De aristas sueltas a caminos.
    const following = try filled(a, whole.positions.len);
    const reached = try flags(a, whole.positions.len);
    for (lines.items) |l| {
        if (following[l[0]] != none or reached[l[1]]) return w.fail("cada extremo ha de ser un solo borde, sin cruces");
        following[l[0]] = l[1];
        reached[l[1]] = true;
    }
    var paths: [2][]u32 = undefined;
    var closed: [2]bool = undefined;
    var count: usize = 0;
    for ([2]bool{ false, true }) |round| for (lines.items) |l| {
        const start = l[0];
        // Primero los que tienen principio; luego, los que dan la vuelta.
        if (following[start] == none or (!round and reached[start])) continue;
        if (count == 2) return w.fail("hay más de dos bordes");
        var path: List(u32) = .empty;
        var v = start;
        while (true) {
            try path.append(a, v);
            const next = following[v];
            if (next == none) break;
            following[v] = none;
            if (next == start) break;
            v = next;
        }
        paths[count] = path.items;
        closed[count] = round;
        count += 1;
    };
    if (count != 2) return w.fail("hacen falta dos bordes, uno frente a otro");
    if (closed[0] != closed[1]) return w.fail("un borde está cerrado y el otro no");
    const ring = closed[0];
    const one = paths[0];
    const two = paths[1];
    // El segundo se recorre al revés: los dos miran hacia el mismo lado de la tira.
    std.mem.reverse(u32, two);
    if (ring) {
        // El giro que deja más cortas las aristas que los unen. Con cada punto en su sitio a
        // lo largo del borde, aunque no haya tantos en uno como en otro.
        const center = struct {
            fn of(s: View, path: []const u32) V {
                var sum = m.zero;
                for (path) |v| sum += s.at(v);
                return sum * splat(1.0 / @as(f32, @floatFromInt(path.len)));
            }
        }.of;
        const shift = center(old, two) - center(old, one);
        var best: usize = 0;
        var least = std.math.inf(f32);
        const step = @max(one.len / 256, 1);
        for (0..two.len) |turn| {
            var sum: f32 = 0;
            var i: usize = 0;
            while (i < one.len and sum < least) : (i += step) {
                const away = old.at(two[(i * two.len / one.len + turn) % two.len]) - shift - old.at(one[i]);
                sum += dot(away, away);
            }
            if (sum < least) {
                least = sum;
                best = turn;
            }
        }
        std.mem.rotate(u32, two, best);
    }
    const n = if (ring) one.len else one.len - 1;
    const k = if (ring) two.len else two.len - 1;
    var new = try copied(w, old, 0, n + k, (n + k) * 4);
    var i: usize = 0;
    var j: usize = 0;
    while (i < n or j < k) {
        const p = one[i % one.len];
        const q = two[j % two.len];
        // Se avanza por el que va más atrás; si van a la par, por los dos.
        const x = (i + 1) * k;
        const y = (j + 1) * n;
        const near = @min(n, k);
        if (i < n and j < k and (if (x > y) x - y else y - x) < near) {
            i += 1;
            j += 1;
            try new.push(&.{ p, one[i % one.len], two[j % two.len], q });
        } else if (j == k or (i < n and x < y)) {
            i += 1;
            try new.push(&.{ p, one[i % one.len], q });
        } else {
            j += 1;
            try new.push(&.{ p, two[j % two.len], q });
        }
    }
    first.* = @intCast(old.ends.len);
    const done = try carry(w, old, &new, .{ .count = old.ends.len });
    if (chosen.len == 0) return done;
    // Los puntos de dentro de las caras que se han quitado ya no hacen falta.
    _ = try new.compact();
    var tidy = new.view();
    tidy.uvs = done.uvs;
    return tidy;
}

/// Sin unas caras, y con todos los puntos en su sitio.
fn withoutFaces(w: *Work, old: View, list: []const u32) Error!View {
    const gone = try flags(w.a, old.ends.len);
    for (list) |f| gone[f] = true;
    var new = try Build.init(w.a, 0, old.ends.len, old.corners.len);
    var uvs: List(Uv) = .empty;
    for (gone, 0..) |skip, f| {
        if (skip) continue;
        try new.push(old.face(f));
        if (old.uvs.len > 0) try uvs.appendSlice(w.a, old.uv(f));
    }
    return .{ .positions = old.positions, .corners = new.corners.items, .ends = new.ends.items, .uvs = uvs.items };
}

// ------------------------------------------------------------------ primitivas

/// `kind` debe coincidir con el orden de `src/geometry.rs`.
fn primitive(w: *Work, kind: u32, x: f32, y: f32, major: u32, minor: u32) Error!View {
    // Más divisiones no caben en índices de 32 bits.
    if (@as(u64, @max(major, 3)) * @max(minor, 3) > none / 8) return w.fail("la malla es demasiado grande");
    const h = x * 0.5;
    var b: Build = .{ .a = w.a };
    switch (kind) {
        // Cubo centrado en el origen, con caras orientadas hacia fuera.
        0 => {
            for (0..8) |i| {
                _ = try b.add(.{ if (i & 1 != 0) h else -h, if (i & 2 != 0) h else -h, if (i & 4 != 0) h else -h });
            }
            const faces = [6][4]u32{
                .{ 4, 5, 7, 6 }, .{ 1, 0, 2, 3 }, .{ 5, 1, 3, 7 }, .{ 0, 4, 6, 2 }, .{ 6, 7, 3, 2 }, .{ 0, 1, 5, 4 },
            };
            for (faces) |f| try b.push(&f);
        },
        // Cuadrado horizontal que mira hacia arriba.
        1 => {
            for ([4][2]f32{ .{ -h, -h }, .{ -h, h }, .{ h, h }, .{ h, -h } }) |p| _ = try b.add(.{ p[0], 0, p[1] });
            try b.push(&.{ 0, 1, 2, 3 });
        },
        // Toro alrededor del eje Y, de radios `x` e `y`.
        2 => {
            const n = @max(major, 3);
            const k = @max(minor, 3);
            const count = @as(usize, n) * k;
            b = try Build.init(w.a, count, count, count * 4);
            // Radio y altura de cada punto del tubo.
            const ring = try w.a.alloc([2]f32, k);
            for (ring, 0..) |*p, j| p.* = .{ x + y * @cos(part(j, k) * tau), y * @sin(part(j, k) * tau) };
            for (0..n) |i_| {
                const i: u32 = @intCast(i_);
                const s = @sin(part(i, n) * tau);
                const c = @cos(part(i, n) * tau);
                for (ring, 0..) |p, j_| {
                    const j: u32 = @intCast(j_);
                    _ = try b.add(.{ p[0] * c, p[1], p[0] * s });
                    const next = (i + 1) % n * k;
                    const up = (j + 1) % k;
                    try b.push(&.{ i * k + j, i * k + up, next + up, next + j });
                }
            }
        },
        // Esfera de paralelos y meridianos.
        3 => {
            const rings = @max(minor, 2);
            const profile = try w.a.alloc([2]f32, rings - 1);
            for (profile, 1..) |*p, i| {
                const angle = part(i, rings) * tau * 0.5;
                p.* = .{ x * @sin(angle), x * @cos(angle) };
            }
            try revolve(&b, x, profile, -x, major);
        },
        // Cilindro y cono de radio `x` y altura `y`.
        4 => try revolve(&b, null, &.{ .{ x, y * 0.5 }, .{ x, -y * 0.5 } }, null, major),
        5 => try revolve(&b, y * 0.5, &.{.{ x, -y * 0.5 }}, null, major),
        // Cápsula: un cilindro de radio `x` y altura total `y`, acabado en medias esferas.
        6 => {
            const rings = @max(minor, 2);
            const straight = @max(y * 0.5 - x, 0);
            const profile = try w.a.alloc([2]f32, rings * 2);
            for (0..rings) |i| {
                const angle = part(i + 1, rings) * tau * 0.25;
                profile[i] = .{ x * @sin(angle), straight + x * @cos(angle) };
                profile[rings * 2 - 1 - i] = .{ profile[i][0], -profile[i][1] };
            }
            try revolve(&b, straight + x, profile, -straight - x, major);
        },
        // Tubo hueco de radio `x` y altura `y`, con la pared de un cuarto del radio.
        7 => {
            const n = @max(major, 3);
            const inner = x * 0.75;
            for ([4][2]f32{ .{ inner, y * 0.5 }, .{ x, y * 0.5 }, .{ x, -y * 0.5 }, .{ inner, -y * 0.5 } }) |ring| for (0..n) |j| {
                const angle = part(j, n) * tau;
                _ = try b.add(.{ ring[0] * @sin(angle), ring[1], ring[0] * @cos(angle) });
            };
            for (0..4) |i| for (0..n) |j_| {
                const j: u32 = @intCast(j_);
                const from: u32 = @intCast(i * n);
                const to: u32 = @intCast((i + 1) % 4 * n);
                const next = (j + 1) % n;
                try b.push(&.{ from + j, to + j, to + next, from + next });
            };
        },
        // Muelle de radio `x` y altura `y`: `major` vueltas de alambre.
        8 => {
            const turns: f32 = @floatFromInt(std.math.clamp(major, 1, 100));
            const wire = @min(x * 0.16, y / (turns + 1) * 0.42);
            const along = @as(u32, @intFromFloat(turns)) * 32;
            const around: u32 = 12;
            const rise = (y - 2 * wire) / (tau * turns);
            for (0..along + 1) |i| {
                const angle = part(i, along) * tau * turns;
                const out = V{ @cos(angle), 0, @sin(angle) };
                const on = out * splat(x - wire) + V{ 0, rise * angle - y * 0.5 + wire, 0 };
                const way = normalize(V{ -@sin(angle) * (x - wire), rise, @cos(angle) * (x - wire) });
                const up = cross(way, out);
                for (0..around) |j| {
                    const turn = part(j, around) * tau;
                    _ = try b.add(on + (out * splat(@cos(turn)) + up * splat(@sin(turn))) * splat(wire));
                }
            }
            for (0..along) |i_| for (0..around) |j_| {
                const i: u32 = @intCast(i_ * around);
                const j: u32 = @intCast(j_);
                const next = (j + 1) % around;
                try b.push(&.{ i + j, i + next, i + around + next, i + around + j });
            };
            for (0..around) |j| try b.corners.append(b.a, @intCast(around - 1 - j));
            try b.close();
            for (0..around) |j| try b.corners.append(b.a, along * around + @as(u32, @intCast(j)));
            try b.close();
        },
        // Engranaje de radio `x` y grosor `y`, con `major` dientes y un agujero en medio.
        9 => {
            const teeth = std.math.clamp(major, 3, 1000);
            const n = teeth * 4;
            // Por diente: el hueco, la subida, la punta y la bajada.
            const root = x * (1 - @min(5.0 / @as(f32, @floatFromInt(teeth)), 0.35) * 0.55);
            for ([2]f32{ y * 0.5, -y * 0.5 }) |level| {
                for (0..n) |j| {
                    const shift = ([4]f32{ 0, 0.38, 0.5, 0.88 })[j % 4] + @as(f32, @floatFromInt(j / 4));
                    const angle = shift / @as(f32, @floatFromInt(teeth)) * tau;
                    const radius = if (j % 4 == 2 or j % 4 == 3) x else root;
                    _ = try b.add(.{ radius * @sin(angle), level, radius * @cos(angle) });
                }
                for (0..n) |j| {
                    const own = b.at(@intCast(b.positions.items.len - n));
                    const size = x * 0.3 / @max(@sqrt(own[0] * own[0] + own[2] * own[2]), 1e-20);
                    _ = j;
                    _ = try b.add(.{ own[0] * size, level, own[2] * size });
                }
            }
            for (0..n) |j_| {
                const j: u32 = @intCast(j_);
                const next = (j + 1) % n;
                const low = n * 2;
                try b.push(&.{ j, low + j, low + next, next });
                try b.push(&.{ n + j, n + next, low + n + next, low + n + j });
                try b.push(&.{ j, next, n + next, n + j });
                try b.push(&.{ low + j, low + n + j, low + n + next, low + next });
            }
        },
        // Escalera de `major` peldaños dentro de un cubo de lado `x`, que sube hacia el fondo.
        10 => {
            const n = std.math.clamp(major, 1, 1000);
            for ([2]f32{ h, -h }) |side| {
                _ = try b.add(.{ side, -h, h });
                for (0..n) |i| {
                    const up = part(i + 1, n) * x - h;
                    _ = try b.add(.{ side, up, h - part(i, n) * x });
                    _ = try b.add(.{ side, up, h - part(i + 1, n) * x });
                }
                _ = try b.add(.{ side, -h, -h });
            }
            const count = n * 2 + 2;
            for (0..count) |i_| {
                const i: u32 = @intCast(i_);
                const next = (i + 1) % count;
                try b.push(&.{ i, next, count + next, count + i });
            }
            for (0..count) |i| try b.corners.append(b.a, @intCast(count - 1 - i));
            try b.close();
            for (0..count) |i| try b.corners.append(b.a, @intCast(count + i));
            try b.close();
        },
        // Terreno de lado `x` y hasta unos `y` de alto, con `major` divisiones.
        11 => {
            const n = std.math.clamp(major, 2, 2000);
            b = try Build.init(w.a, (n + 1) * (n + 1), n * n, n * n * 4);
            for (0..n + 1) |k| for (0..n + 1) |i| {
                const u = part(i, n);
                const v = part(k, n);
                // Ocho capas de ruido a la vez, cada una la mitad de alta y el doble de fina.
                const Eight = @Vector(8, f32);
                const wide = Eight{ 3, 6, 12, 24, 48, 96, 192, 384 };
                const tall = @as(Eight, @splat(1.5)) / wide;
                const height = @reduce(.Add, tall * shape.noise(.{
                    @as(Eight, @splat(u)) * wide + @as(Eight, @splat(7.3)),
                    Eight{ 0.3, 5.4, 10.5, 15.6, 20.7, 25.8, 30.9, 36.1 },
                    @as(Eight, @splat(v)) * wide + @as(Eight, @splat(2.9)),
                }));
                // Baja hacia los lados, para que acabe como una isla.
                const edge = @min(@min(u, 1 - u), @min(v, 1 - v)) * 4;
                const fall = @min(edge, 1);
                _ = try b.add(.{ u * x - h, @max(height * 0.5 + 0.5, 0) * y * fall * fall * (3 - 2 * fall), v * x - h });
            };
            for (0..n) |k_| for (0..n) |i_| {
                const at: u32 = @intCast(k_ * (n + 1) + i_);
                try b.push(&.{ at, at + n + 1, at + n + 2, at + 1 });
            };
        },
        else => return w.fail("forma desconocida"),
    }
    return b.view();
}

/// Gira alrededor de Y un perfil (radio, altura) que va de arriba abajo. Cada
/// extremo termina en un vértice a la altura indicada o en una tapa plana.
fn revolve(b: *Build, top: ?f32, rings: []const [2]f32, bottom: ?f32, segments: u32) Error!void {
    const n = @max(segments, 3);
    for (rings) |ring| for (0..n) |j| {
        const angle = part(j, n) * tau;
        _ = try b.add(.{ ring[0] * @sin(angle), ring[1], ring[0] * @cos(angle) });
    };
    const last: u32 = @intCast((rings.len - 1) * n);
    if (top) |y| {
        const pole = try b.add(.{ 0, y, 0 });
        for (0..n) |j_| {
            const j: u32 = @intCast(j_);
            try b.push(&.{ pole, j, (j + 1) % n });
        }
    } else {
        for (0..n) |j| try b.corners.append(b.a, @intCast(j));
        try b.close();
    }
    for (1..rings.len) |i| for (0..n) |j_| {
        const j: u32 = @intCast(j_);
        const low: u32 = @intCast(i * n);
        const next = (j + 1) % n;
        try b.push(&.{ low - n + j, low + j, low + next, low - n + next });
    };
    if (bottom) |y| {
        const pole = try b.add(.{ 0, y, 0 });
        for (0..n) |j_| {
            const j: u32 = @intCast(j_);
            try b.push(&.{ pole, last + (j + 1) % n, last + j });
        }
    } else {
        for (0..n) |j| try b.corners.append(b.a, @intCast(last + n - 1 - j));
        try b.close();
    }
}
