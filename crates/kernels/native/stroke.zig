//! Trazos sobre una malla: el punto bajo el ratón, las pinceladas a lo largo de su
//! recorrido y lo que hace cada pincel de escultura. El de pesos usa el mismo recorrido.

const std = @import("std");
const m = @import("math.zig");
const Buffer = @import("buffer.zig").Buffer;
const Brush = @import("bars.zig").Brush;
const Camera = @import("view.zig").Camera;
const Clay = @import("sculpt.zig").Clay;

const V = m.V;
const P = m.P;
const F2 = [2]f32;
const splat = m.splat;
const dot = m.dot;
const Error = error{OutOfMemory};

/// Distancia entre pinceladas, en radios.
const spacing = 0.15;
/// Pinceladas de una vez, como mucho.
const most_dabs = 64;
/// Triángulos a partir de los que ya no se añaden más.
const limit = 4_000_000;

/// Desde dónde se mira y dónde está el objeto.
pub const Pen = extern struct {
    camera: Camera,
    /// Tamaño de la vista, en píxeles.
    size: F2,
    to_world: m.Affine,
    to_local: m.Affine,

    /// Lo que mide un píxel a distancia 1.
    fn unit(p: *const Pen) f32 {
        return 2 * p.camera.tan_half_fov / p.size[1];
    }

    /// Desplazamiento en la pantalla, llevado al objeto.
    fn drag(p: *const Pen, d: F2, depth: f32) V {
        const right: V = p.camera.right;
        const up: V = p.camera.up;
        return m.vector(&p.to_local, (right * splat(d[0]) - up * splat(d[1])) * splat(p.unit() * depth));
    }

    /// Recta que sale del ojo por un punto de la vista, en el espacio del objeto.
    fn ray(p: *const Pen, at: F2) [2]V {
        const x = (at[0] - p.size[0] * 0.5) * p.unit();
        const y = (at[1] - p.size[1] * 0.5) * p.unit();
        const way = @as(V, p.camera.forward) + @as(V, p.camera.right) * splat(x) - @as(V, p.camera.up) * splat(y);
        return .{ m.point(&p.to_local, p.camera.eye), m.vector(&p.to_local, way) };
    }

    /// Punto de la malla bajo un punto de la vista.
    fn hit(p: *const Pen, clay: *Clay, at: F2, size: f32) ?Hit {
        const origin, const way = p.ray(at);
        var depth: f32 = 0;
        const t = clay.pick(origin, way, &depth);
        if (t >= clay.triangles.items.len) return null;
        const a, const b, const c = clay.triangles.items[t];
        const w = &p.to_world;
        const volume = @abs(dot(w[0], m.cross(w[1], w[2])));
        const out: Hit = .{
            .center = origin + way * splat(depth),
            .normal = m.normalize(m.cross(clay.at(b) - clay.at(a), clay.at(c) - clay.at(a))),
            .radius = size * p.unit() * depth / std.math.cbrt(volume),
            .depth = depth,
        };
        return if (out.radius > 0 and std.math.isFinite(out.radius) and m.finite(out.center)) out else null;
    }
};

const Hit = struct {
    /// En el espacio del objeto.
    center: V = splat(0),
    normal: V = splat(0),
    radius: f32 = 1,
    /// Distancia a la cámara, en el mundo.
    depth: f32 = 1,
};

/// Hasta dónde ha llegado el pincel, en píxeles.
const Path = extern struct {
    start: F2 = .{ 0, 0 },
    last: F2 = .{ 0, 0 },
    begun: bool = false,

    /// Sitios de las pinceladas desde el último hasta el ratón.
    fn steps(p: *Path, mouse: F2, size: f32, triangles: usize, out: *[most_dabs + 2]F2) []const F2 {
        var count: usize = 0;
        if (!p.begun) {
            p.begun = true;
            p.last = p.start;
            out[0] = p.start;
            count = 1;
        }
        const from = p.last;
        const d = F2{ mouse[0] - from[0], mouse[1] - from[1] };
        const length = std.math.hypot(d[0], d[1]);
        // Buscar el punto bajo el pincel y dar la pincelada cuesta más cuanto mayor es
        // la malla.
        const most: f32 = @floatFromInt(std.math.clamp(4_000_000 / @max(triangles, 1), 4, most_dabs));
        const step = @max(@max(size * spacing, 1), length / most);
        if (!std.math.isFinite(length)) return out[0..count];
        const more: usize = @intFromFloat(@min(length / step + 1e-3, most_dabs));
        for (1..more + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) * step / length;
            p.last = .{ from[0] + d[0] * t, from[1] + d[1] * t };
            out[count] = p.last;
            count += 1;
        }
        return out[0..count];
    }
};

fn mirrored(v: V) V {
    return .{ -v[0], v[1], v[2] };
}

