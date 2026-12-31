//! El render por dentro, salvo el trazado: coloca los objetos, reparte las lámparas y la
//! luz del cielo, encarga las baldosas y convierte lo acumulado en imagen.
//!
//! Los núcleos que trazan y filtran llegan en una tabla, porque hay un juego por cada
//! nivel de CPU y esto se compila una sola vez.

const std = @import("std");
const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const bvh = @import("bvh.zig");
const nodes = @import("nodes.zig");
const stage = @import("stage.zig");
const Daylight = @import("daylight.zig").Daylight;
const World = @import("scene.zig").World;
const lenses = @import("lens.zig");
const compose = @import("compose.zig");

const V = m.V;
const P = m.P;
const Instance = stage.Instance;
const Lamp = stage.Lamp;
const Pixel = stage.Pixel;
const Pool = tasks.Pool;
const a = memory.a;
const must = memory.must;
const splat = m.splat;

const tile = 32;
const band = 16;
const max_bounces = 8;
/// Con cristales, porque atravesar uno gasta dos.
const max_glass_bounces = 12;
const filter_passes = 5;
/// Los emisores con más triángulos no se muestrean directamente: solo iluminan cuando un
/// rayo da con ellos.
const max_lamp_triangles = 2_000_000;

/// El filtro guarda sus planos en 32 bits o en 16, según el nivel; solo él los mira.
pub const Table = extern struct {
    trace: *const fn (*const stage.Scene, u32, u32, u32, u32, u32, [*]Pixel) callconv(.c) void,
    prepare: *const fn ([*]const Pixel, [*]f32, [*]f32, i32, i32, i32, i32, f32) callconv(.c) void,
    filter: *const fn ([*]const f32, [*]const f32, [*]f32, i32, i32, i32, i32, i32, i32, f32) callconv(.c) void,
    resolve: *const fn ([*]const Pixel, ?[*]const f32, [*]u32, i32, i32, i32, i32, f32) callconv(.c) void,
    /// La luz de cada píxel, sin convertir.
    develop: *const fn ([*]const Pixel, ?[*]const f32, [*][4]f32, i32, i32, i32, i32) callconv(.c) void,
};

/// Lo que hace falta de cada objeto, además de su `Instance`.
const Shape = extern struct {
    position: P,
    rotation: P,
    scale: P,
    /// Caja de la malla, en sus ejes.
    lo: P,
    hi: P,
    /// Luz que da por unidad de área, o 0.
    brightness: f32,
    positions: [*]const P,
    triangles: [*]const [3]u32,
    /// 0 si no se ve.
    count: usize,

    fn matrix(s: *const Shape) m.Affine {
        var r: m.Affine = undefined;
        m.rotation(&s.rotation, &r);
        for (0..3) |i| r[i] = @as(V, r[i]) * splat(s.scale[i]);
        r[3] = s.position;
        return r;
    }
};

const Camera = extern struct { eye: P, forward: P, right: P, up: P, tangent: f32 };

/// Lo que se ve desde fuera.
const Shown = extern struct {
    light: stage.Light,
    width: u32 = 0,
    height: u32 = 0,
    /// Pasadas completas.
    passes: u32 = 0,
    lamp_count: u32 = 0,
    pixels: [*]Pixel = undefined,
};

/// Una silueta: `mode` 1 si se quiere entera aunque algo la tape, y el objeto, desde 1.
const Outline = extern struct { mode: u32, which: u32 };

