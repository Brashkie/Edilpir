//! Curvas: una línea que pasa por unos puntos, y la malla que sale de recorrerla como tubo
//! o como cinta, de girarla en un torno o de darle grosor a lo que encierra.

const std = @import("std");
const math = @import("math.zig");
const picture = @import("picture.zig");
const outline = @import("type.zig");
const Letters = @import("letters.zig").Letters;
const knots_of = @import("knots.zig");
const Kind = knots_of.Kind;
const Curve = knots_of.Curve;
const Knot = knots_of.Knot;
const most_knots = knots_of.most_knots;
const Allocator = std.mem.Allocator;
const V = math.V;

const Error = error{ OutOfMemory, Bad };

/// Más vértices no caben en una malla razonable.
const most_vertices = 2_000_000;

/// Sitio de la línea.
const Row = extern struct {
    at: [3]f32,
    width: f32,
    /// Lo recorrido hasta aquí.
    run: f32,
    /// Punto del que se viene.
    knot: u32,
};

const Rows = std.ArrayListUnmanaged(Row);

/// La línea en tramos rectos. Si vuelve al principio, no lo repite.
fn trail(a: Allocator, c: *const Curve, knots: []const Knot) Error!Rows {
    var rows: Rows = .empty;
    if (knots.len < 2 or knots.len > most_knots) return error.Bad;
    const loop = c.loops() and knots.len > 2;
    const spans = if (loop) knots.len else knots.len - 1;
    var low = V{ 1e9, 1e9, 1e9 };
    var high = -low;
    for (knots) |k| {
        low = @min(low, @as(V, k.at));
        high = @max(high, @as(V, k.at));
    }
    const tiny = @max(math.length(high - low) * 1e-6, 1e-9);
    var run: f32 = 0;
    for (0..spans) |i| {
        const from = knots[i];
        const to = knots[(i + 1) % knots.len];
        const chord = math.length(@as(V, to.at) - @as(V, from.at));
        if (chord <= tiny) continue;
        const leave = slope(knots, loop, i, i);
        const arrive = slope(knots, loop, i, i + 1);
        // Entre dos esquinas va recta.
        const steps: usize = if (from.sharp != 0 and to.sharp != 0) 1 else c.steps;
        for (0..steps + @intFromBool(!loop and i + 1 == spans)) |s| {
            const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
            const p: @Vector(4, f32) = if (s == 0) four(from) else if (s == steps) four(to) else at: {
                const t2 = t * t;
                const t3 = t2 * t;
                break :at four(from) * all(2 * t3 - 3 * t2 + 1) + four(to) * all(3 * t2 - 2 * t3) +
                    leave * all((t3 - 2 * t2 + t) * chord) + arrive * all((t3 - t2) * chord);
            };
            const place = V{ p[0], p[1], p[2] };
            if (rows.items.len > 0) {
                const step = math.length(place - @as(V, rows.items[rows.items.len - 1].at));
                if (step <= tiny) continue;
                run += step;
            }
            try rows.append(a, .{ .at = place, .width = @max(p[3], 0), .run = run, .knot = @intCast(i) });
        }
    }
    if (rows.items.len < 2) return error.Bad;
    return rows;
}

fn four(k: Knot) @Vector(4, f32) {
    return .{ k.at[0], k.at[1], k.at[2], k.width };
}

fn all(x: f32) @Vector(4, f32) {
    return @splat(x);
}

/// Cuánto cambia por metro el tramo `span` en uno de sus dos puntos, `i`. En una esquina
/// sigue recto; en lo demás, la media de los tramos vecinos según lo cerca que están.
fn slope(knots: []const Knot, loop: bool, span: usize, i: usize) @Vector(4, f32) {
    const n = knots.len;
    const own = rate(knots[span], knots[(span + 1) % n]);
    if (knots[i % n].sharp != 0) return own[0];
    const start = i == 0 and !loop;
    const end = i + 1 == n and !loop;
    if (start or end) {
        // Los extremos acaban la curva que traen, sin forzarla.
        if (n == 2) return own[0];
        const other = if (start) slope(knots, false, span, 1) else slope(knots, false, span, i - 1);
        return own[0] * all(1.5) - other * all(0.5);
    }
    const before = rate(knots[(i + n - 1) % n], knots[i % n]);
    const after = rate(knots[i % n], knots[(i + 1) % n]);
    const sum = before[1] + after[1];
    if (!(sum > 0)) return own[0];
    return (before[0] * all(after[1]) + after[0] * all(before[1])) / all(sum);
}

