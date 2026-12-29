//! Color y material de una superficie en un punto: imágenes, dibujos y nodos.
//!
//! Lo usan igual la vista de trabajo y el render, compilado para cada nivel de CPU.

const std = @import("std");
const math = @import("math.zig");
const looks = @import("look.zig");
const Look = looks.Look;
const V = math.V;
const splat = math.splat;
const dot = math.dot;

/// Sin la comprobación de `math.zig`: aquí nada mide cero.
pub inline fn normalize(a: V) V {
    return a * splat(1.0 / @sqrt(@max(dot(a, a), 1e-30)));
}
pub inline fn mix(a: V, b: V, t: f32) V {
    return a + (b - a) * splat(t);
}
pub inline fn luminance(c: V) f32 {
    return dot(c, .{ 0.2126, 0.7152, 0.0722 });
}

// ---------------------------------------------------------------- dibujos

/// De byte sRGB a valor lineal.
const linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*out, i| {
        const c = @as(f64, @floatFromInt(i)) / 255.0;
        out.* = @floatCast(if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4));
    }
    break :blk table;
};

/// Imagen repetida hasta el infinito, con interpolación bilineal. Está centrada
/// en el origen del objeto: un cubo de lado 1 la muestra entera en cada cara.
fn image(look: *const Look, s: f32, t: f32) V {
    return picture(look.texels.?, look.width, look.height, look.mapped != 0, true, s, t);
}

/// Con `is_color` pasa de sRGB a valores lineales; si no, deja de 0 a 1.
pub fn picture(texels: [*]const u32, columns: u32, rows: u32, mapped: bool, comptime is_color: bool, s: f32, t: f32) V {
    const center: f32 = if (mapped) 0 else 0.5;
    const u = s + center;
    const v = t + center;
    const w: f32 = @floatFromInt(columns);
    const h: f32 = @floatFromInt(rows);
    const x = (u - @floor(u)) * w - 0.5;
    const y = (1.0 - (v - @floor(v))) * h - 0.5;
    const fx = @floor(x);
    const fy = @floor(y);
    const x0 = wrap(fx, columns);
    const y0 = wrap(fy, rows);
    const x1 = if (x0 + 1 == columns) 0 else x0 + 1;
    const y1 = if (y0 + 1 == rows) 0 else y0 + 1;
    const top = mix(texel(texels[@as(usize, y0) * columns + x0], is_color), texel(texels[@as(usize, y0) * columns + x1], is_color), x - fx);
    const bottom = mix(texel(texels[@as(usize, y1) * columns + x0], is_color), texel(texels[@as(usize, y1) * columns + x1], is_color), x - fx);
    return mix(top, bottom, y - fy);
}

/// `i` está entre -1 y `size`; un valor no finito acaba en 0.
inline fn wrap(i: f32, size: u32) u32 {
    if (i < 0) return size - 1;
    if (!(i < @as(f32, @floatFromInt(size)))) return 0;
    return @intFromFloat(i);
}

inline fn texel(p: u32, comptime is_color: bool) V {
    if (!is_color) {
        const bytes: V = .{ @floatFromInt(p & 255), @floatFromInt(p >> 8 & 255), @floatFromInt(p >> 16 & 255) };
        return bytes * splat(1.0 / 255.0);
    }
    return .{ linear[p & 255], linear[p >> 8 & 255], linear[p >> 16 & 255] };
}

fn hash(x: i32, y: i32, z: i32) f32 {
    var h = @as(u32, @bitCast(x)) *% 0x8DA6B343 ^ @as(u32, @bitCast(y)) *% 0xD8163841 ^ @as(u32, @bitCast(z)) *% 0xCB1AB31F;
    h = (h ^ (h >> 15)) *% 0x2C1B3C6D;
    h = (h ^ (h >> 12)) *% 0x297A2D39;
    return @as(f32, @floatFromInt((h ^ (h >> 15)) >> 8)) * (1.0 / 16777216.0);
}