const Render = struct {
    shown: Shown,
    pool: *Pool,
    table: Table,
    instances: []Instance = &.{},
    camera: ?Camera = null,
    tree: bvh.Tree,
    /// Reservas que se aprovechan de una escena a otra.
    boxes: std.ArrayListUnmanaged([2]P) = .empty,
    /// Qué objeto es cada caja.
    kept: std.ArrayListUnmanaged(u32) = .empty,
    lamps: std.ArrayListUnmanaged(Lamp) = .empty,
    guide: std.ArrayListUnmanaged(u32) = .empty,
    guide_shift: u32 = 0,
    pixels: std.ArrayListUnmanaged(Pixel) = .empty,
    /// Del filtro, de cuatro planos: luz, luz filtrada y guía.
    planes: [3][]align(64) f32 = @splat(&.{}),
    /// Siguiente baldosa de la pasada en curso.
    next_tile: usize = 0,
    daylight: Daylight = .{},
    lens: lenses.Lens = .{},
    finish: lenses.Finish = .{},
    /// La composición, que va antes del acabado.
    steps: [compose.most]compose.Node = undefined,
    step_count: usize = 0,
    frame: u32 = 0,
    /// Las imágenes que usan, y todos sus píxeles seguidos.
    guests: std.ArrayListUnmanaged(compose.Guest) = .empty,
    guest_pixels: std.ArrayListUnmanaged(u32) = .empty,
    /// Las siluetas que se miden al trazar: qué son, de cuáles es cada objeto, cuáles se
    /// quieren enteras, y lo que llevan sumado en cada píxel.
    outlines: std.ArrayListUnmanaged(Outline) = .empty,
    marks: std.ArrayListUnmanaged(u64) = .empty,
    entire: u64 = 0,
    covers: std.ArrayListUnmanaged(f32) = .empty,
    cover_pixels: std.ArrayListUnmanaged(u32) = .empty,
    store: compose.Store = .{},

    fn of(shown: *Shown) *Render {
        return @fieldParentPtr("shown", shown);
    }

    fn restart(r: *Render) void {
        // Los píxeles no se borran: la primera pasada empieza cada uno de cero.
        r.shown.passes = 0;
        r.next_tile = 0;
    }

    // -------------------------------------------------------------- escena

    fn load(r: *Render, instances: []Instance, shapes: []const Shape, world: *const World) void {
        r.instances = instances;
        r.place(shapes);
        r.spread(shapes);
        r.shown.light = r.daylight.update(r.pool, world);
        r.lens = world.lens.clean();
        // Quien sepa de quién es cada objeto las volverá a pedir.
        r.outlines.clearRetainingCapacity();
        r.restart();
    }

    /// Qué siluetas hay que medir. `marks` lleva, por objeto, un bit por cada una de las suyas.
    fn watch(r: *Render, list: []const Outline, marks: []const u64) void {
        if (std.mem.eql(u8, std.mem.sliceAsBytes(r.outlines.items), std.mem.sliceAsBytes(list)) and (list.len == 0 or std.mem.eql(u64, r.marks.items, marks))) return;
        r.outlines.clearRetainingCapacity();
        r.marks.clearRetainingCapacity();
        must(r.outlines.appendSlice(a, list));
        must(r.marks.appendSlice(a, marks));
        r.entire = 0;
        for (list, 0..) |o, i| {
            if (o.mode == 1) r.entire |= @as(u64, 1) << @intCast(i);
        }
        r.restart();
    }

    /// Las siluetas medidas, como las demás imágenes que usan los nodos.
    fn cover(r: *Render) void {
        const n = r.outlines.items.len;
        const count = r.pixels.items.len;
        if (n == 0) return;
        must(r.cover_pixels.resize(a, count * n));
        const all = 255 / @as(f32, @floatFromInt(r.shown.passes * stage.outline_rays));
        const Context = struct { r: *Render, all: f32, n: usize, count: usize };
        tasks.split(r.pool, count, 1 << 14, Context{ .r = r, .all = all, .n = n, .count = count }, struct {
            fn part(c: Context, _: usize, from: usize, to: usize) void {
                for (0..c.n) |k| for (from..to) |i| {
                    const v: u32 = @intFromFloat(@min(c.r.covers.items[i * c.n + k] * c.all, 255) + 0.5);
                    c.r.cover_pixels.items[k * c.count + i] = v << 24 | 0xFFFFFF;
                };
            }
        }.part);
        for (r.outlines.items, 0..) |o, k| must(r.guests.append(a, .{
            .op = .object,
            .mode = o.mode,
            .which = o.which,
            .width = r.shown.width,
            .height = r.shown.height,
            .pixels = r.cover_pixels.items.ptr + k * count,
        }));
    }

    /// Sitúa cada objeto y hace el árbol con sus cajas.
    fn place(r: *Render, shapes: []const Shape) void {
        must(r.boxes.resize(a, shapes.len));
        must(r.kept.resize(a, shapes.len));
        const Context = struct { instances: []Instance, shapes: []const Shape, boxes: [][2]P };
        tasks.split(r.pool, shapes.len, 512, Context{ .instances = r.instances, .shapes = shapes, .boxes = r.boxes.items }, struct {
            fn part(c: Context, _: usize, from: usize, to: usize) void {
                for (c.instances[from..to], c.shapes[from..to], c.boxes[from..to]) |*instance, *shape, *box| {
                    box.* = .{ @splat(std.math.nan(f32)), @splat(0) };
                    instance.light_density = 0;
                    if (shape.count == 0) continue;
                    const matrix = shape.matrix();
                    // Un objeto aplastado hasta volumen cero no se puede invertir.
                    if (!m.inverse(&matrix, &instance.to_local)) continue;
                    var lo: V = matrix[3];
                    var hi = lo;
                    for (0..3) |i| {
                        const p = @as(V, matrix[i]) * splat(shape.lo[i]);
                        const q = @as(V, matrix[i]) * splat(shape.hi[i]);
                        lo += @min(p, q);
                        hi += @max(p, q);
                    }
                    // El redondeo no puede dejar fuera lo que está justo en el borde.
                    const spare = @max(@abs(lo), @abs(hi)) * splat(2e-7);
                    if (m.finite(lo) and m.finite(hi)) box.* = .{ lo - spare, hi + spare };
                }
            }
        }.part);
        // Los que no se ven no ocupan sitio en el árbol.
        var count: usize = 0;
        for (r.boxes.items, 0..) |box, i| {
            if (std.math.isNan(box[0][0])) continue;
            r.boxes.items[count] = box;
            r.kept.items[count] = @intCast(i);
            count += 1;
        }
        bvh.free(&r.tree);
        r.tree = bvh.build(.{ .boxes = r.boxes.items[0..count] }, 1, r.pool);
        if (count == shapes.len) return;
        for (r.tree.nodes.?[0..r.tree.node_count]) |*node| for (&node.child) |*child| {
            if (child.* != nodes.empty_child and child.* & nodes.leaf_bit != 0)
                child.* = nodes.leaf_bit | r.kept.items[child.* & ~nodes.leaf_bit];
        };
        // Quien quedó fuera tampoco da luz.
        r.kept.items.len = count;
    }

    /// Trozo de una lámpara, con lo que suman y ocupan los anteriores.
    const Piece = struct { object: u32, from: u32, to: u32, count: u32 = 0, first: u32 = 0, power: f64 = 0, before: f64 = 0 };

    /// Reparte entre los triángulos que dan luz la probabilidad de elegirlos.
    fn spread(r: *Render, shapes: []const Shape) void {
        const block = 16_384;
        var pieces: std.ArrayListUnmanaged(Piece) = .empty;
        defer pieces.deinit(a);
        for (r.kept.items) |i| {
            const shape = &shapes[i];
            if (!(shape.brightness > 0) or shape.count > max_lamp_triangles) continue;
            var from: usize = 0;
            while (from < shape.count) : (from += block)
                must(pieces.append(a, .{ .object = i, .from = @intCast(from), .to = @intCast(@min(from + block, shape.count)) }));
        }
        r.shown.lamp_count = 0;
        r.lamps.clearRetainingCapacity();
        if (pieces.items.len == 0) return;

        const Context = struct {
            pieces: []Piece,
            shapes: []const Shape,
            lamps: []Lamp = &.{},
            /// De la luz acumulada a la probabilidad.
            scale: f64 = 0,

            fn weigh(c: @This(), _: usize, from: usize, to: usize) void {
                for (c.pieces[from..to]) |*piece| c.each(piece, false);
            }
            fn write(c: @This(), _: usize, from: usize, to: usize) void {
                for (c.pieces[from..to]) |*piece| c.each(piece, true);
            }
            fn each(c: @This(), piece: *Piece, comptime writing: bool) void {
                const shape = &c.shapes[piece.object];
                const matrix = shape.matrix();
                var count: u32 = 0;
                var power: f64 = 0;
                for (piece.from..piece.to) |number| {
                    const t = shape.triangles[number];
                    const v0 = m.point(&matrix, shape.positions[t[0]]);
                    const e1 = m.point(&matrix, shape.positions[t[1]]) - v0;
                    const e2 = m.point(&matrix, shape.positions[t[2]]) - v0;
                    const area = m.length(m.cross(e1, e2)) * 0.5;
                    if (!(area > 0) or !std.math.isFinite(area)) continue;
                    power += area * shape.brightness;
                    if (writing) c.lamps[piece.first + count] = .{
                        .v0 = v0,
                        .e1 = e1,
                        .e2 = e2,
                        // En partes de 2^32: con menos precisión, en una lámpara de un millón
                        // de triángulos unos brillarían más que otros.
                        .until = std.math.lossyCast(u32, (piece.before + power) * c.scale * 4_294_967_296.0),
                        .instance = piece.object,
                        .triangle = @intCast(number),
                    };
                    count += 1;
                }
                if (!writing) {
                    piece.count = count;
                    piece.power = power;
                }
            }
        };
        var context: Context = .{ .pieces = pieces.items, .shapes = shapes };
        tasks.split(r.pool, pieces.items.len, 1, context, Context.weigh);
        var total: u32 = 0;
        var power: f64 = 0;
        for (pieces.items) |*piece| {
            piece.first = total;
            piece.before = power;
            total += piece.count;
            power += piece.power;
        }
        const scale: f32 = @floatCast(1.0 / power);
        if (total == 0 or !(scale > 0) or !std.math.isFinite(scale)) return;
        must(r.lamps.resize(a, total));
        context.lamps = r.lamps.items;
        context.scale = 1.0 / power;
        tasks.split(r.pool, pieces.items.len, 1, context, Context.write);
        // La última las recoge todas, aunque el redondeo deje un resto.
        r.lamps.items[total - 1].until = std.math.maxInt(u32);
        for (pieces.items) |piece| r.instances[piece.object].light_density = shapes[piece.object].brightness * scale;
        r.index();
        r.shown.lamp_count = total;
    }

    /// Prepara `guide`, para que elegir una lámpara entre un millón cueste casi lo mismo que
    /// entre diez.
    fn index(r: *Render) void {
        const lamps = r.lamps.items;
        const bits: u5 = @intCast(std.math.clamp(std.math.log2_int_ceil(usize, lamps.len), 1, 16));
        r.guide_shift = 32 - @as(u32, bits);
        const size = @as(usize, 1) << bits;
        must(r.guide.resize(a, size + 1));
        r.guide.items[size] = @intCast(lamps.len - 1);
        const Context = struct { lamps: []const Lamp, guide: []u32, shift: u5 };
        tasks.split(r.pool, size, 4096, Context{ .lamps = lamps, .guide = r.guide.items, .shift = @intCast(r.guide_shift) }, struct {
            fn part(c: Context, _: usize, from: usize, to: usize) void {
                var at = first(c.lamps, @as(u32, @intCast(from)) << c.shift);
                for (from..to) |k| {
                    const choice = @as(u32, @intCast(k)) << c.shift;
                    while (at + 1 < c.lamps.len and c.lamps[at].until <= choice) at += 1;
                    c.guide[k] = @intCast(at);
                }
            }
        }.part);
    }

    /// La lámpara que toca con ese número.
    fn first(lamps: []const Lamp, choice: u32) usize {
        var low: usize = 0;
        var high = lamps.len - 1;
        while (low < high) {
            const middle = (low + high) / 2;
            if (lamps[middle].until > choice) high = middle else low = middle + 1;
        }
        return low;
    }

    // -------------------------------------------------------------- imagen

    fn view(r: *Render, camera: *const Camera, width: u32, height: u32) void {
        r.camera = camera.*;
        const count = @as(usize, width) * height;
        // Crece sin copiar: lo que había ya no sirve.
        if (r.pixels.capacity < count) r.pixels.clearAndFree(a);
        must(r.pixels.resize(a, count));
        r.shown.width = width;
        r.shown.height = height;
        r.shown.pixels = r.pixels.items.ptr;
        r.restart();
    }

    /// Traza hasta acabar la pasada o agotar el tiempo. Devuelve si la ha acabado.
    fn advance(r: *Render, budget: u64) bool {
        const camera = r.camera orelse return true;
        if (r.pixels.items.len == 0) return true;
        const start = std.time.Instant.now() catch null;
        // Se puede cambiar de vista o de siluetas a la vez: aquí ya se sabe todo.
        if (r.shown.passes == 0 and r.next_tile == 0) must(r.covers.resize(a, r.pixels.items.len * r.outlines.items.len));
        const width = r.shown.width;
        const height = r.shown.height;
        var has_glass = false;
        for (r.instances) |*i| has_glass = has_glass or i.glass * (1.0 - i.metallic) > 0;
        const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
        const scene: stage.Scene = .{
            .tlas = r.tree.nodes.?,
            .instances = r.instances.ptr,
            .lamps = r.lamps.items.ptr,
            .guide = r.guide.items.ptr,
            .sky = r.daylight.table(),
            .eye = camera.eye,
            .forward = camera.forward,
            .right = @as(V, camera.right) * splat(camera.tangent * aspect),
            .up = @as(V, camera.up) * splat(camera.tangent),
            .light = r.shown.light,
            .width = width,
            .height = height,
            .max_bounces = if (has_glass) max_glass_bounces else max_bounces,
            .has_glass = @intFromBool(has_glass),
            .lamp_count = r.shown.lamp_count,
            .guide_shift = r.guide_shift,
            .aperture = r.lens.aperture,
            .focus = r.lens.focus,
            .outline_count = @intCast(r.outlines.items.len),
            .marks = r.marks.items.ptr,
            .entire = r.entire,
            .outlines = r.covers.items.ptr,
        };
        const Context = struct {
            scene: *const stage.Scene,
            render: *const Render,
            columns: usize,
            first: usize,

            fn task(raw: *const anyopaque, i: usize) callconv(.c) void {
                const c: *const @This() = @ptrCast(@alignCast(raw));
                const x: u32 = @intCast((c.first + i) % c.columns * tile);
                const y: u32 = @intCast((c.first + i) / c.columns * tile);
                const x1 = @min(x + tile, c.scene.width);
                const y1 = @min(y + tile, c.scene.height);
                c.render.table.trace(c.scene, x, y, x1, y1, c.render.shown.passes, c.render.shown.pixels);
            }
        };
        const columns = std.math.divCeil(usize, width, tile) catch unreachable;
        const total = columns * (std.math.divCeil(usize, height, tile) catch unreachable);
        const round = (r.pool.workers.len + 1) * 4;
        while (r.next_tile < total) {
            const context: Context = .{ .scene = &scene, .render = r, .columns = columns, .first = r.next_tile };
            const count = @min(round, total - r.next_tile);
            r.pool.run(count, &context, Context.task);
            r.next_tile += count;
            if (start) |s| if ((std.time.Instant.now() catch s).since(s) >= budget) break;
        }
        if (r.next_tile < total) return false;
        r.next_tile = 0;
        r.shown.passes += 1;
        return true;
    }

    /// Separación entre planos. Si fuera el tamaño justo, con muchos anchos habituales los
    /// ocho planos caerían en los mismos sitios de la caché y se echarían unos a otros.
    fn gapOf(count: usize) usize {
        const page = 1024; // valores en 4 KB
        return std.mem.alignForward(usize, count, page) + page / 8 + 16;
    }

    const Filtering = struct {
        render: *Render,
        out: [*]u32,
        exposure: f32,
        gap: i32,
        guide: [*]f32,
        from: [*]f32,
        to: [*]f32,
        step: i32 = 1,
        tolerance: f32 = 0,
        /// Lleva las profundidades a menos de 1, para que quepan en 16 bits.
        near: f32 = 1,
        denoise: bool,

        light: [*][4]f32 = undefined,

        const Stage = enum { prepare, filter, resolve, develop };

        fn run(f: *const Filtering, comptime what: Stage) void {
            const bands = std.math.divCeil(usize, f.render.shown.height, band) catch unreachable;
            f.render.pool.run(bands, f, struct {
                fn task(raw: *const anyopaque, i: usize) callconv(.c) void {
                    const c: *const Filtering = @ptrCast(@alignCast(raw));
                    const s = &c.render.shown;
                    const w: i32 = @intCast(s.width);
                    const h: i32 = @intCast(s.height);
                    const y0: i32 = @intCast(i * band);
                    const y1 = @min(y0 + band, h);
                    const t = &c.render.table;
                    switch (what) {
                        .prepare => t.prepare(s.pixels, c.from, c.guide, w, c.gap, y0, y1, c.near),
                        .filter => t.filter(c.from, c.guide, c.to, w, h, c.gap, y0, y1, c.step, c.tolerance),
                        .resolve => t.resolve(s.pixels, if (c.denoise) c.from else null, c.out, w, c.gap, y0, y1, c.exposure),
                        .develop => t.develop(s.pixels, if (c.denoise) c.from else null, c.light, w, c.gap, y0, y1),
                    }
                }
            }.task);
        }
    };

    /// Desde el ojo hasta lo más lejano que se puede ver.
    fn depth(r: *const Render) f32 {
        const eye: V = r.camera.?.eye;
        var far: V = splat(1e-6);
        const root = &r.tree.nodes.?[0];
        for (root.child, 0..) |child, i| if (child != nodes.empty_child) for ([_][3][nodes.width]f32{ root.lo, root.hi }) |side| {
            far = @max(far, @abs(V{ side[0][i], side[1][i], side[2][i] } - eye));
        };
        return m.length(far);
    }

    fn resolve(r: *Render, denoise: bool, exposure: f32, out: [*]u32) void {
        const count = r.pixels.items.len;
        if (count == 0) return;
        if (r.shown.passes == 0) return @memset(out[0..count], 0);
        const gap = gapOf(count);
        if (denoise) for (&r.planes) |*plane| if (plane.len < gap * 4) {
            a.free(plane.*);
            plane.* = &.{};
            plane.* = must(a.alignedAlloc(f32, 64, gap * 4));
        };
        var f: Filtering = .{
            .render = r,
            .out = out,
            .exposure = exposure,
            .gap = @intCast(gap),
            .from = r.planes[0].ptr,
            .to = r.planes[1].ptr,
            .guide = r.planes[2].ptr,
            .denoise = denoise,
        };
        if (denoise) {
            f.near = 1.0 / r.depth();
            f.run(.prepare);
            // Con más muestras queda menos ruido, así que se filtra menos.
            f.tolerance = 6.0 / @sqrt(@as(f32, @floatFromInt(r.shown.passes)));
            for (0..filter_passes) |_| {
                f.run(.filter);
                std.mem.swap([*]f32, &f.from, &f.to);
                f.step *= 2;
                f.tolerance *= 0.6;
            }
        }
        const given = r.guests.items.len;
        r.cover();
        defer r.guests.shrinkRetainingCapacity(given);
        const plan: compose.Plan = .{ .nodes = r.steps[0..r.step_count], .frame = r.frame, .far = .{ .pixels = r.shown.pixels }, .guests = r.guests.items };
        if (!plan.isIdle()) {
            f.light = r.finish.room(count);
            f.run(.develop);
            const done = compose.run(plan, r.pool, &r.store, .{ .light = f.light }, r.shown.width, r.shown.height);
            defer compose.giveBack(&r.store, done);
            r.finish.apply(r.pool, r.lens, exposure, r.shown.width, r.shown.height, .{ .planes = .{ .at = done.ptr, .count = count } }, out);
        } else if (r.lens.grades()) {
            f.light = r.finish.room(count);
            f.run(.develop);
            r.finish.run(r.pool, r.lens, exposure, r.shown.width, r.shown.height, out);
        } else {
            f.exposure = exposure * std.math.exp2(r.lens.exposure);
            f.run(.resolve);
        }
    }

    fn free(r: *Render) void {
        bvh.free(&r.tree);
        r.boxes.deinit(a);
        r.kept.deinit(a);
        r.lamps.deinit(a);
        r.guide.deinit(a);
        r.pixels.deinit(a);
        for (r.planes) |plane| a.free(plane);
        r.finish.free();
        r.store.deinit();
        r.guests.deinit(a);
        r.guest_pixels.deinit(a);
        r.outlines.deinit(a);
        r.marks.deinit(a);
        r.covers.deinit(a);
        r.cover_pixels.deinit(a);
        r.daylight.free();
        a.destroy(r);
    }
};