/// Cerca del plano de simetría las dos pinceladas se solapan: se reparten la fuerza para
/// que juntas valgan como una.
fn share(mirror: bool, center: V, radius: f32) f32 {
    if (!mirror) return 1;
    const apart = 2 * center[0] / radius;
    const overlap = @max(1 - apart * apart, 0);
    return 1 / (1 + overlap * overlap);
}

/// El orden es el de los botones (`menus.brushes`).
const Kind = enum(u32) { inflate, smooth, grab, flatten, pinch, layer, crease, scrape, twist, _ };

/// Vértice que se arrastra: dónde estaba, y cuánto le toca de cada lado.
const Held = struct { vertex: u32, from: P, parts: F2 };

/// Trazo en curso. Forma parte de la malla que se esculpe.
pub const Stroke = struct {
    active: bool = false,
    kind: Kind = .inflate,
    /// -1 para hundir o separar.
    sign: f32 = 1,
    path: Path = .{},
    /// Al arrastrar siempre se tira de la misma zona. Con detalle dinámico la zona va con
    /// el ratón, de modo que se puede sacar un cuerno.
    hit: Hit = .{},
    held: Buffer(Held) = .{},
    dynamic: bool = false,
    /// Si la forma ya no es la del principio.
    changed: bool = false,

    pub fn free(s: *Stroke) void {
        s.held.free();
    }

    const Report = extern struct {
        /// Si algo se ha movido.
        moved: bool = false,
        /// Si han cambiado los triángulos.
        reshaped: bool = false,
        /// Si se ha llegado al máximo de triángulos.
        full: bool = false,
    };

    /// Si hay malla bajo el ratón.
    fn start(s: *Stroke, clay: *Clay, pen: *const Pen, brush: *const Brush, at: F2, smooth: bool, down: bool) Error!bool {
        const hit = pen.hit(clay, at, brush.size) orelse return false;
        s.held.clear();
        s.* = .{
            .active = true,
            .kind = if (smooth) .smooth else @enumFromInt(brush.kind),
            .sign = if (down) -1 else 1,
            .path = .{ .start = at },
            .hit = hit,
            .held = s.held,
            .dynamic = brush.dynamic,
        };
        if (s.kind == .grab and !s.dynamic) {
            const part = share(brush.mirror, hit.center, hit.radius);
            for (clay.positions.items, 0..) |p, v| {
                const own = part * near(p, hit.center, hit.radius);
                const other = if (brush.mirror) part * near(p, mirrored(hit.center), hit.radius) else 0;
                if (own > 0 or other > 0) try s.held.push(.{ .vertex = @intCast(v), .from = p, .parts = .{ own, other } });
            }
        }
        return true;
    }

    fn near(p: P, center: V, radius: f32) f32 {
        const d = @as(V, p) - center;
        return Clay.weight(dot(d, d), radius);
    }

    /// Lleva el pincel hasta donde está el ratón.
    fn advance(s: *Stroke, clay: *Clay, pen: *const Pen, brush: *const Brush, mouse: F2) Report {
        var r: Report = .{};
        if (s.kind == .grab) {
            if (std.meta.eql(if (s.path.begun) s.path.last else s.path.start, mouse)) return r;
            const last = s.path.last;
            s.path.last = mouse;
            defer s.path.begun = true;
            const from = if (s.path.begun and s.dynamic) last else s.path.start;
            const pull = pen.drag(.{ mouse[0] - from[0], mouse[1] - from[1] }, s.hit.depth);
            if (!m.finite(pull)) return r;
            if (s.dynamic) {
                s.stretch(clay, brush, pull, &r);
            } else {
                for (s.held.items) |h| {
                    clay.move(h.vertex, @as(V, h.from) + pull * splat(h.parts[0]) + mirrored(pull) * splat(h.parts[1]));
                }
                // Volver al principio es no haber hecho nada.
                s.changed = !std.meta.eql(mouse, s.path.start);
            }
            r.moved = true;
            return r;
        }
        var room: [most_dabs + 2]F2 = undefined;
        for (s.path.steps(mouse, brush.size, clay.triangles.items.len, &room)) |at| {
            const hit = pen.hit(clay, at, brush.size) orelse continue;
            if (s.dynamic) s.refine(clay, brush, hit.center, hit.radius, &r);
            const part = share(brush.mirror, hit.center, hit.radius);
            var count = s.dab(clay, brush, hit, part);
            if (brush.mirror) {
                var other = hit;
                other.center = mirrored(hit.center);
                other.normal = mirrored(hit.normal);
                count += s.dab(clay, brush, other, part);
            }
            r.moved = r.moved or count > 0;
        }
        s.changed = s.changed or r.moved or r.reshaped;
        r.moved = r.moved or r.reshaped;
        return r;
    }

    fn dab(s: *const Stroke, clay: *Clay, brush: *const Brush, hit: Hit, part: f32) usize {
        const strength = brush.strength * part;
        const way: struct { @FieldType(Clay.Dab, "kind"), f32 } = switch (s.kind) {
            .inflate => .{ .inflate, 0.12 * s.sign },
            .smooth => .{ .smooth, 1 },
            .flatten => .{ .flatten, 0.6 },
            .pinch => .{ .pinch, 0.25 * s.sign },
            .layer => .{ .layer, 0.5 * s.sign },
            .crease => .{ .crease, 0.2 * s.sign },
            .scrape => .{ .scrape, 0.8 * s.sign },
            .twist => .{ .twist, 0.3 * s.sign },
            else => return 0,
        };
        return clay.apply(&.{ .center = hit.center, .normal = hit.normal, .radius = hit.radius, .kind = way[0], .strength = way[1] * strength }) catch 0;
    }

    /// Tira de la superficie, que va ganando triángulos según se estira.
    fn stretch(s: *Stroke, clay: *Clay, brush: *const Brush, pull: V, r: *Report) void {
        const radius = s.hit.radius;
        const count = std.math.clamp(@ceil(m.length(pull) / (radius * 0.25)), 1, 64);
        const step = pull * splat(1 / count);
        for (0..@intFromFloat(count)) |_| {
            const center = s.hit.center;
            s.refine(clay, brush, center, radius, r);
            const own = step * splat(share(brush.mirror, center, radius));
            clay.grab(center, radius, own);
            if (brush.mirror) clay.grab(mirrored(center), radius, mirrored(own));
            s.hit.center = center + step;
        }
        s.refine(clay, brush, s.hit.center, radius, r);
        s.changed = true;
    }

    /// Ajusta los triángulos de una zona, y de la simétrica, al detalle pedido.
    fn refine(_: *Stroke, clay: *Clay, brush: *const Brush, center: V, radius: f32, r: *Report) void {
        for ([2]V{ center, mirrored(center) }, 0..) |c, i| {
            if (i == 1 and !brush.mirror) break;
            const changes = clay.refine(&.{
                .center = c,
                .radius = radius,
                .length = radius * brush.detail / brush.size,
                .join = brush.simplify,
                .limit = limit,
            });
            r.reshaped = r.reshaped or changes > 0;
        }
        r.full = r.full or clay.triangles.items.len >= limit;
    }
};