/// Ruido suave en [0, 1): valores al azar en una rejilla, interpolados.
fn noise(p: V) f32 {
    const cell = @floor(p);
    const f = p - cell;
    const s = f * f * (splat(3) - splat(2) * f);
    var i: [3]i32 = undefined;
    inline for (0..3) |k| {
        // Muy lejos ya no hay decimales que valgan; así nunca se desborda.
        i[k] = @intFromFloat(@min(@max(cell[k], -1e9), 1e9));
    }
    var planes: [2]f32 = undefined;
    inline for (0..2) |k| {
        const dz: i32 = k;
        var rows: [2]f32 = undefined;
        inline for (0..2) |j| {
            const dy: i32 = j;
            const a = hash(i[0], i[1] + dy, i[2] + dz);
            const b = hash(i[0] + 1, i[1] + dy, i[2] + dz);
            rows[j] = a + (b - a) * s[0];
        }
        planes[k] = rows[0] + (rows[1] - rows[0]) * s[1];
    }
    return planes[0] + (planes[1] - planes[0]) * s[2];
}

/// Vista de una superficie desde un eje: dirección en la que crecen S y T, y su peso.
pub const Side = struct { u: V, v: V, s: f32, t: f32, weight: f32 };

/// Proyección en caja: desde los tres ejes, según hacia dónde mire la superficie, con una
/// transición estrecha entre ellos. `n` mide 1. Con el signo, la imagen nunca sale
/// reflejada.
pub inline fn boxed(q: V, n: V) [3]Side {
    var weights = n * n;
    weights *= weights;
    weights *= weights;
    weights *= splat(1.0 / (weights[0] + weights[1] + weights[2]));
    const x = -std.math.sign(n[0]);
    const y = -std.math.sign(n[1]);
    const z = std.math.sign(n[2]);
    return .{
        .{ .u = .{ 0, 0, x }, .v = .{ 0, 1, 0 }, .s = x * q[2], .t = q[1], .weight = weights[0] },
        .{ .u = .{ 1, 0, 0 }, .v = .{ 0, 0, y }, .s = q[0], .t = y * q[2], .weight = weights[1] },
        .{ .u = .{ z, 0, 0 }, .v = .{ 0, 1, 0 }, .s = z * q[0], .t = q[1], .weight = weights[2] },
    };
}

/// Color en un punto. `p` y `n` están en el espacio del objeto, de modo que el
/// dibujo se mueve con él y no hacen falta coordenadas UV.
pub noinline fn colorAt(look: *const Look, p: V, n: V) V {
    const base: V = look.color;
    const q = p * splat(look.scale);
    switch (look.pattern) {
        looks.pattern_checker => {
            // Un poco hacia dentro, para que una cara justo en el límite entre
            // dos cubos no parpadee.
            const c = @floor(q - normalize(n) * splat(1e-3));
            const sum = c[0] + c[1] + c[2];
            const odd = sum - 2.0 * @floor(sum * 0.5) > 0.5;
            return if (odd) look.second else base;
        },
        looks.pattern_noise => {
            var total: f32 = 0;
            var at = q;
            var weight: f32 = 0.5;
            for (0..5) |_| {
                total += noise(at) * weight;
                at = at * splat(2.03) + splat(17.7);
                weight *= 0.5;
            }
            const t = std.math.clamp((total - 0.3) * 2.6, 0.0, 1.0);
            return mix(base, look.second, t * t * (3.0 - 2.0 * t));
        },
        looks.pattern_image => {
            var color = splat(0);
            for (boxed(q, normalize(n))) |side| {
                if (side.weight > 0.01) color += image(look, side.s, side.t) * splat(side.weight);
            }
            return base * color;
        },
        else => return base,
    }
}

// ------------------------------------------------------------------- nodos

/// Sitio de una superficie en el que se calcula su material.
pub const Point = struct {
    /// Punto del objeto, o sus UV.
    q: V,
    /// Normal, para lo que se proyecta desde los ejes.
    n: V,
    /// 1 si se mira de frente, y 0 de canto.
    facing: f32,
};

pub const none = std.math.maxInt(u32);
pub const most = 48;
const link_count = 6;
const value_count = 12;

pub const Op = enum(u32) { output, material, color, place, noise, cells, waves, checker, bricks, ramp, mix, math, edge, _ };
pub const op_count = @typeInfo(Op).@"enum".fields.len;

