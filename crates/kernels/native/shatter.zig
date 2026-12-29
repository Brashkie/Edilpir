//! Las piezas en que se rompe un objeto: cada una es lo que queda más cerca de su semilla
//! que de las demás, o un ladrillo. Aquí se hacen las celdas, que son convexas; cortar el
//! objeto con ellas es cosa de `solid.zig`.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const List = std.ArrayListUnmanaged;
const must = memory.must;

pub const Kind = enum(u32) {
    /// Trozos parecidos.
    chunks,
    /// Pequeños alrededor de un golpe y grandes lejos.
    hit,
    /// Alargados en vertical.
    splinters,
    bricks,
};

/// Debe coincidir con `Breaking` en `src/shatter.rs`.
pub const Breaking = extern struct {
    kind: Kind = .chunks,
    count: u32 = 30,
    seed: u32 = 0,
    /// Lo que se separan, en partes de lo que mide el objeto.
    gap: f32 = 0.0005,
    /// Dónde se golpea.
    from: P = .{ 0, 0, 0 },
};

/// Celdas, seguidas: las caras de cada una, y dónde acaba cada cosa.
const Cells = extern struct {
    positions: [*]const P = undefined,
    position_count: usize = 0,
    corners: [*]const u32 = undefined,
    corner_count: usize = 0,
    ends: [*]const u32 = undefined,
    end_count: usize = 0,
    /// Por celda: puntos, esquinas y caras hasta su final. Las esquinas cuentan desde el
    /// primer punto de su celda, y las caras, desde su primera esquina.
    cells: [*]const [3]u32 = undefined,
    cell_count: usize = 0,
};

pub const most = 500;

/// Poliedro convexo que se va recortando.
const Convex = struct {
    a: Allocator,
    points: List(V) = .empty,
    corners: List(u32) = .empty,
    ends: List(u32) = .empty,

    fn box(a: Allocator, low: V, high: V) Convex {
        var c: Convex = .{ .a = a };
        for (0..8) |i| must(c.points.append(a, .{
            if (i & 1 == 0) low[0] else high[0],
            if (i & 2 == 0) low[1] else high[1],
            if (i & 4 == 0) low[2] else high[2],
        }));
        for ([6][4]u32{ .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 } }) |face| {
            must(c.corners.appendSlice(a, &face));
            must(c.ends.append(a, @intCast(c.corners.items.len)));
        }
        return c;
    }

    /// Quita lo que está al otro lado del plano `dot(n, p) = at`. Los cortes se deciden por
    /// vértices, así que sigue cerrado aunque el plano pase por uno.
    fn clip(c: *Convex, n: V, at: f32) void {
        const a = c.a;
        const old = c.points.items;
        const sides = must(a.alloc(f32, old.len));
        var out: usize = 0;
        for (old, sides) |p, *s| {
            s.* = dot(n, p) - at;
            out += @intFromBool(s.* > 0);
        }
        if (out == 0) return;
        var new: Convex = .{ .a = a };
        if (out == old.len) {
            c.* = new;
            return;
        }
        const none = std.math.maxInt(u32);
        const moved = must(a.alloc(u32, old.len));
        for (old, sides, moved) |p, s, *to| {
            to.* = if (s > 0) none else @intCast(new.points.items.len);
            if (s <= 0) must(new.points.append(a, p));
        }
        var cuts: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
        // Los lados de la tapa: de dónde a dónde.
        var rim: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty;
        var first: usize = 0;
        for (c.ends.items) |end| {
            const face = c.corners.items[first..end];
            first = end;
            const from = new.corners.items.len;
            var leave: u32 = none;
            var enter: u32 = none;
            for (face, 0..) |v, i| {
                const w = face[(i + 1) % face.len];
                if (moved[v] != none) must(new.corners.append(a, moved[v]));
                if ((moved[v] == none) == (moved[w] == none)) continue;
                const key = [2]u32{ @min(v, w), @max(v, w) };
                const known = must(cuts.getOrPut(a, key));
                if (!known.found_existing) {
                    const x = sides[key[0]];
                    const y = sides[key[1]];
                    const t = x / (x - y);
                    known.value_ptr.* = @intCast(new.points.items.len);
                    must(new.points.append(a, old[key[0]] + (old[key[1]] - old[key[0]]) * splat(t)));
                }
                if (moved[v] != none) leave = known.value_ptr.* else enter = known.value_ptr.*;
                must(new.corners.append(a, known.value_ptr.*));
            }
            if (new.corners.items.len == from) continue;
            must(new.ends.append(a, @intCast(new.corners.items.len)));
            if (leave != none) must(rim.put(a, enter, leave));
        }
        if (rim.count() >= 3) {
            var at_: u32 = rim.keys()[0];
            for (0..rim.count()) |_| {
                must(new.corners.append(a, at_));
                at_ = rim.get(at_) orelse break;
            }
            must(new.ends.append(a, @intCast(new.corners.items.len)));
        }
        c.* = new;
    }
};

