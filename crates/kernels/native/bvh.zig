//! Construcción del árbol de cajas (BVH) con el que el render busca con qué choca cada
//! rayo.
//!
//! Cada grupo de triángulos se corta por donde menos cuesta recorrerlo después: se
//! reparten en cubetas a lo largo de cada eje y se prueban todos los cortes entre ellas.
//! Los grupos grandes se cortan de uno en uno entre todos los hilos; cuando ya son
//! pequeños, cada hilo termina los suyos. El resultado no depende de cuántos hilos haya.

const std = @import("std");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const nodes_ = @import("nodes.zig");

const Pool = tasks.Pool;
const Node = nodes_.Node;
const Tri4 = nodes_.Tri4;
const width = nodes_.width;
const a = memory.a;
const must = memory.must;

const F4 = @Vector(4, f32);
const P = [3]f32;

/// Cubetas por eje en los grupos grandes; en los pequeños, menos.
const most_bins = 16;
/// Desde este nivel se corta por la mitad exacta: con menos de 2^32 elementos nunca se
/// pasa de `max_depth`.
const sah_depth = nodes_.max_depth - 33;
/// Desde este tamaño merece la pena cortar un grupo entre varios hilos.
const wide_cut = 32_768;
const grain = 8_192;
/// Grupos que termina un solo hilo: como mucho este tamaño, o esta parte del total.
const least_job = 4_096;
const job_share = 64;

inline fn min(x: F4, y: F4) F4 {
    return @select(f32, x < y, x, y);
}
inline fn max(x: F4, y: F4) F4 {
    return @select(f32, x > y, x, y);
}

/// Solo cuentan tres números; el cuarto puede ser cualquier cosa.
const Box = struct {
    lo: F4,
    hi: F4,

    const none: Box = .{ .lo = @splat(std.math.inf(f32)), .hi = @splat(-std.math.inf(f32)) };

    inline fn join(b: Box, lo: F4, hi: F4) Box {
        return .{ .lo = min(b.lo, lo), .hi = max(b.hi, hi) };
    }
    inline fn with(b: Box, o: Box) Box {
        return b.join(o.lo, o.hi);
    }
    inline fn area(b: Box) f32 {
        const d = b.hi - b.lo;
        return if (d[0] < 0) 0 else d[0] * d[1] + d[1] * d[2] + d[2] * d[0];
    }
};

/// Caja de un elemento y su número, juntos para leer siempre memoria seguida.
const Item = struct {
    /// El número va en el cuarto hueco.
    lo: F4,
    hi: F4,

    inline fn init(box: Box, number: u32) Item {
        return .{ .lo = .{ box.lo[0], box.lo[1], box.lo[2], @bitCast(number) }, .hi = .{ box.hi[0], box.hi[1], box.hi[2], 0 } };
    }
    inline fn id(i: Item) u32 {
        return @bitCast(i.lo[3]);
    }
    inline fn center(i: Item) F4 {
        const half: F4 = @splat(0.5);
        // El número, leído como decimal, sería lentísimo de multiplicar.
        const lo = @shuffle(f32, i.lo, i.hi, [4]i32{ 0, 1, 2, -4 });
        return lo * half + i.hi * half;
    }
};

/// Reparto en cubetas de los centros de un grupo, en los tres ejes a la vez.
const Grid = struct {
    low: F4,
    scale: F4,
    last: F4,

    fn init(centers: Box, bins: usize) Grid {
        var g: Grid = .{ .low = centers.lo, .scale = @splat(0), .last = @splat(@floatFromInt(bins - 1)) };
        g.low[3] = 0;
        for (0..3) |k| {
            const scale = @as(f32, @floatFromInt(bins)) / (centers.hi[k] - centers.lo[k]);
            // Sin extensión en este eje, todo cae en la primera.
            if (scale > 0 and scale < std.math.inf(f32)) g.scale[k] = scale;
        }
        return g;
    }
    inline fn at(g: Grid, item: Item) @Vector(4, i32) {
        const x = (item.center() - g.low) * g.scale;
        return @intFromFloat(min(max(x, @splat(0)), g.last));
    }
};

