//! Peinado a mano: unas guías repartidas por la malla en reposo dicen hacia dónde se
//! inclina el pelo de alrededor y cuánto mide. Los pinceles cambian las guías, y
//! `strands.zig` las sigue. No dependen de cuántos vértices ni cuántos pelos haya.

const std = @import("std");
const m = @import("math.zig");
const hairs = @import("hair.zig");
const strands = @import("strands.zig");
const memory = @import("memory.zig");
const Guide = hairs.Guide;
const V = m.V;
const P = m.P;
const splat = m.splat;
const dot = m.dot;

const page = std.heap.page_allocator;

/// Lo que hay alrededor de un punto.
pub const Around = struct {
    lean: V = m.zero,
    length: f32 = 1,
};

/// Las guías en una rejilla, para encontrar deprisa las cercanas.
pub const Field = struct {
    guides: []const Guide,
    /// Lado de las casillas: lo que alcanza la que más.
    cell: f32 = 0,
    /// Por cajón, dónde empiezan sus guías en `order`. Hay uno más que cajones.
    starts: []u32 = &.{},
    order: []u32 = &.{},

    pub fn open(guides: []const Guide) Field {
        var f: Field = .{ .guides = guides };
        for (guides) |g| f.cell = @max(f.cell, g.reach);
        if (guides.len == 0 or !(f.cell > 0)) return .{ .guides = &.{} };
        const drawers = std.math.ceilPowerOfTwoAssert(usize, guides.len * 2);
        f.starts = memory.must(page.alloc(u32, drawers + 1));
        f.order = memory.must(page.alloc(u32, guides.len));
        @memset(f.starts, 0);
        for (guides) |g| f.starts[f.drawer(f.cellOf(g.at))] += 1;
        var sum: u32 = 0;
        for (f.starts) |*s| {
            sum += s.*;
            s.* = sum;
        }
        var i = guides.len;
        while (i > 0) {
            i -= 1;
            const s = &f.starts[f.drawer(f.cellOf(guides[i].at))];
            s.* -= 1;
            f.order[s.*] = @intCast(i);
        }
        return f;
    }

    pub fn close(f: Field) void {
        if (f.starts.len > 0) page.free(f.starts);
        if (f.order.len > 0) page.free(f.order);
    }

    fn cellOf(f: *const Field, p: V) [3]i32 {
        const q = @floor(p * splat(1 / f.cell));
        // Lejísimos ya no hay casillas distintas; así nunca se desborda.
        return @as(@Vector(3, i32), @intFromFloat(@min(@max(q, splat(-1e9)), splat(1e9))));
    }

    fn drawer(f: *const Field, c: [3]i32) usize {
        var h: u32 = 0;
        for (c) |x| h = (h ^ @as(u32, @bitCast(x))) *% 0x9E3779B1 ^ h >> 15;
        return (h ^ h >> 16) & (f.starts.len - 2);
    }

    /// Lo que dicen entre todas en un punto cuya superficie mira hacia `n`.
    pub fn at(f: *const Field, p: V, n: V) Around {
        if (f.guides.len == 0) return .{};
        const middle = f.cellOf(p);
        var lean = m.zero;
        var length: f32 = 0;
        var sum: f32 = 0;
        for (0..27) |k| {
            const c = [3]i32{
                middle[0] + @as(i32, @intCast(k % 3)) - 1,
                middle[1] + @as(i32, @intCast(k / 3 % 3)) - 1,
                middle[2] + @as(i32, @intCast(k / 9)) - 1,
            };
            const d = f.drawer(c);
            for (f.order[f.starts[d]..f.starts[d + 1]]) |i| {
                const g = &f.guides[i];
                const away = @as(V, g.at) - p;
                const far = dot(away, away) / (g.reach * g.reach);
                // En un cajón puede haber de otras casillas, que ya se miran en la suya.
                if (!(far < 1) or !std.meta.eql(f.cellOf(g.at), c)) continue;
                // Las del otro lado de algo fino no cuentan.
                const facing = 0.3 + dot(@as(V, g.normal), n);
                if (!(facing > 0)) continue;
                const w = (1 - far) * (1 - far) * facing;
                lean += @as(V, g.lean) * splat(w);
                length += g.length * w;
                sum += w;
            }
        }
        if (!(sum > 1e-9)) return .{};
        return .{ .lean = lean * splat(1 / sum), .length = length / sum };
    }
};

