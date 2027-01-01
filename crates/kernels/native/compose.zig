//! La composición: nodos que cambian la imagen entera, después de calcularla y antes del
//! acabado, con la luz todavía sin recortar.
//!
//! Lo que solo mira un punto se hace seguido, por tramos de fila que caben en la memoria
//! más rápida. Lo que mira alrededor (desenfocar, mover...) necesita antes la imagen
//! completa de lo que recibe. Las cuentas son de `compose.c`.

const std = @import("std");
const builtin = @import("builtin");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const drift = @import("drift.zig");
const wiring = @import("wiring.zig");
const lenses = @import("lens.zig");
const stage = @import("stage.zig");
const a = memory.a;
const must = memory.must;
const real = std.math.lossyCast;

pub const none = wiring.none;
pub const most = wiring.most;
pub const value_count = wiring.value_count;

// ------------------------------------------------------------------- nodos

pub const Op = enum(u32) { output, image, depth, color, shape, grade, balance, ramp, mix, math, key, flat, grain, blur, glow, edges, mosaic, lens, move, clip, object, mask, _ };
pub const op_count = @typeInfo(Op).@"enum".fields.len;
pub const Node = wiring.Node(Op, &kinds, true);

const Input = wiring.Input;
const part = [2]f32{ 0, 1 };
/// Sin conectar, la imagen de la escena.
const picture: Input = .{ .name = "Imagen" };

fn tint(name: []const u8, slot: u8, start: [3]f32) Input {
    return .{ .name = name, .slot = slot, .wide = true, .tint = true, .range = part, .start = start };
}
fn typed(name: []const u8, slot: u8, start: f32, range: ?[2]f32, speed: f32) Input {
    return .{ .name = name, .slot = slot, .fixed = true, .range = range, .speed = speed, .start = @splat(start) };
}
fn three(name: []const u8, slot: u8, start: f32, range: [2]f32) Input {
    return .{ .name = name, .slot = slot, .wide = true, .tint = true, .fixed = true, .range = range, .speed = 0.005, .start = @splat(start) };
}

/// En el orden de `Op`. Lo que se elige de `clip` y de `object` es su sitio en el montaje y el
/// número del objeto, los dos desde 1.
pub const kinds = [op_count]wiring.Kind{
    .{ .name = "Resultado", .inputs = &.{ picture, typed("Cuánto", 0, 1, part, 0.01) } },
    .{ .name = "Imagen de la escena" },
    .{ .name = "Distancia", .modes = &.{ "Recta", "Niebla", "Desde un sitio" }, .inputs = &.{
        typed("Desde (m)", 0, 2, .{ 0, 1e6 }, 0.05), typed("Hasta (m)", 1, 20, .{ 0, 1e6 }, 0.05),
    } },
    .{ .name = "Color", .inputs = &.{tint("Color", 0, .{ 0.8, 0.3, 0.1 })} },
    .{ .name = "Forma", .modes = &.{ "Óvalo", "Caja", "Franja" }, .inputs = &.{
        typed("X", 0, 0.5, null, 0.005),
        typed("Y", 1, 0.5, null, 0.005),
        typed("Ancho", 2, 0.6, .{ 0, 10 }, 0.005),
        typed("Alto", 3, 0.6, .{ 0, 10 }, 0.005),
        typed("Borde", 4, 0.3, part, 0.005),
    } },
    .{ .name = "Tono", .inputs = &.{
        picture,
        typed("Exposición", 0, 0, .{ -10, 10 }, 0.02),
        typed("Contraste", 1, 0, .{ -1, 1 }, 0.01),
        typed("Color", 2, 0, .{ -1, 1 }, 0.01),
        typed("Calidez", 3, 0, .{ -1, 1 }, 0.01),
        typed("Girar tono", 4, 0, .{ -180, 180 }, 0.5),
    } },
    .{ .name = "Sombras y luces", .inputs = &.{
        picture, three("Sombras", 0, 0, .{ -0.5, 0.5 }), three("Medios", 3, 1, .{ 0.2, 3 }), three("Luces", 6, 1, .{ 0, 4 }),
    } },
    .{ .name = "Degradado", .modes = &.{ "Suave", "Recto", "Corte" }, .inputs = &.{
        .{ .name = "Valor" }, typed("Desde", 0, 0, null, 0.01), typed("Hasta", 1, 1, null, 0.01), tint("Primero", 2, @splat(0)), tint("Último", 5, @splat(1)),
    } },
    .{ .name = "Mezclar", .modes = &.{ "Mezclar", "Multiplicar", "Sumar", "Restar", "Aclarar", "Superponer", "Diferencia" }, .inputs = &.{
        tint("Uno", 0, @splat(0.8)), tint("Otro", 3, @splat(0.1)), .{ .name = "Cuánto", .slot = 6, .range = part, .start = @splat(0.5) },
    } },
    .{ .name = "Cuenta", .modes = &.{ "Sumar", "Restar", "Multiplicar", "Dividir", "Elevar", "El menor", "El mayor" }, .inputs = &.{
        .{ .name = "Uno", .slot = 0, .start = @splat(1) }, .{ .name = "Otro", .slot = 1, .start = @splat(1) },
    } },
    .{ .name = "Buscar un color", .inputs = &.{
        picture,
        .{ .name = "Color", .slot = 0, .wide = true, .tint = true, .fixed = true, .range = part, .start = .{ 0, 1, 0 } },
        typed("Parecido", 3, 0.2, part, 0.005),
        typed("Borde", 4, 0.1, part, 0.005),
    } },
    .{ .name = "Tonos planos", .inputs = &.{ picture, typed("Pasos", 0, 5, .{ 1, 64 }, 0.05) } },
    .{ .name = "Grano", .inputs = &.{ picture, typed("Cuánto", 0, 0.15, .{ 0, 2 }, 0.005) } },
    .{ .name = "Desenfocar", .modes = &.{ "Todo", "A lo ancho", "A lo alto" }, .inputs = &.{
        picture, .{ .name = "Cuánto", .slot = 1, .range = part, .start = @splat(1) }, typed("Radio (%)", 0, 1, .{ 0, 50 }, 0.02),
    } },
    .{ .name = "Resplandor", .modes = &.{ "Halo", "Estrella", "Franja" }, .inputs = &.{
        picture,
        typed("Umbral", 0, 1, .{ 0, 100 }, 0.02),
        typed("Radio (%)", 1, 8, .{ 0, 50 }, 0.05),
        typed("Fuerza", 2, 0.5, .{ 0, 20 }, 0.01),
        .{ .name = "Tinte", .slot = 3, .wide = true, .tint = true, .fixed = true, .range = part, .start = @splat(1) },
    } },
    .{ .name = "Contornos", .modes = &.{ "De la imagen", "De la distancia" }, .inputs = &.{
        picture, typed("Grosor (%)", 0, 0.2, .{ 0, 5 }, 0.005), typed("Finura", 1, 0.5, part, 0.005),
    } },
    .{ .name = "Mosaico", .modes = &.{ "Cuadros", "Puntos" }, .inputs = &.{ picture, typed("Tamaño (%)", 0, 2, .{ 0.1, 50 }, 0.02) } },
    .{ .name = "Lente", .inputs = &.{
        picture, typed("Curvar", 0, 0, .{ -1, 1 }, 0.005), typed("Separar colores", 1, 0.2, part, 0.005), typed("Viñeta", 2, 0, part, 0.005),
    } },
    .{ .name = "Mover", .modes = &.{ "Nada fuera", "Repetir", "Espejo" }, .inputs = &.{
        picture, typed("X", 0, 0, .{ -10, 10 }, 0.002), typed("Y", 1, 0, .{ -10, 10 }, 0.002), typed("Girar", 2, 0, null, 0.5), typed("Escala", 3, 1, .{ 0.01, 100 }, 0.005),
    } },
    .{ .name = "Del montaje", .modes = &.{ "Imagen", "Silueta" }, .inputs = &.{typed("Cuál", 0, 0, .{ 0, 1e6 }, 1)} },
    .{ .name = "Objeto", .modes = &.{ "Lo que se ve", "Entero" }, .inputs = &.{typed("Cuál", 0, 0, .{ 0, 1e6 }, 1)} },
    .{ .name = "Máscara", .modes = &.{ "Al revés", "Luz", "Rojo", "Verde", "Azul" }, .inputs = &.{.{ .name = "Valor", .slot = 0, .wide = true }} },
};

/// Los que muestran algo que no sale de la escena ni de otro nodo. Su número no se anima.
pub fn refers(op: Op) bool {
    return op == .clip or op == .object;
}

fn whole(op: Op) bool {
    return switch (op) {
        .blur, .glow, .edges, .mosaic, .lens, .move => true,
        else => false,
    };
}

// ------------------------------------------------------------------ núcleos

/// Puntos que se hacen seguidos.
const run_length = 256;
const Lane = [run_length]f32;

