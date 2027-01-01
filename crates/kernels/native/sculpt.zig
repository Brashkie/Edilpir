//! Escultura: pinceles y detalle que se crea bajo ellos.
//!
//! La malla son triángulos siempre seguidos, sin huecos, más una lista enlazada
//! de esquinas por vértice. Con eso se puede partir, unir y girar una arista
//! tocando solo sus vecinos.

const std = @import("std");
const m = @import("math.zig");
const Buffer = @import("buffer.zig").Buffer;
const Stroke = @import("stroke.zig").Stroke;

const V = m.V;
const P = m.P;
const Uv = [2]f32;
const splat = m.splat;
const dot = m.dot;
const cross = m.cross;
const normalize = m.normalize;
const Error = error{OutOfMemory};

const none = std.math.maxInt(u32);

/// Zona en la que se ajusta el tamaño de los triángulos.
const Detail = struct {
    center: V,
    radius: f32,
    /// Longitud que se busca para las aristas.
    length: f32,
    /// Si además se unen las que son mucho más cortas.
    join: bool,
    /// Triángulos a partir de los que ya no se añaden más.
    limit: usize,
};

const Shown = extern struct {
    positions: [*]P,
    vertex_count: usize,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    uvs: ?[*]const [3]Uv,
};

inline fn after(corner: u32) u32 {
    return if (corner % 3 == 2) corner - 2 else corner + 1;
}

/// Vértices o triángulos seguidos que comparten caja.
const block = 256;

/// Una caja por bloque, para no recorrer la malla entera al buscar en una zona.
/// Vale para cualquier orden, pero solo ahorra si lo seguido está cerca, que es
/// lo habitual en una malla.
const Boxes = struct {
    low: Buffer(P) = .{},
    high: Buffer(P) = .{},
    /// La caja ya no corresponde a lo que contiene.
    stale: Buffer(bool) = .{},

    fn free(b: *Boxes) void {
        b.low.free();
        b.high.free();
        b.stale.free();
    }
    /// Con sitio para `count` elementos. Los bloques nuevos están por calcular.
    fn fit(b: *Boxes, count: usize) Error!void {
        const blocks = (count + block - 1) / block;
        const old = b.stale.items.len;
        if (blocks == old) return;
        try b.low.reserve(blocks);
        try b.high.reserve(blocks);
        try b.stale.resize(blocks);
        b.low.resize(blocks) catch unreachable;
        b.high.resize(blocks) catch unreachable;
        if (blocks > old) @memset(b.stale.items[old..], true);
    }
    inline fn touch(b: *Boxes, i: usize) void {
        b.stale.items[i / block] = true;
    }
    inline fn put(b: *Boxes, i: usize, low: V, high: V) void {
        b.low.items[i] = low;
        b.high.items[i] = high;
        b.stale.items[i] = false;
    }
    inline fn near(b: *const Boxes, i: usize, center: V, radius: f32) bool {
        const gap = @max(@max(@as(V, b.low.items[i]) - center, center - @as(V, b.high.items[i])), splat(0));
        return dot(gap, gap) < radius * radius;
    }
};