fn flat(v: V, n: V) V {
    return v - n * splat(dot(v, n));
}

/// Pone una guía donde nacería cada pelo de un plan, con lo que digan las de antes.
export fn edilpir_comb_plant(positions: [*]const P, triangles: [*]const [3]u32, starts: [*]const u32, count: usize, cell: f32, old: [*]const Guide, old_count: usize, out: [*]Guide) void {
    const field = Field.open(old[0..old_count]);
    defer field.close();
    // La separación media, y de sobra para que siempre haya varias cerca.
    const reach = 2.5 * cell / @sqrt(strands.together);
    for (triangles[0..count], 0..) |t, i| {
        const a: V = positions[t[0]];
        const edges = [2]V{ @as(V, positions[t[1]]) - a, @as(V, positions[t[2]]) - a };
        const n = m.normalize(m.cross(edges[0], edges[1]));
        for (starts[i]..starts[i + 1], 0..) |g, k| {
            const u, const v = strands.within(@intCast(i), @intCast(k));
            const at = a + edges[0] * splat(u) + edges[1] * splat(v);
            const now = field.at(at, n);
            out[g] = (Guide{ .at = at, .normal = n, .lean = flat(now.lean, n), .length = now.length, .reach = reach }).clean();
        }
    }
}

/// En el orden de `menus.combs`; alisar es siempre el último.
const Kind = enum(u32) { comb, cut, grow, lift, smooth, _ };

const Dab = extern struct {
    center: P,
    radius: f32,
    /// Lo que se ha movido el pincel desde el toque anterior.
    way: P,
    /// De 0 a 1.
    amount: f32,
    kind: Kind,
};

/// Da un toque a las guías. Devuelve si ha cambiado alguna.
export fn edilpir_comb_dab(guides: [*]Guide, count: usize, dab: *const Dab) bool {
    const all = guides[0..count];
    if (!(dab.radius > 0)) return false;
    var mean: Around = .{ .length = 0 };
    if (dab.kind == .smooth) {
        var sum: f32 = 0;
        for (all) |*g| {
            const w = weight(g, dab);
            mean.lean += @as(V, g.lean) * splat(w);
            mean.length += g.length * w;
            sum += w;
        }
        if (!(sum > 0)) return false;
        mean = .{ .lean = mean.lean * splat(1 / sum), .length = mean.length / sum };
    }
    var changed = false;
    for (all) |*g| {
        const w = weight(g, dab) * dab.amount;
        if (!(w > 0)) continue;
        const n: V = g.normal;
        var new = g.*;
        switch (dab.kind) {
            .comb => {
                const way = flat(dab.way, n);
                const moved = m.length(way);
                if (!(moved > 0)) continue;
                // Arrastrarlo un radio lo deja casi del todo hacia allí.
                const part = 1 - @exp(-6 * w * moved / dab.radius);
                new.lean = @as(V, g.lean) + (way * splat(tilted / moved) - @as(V, g.lean)) * splat(part);
            },
            .cut => new.length = @max(g.length - 0.3 * w, 0),
            .grow => new.length = g.length + 0.15 * w,
            .lift => new.lean = @as(V, g.lean) * splat(1 - @min(0.5 * w, 1)),
            .smooth => {
                new.lean = @as(V, g.lean) + (flat(mean.lean, n) - @as(V, g.lean)) * splat(@min(w, 1));
                new.length = g.length + (mean.length - g.length) * @min(w, 1);
            },
            _ => return false,
        }
        new = new.clean();
        changed = changed or !std.meta.eql(new, g.*);
        g.* = new;
    }
    return changed;
}

/// Lo que se inclina el pelo peinado del todo, respecto a lo que sale.
const tilted = 3;