const Span = extern struct {
    in: [4][3][*]const f32 = @splat(@splat(undefined)),
    out: [3][*]f32,
    depth: [*]const f32 = undefined,
    cover: [*]const f32 = undefined,
    v: [16]f32 = @splat(0),
    mode: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    seed: i32 = 0,
};

const Table = struct {
    step: *const fn (i32, i32, *const Span) callconv(.c) void,
    weigh: *const fn ([*]f32, [*]const [*]const f32, [*]const f32, i32, i32) callconv(.c) void,
    halve: *const fn ([*]f32, [*]const f32, i32) callconv(.c) void,
    twice: *const fn ([*]f32, [*]const f32, i32) callconv(.c) void,
    pick: *const fn ([*]f32, [*]const f32, [*]const f32, [*]const f32, i32, i32, i32, i32) callconv(.c) void,

    fn of(comptime suffix: []const u8) Table {
        var t: Table = undefined;
        inline for (std.meta.fields(Table)) |f| @field(t, f.name) = @extern(f.type, .{ .name = "edilpir_compose_" ++ f.name ++ "_" ++ suffix });
        return t;
    }

    fn best() Table {
        return if (builtin.cpu.arch == .x86_64 and drift.ready()) comptime of("wide") else comptime of("base");
    }
};

const above = 20;
const tone = 21;
const nearness = 22;
const outline = 23;

// ----------------------------------------------------------------- imágenes

/// Lo que hay entre el ojo y cada punto.
pub const Far = union(enum) {
    unknown,
    /// Lo que ha juntado el render.
    pixels: [*]const stage.Pixel,
    /// `near / z` de la vista de trabajo, y lo que mide media imagen a un metro.
    view: extern struct { z: [*]const f32, near: f32, tan_half_fov: f32 },
};

/// Una imagen que usan los nodos `clip` u `object`: `which` es lo que tienen elegido, y `mode`
/// solo cuenta en los objetos. Coincide con la de `src/render.rs`.
pub const Guest = extern struct {
    op: Op,
    mode: u32,
    which: u32,
    width: u32,
    height: u32,
    /// `0xAARRGGBB`, con el color sin oscurecer. Puede medir otra cosa que la escena.
    pixels: ?[*]const u32,

    fn serves(g: *const Guest, node: *const Node) bool {
        return g.op == node.op and real(f32, g.which) == node.values[0] and (node.op == .clip or g.mode == node.mode) and g.pixels != null and g.width > 0 and g.height > 0;
    }
};

/// Tres planos seguidos.
const Planes = struct {
    at: [*]f32,
    count: usize,

    fn row(p: Planes, k: usize, i: usize) [*]f32 {
        return p.at + p.count * k + i;
    }
};

/// Lo que se conserva de una imagen a otra, para no pedir memoria cada vez.
pub const Store = struct {
    free_: std.ArrayListUnmanaged([]align(64) f32) = .empty,

    pub fn deinit(s: *Store) void {
        for (s.free_.items) |i| a.free(i);
        s.free_.deinit(a);
        s.* = .{};
    }

    fn take(s: *Store, count: usize) []align(64) f32 {
        if (s.free_.pop()) |i| {
            if (i.len == count) return i;
            a.free(i);
            // Son de otra imagen: las demás tampoco valen.
            for (s.free_.items) |o| a.free(o);
            s.free_.clearRetainingCapacity();
        }
        return must(a.alignedAlloc(f32, 64, count));
    }

    fn give(s: *Store, i: []align(64) f32) void {
        must(s.free_.append(a, i));
    }
};

