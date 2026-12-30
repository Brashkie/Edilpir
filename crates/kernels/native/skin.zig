//! La piel de un líquido: una malla cerrada alrededor de sus gotas.
//!
//! En cada nudo de una reja se mide lo lejos que está el sitio medio de las gotas cercanas,
//! y la piel pasa por donde eso vale lo que mide una gota. Solo hay reja donde hay líquido:
//! una salpicadura lejana no cuesta más que las demás.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const V = m.V;
const P = m.P;
const dot = m.dot;
const splat = m.splat;
const Allocator = std.mem.Allocator;

/// Nudos en el lado de un bloque.
const side = 8;
const nodes = side * side * side;
/// Con el borde de los siguientes, para mirar celdas enteras.
const wide = side + 1;
/// Bloques en la tabla como mucho. Si no caben, la reja se hace más gruesa.
const table_limit = 1 << 22;
/// Bloques a lo largo de un eje: con más, los decimales no llegan.
const widest = 1 << 16;
const no_key = std.math.maxInt(u64);
const none = std.math.maxInt(u32);

/// Lo que mide una celda, hasta dónde cuenta una gota y a cuánto queda la piel, en gotas.
const cell_size = 0.6;
const reach = 2.0;
const radius = 0.72;

const Block = struct {
    at: [3]u32,
    /// Lo que se han apartado de la piel los nudos propios: negativo dentro.
    away: [nodes]f32 = undefined,
    /// Cuántas gotas pesan en cada nudo.
    weight: [nodes]f32 = undefined,
    /// Número del primer punto, y el de cada celda respecto a él.
    first: u32 = 0,
    count: u32 = 0,
    slots: [nodes]u16 = undefined,
    points: [nodes]P = undefined,
    faces: u32 = 0,
    face_count: u32 = 0,
};
const no_slot = std.math.maxInt(u16);