const Bins = struct {
    boxes: [3][most_bins]Box,
    counts: [3][most_bins]u32,

    fn clear(b: *Bins, bins: usize) void {
        for (0..3) |k| {
            @memset(b.boxes[k][0..bins], .none);
            @memset(b.counts[k][0..bins], 0);
        }
    }
    fn fill(b: *Bins, items: []const Item, grid: Grid) void {
        for (items) |item| {
            const at = grid.at(item);
            inline for (0..3) |k| {
                const i: usize = @intCast(at[k]);
                const box = &b.boxes[k][i];
                box.* = box.join(item.lo, item.hi);
                b.counts[k][i] += 1;
            }
        }
    }
    fn add(b: *Bins, o: *const Bins, bins: usize) void {
        for (0..3) |k| for (0..bins) |i| {
            b.boxes[k][i] = b.boxes[k][i].with(o.boxes[k][i]);
            b.counts[k][i] += o.counts[k][i];
        };
    }

    /// El corte más barato, o nada si no hay ninguno que separe algo.
    fn best(b: *const Bins, bins: usize, count: usize, leaf: usize) ?Cut {
        var cut: ?Cut = null;
        var cheapest = std.math.inf(f32);
        for (0..3) |k| {
            var after: [most_bins]Box = undefined;
            var costs: [most_bins]f32 = undefined;
            var box: Box = .none;
            var n: usize = 0;
            var i = bins - 1;
            while (i > 0) : (i -= 1) {
                box = box.with(b.boxes[k][i]);
                n += b.counts[k][i];
                after[i] = box;
                costs[i] = box.area() * packs(n, leaf);
            }
            box = .none;
            n = 0;
            for (1..bins) |j| {
                box = box.with(b.boxes[k][j - 1]);
                n += b.counts[k][j - 1];
                if (n == 0) continue;
                if (n == count) break;
                const cost = box.area() * packs(n, leaf) + costs[j];
                if (cost < cheapest) {
                    cheapest = cost;
                    cut = .{ .axis = @intCast(k), .bin = @intCast(j), .count = n, .left = box, .right = after[j] };
                }
            }
        }
        return cut;
    }
};

/// Lo que cuesta un grupo si se choca con su caja: los paquetes que llenaría.
inline fn packs(n: usize, leaf: usize) f32 {
    return @floatFromInt(@as(i32, @intCast((n + leaf - 1) >> @intCast(@ctz(leaf)))));
}

const Cut = struct {
    axis: u2,
    /// Primera cubeta de la derecha.
    bin: i32,
    /// Elementos a la izquierda.
    count: usize,
    left: Box,
    right: Box,
};

/// Elementos seguidos que forman una rama.
const Group = struct {
    box: Box,
    centers: Box,
    start: usize,
    count: usize,
    depth: usize,
    /// En cuál de las dos copias están.
    side: u1,

    /// Los dos grupos de un corte.
    fn halves(g: Group, count: usize, boxes: [2]Box, centers: [2]Box, side: u1) [2]Group {
        return .{
            .{ .box = boxes[0], .centers = centers[0], .start = g.start, .count = count, .depth = g.depth + 1, .side = side },
            .{ .box = boxes[1], .centers = centers[1], .start = g.start + count, .count = g.count - count, .depth = g.depth + 1, .side = side },
        };
    }
};