pub const Clay = struct {
    positions: Buffer(P) = .{},
    triangles: Buffer([3]u32) = .{},
    /// Vacío si la malla no tiene.
    uvs: Buffer([3]Uv) = .{},
    /// Primera esquina de cada vértice; una esquina es `triángulo * 3 + lado`.
    first: Buffer(u32) = .{},
    /// La siguiente esquina del mismo vértice.
    next: Buffer(u32) = .{},

    triangle_boxes: Boxes = .{},
    vertex_boxes: Boxes = .{},

    stroke: Stroke = .{},

    // Memoria de trabajo.
    chosen: Buffer(u32) = .{},
    moved: Buffer(P) = .{},
    stack: Buffer(u32) = .{},
    area: Buffer(u32) = .{},
    edge: Buffer(u32) = .{},
    dead_triangles: Buffer(u32) = .{},
    dead_vertices: Buffer(u32) = .{},

    /// De 1 en el centro a 0 en el borde, sin escalón en ninguno de los dos.
    pub inline fn weight(d2: f32, radius: f32) f32 {
        const x = 1.0 - d2 / (radius * radius);
        return if (x > 0) x * x else 0;
    }

    fn free(s: *Clay) void {
        inline for (std.meta.fields(Clay)) |f| @field(s, f.name).free();
    }

    inline fn vertex(s: *const Clay, corner: u32) u32 {
        return s.triangles.items[corner / 3][corner % 3];
    }
    pub inline fn at(s: *const Clay, v: u32) V {
        return s.positions.items[v];
    }
    inline fn uv(s: *const Clay, corner: u32) Uv {
        return s.uvs.items[corner / 3][corner % 3];
    }
    inline fn mapped(s: *const Clay) bool {
        return s.uvs.items.len > 0;
    }

    inline fn attach(s: *Clay, corner: u32) void {
        const start = &s.first.items[s.vertex(corner)];
        s.next.items[corner] = start.*;
        start.* = corner;
        s.triangle_boxes.touch(corner / 3);
    }
    fn detach(s: *Clay, corner: u32) void {
        var link = &s.first.items[s.vertex(corner)];
        while (link.* != corner) link = &s.next.items[link.*];
        link.* = s.next.items[corner];
    }
    inline fn give(s: *Clay, corner: u32, v: u32) void {
        s.detach(corner);
        s.triangles.items[corner / 3][corner % 3] = v;
        s.attach(corner);
    }

    fn fan(s: *const Clay, v: u32) Fan {
        return .{ .clay = s, .corner = s.first.items[v] };
    }
    const Fan = struct {
        clay: *const Clay,
        corner: u32,
        inline fn next(f: *Fan) ?u32 {
            if (f.corner == none) return null;
            defer f.corner = f.clay.next.items[f.corner];
            return f.corner;
        }
    };
    fn valence(s: *const Clay, v: u32) usize {
        var count: usize = 0;
        var corners = s.fan(v);
        while (corners.next()) |_| count += 1;
        return count;
    }

    fn load(s: *Clay, positions: []const P, triangles: []const [3]u32, uvs: ?[*]const [3]Uv) Error!void {
        try s.positions.resize(positions.len);
        @memcpy(s.positions.items, positions);
        try s.triangles.resize(triangles.len);
        @memcpy(s.triangles.items, triangles);
        if (uvs) |own| {
            try s.uvs.resize(triangles.len);
            @memcpy(s.uvs.items, own[0..triangles.len]);
        }
        try s.first.resize(positions.len);
        @memset(s.first.items, none);
        try s.next.resize(triangles.len * 3);
        try s.triangle_boxes.fit(triangles.len);
        try s.vertex_boxes.fit(positions.len);
        // Al revés, para que cada vértice recorra sus triángulos en orden.
        var corner: u32 = @intCast(triangles.len * 3);
        while (corner > 0) {
            corner -= 1;
            s.attach(corner);
        }
    }

    pub inline fn move(s: *Clay, v: u32, to: V) void {
        s.positions.items[v] = to;
        s.vertex_boxes.touch(v);
        var corners = s.fan(v);
        while (corners.next()) |c| s.triangle_boxes.touch(c / 3);
    }

    /// Rehace las cajas de los bloques que han cambiado.
    fn refresh(s: *Clay) void {
        const huge = splat(std.math.floatMax(f32));
        for (s.triangle_boxes.stale.items, 0..) |stale, i| {
            if (!stale) continue;
            var low = huge;
            var high = -huge;
            const all = s.triangles.items;
            for (all[i * block .. @min((i + 1) * block, all.len)]) |t| for (t) |v| {
                low = @min(low, s.at(v));
                high = @max(high, s.at(v));
            };
            s.triangle_boxes.put(i, low, high);
        }
        for (s.vertex_boxes.stale.items, 0..) |stale, i| {
            if (!stale) continue;
            var low = huge;
            var high = -huge;
            const all = s.positions.items;
            for (all[i * block .. @min((i + 1) * block, all.len)]) |p| {
                low = @min(low, @as(V, p));
                high = @max(high, @as(V, p));
            }
            s.vertex_boxes.put(i, low, high);
        }
    }

    /// Deja en `chosen` los vértices a menos de `radius`.
    fn gather(s: *Clay, center: V, radius: f32) Error!void {
        s.refresh();
        s.chosen.clear();
        const all = s.positions.items;
        for (0..s.vertex_boxes.stale.items.len) |i| {
            if (!s.vertex_boxes.near(i, center, radius)) continue;
            // Uno más: se escribe antes de saber si cuenta.
            var count = s.chosen.items.len;
            try s.chosen.reserve(count + block + 1);
            for (all[i * block .. @min((i + 1) * block, all.len)], i * block..) |p, v| {
                const d = @as(V, p) - center;
                s.chosen.room[count] = @intCast(v);
                count += @intFromBool(dot(d, d) < radius * radius);
            }
            s.chosen.items = s.chosen.room[0..count];
        }
    }

    /// Primer triángulo que toca un rayo, o cuántos hay si no toca ninguno.
    pub fn pick(s: *Clay, o: V, d: V, distance: *f32) usize {
        s.refresh();
        const all = s.triangles.items;
        // Sin ceros: 0 por infinito no es un número.
        const tiny = splat(1e-30);
        const inverse = splat(1) / @select(f32, @abs(d) > tiny, d, tiny);
        var best: f32 = std.math.floatMax(f32);
        var found = all.len;
        for (s.triangle_boxes.low.items, s.triangle_boxes.high.items, 0..) |low, high, i| {
            const a = (@as(V, low) - o) * inverse;
            const b = (@as(V, high) - o) * inverse;
            const enter = @max(@reduce(.Max, @min(a, b)), 0);
            const leave = @reduce(.Min, @max(a, b));
            // Con algo de margen: una cara puede estar justo en el borde.
            if (enter > @min(leave * 1.00001 + 1e-6, best)) continue;
            for (all[i * block .. @min((i + 1) * block, all.len)], i * block..) |t, number| {
                const p0 = s.at(t[0]);
                const e1 = s.at(t[1]) - p0;
                const e2 = s.at(t[2]) - p0;
                const from = o - p0;
                const p = cross(d, e2);
                const inv = 1.0 / dot(e1, p);
                const u = dot(from, p) * inv;
                const q = cross(from, e1);
                const v = dot(d, q) * inv;
                const reach = dot(e2, q) * inv;
                if (u >= 0 and v >= 0 and u + v <= 1 and reach > 0 and reach < best) {
                    best = reach;
                    found = number;
                }
            }
        }
        distance.* = best;
        return found;
    }

    fn normalOf(s: *const Clay, t: u32) V {
        const a, const b, const c = s.triangles.items[t];
        return cross(s.at(b) - s.at(a), s.at(c) - s.at(a));
    }

    fn vertexNormal(s: *const Clay, v: u32) V {
        var sum = splat(0);
        var corners = s.fan(v);
        while (corners.next()) |c| sum += s.normalOf(c / 3);
        return normalize(sum);
    }

    /// Vecinos de un vértice y en cuántos triángulos aparece cada uno: en una
    /// superficie cerrada, dos.
    const Ring = struct {
        list: [48]u32 = undefined,
        times: [48]u8 = undefined,
        used: usize = 0,
        full: bool = false,

        fn init(s: *const Clay, v: u32) Ring {
            var r: Ring = .{};
            var corners = s.fan(v);
            while (corners.next()) |c| for (s.triangles.items[c / 3]) |w| {
                if (w == v) continue;
                const i = std.mem.indexOfScalar(u32, r.list[0..r.used], w) orelse blk: {
                    if (r.used == r.list.len) {
                        r.full = true;
                        continue;
                    }
                    r.list[r.used] = w;
                    r.times[r.used] = 0;
                    r.used += 1;
                    break :blk r.used - 1;
                };
                r.times[i] +|= 1;
            };
            return r;
        }
        fn closed(r: *const Ring) bool {
            return !r.full and std.mem.allEqual(u8, r.times[0..r.used], 2);
        }
    };

    /// Media de los vecinos. En un borde abierto solo cuentan los del borde, para
    /// que no se encoja.
    fn neighborMean(s: *const Clay, v: u32) V {
        const r = Ring.init(s, v);
        const open = !r.full and std.mem.indexOfScalar(u8, r.times[0..r.used], 1) != null;
        var sum = splat(0);
        var total: f32 = 0;
        for (r.list[0..r.used], r.times[0..r.used]) |w, n| {
            if (open and n != 1) continue;
            sum += s.at(w);
            total += 1;
        }
        return if (total > 0) sum * splat(1.0 / total) else s.at(v);
    }

    /// Una pincelada.
    pub const Dab = struct {
        center: V,
        radius: f32,
        /// Hacia dónde mira la superficie bajo el pincel, con longitud 1.
        normal: V,
        /// Con signo: negativa hunde en vez de inflar.
        strength: f32,
        kind: enum { inflate, smooth, flatten, pinch, layer, crease, scrape, twist },
    };

    /// Devuelve cuántos vértices ha movido.
    pub fn apply(s: *Clay, brush: *const Dab) Error!usize {
        const center: V = brush.center;
        const normal: V = brush.normal;
        try s.gather(center, brush.radius);
        const chosen = s.chosen.items;
        const count = chosen.len;
        try s.moved.resize(count);

        // Plano medio de la zona, para aplanar y para poner capas encima.
        var middle = splat(0);
        var total: f32 = 0;
        if (brush.kind == .flatten or brush.kind == .layer or brush.kind == .scrape) {
            for (chosen) |v| {
                const d = s.at(v) - center;
                const w = weight(dot(d, d), brush.radius);
                middle += d * splat(w);
                total += w;
            }
            middle = center + middle * splat(1.0 / @max(total, 1e-20));
        }

        // Se calcula todo antes de mover nada: el orden no debe influir.
        for (chosen, s.moved.items) |v, *out| {
            const p = s.at(v);
            const d = p - center;
            const w = weight(dot(d, d), brush.radius) * brush.strength;
            out.* = switch (brush.kind) {
                .inflate => blk: {
                    const own = s.vertexNormal(v);
                    // La otra cara de algo delgado no se toca.
                    const same: f32 = if (dot(own, normal) > 0) 1 else 0;
                    break :blk p + own * splat(w * brush.radius * same);
                },
                .smooth => p + (s.neighborMean(v) - p) * splat(w),
                .flatten => p - normal * splat(dot(p - middle, normal) * w),
                // Solo lo que sobresale o, al revés, solo lo que falta.
                .scrape => blk: {
                    const high = dot(p - middle, normal);
                    break :blk if ((high > 0) == (w > 0)) p - normal * splat(high * @min(@abs(w), 1)) else p;
                },
                // Gira alrededor de la normal, más cuanto más al centro.
                .twist => center + d * splat(@cos(w)) + cross(normal, d) * splat(@sin(w)) + normal * splat(dot(normal, d) * (1 - @cos(w))),
                .pinch => p - (d - normal * splat(dot(d, normal))) * splat(w),
                // Rellena hasta una altura sobre el plano medio, y no más.
                .layer => blk: {
                    const own = s.vertexNormal(v);
                    if (!(dot(own, normal) > 0)) break :blk p;
                    const high = dot(p - middle, normal) - brush.strength * brush.radius * 0.5;
                    const lack = if (brush.strength > 0) @min(high, 0) else @max(high, 0);
                    break :blk p - normal * splat(lack * @min(@abs(w), 1));
                },
                // Junta y hunde a la vez.
                .crease => blk: {
                    const own = s.vertexNormal(v);
                    const same: f32 = if (dot(own, normal) > 0) 1 else 0;
                    const beside = d - normal * splat(dot(d, normal));
                    break :blk p - (beside * splat(@abs(w)) + normal * splat(w * brush.radius * 0.6)) * splat(same);
                },
            };
        }
        var changed: usize = 0;
        for (chosen, s.moved.items) |v, p| {
            changed += @intFromBool(!std.meta.eql(p, s.positions.items[v]));
            s.move(v, p);
        }
        return changed;
    }

    /// Suma `delta` a lo que está cerca del centro.
    pub fn grab(s: *Clay, center: V, radius: f32, delta: V) void {
        s.gather(center, radius) catch return;
        for (s.chosen.items) |v| {
            const d = s.at(v) - center;
            s.move(v, s.at(v) + delta * splat(weight(dot(d, d), radius)));
        }
    }

    /// Ajusta el tamaño de los triángulos de una zona. Devuelve cuántos cambios ha hecho;
    /// si falta memoria se queda a medias, pero con una malla correcta.
    pub fn refine(s: *Clay, zone: *const Detail) usize {
        const before = s.triangles.items.len;
        return s.adjust(zone) catch @max(s.triangles.items.len -% before, 1);
    }

    // -------------------------------------------------------------- detalle

    inline fn square(s: *const Clay, a: u32, b: u32) f32 {
        const d = s.at(a) - s.at(b);
        return dot(d, d);
    }

    /// Esquina en la que empieza el lado más largo de un triángulo, y su longitud
    /// al cuadrado.
    fn longest(s: *const Clay, t: u32) struct { u32, f32 } {
        const a, const b, const c = s.triangles.items[t];
        const ab = s.square(a, b);
        const bc = s.square(b, c);
        const ca = s.square(c, a);
        if (ab >= bc and ab >= ca) return .{ t * 3, ab };
        return if (bc >= ca) .{ t * 3 + 1, bc } else .{ t * 3 + 2, ca };
    }

    /// Deja en `edge`, por cada triángulo con el lado a-b, la esquina en la que
    /// ese lado empieza.
    fn findEdge(s: *Clay, a: u32, b: u32) Error!void {
        s.edge.clear();
        var corners = s.fan(a);
        while (corners.next()) |c| {
            const start = if (s.vertex(after(c)) == b) c else blk: {
                const before = after(after(c));
                if (s.vertex(before) != b) continue;
                break :blk before;
            };
            // Un triángulo con un vértice repetido saldría dos veces.
            for (s.edge.items) |e| {
                if (e / 3 == start / 3) break;
            } else try s.edge.push(start);
        }
    }

    /// Si algún punto del triángulo está a menos de `radius` de `center`.
    fn near(s: *const Clay, t: u32, center: V, radius: f32) bool {
        const a, const b, const c = s.triangles.items[t];
        const pa = s.at(a) - center;
        const pb = s.at(b) - center;
        const pc = s.at(c) - center;
        const gap = @max(@max(@min(pa, pb, pc), -@max(pa, pb, pc)), splat(0));
        const limit = radius * radius;
        if (!(dot(gap, gap) < limit)) return false;
        if (@min(dot(pa, pa), dot(pb, pb), dot(pc, pc)) < limit) return true;
        const n = cross(pb - pa, pc - pa);
        const inside = dot(cross(pa, pb), n) >= 0 and dot(cross(pb, pc), n) >= 0 and dot(cross(pc, pa), n) >= 0;
        const distance = dot(pa, n);
        if (inside and distance * distance < limit * dot(n, n)) return true;
        for ([3][2]V{ .{ pa, pb }, .{ pb, pc }, .{ pc, pa } }) |ends| {
            const d = ends[1] - ends[0];
            const t_ = @min(@max(-dot(ends[0], d) / dot(d, d), 0), 1);
            const p = ends[0] + d * splat(t_);
            if (dot(p, p) < limit) return true;
        }
        return false;
    }

    /// Parte por la mitad el lado que hay en `edge`, en todos sus triángulos. Las
    /// mitades nuevas quedan al final de la lista.
    fn split(s: *Clay) Error!void {
        const edge = s.edge.items;
        // Todo lo que puede fallar va antes de tocar nada.
        const old = s.triangles.items.len;
        const count = old + edge.len;
        try s.positions.reserve(s.positions.items.len + 1);
        try s.first.reserve(s.first.items.len + 1);
        try s.triangles.reserve(count);
        try s.next.reserve(count * 3);
        if (s.mapped()) try s.uvs.reserve(count);
        try s.triangle_boxes.fit(count);
        try s.vertex_boxes.fit(s.positions.items.len + 1);

        const middle: u32 = @intCast(s.positions.items.len);
        const a = s.vertex(edge[0]);
        const b = s.vertex(after(edge[0]));
        s.positions.push((s.at(a) + s.at(b)) * splat(0.5)) catch unreachable;
        s.vertex_boxes.touch(middle);
        s.first.push(none) catch unreachable;
        s.triangles.resize(count) catch unreachable;
        s.next.resize(count * 3) catch unreachable;
        const with_uvs = s.mapped();
        if (with_uvs) s.uvs.resize(count) catch unreachable;
        for (edge, old..) |start, new| {
            const end = after(start);
            const apex = after(end);
            s.triangles.items[new] = .{ middle, s.vertex(end), s.vertex(apex) };
            if (with_uvs) {
                const from = s.uv(start);
                const to = s.uv(end);
                const half = Uv{ (from[0] + to[0]) * 0.5, (from[1] + to[1]) * 0.5 };
                s.uvs.items[new] = .{ half, to, s.uv(apex) };
                s.uvs.items[end / 3][end % 3] = half;
            }
            s.give(end, middle);
            for (0..3) |k| s.attach(@intCast(new * 3 + k));
        }
    }

    /// Parte los triángulos de la zona hasta que ningún lado pase de `most`. Se
    /// corta siempre por un lado que sea el más largo de todos los triángulos que
    /// lo tienen: así no salen astillas y la malla se va abriendo hacia fuera.
    fn divide(s: *Clay, zone: *const Detail, most: f32) Error!usize {
        const center: V = zone.center;
        s.stack.clear();
        try s.stack.reserve(s.area.items.len);
        for (s.area.items) |t| try s.stack.push(t);
        var splits: usize = 0;
        while (s.stack.items.len > 0) {
            var t = s.stack.items[s.stack.items.len - 1];
            s.stack.items.len -= 1;
            var corner, var length = s.longest(t);
            if (!(length > most * most) or !s.near(t, center, zone.radius)) continue;
            if (s.triangles.items.len >= zone.limit or s.positions.items.len + 1 >= none / 8) break;
            const asked = t;
            search: while (true) {
                try s.findEdge(s.vertex(corner), s.vertex(after(corner)));
                for (s.edge.items) |e| {
                    const other, const reach = s.longest(e / 3);
                    if (reach > length) {
                        t = e / 3;
                        corner = other;
                        length = reach;
                        continue :search;
                    }
                }
                break;
            }
            const old = s.triangles.items.len;
            try s.stack.reserve(s.stack.items.len + s.edge.items.len * 2 + 1);
            try s.area.reserve(s.area.items.len + s.edge.items.len * 2);
            try s.split();
            splits += 1;
            try s.stack.push(asked);
            for (s.edge.items, old..) |e, new| {
                for ([2]u32{ e / 3, @intCast(new) }) |half| {
                    try s.stack.push(half);
                    try s.area.push(half);
                }
            }
        }
        return splits;
    }

    /// Si todas las esquinas de un vértice tienen las mismas UV.
    fn seamless(s: *const Clay, v: u32) bool {
        if (!s.mapped()) return true;
        var corners = s.fan(v);
        const own = s.uv(corners.next() orelse return true);
        while (corners.next()) |c| {
            if (!std.meta.eql(s.uv(c), own)) return false;
        }
        return true;
    }

    /// Si al llevar `v` a `to` sus triángulos siguen mirando hacia donde miraban.
    /// Los que también tienen `gone` van a desaparecer.
    fn mayMove(s: *const Clay, v: u32, gone: u32, to: V, most: f32) bool {
        var corners = s.fan(v);
        while (corners.next()) |c| {
            const p = s.vertex(after(c));
            const q = s.vertex(after(after(c)));
            if (p == gone or q == gone) continue;
            const now = cross(s.at(p) - s.at(v), s.at(q) - s.at(v));
            const new = cross(s.at(p) - to, s.at(q) - to);
            if (!(dot(now, new) > 0.5 * m.length(now) * m.length(new))) return false;
            const d = s.at(p) - to;
            if (!(dot(d, d) < most * most)) return false;
        }
        return true;
    }

    /// Une el lado que empieza en `corner`, si la superficie no cambia de forma
    /// ni se rompen sus bordes o sus costuras.
    fn collapse(s: *Clay, corner: u32, most: f32) Error!bool {
        var a = s.vertex(corner);
        var b = s.vertex(after(corner));
        if (a == b) return false;
        try s.findEdge(a, b);
        if (s.edge.items.len != 2) return false;
        const pair = [2]u32{ s.edge.items[0], s.edge.items[1] };
        var ring_a = Ring.init(s, a);
        var ring_b = Ring.init(s, b);
        var free_a = ring_a.closed() and s.seamless(a);
        var free_b = ring_b.closed() and s.seamless(b);
        if (!free_b) {
            std.mem.swap(u32, &a, &b);
            std.mem.swap(Ring, &ring_a, &ring_b);
            std.mem.swap(bool, &free_a, &free_b);
        }
        if (!free_b or ring_a.full) return false;
        // Solo pueden compartir los dos vértices de enfrente.
        var shared: usize = 0;
        for (ring_b.list[0..ring_b.used]) |w| {
            shared += @intFromBool(std.mem.indexOfScalar(u32, ring_a.list[0..ring_a.used], w) != null);
        }
        if (shared != 2) return false;
        const c = s.vertex(after(after(pair[0])));
        const d = s.vertex(after(after(pair[1])));
        if (c == d or s.valence(c) <= 3 or s.valence(d) <= 3) return false;
        const to = if (free_a) (s.at(a) + s.at(b)) * splat(0.5) else s.at(a);
        if (!s.mayMove(b, a, to, most) or (free_a and !s.mayMove(a, b, to, most))) return false;
        var kept: Uv = undefined;
        if (s.mapped()) {
            const here = [2]Uv{ s.uvAt(pair[0], a), s.uvAt(pair[1], a) };
            if (!std.meta.eql(here[0], here[1])) return false;
            const there = s.uvAt(pair[0], b);
            kept = if (free_a) .{ (here[0][0] + there[0]) * 0.5, (here[0][1] + there[1]) * 0.5 } else here[0];
        }
        try s.dead_triangles.reserve(s.dead_triangles.items.len + 2);
        try s.dead_vertices.reserve(s.dead_vertices.items.len + 1);

        for (pair) |e| {
            const t = e / 3;
            for (0..3) |k| s.detach(@intCast(t * 3 + k));
            s.triangles.items[t] = @splat(none);
            s.dead_triangles.push(t) catch unreachable;
        }
        while (s.first.items[b] != none) {
            const own = s.first.items[b];
            s.give(own, a);
            if (s.mapped()) s.uvs.items[own / 3][own % 3] = kept;
        }
        if (free_a and s.mapped()) {
            var corners = s.fan(a);
            while (corners.next()) |own| s.uvs.items[own / 3][own % 3] = kept;
        }
        s.move(a, to);
        s.dead_vertices.push(b) catch unreachable;
        return true;
    }

    fn uvAt(s: *const Clay, start: u32, v: u32) Uv {
        return s.uv(if (s.vertex(start) == v) start else after(start));
    }

    fn cotangent(p: V, q: V) f32 {
        return dot(p, q) / @max(m.length(cross(p, q)), 1e-30);
    }

    /// Cambia el lado que empieza en `corner` por la otra diagonal, si así los dos
    /// triángulos quedan menos afilados y la forma no cambia.
    fn flip(s: *Clay, corner: u32) Error!bool {
        const a = s.vertex(corner);
        const b = s.vertex(after(corner));
        const apex = after(after(corner));
        const c = s.vertex(apex);
        try s.findEdge(a, b);
        if (s.edge.items.len != 2) return false;
        const other = if (s.edge.items[0] / 3 == corner / 3) s.edge.items[1] else s.edge.items[0];
        if (s.vertex(other) != b) return false; // miran a lados opuestos
        const far = after(after(other));
        const d = s.vertex(far);
        if (c == d or c == a or c == b or d == a or d == b) return false;
        const pa = s.at(a);
        const pb = s.at(b);
        const pc = s.at(c);
        const pd = s.at(d);
        if (!(cotangent(pa - pc, pb - pc) + cotangent(pa - pd, pb - pd) < -0.1)) return false;
        const n0 = cross(pb - pa, pc - pa);
        const n1 = cross(pa - pb, pd - pb);
        if (!(dot(n0, n1) > 0.9 * m.length(n0) * m.length(n1))) return false;
        const sum = n0 + n1;
        if (!(dot(cross(pd - pa, pc - pa), sum) > 0 and dot(cross(pb - pd, pc - pd), sum) > 0)) return false;
        if (s.mapped() and !(std.meta.eql(s.uv(corner), s.uv(after(other))) and
            std.meta.eql(s.uv(after(corner)), s.uv(other)))) return false;
        if (s.valence(a) <= 3 or s.valence(b) <= 3) return false;
        var corners = s.fan(c);
        while (corners.next()) |k| {
            if (s.vertex(after(k)) == d or s.vertex(after(after(k))) == d) return false;
        }
        if (s.mapped()) {
            const uv_c = s.uv(apex);
            s.uvs.items[corner / 3][after(corner) % 3] = s.uv(far);
            s.uvs.items[other / 3][after(other) % 3] = uv_c;
        }
        s.give(after(corner), d);
        s.give(after(other), c);
        return true;
    }

    /// Tapa los huecos de lo que se ha quitado con lo último de cada lista.
    fn compact(s: *Clay) void {
        const down = std.sort.desc(u32);
        std.mem.sort(u32, s.dead_triangles.items, {}, down);
        for (s.dead_triangles.items) |t| {
            const last: u32 = @intCast(s.triangles.items.len - 1);
            if (t != last) {
                for (0..3) |k| s.detach(@intCast(last * 3 + k));
                s.triangles.items[t] = s.triangles.items[last];
                if (s.mapped()) s.uvs.items[t] = s.uvs.items[last];
                for (0..3) |k| s.attach(@intCast(t * 3 + k));
            }
            s.triangles.items.len -= 1;
            s.next.items.len -= 3;
            if (s.uvs.items.len > 0) s.uvs.items.len -= 1;
        }
        s.dead_triangles.clear();
        std.mem.sort(u32, s.dead_vertices.items, {}, down);
        for (s.dead_vertices.items) |v| {
            const last: u32 = @intCast(s.positions.items.len - 1);
            if (v != last) {
                var corners = s.fan(last);
                while (corners.next()) |c| s.triangles.items[c / 3][c % 3] = v;
                s.first.items[v] = s.first.items[last];
                s.move(v, s.at(last));
            }
            s.positions.items.len -= 1;
            s.first.items.len -= 1;
        }
        s.dead_vertices.clear();
        // Al encoger no hace falta memoria.
        s.triangle_boxes.fit(s.triangles.items.len) catch unreachable;
        s.vertex_boxes.fit(s.positions.items.len) catch unreachable;
        if (s.triangles.items.len > 0) s.triangle_boxes.touch(s.triangles.items.len - 1);
        if (s.positions.items.len > 0) s.vertex_boxes.touch(s.positions.items.len - 1);
    }

    fn adjust(s: *Clay, zone: *const Detail) Error!usize {
        const center: V = zone.center;
        // Más corto que esto, la mitad de una arista ya no se distingue de ella.
        const size = @max(@reduce(.Max, @abs(center)), zone.radius);
        const length = @max(zone.length, size * 1e-5);
        if (!(length > 0) or !std.math.isFinite(length) or !(zone.radius > 0)) return 0;
        const most = length * 1.4;
        s.area.clear();
        s.refresh();
        for (0..s.triangle_boxes.stale.items.len) |i| {
            if (!s.triangle_boxes.near(i, center, zone.radius)) continue;
            for (i * block..@min((i + 1) * block, s.triangles.items.len)) |t| {
                if (s.near(@intCast(t), center, zone.radius)) try s.area.push(@intCast(t));
            }
        }
        defer s.compact();
        var changes = try s.divide(zone, most);
        // Lo diminuto se une siempre: no aporta forma y estorba a los pinceles.
        const least = length * @as(f32, if (zone.join) 0.4 else 0.01);
        for (s.area.items) |t| for (0..3) |k| {
            const own = s.triangles.items[t];
            if (own[0] == none) break;
            if (!(s.square(own[k], own[(k + 1) % 3]) < least * least)) continue;
            changes += @intFromBool(try s.collapse(@intCast(t * 3 + k), most));
        };
        for (s.area.items) |t| for (0..3) |k| {
            if (s.triangles.items[t][0] == none) break;
            changes += @intFromBool(try s.flip(@intCast(t * 3 + k)));
        };
        return changes;
    }
};