/// Si un punto está dentro de una malla cerrada: cuántas veces la cruza una recta.
fn inside(positions: []const P, triangles: []const [3]u32, p: V) bool {
    var odd = false;
    for (triangles) |t| {
        const x = @as(V, positions[t[0]]) - p;
        const y = @as(V, positions[t[1]]) - p;
        const z = @as(V, positions[t[2]]) - p;
        // Los tres lados, vistos desde arriba.
        const u = x[0] * y[2] - x[2] * y[0];
        const v = y[0] * z[2] - y[2] * z[0];
        const w = z[0] * x[2] - z[2] * x[0];
        if ((u > 0) != (v > 0) or (v > 0) != (w > 0)) continue;
        const whole = u + v + w;
        if (whole == 0) continue;
        const height = (x[1] * v + y[1] * w + z[1] * u) / whole;
        if (height > 0) odd = !odd;
    }
    return odd;
}

const Search = struct { positions: []const P, triangles: []const [3]u32, points: []const V, hits: []bool };

fn build(a: Allocator, positions: []const P, triangles: []const [3]u32, how: Breaking, out: *Cells) void {
    var low = splat(std.math.inf(f32));
    var high = -low;
    for (positions) |p| {
        low = @min(low, @as(V, p));
        high = @max(high, @as(V, p));
    }
    const size = high - low;
    const long = @reduce(.Max, size);
    if (!(long > 0) or !m.finite(low) or !m.finite(high)) return;
    const count: usize = std.math.clamp(how.count, 2, most);
    const gap = long * std.math.clamp(how.gap, 0, 0.1);
    // Un poco más que el objeto, para que ninguna cara coincida con las suyas.
    const spare = splat(long * 0.013);
    var random = std.Random.DefaultPrng.init(how.seed);
    const r = random.random();
    var cells: List(Convex) = .empty;
    if (how.kind == .bricks) {
        // Hiladas de ladrillos el doble de largos que altos, a matajuntas.
        const wide: usize = if (size[0] >= size[2]) 0 else 2;
        const deep = 2 - wide;
        const area = @max(size[wide] * size[1], 1e-12);
        var brick = @max(@sqrt(area / tof(count) * 0.5), long * 0.004);
        var rows: usize = 1;
        var columns: usize = 1;
        var layers: usize = 1;
        while (true) : (brick *= 1.05) {
            rows = @intFromFloat(@max(@round(size[1] / brick), 1));
            columns = @intFromFloat(@max(@round(size[wide] / (brick * 2)), 1));
            layers = @intFromFloat(@max(@round(size[deep] / (brick * 2)), 1));
            // En las hiladas pares hay uno más.
            if (rows * layers * columns + rows / 2 * layers <= @max(count, 3) or rows * columns * layers == 1) break;
        }
        const step = V{ size[wide] / tof(columns), size[1] / tof(rows), size[deep] / tof(layers) };
        for (0..layers) |k| for (0..rows) |j| for (0..columns + j % 2) |i| {
            if (cells.items.len >= most * 2) break;
            const shift: f32 = if (j % 2 == 1) 0.5 else 0;
            const x0 = @max(tof(i) - shift, 0);
            const x1 = @min(tof(i) - shift + 1, tof(columns));
            var lo = low;
            var hi = low;
            lo[wide] += x0 * step[0];
            hi[wide] += x1 * step[0];
            lo[1] += tof(j) * step[1];
            hi[1] += tof(j + 1) * step[1];
            lo[deep] += tof(k) * step[2];
            hi[deep] += tof(k + 1) * step[2];
            // Los de los bordes sobresalen; los demás dejan sitio.
            inline for (0..3) |c| {
                lo[c] += if (lo[c] <= low[c] + size[c] * 1e-4) -spare[c] else gap * 0.5;
                hi[c] -= if (hi[c] >= high[c] - size[c] * 1e-4) -spare[c] else gap * 0.5;
            }
            must(cells.append(a, .box(a, lo, hi)));
        };
        return write(a, cells.items, splat(1), out);
    }
    // Las astillas se hacen iguales y se estiran.
    const thin: V = if (how.kind == .splinters) .{ 1, 0.22, 1 } else splat(1);
    const target = @min(@max(@as(V, how.from), low), high);
    var seeds: List(V) = .empty;
    // Dentro del objeto: fuera no harían ninguna pieza.
    const tries = must(a.alloc(V, count * 2));
    const hits = must(a.alloc(bool, tries.len));
    for (0..12) |turn| {
        if (seeds.items.len >= count) break;
        for (tries, 0..) |*p, i| {
            const at = V{ r.float(f32), r.float(f32), r.float(f32) };
            p.* = low + size * at;
            // Una de cada cinco, en cualquier parte.
            if (how.kind == .hit and i % 5 != 0) {
                const way = V{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
                const far = std.math.pow(f32, r.float(f32), 1.6) * 0.45 * long;
                p.* = target + m.normalize(way) * splat(far);
            }
        }
        const search: Search = .{ .positions = positions, .triangles = triangles, .points = tries, .hits = hits };
        tasks.split(tasks.Pool.shared(), tries.len, 4, search, struct {
            fn part(s: Search, _: usize, from: usize, to: usize) void {
                for (s.points[from..to], s.hits[from..to]) |p, *hit| hit.* = inside(s.positions, s.triangles, p);
            }
        }.part);
        for (tries, hits) |p, hit| {
            // En una malla abierta no hay dentro: al final vale cualquiera.
            if (!hit and turn < 8 or seeds.items.len >= count) continue;
            must(seeds.append(a, p * thin));
        }
    }
    const Near = struct { away: f32, index: u32 };
    const near = must(a.alloc(Near, seeds.items.len));
    for (seeds.items, 0..) |own, k| {
        for (near, seeds.items, 0..) |*n, other, i| {
            const d = other - own;
            n.* = .{ .away = dot(d, d), .index = @intCast(i) };
        }
        std.mem.sort(Near, near, {}, struct {
            fn less(_: void, x: Near, y: Near) bool {
                return x.away < y.away or (x.away == y.away and x.index < y.index);
            }
        }.less);
        var cell = Convex.box(a, (low - spare) * thin, (high + spare) * thin);
        for (near) |n| {
            if (n.index == k or n.away == 0) continue;
            // Las que están más lejos que el doble de lo que llega ya no la tocan.
            var reach: f32 = 0;
            for (cell.points.items) |p| reach = @max(reach, dot(p - own, p - own));
            if (n.away > 4 * reach) break;
            const way = (seeds.items[n.index] - own) / splat(@sqrt(n.away));
            cell.clip(way, dot(way, (seeds.items[n.index] + own) * splat(0.5)) - gap * 0.5);
        }
        if (cell.ends.items.len >= 4) must(cells.append(a, cell));
    }
    write(a, cells.items, splat(1) / thin, out);
}

fn tof(n: usize) f32 {
    return @floatFromInt(n);
}

fn write(a: Allocator, cells: []const Convex, stretch: V, out: *Cells) void {
    var points: List(P) = .empty;
    var corners: List(u32) = .empty;
    var ends: List(u32) = .empty;
    var all: List([3]u32) = .empty;
    for (cells) |c| {
        for (c.points.items) |p| must(points.append(a, p * stretch));
        must(corners.appendSlice(a, c.corners.items));
        must(ends.appendSlice(a, c.ends.items));
        must(all.append(a, .{ @intCast(points.items.len), @intCast(corners.items.len), @intCast(ends.items.len) }));
    }
    out.* = .{
        .positions = points.items.ptr,
        .position_count = points.items.len,
        .corners = corners.items.ptr,
        .corner_count = corners.items.len,
        .ends = ends.items.ptr,
        .end_count = ends.items.len,
        .cells = all.items.ptr,
        .cell_count = all.items.len,
    };
}

/// Lo que devuelve hay que soltarlo con `edilpir_shatter_close`.
export fn edilpir_shatter_open(positions: [*]const P, count: usize, triangles: [*]const [3]u32, triangle_count: usize, how: *const Breaking, out: *Cells) *Arena {
    const arena = memory.create(Arena);
    arena.* = .init(memory.a);
    out.* = .{};
    build(arena.allocator(), positions[0..count], triangles[0..triangle_count], how.*, out);
    return arena;
}

export fn edilpir_shatter_close(arena: *Arena) void {
    arena.deinit();
    memory.a.destroy(arena);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Volumen con signo, y si cada lado tiene su contrario.
fn measure(positions: []const P, corners: []const u32, ends: []const u32) !f64 {
    var sides: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    defer sides.deinit(testing.allocator);
    var volume: f64 = 0;
    var first: usize = 0;
    for (ends) |end| {
        const face = corners[first..end];
        first = end;
        try testing.expect(face.len >= 3);
        for (face, 0..) |v, i| {
            const known = try sides.getOrPut(testing.allocator, .{ v, face[(i + 1) % face.len] });
            try testing.expect(!known.found_existing);
            if (i >= 2) volume += dot(positions[face[0]], cross(positions[face[i - 1]], positions[v])) / 6.0;
        }
    }
    var each = sides.keyIterator();
    while (each.next()) |side| try testing.expect(sides.contains(.{ side[1], side[0] }));
    return volume;
}

test "las celdas están cerradas, miran hacia fuera y llenan la caja" {
    var c = Convex.box(testing.allocator, .{ -1, -0.5, -2 }, .{ 1, 0.5, 2 });
    defer {
        c.points.deinit(testing.allocator);
        c.corners.deinit(testing.allocator);
        c.ends.deinit(testing.allocator);
    }
    var cube: [8]P = undefined;
    for (&cube, c.points.items) |*p, q| p.* = q;
    var triangles: [12][3]u32 = undefined;
    for (0..6) |f| {
        const q = c.corners.items[f * 4 ..][0..4];
        triangles[2 * f] = .{ q[0], q[1], q[2] };
        triangles[2 * f + 1] = .{ q[0], q[2], q[3] };
    }
    try testing.expect(inside(&cube, &triangles, .{ 0.9, 0.4, -1.9 }) and !inside(&cube, &triangles, .{ 1.1, 0, 0 }));
    for ([_]Kind{ .chunks, .hit, .splinters, .bricks }) |kind| for ([_]u32{ 2, 25, 300 }) |count| {
        var out: Cells = undefined;
        const how: Breaking = .{ .kind = kind, .count = count, .seed = count, .gap = 0, .from = .{ 1, 0, 0 } };
        const arena = edilpir_shatter_open(&cube, 8, &triangles, 12, &how, &out);
        defer edilpir_shatter_close(arena);
        try testing.expect(out.cell_count >= count / 2 and out.cell_count <= count * 2);
        var whole: f64 = 0;
        var last = [3]u32{ 0, 0, 0 };
        for (out.cells[0..out.cell_count]) |cell| {
            const own = try measure(out.positions[last[0]..cell[0]], out.corners[last[1]..cell[1]], out.ends[last[2]..cell[2]]);
            try testing.expect(own > 0);
            whole += own;
            last = cell;
        }
        const s = 2 * 4 * 0.013;
        try testing.expectApproxEqRel((2.0 + s) * (1.0 + s) * (4.0 + s), whole, 1e-3);
    };
}