const Builder = struct {
    pool: ?*Pool,
    /// Los elementos y, mientras hay grupos grandes, sitio para otra copia.
    sides: [2][]Item,
    /// Elementos por hoja.
    leaf: usize,

    const Lane = struct { bins: Bins, centers: [2]Box, left: usize };

    fn items(b: *const Builder, g: Group) []Item {
        return b.sides[g.side][g.start..][0..g.count];
    }

    /// Corta un grupo dentro de un solo hilo, sin moverlo de sitio.
    noinline fn cut(b: *const Builder, g: Group) [2]Group {
        const list = b.items(g);
        const bins = std.math.clamp(g.count, 4, most_bins);
        if (g.depth < sah_depth) {
            var table: Bins = undefined;
            table.clear(bins);
            const grid: Grid = .init(g.centers, bins);
            table.fill(list, grid);
            if (table.best(bins, g.count, b.leaf)) |c| {
                var centers: [2]Box = @splat(.none);
                var middle: usize = 0;
                for (list) |*place| {
                    const item = place.*;
                    const right = @intFromBool(grid.at(item)[c.axis] >= c.bin);
                    const center = item.center();
                    centers[right] = centers[right].join(center, center);
                    // Se cambia siempre: así el procesador no tiene que adivinar.
                    place.* = list[middle];
                    list[middle] = item;
                    middle += 1 - @as(usize, right);
                }
                return g.halves(c.count, .{ c.left, c.right }, centers, g.side);
            }
        }
        return b.half(g);
    }

    /// Por la mitad, ordenando antes por el eje más largo.
    fn half(b: *const Builder, g: Group) [2]Group {
        const list = b.items(g);
        const size = g.centers.hi - g.centers.lo;
        var axis: usize = if (size[1] > size[0]) 1 else 0;
        if (size[2] > size[axis]) axis = 2;
        if (size[axis] > 0) std.sort.pdq(Item, list, axis, struct {
            /// Como enteros, para que haya un orden incluso si algo no es un número.
            fn key(item: Item, k: usize) i32 {
                const bits: i32 = @bitCast(item.center()[k]);
                return if (bits < 0) bits ^ std.math.maxInt(i32) else bits;
            }
            fn less(k: usize, x: Item, y: Item) bool {
                return key(x, k) < key(y, k);
            }
        }.less);
        const middle = g.count / 2;
        var boxes: [2]Box = @splat(.none);
        var centers: [2]Box = @splat(.none);
        for (list, 0..) |item, i| {
            const right = @intFromBool(i >= middle);
            const center = item.center();
            boxes[right] = boxes[right].join(item.lo, item.hi);
            centers[right] = centers[right].join(center, center);
        }
        return g.halves(middle, boxes, centers, g.side);
    }

    /// Corta un grupo grande entre todos los hilos, pasándolo a la otra copia.
    fn cutWide(b: *const Builder, g: Group) [2]Group {
        if (g.count < wide_cut or g.depth >= sah_depth) return b.cut(g);
        var lanes: [tasks.most_parts]Lane = undefined;
        const Work = struct {
            b: *const Builder,
            lanes: *[tasks.most_parts]Lane,
            g: Group,
            grid: Grid,
            c: Cut = undefined,

            fn count(w: *const @This(), part: usize, from: usize, to: usize) void {
                const bins = &w.lanes[part].bins;
                bins.clear(most_bins);
                bins.fill(w.b.items(w.g)[from..to], w.grid);
            }
            fn move(w: *const @This(), part: usize, from: usize, to: usize) void {
                const lane = &w.lanes[part];
                const out = w.b.sides[w.g.side ^ 1][w.g.start..][0..w.g.count];
                // Lo de la izquierda empieza en `left`; lo de la derecha, tras lo de las
                // partes anteriores que no iba a la izquierda.
                var at: [2]usize = .{ lane.left, w.c.count + from - lane.left };
                var centers: [2]Box = @splat(.none);
                for (w.b.items(w.g)[from..to]) |item| {
                    const right = @intFromBool(w.grid.at(item)[w.c.axis] >= w.c.bin);
                    const center = item.center();
                    centers[right] = centers[right].join(center, center);
                    out[at[right]] = item;
                    at[right] += 1;
                }
                lane.centers = centers;
            }
        };
        var w: Work = .{ .b = b, .lanes = &lanes, .g = g, .grid = .init(g.centers, most_bins) };
        tasks.split(b.pool, g.count, grain, @as(*const Work, &w), Work.count);
        const parts = lanes[0..tasks.parts(g.count, grain)];
        var total = parts[0].bins;
        for (parts[1..]) |*lane| total.add(&lane.bins, most_bins);
        w.c = total.best(most_bins, g.count, b.leaf) orelse return b.half(g);
        var left: usize = 0;
        for (parts) |*lane| {
            lane.left = left;
            for (lane.bins.counts[w.c.axis][0..@intCast(w.c.bin)]) |n| left += n;
        }
        tasks.split(b.pool, g.count, grain, @as(*const Work, &w), Work.move);
        var centers: [2]Box = @splat(.none);
        for (parts) |*lane| for (0..2) |i| {
            centers[i] = centers[i].with(lane.centers[i]);
        };
        return g.halves(w.c.count, .{ w.c.left, w.c.right }, centers, g.side ^ 1);
    }

    /// Los hijos de un nodo: se va cortando el de mayor superficie hasta que son ocho.
    fn open(b: *const Builder, g: Group, out: *[width]Group, comptime one: fn (*const Builder, Group) callconv(.@"inline") [2]Group) []Group {
        out[0] = g;
        var n: usize = 1;
        while (n < width) {
            var widest: ?usize = null;
            var area: f32 = -1;
            for (out[0..n], 0..) |c, i| {
                const own = c.box.area();
                // Una superficie que se desborda puede no ser un número.
                if (c.count > b.leaf and (widest == null or own > area)) {
                    widest = i;
                    area = own;
                }
            }
            const i = widest orelse break;
            const two = one(b, out[i]);
            out[i] = two[0];
            out[n] = two[1];
            n += 1;
        }
        return out[0..n];
    }
    inline fn narrow(b: *const Builder, g: Group) [2]Group {
        return b.cut(g);
    }
    inline fn shared(b: *const Builder, g: Group) [2]Group {
        return b.cutWide(g);
    }
};