const Skin = struct {
    arena: std.heap.ArenaAllocator,
    drops: []const P,
    size: f32,
    cell: f32 = 0,
    low: V = m.zero,
    dims: [3]u32 = undefined,
    table: []u32 = &.{},
    /// Con gotas muy desperdigadas la tabla solo guarda los bloques que se usan, y aquí
    /// está cuál es cada uno. Vacío si están todos.
    keys: []u64 = &.{},
    blocks: []Block = &.{},
    /// Gotas de cada bloque, seguidas.
    starts: []u32 = &.{},
    list: []u32 = &.{},
    points: []P = &.{},
    triangles: [][3]u32 = &.{},

    fn make(s: *Skin, pool: ?*tasks.Pool) Allocator.Error!void {
        const a = s.arena.allocator();
        if (s.drops.len == 0) return;
        var low = splat(std.math.inf(f32));
        var high = -low;
        for (s.drops) |p| {
            low = @min(low, @as(V, p));
            high = @max(high, @as(V, p));
        }
        s.cell = s.size * cell_size;
        const margin = splat(s.size * (reach + 0.1));
        while (true) : (s.cell *= 1.3) {
            // Pegada a una reja fija, para que la piel no tiemble al moverse el conjunto.
            const block = splat(s.cell * side);
            s.low = @floor((low - margin) / block) * block;
            for (&s.dims, @as(P, @floor((high + margin - s.low) / block))) |*n, x| n.* = @intFromFloat(@min(x + 1, 1e9));
            if (@reduce(.Max, @as(@Vector(3, u32), s.dims)) <= widest) break;
        }
        const all = @as(u64, s.dims[0]) * s.dims[1] * s.dims[2];
        if (all <= table_limit) {
            s.table = try a.alloc(u32, all);
        } else {
            // Una gota toca ocho bloques como mucho; el doble de sitio, para encontrarlos pronto.
            s.table = try a.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, @max(64, s.drops.len * 16)));
            s.keys = try a.alloc(u64, s.table.len);
            @memset(s.keys, no_key);
        }
        @memset(s.table, 0);
        var total: usize = 0;
        for (s.drops) |p| {
            var it = s.around(p);
            while (it.next()) |key| {
                const i = s.slotOf(key);
                if (s.keys.len > 0) s.keys[i] = key;
                s.table[i] += 1;
                total += 1;
            }
        }
        var used: usize = 0;
        for (s.table) |n| used += @intFromBool(n > 0);
        s.blocks = try a.alloc(Block, used);
        s.starts = try a.alloc(u32, used + 1);
        s.list = try a.alloc(u32, total);
        var b: u32 = 0;
        var sum: u32 = 0;
        for (s.table, 0..) |*n, k| {
            if (n.* == 0) {
                n.* = none;
                continue;
            }
            const i = if (s.keys.len > 0) s.keys[k] else k;
            const x: u32 = @intCast(i % s.dims[0]);
            const y: u32 = @intCast(i / s.dims[0] % s.dims[1]);
            const z: u32 = @intCast(i / s.dims[0] / s.dims[1]);
            s.blocks[b].at = .{ x, y, z };
            s.starts[b] = sum;
            sum += n.*;
            n.* = b;
            b += 1;
        }
        s.starts[used] = sum;
        const ends = try a.dupe(u32, s.starts[0..used]);
        for (s.drops, 0..) |p, k| {
            var it = s.around(p);
            while (it.next()) |key| {
                const own = s.table[s.slotOf(key)];
                s.list[ends[own]] = @intCast(k);
                ends[own] += 1;
            }
        }

        tasks.split(pool, used, 4, s, measure);
        tasks.split(pool, used, 8, s, place);
        var points: u32 = 0;
        for (s.blocks) |*o| {
            o.first = points;
            points += o.count;
        }
        s.points = try a.alloc(P, points);
        tasks.split(pool, used, 8, s, count);
        var faces: u32 = 0;
        for (s.blocks) |*o| {
            o.faces = faces;
            faces += o.face_count;
        }
        s.triangles = try a.alloc([3]u32, faces);
        tasks.split(pool, used, 8, s, join);
        try s.relax(a);
        tasks.split(pool, used, 8, s, round);
    }

    /// El sitio de un bloque en la tabla, o donde le tocaría.
    fn slotOf(s: *const Skin, key: u64) usize {
        if (s.keys.len == 0) return key;
        const mask = s.keys.len - 1;
        var i: usize = (key *% 0x9E37_79B9_7F4A_7C15) >> 32 & mask;
        while (s.keys[i] != key and s.keys[i] != no_key) i = (i + 1) & mask;
        return i;
    }

    /// Los bloques a los que llega una gota.
    const Around = struct {
        from: [3]u32,
        to: [3]u32,
        at: [3]u32,
        dims: [3]u32,
        done: bool = false,

        fn next(o: *Around) ?u64 {
            if (o.done) return null;
            const i = @as(u64, o.at[0]) + @as(u64, o.dims[0]) * (@as(u64, o.at[1]) + @as(u64, o.dims[1]) * o.at[2]);
            for (0..3) |k| {
                o.at[k] += 1;
                if (o.at[k] <= o.to[k]) break;
                o.at[k] = o.from[k];
            } else o.done = true;
            return i;
        }
    };

    fn around(s: *const Skin, p: P) Around {
        const block = splat(s.cell * side);
        const r = splat(s.size * reach);
        const from: @Vector(3, u32) = @intFromFloat(@max((@as(V, p) - r - s.low) / block, splat(0)));
        const to: @Vector(3, u32) = @intFromFloat(@max((@as(V, p) + r - s.low) / block, splat(0)));
        const last = @as(@Vector(3, u32), s.dims) - @as(@Vector(3, u32), @splat(1));
        const start: [3]u32 = @min(from, last);
        return .{ .from = start, .at = start, .to = @min(to, last), .dims = s.dims };
    }

    fn corner(s: *const Skin, b: *const Block) V {
        return s.low + @as(V, @floatFromInt(@as(@Vector(3, u32), b.at))) * splat(s.cell * side);
    }

    fn measure(s: *Skin, _: usize, from: usize, to: usize) void {
        const r = s.size * reach;
        const shrink = 1 / (r * r);
        for (from..to) |i| {
            const b = &s.blocks[i];
            const low = s.corner(b);
            var sums: [nodes]@Vector(4, f32) = @splat(@splat(0));
            for (s.list[s.starts[i]..s.starts[i + 1]]) |k| {
                const p = @as(V, s.drops[k]) - low;
                var first: [3]usize = undefined;
                var end: [3]usize = undefined;
                for (&first, &end, @as(P, p)) |*f, *e, x| {
                    f.* = @intFromFloat(std.math.clamp(@ceil((x - r) / s.cell), 0, side));
                    e.* = @intFromFloat(std.math.clamp(@floor((x + r) / s.cell) + 1, 0, side));
                }
                const own: @Vector(4, f32) = .{ p[0], p[1], p[2], 1 };
                var z = first[2];
                while (z < end[2]) : (z += 1) {
                    const dz = @as(f32, @floatFromInt(z)) * s.cell - p[2];
                    var y = first[1];
                    while (y < end[1]) : (y += 1) {
                        const dy = @as(f32, @floatFromInt(y)) * s.cell - p[1];
                        const yz = dz * dz + dy * dy;
                        if (yz >= r * r) continue;
                        var x = first[0];
                        while (x < end[0]) : (x += 1) {
                            const dx = @as(f32, @floatFromInt(x)) * s.cell - p[0];
                            const w = 1 - (yz + dx * dx) * shrink;
                            if (w <= 0) continue;
                            sums[x + side * (y + side * z)] += own * @as(@Vector(4, f32), @splat(w * w * w));
                        }
                    }
                }
            }
            for (&b.away, &b.weight, sums, 0..) |*away, *weight, sum, n| {
                weight.* = sum[3];
                if (sum[3] <= 1e-6) {
                    away.* = s.size;
                    continue;
                }
                const at = V{ @floatFromInt(n % side), @floatFromInt(n / side % side), @floatFromInt(n / side / side) } * splat(s.cell);
                away.* = m.length(at - V{ sum[0], sum[1], sum[2] } / splat(sum[3])) - s.size * radius;
                // Un cero justo haría puntos repetidos.
                if (away.* == 0) away.* = 1e-9;
            }
        }
    }

    fn neighbor(s: *const Skin, at: [3]u32, by: [3]i32) ?*Block {
        var i: usize = 0;
        var k: usize = 3;
        while (k > 0) {
            k -= 1;
            const x = @as(i64, at[k]) + by[k];
            if (x < 0 or x >= s.dims[k]) return null;
            i = i * s.dims[k] + @as(usize, @intCast(x));
        }
        const b = s.table[s.slotOf(i)];
        return if (b == none) null else &s.blocks[b];
    }

    /// Los nudos del bloque y los que comparten sus celdas con los siguientes.
    fn gather(s: *const Skin, b: *const Block, out: *[wide * wide * wide]f32) void {
        var near: [8]?*const Block = undefined;
        for (&near, 0..) |*n, k| n.* = s.neighbor(b.at, .{ @intCast(k & 1), @intCast(k >> 1 & 1), @intCast(k >> 2) });
        for (out, 0..) |*o, i| {
            const x = i % wide;
            const y = i / wide % wide;
            const z = i / wide / wide;
            const which = x / side + 2 * (y / side) + 4 * (z / side);
            o.* = if (near[which]) |n| n.away[x % side + side * (y % side + side * (z % side))] else s.size;
        }
    }

    /// Un punto en cada celda por la que pasa la piel, en medio de sus cortes.
    fn place(s: *Skin, _: usize, from: usize, to: usize) void {
        for (s.blocks[from..to]) |*b| {
            var away: [wide * wide * wide]f32 = undefined;
            s.gather(b, &away);
            const low = s.corner(b);
            b.count = 0;
            for (&b.slots, 0..) |*slot, i| {
                const c = [3]usize{ i % side, i / side % side, i / side / side };
                const base = c[0] + wide * (c[1] + wide * c[2]);
                var d: [8]f32 = undefined;
                var signs: u8 = 0;
                for (&d, 0..) |*v, k| {
                    v.* = away[base + (k & 1) + wide * (k >> 1 & 1) + wide * wide * (k >> 2)];
                    signs |= @as(u8, @intFromBool(v.* < 0)) << @intCast(k);
                }
                slot.* = no_slot;
                if (signs == 0 or signs == 255) continue;
                var sum = m.zero;
                var cuts: f32 = 0;
                for (0..8) |k| for (0..3) |axis| {
                    const o = k | @as(usize, 1) << @intCast(axis);
                    if (o == k or (d[k] < 0) == (d[o] < 0)) continue;
                    var p = V{ @floatFromInt(k & 1), @floatFromInt(k >> 1 & 1), @floatFromInt(k >> 2) };
                    p[axis] = d[k] / (d[k] - d[o]);
                    sum += p;
                    cuts += 1;
                };
                slot.* = @intCast(b.count);
                const at = V{ @floatFromInt(c[0]), @floatFromInt(c[1]), @floatFromInt(c[2]) };
                b.points[b.count] = low + (at + sum / splat(cuts)) * splat(s.cell);
                b.count += 1;
            }
        }
    }

    fn count(s: *Skin, _: usize, from: usize, to: usize) void {
        for (s.blocks[from..to]) |*b| {
            @memcpy(s.points[b.first..][0..b.count], b.points[0..b.count]);
            b.face_count = s.quads(b, null);
        }
    }

    fn join(s: *Skin, _: usize, from: usize, to: usize) void {
        for (s.blocks[from..to]) |*b| _ = s.quads(b, s.triangles[b.faces..].ptr);
    }

    fn vertex(s: *const Skin, near: *const [8]?*Block, at: [3]i32) u32 {
        _ = s;
        // `near` son los bloques anteriores: un bit por eje.
        var which: usize = 0;
        var i: usize = 0;
        var k: usize = 3;
        while (k > 0) {
            k -= 1;
            if (at[k] < 0) which |= @as(usize, 1) << @intCast(k);
            i = i * side + @as(usize, @intCast(if (at[k] < 0) at[k] + side else at[k]));
        }
        const b = near[which] orelse return none;
        return if (b.slots[i] == no_slot) none else b.first + b.slots[i];
    }

    /// Cada arista de la reja que cruza la piel une las cuatro celdas que la tocan.
    fn quads(s: *const Skin, b: *const Block, out: ?[*][3]u32) u32 {
        var away: [wide * wide * wide]f32 = undefined;
        s.gather(b, &away);
        var near: [8]?*Block = undefined;
        for (&near, 0..) |*n, k| n.* = s.neighbor(b.at, .{ -@as(i32, @intCast(k & 1)), -@as(i32, @intCast(k >> 1 & 1)), -@as(i32, @intCast(k >> 2)) });
        const steps = [3]usize{ 1, wide, wide * wide };
        var n: u32 = 0;
        for (0..nodes) |i| {
            const c = [3]i32{ @intCast(i % side), @intCast(i / side % side), @intCast(i / side / side) };
            const base = @as(usize, @intCast(c[0])) + wide * (@as(usize, @intCast(c[1])) + wide * @as(usize, @intCast(c[2])));
            const own = away[base] < 0;
            for (0..3) |axis| {
                if (own == (away[base + steps[axis]] < 0)) continue;
                const u = (axis + 1) % 3;
                const v = (axis + 2) % 3;
                var four: [4]u32 = undefined;
                for (&four, [4][2]i32{ .{ -1, -1 }, .{ 0, -1 }, .{ 0, 0 }, .{ -1, 0 } }) |*q, by| {
                    var at = c;
                    at[u] += by[0];
                    at[v] += by[1];
                    q.* = s.vertex(&near, at);
                }
                if (std.mem.indexOfScalar(u32, &four, none) != null) continue;
                if (!own) std.mem.swap(u32, &four[1], &four[3]);
                if (out) |o| {
                    o[n] = .{ four[0], four[1], four[2] };
                    o[n + 1] = .{ four[0], four[2], four[3] };
                }
                n += 2;
            }
        }
        return n;
    }

    /// Alisa los escalones de la reja. Una vuelta hacia dentro y otra hacia fuera, para que
    /// no encoja.
    fn relax(s: *Skin, a: Allocator) Allocator.Error!void {
        const sums = try a.alloc(@Vector(4, f32), s.points.len);
        for ([_]f32{ 0.5, -0.52, 0.5, -0.52, 0.5 }) |by| {
            @memset(sums, @splat(0));
            // Las diagonales no cuentan: los triángulos van por parejas.
            var i: usize = 0;
            while (i < s.triangles.len) : (i += 2) {
                const x = s.triangles[i];
                const four = [4]u32{ x[0], x[1], x[2], s.triangles[i + 1][2] };
                for (four, 0..) |v, k| for ([2]u32{ four[(k + 1) % 4], four[(k + 3) % 4] }) |o| {
                    const p = s.points[o];
                    sums[v] += .{ p[0], p[1], p[2], 1 };
                };
            }
            for (s.points, sums) |*p, sum| {
                if (sum[3] == 0) continue;
                const old: V = p.*;
                p.* = old + (V{ sum[0], sum[1], sum[2] } / splat(sum[3]) - old) * splat(by);
            }
        }
    }

    /// La reja se come buena parte de una gota suelta o de un hilo fino, que apenas ocupan
    /// una celda. Donde hay pocas gotas, cada punto va a su distancia exacta, y un poco más:
    /// con tan pocas caras, lo que queda entre los puntos encierra un 30 % menos.
    fn round(s: *Skin, _: usize, from: usize, to: usize) void {
        const shrink = 1 / (s.size * reach * s.size * reach);
        for (s.blocks[from..to], from..) |*b, i| {
            for (b.slots, b.weight) |slot, weight| {
                if (slot == no_slot or weight > 2.5) continue;
                const point = &s.points[b.first + slot];
                const p: V = point.*;
                // Contado desde el punto: lejos del origen no se pierden decimales.
                var sum: @Vector(4, f32) = @splat(0);
                for (s.list[s.starts[i]..s.starts[i + 1]]) |k| {
                    const by = @as(V, s.drops[k]) - p;
                    const w = 1 - dot(by, by) * shrink;
                    if (w <= 0) continue;
                    sum += @Vector(4, f32){ by[0], by[1], by[2], 1 } * @as(@Vector(4, f32), @splat(w * w * w));
                }
                if (sum[3] <= 1e-6) continue;
                const mean = V{ sum[0], sum[1], sum[2] } / splat(sum[3]);
                const l = m.length(mean);
                if (l < s.size * 0.05) continue;
                const some = std.math.clamp((1.7 - sum[3]) * 2, 0, 1);
                point.* = p + mean * splat((1 - s.size * radius * 1.12 / l) * some);
            }
        }
    }
};