/// Un paso del cálculo. Da tres números: un color, un sitio, o tres veces el mismo. Lo
/// que recibe va antes que él en la lista, y el último es el resultado. Debe coincidir
/// con `Node` en `src/shader.rs`.
pub const Node = extern struct {
    op: Op,
    mode: u32 = 0,
    /// De qué nodo sale cada entrada, o `none`.
    links: [link_count]u32 = @splat(none),
    /// Lo que vale cada entrada sin conectar.
    values: [value_count]f32 = @splat(0),
    /// Sitio en el panel, en alturas de letra.
    at: [2]f32 = .{ 0, 0 },

    /// Con sus valores de partida.
    pub fn init(op: Op, mode: u32, at: [2]f32) Node {
        var node: Node = .{ .op = op, .mode = mode, .at = at };
        for (kinds[@intFromEnum(op)].inputs) |i| if (i.slot) |s| {
            for (node.values[s..][0..if (i.wide) 3 else 1], 0..) |*v, k| v.* = i.start[k];
        };
        return node;
    }

    fn known(node: *const Node, k: usize) bool {
        return node.links[k] != none;
    }
};

/// Una fila de un nodo.
pub const Input = struct {
    name: []const u8,
    /// Dónde está su valor. Sin él, depende de otra cosa si no se conecta.
    slot: ?u8 = null,
    /// Tres números en vez de uno, y si son un color.
    wide: bool = false,
    tint: bool = false,
    /// Solo se escribe: no se le puede conectar nada.
    fixed: bool = false,
    range: ?[2]f32 = null,
    speed: f32 = 0.02,
    start: [3]f32 = @splat(0),
};

pub const Kind = struct { name: []const u8, modes: []const []const u8 = &.{}, inputs: []const Input = &.{} };

const place: Input = .{ .name = "Lugar" };
const part = [2]f32{ 0, 1 };
fn scale(start: f32) Input {
    return .{ .name = "Escala", .slot = 0, .start = @splat(start) };
}
fn tint(name: []const u8, slot: u8, start: [3]f32) Input {
    return .{ .name = name, .slot = slot, .wide = true, .tint = true, .range = part, .start = start };
}

/// En el orden de `Op`.
pub const kinds = [op_count]Kind{
    .{ .name = "Resultado", .inputs = &.{
        .{ .name = "Color" },
        .{ .name = "Rugosidad" },
        .{ .name = "Metal" },
        .{ .name = "Emisión ×" },
        .{ .name = "Vidrio" },
        .{ .name = "Relieve" },
        .{ .name = "Altura", .slot = 0, .fixed = true, .speed = 0.001, .start = @splat(0.03) },
    } },
    .{ .name = "Dibujo del panel", .inputs = &.{place} },
    .{ .name = "Color", .inputs = &.{tint("Color", 0, .{ 0.8, 0.3, 0.1 })} },
    .{ .name = "Colocar", .inputs = &.{
        place,
        .{ .name = "Mover", .slot = 0, .wide = true },
        .{ .name = "Girar", .slot = 3, .wide = true, .speed = 0.5 },
        .{ .name = "Escala", .slot = 6, .wide = true, .start = @splat(1) },
    } },
    .{ .name = "Ruido", .inputs = &.{
        place,
        scale(3),
        .{ .name = "Detalle", .slot = 1, .range = .{ 1, 8 }, .start = @splat(5) },
        .{ .name = "Torcer", .slot = 2 },
    } },
    .{ .name = "Celdas", .modes = &.{ "Distancia", "Bordes", "Al azar" }, .inputs = &.{
        place, scale(4), .{ .name = "Desorden", .slot = 1, .range = part, .start = @splat(1) },
    } },
    .{ .name = "Ondas", .modes = &.{ "Bandas", "Anillos" }, .inputs = &.{
        place, scale(3), .{ .name = "Torcer", .slot = 1, .start = @splat(0.5) },
    } },
    .{ .name = "Cuadros", .inputs = &.{ place, scale(3), tint("Uno", 1, @splat(0.8)), tint("Otro", 4, @splat(0.1)) } },
    .{ .name = "Ladrillos", .inputs = &.{
        place,
        scale(2),
        tint("Ladrillo", 1, .{ 0.45, 0.12, 0.06 }),
        tint("Junta", 4, @splat(0.5)),
        .{ .name = "Ancho junta", .slot = 7, .range = part, .start = @splat(0.12) },
        .{ .name = "Variar", .slot = 8, .range = part, .start = @splat(0.4) },
    } },
    .{ .name = "Degradado", .modes = &.{ "Suave", "Recto", "Corte" }, .inputs = &.{
        .{ .name = "Valor", .slot = 0, .range = part, .start = @splat(0.5) },
        .{ .name = "Desde", .slot = 1, .start = @splat(0.3) },
        .{ .name = "Hasta", .slot = 2, .start = @splat(0.7) },
        tint("Primero", 3, @splat(0)),
        tint("Último", 6, @splat(1)),
    } },
    .{ .name = "Mezclar", .modes = &.{ "Mezclar", "Multiplicar", "Sumar", "Restar", "Aclarar" }, .inputs = &.{
        tint("Uno", 0, @splat(0.8)), tint("Otro", 3, @splat(0.1)), .{ .name = "Cuánto", .slot = 6, .range = part, .start = @splat(0.5) },
    } },
    .{ .name = "Cuenta", .modes = &.{ "Sumar", "Restar", "Multiplicar", "Dividir", "Elevar", "El menor", "El mayor" }, .inputs = &.{
        .{ .name = "Uno", .slot = 0, .start = @splat(1) }, .{ .name = "Otro", .slot = 1, .start = @splat(1) },
    } },
    .{ .name = "Bordes de la vista", .inputs = &.{.{ .name = "Finura", .slot = 0, .range = .{ 0.1, 10 }, .start = @splat(3) }} },
};

