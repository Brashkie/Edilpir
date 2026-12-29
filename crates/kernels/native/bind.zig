//! Reparto de una malla entre sus huesos: cada vértice, según lo cerca que los tiene, y
//! suavizado después a lo largo de la superficie.
//!
//! Lo hacen todos los hilos por zonas de vértices seguidos, y el resultado no depende de
//! cuántos sean.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const skeleton = @import("skeleton.zig");
const P = m.P;
const V = m.V;
const Joint = skeleton.Joint;
const Weight = skeleton.Weight;
const Allocator = std.mem.Allocator;

const lanes = 8;
const F = @Vector(lanes, f32);

/// Triángulos o vértices de cada parte.
const grain = 1 << 12;

fn split(n: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) void {
    tasks.split(tasks.Pool.shared(), n, grain, context, body);
}

// ------------------------------------------------------------------- vecinos

/// Con más esquinas no se buscan repetidos: es el centro de un abanico enorme.
const crowded = 128;

/// Los vecinos de cada vértice por la superficie. Los que están en dos de sus triángulos,
/// que en una malla cerrada son todos, van primero y una sola vez.
const Near = struct {
    /// Dónde empiezan los de cada vértice, dónde acaban los dobles y dónde los demás.
    starts: []u32,
    middles: []u32,
    ends: []u32,
    list: []u32,

    const Build = struct {
        near: Near,
        positions: []const P,
        triangles: []const [3]u32,
        normals: []P,
        /// Menor y mayor vértice de cada bloque de triángulos: al buscar los de una zona,
        /// casi todos los bloques se descartan sin leerlos.
        ranges: [][2]u32,

        const block = 1 << 10;

        fn measure(c: *const Build, _: usize, from: usize, to: usize) void {
            for (c.ranges[from..to], from..) |*r, i| {
                var low: @Vector(3, u32) = @splat(std.math.maxInt(u32));
                var high: @Vector(3, u32) = @splat(0);
                for (c.own(i)) |t| {
                    low = @min(low, @as(@Vector(3, u32), t));
                    high = @max(high, @as(@Vector(3, u32), t));
                }
                r.* = .{ @reduce(.Min, low), @reduce(.Max, high) };
            }
        }

        fn own(c: *const Build, i: usize) []const [3]u32 {
            return c.triangles[i * block .. @min((i + 1) * block, c.triangles.len)];
        }

        fn count(c: *const Build, _: usize, from: usize, to: usize) void {
            @memset(c.near.starts[from..to], 0);
            for (c.ranges, 0..) |r, i| {
                if (r[1] < from or r[0] >= to) continue;
                for (c.own(i)) |t| for (t) |v| {
                    if (v -% from < to - from) c.near.starts[v] += 2;
                };
            }
        }

        fn fill(c: *const Build, _: usize, from: usize, to: usize) void {
            const n = &c.near;
            @memcpy(n.ends[from..to], n.starts[from..to]);
            @memset(c.normals[from..to], .{ 0, 0, 0 });
            for (c.ranges, 0..) |r, i| {
                if (r[1] < from or r[0] >= to) continue;
                for (c.own(i)) |t| {
                    var inside: [3]bool = undefined;
                    for (&inside, t) |*o, v| o.* = v -% from < to - from;
                    if (!(inside[0] or inside[1] or inside[2])) continue;
                    const p: V = c.positions[t[0]];
                    const normal = m.cross(@as(V, c.positions[t[1]]) - p, @as(V, c.positions[t[2]]) - p);
                    inline for (0..3) |k| if (inside[k]) {
                        const v = t[k];
                        c.normals[v] = @as(V, c.normals[v]) + normal;
                        const at = n.ends[v];
                        n.list[at..][0..2].* = .{ t[(k + 1) % 3], t[(k + 2) % 3] };
                        n.ends[v] = at + 2;
                    };
                }
            }
            for (from..to) |v| n.pair(v);
        }
    };

    /// Junta los repetidos de dos en dos.
    fn pair(n: *const Near, v: usize) void {
        const all = n.list[n.starts[v]..n.ends[v]];
        n.middles[v] = n.starts[v];
        if (all.len > crowded) return;
        var single: [crowded]u32 = undefined;
        var singles: usize = 0;
        var doubles: usize = 0;
        for (all) |u| {
            const again = for (single[0..singles], 0..) |s, i| {
                if (s == u) break i;
            } else {
                single[singles] = u;
                singles += 1;
                continue;
            };
            singles -= 1;
            single[again] = single[singles];
            // Nunca adelanta a la lectura: cada doble sale de dos ya leídos.
            all[doubles] = u;
            doubles += 1;
        }
        @memcpy(all[doubles..][0..singles], single[0..singles]);
        n.middles[v] += @intCast(doubles);
        n.ends[v] = n.middles[v] + @as(u32, @intCast(singles));
    }

    /// Los vecinos y, de paso, la normal de cada vértice, que hay que normalizar.
    fn init(a: Allocator, positions: []const P, triangles: []const [3]u32, normals: []P) !Near {
        const near: Near = .{
            .starts = try a.alloc(u32, positions.len),
            .middles = try a.alloc(u32, positions.len),
            .ends = try a.alloc(u32, positions.len),
            .list = try a.alloc(u32, triangles.len * 6),
        };
        const ranges = try a.alloc([2]u32, std.math.divCeil(usize, triangles.len, Build.block) catch unreachable);
        const build: Build = .{ .near = near, .positions = positions, .triangles = triangles, .normals = normals, .ranges = ranges };
        tasks.split(tasks.Pool.shared(), ranges.len, 4, &build, Build.measure);
        split(positions.len, &build, Build.count);
        var next: u32 = 0;
        for (near.starts) |*s| {
            const own = s.*;
            s.* = next;
            next += own;
        }
        split(positions.len, &build, Build.fill);
        return near;
    }
};