/// Cambio por metro de un punto a otro, y los metros.
fn rate(a: Knot, b: Knot) struct { @Vector(4, f32), f32 } {
    const long = math.length(@as(V, b.at) - @as(V, a.at));
    if (!(long > 0)) return .{ all(0), 0 };
    return .{ (four(b) - four(a)) / all(long), long };
}

// -------------------------------------------------------------------- la malla

const Shape = struct {
    a: Allocator,
    positions: std.ArrayListUnmanaged([3]f32) = .empty,
    corners: std.ArrayListUnmanaged(u32) = .empty,
    uvs: std.ArrayListUnmanaged([2]f32) = .empty,
    ends: std.ArrayListUnmanaged(u32) = .empty,
    /// Si las caras salen del revés.
    flip: bool = false,

    fn face(s: *Shape, list: []const u32, uvs: []const [2]f32) Error!void {
        for (0..list.len) |i| {
            const k = if (s.flip) list.len - 1 - i else i;
            try s.corners.append(s.a, list[k]);
            try s.uvs.append(s.a, uvs[k]);
        }
        try s.ends.append(s.a, @intCast(s.corners.items.len));
    }

    /// Une dos filas de `n` puntos, o de uno solo donde se cierran. `u` tiene un valor más
    /// que la fila.
    fn strip(s: *Shape, x: Line, y: Line, n: u32, open: bool, u: []const f32) Error!void {
        for (0..n - @intFromBool(open)) |at| {
            const i: u32 = @intCast(at);
            const j = (i + 1) % n;
            const p, const q = .{ u[i], u[i + 1] };
            if (x.point and y.point) return;
            if (x.point) {
                try s.face(&.{ x.first, y.first + j, y.first + i }, &.{ .{ (p + q) / 2, x.v }, .{ q, y.v }, .{ p, y.v } });
            } else if (y.point) {
                try s.face(&.{ x.first + i, x.first + j, y.first }, &.{ .{ p, x.v }, .{ q, x.v }, .{ (p + q) / 2, y.v } });
            } else {
                try s.face(
                    &.{ x.first + i, x.first + j, y.first + j, y.first + i },
                    &.{ .{ p, x.v }, .{ q, x.v }, .{ q, y.v }, .{ p, y.v } },
                );
            }
        }
    }

    fn line(s: *Shape, point: bool, v: f32) Line {
        return .{ .first = @intCast(s.positions.items.len), .point = point, .v = v };
    }
};

const Line = struct { first: u32, point: bool, v: f32 };

fn unit(v: V) V {
    const n = math.length(v);
    return if (n > 0) v / math.splat(n) else math.zero;
}