const page = std.heap.page_allocator;

/// Los índices deben ser válidos. Nulo si no hay memoria.
pub export fn edilpir_clay_create(
    positions: [*]const P,
    vertex_count: usize,
    triangles: [*]const [3]u32,
    triangle_count: usize,
    uvs: ?[*]const [3]Uv,
) ?*Clay {
    const s = page.create(Clay) catch return null;
    s.* = .{};
    s.load(positions[0..vertex_count], triangles[0..triangle_count], uvs) catch {
        edilpir_clay_destroy(s);
        return null;
    };
    return s;
}

pub export fn edilpir_clay_destroy(s: *Clay) void {
    s.free();
    page.destroy(s);
}

/// Vale hasta el siguiente cambio de caras.
export fn edilpir_clay_show(s: *const Clay, out: *Shown) void {
    out.* = .{
        .positions = s.positions.items.ptr,
        .vertex_count = s.positions.items.len,
        .triangles = s.triangles.items.ptr,
        .triangle_count = s.triangles.items.len,
        .uvs = if (s.mapped()) s.uvs.items.ptr else null,
    };
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Comprueba que las listas enlazadas dicen lo mismo que los triángulos y, si
/// la superficie es cerrada, que cada lado está en dos y en sentidos opuestos.
fn check(s: *Clay, closed: bool) !void {
    const triangles = s.triangles.items;
    try testing.expectEqual(triangles.len * 3, s.next.items.len);
    try testing.expectEqual(s.positions.items.len, s.first.items.len);
    if (s.uvs.items.len > 0) try testing.expectEqual(triangles.len, s.uvs.items.len);
    var linked: usize = 0;
    for (0..s.positions.items.len) |v| {
        var corners = s.fan(@intCast(v));
        while (corners.next()) |c| {
            try testing.expectEqual(@as(u32, @intCast(v)), s.vertex(c));
            linked += 1;
            if (!closed) continue;
            const to = s.vertex(after(c));
            var back: usize = 0;
            var ahead: usize = 0;
            var others = s.fan(to);
            while (others.next()) |o| back += @intFromBool(s.vertex(after(o)) == v);
            others = s.fan(@intCast(v));
            while (others.next()) |o| ahead += @intFromBool(s.vertex(after(o)) == to);
            try testing.expect(back == 1 and ahead == 1);
        }
    }
    try testing.expectEqual(triangles.len * 3, linked);
    // Las cajas contienen lo suyo.
    s.refresh();
    try testing.expectEqual((triangles.len + block - 1) / block, s.triangle_boxes.low.items.len);
    try testing.expectEqual((s.positions.items.len + block - 1) / block, s.vertex_boxes.low.items.len);
    for (triangles, 0..) |t, i| for (t) |v| {
        try testing.expect(s.triangle_boxes.near(i / block, s.at(v), 1e-20));
        try testing.expect(s.vertex_boxes.near(v / block, s.at(v), 1e-20));
    };
}

fn volume(s: *const Clay) f32 {
    var sum: f32 = 0;
    for (s.triangles.items) |t| sum += dot(s.at(t[0]), cross(s.at(t[1]), s.at(t[2]))) / 6.0;
    return sum;
}

const box_points = blk: {
    var points: [8]P = undefined;
    for (&points, 0..) |*p, i| p.* = .{
        if (i & 1 == 0) -1 else 1, if (i & 2 == 0) -1 else 1, if (i & 4 == 0) -1 else 1,
    };
    break :blk points;
};
const box_faces = [12][3]u32{
    .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 }, .{ 0, 1, 5 }, .{ 0, 5, 4 },
    .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 },
};