/// Grupos de elementos que forman las hojas, en el orden en que los nombran los nodos.
const Leaf = struct { start: u32, count: u32 };

/// Una parte del árbol, con sus nodos y hojas numerados desde 0.
const Branch = struct {
    group: Group,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    leaves: std.ArrayListUnmanaged(Leaf) = .empty,
    /// Número de su primer nodo y su primera hoja en el árbol entero.
    first_node: usize = 0,
    first_leaf: usize = 0,

    fn addLeaf(t: *Branch, g: Group) u32 {
        must(t.leaves.append(a, .{ .start = @intCast(g.start), .count = @intCast(g.count) }));
        return nodes_.leaf_bit | @as(u32, @intCast(t.leaves.items.len - 1));
    }
    fn addNode(t: *Branch, children: []const Group) usize {
        const node = must(t.nodes.addOne(a));
        node.* = .empty;
        for (children, 0..) |c, slot| for (0..3) |k| {
            node.lo[k][slot] = lane(c.box.lo, k);
            node.hi[k][slot] = lane(c.box.hi, k);
        };
        return t.nodes.items.len - 1;
    }
    inline fn lane(v: F4, k: usize) f32 {
        return @as([4]f32, v)[k];
    }

    fn grow(t: *Branch, b: *const Builder, g: Group) u32 {
        var room: [width]Group = undefined;
        const children = b.open(g, &room, Builder.narrow);
        const index = t.addNode(children);
        for (children, 0..) |c, slot| {
            const child = if (c.count <= b.leaf) t.addLeaf(c) else t.grow(b, c);
            t.nodes.items[index].child[slot] = child;
        }
        return @intCast(index);
    }
};

/// Resultado, tal como lo ve Rust.
pub const Tree = extern struct {
    nodes: ?[*]Node,
    node_count: usize,
    packets: ?[*]Tri4,
    packet_count: usize,

    fn nothing() Tree {
        const nodes = must(a.alloc(Node, 1));
        nodes[0] = .empty;
        return .{ .nodes = nodes.ptr, .node_count = 1, .packets = null, .packet_count = 0 };
    }
};