// ----------------------------------------------------------------- distancias

/// Un hueso que queda por fuera de la superficie es de otra parte del cuerpo.
const elsewhere = 0.02;

/// Ocho huesos, con cada medida en su propio vector.
const Bones = struct {
    head: [3]F,
    along: [3]F,
    /// Uno entre el cuadrado de la longitud.
    inverse: F,

    fn init(joints: []const Joint) Bones {
        // Los que faltan están tan lejos que no cuentan.
        var b: Bones = .{ .head = @splat(@splat(1e18)), .along = @splat(@splat(0)), .inverse = @splat(0) };
        for (joints, 0..) |*j, i| {
            const along = @as(V, j.tail) - @as(V, j.head);
            for (0..3) |k| {
                b.head[k][i] = j.head[k];
                b.along[k][i] = along[k];
            }
            b.inverse[i] = 1 / @max(m.dot(along, along), 1e-20);
        }
        return b;
    }

    /// Uno entre la cuarta potencia de la distancia de un punto a cada hueso.
    inline fn pull(b: *const Bones, p: P, n: V) F {
        var from: [3]F = undefined;
        for (0..3) |k| from[k] = b.head[k] - @as(F, @splat(p[k]));
        const back = from[0] * b.along[0] + from[1] * b.along[1] + from[2] * b.along[2];
        const t = @min(@max(-back * b.inverse, @as(F, @splat(0))), @as(F, @splat(1)));
        for (0..3) |k| from[k] += b.along[k] * t;
        const squared = @max(from[0] * from[0] + from[1] * from[1] + from[2] * from[2], @as(F, @splat(1e-12)));
        const out = from[0] * @as(F, @splat(n[0])) + from[1] * @as(F, @splat(n[1])) + from[2] * @as(F, @splat(n[2]));
        // Sin raíz: `out > 0,2·distancia`, con los dos lados al cuadrado.
        const outside = @select(f32, out > @as(F, @splat(0)), out * out, @as(F, @splat(0))) > squared * @as(F, @splat(0.04));
        return @select(f32, outside, @as(F, @splat(elsewhere)), @as(F, @splat(1))) / (squared * squared);
    }
};

// ------------------------------------------------------------------- reparto

/// Los cuatro de más peso, de mayor a menor.
const Best = struct {
    w: Weight = .{ .bones = @splat(0), .parts = @splat(0) },

    inline fn add(b: *Best, bone: u8, part: f32) void {
        if (!(part > b.w.parts[3])) return;
        var i: usize = 3;
        while (i > 0 and part > b.w.parts[i - 1]) : (i -= 1) {
            b.w.parts[i] = b.w.parts[i - 1];
            b.w.bones[i] = b.w.bones[i - 1];
        }
        b.w.parts[i] = part;
        b.w.bones[i] = bone;
    }

    /// Reparte lo que hay para que sume 1, sin los que apenas cuentan.
    fn shared(b: *const Best) Weight {
        var w = b.w;
        const total = w.parts[0] + w.parts[1] + w.parts[2] + w.parts[3];
        if (!(total > 0) or !std.math.isFinite(total)) return .{ .bones = @splat(0), .parts = .{ 1, 0, 0, 0 } };
        var kept: f32 = 0;
        for (&w.parts) |*p| {
            p.* = if (p.* < total * skeleton.least) 0 else p.*;
            kept += p.*;
        }
        for (&w.parts) |*p| p.* /= kept;
        return w;
    }
};