/// Qué nodos hacen falta para cada cosa: un bit por nodo.
pub const Masks = extern struct { color: u64 = 0, shade: u64 = 0, relief: u64 = 0 };

/// Los que se necesitan para unas entradas del resultado.
fn needed(nodes: []const Node, rows: []const usize) u64 {
    var mask: u64 = 0;
    const last = &nodes[nodes.len - 1];
    for (rows) |k| if (last.known(k)) {
        mask |= bit(last.links[k]);
    };
    var i = nodes.len - 1;
    while (i > 0) {
        i -= 1;
        if (mask & bit(i) != 0) for (nodes[i].links) |from| if (from != none) {
            mask |= bit(from);
        };
    }
    return mask;
}

inline fn bit(i: usize) u64 {
    return @as(u64, 1) << @intCast(i);
}

/// Le pone a un aspecto unos nodos que ya se han comprobado y que tienen que vivir tanto
/// como él.
pub fn attach(look: *Look, nodes: [*]const Node, count: usize) callconv(.c) void {
    if (count == 0) return;
    const all = nodes[0..count];
    look.nodes = nodes;
    look.count = @intCast(count);
    look.masks = .{ .color = needed(all, &.{0}), .shade = needed(all, &.{ 0, 1, 2, 3, 4 }), .relief = needed(all, &.{5}) };
    // Lo más grande que se dibuja en el color, para saber desde cuándo no se ve nada.
    var scales: [most]f32 = undefined;
    var least = std.math.inf(f32);
    for (all, 0..) |*node, i| {
        scales[i] = if (node.known(0)) scales[node.links[0]] else 1;
        switch (node.op) {
            .place => scales[i] *= @max(@abs(node.values[6]), @abs(node.values[7]), @abs(node.values[8])),
            .material => if (look.pattern == looks.pattern_image or look.pattern == 0) continue else {
                scales[i] *= @abs(look.scale);
            },
            .noise, .cells, .waves, .checker, .bricks => scales[i] *= @abs(node.values[0]),
            else => continue,
        }
        if (node.op != .place and look.masks.color & bit(i) != 0) least = @min(least, scales[i]);
    }
    look.fine = if (least < 1e9) least else 0;
}