/// Lleva un corte por toda la línea, siempre de frente y sin que gire por su cuenta.
fn sweep(s: *Shape, c: *const Curve, rows: []const Row) Error!void {
    const a = s.a;
    const loop = c.loops() and rows.len > 2;
    const tube = c.kind == @intFromEnum(Kind.tube);
    const thin = !tube and c.depth <= 0;
    // El corte: a lo ancho y a lo alto.
    var section: [129][2]f32 = undefined;
    const n: u32 = if (tube) c.sides else if (thin) 2 else 4;
    if (tube) {
        for (0..n) |k| {
            const turn = std.math.tau * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
            section[k] = .{ @cos(turn) * c.radius, @sin(turn) * c.radius };
        }
    } else if (thin) {
        section[0..2].* = .{ .{ c.radius, 0 }, .{ -c.radius, 0 } };
    } else {
        const h = c.depth / 2;
        section[0..4].* = .{ .{ c.radius, h }, .{ -c.radius, h }, .{ -c.radius, -h }, .{ c.radius, -h } };
    }
    if (rows.len * n > most_vertices) return error.Bad;
    // El dibujo se repite a lo largo tanto como a lo ancho, para que no se estire.
    var around: [130]f32 = undefined;
    around[0] = 0;
    for (0..n) |k| {
        const p, const q = .{ section[k], section[(k + 1) % n] };
        around[k + 1] = around[k] + std.math.hypot(q[0] - p[0], q[1] - p[1]);
    }
    const girth = if (thin) around[1] else around[n];
    for (around[0 .. n + 1]) |*u| u.* /= girth;
    const closing = if (loop) math.length(@as(V, rows[0].at) - @as(V, rows[rows.len - 1].at)) else 0;
    const total = rows[rows.len - 1].run + closing;
    const repeats = if (loop) @max(@round(total / girth), 1) else total / girth;

    // Hacia dónde va en cada fila, y hacia dónde queda lo alto del corte.
    const ways = try a.alloc(V, rows.len);
    const highs = try a.alloc(V, rows.len);
    const miters = try a.alloc(V, rows.len);
    for (rows, ways, miters, 0..) |row, *way, *miter, i| {
        const here: V = row.at;
        const after = unit(if (i + 1 < rows.len or loop) @as(V, rows[(i + 1) % rows.len].at) - here else here - @as(V, rows[i - 1].at));
        const before = if (i > 0 or loop) unit(here - @as(V, rows[(i + rows.len - 1) % rows.len].at)) else after;
        const mean = unit(before + after);
        way.* = if (math.length(before + after) > 0.05) mean else after;
        // En una esquina el corte se alarga para no estrecharse, hasta cierto punto.
        const longer = @min(1 / @max(math.dot(way.*, after), 0.01), 2.5) - 1;
        const bend = after - before;
        miter.* = if (math.length(bend) > 1e-4) unit(bend) * math.splat(@sqrt(@max(longer, 0))) else math.zero;
    }
    const up: V = if (@abs(ways[0][1]) < 0.95) .{ 0, 1, 0 } else .{ 0, 0, 1 };
    highs[0] = unit(up - ways[0] * math.splat(math.dot(up, ways[0])));
    for (1..rows.len) |i| highs[i] = carried(highs[i - 1], rows[i - 1], rows[i], ways[i - 1], ways[i]);
    var turn = c.twist * std.math.tau;
    if (loop) {
        // Al volver tiene que coincidir: lo que falte se reparte.
        const back = carried(highs[rows.len - 1], rows[rows.len - 1], rows[0], ways[rows.len - 1], ways[0]);
        turn = @round(c.twist) * std.math.tau -
            std.math.atan2(math.dot(math.cross(highs[0], back), ways[0]), math.dot(highs[0], back));
    }
    const lines = try a.alloc(Line, rows.len);
    for (rows, lines, ways, highs, miters) |row, *l, way, high, miter| {
        const angle = turn * row.run / total;
        const up2 = high * math.splat(@cos(angle)) + math.cross(way, high) * math.splat(@sin(angle));
        const side = math.cross(up2, way);
        l.* = s.line(row.width * c.radius < 1e-6 and !(thin or !tube), repeats * row.run / total);
        if (l.point) {
            try s.positions.append(a, row.at);
            continue;
        }
        const width = @max(row.width, 1e-5);
        for (section[0..n]) |p| {
            var o = side * math.splat(p[0] * width) + up2 * math.splat(if (tube) p[1] * width else p[1]);
            o += miter * math.splat(math.dot(o, miter));
            try s.positions.append(a, @as(V, row.at) + o);
        }
    }
    for (0..rows.len - 1) |i| try s.strip(lines[i], lines[i + 1], n, thin, around[0 .. n + 1]);
    if (loop) {
        var last = lines[0];
        last.v = repeats;
        return s.strip(lines[rows.len - 1], last, n, thin, around[0 .. n + 1]);
    }
    if (thin) return;
    for ([_]Line{ lines[0], lines[rows.len - 1] }, 0..) |l, end| {
        if (l.point) continue;
        var list: [128]u32 = undefined;
        var uvs: [128][2]f32 = undefined;
        for (0..n) |k| {
            const i = if (end == 0) n - 1 - k else k;
            list[k] = l.first + @as(u32, @intCast(i));
            uvs[k] = .{ section[i][0] / c.radius / 2 + 0.5, section[i][1] / c.radius / 2 + 0.5 };
        }
        try s.face(list[0..n], uvs[0..n]);
    }
}