// ----------------------------------------------------------------- frontera

export fn edilpir_render_open(pool: *Pool, table: *const Table) *Shown {
    const r = memory.create(Render);
    const dark: P = @splat(0);
    r.* = .{
        .shown = .{ .light = .{ .sun_direction = .{ 0, 1, 0 }, .sun = dark, .zenith = dark, .horizon = dark, .ground = dark } },
        .pool = pool,
        .table = table.*,
        .tree = bvh.build(.{ .boxes = &.{} }, 1, pool),
    };
    return &r.shown;
}

export fn edilpir_render_close(shown: *Shown) void {
    Render.of(shown).free();
}

/// Completa `instances`, que han de seguir en su sitio, igual que aquello a lo que apuntan,
/// hasta la siguiente escena. `shapes` solo se usa durante la llamada.
export fn edilpir_render_scene(shown: *Shown, instances: [*]Instance, shapes: [*]const Shape, count: usize, world: *const World) void {
    Render.of(shown).load(instances[0..count], shapes[0..count], world);
}

/// Lo que hace falta para componer una imagen que no sale de un render. `z` es `near / z`
/// de cada punto, o nulo.
const View = extern struct {
    nodes: [*]const compose.Node,
    count: usize,
    z: ?[*]const f32,
    near: f32,
    tan_half_fov: f32,
    frame: u32,
    guests: [*]const compose.Guest,
    guest_count: usize,
};

