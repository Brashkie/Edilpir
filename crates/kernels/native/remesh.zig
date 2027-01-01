//! Rehacer una malla con cuadrados del mismo tamaño, y fundir en una sola superficie lo que
//! se atraviesa.
//!
//! Se lanzan rayos por una rejilla en las tres direcciones y se apunta dónde cruzan la
//! malla. Cada casilla por la que pasa la superficie da un punto, el que mejor encaja con los
//! planos de sus cruces (Ju y otros, 2002): por eso se conservan las aristas vivas.
//!
//! Si la malla no está cerrada, lo de dentro es lo que queda más rodeado que no
//! (`around.zig`), y los agujeros se tapan. Una pared más fina que una casilla ocupa una, pero
//! sus puntos se ponen donde están las dos caras de verdad.

const std = @import("std");
const m = @import("math.zig");
const tasks = @import("tasks.zig");
const memory = @import("memory.zig");
const Shape = @import("collide.zig").Shape;
const Around = @import("around.zig").Around;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;
const Allocator = std.mem.Allocator;

const Uv = [2]f32;

/// Con una UV por esquina si la malla las tenía.
pub const Result = struct { positions: []P, corners: []u32, uvs: []Uv = &.{}, huge: bool = false };

/// Los puntos de la rejilla que se admiten.
pub const most_points = 80_000_000;

/// Un cruce de un rayo con la malla: a qué altura, con qué triángulo, y si entra.
const Hit = struct { at: f32, triangle: u32, enters: bool };

/// Los cruces de todos los rayos de una dirección que pasan de fuera a dentro o al revés.
const Rays = struct {
    starts: []u32 = &.{},
    hits: []Hit = &.{},
    /// Rayos que no salen de donde entraron. Conservan todos sus cruces.
    lost: []bool = &.{},

    fn of(r: *const Rays, ray: usize) []const Hit {
        return r.hits[r.starts[ray]..r.starts[ray + 1]];
    }
};

const Grid = struct {
    low: V,
    step: f32,
    size: [3]usize,

    inline fn index(g: *const Grid, p: [3]usize) usize {
        return p[0] + g.size[0] * (p[1] + g.size[1] * p[2]);
    }
};

/// A qué trozo de superficie de una casilla va cada una de sus doce aristas, según qué
/// esquinas están dentro. Arista: dirección * 4 + esquina en las otras dos.
const Parts = struct { part: [12]u8, count: u8 };
const parts: [256]Parts = blk: {
    @setEvalBranchQuota(1_000_000);
    var table: [256]Parts = undefined;
    for (&table, 0..) |*t, inside| {
        var own: [12]u8 = @splat(255);
        for (&own, 0..) |*p, e| if (active(inside, e)) {
            p.* = e;
        };
        // En cada cara, las dos aristas que cruza la superficie son del mismo trozo.
        for (0..3) |axis| for (0..2) |level| {
            var first: ?u8 = null;
            for (0..12) |e| {
                if (own[e] == 255 or !onFace(e, axis, level)) continue;
                if (first) |f| {
                    const from = own[e];
                    const to = own[f];
                    for (&own) |*p| if (p.* == from) {
                        p.* = to;
                    };
                } else first = e;
            }
        };
        var names: [12]u8 = @splat(255);
        var count: u8 = 0;
        for (&own) |*p| {
            if (p.* == 255) continue;
            if (names[p.*] == 255) {
                names[p.*] = count;
                count += 1;
            }
            p.* = names[p.*];
        }
        t.* = .{ .part = own, .count = count };
    }
    break :blk table;
};

/// Las dos esquinas de una arista.
fn ends(e: usize) [2]usize {
    const axis = e / 4;
    const one = (axis + 1) % 3;
    const two = (axis + 2) % 3;
    const from = (e & 1) * bit(one) | (e >> 1 & 1) * bit(two);
    return .{ from, from | bit(axis) };
}
inline fn bit(i: usize) usize {
    return @as(usize, 1) << @intCast(i);
}
fn active(inside: usize, e: usize) bool {
    const c = ends(e);
    return (inside & bit(c[0]) != 0) != (inside & bit(c[1]) != 0);
}
fn onFace(e: usize, axis: usize, level: usize) bool {
    const c = ends(e);
    return @intFromBool(c[0] & bit(axis) != 0) == level and @intFromBool(c[1] & bit(axis) != 0) == level;
}