/// Lleva una dirección de una fila a la siguiente con dos reflejos: es el giro más corto.
fn carried(high: V, from: Row, to: Row, way: V, next: V) V {
    const step = @as(V, to.at) - @as(V, from.at);
    const c1 = math.dot(step, step);
    if (!(c1 > 0)) return high;
    const h = high - step * math.splat(2 / c1 * math.dot(step, high));
    const w = way - step * math.splat(2 / c1 * math.dot(step, way));
    const other = next - w;
    const c2 = math.dot(other, other);
    const out = if (c2 > 1e-12) h - other * math.splat(2 / c2 * math.dot(other, h)) else h;
    return unit(out - next * math.splat(math.dot(out, next)));
}

/// Gira la línea alrededor del eje vertical.
fn lathe(s: *Shape, c: *const Curve, rows: []const Row) Error!void {
    const a = s.a;
    const loop = c.loops() and rows.len > 2;
    const whole = c.angle >= 360;
    const n = c.sides + @intFromBool(!whole);
    if (rows.len * n > most_vertices) return error.Bad;
    var area: f64 = 0;
    var wide: f32 = 0;
    for (rows, 0..) |r, i| {
        wide = @max(wide, @abs(r.at[0]));
        if (i + 1 == rows.len and !loop) break;
        const q = rows[(i + 1) % rows.len];
        area += (@as(f64, @abs(r.at[0])) + @abs(q.at[0])) / 2 * (@as(f64, q.at[1]) - r.at[1]);
    }
    if (!(wide > 0)) return error.Bad;
    s.flip = area < 0;
    const u = try a.alloc(f32, n + 1);
    for (u, 0..) |*x, k| x.* = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(c.sides));
    const closing = if (loop) math.length(@as(V, rows[0].at) - @as(V, rows[rows.len - 1].at)) else 0;
    const total = rows[rows.len - 1].run + closing;
    const lines = try a.alloc(Line, rows.len);
    for (rows, lines) |row, *l| {
        const r = @abs(row.at[0]);
        l.* = s.line(r <= wide * 1e-4, row.run / total);
        if (l.point) {
            try s.positions.append(a, .{ 0, row.at[1], 0 });
            continue;
        }
        for (u[0..n]) |k| {
            const turn = k * std.math.degreesToRadians(c.angle);
            try s.positions.append(a, .{ r * @cos(turn), row.at[1], -r * @sin(turn) });
        }
    }
    for (0..rows.len - 1) |i| try s.strip(lines[i], lines[i + 1], n, !whole, u);
    if (loop) {
        var last = lines[0];
        last.v = 1;
        try s.strip(lines[rows.len - 1], last, n, !whole, u);
    }
    // Un trozo de algo macizo lleva tapas por donde se corta.
    if (whole or !(loop or lines[0].point and lines[rows.len - 1].point)) return;
    const list = try a.alloc(u32, rows.len);
    const uvs = try a.alloc([2]f32, rows.len);
    for ([_]u32{ 0, n - 1 }, 0..) |k, end| {
        for (list, uvs, 0..) |*v, *uv, i| {
            const at = if (end == 0) i else rows.len - 1 - i;
            v.* = lines[at].first + if (lines[at].point) 0 else k;
            uv.* = .{ @abs(rows[at].at[0]) / wide, rows[at].at[1] / wide };
        }
        if (list.len > 2) try s.face(list, uvs);
    }
}

const Built = extern struct {
    positions: [*]const [3]f32,
    position_count: usize,
    corners: [*]const u32,
    corner_count: usize,
    ends: [*]const u32,
    end_count: usize,
    /// Uno por esquina de cada cara, o nulo.
    uvs: ?[*]const [2]f32,
};