fn weight(g: *const Guide, dab: *const Dab) f32 {
    const away = @as(V, g.at) - @as(V, dab.center);
    const far = dot(away, away) / (dab.radius * dab.radius);
    return if (far < 1) (1 - far) * (1 - far) else 0;
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

/// Cuadrado de lado 2 en el suelo con guías cada décima.
fn lawn(out: *[441]Guide) void {
    for (out, 0..) |*g, i| {
        const x = @as(f32, @floatFromInt(i % 21)) / 10 - 1;
        const z = @as(f32, @floatFromInt(i / 21)) / 10 - 1;
        g.* = .{ .at = .{ x, 0, z }, .normal = .{ 0, 1, 0 }, .reach = 0.25 };
    }
}

test "peinar tumba hacia donde se arrastra, cortar acorta y alisar iguala" {
    var all: [441]Guide = undefined;
    lawn(&all);
    var dab: Dab = .{ .center = .{ 0, 0, 0 }, .radius = 0.5, .way = .{ 0.4, 0.3, 0 }, .amount = 1, .kind = .comb };
    for (0..5) |_| try testing.expect(edilpir_comb_dab(&all, all.len, &dab));
    const middle = &all[220];
    try testing.expect(middle.lean[0] > 2.9 and middle.lean[1] == 0 and all[0].lean[0] == 0);
    dab.kind = .cut;
    _ = edilpir_comb_dab(&all, all.len, &dab);
    try testing.expectApproxEqAbs(0.7, middle.length, 1e-5);
    // Lo que se lee entre medias está entre lo que hay a los lados.
    const field = Field.open(&all);
    const near = field.at(.{ 0.03, 0, 0.04 }, .{ 0, 1, 0 });
    try testing.expect(near.lean[0] > 2 and near.lean[0] < 3 and near.length > 0.69 and near.length < 0.85);
    const away = field.at(.{ 0.9, 0, 0.9 }, .{ 0, 1, 0 });
    try testing.expect(away.lean[0] == 0 and away.length == 1);
    // Por debajo, o lejos, no hay ninguna.
    try testing.expectEqual(1, field.at(.{ 0, 0, 0 }, .{ 0, -1, 0 }).length);
    try testing.expectEqual(1, field.at(.{ 9, 0, 0 }, .{ 0, 1, 0 }).length);
    field.close();
    const spread = struct {
        fn of(list: []const Guide) f32 {
            var low: f32 = 9;
            var high: f32 = -9;
            for (list) |g| if (@abs(g.at[0]) + @abs(g.at[2]) < 0.25) {
                low = @min(low, g.lean[0]);
                high = @max(high, g.lean[0]);
            };
            return high - low;
        }
    };
    for (&all, 0..) |*g, i| g.lean[0] = @floatFromInt(i % 3);
    const before = spread.of(&all);
    dab.kind = .smooth;
    for (0..4) |_| _ = edilpir_comb_dab(&all, all.len, &dab);
    try testing.expect(spread.of(&all) < before);
    dab.kind = .lift;
    for (0..60) |_| _ = edilpir_comb_dab(&all, all.len, &dab);
    try testing.expect(before == 2 and @abs(middle.lean[0]) < 1e-3);
}

test "la rejilla encuentra lo mismo que buscando en todas, y con cualquier valor" {
    var random = std.Random.DefaultPrng.init(8);
    const r = random.random();
    for (0..60) |round| {
        var all: [200]Guide = undefined;
        const size: f32 = if (round % 4 == 0) 1e20 else 2;
        for (&all) |*g| {
            g.* = (Guide{
                .at = .{ r.float(f32) * size, r.float(f32), r.float(f32) },
                .normal = m.normalize(.{ r.float(f32) - 0.5, r.float(f32), 0.1 }),
                .lean = .{ r.float(f32), 0, r.float(f32) },
                .length = r.float(f32) * 2,
                .reach = 0.1 + r.float(f32) * 0.4,
            }).clean();
        }
        const field = Field.open(&all);
        defer field.close();
        for (0..40) |_| {
            const p: V = .{ r.float(f32) * size, r.float(f32), r.float(f32) };
            const n: V = .{ 0, 1, 0 };
            var length: f32 = 0;
            var sum: f32 = 0;
            for (&all) |*g| {
                const d = @as(V, g.at) - p;
                const far = dot(d, d) / (g.reach * g.reach);
                const facing = 0.3 + g.normal[1];
                if (!(far < 1) or facing <= 0) continue;
                const w = (1 - far) * (1 - far) * facing;
                length += g.length * w;
                sum += w;
            }
            const got = field.at(p, n);
            try testing.expect(m.finite(got.lean));
            try testing.expectApproxEqAbs(if (sum > 1e-9) length / sum else 1, got.length, 1e-3);
        }
    }
    const nan = std.math.nan(f32);
    const odd = (Guide{ .at = .{ 0, 0, 0 }, .normal = .{ 0, 0, 0 }, .lean = .{ 1e30, nan, 0 }, .length = nan, .reach = -1 }).clean();
    try testing.expect(m.finite(odd.lean) and odd.length == 0 and odd.reach == 0);
    Field.open(&.{odd}).close();
}