const Work = struct {
    a: Allocator,
    positions: []const P,
    triangles: []const [3]u32,
    grid: Grid,
    rays: [3]Rays = @splat(.{}),
    inside: []u8 = undefined,
    /// Si la malla no está cerrada.
    around: ?Around = null,
    failed: std.atomic.Value(bool) = .init(false),

    fn cast(w: *Work, axis: usize) Allocator.Error!void {
        const g = &w.grid;
        const one = (axis + 1) % 3;
        const two = (axis + 2) % 3;
        const wide = g.size[one];
        const tall = g.size[two];
        const Raw = struct { ray: u32, hit: Hit };
        var raw: std.ArrayListUnmanaged(Raw) = .empty;
        defer raw.deinit(memory.a);
        for (w.triangles, 0..) |t, f| {
            var p: [3][2]f64 = undefined;
            var depth: [3]f64 = undefined;
            for (t, &p, &depth) |v, *o, *d| {
                const at = (@as(V, w.positions[v]) - g.low);
                o.* = .{ @as(f64, at[one]) / g.step, @as(f64, at[two]) / g.step };
                d.* = @as(f64, at[axis]) / g.step;
            }
            const from = [2]f64{ @max(@ceil(@min(p[0][0], p[1][0], p[2][0])), 0), @max(@ceil(@min(p[0][1], p[1][1], p[2][1])), 0) };
            const to = [2]f64{ @min(@floor(@max(p[0][0], p[1][0], p[2][0])), @as(f64, @floatFromInt(wide - 1))), @min(@floor(@max(p[0][1], p[1][1], p[2][1])), @as(f64, @floatFromInt(tall - 1))) };
            if (!(from[0] <= to[0] and from[1] <= to[1])) continue;
            var y = from[1];
            while (y <= to[1]) : (y += 1) {
                var x = from[0];
                while (x <= to[0]) : (x += 1) {
                    var areas: [3]f64 = undefined;
                    var left: u32 = 0;
                    for (0..3) |k| {
                        // Siempre desde el mismo extremo: los dos triángulos de una arista hacen
                        // la misma cuenta, y ningún rayo se cuela entre ellos.
                        const i = (k + 1) % 3;
                        const j = (k + 2) % 3;
                        const turned = t[i] > t[j];
                        const s = if (turned) p[j] else p[i];
                        const e = if (turned) p[i] else p[j];
                        const area = (e[0] - s[0]) * (y - s[1]) - (e[1] - s[1]) * (x - s[0]);
                        areas[k] = if (turned) -area else area;
                        left += @intFromBool((area >= 0) != turned);
                    }
                    if (left != 0 and left != 3) continue;
                    const whole = areas[0] + areas[1] + areas[2];
                    if (whole == 0) continue;
                    const at = (areas[0] * depth[0] + areas[1] * depth[1] + areas[2] * depth[2]) / whole;
                    try raw.append(memory.a, .{
                        .ray = @intFromFloat(x + y * @as(f64, @floatFromInt(wide))),
                        // Vista a lo largo del rayo, una cara que gira al revés mira hacia él.
                        .hit = .{ .at = @floatCast(at), .triangle = @intCast(f), .enters = left == 0 },
                    });
                }
            }
        }
        const r = &w.rays[axis];
        r.starts = try memory.a.alloc(u32, wide * tall + 1);
        r.lost = try memory.a.alloc(bool, wide * tall);
        const counts = try memory.a.alloc(u32, wide * tall + 1);
        defer memory.a.free(counts);
        @memset(counts, 0);
        for (raw.items) |h| counts[h.ray + 1] += 1;
        for (1..counts.len) |i| counts[i] += counts[i - 1];
        const placed = try memory.a.alloc(Hit, raw.items.len);
        errdefer memory.a.free(placed);
        @memcpy(r.starts, counts);
        for (raw.items) |h| {
            placed[r.starts[h.ray]] = h.hit;
            r.starts[h.ray] += 1;
        }
        // Solo quedan los que pasan de fuera a dentro de verdad: lo que se atraviesa, se funde.
        var used: u32 = 0;
        for (0..wide * tall) |ray| {
            const own = placed[counts[ray]..counts[ray + 1]];
            std.sort.insertion(Hit, own, {}, struct {
                fn less(_: void, x: Hit, y: Hit) bool {
                    return x.at < y.at or (x.at == y.at and x.enters and !y.enters);
                }
            }.less);
            r.starts[ray] = used;
            var depth: i32 = 0;
            for (own) |h| depth += if (h.enters) 1 else -1;
            r.lost[ray] = depth != 0;
            if (depth != 0) {
                std.mem.copyForwards(Hit, placed[used..][0..own.len], own);
                used += @intCast(own.len);
                continue;
            }
            for (own) |h| {
                const was = depth != 0;
                depth += if (h.enters) 1 else -1;
                if (was == (depth != 0)) continue;
                placed[used] = h;
                placed[used].enters = depth != 0;
                used += 1;
            }
        }
        r.starts[wide * tall] = used;
        r.hits = placed;
    }

    /// Qué puntos de la rejilla están dentro, según los rayos a lo largo de X.
    fn fill(w: *Work) void {
        const g = &w.grid;
        tasks.split(tasks.Pool.shared(), g.size[1] * g.size[2], 1024, w, struct {
            fn part(c: *Work, _: usize, from: usize, to: usize) void {
                const n = c.grid.size[0];
                for (from..to) |ray| {
                    const row = c.inside[ray * n ..][0..n];
                    @memset(row, 0);
                    if (c.rays[0].lost[ray]) continue;
                    var start: usize = 0;
                    for (c.rays[0].of(ray)) |h| {
                        const at = above(h.at, n);
                        if (h.enters) start = at else if (at > start) @memset(row[start..at], 1);
                    }
                }
            }
        }.part);
    }

    fn above(at: f32, n: usize) usize {
        return @intFromFloat(std.math.clamp(@ceil(at), 0, @as(f32, @floatFromInt(n))));
    }

    /// Lo mismo si no está cerrada: donde las tres direcciones no dicen lo mismo, se mide
    /// cuánto lo rodea la superficie.
    fn vote(w: *Work) void {
        const g = &w.grid;
        @memset(w.inside, 0);
        for (0..3) |axis| {
            const Context = struct { w: *Work, axis: usize };
            tasks.split(tasks.Pool.shared(), g.size[(axis + 1) % 3] * g.size[(axis + 2) % 3], 1024, Context{ .w = w, .axis = axis }, struct {
                fn part(c: Context, _: usize, from: usize, to: usize) void {
                    const n = c.w.grid.size[c.axis];
                    const r = &c.w.rays[c.axis];
                    const yes = @as(u8, 1) << @intCast(c.axis);
                    for (from..to) |ray| {
                        const line = c.w.lineOf(c.axis, ray);
                        if (r.lost[ray]) {
                            for (0..n) |i| c.w.inside[line.at(i)] |= 8;
                            continue;
                        }
                        var start: usize = 0;
                        for (r.of(ray)) |h| {
                            const at = above(h.at, n);
                            if (h.enters) start = at else for (start..@max(at, start)) |i| {
                                c.w.inside[line.at(i)] |= yes;
                            }
                        }
                    }
                }
            }.part);
        }
        tasks.split(tasks.Pool.shared(), g.size[1] * g.size[2], 16, w, struct {
            fn part(c: *Work, _: usize, from: usize, to: usize) void {
                const n = c.grid.size[0];
                for (from..to) |ray| {
                    const row = c.inside[ray * n ..][0..n];
                    var hits = c.rays[0].of(ray);
                    var i: usize = 0;
                    while (i < n) {
                        if (row[i] == 0 or row[i] == 7) {
                            row[i] = @intFromBool(row[i] == 7);
                            i += 1;
                            continue;
                        }
                        // Un tramo de dudosos entre dos cruces.
                        while (hits.len > 0 and hits[0].at <= @as(f32, @floatFromInt(i))) hits = hits[1..];
                        const end = if (hits.len > 0) @max(above(hits[0].at, n), i + 1) else n;
                        var last = i;
                        while (last + 1 < end and row[last + 1] != 0 and row[last + 1] != 7) last += 1;
                        const p = [3]usize{ i, ray % c.grid.size[1], ray / c.grid.size[1] };
                        c.judge(row, p, last, c.surrounded(p), c.surrounded(.{ last, p[1], p[2] }));
                        i = last + 1;
                    }
                }
            }
        }.part);
    }

    /// Decide un tramo de una fila sin superficie de por medio. Ahí lo que rodea cambia poco a
    /// poco: si los dos extremos están claros, lo de en medio es igual, y no hace falta medirlo.
    fn judge(w: *const Work, row: []u8, p: [3]usize, last: usize, first_value: f32, last_value: f32) void {
        const length = last - p[0];
        const inside = first_value >= 0.5;
        if (inside == (last_value >= 0.5)) {
            const sure = @min(@abs(first_value - 0.5), @abs(last_value - 0.5));
            if (length <= 1 or sure > 0.38 and length <= 32 or sure > 0.15 and length <= 6) {
                return @memset(row[p[0] .. last + 1], @intFromBool(inside));
            }
        } else if (length == 1) {
            row[p[0]] = @intFromBool(inside);
            row[last] = @intFromBool(!inside);
            return;
        }
        const half = p[0] + length / 2;
        const value = w.surrounded(.{ half, p[1], p[2] });
        w.judge(row, p, half, first_value, value);
        w.judge(row, .{ half, p[1], p[2] }, last, value, last_value);
    }

    fn surrounded(w: *const Work, p: [3]usize) f32 {
        const at = V{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]) };
        return @abs(w.around.?.at(w.grid.low + at * splat(w.grid.step)));
    }

    /// Los puntos de la rejilla por los que pasa un rayo.
    const Line = struct {
        first: usize,
        stride: usize,
        inline fn at(l: Line, i: usize) usize {
            return l.first + i * l.stride;
        }
    };
    fn lineOf(w: *const Work, axis: usize, ray: usize) Line {
        const g = &w.grid;
        const one = (axis + 1) % 3;
        var p: [3]usize = undefined;
        p[axis] = 0;
        p[one] = ray % g.size[one];
        p[(axis + 2) % 3] = ray / g.size[one];
        return .{ .first = g.index(p), .stride = ([3]usize{ 1, g.size[0], g.size[0] * g.size[1] })[axis] };
    }

    /// Una pared que cabe entre dos puntos de la rejilla se perdería: se da por dentro el que
    /// tiene más cerca. Solo si sus dos caras son casi paralelas, y no en el filo de algo.
    fn keepThin(w: *Work) void {
        for (0..3) |axis| {
            const g = &w.grid;
            const Context = struct { w: *Work, axis: usize };
            tasks.split(tasks.Pool.shared(), g.size[(axis + 1) % 3] * g.size[(axis + 2) % 3], 1024, Context{ .w = w, .axis = axis }, struct {
                fn part(c: Context, _: usize, from: usize, to: usize) void {
                    const n = c.w.grid.size[c.axis];
                    const r = &c.w.rays[c.axis];
                    for (from..to) |ray| {
                        const own = r.of(ray);
                        if (own.len < 2 or r.lost[ray]) continue;
                        for (own[0 .. own.len - 1], own[1..]) |x, y| {
                            if (!x.enters or y.enters or above(x.at, n) != above(y.at, n)) continue;
                            if (dot(c.w.facing(x), c.w.facing(y)) > -0.7) continue;
                            const at: usize = @intFromFloat(std.math.clamp(@round((x.at + y.at) * 0.5), 1, @as(f32, @floatFromInt(n - 2))));
                            @atomicStore(u8, &c.w.inside[c.w.lineOf(c.axis, ray).at(at)], 1, .monotonic);
                        }
                    }
                }
            }.part);
        }
    }

    /// Hacia dónde mira el triángulo de un cruce.
    fn facing(w: *const Work, h: Hit) V {
        const t = w.triangles[h.triangle];
        const a: V = w.positions[t[0]];
        return m.normalize(m.cross(@as(V, w.positions[t[1]]) - a, @as(V, w.positions[t[2]]) - a));
    }

    /// Donde dos casillas solo se tocan por una esquina la superficie tendría que elegir: se
    /// rellena una más, y otra vez si eso crea otra duda.
    fn settle(w: *Work) Allocator.Error!void {
        const g = &w.grid;
        var again: std.ArrayListUnmanaged([3]u32) = .empty;
        defer again.deinit(memory.a);
        const strides = [3]usize{ 1, g.size[0], g.size[0] * g.size[1] };
        const Check = struct {
            fn at(own: *Work, s: [3]usize, p: [3]usize, list: *std.ArrayListUnmanaged([3]u32)) Allocator.Error!void {
                const i = own.grid.index(p);
                for (0..3) |axis| {
                    const one = (axis + 1) % 3;
                    const two = (axis + 2) % 3;
                    if (p[one] + 1 >= own.grid.size[one] or p[two] + 1 >= own.grid.size[two]) continue;
                    const a = own.inside[i];
                    const b = own.inside[i + s[one]];
                    const c = own.inside[i + s[two]];
                    const d = own.inside[i + s[one] + s[two]];
                    if (a != d or b != c or a == b) continue;
                    var q = p;
                    if (a != 0) q[one] += 1;
                    own.inside[own.grid.index(q)] = 1;
                    try list.append(memory.a, .{ @intCast(q[0]), @intCast(q[1]), @intCast(q[2]) });
                }
            }
        };
        for (0..g.size[2]) |z| for (0..g.size[1]) |y| {
            const row = g.index(.{ 0, y, z });
            const n = g.size[0];
            // Casi todas las filas son iguales que las de al lado.
            const quiet = struct {
                fn same(list: []const u8, a: usize, b: usize, len: usize) bool {
                    return b + len <= list.len and std.mem.eql(u8, list[a..][0..len], list[b..][0..len]);
                }
            }.same;
            if (quiet(w.inside, row, row + strides[1], n) and quiet(w.inside, row, row + strides[2], n)) continue;
            for (0..n) |x| try Check.at(w, strides, .{ x, y, z }, &again);
        };
        while (again.pop()) |p| for (0..8) |k| {
            const q = [3]usize{ p[0] -| (k & 1), p[1] -| (k >> 1 & 1), p[2] -| (k >> 2) };
            try Check.at(w, strides, q, &again);
        };
    }

    /// Dónde corta la malla la arista de la rejilla que sale de `p`, y hacia dónde mira ahí.
    fn cross(w: *const Work, axis: usize, p: [3]usize, enters: bool) ?struct { V, ?V } {
        const one = (axis + 1) % 3;
        const two = (axis + 2) % 3;
        const from: f32 = @floatFromInt(p[axis]);
        var at = V{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]) };
        // El de una pared fina puede quedar en la casilla de al lado.
        var found: ?Hit = null;
        var gap: f32 = 1;
        for (w.rays[axis].of(p[one] + p[two] * w.grid.size[one])) |h| {
            if (h.at < from - 1 or h.enters != enters) continue;
            if (h.at > from + 2) break;
            const own = @max(from - h.at, h.at - from - 1, 0);
            if (own < gap or (own == 0 and found == null)) {
                gap = own;
                found = h;
            }
            if (own == 0) break;
        }
        if (found) |h| {
            at[axis] = h.at;
            return .{ at, w.facing(h) };
        }
        if (w.around == null) return null;
        // Un agujero: se tapa por donde la superficie rodea a medias.
        var q = p;
        q[axis] += 1;
        const here = w.surrounded(p) - 0.5;
        const there = w.surrounded(q) - 0.5;
        at[axis] += if (here * there < 0) here / (here - there) else 0.5;
        return .{ at, null };
    }

    inline fn code(w: *const Work, i: usize) u8 {
        const g = &w.grid;
        const y = g.size[0];
        const z = g.size[0] * g.size[1];
        const s = w.inside;
        return s[i] | s[i + 1] << 1 | s[i + y] << 2 | s[i + y + 1] << 3 |
            s[i + z] << 4 | s[i + z + 1] << 5 | s[i + z + y] << 6 | s[i + z + y + 1] << 7;
    }
};