const Work = struct {
    table: Table,
    pool: ?*tasks.Pool,
    store: *Store,
    nodes: []const Node,
    w: usize,
    h: usize,
    seed: u32,
    guests: []const Guest,
    /// La luz de cada valor de sus colores.
    codes: *const [256]f32,
    /// La escena.
    source: Planes = undefined,
    depth: ?[]align(64) f32 = null,
    /// Imagen completa de cada nodo que la tiene.
    done: [most]?[]align(64) f32 = @splat(null),
    /// Los valores sin conectar, repetidos.
    fixed: []Lane = &.{},
    /// Dónde empiezan los de cada nodo.
    first: [most]u32 = undefined,

    fn count(w: *const Work) usize {
        return w.w * w.h;
    }

    fn planes(w: *const Work, i: []align(64) f32) Planes {
        return .{ .at = i.ptr, .count = w.count() };
    }

    fn image(w: *Work) []align(64) f32 {
        return w.store.take(w.count() * 3);
    }

    /// Los nodos que hay que calcular seguidos para tener uno: hasta los que ya están.
    fn chain(w: *const Work, top: usize) u64 {
        var mask = bit(top);
        var i = top + 1;
        while (i > 0) {
            i -= 1;
            if (mask & bit(i) == 0 or w.nodes[i].op == .image or whole(w.nodes[i].op) or w.done[i] != null) continue;
            for (w.nodes[i].links) |from| if (from != none) {
                mask |= bit(from);
            };
        }
        return mask;
    }

    /// Un trozo de fila de una entrada. Sin conectar, sus valores o la imagen de la escena.
    fn entry(w: *const Work, rows: *const [most][3][*]const f32, i: usize, k: usize, at: usize) [3][*]const f32 {
        const node = &w.nodes[i];
        if (node.known(k)) return rows[node.links[k]];
        const input = &kinds[@intFromEnum(node.op)].inputs[k];
        const slot = input.slot orelse return .{ w.source.row(0, at), w.source.row(1, at), w.source.row(2, at) };
        const own = w.fixed[w.first[i] + slot ..];
        return if (input.wide) .{ &own[0], &own[1], &own[2] } else @splat(&own[0]);
    }

    /// Calcula las filas de un nodo que no necesita ver alrededor.
    fn fill(w: *const Work, top: usize, out: Planes) void {
        const Task = struct { w: *const Work, top: usize, mask: u64, out: Planes };
        tasks.split(w.pool, w.h, 8, Task{ .w = w, .top = top, .mask = w.chain(top), .out = out }, struct {
            fn body(t: Task, _: usize, from: usize, to: usize) void {
                var room: [most][3]Lane = undefined;
                for (from..to) |y| {
                    var x: usize = 0;
                    while (x < t.w.w) : (x += run_length) t.w.tile(t.top, t.mask, t.out, &room, x, y);
                }
            }
        }.body);
    }

    fn tile(w: *const Work, top: usize, mask: u64, out: Planes, room: *[most][3]Lane, x: usize, y: usize) void {
        const n: usize = @min(run_length, w.w - x);
        const at = y * w.w + x;
        var rows: [most][3][*]const f32 = undefined;
        var left = mask;
        while (left != 0) : (left &= left - 1) {
            const i = @ctz(left);
            const node = &w.nodes[i];
            if (w.done[i]) |own| {
                for (&rows[i], 0..) |*r, k| r.* = w.planes(own).row(k, at);
                if (i != top) continue;
            } else if (node.op == .image) {
                for (&rows[i], 0..) |*r, k| r.* = w.source.row(k, at);
                if (i != top) continue;
            } else if (node.op == .color) {
                rows[i] = w.entry(&rows, i, 0, at);
                if (i != top) continue;
            }
            // El último va derecho a su sitio.
            var s: Span = .{ .out = undefined };
            for (&s.out, 0..) |*o, k| o.* = if (i == top) out.row(k, at) else &room[i][k];
            if (w.done[i] != null or node.op == .image or node.op == .color) {
                for (s.out, rows[i]) |o, r| @memcpy(o[0..n], r[0..n]);
                continue;
            }
            for (0..@min(kinds[@intFromEnum(node.op)].inputs.len, 3)) |k| {
                if (!kinds[@intFromEnum(node.op)].inputs[k].fixed) s.in[k] = w.entry(&rows, i, k, at);
            }
            if (node.op == .ramp) for (1..3) |k| {
                s.in[k] = w.entry(&rows, i, k + 2, at);
            };
            if (node.op == .output) s.in[1] = .{ w.source.row(0, at), w.source.row(1, at), w.source.row(2, at) };
            if (w.depth) |d| {
                s.depth = d.ptr + at;
                s.cover = d.ptr + w.count() + at;
            }
            s.mode = @intCast(node.mode);
            s.x = @intCast(x);
            s.y = @intCast(y);
            s.seed = @bitCast(w.seed *% 7919 +% @as(u32, i) *% 104729);
            s.v = w.ready(node);
            if (refers(node.op)) {
                w.visit(node, s.out, x, y, n);
            } else if (node.op == .mask) {
                for (0..n) |k| s.out[0][k] = switch (node.mode) {
                    0 => 1 - std.math.clamp(lit(s.in[0], k), 0, 1),
                    1 => lit(s.in[0], k),
                    else => s.in[0][@min(node.mode - 2, 2)][k],
                };
                for (s.out[1..]) |o| @memcpy(o[0..n], s.out[0][0..n]);
            } else
            // Sin distancia, todo está cerca.
            if (node.op == .depth and w.depth == null) {
                for (s.out) |o| @memset(o[0..n], 0);
            } else w.table.step(@intCast(@intFromEnum(node.op)), @intCast(n), &s);
            rows[i] = s.out;
        }
    }

    /// Un trozo de fila de una imagen de fuera. Si no está, negro.
    fn visit(w: *const Work, node: *const Node, out: [3][*]f32, x: usize, y: usize, n: usize) void {
        const g = for (w.guests) |*g| {
            if (g.serves(node)) break g;
        } else {
            for (out) |o| @memset(o[0..n], 0);
            return;
        };
        const row = g.pixels.? + (y * g.height / w.h) * g.width;
        const alone = node.op == .clip and node.mode == 0;
        for (0..n) |k| {
            const p = row[(x + k) * g.width / w.w];
            const cover = real(f32, p >> 24) / 255;
            for (out, [3]u5{ 16, 8, 0 }) |o, shift| o[k] = if (alone) (if (p >> 24 == 0) 0 else w.codes[p >> shift & 255]) else cover;
        }
    }

    /// Los números de un nodo como los quieren sus cuentas.
    fn ready(w: *const Work, node: *const Node) [16]f32 {
        const v = &node.values;
        const wide = real(f32, w.w);
        const tall = real(f32, w.h);
        var o: [16]f32 = @splat(0);
        switch (node.op) {
            .output => o[0] = v[0],
            .depth, .ramp => {
                o[0] = v[0];
                o[1] = 1 / nonzero(v[1] - v[0]);
                if (node.mode == 2 and node.op == .depth) o[1] = @abs(o[1]);
            },
            .shape => {
                const half = [2]f32{ @max(v[2] * wide * 0.5, 0.01), @max(v[3] * tall * 0.5, 0.01) };
                // El borde, en la dirección más corta, nunca es menor que un punto.
                const soft = @max(v[4], 1 / @min(half[0], half[1]));
                o[0..5].* = .{ v[0] * wide, v[1] * tall, 1 / half[0], 1 / half[1], 1 / soft };
            },
            .grade => {
                o[0..9].* = toned(v[0], v[2], v[3], v[4]);
                o[9] = std.math.exp2(v[1] * 1.5);
            },
            .balance => {
                o[0..3].* = v[0..3].*;
                for (0..3) |k| o[3 + k] = 1 / @max(v[3 + k], 0.05);
                o[6..9].* = v[6..9].*;
            },
            .key => {
                const sum = v[0] + v[1] + v[2] + 1e-4;
                for (0..3) |k| o[k] = v[k] / sum;
                o[3] = v[3];
                o[4] = 1 / @max(v[4], 1e-3);
            },
            .flat => {
                o[0] = v[0];
                o[1] = 1 / @max(v[0], 1);
            },
            .grain => o[0] = v[0],
            else => {},
        }
        return o;
    }

    // ------------------------------------------------- los que ven alrededor

    /// La imagen que recibe un nodo por una entrada, completa.
    fn full(w: *Work, i: usize, k: usize) Planes {
        const node = &w.nodes[i];
        if (!node.known(k)) return w.source;
        const from = node.links[k];
        if (w.nodes[from].op == .image) return w.source;
        if (w.done[from] == null) {
            const own = w.image();
            w.fill(from, w.planes(own));
            w.done[from] = own;
        }
        return w.planes(w.done[from].?);
    }

    fn solve(w: *Work, i: usize) void {
        const node = &w.nodes[i];
        const v = &node.values;
        const in = w.full(i, 0);
        const own = w.image();
        const out = w.planes(own);
        const tall = real(f32, w.h);
        switch (node.op) {
            .blur => {
                const sides = [3][2]f32{ .{ 1, 1 }, .{ 1, 0 }, .{ 0, 1 } };
                const side = sides[@min(node.mode, 2)];
                const radius = v[0] * 0.01 * tall;
                if (node.known(1)) w.soften(in, w.full(i, 1), out, radius, side) else {
                    const r = radius * std.math.clamp(v[1], 0, 1);
                    w.blur(in, out, .{ r * side[0], r * side[1] });
                }
            },
            .glow => w.shine(node, in, out),
            .edges => w.trace(node, in, out),
            .mosaic => w.tiles(node, in, out),
            .lens, .move => w.warp(node, in, out),
            else => unreachable,
        }
        w.done[i] = own;
    }

    /// Suaviza los tres planos. `sigma` es lo que se extiende a lo ancho y a lo alto.
    fn blur(w: *Work, in: Planes, out: Planes, sigma: [2]f32) void {
        // En una imagen reducida cuesta lo mismo extenderlo mucho que poco. Lo que ya se
        // extiende al reducir y ampliar se descuenta.
        const least = @min(if (sigma[0] > 0) sigma[0] else sigma[1], if (sigma[1] > 0) sigma[1] else sigma[0]);
        if (!(least > 0.05)) return w.copy(in, out);
        const ways = [2]bool{ sigma[0] > 0, sigma[1] > 0 };
        var sizes: [12][2]usize = undefined;
        sizes[0] = .{ w.w, w.h };
        var level: usize = 0;
        while (level + 1 < sizes.len and std.math.pow(f32, 4, real(f32, level + 1)) * 2.9 < least * least and @min(if (ways[0]) sizes[level][0] else 8, if (ways[1]) sizes[level][1] else 8) >= 8) : (level += 1) {
            for (&sizes[level + 1], sizes[level], ways) |*s, big, way| s.* = if (way) (big + 1) / 2 else big;
        }
        const step = std.math.pow(f32, 2, real(f32, level));
        const lost = 0.5 * (step * step - 1);
        var taps: [2]Taps = undefined;
        for (&taps, sigma) |*t, s| t.* = .init(if (s > 0) @sqrt(@max(s * s - lost, 0)) / step else 0);
        defer for (&taps) |*t| t.deinit();
        var small = in;
        var held: ?[]align(64) f32 = null;
        for (1..level + 1) |l| {
            const next = must(a.alignedAlloc(f32, 64, sizes[l][0] * sizes[l][1] * 3));
            const to: Planes = .{ .at = next.ptr, .count = sizes[l][0] * sizes[l][1] };
            w.each(Shrink{ .t = &w.table, .in = small, .out = to, .big = sizes[l - 1], .small = sizes[l], .ways = ways }, sizes[l][1]);
            if (held) |o| a.free(o);
            held = next;
            small = to;
        }
        const size = sizes[level];
        const between = must(a.alignedAlloc(f32, 64, size[0] * size[1] * 3));
        defer a.free(between);
        const middle: Planes = .{ .at = between.ptr, .count = size[0] * size[1] };
        w.each(Smooth{ .t = &w.table, .in = small, .out = middle, .size = size, .taps = &taps[0], .down = false }, size[1]);
        if (level == 0) {
            w.each(Smooth{ .t = &w.table, .in = middle, .out = out, .size = size, .taps = &taps[1], .down = true }, size[1]);
            return;
        }
        w.each(Smooth{ .t = &w.table, .in = middle, .out = small, .size = size, .taps = &taps[1], .down = true }, size[1]);
        var l = level;
        while (l > 0) : (l -= 1) {
            const next: ?[]align(64) f32 = if (l == 1) null else must(a.alignedAlloc(f32, 64, sizes[l - 1][0] * sizes[l - 1][1] * 3));
            const to: Planes = if (next) |o| .{ .at = o.ptr, .count = sizes[l - 1][0] * sizes[l - 1][1] } else out;
            w.each(Enlarge{ .t = &w.table, .in = small, .out = to, .small = sizes[l], .big = sizes[l - 1], .ways = ways }, sizes[l - 1][1]);
            a.free(held.?);
            held = next;
            small = to;
        }
    }

    /// Reparte las filas de los tres planos.
    fn each(w: *const Work, job: anytype, rows: usize) void {
        const Job = @TypeOf(job);
        tasks.split(w.pool, rows * 3, 8, job, struct {
            fn body(j: Job, _: usize, from: usize, to: usize) void {
                for (from..to) |i| j.row(i / 3, i % 3);
            }
        }.body);
    }

    fn copy(w: *const Work, in: Planes, out: Planes) void {
        const Task = struct { in: Planes, out: Planes };
        tasks.split(w.pool, w.count() * 3, 1 << 16, Task{ .in = in, .out = out }, struct {
            fn body(t: Task, _: usize, from: usize, to: usize) void {
                @memcpy(t.out.at[from..to], t.in.at[from..to]);
            }
        }.body);
    }

    /// Desenfoca cada punto lo que diga otra imagen: entre dos de varios desenfoques.
    fn soften(w: *Work, in: Planes, how: Planes, out: Planes, radius: f32, side: [2]f32) void {
        const parts = [levels]f32{ 0.125, 0.3, 0.6, 1 };
        var blurred: [levels][]align(64) f32 = undefined;
        for (&blurred, parts) |*b, p| {
            b.* = w.image();
            w.blur(in, w.planes(b.*), .{ radius * p * side[0], radius * p * side[1] });
        }
        defer for (blurred) |b| w.store.give(b);
        const Task = struct { how: Planes, from: [levels + 1][*]const f32, parts: [levels + 1]f32, out: Planes };
        var t: Task = .{ .how = how, .from = undefined, .parts = undefined, .out = out };
        t.from[0] = in.at;
        t.parts[0] = 0;
        for (blurred, parts, 1..) |b, p, k| {
            t.from[k] = b.ptr;
            t.parts[k] = p;
        }
        tasks.split(w.pool, w.count(), 4096, t, struct {
            fn body(own: Task, _: usize, from: usize, to: usize) void {
                const n = own.out.count;
                for (from..to) |i| {
                    const x = std.math.clamp(own.how.at[i] * 0.2126 + own.how.at[n + i] * 0.7152 + own.how.at[2 * n + i] * 0.0722, 0, 1);
                    var k: usize = 1;
                    while (k < levels and x > own.parts[k]) k += 1;
                    const f = (x - own.parts[k - 1]) / (own.parts[k] - own.parts[k - 1]);
                    for (0..3) |c| {
                        const p = own.from[k - 1][c * n + i];
                        own.out.at[c * n + i] = p + (own.from[k][c * n + i] - p) * f;
                    }
                }
            }
        }.body);
    }

    /// Lo que deslumbra se extiende, y se suma.
    fn shine(w: *Work, node: *const Node, in: Planes, out: Planes) void {
        const v = &node.values;
        const bright = w.image();
        defer w.store.give(bright);
        const from = w.planes(bright);
        const Bright = struct { w: *const Work, in: Planes, out: Planes, v: [16]f32 };
        var first: [16]f32 = @splat(0);
        first[0..4].* = .{ v[0], v[3], v[4], v[5] };
        tasks.split(w.pool, w.count(), 8192, Bright{ .w = w, .in = in, .out = from, .v = first }, struct {
            fn body(t: Bright, _: usize, at: usize, to: usize) void {
                var s: Span = .{ .out = undefined, .v = t.v };
                for (&s.out, &s.in[0], 0..) |*o, *i, k| {
                    o.* = t.out.row(k, at);
                    i.* = t.in.row(k, at);
                }
                t.w.table.step(above, @intCast(to - at), &s);
            }
        }.body);
        const radius = v[1] * 0.01 * real(f32, w.h);
        const spread = w.image();
        defer w.store.give(spread);
        const glow = w.planes(spread);
        w.copy(in, out);
        if (node.mode == 0) {
            // Uno muy extendido y otros más juntos: como la luz en una lente.
            for ([4]f32{ 0.06, 0.18, 0.45, 1 }, [4]f32{ 0.3, 0.3, 0.25, 0.15 }) |r, share| {
                w.blur(from, glow, @splat(radius * r));
                w.add(glow, out, v[2] * share);
            }
            return;
        }
        // Rayos: cada pasada llega cuatro veces más lejos que la anterior.
        const ways: []const [2]i32 = if (node.mode == 1) &.{ .{ 1, 1 }, .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 } } else &.{ .{ 1, 0 }, .{ -1, 0 } };
        const other = w.image();
        defer w.store.give(other);
        const keep = std.math.pow(f32, 0.02, 1 / @max(radius * 2, 1));
        for (ways) |way| {
            var now = from;
            var next = glow;
            var reach: i32 = 1;
            var total: f32 = 1;
            while (real(f32, reach) < radius * 2 or reach == 1) : (reach *= 4) {
                var rays: Rays = .{ .t = &w.table, .in = now, .out = next, .size = .{ w.w, w.h }, .way = .{ way[0] * reach, way[1] * reach }, .weights = undefined };
                for (&rays.weights, 0..) |*x, k| x.* = std.math.pow(f32, keep, real(f32, reach) * real(f32, k));
                total *= rays.weights[0] + rays.weights[1] + rays.weights[2] + rays.weights[3];
                w.each(rays, w.h);
                const last = now;
                now = next;
                next = if (last.at == from.at) w.planes(other) else last;
            }
            // Un rayo no reparte la luz como un halo: se queda en una línea.
            w.add(now, out, v[2] * @min(8 / total, 1));
        }
    }

    fn add(w: *const Work, in: Planes, out: Planes, share: f32) void {
        const Task = struct { t: *const Table, in: Planes, out: Planes, share: f32 };
        tasks.split(w.pool, w.count() * 3, 1 << 14, Task{ .t = &w.table, .in = in, .out = out, .share = share }, struct {
            fn body(t: Task, _: usize, from: usize, to: usize) void {
                var at = from;
                while (at < to) : (at += run_length) {
                    const n: usize = @min(run_length, to - at);
                    var sum: Lane = undefined;
                    t.t.weigh(&sum, &.{ t.out.at + at, t.in.at + at }, &.{ 1, t.share }, 2, @intCast(n));
                    @memcpy(t.out.at[at..][0..n], sum[0..n]);
                }
            }
        }.body);
    }

    /// Líneas donde la imagen, o la distancia, cambia de golpe.
    fn trace(w: *Work, node: *const Node, in: Planes, out: Planes) void {
        const by_depth = node.mode == 1;
        if (by_depth and w.depth == null) return w.clear(out);
        const reach: usize = @intFromFloat(std.math.clamp(@round(node.values[0] * 0.01 * real(f32, w.h) * 0.5), 1, 200));
        const wide = w.w + 2 * reach;
        const map = must(a.alloc(f32, wide * w.h));
        defer a.free(map);
        const fine = std.math.clamp(node.values[1], 0, 1);
        const Task = struct { w: *const Work, map: [*]f32, wide: usize, reach: usize, in: Planes, out: Planes, op: i32, v: [16]f32 };
        var t: Task = .{ .w = w, .map = map.ptr, .wide = wide, .reach = reach, .in = in, .out = out, .op = if (by_depth) nearness else tone, .v = @splat(0) };
        // Con más finura basta un cambio menor.
        const from = if (by_depth) 0.3 * std.math.exp2(-7 * fine) else 0.8 * std.math.exp2(-4.5 * fine);
        t.v[0] = from;
        t.v[1] = 1 / from;
        tasks.split(w.pool, w.h, 8, t, struct {
            fn body(own: Task, _: usize, top: usize, end: usize) void {
                const n = own.w.w;
                for (top..end) |y| {
                    const line = own.map[y * own.wide ..][0..own.wide];
                    var s: Span = .{ .out = .{ line.ptr + own.reach, undefined, undefined } };
                    for (&s.in[0], 0..) |*i, k| i.* = own.in.row(k, y * n);
                    if (own.w.depth) |d| {
                        s.depth = d.ptr + y * n;
                        s.cover = d.ptr + own.w.count() + y * n;
                    }
                    own.w.table.step(own.op, @intCast(n), &s);
                    @memset(line[0..own.reach], line[own.reach]);
                    @memset(line[own.reach + n ..], line[own.reach + n - 1]);
                }
            }
        }.body);
        tasks.split(w.pool, w.h, 8, t, struct {
            fn body(own: Task, _: usize, top: usize, end: usize) void {
                for (top..end) |y| {
                    var s: Span = .{ .out = undefined, .v = own.v, .mode = @intFromBool(own.op == nearness) };
                    for ([3]usize{ y -| own.reach, y, @min(y + own.reach, own.w.h - 1) }, s.in[0..3]) |from_row, *i| {
                        for (i, 0..) |*p, k| p.* = own.map + from_row * own.wide + k * own.reach;
                    }
                    for (&s.out, 0..) |*o, k| o.* = own.out.row(k, y * own.w.w);
                    own.w.table.step(outline, @intCast(own.w.w), &s);
                }
            }
        }.body);
    }

    fn clear(w: *const Work, out: Planes) void {
        @memset(out.at[0 .. w.count() * 3], 0);
    }

    /// Cada cuadro, de su color medio; o un punto tan grande como luz tenga.
    fn tiles(w: *Work, node: *const Node, in: Planes, out: Planes) void {
        const side: usize = @intFromFloat(std.math.clamp(@round(node.values[0] * 0.01 * real(f32, w.h)), 1, 16384));
        const Task = struct { w: *const Work, side: usize, in: Planes, out: Planes, dots: bool };
        const t: Task = .{ .w = w, .side = side, .in = in, .out = out, .dots = node.mode == 1 };
        tasks.split(w.pool, (w.h + side - 1) / side, 1, t, struct {
            fn body(own: Task, _: usize, from: usize, to: usize) void {
                const width = own.w.w;
                for (from..to) |r| {
                    const y0 = r * own.side;
                    const y1 = @min(y0 + own.side, own.w.h);
                    var x0: usize = 0;
                    while (x0 < width) : (x0 += own.side) {
                        const x1 = @min(x0 + own.side, width);
                        var mean: [3]f32 = undefined;
                        for (&mean, 0..) |*m, k| {
                            var sum: f32 = 0;
                            for (y0..y1) |y| for (own.in.row(k, y * width)[x0..x1]) |c| {
                                sum += c;
                            };
                            m.* = sum / real(f32, (x1 - x0) * (y1 - y0));
                        }
                        const light = mean[0] * 0.2126 + mean[1] * 0.7152 + mean[2] * 0.0722;
                        const half = real(f32, own.side) * 0.5;
                        const radius = half * 1.42 * @sqrt(std.math.clamp(light, 0, 1));
                        for (y0..y1) |y| for (0..3) |k| {
                            const line = own.out.row(k, y * width);
                            if (!own.dots) {
                                @memset(line[x0..x1], mean[k]);
                                continue;
                            }
                            // Lo que no cabe en el tamaño del punto lo pone su color.
                            const color = if (light > 1) mean[k] else mean[k] / @max(light, 1e-3);
                            const dy = real(f32, y - y0) + 0.5 - half;
                            for (line[x0..x1], 0..) |*o, i| {
                                const dx = real(f32, i) + 0.5 - half;
                                o.* = color * std.math.clamp(radius - @sqrt(dx * dx + dy * dy) + 0.5, 0, 1);
                            }
                        };
                    }
                }
            }
        }.body);
    }

    /// Lo que se lee de otro sitio de la imagen: una lente, o moverla.
    fn warp(w: *Work, node: *const Node, in: Planes, out: Planes) void {
        const Task = struct { w: *const Work, in: Planes, out: Planes, node: *const Node };
        tasks.split(w.pool, w.h, 8, Task{ .w = w, .in = in, .out = out, .node = node }, struct {
            fn body(t: Task, _: usize, from: usize, to: usize) void {
                const v = &t.node.values;
                const cx = real(f32, t.w.w) * 0.5;
                const cy = real(f32, t.w.h) * 0.5;
                const corner = 1 / (cx * cx + cy * cy);
                const angle = v[2] * std.math.pi / 180.0;
                const zoom = 1 / @max(v[3], 1e-4);
                const cos = @cos(angle) * zoom;
                const sin = @sin(angle) * zoom;
                var xs: Lane = undefined;
                var ys: Lane = undefined;
                for (from..to) |y| {
                    const dy = real(f32, y) + 0.5 - cy;
                    var x: usize = 0;
                    while (x < t.w.w) : (x += run_length) {
                        const n: usize = @min(run_length, t.w.w - x);
                        const count_: i32 = @intCast(n);
                        for (0..3) |k| {
                            const o = t.out.row(k, y * t.w.w + x);
                            if (t.node.op == .move) {
                                const ox = v[0] * real(f32, t.w.w);
                                const oy = v[1] * real(f32, t.w.h);
                                for (xs[0..n], ys[0..n], 0..) |*px, *py, i| {
                                    const dx = real(f32, x + i) + 0.5 - cx - ox;
                                    px.* = dx * cos + (dy - oy) * sin + cx - 0.5;
                                    py.* = (dy - oy) * cos - dx * sin + cy - 0.5;
                                }
                                t.w.table.pick(o, t.in.row(k, 0), &xs, &ys, @intCast(t.w.w), @intCast(t.w.h), @intCast(t.node.mode), count_);
                                continue;
                            }
                            // Cada color se dobla un poco distinto.
                            const own = 1 + v[1] * 0.02 * (1 - real(f32, k));
                            var shade: Lane = undefined;
                            for (xs[0..n], ys[0..n], shade[0..n], 0..) |*px, *py, *s, i| {
                                const dx = real(f32, x + i) + 0.5 - cx;
                                const r = (dx * dx + dy * dy) * corner;
                                // Al abombar, las esquinas quedan en las esquinas.
                                const bend = (1 + v[0] * 0.5 * r) / (1 + @max(v[0], 0) * 0.5) * own;
                                px.* = dx * bend + cx - 0.5;
                                py.* = dy * bend + cy - 0.5;
                                s.* = 1 / (1 + v[2] * 1.5 * r);
                            }
                            t.w.table.pick(o, t.in.row(k, 0), &xs, &ys, @intCast(t.w.w), @intCast(t.w.h), 3, count_);
                            if (v[2] > 0) for (o[0..n], shade[0..n]) |*c, s| {
                                c.* *= s * s;
                            };
                        }
                    }
                }
            }
        }.body);
    }
};