/// De dónde salen los elementos: triángulos de una malla o cajas sueltas.
const Source = union(enum) {
    mesh: struct { positions: []const P, triangles: []const [3]u32 },
    boxes: []const [2]P,

    fn count(s: Source) usize {
        return switch (s) {
            .mesh => |mesh| mesh.triangles.len,
            .boxes => |boxes| boxes.len,
        };
    }
    fn corners(s: Source, t: usize) [3]F4 {
        var out: [3]F4 = undefined;
        for (&out, s.mesh.triangles[t]) |*o, i| o.* = point(s.mesh.positions[i]);
        return out;
    }
    fn point(p: P) F4 {
        return .{ p[0], p[1], p[2], 0 };
    }
    fn valid(s: Source, pool: ?*Pool) bool {
        if (s != .mesh) return true;
        const Look = struct {
            s: Source,
            wrong: std.atomic.Value(bool) = .init(false),
            fn part(c: *@This(), _: usize, from: usize, to: usize) void {
                var top: @Vector(3, u32) = @splat(0);
                for (c.s.mesh.triangles[from..to]) |t| top = @max(top, @as(@Vector(3, u32), t));
                if (from < to and @reduce(.Max, top) >= c.s.mesh.positions.len) c.wrong.store(true, .monotonic);
            }
        };
        var look: Look = .{ .s = s };
        tasks.split(pool, s.count(), grain, &look, Look.part);
        return !look.wrong.load(.monotonic);
    }
};

const Making = struct {
    source: Source,
    b: *Builder,
    /// Cajas del conjunto y de sus centros, por partes.
    whole: [tasks.most_parts][2]Box = undefined,
    branches: []Branch = &.{},
    nodes: []Node = &.{},
    packets: []Tri4 = &.{},

    /// Cajas de los elementos, y las del conjunto en cada parte.
    fn measure(w: *Making, part: usize, from: usize, to: usize) void {
        var whole: [2]Box = @splat(.none);
        for (w.b.sides[0][from..to], from..) |*item, i| {
            const box: Box = switch (w.source) {
                .mesh => mesh: {
                    const p = w.source.corners(i);
                    break :mesh .{ .lo = min(min(p[0], p[1]), p[2]), .hi = max(max(p[0], p[1]), p[2]) };
                },
                .boxes => |boxes| .{ .lo = Source.point(boxes[i][0]), .hi = Source.point(boxes[i][1]) },
            };
            item.* = .init(box, @intCast(i));
            const center = item.center();
            whole = .{ whole[0].with(box), whole[1].join(center, center) };
        }
        w.whole[part] = whole;
    }

    fn grow(raw: *const anyopaque, i: usize) callconv(.c) void {
        const brisk = tasks.Brisk.begin();
        defer brisk.end();
        const w: *const Making = @ptrCast(@alignCast(raw));
        const t = &w.branches[i];
        const n = t.group.count / w.b.leaf;
        must(t.leaves.ensureTotalCapacity(a, n + n / 2));
        must(t.nodes.ensureTotalCapacity(a, n / 4 + 1));
        _ = t.grow(w.b, t.group);
    }

    /// Copia una rama a su sitio definitivo y llena sus paquetes.
    fn place(raw: *const anyopaque, i: usize) callconv(.c) void {
        const w: *const Making = @ptrCast(@alignCast(raw));
        const t = &w.branches[i];
        for (w.nodes[t.first_node..][0..t.nodes.items.len], t.nodes.items) |*out, node| {
            out.* = node;
            for (&out.child) |*c| {
                if (c.* == nodes_.empty_child) continue;
                if (c.* & nodes_.leaf_bit == 0) {
                    c.* += @intCast(t.first_node);
                } else c.* = nodes_.leaf_bit | w.leaf(t, c.* & ~nodes_.leaf_bit);
            }
        }
        if (w.source == .mesh) for (w.packets[t.first_leaf..][0..t.leaves.items.len], t.leaves.items) |*out, l| {
            out.* = .empty;
            for (w.b.sides[t.group.side][l.start..][0..l.count], 0..) |item, slot| {
                const p = w.source.corners(item.id());
                const sides = .{ p[0], p[1] - p[0], p[2] - p[0] };
                inline for (.{ &out.v0, &out.e1, &out.e2 }, sides) |to, v| {
                    inline for (0..3) |k| to[k][slot] = v[k];
                }
                out.id[slot] = item.id();
            }
        };
        t.nodes.deinit(a);
        t.leaves.deinit(a);
    }
    fn leaf(w: *const Making, t: *const Branch, i: u32) u32 {
        // En un árbol de cajas la hoja es la propia caja.
        if (w.source == .boxes) return w.b.sides[t.group.side][t.leaves.items[i].start].id();
        return @intCast(t.first_leaf + i);
    }
};