const Cell = struct { at: u32, first: u32, code: u8 };

/// Una rebanada de la rejilla.
const Slab = struct {
    cells: []Cell = &.{},
    points: []P = &.{},
    faces: [][4]u32 = &.{},
    first: u32 = 0,
};

const Making = struct {
    w: *Work,
    slabs: []Slab,
    sides: ?[][4]u32 = null,

    /// Las casillas por las que pasa la superficie, y sus puntos.
    fn points(raw: *const anyopaque, z: usize) callconv(.c) void {
        const c: *const Making = @ptrCast(@alignCast(raw));
        c.pointsOf(z) catch c.w.failed.store(true, .monotonic);
    }

    fn pointsOf(c: *const Making, z: usize) Allocator.Error!void {
        const w = c.w;
        const g = &w.grid;
        var cells: std.ArrayListUnmanaged(Cell) = .empty;
        var out: std.ArrayListUnmanaged(P) = .empty;
        for (0..g.size[1] - 1) |y| for (0..g.size[0] - 1) |x| {
            const i = g.index(.{ x, y, z });
            const own = w.code(i);
            if (own == 0 or own == 255) continue;
            const split = &parts[own];
            try cells.append(memory.a, .{ .at = @intCast(x + y * g.size[0]), .first = @intCast(out.items.len), .code = own });
            var fits: [4]Fit = @splat(.{});
            for (split.part, 0..) |part, e| {
                if (part == 255) continue;
                const corner = ends(e)[0];
                const p = [3]usize{ x + (corner & 1), y + (corner >> 1 & 1), z + (corner >> 2) };
                const at, const n = w.cross(e / 4, p, own >> @intCast(corner) & 1 == 0) orelse continue;
                fits[part].add(at, n);
            }
            const base = V{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) };
            for (fits[0..split.count]) |*f| {
                if (f.count == 0) f.add(base + splat(0.5), null);
                try out.append(memory.a, g.low + @min(@max(f.solve(), @min(base, f.low)), @max(base + splat(1), f.high)) * splat(g.step));
            }
        };
        c.slabs[z] = .{ .cells = try cells.toOwnedSlice(memory.a), .points = try out.toOwnedSlice(memory.a) };
    }

    /// Una cara por cada arista de la rejilla que cruza la superficie.
    fn faces(raw: *const anyopaque, z: usize) callconv(.c) void {
        const c: *const Making = @ptrCast(@alignCast(raw));
        c.facesOf(z) catch c.w.failed.store(true, .monotonic);
    }

    fn facesOf(c: *const Making, z: usize) Allocator.Error!void {
        const g = &c.w.grid;
        const wide = g.size[0];
        // Esta rebanada y la de debajo, con una casilla por sitio.
        const room = try memory.a.alloc(u32, wide * g.size[1] * 2);
        defer memory.a.free(room);
        const Floor = struct { cells: []const Cell, first: u32 };
        const floors = [2]Floor{
            if (z > 0) .{ .cells = c.slabs[z - 1].cells, .first = c.slabs[z - 1].first } else .{ .cells = &.{}, .first = 0 },
            .{ .cells = c.slabs[z].cells, .first = c.slabs[z].first },
        };
        for (floors, 0..) |f, k| for (f.cells, 0..) |cell, i| {
            room[k * wide * g.size[1] + cell.at] = @intCast(i);
        };
        var out: std.ArrayListUnmanaged([4]u32) = .empty;
        for (floors[1].cells) |cell| {
            // Las tres aristas que salen de su primera esquina son de esta casilla.
            for (0..3) |axis| {
                if (!active(cell.code, axis * 4)) continue;
                const one = (axis + 1) % 3;
                const two = (axis + 2) % 3;
                var face: [4]u32 = undefined;
                for (&face, [4][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |*v, back| {
                    var off = [3]usize{ 0, 0, 0 };
                    off[one] = back[0];
                    off[two] = back[1];
                    const level = 1 - off[2];
                    const at = cell.at - off[0] - off[1] * wide;
                    const near = floors[level].cells[room[level * wide * g.size[1] + at]];
                    const e = axis * 4 + back[0] + back[1] * 2;
                    v.* = floors[level].first + near.first + parts[near.code].part[e];
                }
                if (cell.code & 1 == 0) std.mem.reverse(u32, &face);
                try out.append(memory.a, face);
            }
        }
        c.slabs[z].faces = try out.toOwnedSlice(memory.a);
    }
};

/// El punto que mejor encaja con varios planos.
const Fit = struct {
    sum: V = @splat(0),
    count: f32 = 0,
    square: V = @splat(0),
    mixed: V = @splat(0),
    /// Cada plano, por su normal.
    line: V = @splat(0),
    /// Entre qué sitios están los cruces.
    low: V = @splat(std.math.inf(f32)),
    high: V = @splat(-std.math.inf(f32)),

    fn add(f: *Fit, p: V, normal: ?V) void {
        f.sum += p;
        f.low = @min(f.low, p);
        f.high = @max(f.high, p);
        f.count += 1;
        const n = normal orelse return;
        f.square += n * n;
        f.mixed += n * V{ n[1], n[2], n[0] };
        f.line += n * splat(dot(n, p));
    }

    fn solve(f: *const Fit) V {
        const mean = f.sum * splat(1 / @max(f.count, 1));
        const pull = 0.02 + 0.01 * f.count;
        const a = f.square + splat(pull);
        const xy, const yz, const zx = @as([3]f32, f.mixed);
        const right = f.line - V{
            f.square[0] * mean[0] + xy * mean[1] + zx * mean[2],
            xy * mean[0] + f.square[1] * mean[1] + yz * mean[2],
            zx * mean[0] + yz * mean[1] + f.square[2] * mean[2],
        };
        const c0 = V{ a[1] * a[2] - yz * yz, zx * yz - xy * a[2], xy * yz - zx * a[1] };
        const c1 = V{ c0[1], a[0] * a[2] - zx * zx, xy * zx - a[0] * yz };
        const c2 = V{ c0[2], c1[2], a[0] * a[1] - xy * xy };
        const whole = a[0] * c0[0] + xy * c0[1] + zx * c0[2];
        if (!(whole > 1e-9)) return mean;
        return mean + V{ dot(c0, right), dot(c1, right), dot(c2, right) } / splat(whole);
    }
};

/// Si cada arista se recorre una vez en cada sentido. Cada una suma un número al azar que
/// sale de sus extremos, y lo resta si va al revés: solo si todas se anulan queda cero.
fn isClosed(positions: []const P, triangles: []const [3]u32) bool {
    const Context = struct { positions: []const P, triangles: []const [3]u32, sums: [tasks.most_parts]u64 = @splat(0) };
    var c: Context = .{ .positions = positions, .triangles = triangles };
    tasks.split(tasks.Pool.shared(), triangles.len, 1 << 14, &c, struct {
        fn mixed(x: u64) u64 {
            const y = (x ^ x >> 30) *% 0xBF58476D1CE4E5B9;
            const z = (y ^ y >> 27) *% 0x94D049BB133111EB;
            return z ^ z >> 31;
        }
        fn part(k: *Context, i: usize, from: usize, to: usize) void {
            var sum: u64 = 0;
            for (k.triangles[from..to]) |t| {
                var own: [3]u64 = undefined;
                // Por su sitio: en una costura hay dos vértices en el mismo.
                for (&own, t) |*o, v| {
                    const p: [3]u32 = @bitCast(@as([3]f32, @as(V, k.positions[v]) + splat(0)));
                    o.* = mixed(mixed(@as(u64, p[0]) << 32 | p[1]) +% p[2]);
                }
                for (0..3) |s| {
                    const x = own[s];
                    const y = own[(s + 1) % 3];
                    const both = mixed(@min(x, y) ^ std.math.rotl(u64, @max(x, y), 17));
                    if (x < y) sum +%= both else if (x > y) sum -%= both;
                }
            }
            k.sums[i] = sum;
        }
    }.part);
    var sum: u64 = 0;
    for (c.sums) |x| sum +%= x;
    return sum == 0;
}

/// `cells`: cuántas casillas a lo largo del lado mayor. `uvs`, tres por triángulo o ninguna.
pub fn remesh(a: Allocator, positions: []const P, triangles: []const [3]u32, uvs: []const [3]Uv, cells: u32) Allocator.Error!Result {
    var low: V = splat(std.math.inf(f32));
    var high: V = -low;
    for (triangles) |t| for (t) |v| {
        low = @min(low, @as(V, positions[v]));
        high = @max(high, @as(V, positions[v]));
    };
    const widest = @reduce(.Max, high - low);
    if (triangles.len == 0 or !(widest > 0)) return .{ .positions = &.{}, .corners = &.{} };
    const step = widest / @as(f32, @floatFromInt(std.math.clamp(cells, 4, 2000)));
    var w: Work = .{
        .a = a,
        .positions = positions,
        .triangles = triangles,
        // Ni en un punto ni en medio: las caras rectas no deben caer justo en la rejilla.
        .grid = .{ .low = low - splat(step) * V{ 1.4327, 1.4719, 1.4561 }, .step = step, .size = undefined },
    };
    var total: usize = 1;
    for (&w.grid.size, 0..) |*n, i| {
        n.* = @intFromFloat(@ceil((high[i] - low[i]) / step) + 4);
        total *= n.*;
    }
    if (total > most_points) return .{ .positions = &.{}, .corners = &.{}, .huge = true };
    const pool = tasks.Pool.shared();
    defer for (w.rays) |r| {
        memory.a.free(r.starts);
        memory.a.free(r.lost);
        // Se han quedado menos de los que se pidieron, al principio del mismo trozo.
        memory.a.free(r.hits);
    };
    const Cast = struct {
        fn task(raw: *const anyopaque, axis: usize) callconv(.c) void {
            const own: *Work = @constCast(@ptrCast(@alignCast(raw)));
            own.cast(axis) catch own.failed.store(true, .monotonic);
        }
    };
    if (pool) |p| p.run(3, &w, Cast.task) else for (0..3) |i| Cast.task(&w, i);
    if (w.failed.raw) return error.OutOfMemory;
    w.inside = try memory.a.alloc(u8, total);
    defer memory.a.free(w.inside);
    const whole = isClosed(positions, triangles);
    var shape: ?Shape = null;
    if (whole) {
        w.fill();
    } else {
        shape = try .init(a, positions, triangles);
        w.around = try .of(a, &shape.?);
        w.vote();
    }
    w.keepThin();
    try w.settle();

    const slabs = try a.alloc(Slab, w.grid.size[2] - 1);
    @memset(slabs, .{});
    defer for (slabs) |s| {
        memory.a.free(s.cells);
        memory.a.free(s.points);
        memory.a.free(s.faces);
    };
    const making: Making = .{ .w = &w, .slabs = slabs };
    inline for (.{ Making.points, Making.faces }) |task| {
        if (pool) |p| p.run(slabs.len, &making, task) else for (0..slabs.len) |z| task(&making, z);
        if (w.failed.raw) return error.OutOfMemory;
        var next: u32 = 0;
        if (task == Making.points) for (slabs) |*s| {
            s.first = next;
            next += @intCast(s.points.len);
        };
    }
    var points: usize = 0;
    var faces: usize = 0;
    for (slabs) |s| {
        points += s.points.len;
        faces += s.faces.len;
    }
    var out: Result = .{ .positions = try a.alloc(P, points), .corners = try a.alloc(u32, faces * 4) };
    faces = 0;
    for (slabs) |s| {
        @memcpy(out.positions[s.first..][0..s.points.len], s.points);
        for (s.faces) |f| {
            out.corners[faces..][0..4].* = f;
            faces += 4;
        }
    }
    if (uvs.len == triangles.len and faces > 0) {
        if (shape == null) shape = try .init(a, positions, triangles);
        out.uvs = try carry(a, &shape.?, positions, triangles, uvs, out);
    }
    return out;
}

/// Las UV de la malla nueva, sacadas de la vieja: cada esquina toma las del sitio más cercano.
/// Cuando una cara nueva pisa una costura, ese sitio puede ser del otro lado, y la imagen
/// entera se encogería en ella: se sigue entonces el triángulo que tiene en medio.
fn carry(a: Allocator, s: *const Shape, positions: []const P, triangles: []const [3]u32, uvs: []const [3]Uv, new: Result) Allocator.Error![]Uv {
    // La forma se ha saltado los triángulos sin área y puede haberles dado la vuelta.
    const own = try a.alloc([3]Uv, s.triangles.len);
    var count: usize = 0;
    for (triangles, uvs) |t, u| {
        const p: V = positions[t[0]];
        const area = m.cross(@as(V, positions[t[1]]) - p, @as(V, positions[t[2]]) - p);
        if (!(dot(area, area) > 0)) continue;
        own[count] = if (s.triangles[count][1] == t[1]) u else .{ u[0], u[2], u[1] };
        count += 1;
    }
    const Context = struct {
        s: *const Shape,
        own: []const [3]Uv,
        new: Result,
        near: []Uv,
        out: []Uv,
        reach: f32,

        fn mix(u: [3]Uv, k: V) Uv {
            return .{ u[0][0] * k[0] + u[1][0] * k[1] + u[2][0] * k[2], u[0][1] * k[0] + u[1][1] * k[1] + u[2][1] * k[2] };
        }
        fn corners(c: *const @This(), _: usize, from: usize, to: usize) void {
            for (c.new.positions[from..to], c.near[from..to]) |p, *o| {
                const t = c.s.touch(p, p, c.reach) orelse {
                    o.* = .{ 0, 0 };
                    continue;
                };
                o.* = mix(c.own[t.triangle], t.parts);
            }
        }
        fn faces(c: *const @This(), _: usize, from: usize, to: usize) void {
            for (from..to) |f| {
                const q = c.new.corners[f * 4 ..][0..4];
                var middle = m.zero;
                for (q) |v| middle += @as(V, c.new.positions[v]) * splat(0.25);
                for (c.out[f * 4 ..][0..4], q) |*o, v| o.* = c.near[v];
                const t = c.s.touch(middle, middle, c.reach) orelse continue;
                const at = mix(c.own[t.triangle], t.parts);
                const own_corners = c.s.triangles[t.triangle];
                const base = c.s.points[own_corners[0]];
                const x = c.s.points[own_corners[1]] - base;
                const y = c.s.points[own_corners[2]] - base;
                const n = m.cross(x, y);
                const whole = dot(n, n);
                var along: [4]Uv = undefined;
                var wide: f32 = 0;
                for (&along, q) |*o, v| {
                    const d = @as(V, c.new.positions[v]) - base;
                    const second = dot(m.cross(d, y), n) / whole;
                    const third = dot(m.cross(x, d), n) / whole;
                    o.* = mix(c.own[t.triangle], .{ 1 - second - third, second, third });
                    wide = @max(wide, @abs(o[0] - at[0]), @abs(o[1] - at[1]));
                }
                for (c.out[f * 4 ..][0..4], along) |*o, other| {
                    if (@abs(o[0] - other[0]) > wide * 1.5 or @abs(o[1] - other[1]) > wide * 1.5) o.* = other;
                }
            }
        }
    };
    const c: Context = .{
        .s = s,
        .own = own,
        .new = new,
        .near = try a.alloc(Uv, new.positions.len),
        .out = try a.alloc(Uv, new.corners.len),
        .reach = m.length(s.high - s.low) * 2,
    };
    const pool = tasks.Pool.shared();
    tasks.split(pool, new.positions.len, 256, &c, Context.corners);
    tasks.split(pool, new.corners.len / 4, 256, &c, Context.faces);
    return c.out;
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const Body = struct {
    positions: std.ArrayListUnmanaged(P) = .empty,
    triangles: std.ArrayListUnmanaged([3]u32) = .empty,

    /// Un cubo de lado `size` girado alrededor de `turn`.
    fn cube(b: *Body, a: Allocator, center: V, size: f32, turn: V) !void {
        const first: u32 = @intCast(b.positions.items.len);
        const angle = @sqrt(dot(turn, turn));
        const axis = m.normalize(turn);
        for (0..8) |i| {
            const p = (V{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) } - splat(0.5)) * splat(size);
            const q = p * splat(@cos(angle)) + m.cross(axis, p) * splat(@sin(angle)) + axis * splat(dot(axis, p) * (1 - @cos(angle)));
            try b.positions.append(a, q + center);
        }
        for ([6][4]u32{ .{ 4, 5, 7, 6 }, .{ 1, 0, 2, 3 }, .{ 5, 1, 3, 7 }, .{ 0, 4, 6, 2 }, .{ 6, 7, 3, 2 }, .{ 0, 1, 5, 4 } }) |f| {
            try b.triangles.append(a, .{ first + f[0], first + f[1], first + f[2] });
            try b.triangles.append(a, .{ first + f[0], first + f[2], first + f[3] });
        }
    }
};

fn volume(r: Result) f64 {
    var sum: f64 = 0;
    for (0..r.corners.len / 4) |f| {
        const q = r.corners[f * 4 ..][0..4];
        for ([2][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }) |t| {
            sum += dot(@as(V, r.positions[q[t[0]]]), m.cross(@as(V, r.positions[q[t[1]]]), @as(V, r.positions[q[t[2]]]))) / 6;
        }
    }
    return sum;
}

fn closed(a: Allocator, r: Result) !void {
    var sides: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    for (0..r.corners.len / 4) |f| {
        const q = r.corners[f * 4 ..][0..4];
        for (0..4) |k| {
            const was = try sides.getOrPut(a, .{ q[k], q[(k + 1) % 4] });
            try testing.expect(!was.found_existing);
        }
    }
    var it = sides.keyIterator();
    while (it.next()) |s| try testing.expect(sides.contains(.{ s[1], s[0] }));
}

test "un cubo conserva sus aristas, aunque esté girado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]V{ .{ 0, 0, 0 }, .{ 0.3, 0.5, 0.2 }, .{ 1, -0.4, 2 } }) |turn| {
        var b: Body = .{};
        try b.cube(a, .{ 5, -3, 1 }, 2, turn);
        const r = try remesh(a, b.positions.items, b.triangles.items, &.{}, 40);
        try closed(a, r);
        try testing.expectApproxEqAbs(8, volume(r), 0.02);
        // Cada esquina del cubo tiene un punto encima.
        for (b.positions.items) |p| {
            var near: f32 = 10;
            for (r.positions) |q| near = @min(near, m.length(@as(V, p) - @as(V, q)));
            try testing.expect(near < 0.03);
        }
    }
}