test "ajustar el detalle no cambia la forma ni abre la malla" {
    var uvs: [12][3]Uv = undefined;
    // U sigue a X + Z y V a Y, así que se puede comprobar en cualquier punto.
    for (box_faces, &uvs) |t, *out| for (t, out) |v, *uv| {
        const p = box_points[v];
        uv.* = .{ p[0] + p[2], p[1] };
    };
    const s = edilpir_clay_create(&box_points, 8, &box_faces, 12, &uvs).?;
    defer edilpir_clay_destroy(s);
    var zone: Detail = .{ .center = .{ 0.2, 0.1, 1 }, .radius = 0.4, .length = 0.05, .join = false, .limit = 1 << 20 };
    try testing.expect(s.refine(&zone) > 100);
    try check(s, true);
    try testing.expectApproxEqAbs(@as(f32, 8), volume(s), 1e-3);
    for (s.triangles.items, 0..) |_, t| {
        if (s.near(@intCast(t), zone.center, zone.radius)) try testing.expect(s.longest(@intCast(t))[1] <= 0.0701 * 0.0701);
    }
    // La cara de atrás sigue casi como estaba.
    var back: usize = 0;
    for (s.positions.items) |p| back += @intFromBool(p[2] < -0.5);
    try testing.expect(back < 40);
    const fine = s.triangles.items.len;
    zone.radius = 1.5;
    zone.length = 0.6;
    _ = s.refine(&zone);
    try testing.expect(s.triangles.items.len > fine * 9 / 10);
    zone.join = true;
    for (0..8) |_| _ = s.refine(&zone);
    try check(s, true);
    try testing.expect(s.triangles.items.len < fine / 4);
    try testing.expectApproxEqAbs(@as(f32, 8), volume(s), 0.4);
    for (s.triangles.items, s.uvs.items) |t, own| for (t, own) |v, uv| {
        const p = s.at(v);
        try testing.expectApproxEqAbs(p[0] + p[2], uv[0], 1e-4);
        try testing.expectApproxEqAbs(p[1], uv[1], 1e-4);
    };
}