/// Uno de los nodos de arriba, mientras se hace.
const Opened = struct {
    b: *const Builder,
    group: Group,
    room: [width]Group = undefined,
    children: []Group = &.{},

    fn one(raw: *const anyopaque, i: usize) callconv(.c) void {
        const brisk = tasks.Brisk.begin();
        defer brisk.end();
        const list: [*]Opened = @constCast(@ptrCast(@alignCast(raw)));
        const o = &list[i];
        o.children = o.b.open(o.group, &o.room, Builder.shared);
    }
};

pub fn build(source: Source, leaf: usize, pool: ?*Pool) Tree {
    // El número de cada elemento, restado como si fuera un decimal, es de los diminutos.
    const brisk = tasks.Brisk.begin();
    defer brisk.end();
    const n = source.count();
    if (n == 0) return .nothing();
    const wide = n >= wide_cut;
    var b: Builder = .{
        .pool = pool,
        .sides = .{ must(a.alloc(Item, n)), if (wide) must(a.alloc(Item, n)) else &.{} },
        .leaf = leaf,
    };
    defer for (b.sides) |side| a.free(side);

    var w: Making = .{ .source = source, .b = &b };
    tasks.split(pool, n, grain, &w, Making.measure);
    var whole: [2]Box = @splat(.none);
    for (w.whole[0..tasks.parts(n, grain)]) |part| for (&whole, part) |*to, from| {
        to.* = to.with(from);
    };
    const all: Group = .{ .box = whole[0], .centers = whole[1], .start = 0, .count = n, .depth = 0, .side = 0 };

    // Primero, los nodos de arriba, por niveles. Las ramas que ya son pequeñas se
    // apuntan, y su hijo guarda de momento cuál es.
    const job = @max(least_job, n / job_share);
    var top: Branch = .{ .group = all };
    var branches: std.ArrayListUnmanaged(Branch) = .empty;
    defer branches.deinit(a);
    var links: std.ArrayListUnmanaged([2]usize) = .empty;
    defer links.deinit(a);
    if (n <= job) {
        must(branches.append(a, .{ .group = all }));
    } else {
        var queue: std.ArrayListUnmanaged(Group) = .empty;
        defer queue.deinit(a);
        must(queue.append(a, all));
        var next: usize = 0;
        // El nodo de cada grupo de la cola tiene su mismo número.
        while (next < queue.items.len) {
            const level = must(a.alloc(Opened, queue.items.len - next));
            defer a.free(level);
            for (level, queue.items[next..]) |*o, g| o.* = .{ .b = &b, .group = g };
            next = queue.items.len;
            each(pool, level.len, level.ptr, Opened.one);
            for (level) |*o| {
                const node = top.addNode(o.children);
                for (o.children, 0..) |c, slot| {
                    const child = &top.nodes.items[node].child[slot];
                    if (c.count > job) {
                        child.* = @intCast(queue.items.len);
                        must(queue.append(a, c));
                    } else {
                        must(links.append(a, .{ node, slot }));
                        must(branches.append(a, .{ .group = c }));
                    }
                }
            }
        }
    }
    if (wide) {
        // Lo que quedó en la segunda copia vuelve, y su memoria se devuelve antes de
        // pedir la del resultado.
        const Back = struct {
            fn one(raw: *const anyopaque, i: usize) callconv(.c) void {
                const m: *const Making = @ptrCast(@alignCast(raw));
                const g = &m.branches[i].group;
                if (g.side == 1) @memcpy(m.b.sides[0][g.start..][0..g.count], m.b.sides[1][g.start..][0..g.count]);
                g.side = 0;
            }
        };
        w.branches = branches.items;
        each(pool, w.branches.len, &w, Back.one);
        a.free(b.sides[1]);
        b.sides[1] = &.{};
    }

    w.branches = branches.items;
    each(pool, w.branches.len, &w, Making.grow);
    var nodes = top.nodes.items.len;
    var leaves: usize = 0;
    for (w.branches) |*t| {
        t.first_node = nodes;
        t.first_leaf = leaves;
        nodes += t.nodes.items.len;
        leaves += t.leaves.items.len;
    }
    w.nodes = must(a.alloc(Node, nodes));
    if (source == .mesh) w.packets = must(a.alloc(Tri4, leaves));
    for (links.items, w.branches[0..links.items.len]) |link, t| top.nodes.items[link[0]].child[link[1]] = @intCast(t.first_node);
    @memcpy(w.nodes[0..top.nodes.items.len], top.nodes.items);
    top.nodes.deinit(a);
    each(pool, w.branches.len, &w, Making.place);
    return .{ .nodes = w.nodes.ptr, .node_count = nodes, .packets = w.packets.ptr, .packet_count = w.packets.len };
}