/// Hace la piel de unas gotas de tamaño `size`. Nulo si falta memoria.
export fn edilpir_skin_open(drops: [*]const P, count: usize, size: f32, pool: ?*tasks.Pool, sizes: *[2]usize) ?*const Skin {
    const s = std.heap.page_allocator.create(Skin) catch return null;
    s.* = .{ .arena = .init(std.heap.page_allocator), .drops = drops[0..count], .size = @max(size, 1e-6) };
    s.make(pool) catch {
        edilpir_skin_close(s);
        return null;
    };
    sizes.* = .{ s.points.len, s.triangles.len };
    return s;
}

export fn edilpir_skin_read(s: *const Skin, points: [*]P, triangles: [*][3]u32) void {
    @memcpy(points[0..s.points.len], s.points);
    @memcpy(triangles[0..s.triangles.len], s.triangles);
}

export fn edilpir_skin_close(s: *const Skin) void {
    var arena = s.arena;
    arena.deinit();
    std.heap.page_allocator.destroy(s);
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

fn check(drops: []const P, size: f32, pool: ?*tasks.Pool) !struct { volume: f32, points: usize, faces: usize } {
    var sizes: [2]usize = undefined;
    const s = edilpir_skin_open(drops.ptr, drops.len, size, pool, &sizes).?;
    defer edilpir_skin_close(s);
    // Cerrada: cada arista se recorre las mismas veces en un sentido que en el otro.
    var edges = std.AutoHashMap([2]u32, i32).init(testing.allocator);
    defer edges.deinit();
    var volume: f64 = 0;
    for (s.triangles) |t| {
        for (0..3) |k| {
            const x = t[k];
            const y = t[(k + 1) % 3];
            const e = try edges.getOrPutValue(.{ @min(x, y), @max(x, y) }, 0);
            e.value_ptr.* += if (x < y) 1 else -1;
        }
        const o: V = drops[0];
        volume += dot(@as(V, s.points[t[0]]) - o, m.cross(@as(V, s.points[t[1]]) - o, @as(V, s.points[t[2]]) - o)) / 6;
    }
    var it = edges.valueIterator();
    while (it.next()) |n| try testing.expectEqual(0, n.*);
    return .{ .volume = @floatCast(volume), .points = s.points.len, .faces = s.triangles.len };
}

test "la piel de un bloque de gotas está cerrada y encierra su volumen" {
    const pool = tasks.Pool.open(4);
    defer pool.close();
    var drops: [20 * 20 * 20]P = undefined;
    for (&drops, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % 20)) * 0.1, @as(f32, @floatFromInt(i / 20 % 20)) * 0.1 - 30, @as(f32, @floatFromInt(i / 400)) * 0.1 };
    const one = try check(&drops, 0.1, null);
    try testing.expectApproxEqAbs(8, one.volume, 0.5);
    try testing.expectEqual(one, try check(&drops, 0.1, pool));
}

test "unas gotas sueltas, muy lejos unas de otras, tienen cada una su piel" {
    const drops = [_]P{ .{ 0, 0, 0 }, .{ 900, 3, -700 }, .{ 0.05, 0, 0 }, .{ -20, 0.31, 5 } };
    const all = try check(&drops, 0.1, null);
    // Y ninguna estropea a las demás por estar lejos.
    var apart: usize = 0;
    for (0..4) |i| apart += (try check(drops[i..][0..1], 0.1, null)).faces;
    try testing.expect(all.faces > apart * 7 / 10 and all.faces < apart);
    const n = try check(drops[1..2], 0.1, null);
    // Una bola de 0,72 gotas de radio.
    try testing.expectApproxEqAbs(4.19 * 0.000373, n.volume, 0.0003);
    var sizes: [2]usize = undefined;
    const s = edilpir_skin_open(&drops, 0, 0.1, null, &sizes).?;
    defer edilpir_skin_close(s);
    try testing.expectEqual([2]usize{ 0, 0 }, sizes);
}