test "cientos de montones de cubos se funden en superficies cerradas" {
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..300) |_| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var b: Body = .{};
        const count = r.intRangeAtMost(usize, 1, 12);
        var all: f64 = 0;
        var largest: f64 = 0;
        for (0..count) |_| {
            const size = 0.3 + r.float(f32);
            try b.cube(a, V{ r.float(f32), r.float(f32), r.float(f32) } * splat(2), size, V{ r.float(f32), r.float(f32), r.float(f32) } * splat(3));
            all += size * size * size;
            largest = @max(largest, size * size * size);
        }
        const done = try remesh(a, b.positions.items, b.triangles.items, &.{}, r.intRangeAtMost(u32, 16, 40));
        try closed(a, done);
        const own = volume(done);
        try testing.expect(own > largest * 0.9 and own < all * 1.1);
    }
}

test "los agujeros se tapan y lo que no vale no rompe nada" {
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for (0..300) |round| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var b: Body = .{};
        try b.cube(a, splat(0), 1, .{ 0.1, 0.2, 0.3 });
        if (round % 2 == 0) b.triangles.items.len -= 1 else {
            for (b.positions.items) |*p| for (p) |*x| {
                x.* = if (r.boolean()) 0 else r.float(f32) * ([_]f32{ 1, 1e30, 1e-30 })[round % 3];
            };
        }
        const done = try remesh(a, b.positions.items, b.triangles.items, &.{}, r.intRangeAtMost(u32, 0, 30));
        try closed(a, done);
        // Le falta medio lado: se tapa casi recto.
        if (round % 2 == 0 and done.positions.len > 2000) try testing.expectApproxEqAbs(0.95, volume(done), 0.07);
    }
}