const levels = 4;

fn lit(c: [3][*]const f32, k: usize) f32 {
    return c[0][k] * 0.2126 + c[1][k] * 0.7152 + c[2][k] * 0.0722;
}

inline fn bit(i: usize) u64 {
    return @as(u64, 1) << @intCast(i);
}

fn nonzero(x: f32) f32 {
    return if (@abs(x) < 1e-6) 1e-6 else x;
}

/// La matriz de exposición, viveza, calidez y giro del tono.
fn toned(exposure: f32, vivid: f32, warmth: f32, turn: f32) [9]f32 {
    const luma = [3]f32{ 0.2126, 0.7152, 0.0722 };
    // Girar alrededor del gris y después dejar la misma luz.
    const angle = turn * std.math.pi / 180.0;
    const c = @cos(angle);
    const s = @sin(angle) / @sqrt(3.0);
    const t = (1 - c) / 3;
    var m: [9]f32 = .{ c + t, t - s, t + s, t + s, c + t, t - s, t - s, t + s, c + t };
    var warm = [3]f32{ 1 + 0.3 * warmth, 1, 1 - 0.3 * warmth };
    const light = warm[0] * luma[0] + warm[1] * luma[1] + warm[2] * luma[2];
    const gain = std.math.exp2(exposure);
    for (&warm) |*x| x.* *= gain / light;
    // Lo que aporta cada color a la luz después de girar.
    var kept: [3]f32 = undefined;
    for (&kept, 0..) |*k, j| k.* = luma[0] * m[j] + luma[1] * m[3 + j] + luma[2] * m[6 + j];
    for (0..3) |i| for (0..3) |j| {
        const x = m[i * 3 + j] + luma[j] - kept[j];
        m[i * 3 + j] = (luma[j] + (x - luma[j]) * (1 + vivid)) * warm[i];
    };
    return m;
}