test "raspar solo baja lo que sobresale, al revés solo rellena, y torcer gira sin levantar" {
    var random = std.Random.DefaultPrng.init(3);
    for ([_]struct { @FieldType(Clay.Dab, "kind"), f32 }{ .{ .scrape, 0.8 }, .{ .scrape, -0.8 }, .{ .twist, 0.4 } }) |case| {
        const s = edilpir_clay_create(&box_points, 8, &box_faces, 12, null).?;
        defer edilpir_clay_destroy(s);
        _ = s.refine(&.{ .center = .{ 0, 0, 1 }, .radius = 0.8, .length = 0.08, .join = false, .limit = 1 << 20 });
        // Bultos y hoyos en la cara de delante.
        for (0..s.positions.items.len) |v| {
            const p = s.at(@intCast(v));
            if (p[2] > 0.999 and @max(@abs(p[0]), @abs(p[1])) < 0.9) s.move(@intCast(v), p + V{ 0, 0, random.random().float(f32) * 0.1 - 0.05 });
        }
        const old = try testing.allocator.dupe(P, s.positions.items);
        defer testing.allocator.free(old);
        try testing.expect(try s.apply(&.{ .center = .{ 0, 0, 1 }, .radius = 0.7, .normal = .{ 0, 0, 1 }, .strength = case[1], .kind = case[0] }) > 20);
        for (old, s.positions.items) |was, is| {
            const d = @as(V, is) - @as(V, was);
            switch (case[0]) {
                .scrape => try testing.expect(d[2] * case[1] <= 1e-6 and @abs(d[0]) + @abs(d[1]) < 1e-5),
                else => try testing.expectApproxEqAbs(std.math.hypot(was[0], was[1]), std.math.hypot(is[0], is[1]), 1e-4),
            }
            if (case[0] == .twist) try testing.expectApproxEqAbs(0, d[2], 1e-5);
        }
    }
}