fn build(a: Allocator, given: *const Curve, knots: []const Knot, out: *Built) Error!void {
    var c = given.clean();
    const rows = (try trail(a, &c, knots)).items;
    if (c.kind == @intFromEnum(Kind.solid)) {
        var trace: outline.Trace = .{ .a = a, .steps = 1 };
        var size: f32 = 0;
        for (rows) |r| size = @max(size, @max(@abs(r.at[0] - rows[0].at[0]), @abs(r.at[1] - rows[0].at[1])));
        if (!(size > 0)) return error.Bad;
        trace.begin(rows[0].at[0..2].*);
        for (rows[1..]) |r| trace.line(undefined, r.at[0..2].*);
        if (trace.failed) return error.OutOfMemory;
        var s: outline.Shape = .{ .a = a };
        const l: Letters = .{ .size = size, .depth = c.depth, .bevel = @min(c.bevel, @min(c.depth * 0.5, size * 0.1)) };
        try s.letter(a, &trace, &l);
        out.* = .{
            .positions = s.positions.items.ptr,
            .position_count = s.positions.items.len,
            .corners = s.corners.items.ptr,
            .corner_count = s.corners.items.len,
            .ends = s.ends.items.ptr,
            .end_count = s.ends.items.len,
            .uvs = null,
        };
        return;
    }
    var s: Shape = .{ .a = a };
    if (c.kind == @intFromEnum(Kind.lathe)) try lathe(&s, &c, rows) else try sweep(&s, &c, rows);
    out.* = .{
        .positions = s.positions.items.ptr,
        .position_count = s.positions.items.len,
        .corners = s.corners.items.ptr,
        .corner_count = s.corners.items.len,
        .ends = s.ends.items.ptr,
        .end_count = s.ends.items.len,
        .uvs = s.uvs.items.ptr,
    };
}

// ------------------------------------------------------------------ entradas

export fn edilpir_curve_clean(c: *Curve) void {
    c.* = c.clean();
}

export fn edilpir_knots_clean(knots: [*]Knot, count: usize) void {
    for (knots[0..count]) |*k| k.* = k.clean();
}

/// La malla de una curva. Nulo si sus puntos no dan para una.
export fn edilpir_curve_build(c: *const Curve, knots: [*]const Knot, count: usize, out: *Built) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    build(own.allocator(), c, knots[0..count], out) catch {
        picture.edilpir_files_release(own);
        return null;
    };
    return own;
}

const Path = extern struct { rows: [*]const Row, count: usize };

/// La línea en tramos rectos. Nulo si no hay.
export fn edilpir_curve_trail(c: *const Curve, knots: [*]const Knot, count: usize, out: *Path) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    const clean = c.clean();
    const rows = trail(own.allocator(), &clean, knots[0..count]) catch {
        picture.edilpir_files_release(own);
        return null;
    };
    out.* = .{ .rows = rows.items.ptr, .count = rows.items.len };
    return own;
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

/// Comprueba que cada lado está en dos caras y en sentidos contrarios, y da el volumen.
fn volume(b: *const Built) !f64 {
    var seen = std.AutoHashMap([2]u32, void).init(testing.allocator);
    defer seen.deinit();
    var sum: f64 = 0;
    var from: usize = 0;
    for (b.ends[0..b.end_count]) |to| {
        const f = b.corners[from..to];
        for (f, 0..) |v, i| {
            try testing.expect(!(try seen.getOrPut(.{ v, f[(i + 1) % f.len] })).found_existing);
        }
        for (1..f.len - 1) |i| {
            const p, const q, const r = .{ b.positions[f[0]], b.positions[f[i]], b.positions[f[i + 1]] };
            sum += math.dot(p, math.cross(q, r)) / 6;
        }
        from = to;
    }
    var it = seen.keyIterator();
    while (it.next()) |k| try testing.expect(seen.contains(.{ k[1], k[0] }));
    return sum;
}

fn knot(x: f32, y: f32, z: f32, sharp: u32) Knot {
    return .{ .at = .{ x, y, z }, .sharp = sharp };
}