/// Los pesos de una campana.
const Taps = struct {
    reach: usize,
    weights: []f32,

    fn init(sigma: f32) Taps {
        const reach: usize = @intFromFloat(std.math.clamp(@ceil(sigma * 3), 0, 4096));
        const t: Taps = .{ .reach = reach, .weights = must(a.alloc(f32, reach * 2 + 1)) };
        var sum: f32 = 0;
        for (t.weights, 0..) |*x, i| {
            const d = real(f32, i) - real(f32, reach);
            x.* = if (sigma > 0) @exp(-d * d / (2 * sigma * sigma)) else 1;
            sum += x.*;
        }
        for (t.weights) |*x| x.* /= sum;
        return t;
    }

    fn deinit(t: *Taps) void {
        a.free(t.weights);
    }
};

/// Una dirección de un desenfoque.
const Smooth = struct {
    t: *const Table,
    in: Planes,
    out: Planes,
    size: [2]usize,
    taps: *const Taps,
    down: bool,

    fn row(s: Smooth, y: usize, k: usize) void {
        const w = s.size[0];
        const out = s.out.row(k, y * w);
        const r = s.taps.reach;
        if (r == 0) return @memcpy(out[0..w], s.in.row(k, y * w)[0..w]);
        const length = s.taps.weights.len;
        // Por grupos, para no necesitar sitio para muchas filas.
        const group = 64;
        var rows: [group][*]const f32 = undefined;
        if (s.down) {
            var from: usize = 0;
            while (from < length) : (from += group) {
                const n: usize = @min(group, length - from);
                for (rows[0..n], from..) |*p, i| p.* = s.in.row(k, @min((y + i) -| r, s.size[1] - 1) * w);
                s.sum(out[0..w], rows[0..n], s.taps.weights[from..][0..n], from == 0);
            }
            return;
        }
        // Con los bordes repetidos por los lados.
        var room: [run_length + 2 * 1024]f32 = undefined;
        const line = s.in.row(k, y * w);
        var x: usize = 0;
        while (x < w) : (x += run_length) {
            const count: usize = @min(run_length, w - x);
            var from: usize = 0;
            while (from < length) : (from += group) {
                const n: usize = @min(group, length - from);
                // Lo que cae en este grupo empieza en x + from - r.
                for (room[0 .. count + n], 0..) |*p, i| p.* = line[@min((x + from + i) -| r, w - 1)];
                for (rows[0..n], 0..) |*p, i| p.* = room[i..].ptr;
                s.sum(out[x..][0..count], rows[0..n], s.taps.weights[from..][0..n], from == 0);
            }
        }
    }

    fn sum(s: Smooth, out: []f32, rows: []const [*]const f32, weights: []const f32, first: bool) void {
        if (first) return s.t.weigh(out.ptr, rows.ptr, weights.ptr, @intCast(rows.len), @intCast(out.len));
        var own: Lane = undefined;
        var at: usize = 0;
        while (at < out.len) : (at += run_length) {
            const n: usize = @min(run_length, out.len - at);
            var moved: [64][*]const f32 = undefined;
            for (moved[0..rows.len], rows) |*m, r| m.* = r + at;
            s.t.weigh(&own, &moved, weights.ptr, @intCast(rows.len), @intCast(n));
            for (out[at..][0..n], own[0..n]) |*o, x| o.* += x;
        }
    }
};