/// Si una lista leída de un archivo se puede usar.
pub fn check(nodes: [*]const Node, count: usize) callconv(.c) bool {
    if (count == 0) return true;
    if (count > most) return false;
    for (nodes[0..count], 0..) |*node, i| {
        if (@intFromEnum(node.op) >= op_count or (node.op == .output) != (i + 1 == count)) return false;
        const kind = &kinds[@intFromEnum(node.op)];
        if (node.mode >= @max(kind.modes.len, 1)) return false;
        for (node.links, 0..) |from, k| if (from != none and (from >= i or k >= kind.inputs.len or kind.inputs[k].fixed)) return false;
        for (node.values ++ node.at) |v| if (!(@abs(v) <= 1e9)) return false;
    }
    return true;
}

const Machine = struct {
    look: *const Look,
    p: *const Point,
    /// Resultado de cada nodo calculado.
    out: [most]V = undefined,

    inline fn wide(m: *const Machine, node: *const Node, k: usize, slot: usize) V {
        return if (node.known(k)) m.out[node.links[k]] else node.values[slot..][0..3].*;
    }
    inline fn one(m: *const Machine, node: *const Node, k: usize, slot: usize) f32 {
        return if (node.known(k)) luminance(m.out[node.links[k]]) else node.values[slot];
    }

    fn run(m: *Machine, mask: u64) void {
        var left = mask;
        while (left != 0) : (left &= left - 1) {
            const i = @ctz(left);
            m.out[i] = m.step(&m.look.nodes.?[i]);
        }
    }

    fn step(m: *const Machine, node: *const Node) V {
        const q = if (node.known(0)) m.out[node.links[0]] else m.p.q;
        switch (node.op) {
            .output => return splat(0),
            .material => return colorAt(m.look, q, m.p.n),
            .color => return m.wide(node, 0, 0),
            .place => {
                const angles = m.wide(node, 2, 3) * splat(std.math.pi / 180.0);
                var p = q * m.wide(node, 3, 6);
                if (@reduce(.Or, angles != splat(0))) {
                    var turn: math.Affine = undefined;
                    math.rotation(&@as([3]f32, angles), &turn);
                    p = math.vector(&turn, p);
                }
                return p + m.wide(node, 1, 0);
            },
            .noise => {
                var p = q * splat(m.one(node, 1, 0));
                const twist = m.one(node, 3, 2);
                if (twist != 0) p += warp(p) * splat(twist);
                return splat(std.math.clamp((layered(p, m.one(node, 2, 1)) - 0.5) * 1.6 + 0.5, 0, 1));
            },
            .cells => return splat(cells(q * splat(m.one(node, 1, 0)), m.one(node, 2, 1), node.mode)),
            .waves => {
                const p = q * splat(m.one(node, 1, 0));
                const along = if (node.mode == 0) p[0] else @sqrt(p[0] * p[0] + p[2] * p[2]);
                const twist = m.one(node, 2, 1);
                const bent = if (twist != 0) along + (layered(p, 3) - 0.5) * 2 * twist else along;
                return splat(0.5 + 0.5 * @sin(tame(bent) * std.math.tau));
            },
            .checker => {
                const c = @floor(q * splat(m.one(node, 1, 0)) - normalize(m.p.n) * splat(1e-3));
                const sum = c[0] + c[1] + c[2];
                return if (sum - 2.0 * @floor(sum * 0.5) > 0.5) m.wide(node, 3, 4) else m.wide(node, 2, 1);
            },
            .bricks => return m.brick(node, q),
            .ramp => {
                const from = m.one(node, 1, 1);
                const to = m.one(node, 2, 2);
                const x = m.one(node, 0, 0);
                var t: f32 = @floatFromInt(@intFromBool(x >= (from + to) * 0.5));
                if (node.mode != 2 and from != to) {
                    t = std.math.clamp((x - from) / (to - from), 0, 1);
                    if (node.mode == 0) t = t * t * (3 - 2 * t);
                }
                return mix(m.wide(node, 3, 3), m.wide(node, 4, 6), t);
            },
            .mix => {
                const a = m.wide(node, 0, 0);
                const b = m.wide(node, 1, 3);
                const mixed = switch (node.mode) {
                    0 => b,
                    1 => a * b,
                    2 => a + b,
                    3 => a - b,
                    else => splat(1) - (splat(1) - a) * (splat(1) - b),
                };
                return mix(a, mixed, m.one(node, 2, 6));
            },
            .math => {
                const a = m.one(node, 0, 0);
                const b = m.one(node, 1, 1);
                return splat(switch (node.mode) {
                    0 => a + b,
                    1 => a - b,
                    2 => a * b,
                    3 => if (b == 0) 0 else a / b,
                    4 => std.math.pow(f32, @max(a, 0), b),
                    5 => @min(a, b),
                    else => @max(a, b),
                });
            },
            _ => return splat(0),
            .edge => return splat(std.math.pow(f32, std.math.clamp(1 - m.p.facing, 0, 1), m.one(node, 0, 0))),
        }
    }

    /// Ladrillos de dos de ancho por uno de alto, a rompejuntas, en la cara que mejor se ve.
    fn brick(m: *const Machine, node: *const Node, q: V) V {
        const p = q * splat(m.one(node, 1, 0));
        const n = @abs(m.p.n);
        const s = if (n[0] > n[1] and n[0] > n[2]) p[2] else p[0];
        const t = (if (n[1] >= n[0] and n[1] > n[2]) p[2] else p[1]) * 2;
        const row = @floor(t);
        const x = s + 0.5 * (row - 2 * @floor(row * 0.5));
        const column = @floor(x);
        // Distancia al borde, en alturas de ladrillo.
        const away = @min(@min(x - column, column + 1 - x) * 2, @min(t - row, row + 1 - t));
        const joint = m.one(node, 4, 7) * 0.5;
        const inside = std.math.clamp((away - joint) / 0.03, 0, 1);
        const shade_ = 1 - m.one(node, 5, 8) * hash(whole(column), whole(row), 7);
        return mix(m.wide(node, 3, 4), m.wide(node, 2, 1) * splat(shade_), inside);
    }
};