test "las curvas dan mallas cerradas con el volumen que toca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Built = undefined;
    // Un tubo recto es un cilindro.
    const straight = [_]Knot{ knot(0, 0, 0, 0), knot(3, 0, 0, 0) };
    try build(a, &.{ .radius = 0.5, .sides = 64 }, &straight, &b);
    try testing.expectApproxEqRel(@as(f64, 3 * 0.25 * std.math.pi), try volume(&b), 0.01);
    // Con esquinas mantiene el ancho: una L de cinta de sección 0.2 × 0.1.
    const corner = [_]Knot{ knot(0, 0, 0, 1), knot(2, 0, 0, 1), knot(2, 0, 2, 1) };
    try build(a, &.{ .kind = 1, .radius = 0.1, .depth = 0.1 }, &corner, &b);
    try testing.expectApproxEqRel(@as(f64, 4 * 0.02), try volume(&b), 0.001);
    // Cerrado en círculo es una rosca, aunque se retuerza.
    var round: [12]Knot = undefined;
    for (&round, 0..) |*k, i| {
        const t = std.math.tau * @as(f32, @floatFromInt(i)) / 12;
        k.* = knot(@cos(t) * 2, 0, @sin(t) * 2, 0);
    }
    for ([_]f32{ 0, 1, 2.4 }) |twist| {
        try build(a, &.{ .closed = 1, .radius = 0.3, .sides = 32, .twist = twist }, &round, &b);
        try testing.expectApproxEqRel(@as(f64, 2 * std.math.pi * std.math.pi * 2 * 0.09), try volume(&b), 0.02);
    }
    // Y como perfil, un disco.
    for (&round) |*k| k.at = .{ k.at[0], k.at[2], 0 };
    try build(a, &.{ .kind = 3, .depth = 0.5 }, &round, &b);
    try testing.expectApproxEqRel(@as(f64, 2 * std.math.pi), try volume(&b), 0.01);
    // Medio círculo en el torno es una esfera, vaya hacia arriba o hacia abajo; y un trozo
    // lleva tapas.
    var half: [9]Knot = undefined;
    for (&half, 0..) |*k, i| {
        const t = std.math.pi * (@as(f32, @floatFromInt(i)) / 8 - 0.5);
        k.* = knot(if (i % 8 == 0) 0 else @cos(t), @sin(t), 0, 0);
    }
    for (0..2) |_| {
        try build(a, &.{ .kind = 2, .sides = 64 }, &half, &b);
        try testing.expectApproxEqRel(@as(f64, 4.0 / 3.0 * std.math.pi), try volume(&b), 0.02);
        try build(a, &.{ .kind = 2, .sides = 32, .angle = 90 }, &half, &b);
        try testing.expectApproxEqRel(@as(f64, std.math.pi / 3.0), try volume(&b), 0.02);
        std.mem.reverse(Knot, &half);
    }
    // En punta por un lado.
    var cone = straight;
    cone[1].width = 0;
    try build(a, &.{ .radius = 0.5, .sides = 64 }, &cone, &b);
    try testing.expectApproxEqRel(@as(f64, 0.25 * std.math.pi), try volume(&b), 0.01);
}

test "cualquier dato da una malla finita o ninguna" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (0..400) |_| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var knots: [9]Knot = undefined;
        const many = r.uintLessThan(usize, knots.len + 1);
        for (&knots) |*k| {
            k.* = .{ .at = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) }, .width = r.floatNorm(f32), .sharp = r.uintLessThan(u32, 3) };
            if (r.uintLessThan(u32, 4) == 0) k.at = knots[0].at;
            if (r.uintLessThan(u32, 6) == 0) k.at[0] = 0;
            k.* = k.clean();
        }
        const c: Curve = .{
            .kind = r.uintLessThan(u32, 5),
            .closed = r.uintLessThan(u32, 2),
            .radius = r.floatNorm(f32),
            .depth = r.floatNorm(f32),
            .bevel = r.floatNorm(f32),
            .twist = r.floatNorm(f32) * 5,
            .angle = r.float(f32) * 500,
            .sides = r.uintLessThan(u32, 20),
            .steps = r.uintLessThan(u32, 20),
        };
        var b: Built = undefined;
        build(arena.allocator(), &c, knots[0..many], &b) catch continue;
        for (b.positions[0..b.position_count]) |p| for (p) |x| try testing.expect(std.math.isFinite(x));
        for (b.corners[0..b.corner_count]) |v| try testing.expect(v < b.position_count);
    }
}