// ------------------------------------------------------------------ frontera

/// Empieza a esculpir si hay malla bajo el ratón.
export fn edilpir_stroke_start(clay: *Clay, pen: *const Pen, brush: *const Brush, at: *const F2, smooth: bool, down: bool) bool {
    return clay.stroke.start(clay, pen, brush, at.*, smooth, down) catch {
        clay.stroke.active = false;
        return false;
    };
}

export fn edilpir_stroke_advance(clay: *Clay, pen: *const Pen, brush: *const Brush, mouse: *const F2, out: *Stroke.Report) void {
    out.* = if (clay.stroke.active) clay.stroke.advance(clay, pen, brush, mouse.*) else .{};
}

/// Devuelve si la forma ha cambiado desde que empezó.
export fn edilpir_stroke_finish(clay: *Clay) bool {
    const s = &clay.stroke;
    defer s.active = false;
    return s.active and s.changed;
}

const Touch = extern struct { center: P, radius: f32, share: f32 };

/// Toques de un pincel que no cambia la malla, desde el último hasta el ratón. En `out`
/// caben `most_dabs + 2`.
export fn edilpir_stroke_touches(clay: *Clay, pen: *const Pen, path: *Path, mouse: *const F2, size: f32, mirror: bool, out: [*]Touch) usize {
    var room: [most_dabs + 2]F2 = undefined;
    var count: usize = 0;
    for (path.steps(mouse.*, size, clay.triangles.items.len, &room)) |at| {
        const hit = pen.hit(clay, at, size) orelse continue;
        out[count] = .{ .center = hit.center, .radius = hit.radius, .share = share(mirror, hit.center, hit.radius) };
        count += 1;
    }
    return count;
}

/// Si el pincel, puesto ahí, tocaría la malla.
export fn edilpir_pen_hits(clay: *Clay, pen: *const Pen, at: *const F2, size: f32) bool {
    return pen.hit(clay, at.*, size) != null;
}