const Closest = struct {
    positions: []const P,
    normals: []const P,
    bones: []const Bones,
    out: []Weight,

    fn part(c: *const Closest, _: usize, from: usize, to: usize) void {
        for (c.positions[from..to], c.normals[from..to], c.out[from..to]) |p, normal, *o| {
            const n = m.normalize(normal);
            var best: Best = .{};
            for (c.bones, 0..) |*b, i| {
                const parts = b.pull(p, n);
                if (!@reduce(.Or, parts > @as(F, @splat(best.w.parts[3])))) continue;
                for (@as([lanes]f32, parts), 0..) |value, k| best.add(@intCast(i * lanes + k), value);
            }
            o.* = best.shared();
        }
    }
};

/// Una pasada: cada vértice, a medias con la media de sus vecinos.
const Smooth = struct {
    near: *const Near,
    from: []const Weight,
    to: []Weight,

    fn part(c: *const Smooth, _: usize, first: usize, last: usize) void {
        var sum: Sum = .{};
        const n = c.near;
        for (c.to[first..last], first..) |*o, v| {
            const doubles = n.list[n.starts[v]..n.middles[v]];
            const singles = n.list[n.middles[v]..n.ends[v]];
            const own = &c.from[v];
            // Donde manda un solo hueso no hay nada que mezclar.
            if (own.parts[1] == 0) alone: {
                for (n.list[n.starts[v]..n.ends[v]]) |u| {
                    const w = &c.from[u];
                    if (w.bones[0] != own.bones[0] or w.parts[1] != 0) break :alone;
                }
                o.* = own.*;
                continue;
            }
            const share = 1 / @as(f32, @floatFromInt(@max(doubles.len * 2 + singles.len, 1)));
            sum.add(own, 1);
            for (doubles) |u| sum.add(&c.from[u], share * 2);
            for (singles) |u| sum.add(&c.from[u], share);
            o.* = sum.take();
        }
    }

    const Sum = struct {
        parts: [256]f32 = @splat(0),
        found: [256]u8 = undefined,
        used: usize = 0,

        inline fn add(s: *Sum, w: *const Weight, scale: f32) void {
            for (w.bones, w.parts) |b, p| {
                if (p == 0) break;
                if (s.parts[b] == 0) {
                    s.found[s.used] = b;
                    s.used += 1;
                }
                s.parts[b] += p * scale;
            }
        }

        fn take(s: *Sum) Weight {
            var best: Best = .{};
            for (s.found[0..s.used]) |b| {
                best.add(b, s.parts[b]);
                s.parts[b] = 0;
            }
            s.used = 0;
            return best.shared();
        }
    };
};

/// Longitud media de un lado de los triángulos.
fn edgeLength(positions: []const P, triangles: []const [3]u32) f64 {
    const Context = struct { positions: []const P, triangles: []const [3]u32, sums: [tasks.most_parts]f64 = @splat(0) };
    var c: Context = .{ .positions = positions, .triangles = triangles };
    split(triangles.len, &c, struct {
        fn part(x: *Context, i: usize, from: usize, to: usize) void {
            var sum: f64 = 0;
            for (x.triangles[from..to]) |t| sum += m.length(@as(V, x.positions[t[0]]) - @as(V, x.positions[t[1]]));
            x.sums[i] = sum;
        }
    }.part);
    var total: f64 = 0;
    for (c.sums) |s| total += s;
    return total / @as(f64, @floatFromInt(@max(triangles.len, 1)));
}

/// Falso si no hay memoria.
pub export fn edilpir_bind(
    positions: [*]const P,
    count: usize,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    joints: [*]const Joint,
    joint_count: usize,
    out: [*]Weight,
) bool {
    bind(positions[0..count], triangles[0..triangle_count], joints[0..joint_count], out[0..count]) catch return false;
    return true;
}