/// Muy lejos ya no hay decimales que valgan; así nunca se desborda.
inline fn tame(x: f32) f32 {
    return @min(@max(x, -1e6), 1e6);
}
inline fn whole(x: f32) i32 {
    return @intFromFloat(@min(@max(x, -1e9), 1e9));
}

/// Ruido con cada vez más detalle, de 0 a 1.
fn layered(p: V, detail: f32) f32 {
    var total: f32 = 0;
    var sum: f32 = 0;
    var weight: f32 = 1;
    var at = p;
    var left = std.math.clamp(detail, 1, 8);
    while (left > 0) : (left -= 1) {
        // La última capa puede ir a medias, y así el detalle cambia poco a poco.
        const own = weight * @min(left, 1);
        total += noise(at) * own;
        sum += own;
        at = at * splat(2.03) + splat(17.7);
        weight *= 0.5;
    }
    return total / sum;
}

fn warp(p: V) V {
    return .{ noise(p + splat(31.4)) - 0.5, noise(p + splat(57.1)) - 0.5, noise(p + splat(83.9)) - 0.5 };
}

/// Un cubo y los 26 que lo rodean, de más cerca a más lejos.
const neighbours = list: {
    var list: [27][3]i32 = undefined;
    var used = 0;
    for (0..4) |far| for (0..27) |k| {
        const i: i32 = k;
        const d = [3]i32{ @mod(i, 3) - 1, @mod(@divTrunc(i, 3), 3) - 1, @divTrunc(i, 9) - 1 };
        if (@abs(d[0]) + @abs(d[1]) + @abs(d[2]) != far) continue;
        list[used] = d;
        used += 1;
    };
    break :list list;
};