/// La composición y el acabado, sobre una imagen que no sale de un render. La luz se deduce
/// de cada color.
export fn edilpir_finish_view(pool: *tasks.Pool, lens: *const lenses.Lens, view: *const View, width: usize, height: usize, image: [*]u32) void {
    if (width == 0 or height == 0) return;
    const l = lens.clean();
    const plan: compose.Plan = .{
        .nodes = if (compose.check(view.nodes, view.count)) view.nodes[0..view.count] else &.{},
        .frame = view.frame,
        .far = if (view.z) |z| .{ .view = .{ .z = z, .near = view.near, .tan_half_fov = view.tan_half_fov } } else .unknown,
        .guests = view.guests[0..view.guest_count],
    };
    if (plan.isIdle()) {
        if (l.grades() or l.exposure != 0) lenses.Finish.retouch(pool, l, width, height, image);
        return;
    }
    const table = lenses.guess();
    var store: compose.Store = .{};
    defer store.deinit();
    const done = compose.run(plan, pool, &store, .{ .codes = .{ .image = image, .table = &table } }, width, height);
    defer compose.giveBack(&store, done);
    var f: lenses.Finish = .{};
    defer f.free();
    f.apply(pool, l, 1, width, height, .{ .planes = .{ .at = done.ptr, .count = width * height } }, image);
}