fn each(pool: ?*Pool, count: usize, w: *const anyopaque, task: tasks.Task) void {
    if (pool) |p| return p.run(count, w, task);
    for (0..count) |i| task(w, i);
}

// ----------------------------------------------------------------- frontera

/// Árbol de una malla. Sin nodos si algún índice no es válido.
export fn edilpir_bvh_mesh(positions: [*]const P, position_count: usize, triangles: [*]const [3]u32, count: usize, pool: ?*Pool, out: *Tree) void {
    const source: Source = .{ .mesh = .{ .positions = positions[0..position_count], .triangles = triangles[0..count] } };
    out.* = if (count < nodes_.leaf_bit and source.valid(pool)) build(source, 4, pool) else .{ .nodes = null, .node_count = 0, .packets = null, .packet_count = 0 };
}

/// Árbol cuyas hojas son directamente los números de las cajas.
export fn edilpir_bvh_boxes(boxes: [*]const [2]P, count: usize, pool: ?*Pool, out: *Tree) void {
    out.* = build(.{ .boxes = boxes[0..count] }, 1, pool);
}

export fn edilpir_bvh_free(tree: *Tree) void {
    free(tree);
}

pub fn free(tree: *Tree) void {
    if (tree.nodes) |p| a.free(p[0..tree.node_count]);
    if (tree.packets) |p| a.free(p[0..tree.packet_count]);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

/// Comprueba el árbol entero: cada elemento está en una sola hoja, cada caja contiene
/// lo que hay debajo y no hay demasiados niveles.
fn check(source: Source, tree: Tree, seen: []u8, index: u32, depth: usize) !Box {
    try testing.expect(depth < nodes_.max_depth);
    const node = &tree.nodes.?[index];
    var whole: Box = .none;
    for (node.child, 0..) |c, slot| {
        if (c == nodes_.empty_child) continue;
        const box: Box = .{
            .lo = .{ node.lo[0][slot], node.lo[1][slot], node.lo[2][slot], 0 },
            .hi = .{ node.hi[0][slot], node.hi[1][slot], node.hi[2][slot], 0 },
        };
        var inside: Box = .none;
        if (c & nodes_.leaf_bit == 0) {
            inside = try check(source, tree, seen, c, depth + 1);
        } else switch (source) {
            .boxes => |boxes| {
                const i = c & ~nodes_.leaf_bit;
                seen[i] += 1;
                inside = .{ .lo = Source.point(boxes[i][0]), .hi = Source.point(boxes[i][1]) };
            },
            .mesh => {
                const packet = &tree.packets.?[c & ~nodes_.leaf_bit];
                for (0..4) |k| {
                    // Los huecos no tienen lados.
                    if (packet.e1[0][k] == 0 and packet.e1[1][k] == 0 and packet.e1[2][k] == 0) continue;
                    seen[packet.id[k]] += 1;
                    for (source.corners(packet.id[k])) |p| inside = inside.join(p, p);
                }
            },
        }
        for (0..3) |k| {
            try testing.expectEqual(Branch.lane(inside.lo, k), Branch.lane(box.lo, k));
            try testing.expectEqual(Branch.lane(inside.hi, k), Branch.lane(box.hi, k));
        }
        whole = whole.with(inside);
    }
    return whole;
}

fn verify(source: Source, tree: Tree) !void {
    const seen = try testing.allocator.alloc(u8, source.count());
    defer testing.allocator.free(seen);
    @memset(seen, 0);
    _ = try check(source, tree, seen, 0, 0);
    for (seen) |n| try testing.expectEqual(1, n);
}

test "las hojas contienen cada caja una vez, también en los repartos más difíciles" {
    var boxes: [5000][2]P = undefined;
    for ([_]usize{ 1, 2, 9, 250, 5000 }) |n| for (0..4) |kind| {
        for (boxes[0..n], 0..) |*box, i| {
            const k: i32 = @intCast(i % 250);
            const p: P = switch (kind) {
                0 => .{ 1, 1, 1 },
                1 => .{ std.math.ldexp(@as(f32, 1), k - 125), 0, 0 },
                // Tan lejos que las superficies se desbordan.
                2 => .{ if (i % 2 == 0) -3e38 else 3e38, @floatFromInt(i), 0 },
                else => .{ std.math.floatMax(f32) * (if (i % 3 == 0) @as(f32, -1) else 1), 3e38, -3e38 },
            };
            box.* = .{ p, p };
        }
        const source: Source = .{ .boxes = boxes[0..n] };
        var tree = build(source, 1, null);
        defer edilpir_bvh_free(&tree);
        try verify(source, tree);
    };
    var none = build(.{ .boxes = &.{} }, 1, null);
    defer edilpir_bvh_free(&none);
    try testing.expectEqual(1, none.node_count);
}

test "el árbol de una malla es correcto e igual con cualquier número de hilos" {
    const count = 40_000;
    const positions = try testing.allocator.alloc(P, count * 3);
    defer testing.allocator.free(positions);
    const triangles = try testing.allocator.alloc([3]u32, count);
    defer testing.allocator.free(triangles);
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    for (triangles, 0..) |*t, i| {
        const c: P = .{ r.floatNorm(f32), r.float(f32), r.float(f32) };
        const size: f32 = if (i % 50 == 0) 0.5 else 0.01;
        for (t, 0..) |*corner, k| {
            corner.* = @intCast(i * 3 + k);
            for (&positions[corner.*], c) |*v, x| v.* = x + size * (0.1 + r.float(f32));
        }
    }
    for ([_]usize{ 1, 4, 5, 3000, count }) |n| {
        const source: Source = .{ .mesh = .{ .positions = positions, .triangles = triangles[0..n] } };
        var tree = build(source, 4, null);
        defer edilpir_bvh_free(&tree);
        try verify(source, tree);
        for ([_]usize{ 1, 5 }) |threads| {
            const pool = Pool.open(threads);
            defer pool.close();
            var other = build(source, 4, pool);
            defer edilpir_bvh_free(&other);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(tree.nodes.?[0..tree.node_count]), std.mem.sliceAsBytes(other.nodes.?[0..other.node_count]));
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(tree.packets.?[0..tree.packet_count]), std.mem.sliceAsBytes(other.packets.?[0..other.packet_count]));
        }
    }
    triangles[9][1] = @intCast(positions.len);
    var wrong: Tree = undefined;
    edilpir_bvh_mesh(positions.ptr, positions.len, triangles.ptr, 10, null, &wrong);
    try testing.expectEqual(null, wrong.nodes);
}