/// La mitad de grande.
const Shrink = struct {
    t: *const Table,
    in: Planes,
    out: Planes,
    big: [2]usize,
    small: [2]usize,
    ways: [2]bool,

    fn row(s: Shrink, y: usize, k: usize) void {
        const w = s.big[0];
        var rows: [4][*]const f32 = undefined;
        for (&rows, 0..) |*p, i| p.* = s.in.row(k, if (s.ways[1]) @min((2 * y + i) -| 1, s.big[1] - 1) * w else y * w);
        const out = s.out.row(k, y * s.small[0]);
        if (!s.ways[0]) return s.t.weigh(out, &rows, &.{ 0.125, 0.375, 0.375, 0.125 }, 4, @intCast(w));
        var x: usize = 0;
        while (x < s.small[0]) : (x += run_length / 2) {
            const n: usize = @min(run_length / 2, s.small[0] - x);
            var room: [run_length + 3]f32 = undefined;
            const from = 2 * x;
            // Uno de más por delante y dos por detrás, si los hay.
            const own: usize = @min(2 * n, w - from);
            s.t.weigh(room[1..].ptr, &.{ rows[0] + from, rows[1] + from, rows[2] + from, rows[3] + from }, &.{ 0.125, 0.375, 0.375, 0.125 }, 4, @intCast(own));
            room[0] = if (from == 0) room[1] else s.across(&rows, from - 1);
            for (own + 1..2 * n + 3) |i| room[i] = s.across(&rows, @min(from + i - 1, w - 1));
            s.t.halve(out + x, room[1..].ptr, @intCast(n));
        }
    }

    fn across(_: Shrink, rows: *const [4][*]const f32, x: usize) f32 {
        return rows[0][x] * 0.125 + rows[1][x] * 0.375 + rows[2][x] * 0.375 + rows[3][x] * 0.125;
    }
};

/// El doble de grande.
const Enlarge = struct {
    t: *const Table,
    in: Planes,
    out: Planes,
    small: [2]usize,
    big: [2]usize,
    ways: [2]bool,

    fn row(s: Enlarge, y: usize, k: usize) void {
        const w = s.small[0];
        const next = if (y % 2 == 1) @min(y / 2 + 1, s.small[1] - 1) else (y / 2) -| 1;
        const near = s.in.row(k, (if (s.ways[1]) y / 2 else y) * w);
        const far = s.in.row(k, (if (s.ways[1]) next else y) * w);
        const out = s.out.row(k, y * s.big[0]);
        if (!s.ways[0]) return s.t.weigh(out, &.{ near, far }, &.{ 0.75, 0.25 }, 2, @intCast(w));
        var x: usize = 0;
        while (x < w) : (x += run_length / 2) {
            const n: usize = @min(run_length / 2, w - x);
            var room: [run_length / 2 + 2]f32 = undefined;
            s.t.weigh(room[1..].ptr, &.{ near + x, far + x }, &.{ 0.75, 0.25 }, 2, @intCast(n));
            const before = x -| 1;
            const after = @min(x + n, w - 1);
            room[0] = near[before] * 0.75 + far[before] * 0.25;
            room[n + 1] = near[after] * 0.75 + far[after] * 0.25;
            var wide: Lane = undefined;
            s.t.twice(&wide, room[1..].ptr, @intCast(n));
            const count: usize = @min(2 * n, s.big[0] - 2 * x);
            @memcpy(out[2 * x ..][0..count], wide[0..count]);
        }
    }
};

/// Suma cuatro copias, cada una más lejos y más floja.
const Rays = struct {
    t: *const Table,
    in: Planes,
    out: Planes,
    size: [2]usize,
    way: [2]i32,
    weights: [4]f32,

    fn row(s: Rays, y: usize, k: usize) void {
        const w: i64 = @intCast(s.size[0]);
        const out = s.out.row(k, y * s.size[0])[0..s.size[0]];
        s.t.weigh(out.ptr, &.{s.in.row(k, y * s.size[0])}, &.{s.weights[0]}, 1, @intCast(w));
        for (s.weights[1..], 1..) |weight, i| {
            const dx = s.way[0] * @as(i64, @intCast(i));
            const line = @as(i64, @intCast(y)) + s.way[1] * @as(i64, @intCast(i));
            if (line < 0 or line >= s.size[1] or @abs(dx) >= w) continue;
            const from: usize = @intCast(@max(-dx, 0));
            const to: usize = @intCast(@min(w - dx, w));
            const in = s.in.row(k, @as(usize, @intCast(line)) * s.size[0] + @as(usize, @intCast(@as(i64, @intCast(from)) + dx)));
            for (out[from..to], in[0 .. to - from]) |*o, x| o.* += x * weight;
        }
    }
};

// ----------------------------------------------------------------- la imagen

/// Lo que se le hace a una imagen. Vacío, nada.
pub const Plan = struct {
    nodes: []const Node = &.{},
    /// Para lo que cambia en cada fotograma.
    frame: u32 = 0,
    far: Far = .unknown,
    guests: []const Guest = &.{},

    pub fn needsDepth(p: Plan) bool {
        return for (p.nodes) |*n| {
            if (n.op == .depth or n.op == .edges and n.mode == 1) break true;
        } else false;
    }

    /// Si al final sale lo mismo que entra.
    pub fn isIdle(p: Plan) bool {
        if (p.nodes.len == 0) return true;
        const end = &p.nodes[p.nodes.len - 1];
        return !(end.values[0] > 0) or !end.known(0) or p.nodes[end.links[0]].op == .image;
    }
};

/// Hace los nodos sobre una imagen. Lo que devuelve son tres planos de `store`, que hay que
/// devolverle con `giveBack`.
pub fn run(plan: Plan, pool: ?*tasks.Pool, store: *Store, source: lenses.Source, width: usize, height: usize) []align(64) f32 {
    var room: [most]Node = undefined;
    const nodes = room[0..plan.nodes.len];
    for (nodes, plan.nodes) |*n, from| n.* = tame(from);
    const codes = if (plan.guests.len > 0) lenses.guess() else undefined;
    var w: Work = .{ .guests = plan.guests, .codes = &codes, .table = .best(), .pool = pool, .store = store, .nodes = nodes, .w = width, .h = height, .seed = plan.frame };
    const last = nodes.len - 1;
    const scene = w.image();
    w.source = w.planes(scene);
    const Open = struct { from: lenses.Source, out: Planes, far: Far, depth: ?[*]f32, w: usize, h: usize };
    if (plan.needsDepth() and plan.far != .unknown) w.depth = store.take(w.count() * 3);
    tasks.split(pool, height, 8, Open{ .from = source, .out = w.source, .far = plan.far, .depth = if (w.depth) |d| d.ptr else null, .w = width, .h = height }, struct {
        fn body(t: Open, _: usize, from: usize, to: usize) void {
            for (from * t.w..to * t.w) |i| {
                const c = t.from.at(i);
                inline for (0..3) |k| t.out.at[k * t.out.count + i] = c[k];
            }
            if (t.depth) |d| for (from..to) |y| for (y * t.w..(y + 1) * t.w, 0..) |i, x| {
                d[i], d[t.out.count + i] = measure(t.far, i, x, y, t.w, t.h);
            };
        }
    }.body);

    // ---- los valores que no vienen de otro nodo
    var total: usize = 0;
    for (nodes, w.first[0..nodes.len]) |*node, *f| {
        f.* = @intCast(total);
        for (kinds[@intFromEnum(node.op)].inputs) |i| if (i.slot) |s| {
            total = @max(total, f.* + s + @as(usize, if (i.wide) 3 else 1));
        };
    }
    w.fixed = must(a.alloc(Lane, total));
    defer a.free(w.fixed);
    for (nodes, 0..) |*node, i| {
        const end = if (i == last) total else w.first[i + 1];
        for (w.fixed[w.first[i]..end], node.values[0 .. end - w.first[i]]) |*lane, v| @memset(lane, v);
    }

    // ---- cuáles hacen falta, y hasta cuándo
    var needed = bit(last);
    var until: [most]usize = @splat(0);
    var i = last + 1;
    while (i > 0) {
        i -= 1;
        if (needed & bit(i) == 0) continue;
        for (nodes[i].links) |from| if (from != none) {
            needed |= bit(from);
            // Lo que sigue seguido se vuelve a calcular con quien lo use.
            until[from] = @max(until[from], if (whole(nodes[i].op)) i else until[i]);
        };
        if (i == last) for (nodes[i].links) |from| if (from != none) {
            until[from] = last;
        };
    }
    for (nodes, 0..) |*node, k| {
        if (needed & bit(k) == 0 or !whole(node.op)) continue;
        w.solve(k);
        for (0..k) |j| if (until[j] <= k) if (w.done[j]) |own| {
            store.give(own);
            w.done[j] = null;
        };
    }
    const out = w.image();
    w.fill(last, w.planes(out));
    for (w.done) |d| if (d) |own| store.give(own);
    if (w.depth) |d| store.give(d);
    store.give(scene);
    return out;
}