test "un tubo sin tapas sale cerrado, y una superficie suelta no da nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Body = .{};
    for (0..48) |i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.tau / 48;
        try b.positions.append(a, .{ @cos(angle), -2, @sin(angle) });
        try b.positions.append(a, .{ @cos(angle), 2, @sin(angle) });
        const x: u32 = @intCast(i * 2);
        const y: u32 = @intCast((i * 2 + 2) % 96);
        try b.triangles.append(a, .{ x, x + 1, y });
        try b.triangles.append(a, .{ y, x + 1, y + 1 });
    }
    const r = try remesh(a, b.positions.items, b.triangles.items, &.{}, 50);
    try closed(a, r);
    // La tapa se hunde un poco: por el centro la rodea menos que por el borde.
    const own = volume(r);
    try testing.expect(own > 10.5 and own < 12.7);
    const flat = try remesh(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0.3 } }, &.{.{ 0, 1, 2 }}, &.{}, 30);
    try testing.expectEqual(0, flat.corners.len);
}

test "una pared más fina que una casilla no se pierde" {
    for ([_]V{ .{ 0, 0, 0 }, .{ 0, 0, 0.35 }, .{ 0.3, 0.5, 0.2 }, .{ 0.8, 0, 0.6 } }) |turn| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var b: Body = .{};
        try b.cube(a, splat(0), 1, splat(0));
        // Una placa de 1 x 0,01 x 1: con 30 casillas cada una mide 0,033 o más.
        const angle = m.length(turn);
        const axis = m.normalize(turn);
        for (b.positions.items) |*p| {
            const q = @as(V, p.*) * V{ 1, 0.01, 1 };
            p.* = q * splat(@cos(angle)) + m.cross(axis, q) * splat(@sin(angle)) + axis * splat(dot(axis, q) * (1 - @cos(angle)));
        }
        const r = try remesh(a, b.positions.items, b.triangles.items, &.{}, 30);
        try closed(a, r);
        // Torcida en los tres ejes la pared va a escalones, y engorda algo al rellenarlos.
        const own = volume(r);
        try testing.expect(own > 0.009 and own < 0.016);
    }
}