/// Cambia la composición sin descartar lo acumulado. De las imágenes se queda una copia.
export fn edilpir_render_compose(shown: *Shown, list: [*]const compose.Node, count: usize, frame: u32, guests: [*]const compose.Guest, guest_count: usize) void {
    const r = Render.of(shown);
    r.step_count = if (compose.check(list, count)) count else 0;
    r.frame = frame;
    @memcpy(r.steps[0..r.step_count], list[0..r.step_count]);
    r.guests.clearRetainingCapacity();
    r.guest_pixels.clearRetainingCapacity();
    must(r.guests.appendSlice(a, guests[0..guest_count]));
    var total: usize = 0;
    for (r.guests.items) |*g| total += @as(usize, g.width) * g.height;
    must(r.guest_pixels.ensureTotalCapacity(a, total));
    for (r.guests.items) |*g| if (g.pixels) |pixels| {
        const at = r.guest_pixels.items.len;
        r.guest_pixels.appendSliceAssumeCapacity(pixels[0 .. @as(usize, g.width) * g.height]);
        g.pixels = r.guest_pixels.items.ptr + at;
    };
}

/// Las siluetas que hay que medir mientras se traza, 64 como mucho. Si no son las mismas que
/// antes, se empieza de nuevo. Al cargar una escena se olvidan.
export fn edilpir_render_watch(shown: *Shown, list: [*]const Outline, count: usize, marks: [*]const u64, objects: usize) void {
    const r = Render.of(shown);
    std.debug.assert(count <= 64 and (count == 0 or objects == r.instances.len));
    r.watch(list[0..count], marks[0..objects]);
}

export fn edilpir_compose_needs_depth(list: [*]const compose.Node, count: usize) bool {
    return compose.check(list, count) and (compose.Plan{ .nodes = list[0..count] }).needsDepth();
}

/// Cambia el acabado sin descartar lo acumulado. La abertura y el enfoque son de la escena.
export fn edilpir_render_finish(shown: *Shown, lens: *const lenses.Lens) void {
    const r = Render.of(shown);
    const old = r.lens;
    r.lens = lens.clean();
    r.lens.aperture = old.aperture;
    r.lens.focus = old.focus;
}

export fn edilpir_render_view(shown: *Shown, camera: *const Camera, width: u32, height: u32) void {
    Render.of(shown).view(camera, width, height);
}

/// `budget`, en nanosegundos.
export fn edilpir_render_advance(shown: *Shown, budget: u64) bool {
    return Render.of(shown).advance(budget);
}

/// `out` tiene sitio para todos los píxeles.
export fn edilpir_render_resolve(shown: *Shown, denoise: bool, exposure: f32, out: [*]u32) void {
    Render.of(shown).resolve(denoise, exposure, out);
}

/// Suma una imagen más de la misma vista y deja en `image` la media de todas. `count` es
/// cuántas van con esta.
export fn edilpir_render_blend(sums: [*][4]u16, image: [*]u32, pixels: usize, count: u32) void {
    const Context = struct { sums: [*][4]u16, image: [*]u32, count: u32 };
    tasks.split(Pool.shared(), pixels, 1 << 15, Context{ .sums = sums, .image = image, .count = count }, struct {
        fn part(c: Context, _: usize, from: usize, to: usize) void {
            const Q = @Vector(4, u32);
            const share: Q = @splat((65536 + c.count / 2) / c.count);
            for (c.sums[from..to], c.image[from..to]) |*sum, *out| {
                const own: [4]u8 = @bitCast(out.*);
                var all: @Vector(4, u16) = own;
                if (c.count > 1) all += sum.*;
                sum.* = all;
                const mean: [4]u8 = @as(@Vector(4, u8), @intCast(@min((@as(Q, all) * share + @as(Q, @splat(32768))) >> @splat(16), @as(Q, @splat(255)))));
                out.* = @bitCast(mean);
            }
        }
    }.part);
}