fn bind(positions: []const P, triangles: []const [3]u32, joints: []const Joint, out: []Weight) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const normals = try a.alloc(P, positions.len);
    const near = try Near.init(a, positions, triangles, normals);
    const bones = try a.alloc(Bones, (joints.len + lanes - 1) / lanes);
    for (bones, 0..) |*b, i| b.* = .init(joints[i * lanes .. @min((i + 1) * lanes, joints.len)]);
    split(positions.len, &Closest{ .positions = positions, .normals = normals, .bones = bones, .out = out }, Closest.part);

    // Se mezcla en un radio de una parte de la longitud de los huesos, que son más
    // pasadas cuanto más fina es la malla. En las enormes, las que dé tiempo.
    var bone: f64 = 0;
    for (joints) |j| bone += m.length(@as(V, j.tail) - @as(V, j.head));
    bone /= @floatFromInt(joints.len);
    const reach = 0.15 * bone / @max(edgeLength(positions, triangles), 1e-20);
    const most: f64 = @floatFromInt(std.math.clamp(4_000_000 / @max(positions.len, 1), 4, 40));
    const passes: usize = @intFromFloat(@min(@max(2 * reach * reach, 1), most));
    var from = out;
    var to = try a.alloc(Weight, out.len);
    for (0..passes) |_| {
        split(out.len, &Smooth{ .near = &near, .from = from, .to = to }, Smooth.part);
        std.mem.swap([]Weight, &from, &to);
    }
    if (from.ptr != out.ptr) @memcpy(out, from);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "los vecinos son los de los triángulos, también en un abanico enorme" {
    // Un abanico alrededor del vértice 0, sin cerrar, y un vértice suelto al final.
    const rim = 300;
    var positions: [rim + 2]P = undefined;
    var triangles: [rim - 1][3]u32 = undefined;
    for (&positions, 0..) |*p, i| {
        const t = @as(f32, @floatFromInt(i)) * 0.01;
        p.* = .{ @cos(t), 0, @sin(t) };
    }
    positions[0] = .{ 0, 0, 0 };
    for (&triangles, 1..) |*t, i| t.* = .{ 0, @intCast(i + 1), @intCast(i) };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var normals: [positions.len]P = undefined;
    const near = try Near.init(arena.allocator(), &positions, &triangles, &normals);
    for (0..positions.len) |v| {
        // Cuántas veces es cada uno vecino de `v`.
        var times: [positions.len]u32 = @splat(0);
        for (triangles) |t| for (0..3) |k| if (t[k] == v) {
            times[t[(k + 1) % 3]] += 1;
            times[t[(k + 2) % 3]] += 1;
        };
        for (near.list[near.starts[v]..near.middles[v]]) |u| times[u] -= 2;
        for (near.list[near.middles[v]..near.ends[v]]) |u| times[u] -= 1;
        for (times) |t| try testing.expectEqual(0, t);
    }
    // En medio del borde: el centro, dos veces; los de al lado, una.
    try testing.expectEqual(1, near.middles[100] - near.starts[100]);
    try testing.expectEqual(2, near.ends[100] - near.middles[100]);
    try testing.expect(normals[100][1] > 0 and normals[rim + 1][1] == 0);
}

test "los huesos de ocho en ocho dan lo mismo que uno a uno" {
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..200) |_| {
        var joints: [21]Joint = undefined;
        for (&joints) |*j| {
            j.* = .{ .parent = 0, .head = undefined, .tail = undefined, .turn = @splat(0) };
            for (0..3) |k| {
                j.head[k] = r.float(f32) * 4 - 2;
                j.tail[k] = if (r.boolean()) r.float(f32) * 4 - 2 else j.head[k];
            }
        }
        const p: P = .{ r.float(f32), r.float(f32), r.float(f32) };
        const n = m.normalize(.{ r.float(f32) - 0.5, r.float(f32) - 0.5, r.float(f32) - 0.5 });
        for (0..3) |b| {
            const own = joints[b * lanes .. @min((b + 1) * lanes, joints.len)];
            const found: [lanes]f32 = Bones.init(own).pull(p, n);
            for (own, found[0..own.len]) |*j, x| {
                const along = @as(V, j.tail) - @as(V, j.head);
                const t = std.math.clamp(m.dot(@as(V, p) - @as(V, j.head), along) / @max(m.dot(along, along), 1e-20), 0, 1);
                const away = @as(V, j.head) + along * m.splat(t) - @as(V, p);
                const squared = @max(m.dot(away, away), 1e-12);
                const cosine = m.dot(away, n) / @sqrt(squared);
                if (@abs(cosine - 0.2) < 1e-4) continue;
                const goal = (if (cosine > 0.2) @as(f32, elsewhere) else 1) / (squared * squared);
                try testing.expectApproxEqRel(goal, x, 1e-3);
            }
            for (found[own.len..]) |x| try testing.expectEqual(0, x);
        }
    }
}