/// Un punto al azar por cubo. Da la distancia al más cercano, la que falta para que lo sea
/// otro, o un número del más cercano.
fn cells(p: V, disorder: f32, mode: u32) f32 {
    const cell = @floor(p);
    const f = p - cell;
    const corner = [3]i32{ whole(cell[0]), whole(cell[1]), whole(cell[2]) };
    const loose = std.math.clamp(disorder, 0, 1);
    var near: f32 = 1e9;
    var next: f32 = 1e9;
    var own: f32 = 0;
    // Lo que falta hasta la celda de al lado, en cada eje.
    const gaps = [3]V{ f * f, splat(0), (splat(1) - f) * (splat(1) - f) };
    for (neighbours) |d| {
        // Primero las cercanas: la mayoría de las demás ya no pueden cambiar nada.
        const least = gaps[@intCast(d[0] + 1)][0] + gaps[@intCast(d[1] + 1)][1] + gaps[@intCast(d[2] + 1)][2];
        if (least >= next) continue;
        const x = corner[0] +% d[0];
        const y = corner[1] +% d[1];
        const z = corner[2] +% d[2];
        const random: V = .{ hash(x, y, z), hash(x +% 101, y, z), hash(x, y +% 101, z) };
        const step: V = .{ @floatFromInt(d[0]), @floatFromInt(d[1]), @floatFromInt(d[2]) };
        const to = step + splat(0.5) + (random - splat(0.5)) * splat(loose) - f;
        const away = dot(to, to);
        if (away < near) {
            next = near;
            near = away;
            own = random[0];
        } else if (away < next) next = away;
    }
    return switch (mode) {
        0 => @min(@sqrt(near), 1),
        1 => @min(@sqrt(next) - @sqrt(near), 1),
        else => own,
    };
}

/// Lo que cambia de un punto a otro de una superficie.
pub const Shade = struct {
    color: V,
    roughness: f32,
    metallic: f32,
    glass: f32,
    /// Multiplica la emisión.
    glow: f32 = 1,
};

/// Material de un punto. Lo que no sale de los nodos es lo de `base`; el color, con el
/// dibujo del panel.
pub noinline fn shade(look: *const Look, p: Point, base: Shade) Shade {
    var out = base;
    if (look.count == 0) {
        out.color = colorAt(look, p.q, p.n);
        return out;
    }
    var m: Machine = .{ .look = look, .p = &p };
    m.run(look.masks.shade);
    const last = &look.nodes.?[look.count - 1];
    out.color = if (last.known(0)) clean(m.out[last.links[0]]) else colorAt(look, p.q, p.n);
    inline for (.{ "roughness", "metallic", "glow", "glass" }, 1..) |name, k| {
        if (last.known(k)) @field(out, name) = unit(luminance(m.out[last.links[k]]));
    }
    return out;
}

/// Solo el color, para la vista de trabajo.
pub fn tone(look: *const Look, p: Point) V {
    if (look.masks.color == 0) return colorAt(look, p.q, p.n);
    var m: Machine = .{ .look = look, .p = &p };
    m.run(look.masks.color);
    return clean(m.out[look.nodes.?[look.count - 1].links[0]]);
}

/// Altura de la superficie, en unidades del objeto.
pub fn height(look: *const Look, p: Point) f32 {
    var m: Machine = .{ .look = look, .p = &p };
    m.run(look.masks.relief);
    const last = &look.nodes.?[look.count - 1];
    const h = luminance(m.out[last.links[5]]) * last.values[0];
    return if (@abs(h) < 1e6) h else 0;
}

/// De lo que no es un número sale 0.
inline fn unit(x: f32) f32 {
    return @min(@max(x, 0), 1);
}
inline fn clean(c: V) V {
    return @min(@max(c, splat(0)), splat(1));
}

/// Aspecto medio en una caja: color, rugosidad, metal, vidrio y lo que multiplica a la
/// emisión. `out` trae lo que valen sin nodos.
pub fn average(look: *const Look, low: *const [3]f32, high: *const [3]f32, out: *[7]f32) callconv(.c) void {
    const base: Shade = .{ .color = out[0..3].*, .roughness = out[3], .metallic = out[4], .glass = out[5], .glow = out[6] };
    const count = 96;
    var sum: @Vector(7, f32) = @splat(0);
    for (0..count) |i| {
        // Puntos repartidos sin huecos ni grumos (Roberts, 2018).
        const k: f32 = @floatFromInt(i + 1);
        const steps = V{ 0.8191725, 0.6710436, 0.5497005 } * splat(k);
        const l: V = low.*;
        const q = l + (@as(V, high.*) - l) * (steps - @floor(steps));
        var n: V = splat(0);
        n[i % 3] = 1;
        const s = shade(look, .{ .q = q, .n = n, .facing = 0.7 }, base);
        sum += .{ s.color[0], s.color[1], s.color[2], s.roughness, s.metallic, s.glass, s.glow };
    }
    out.* = sum / @as(@Vector(7, f32), @splat(count));
}