test "las UV pasan a la malla nueva, también por encima de una costura" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Un cilindro: U da la vuelta entera, y V va de abajo arriba.
    var b: Body = .{};
    var uvs: std.ArrayListUnmanaged([3]Uv) = .empty;
    const n = 64;
    for (0..n) |i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.tau / n;
        try b.positions.append(a, .{ @cos(angle), -1, @sin(angle) });
        try b.positions.append(a, .{ @cos(angle), 1, @sin(angle) });
        const x: u32 = @intCast(i * 2);
        const y: u32 = @intCast((i * 2 + 2) % (n * 2));
        const u = @as(f32, @floatFromInt(i)) / n;
        const w = @as(f32, @floatFromInt(i + 1)) / n;
        try b.triangles.append(a, .{ x, x + 1, y });
        try uvs.append(a, .{ .{ u, 0 }, .{ u, 1 }, .{ w, 0 } });
        try b.triangles.append(a, .{ y, x + 1, y + 1 });
        try uvs.append(a, .{ .{ w, 0 }, .{ u, 1 }, .{ w, 1 } });
    }
    const r = try remesh(a, b.positions.items, b.triangles.items, uvs.items, 24);
    try testing.expectEqual(r.corners.len, r.uvs.len);
    var checked: usize = 0;
    for (r.corners, r.uvs, 0..) |v, uv, i| {
        const p = r.positions[v];
        // Las tapas son nuevas: no tienen de dónde sacarlas.
        if (@abs(p[1]) > 0.85) continue;
        const u = std.math.atan2(p[2], p[0]) / std.math.tau;
        try testing.expectApproxEqAbs(0, @abs(uv[0] - u - @round(uv[0] - u)), 0.01);
        try testing.expectApproxEqAbs((p[1] + 1) / 2, uv[1], 0.01);
        // Ninguna cara lleva la imagen entera.
        for (r.uvs[i / 4 * 4 ..][0..4]) |other| try testing.expect(@abs(other[0] - uv[0]) < 0.2);
        checked += 1;
    }
    try testing.expect(checked > 2000);
}