/// Amplía al doble una imagen, mezclando cada píxel con sus vecinos. La pequeña mide la
/// mitad, redondeada hacia arriba.
export fn edilpir_render_enlarge(small: [*]const [4]u8, out: [*][4]u8, width: usize, height: usize) void {
    if (width == 0 or height == 0) return;
    const Context = struct { small: [*]const [4]u8, out: [*][4]u8, width: usize, height: usize };
    const context: Context = .{ .small = small, .out = out, .width = width, .height = height };
    tasks.split(Pool.shared(), height, 16, context, struct {
        fn part(o: Context, _: usize, from: usize, to: usize) void {
            const w = (o.width + 1) / 2;
            const h = (o.height + 1) / 2;
            for (from..to) |y| {
                const near = o.small[y / 2 * w ..][0..w];
                const far = o.small[beside(y, h) * w ..][0..w];
                const row = o.out[y * o.width ..][0..o.width];
                var last = mixed(near[0], far[0]);
                var now = last;
                for (0..w) |x| {
                    const k = @min(x + 1, w - 1);
                    const next = mixed(near[k], far[k]);
                    row[2 * x] = blend(now, last);
                    if (2 * x + 1 < row.len) row[2 * x + 1] = blend(now, next);
                    last = now;
                    now = next;
                }
            }
        }

        const Wide = @Vector(4, u16);

        /// La otra fila de la pequeña que toca a esta.
        fn beside(y: usize, h: usize) usize {
            return if (y % 2 == 1) @min(y / 2 + 1, h - 1) else (y / 2) -| 1;
        }

        inline fn mixed(near: @Vector(4, u8), far: @Vector(4, u8)) Wide {
            return @as(Wide, near) * @as(Wide, @splat(3)) + far;
        }

        inline fn blend(near: Wide, far: Wide) [4]u8 {
            return @as(@Vector(4, u8), @truncate((near * @as(Wide, @splat(3)) + far + @as(Wide, @splat(8))) >> @splat(4)));
        }
    }.part);
}

// ------------------------------------------------------------------ pruebas

/// Quita los dientes de sierra de una imagen sola: donde hay un borde, mezcla a lo largo de
/// él (el método de FXAA, Lottes, 2009). Lo liso y lo que no llega a borde no cambia. A cambio
/// el borde queda algo más ancho, por eso solo se usa mientras la imagen se mueve.
export fn edilpir_render_polish(image: [*]const [4]u8, out: [*][4]u8, width: usize, height: usize) void {
    const Context = struct { image: [*]const [4]u8, out: [*][4]u8, w: usize, h: usize };
    const context: Context = .{ .image = image, .out = out, .w = width, .h = height };
    tasks.split(Pool.shared(), height, 16, context, struct {
        const Four = @Vector(4, f32);

        inline fn light(p: [4]u8) i32 {
            // Rojo y verde bastan, y el azul casi no se nota. El orden es azul, verde, rojo.
            return @as(i32, p[1]) * 2 + p[2];
        }

        inline fn at(o: Context, x: f32, y: f32) Four {
            const cx = std.math.clamp(x, 0, @as(f32, @floatFromInt(o.w - 1)));
            const cy = std.math.clamp(y, 0, @as(f32, @floatFromInt(o.h - 1)));
            const ix: usize = @intFromFloat(cx);
            const iy: usize = @intFromFloat(cy);
            const nx = @min(ix + 1, o.w - 1);
            const ny = @min(iy + 1, o.h - 1);
            const u: Four = @splat(cx - @as(f32, @floatFromInt(ix)));
            const v: Four = @splat(cy - @as(f32, @floatFromInt(iy)));
            const top = mixed(color(o.image[iy * o.w + ix]), color(o.image[iy * o.w + nx]), u);
            const low = mixed(color(o.image[ny * o.w + ix]), color(o.image[ny * o.w + nx]), u);
            return mixed(top, low, v);
        }

        inline fn color(p: [4]u8) Four {
            return @floatFromInt(@as(@Vector(4, u8), p));
        }

        inline fn mixed(from: Four, other: Four, t: Four) Four {
            return from + (other - from) * t;
        }

        fn part(o: Context, _: usize, from: usize, to: usize) void {
            for (from..to) |y| {
                const row = o.image[y * o.w ..][0..o.w];
                const put = o.out[y * o.w ..][0..o.w];
                @memcpy(put, row);
                if (y == 0 or y + 1 >= o.h) continue;
                const up = o.image[(y - 1) * o.w ..][0..o.w];
                const down = o.image[(y + 1) * o.w ..][0..o.w];
                var x: usize = 1;
                while (x + 1 < o.w) : (x += 1) {
                    const here = light(row[x]);
                    const corners = [4]i32{ light(up[x - 1]), light(up[x + 1]), light(down[x - 1]), light(down[x + 1]) };
                    const low = @min(here, @min(@min(corners[0], corners[1]), @min(corners[2], corners[3])));
                    const high = @max(here, @max(@max(corners[0], corners[1]), @max(corners[2], corners[3])));
                    // Con menos diferencia no se ve ningún diente.
                    if (high - low < @max(36, @divTrunc(high, 7))) continue;
                    var dx: f32 = @floatFromInt(corners[2] + corners[3] - corners[0] - corners[1]);
                    var dy: f32 = @floatFromInt(corners[0] + corners[2] - corners[1] - corners[3]);
                    // Se alarga lo que haga falta para que el lado corto mida un píxel.
                    const sum: f32 = @floatFromInt(corners[0] + corners[1] + corners[2] + corners[3]);
                    const scale = 1 / (@min(@abs(dx), @abs(dy)) + @max(sum * 0.03, 6));
                    dx = std.math.clamp(dx * scale, -8, 8);
                    dy = std.math.clamp(dy * scale, -8, 8);
                    const fx: f32 = @floatFromInt(x);
                    const fy: f32 = @floatFromInt(y);
                    const near = (at(o, fx - dx / 6.0, fy - dy / 6.0) + at(o, fx + dx / 6.0, fy + dy / 6.0)) * @as(Four, @splat(0.5));
                    const far = near * @as(Four, @splat(0.5)) + (at(o, fx - dx * 0.5, fy - dy * 0.5) + at(o, fx + dx * 0.5, fy + dy * 0.5)) * @as(Four, @splat(0.25));
                    const seen = far[1] * 2 + far[2];
                    // Si los puntos lejanos ya son de otra cosa, solo cuentan los cercanos.
                    const best = if (seen < @as(f32, @floatFromInt(low)) or seen > @as(f32, @floatFromInt(high))) near else far;
                    put[x] = @as(@Vector(4, u8), @intFromFloat(best + @as(Four, @splat(0.5))));
                }
            }
        }
    }.part);
}