/// Ojo y dirección, en el espacio del objeto, de lo que se ve en un punto de la vista.
export fn edilpir_pen_ray(pen: *const Pen, at: *const F2, origin: *P, way: *P) void {
    const r = pen.ray(at.*);
    origin.* = r[0];
    way.* = r[1];
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;
const sculpt = @import("sculpt.zig");

/// Cuadrícula de 41 × 41 vértices en el plano XY, de -2 a 2, vista de frente.
fn sheet() *Clay {
    const n = 41;
    var positions: [n * n]P = undefined;
    for (&positions, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % n)) * 0.1 - 2, @as(f32, @floatFromInt(i / n)) * 0.1 - 2, 0 };
    var triangles: [(n - 1) * (n - 1) * 2][3]u32 = undefined;
    for (0..(n - 1) * (n - 1)) |i| {
        const a: u32 = @intCast(i / (n - 1) * n + i % (n - 1));
        triangles[2 * i] = .{ a, a + 1, a + n };
        triangles[2 * i + 1] = .{ a + 1, a + n + 1, a + n };
    }
    return sculpt.edilpir_clay_create(&positions, positions.len, &triangles, triangles.len, null).?;
}

const same: m.Affine = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } };
const front: Pen = .{
    .camera = .{ .eye = .{ 0, 0, 5 }, .right = .{ 1, 0, 0 }, .up = .{ 0, 1, 0 }, .forward = .{ 0, 0, -1 }, .tan_half_fov = 0.4, .near = 0.01 },
    // 100 píxeles por unidad.
    .size = .{ 400, 400 },
    .to_world = same,
    .to_local = same,
};
const plain: Brush = .{ .kind = 0, .size = 60, .strength = 0.5, .mirror = false, .dynamic = false, .detail = 10, .simplify = false };

fn draw(kind: Kind, down: bool, brush: Brush, to: F2) !*Clay {
    const clay = sheet();
    var own = brush;
    own.kind = @intFromEnum(kind);
    try testing.expect(edilpir_stroke_start(clay, &front, &own, &.{ 200, 200 }, false, down));
    var r: Stroke.Report = undefined;
    edilpir_stroke_advance(clay, &front, &own, &to, &r);
    return clay;
}

fn heights(clay: *const Clay) F2 {
    var out = F2{ 0, 0 };
    for (clay.positions.items) |p| out = .{ @min(out[0], p[2]), @max(out[1], p[2]) };
    return out;
}

test "cada pincel mueve hacia donde debe" {
    const Case = struct { Kind, bool, F2 };
    for ([_]Case{
        .{ .inflate, false, .{ 0, 1 } }, .{ .inflate, true, .{ -1, 0 } }, .{ .layer, false, .{ 0, 1 } },
        .{ .layer, true, .{ -1, 0 } },   .{ .crease, false, .{ -1, 0 } }, .{ .crease, true, .{ 0, 1 } },
    }) |case| {
        const clay = try draw(case[0], case[1], plain, .{ 260, 200 });
        defer sculpt.edilpir_clay_destroy(clay);
        const h = heights(clay);
        try testing.expect((h[0] < -0.01) == (case[2][0] < 0) and (h[1] > 0.01) == (case[2][1] > 0));
        try testing.expect(edilpir_stroke_finish(clay) and !edilpir_stroke_finish(clay));
    }
    // Alisar algo plano no lo cambia.
    const flat = try draw(.smooth, false, plain, .{ 200, 200 });
    defer sculpt.edilpir_clay_destroy(flat);
    try testing.expect(@abs(heights(flat)[1]) < 1e-6);
}

test "arrastrar lleva el punto con el ratón, y volver lo deja como estaba" {
    var brush = plain;
    for ([_]bool{ false, true }) |mirror| {
        brush.mirror = mirror;
        const clay = try draw(.grab, false, brush, .{ 200, 150 });
        defer sculpt.edilpir_clay_destroy(clay);
        const middle = 20 * 41 + 20;
        try testing.expectApproxEqAbs(0.5, clay.positions.items[middle][1], 1e-3);
        try testing.expectEqual(P{ -2, -2, 0 }, clay.positions.items[0]);
        var r: Stroke.Report = undefined;
        edilpir_stroke_advance(clay, &front, &brush, &.{ 200, 200 }, &r);
        try testing.expect(r.moved and !edilpir_stroke_finish(clay));
        try testing.expectApproxEqAbs(0, clay.positions.items[middle][1], 1e-6);
    }
}

test "el recorrido no deja huecos ni se pasa" {
    var path: Path = .{ .start = .{ 0, 0 } };
    var room: [most_dabs + 2]F2 = undefined;
    try testing.expectEqual(11, path.steps(.{ 90, 0 }, 60, 100, &room).len);
    try testing.expectEqual(0, path.steps(.{ 95, 0 }, 60, 100, &room).len);
    try testing.expectEqual(1, path.steps(.{ 99, 0 }, 60, 100, &room).len);
    try testing.expectEqual(most_dabs, path.steps(.{ 1e6, 1e5 }, 1, 1, &room).len);
    try testing.expectEqual(0, path.steps(.{ std.math.inf(f32), 0 }, 1, 1, &room).len);
}