test "esculpir al azar deja siempre una malla cerrada y finita" {
    var random = std.Random.DefaultPrng.init(7);
    const rng = random.random();
    for (0..12) |_| {
        const s = edilpir_clay_create(&box_points, 8, &box_faces, 12, null).?;
        defer edilpir_clay_destroy(s);
        for (0..60) |_| {
            const t = s.triangles.items[rng.uintLessThan(usize, s.triangles.items.len)];
            const center: P = s.at(t[0]);
            const normal = s.vertexNormal(t[0]);
            const radius = 0.1 + rng.float(f32) * 0.8;
            const zone: Detail = .{
                .center = center,
                .radius = radius,
                .length = radius * (0.08 + rng.float(f32) * 0.5),
                .join = rng.boolean(),
                .limit = 20000,
            };
            _ = s.refine(&zone);
            // Lo que se señala se encuentra, salvo que haya algo delante.
            const aim = s.triangles.items[rng.uintLessThan(usize, s.triangles.items.len)];
            const to = (s.at(aim[0]) + s.at(aim[1]) + s.at(aim[2])) * splat(1.0 / 3.0);
            const eye: P = to + V{ rng.float(f32) - 0.5, 3, 0 };
            var distance: f32 = 0;
            const toward: P = to - @as(V, eye);
            const hit = s.pick(eye, toward, &distance);
            const flat = @abs(dot(normalize(cross(s.at(aim[1]) - s.at(aim[0]), s.at(aim[2]) - s.at(aim[0]))), normalize(toward))) < 0.01;
            try testing.expect(flat or (hit < s.triangles.items.len and distance < 1.001));
            const kind = rng.uintLessThan(u32, 7);
            if (kind == 6) {
                s.grab(center, radius, .{ rng.float(f32) - 0.5, rng.float(f32) - 0.5, rng.float(f32) - 0.5 });
            } else {
                _ = try s.apply(&.{
                    .center = center,
                    .radius = radius,
                    .normal = normal,
                    .strength = rng.float(f32) * 0.6 - 0.1,
                    .kind = @enumFromInt(kind),
                });
            }
        }
        try check(s, true);
        for (s.positions.items) |p| try testing.expect(m.finite(p));
    }
}