const testing = std.testing;

fn plainLook() Look {
    var look = std.mem.zeroes(Look);
    look.color = .{ 0.2, 0.4, 0.6 };
    look.scale = 1;
    return look;
}

test "cada salida usa solo lo que necesita, y lo demás es del panel" {
    var nodes = [_]Node{ .init(.noise, 0, .{ 0, 0 }), .init(.color, 0, .{ 0, 0 }), .init(.ramp, 0, .{ 0, 0 }), .init(.output, 0, .{ 0, 0 }) };
    nodes[2].links[0] = 0;
    nodes[3].links[0] = 2;
    nodes[3].links[5] = 1;
    try testing.expect(check(&nodes, 4));
    var look = plainLook();
    attach(&look, &nodes, 4);
    try testing.expectEqual(Masks{ .color = 0b101, .shade = 0b101, .relief = 0b10 }, look.masks);
    try testing.expectEqual(3, look.fine);
    const p: Point = .{ .q = .{ 0.3, 0.1, 0.7 }, .n = .{ 0, 1, 0 }, .facing = 1 };
    const s = shade(&look, p, .{ .color = splat(0), .roughness = 0.4, .metallic = 0.1, .glass = 0 });
    try testing.expect(s.roughness == 0.4 and s.metallic == 0.1 and s.glow == 1);
    try testing.expectEqual(s.color, tone(&look, p));
    nodes[3].links[0] = none;
    attach(&look, &nodes, 4);
    try testing.expectEqual(V{ 0.2, 0.4, 0.6 }, tone(&look, p));
    // Hacia delante, al resultado o a una fila que no existe no se puede conectar.
    nodes[0].links[0] = 2;
    try testing.expect(!check(&nodes, 4));
    nodes[0].links[0] = none;
    nodes[1].links[3] = 0;
    try testing.expect(!check(&nodes, 4));
}

test "nodos al azar con valores absurdos dan siempre un material válido" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    const odd = [_]f32{ 0, -1, 1e9, -1e9, 1e-30, 0.5, 3 };
    for (0..4000) |_| {
        var nodes: [most]Node = undefined;
        const count = r.intRangeAtMost(usize, 1, most);
        for (nodes[0..count], 0..) |*node, i| {
            const op: Op = if (i + 1 == count) .output else @enumFromInt(r.intRangeLessThan(u32, 1, op_count));
            const kind = &kinds[@intFromEnum(op)];
            node.* = .init(op, r.uintLessThan(u32, @intCast(@max(kind.modes.len, 1))), .{ 0, 0 });
            for (&node.values) |*v| if (r.boolean()) {
                v.* = if (r.boolean()) odd[r.uintLessThan(usize, odd.len)] else r.float(f32) * 8 - 2;
            };
            for (kind.inputs, 0..) |input, k| if (!input.fixed and i > 0 and r.uintLessThan(u32, 3) > 0) {
                node.links[k] = r.uintLessThan(u32, @intCast(i));
            };
        }
        try testing.expect(check(&nodes, count));
        var look = plainLook();
        look.pattern = r.uintLessThan(u32, 3);
        attach(&look, &nodes, count);
        const p: Point = .{ .q = .{ r.float(f32) * 9, odd[r.uintLessThan(usize, odd.len)], r.float(f32) }, .n = .{ 0, 0, 1 }, .facing = r.float(f32) };
        const s = shade(&look, p, .{ .color = splat(0.5), .roughness = 0.5, .metallic = 0, .glass = 0 });
        for ([_]f32{ s.color[0], s.color[1], s.color[2], s.roughness, s.metallic, s.glass, s.glow }) |x| try testing.expect(x >= 0 and x <= 1);
        if (look.masks.relief != 0) try testing.expect(std.math.isFinite(height(&look, p)));
    }
}