test "los dientes de un borde inclinado se ablandan y lo liso no cambia" {
    const w = 64;
    const h = 40;
    var image: [w * h][4]u8 = undefined;
    var out: [w * h][4]u8 = undefined;
    for (&image, 0..) |*p, i| p.* = if (i / w * 5 > i % w) .{ 200, 200, 200, 0 } else .{ 20, 20, 20, 0 };
    edilpir_render_polish(&image, &out, w, h);
    // El método ensancha un poco el borde, así que no se compara con el perfecto: se pide que
    // no queden saltos, que el degradado no retroceda y que el borde no se mueva de sitio.
    for (4..9) |y| {
        const row = out[y * w ..][0..w];
        var total: f32 = 0;
        for (row[0 .. w - 1], row[1..], 0..) |p, q, x| {
            try std.testing.expect(p[0] >= q[0] and p[0] - q[0] <= 60);
            if (@abs(@as(i32, @intCast(x)) - @as(i32, @intCast(y * 5))) > 12) try std.testing.expectEqual(image[y * w + x], p);
        }
        for (row) |p| total += @floatFromInt(p[0]);
        const edge = (total - 20 * w) / 180;
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(y * 5)), edge, 1);
    }
    // Tamaños mínimos.
    for ([_][2]usize{ .{ 1, 1 }, .{ 2, 1 }, .{ 1, 3 }, .{ 2, 2 }, .{ 3, 3 } }) |size| edilpir_render_polish(&image, &out, size[0], size[1]);
}

/// Estira una imagen a otro tamaño, mayor. Primero a lo ancho, cada fila una vez, y luego a
/// lo alto, mezclando dos filas ya estiradas.
export fn edilpir_render_fit(small: [*]const [4]u8, from: *const [2]usize, out: [*][4]u8, size: *const [2]usize) void {
    if (from[0] == 0 or from[1] == 0 or size[0] == 0) return;
    const Context = struct { small: [*]const [4]u8, from: [2]usize, out: [*][4]u8, size: [2]usize };
    const context: Context = .{ .small = small, .from = from.*, .out = out, .size = size.* };
    tasks.split(Pool.shared(), size[1], 32, context, struct {
        const Four = @Vector(4, u16);

        fn part(o: Context, _: usize, start: usize, end: usize) void {
            const w = o.size[0];
            const room = memory.must(memory.a.alloc([4]u16, w * 2));
            defer memory.a.free(room);
            var rows = [2][*][4]u16{ room.ptr, room.ptr + w };
            // Qué fila de la pequeña hay en cada una.
            var held = [2]usize{ std.math.maxInt(usize), std.math.maxInt(usize) };
            for (start..end) |y| {
                const at = place(y, o.size[1], o.from[1]);
                const wanted = [2]usize{ at.cell, @min(at.cell + 1, o.from[1] - 1) };
                if (held[1] == wanted[0]) {
                    std.mem.swap([*][4]u16, &rows[0], &rows[1]);
                    std.mem.swap(usize, &held[0], &held[1]);
                }
                for (wanted, 0..) |row, i| {
                    if (held[i] == row) continue;
                    held[i] = row;
                    const line = o.small[row * o.from[0] ..][0..o.from[0]];
                    for (0..w) |x| {
                        const p = place(x, w, o.from[0]);
                        const near: Four = @as(@Vector(4, u8), line[p.cell]);
                        const far: Four = @as(@Vector(4, u8), line[@min(p.cell + 1, o.from[0] - 1)]);
                        rows[i][x] = near * @as(Four, @splat(256 - p.part)) + far * @as(Four, @splat(p.part));
                    }
                }
                const Wide = @Vector(4, u32);
                for (o.out[y * w ..][0..w], rows[0], rows[1]) |*to, top, low| {
                    const sum = @as(Wide, @as(Four, top)) * @as(Wide, @splat(256 - at.part)) + @as(Wide, @as(Four, low)) * @as(Wide, @splat(at.part));
                    to.* = @as(@Vector(4, u8), @truncate(sum >> @splat(16)));
                }
            }
        }
    }.part);
}

const Place = struct { cell: usize, part: u16 };

/// Dónde cae el centro de un punto en una fila más corta: entre qué dos, y en qué parte.
inline fn place(x: usize, all: usize, short: usize) Place {
    const at = ((x * 2 + 1) * short * 128) / all;
    const from = at -| 128;
    return .{ .cell = @min(from >> 8, short - 1), .part = @intCast(from & 255) };
}

test "estirar conserva los colores lisos, los extremos y las rampas" {
    const small = [_][4]u8{ .{ 0, 10, 255, 0 }, .{ 100, 10, 255, 0 }, .{ 200, 10, 255, 0 }, .{ 0, 10, 255, 0 }, .{ 100, 10, 255, 0 }, .{ 200, 10, 255, 0 } };
    var out: [31 * 7][4]u8 = undefined;
    edilpir_render_fit(&small, &.{ 3, 2 }, &out, &.{ 31, 7 });
    for (0..7) |y| for (0..31) |x| {
        const p = out[y * 31 + x];
        try std.testing.expect(p[1] == 10 and p[2] == 255);
        if (x > 0) try std.testing.expect(p[0] >= out[y * 31 + x - 1][0]);
        try std.testing.expectEqual(p, out[x]);
    };
    try std.testing.expectEqual(0, out[0][0]);
    try std.testing.expectEqual(100, out[15][0]);
    try std.testing.expectEqual(200, out[30][0]);
    // Del mismo tamaño no cambia nada.
    edilpir_render_fit(&small, &.{ 3, 2 }, &out, &.{ 3, 2 });
    try std.testing.expectEqualSlices([4]u8, &small, out[0..6]);
}