/// Con cada valor entre los que admite: los de un archivo pueden ser cualquiera.
fn tame(from: Node) Node {
    var node = from;
    for (kinds[@intFromEnum(node.op)].inputs) |i| if (i.slot) |s| {
        const range = i.range orelse [2]f32{ -1e4, 1e4 };
        for (node.values[s..][0..if (i.wide) 3 else 1]) |*v| v.* = std.math.clamp(v.*, range[0], range[1]);
    };
    return node;
}

pub fn giveBack(store: *Store, image: []align(64) f32) void {
    store.give(image);
}

/// La distancia media a lo que se ve en un punto, y qué parte de él no es cielo.
fn measure(far: Far, i: usize, x: usize, y: usize, w: usize, h: usize) struct { f32, f32 } {
    switch (far) {
        .unknown => return .{ 0, 0 },
        .pixels => |pixels| {
            const p = &pixels[i];
            if (!(p.hits > 0)) return .{ 0, 0 };
            return .{ p.depth / p.hits, @min(p.hits / @max(p.count, 1), 1) };
        },
        .view => |v| {
            const z = v.z[i];
            if (!(z > 0)) return .{ 0, 0 };
            // Hasta el ojo, y no hasta su plano, como en el render.
            const unit = 2 * v.tan_half_fov / real(f32, h);
            const dx = (real(f32, x) + 0.5 - real(f32, w) * 0.5) * unit;
            const dy = (real(f32, y) + 0.5 - real(f32, h) * 0.5) * unit;
            return .{ v.near / z * @sqrt(1 + dx * dx + dy * dy), 1 };
        },
    }
}

pub fn check(nodes: [*]const Node, count: usize) callconv(.c) bool {
    return Node.check(nodes[0..count]);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const Bench = struct {
    store: Store = .{},
    light: [][4]f32,
    w: usize,
    h: usize,

    fn init(w: usize, h: usize) !Bench {
        return .{ .light = try testing.allocator.alloc([4]f32, w * h), .w = w, .h = h };
    }

    fn deinit(b: *Bench) void {
        testing.allocator.free(b.light);
        b.store.deinit();
    }

    fn run_(b: *Bench, pool: ?*tasks.Pool, nodes: []const Node, far: Far) []align(64) f32 {
        std.debug.assert(Node.check(nodes));
        return run(.{ .nodes = nodes, .far = far, .frame = 3 }, pool, &b.store, .{ .light = b.light.ptr }, b.w, b.h);
    }

    /// Un nodo entre la escena y el resultado.
    fn one(b: *Bench, node: Node) []align(64) f32 {
        var end: Node = .init(.output, 0, .{ 0, 0 });
        end.links[0] = 0;
        return b.run_(null, &.{ node, end }, .unknown);
    }
};

fn with(op: Op, mode: u32, values: []const f32) Node {
    var n: Node = .init(op, mode, .{ 0, 0 });
    @memcpy(n.values[0..values.len], values);
    return n;
}

fn sigmaOf(line: []const f32) [2]f32 {
    var sum: f64 = 0;
    var mean: f64 = 0;
    var square: f64 = 0;
    for (line, 0..) |v, i| {
        const x: f64 = @floatFromInt(i);
        sum += v;
        mean += v * x;
        square += v * x * x;
    }
    mean /= sum;
    return .{ @floatCast(sum), @floatCast(@sqrt(square / sum - mean * mean)) };
}

test "desenfocar conserva la luz y extiende lo que se pide" {
    var b = try Bench.init(301, 200);
    defer b.deinit();
    for ([_]f32{ 0.7, 1, 2.5, 6, 14, 30 }) |sigma| for (0..3) |mode| {
        @memset(b.light, @splat(0));
        b.light[100 * b.w + 150] = .{ 100, 50, 0, 0 };
        const out = b.one(with(.blur, @intCast(mode), &.{ sigma * 100 / 200, 1 }));
        defer b.store.give(out);
        var across: [301]f32 = @splat(0);
        var down: [200]f32 = @splat(0);
        for (0..200) |y| for (0..301) |x| {
            across[x] += out[y * 301 + x];
            down[y] += out[y * 301 + x];
        };
        const h = sigmaOf(&across);
        const v = sigmaOf(&down);
        try testing.expectApproxEqRel(100, h[0], @as(f32, if (sigma > 20) 0.02 else 0.002));
        if (sigma < 20) {
            try testing.expectApproxEqAbs(if (mode == 2) @as(f32, 0) else sigma, h[1], 0.05 + sigma * 0.02);
            try testing.expectApproxEqAbs(if (mode == 1) @as(f32, 0) else sigma, v[1], 0.05 + sigma * 0.02);
        }
        // Y el verde, igual.
        try testing.expectApproxEqAbs(out[100 * 301 + 150] * 0.5, out[301 * 200 + 100 * 301 + 150], 1e-4);
    };
}

test "cada nodo hace lo suyo" {
    var b = try Bench.init(64, 40);
    defer b.deinit();
    @memset(b.light, .{ 0.4, 0.2, 0.1, 0 });
    const at = 20 * 64 + 32;
    const n = 64 * 40;
    const see = struct {
        fn f(own: *Bench, node: Node) [3]f32 {
            const out = own.one(node);
            defer own.store.give(out);
            return .{ out[at], out[n + at], out[2 * n + at] };
        }
    }.f;
    const near = struct {
        fn f(want: [3]f32, got: [3]f32) !void {
            for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 2e-4);
        }
    }.f;
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.grade, 0, .{ 0, 0 })));
    try near(.{ 0.8, 0.4, 0.2 }, see(&b, with(.grade, 0, &.{1})));
    const gray = 0.4 * 0.2126 + 0.2 * 0.7152 + 0.1 * 0.0722;
    try near(@splat(gray), see(&b, with(.grade, 0, &.{ 0, 0, -1 })));
    const turned = see(&b, with(.grade, 0, &.{ 0, 0, 0, 0, 120 }));
    try testing.expectApproxEqAbs(gray, turned[0] * 0.2126 + turned[1] * 0.7152 + turned[2] * 0.0722, 1e-4);
    try testing.expect(turned[1] > turned[0]);
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.balance, 0, .{ 0, 0 })));
    try near(.{ 0.8, 0.2, 0.05 }, see(&b, with(.balance, 0, &.{ 0, 0, 0, 1, 1, 1, 2, 1, 0.5 })));
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.blur, 0, .{ 0, 0 })));
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.mosaic, 0, .{ 0, 0 })));
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.move, 0, .{ 0, 0 })));
    try near(@splat(0), see(&b, .init(.edges, 0, .{ 0, 0 })));
    try near(@splat(0), see(&b, with(.move, 0, &.{ 2, 0, 0, 1 })));
    try near(.{ 0.4, 0.2, 0.1 }, see(&b, with(.move, 1, &.{ 2, 0, 30, 0.7 })));
    try near(@splat(1), see(&b, .init(.shape, 0, .{ 0, 0 })));
    try near(@splat(1), see(&b, with(.key, 0, &.{ 0.8, 0.4, 0.2, 0.05, 0.05 })));
    try near(@splat(0), see(&b, .init(.key, 0, .{ 0, 0 })));
    try near(@splat(0), see(&b, .init(.depth, 0, .{ 0, 0 })));
    // Sin nada que deslumbre no hay resplandor.
    for (0..3) |mode| try near(.{ 0.4, 0.2, 0.1 }, see(&b, .init(.glow, @intCast(mode), .{ 0, 0 })));
    // Con ello, llega más lejos cuanta más fuerza, y las estrellas van en diagonal.
    b.light[at] = @splat(50);
    for (0..3) |mode| {
        const out = b.one(with(.glow, @intCast(mode), &.{ 1, 20, 1 }));
        defer b.store.give(out);
        const right = out[at + 3];
        const corner = out[at + 3 * 64 + 3];
        switch (mode) {
            0 => try testing.expect(right > 0.41 and corner > 0.405 and right > corner),
            1 => try testing.expect(right < 0.401 and corner > 0.5),
            else => try testing.expect(right > 0.5 and corner < 0.401),
        }
    }
    const lines = b.one(.init(.edges, 0, .{ 0, 0 }));
    defer b.store.give(lines);
    try testing.expect(lines[at + 1] == 1 and lines[at + 5] == 0);
}