test "ampliar conserva lo liso y no se sale en tamaños impares" {
    for ([_][2]usize{ .{ 1, 1 }, .{ 7, 5 }, .{ 8, 6 }, .{ 2, 33 } }) |size| {
        const w = (size[0] + 1) / 2;
        const h = (size[1] + 1) / 2;
        const small = try testing.allocator.alloc([4]u8, w * h);
        defer testing.allocator.free(small);
        const out = try testing.allocator.alloc([4]u8, size[0] * size[1]);
        defer testing.allocator.free(out);
        @memset(small, .{ 255, 7, 0, 90 });
        edilpir_render_enlarge(small.ptr, out.ptr, size[0], size[1]);
        for (out) |p| try testing.expectEqual([4]u8{ 255, 7, 0, 90 }, p);
        // Una rampa sigue subiendo.
        for (small, 0..) |*p, i| p.* = @splat(@intCast(i % w * 40));
        edilpir_render_enlarge(small.ptr, out.ptr, size[0], size[1]);
        for (out[0 .. size[0] - 1], out[1..size[0]]) |left, right| try testing.expect(left[0] <= right[0]);
    }
}

const testing = std.testing;

/// Una pared de triángulos de tamaños muy distintos.
fn wall(positions: *[202]P, triangles: *[200][3]u32) Shape {
    for (positions, 0..) |*p, i| {
        const x: f32 = @floatFromInt(i / 2);
        p.* = .{ x * x * 0.01, @floatFromInt(i % 2), 0 };
    }
    for (triangles, 0..) |*t, i| t.* = .{ @intCast(i), @intCast(i + 1), @intCast(i + 2) };
    triangles[7] = .{ 3, 3, 4 }; // sin superficie
    return .{
        .position = .{ 0, 0, 0 },
        .rotation = .{ 0, 0, 0 },
        .scale = .{ 1, 1, 1 },
        .lo = .{ 0, 0, 0 },
        .hi = .{ 100, 1, 0 },
        .brightness = 2,
        .positions = positions,
        .triangles = triangles,
        .count = triangles.len,
    };
}

fn nothing() callconv(.c) void {}

fn open() *Render {
    const none: Table = .{ .trace = @ptrCast(&nothing), .prepare = @ptrCast(&nothing), .filter = @ptrCast(&nothing), .resolve = @ptrCast(&nothing), .develop = @ptrCast(&nothing) };
    return .of(edilpir_render_open(Pool.open(2), &none));
}

fn close(r: *Render) void {
    const pool = r.pool;
    r.free();
    pool.close();
}

const day: World = .{ .sun = .{ 0.3, 0.6, 1 }, .sky_strength = 1, .sky = 0, .haze = 1, .gravity = 0, .wind = 0, .wind_azimuth = 0 };

test "la guía lleva a la misma lámpara que buscar entre todas" {
    const r = open();
    defer close(r);
    var positions: [202]P = undefined;
    var triangles: [200][3]u32 = undefined;
    const shape = wall(&positions, &triangles);
    var instances: [2]Instance = @splat(std.mem.zeroInit(Instance, .{ .blas = @as(*const stage.Blas, @ptrFromInt(64)) }));
    r.load(&instances, &.{ shape, shape }, &day);
    try testing.expectEqual(398, r.lamps.items.len);
    var random = std.Random.DefaultPrng.init(3);
    for (0..20_000) |_| {
        const choice = random.random().int(u32);
        const k = choice >> @intCast(r.guide_shift);
        const right = Render.first(r.lamps.items, choice);
        try testing.expect(r.guide.items[k] <= right and right <= r.guide.items[k + 1]);
    }
    // Cada una sale tanto como la luz que da.
    var last: f64 = 0;
    for (r.lamps.items) |lamp| {
        const until = @as(f64, @floatFromInt(lamp.until)) / 4_294_967_296.0;
        const area = m.length(m.cross(lamp.e1, lamp.e2)) * 0.5;
        try testing.expectApproxEqAbs(area * instances[lamp.instance].light_density, until - last, 1e-6);
        last = until;
    }
}

test "lo oculto y lo aplastado no entran en el árbol, y los demás conservan su número" {
    const r = open();
    defer close(r);
    var positions: [202]P = undefined;
    var triangles: [200][3]u32 = undefined;
    var shapes: [40]Shape = @splat(wall(&positions, &triangles));
    var instances: [40]Instance = @splat(std.mem.zeroInit(Instance, .{ .blas = @as(*const stage.Blas, @ptrFromInt(64)) }));
    for (&shapes, 0..) |*shape, i| {
        shape.position[2] = @floatFromInt(i);
        if (i % 3 == 0) shape.count = 0;
        if (i % 3 == 1) shape.scale[1] = 0;
    }
    r.load(&instances, &shapes, &day);
    var seen: [40]u32 = @splat(0);
    for (r.tree.nodes.?[0..r.tree.node_count]) |node| for (node.child) |child| {
        if (child != nodes.empty_child and child & nodes.leaf_bit != 0) seen[child & ~nodes.leaf_bit] += 1;
    };
    for (seen, 0..) |times, i| try testing.expectEqual(@intFromBool(i % 3 == 2), times);
    for (instances, 0..) |instance, i| try testing.expectEqual(i % 3 == 2, instance.light_density > 0);
    // Y sin nada que ver tampoco falla.
    r.load(&.{}, &.{}, &day);
    try testing.expectEqual(0, r.shown.lamp_count);
}

test "la separación entre planos no repite sitio en la caché" {
    for ([_]usize{ 1, 1024, 1280 * 720, 1920 * 1080, 803 * 451 }) |count| {
        const gap = Render.gapOf(count);
        try testing.expect(gap >= count and gap % 16 == 0);
        var seen: [64]bool = @splat(false);
        for (0..8) |plane| {
            const line = plane * gap * 4 / 64 % 64;
            try testing.expect(!seen[line]);
            seen[line] = true;
        }
    }
}