test "las mezclas y las cuentas" {
    var b = try Bench.init(9, 3);
    defer b.deinit();
    @memset(b.light, .{ 0.5, 0.25, 2, 0 });
    const want = [7][3]f32{ .{ 0.4, 0.4, 0.4 }, .{ 0.2, 0.1, 0.8 }, .{ 0.9, 0.65, 2.4 }, .{ 0.1, 0, 1.6 }, .{ 0.7, 0.55, 2 }, .{ 0.4, 0.2, 2 }, .{ 0.1, 0.15, 1.6 } };
    for (want, 0..) |row, mode| {
        var nodes = [_]Node{ .init(.image, 0, .{ 0, 0 }), with(.mix, @intCast(mode), &.{ 0, 0, 0, 0.4, 0.4, 0.4, 1 }), .init(.output, 0, .{ 0, 0 }) };
        nodes[1].links[0] = 0;
        nodes[2].links[0] = 1;
        const out = b.run_(null, &nodes, .unknown);
        defer b.store.give(out);
        for (row, 0..) |x, k| try testing.expectApproxEqAbs(x, out[k * 27 + 13], 1e-5);
        // A medias, la mitad de cada cosa.
        nodes[2].values[0] = 0.5;
        const half = b.run_(null, &nodes, .unknown);
        defer b.store.give(half);
        for (row, 0..) |x, k| try testing.expectApproxEqAbs((x + b.light[0][k]) / 2, half[k * 27 + 13], 1e-5);
    }
    for ([7]f32{ 2.5, 0, 1, 4, 0.25, 0.5, 2 }, [7]f32{ 2, 0.5, 2, 0.125, 2, 1, 2 }, 0..) |x, other, mode| {
        var nodes = [_]Node{ with(.math, @intCast(mode), &.{ 0.5, other }), .init(.output, 0, .{ 0, 0 }) };
        nodes[1].links[0] = 0;
        const out = b.run_(null, &nodes, .unknown);
        defer b.store.give(out);
        try testing.expectApproxEqAbs(x, out[13], 1e-5);
    }
}

/// Una lista válida cualquiera.
fn anything(r: std.Random, nodes: *[most]Node, wild: bool) []Node {
    const count = r.intRangeAtMost(usize, 2, 14);
    for (nodes[0..count], 0..) |*n, i| {
        const op: Op = if (i + 1 == count) .output else @enumFromInt(r.intRangeLessThan(u32, 1, op_count));
        const kind = &kinds[@intFromEnum(op)];
        n.* = .init(op, r.uintLessThan(u32, @intCast(@max(kind.modes.len, 1))), .{ 0, 0 });
        for (&n.values) |*v| {
            if (wild and r.uintLessThan(u32, 4) == 0) v.* = std.math.clamp(r.floatNorm(f32) * std.math.pow(f32, 10, r.float(f32) * 16 - 7), -1e9, 1e9);
        }
        for (kind.inputs, 0..) |*input, k| if (!input.fixed and i > 0 and r.uintLessThan(u32, 4) > 0) {
            n.links[k] = r.uintLessThan(u32, @intCast(i));
        };
    }
    return nodes[0..count];
}

test "las imágenes de fuera, los objetos y las máscaras" {
    var b = try Bench.init(8, 4);
    defer b.deinit();
    @memset(b.light, .{ 0.5, 0.25, 0.1, 0 });
    // La mitad de ancha y de alta: rojo opaco, blanco a medias, y nada.
    const pixels = [8]u32{ 0xFFFF0000, 0x80FFFFFF, 0, 0, 0xFFFF0000, 0x80FFFFFF, 0, 0 };
    const guests = [_]Guest{
        .{ .op = .clip, .mode = 0, .which = 3, .width = 4, .height = 2, .pixels = &pixels },
        .{ .op = .object, .mode = 1, .which = 7, .width = 4, .height = 2, .pixels = &pixels },
    };
    const table = lenses.guess();
    const see = struct {
        fn f(own: *Bench, list: []const Guest, from: Node, mask: ?u32) [4]f32 {
            var nodes = [_]Node{ from, with(.mask, mask orelse 2, &.{}), with(.output, 0, &.{1}) };
            nodes[1].links[0] = 0;
            nodes[2].links[0] = 1;
            const out = run(.{ .nodes = &nodes, .guests = list }, null, &own.store, .{ .light = own.light.ptr }, own.w, own.h);
            defer own.store.give(out);
            return .{ out[8 * 3], out[8 * 3 + 1], out[8 * 3 + 3], out[8 * 3 + 6] };
        }
    }.f;
    const same = struct {
        fn f(want: [4]f32, got: [4]f32) !void {
            for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, 1e-5);
        }
    }.f;
    const half: f32 = 128.0 / 255.0;
    try same(.{ table[255], table[255], table[255], 0 }, see(&b, &guests, with(.clip, 0, &.{3}), null));
    try same(.{ table[0], table[0], table[255], 0 }, see(&b, &guests, with(.clip, 0, &.{3}), 4));
    try same(.{ 1, 1, half, 0 }, see(&b, &guests, with(.clip, 1, &.{3}), null));
    try same(.{ 1, 1, half, 0 }, see(&b, &guests, with(.object, 1, &.{7}), null));
    try same(.{ 0, 0, 1 - half, 1 }, see(&b, &guests, with(.object, 1, &.{7}), 0));
    // El que no está, o el de otro modo, no se ve.
    try same(.{ 0, 0, 0, 0 }, see(&b, &guests, with(.object, 0, &.{7}), null));
    try same(.{ 0, 0, 0, 0 }, see(&b, &.{}, with(.clip, 0, &.{3}), null));
}

test "nodos al azar: siempre acaba, siempre lo mismo, y no se pierde memoria" {
    const pool = tasks.Pool.open(4);
    defer pool.close();
    var random = std.Random.DefaultPrng.init(12);
    const r = random.random();
    for ([_][2]usize{ .{ 1, 1 }, .{ 2, 7 }, .{ 33, 5 }, .{ 300, 40 }, .{ 65, 129 } }) |size| {
        var b = try Bench.init(size[0], size[1]);
        defer b.deinit();
        for (b.light) |*c| c.* = .{ r.float(f32) * 3, r.float(f32), r.float(f32), 0 };
        b.light[0] = .{ 1e30, 0, 1e-30, 0 };
        const z = try testing.allocator.alloc(f32, b.light.len);
        defer testing.allocator.free(z);
        for (z) |*v| v.* = if (r.boolean()) 0 else r.float(f32);
        const far: Far = .{ .view = .{ .z = z.ptr, .near = 0.01, .tan_half_fov = 0.4 } };
        for (0..60) |turn| {
            var room: [most]Node = undefined;
            const nodes = anything(r, &room, turn % 2 == 1);
            const one = b.run_(null, nodes, far);
            defer b.store.give(one);
            const many = b.run_(pool, nodes, far);
            defer b.store.give(many);
            for (one, many) |x, y| {
                try testing.expect(x >= 0);
                try testing.expectEqual(x, y);
            }
        }
        // Todo lo que se pide vuelve: como mucho, lo que hacía falta a la vez.
        try testing.expect(b.store.free_.items.len < 40);
    }
}

test "las dos versiones dan lo mismo" {
    if (builtin.cpu.arch != .x86_64 or !drift.ready()) return;
    const base = comptime Table.of("base");
    const wide = comptime Table.of("wide");
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    const n = 61;
    var in: [4][3][n]f32 = undefined;
    for (0..4000) |_| {
        for (&in) |*i| for (i) |*p| for (p) |*x| {
            x.* = @exp(r.floatNorm(f32) * 3);
        };
        var outs: [2][3][n]f32 = @splat(@splat(@splat(0)));
        const op = ([_]i32{ 0, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, above, tone, nearness, outline })[r.uintLessThan(usize, 15)];
        const mode = @as(i32, @intCast(r.uintLessThan(u32, 7)));
        var v: [16]f32 = undefined;
        for (&v) |*x| x.* = r.floatNorm(f32);
        for (&outs, [2]Table{ base, wide }) |*o, t| {
            var s: Span = .{ .out = .{ &o[0], &o[1], &o[2] }, .depth = &in[3][0], .cover = &in[3][1], .v = v, .mode = mode, .x = 5, .y = 9, .seed = 11 };
            for (&s.in, &in) |*to, *from| for (to, from) |*p, *f| {
                p.* = f;
            };
            t.step(op, n, &s);
        }
        for (outs[0], outs[1]) |x, y| try testing.expectEqualSlices(u8, std.mem.asBytes(&x), std.mem.asBytes(&y));
        for (&outs, [2]Table{ base, wide }) |*o, t| {
            t.pick(&o[0], &in[0][0], &in[1][0], &in[1][1], 12, 5, @mod(mode, 4), n);
            t.halve(&o[1], in[0][0][1..].ptr, 28);
            t.twice(&o[2], in[0][0][1..].ptr, 29);
        }
        for (outs[0], outs[1]) |x, y| try testing.expectEqualSlices(u8, std.mem.asBytes(&x), std.mem.asBytes(&y));
    }
}
