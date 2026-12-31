//! Los materiales que ya vienen hechos.

const std = @import("std");
const shader = @import("shader.zig");
const wiring = @import("wiring.zig");
const graph = @import("graph.zig");
const document = @import("scene.zig");
const bars = @import("bars.zig");
const Material = document.Material;

const Group = enum(u32) { metal, plastic, glass, natural, light };

const Entry = struct {
    name: []const u8,
    group: Group,
    /// Tal como se ve en la pantalla.
    color: u32,
    rough: f32 = 0.5,
    metal: f32 = 0,
    glass: f32 = 0,
    ior: f32 = 1.45,
    light: f32 = 0,
    /// Dibujo y su otro color.
    pattern: u32 = 0,
    second: u32 = 0,
    scale: f32 = 1,
    /// Uno de los que se hacen con nodos.
    recipe: ?[]const u8 = null,
};

const list = [_]Entry{
    .{ .name = "Oro", .group = .metal, .color = 0xFFD98A, .metal = 1, .rough = 0.18 },
    .{ .name = "Oro viejo", .group = .metal, .color = 0xE0B060, .metal = 1, .rough = 0.42 },
    .{ .name = "Plata", .group = .metal, .color = 0xFAF8F2, .metal = 1, .rough = 0.12 },
    .{ .name = "Cobre", .group = .metal, .color = 0xF8B79A, .metal = 1, .rough = 0.2 },
    .{ .name = "Bronce", .group = .metal, .color = 0xC99255, .metal = 1, .rough = 0.32 },
    .{ .name = "Cromo", .group = .metal, .color = 0xD5DADF, .metal = 1, .rough = 0.02 },
    .{ .name = "Acero", .group = .metal, .color = 0xC4C7CB, .metal = 1, .rough = 0.35 },
    .{ .name = "Aluminio", .group = .metal, .color = 0xEDEEEF, .metal = 1, .rough = 0.5 },
    .{ .name = "Hierro negro", .group = .metal, .color = 0x55585E, .metal = 1, .rough = 0.55 },
    .{ .name = "Metal azul", .group = .metal, .color = 0x4A7FD0, .metal = 1, .rough = 0.22 },
    .{ .name = "Metal rojo", .group = .metal, .color = 0xC03028, .metal = 1, .rough = 0.24 },

    .{ .name = "Plástico blanco", .group = .plastic, .color = 0xF0F0EE, .rough = 0.3 },
    .{ .name = "Plástico negro", .group = .plastic, .color = 0x1C1D20, .rough = 0.3 },
    .{ .name = "Plástico rojo", .group = .plastic, .color = 0xD8281E, .rough = 0.22 },
    .{ .name = "Plástico azul", .group = .plastic, .color = 0x1F62D6, .rough = 0.22 },
    .{ .name = "Plástico verde", .group = .plastic, .color = 0x2FA04A, .rough = 0.22 },
    .{ .name = "Plástico amarillo", .group = .plastic, .color = 0xF4C21C, .rough = 0.25 },
    .{ .name = "Esmalte", .group = .plastic, .color = 0x8E1620, .rough = 0.05 },
    .{ .name = "Porcelana", .group = .plastic, .color = 0xF6F3EC, .rough = 0.06 },
    .{ .name = "Goma", .group = .plastic, .color = 0x2B2C2F, .rough = 0.85 },
    .{ .name = "Arcilla", .group = .plastic, .color = 0xB98468, .rough = 0.9 },
    .{ .name = "Yeso", .group = .plastic, .color = 0xE4E1DA, .rough = 0.95 },

    .{ .name = "Cristal", .group = .glass, .color = 0xFFFFFF, .rough = 0, .glass = 1, .ior = 1.5 },
    .{ .name = "Cristal esmerilado", .group = .glass, .color = 0xF4FAFF, .rough = 0.35, .glass = 1, .ior = 1.45 },
    .{ .name = "Agua", .group = .glass, .color = 0xE6F7FF, .rough = 0, .glass = 1, .ior = 1.33 },
    .{ .name = "Diamante", .group = .glass, .color = 0xFFFFFF, .rough = 0, .glass = 1, .ior = 2.42 },
    .{ .name = "Esmeralda", .group = .glass, .color = 0x4FD08A, .rough = 0.02, .glass = 1, .ior = 1.58 },
    .{ .name = "Rubí", .group = .glass, .color = 0xE8405A, .rough = 0.02, .glass = 1, .ior = 1.77 },
    .{ .name = "Zafiro", .group = .glass, .color = 0x5A8CF0, .rough = 0.02, .glass = 1, .ior = 1.77 },
    .{ .name = "Ámbar", .group = .glass, .color = 0xF2A33A, .rough = 0.05, .glass = 1, .ior = 1.55 },

    .{ .name = "Madera", .group = .natural, .color = 0x8A5A32, .rough = 0.45, .recipe = "Madera" },
    .{ .name = "Mármol", .group = .natural, .color = 0xEDEBE6, .rough = 0.12, .recipe = "Mármol" },
    .{ .name = "Óxido", .group = .natural, .color = 0x8A4A2A, .rough = 0.8, .recipe = "Óxido" },
    .{ .name = "Ladrillo", .group = .natural, .color = 0x9C4A36, .rough = 0.85, .recipe = "Ladrillo" },
    .{ .name = "Piedra", .group = .natural, .color = 0x8C8A84, .rough = 0.85, .recipe = "Piedra" },
    .{ .name = "Cuero", .group = .natural, .color = 0x5A3420, .rough = 0.5, .recipe = "Cuero" },
    .{ .name = "Baldosas", .group = .natural, .color = 0xE8E6E0, .rough = 0.15, .pattern = 1, .second = 0x33363C, .scale = 2 },
    .{ .name = "Tierra", .group = .natural, .color = 0x6B4A30, .rough = 0.95, .pattern = 2, .second = 0x3E2A1A, .scale = 6 },
    .{ .name = "Hierba", .group = .natural, .color = 0x5E8A34, .rough = 0.95, .pattern = 2, .second = 0x35591E, .scale = 8 },

    .{ .name = "Luz cálida", .group = .light, .color = 0xFFD9A8, .light = 6 },
    .{ .name = "Luz de día", .group = .light, .color = 0xFFFFFF, .light = 8 },
    .{ .name = "Neón azul", .group = .light, .color = 0x3FA0FF, .light = 5 },
    .{ .name = "Neón rosa", .group = .light, .color = 0xFF4FA8, .light = 5 },
    .{ .name = "Neón verde", .group = .light, .color = 0x5CFF7A, .light = 5 },
    .{ .name = "Brasa", .group = .light, .color = 0xFF6A20, .light = 3 },
};

fn linear(color: u32) [3]f32 {
    var out: [3]f32 = undefined;
    inline for (.{ 16, 8, 0 }, &out) |shift, *o| {
        const c = @as(f32, @floatFromInt(color >> shift & 255)) / 255;
        o.* = if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }
    return out;
}

/// Uno de ellos. `nodes` tiene sitio para los que puede haber. Devuelve cuántos nodos lleva, o
/// `none` si no hay tantos materiales.
export fn edilpir_library(which: usize, name: *bars.Text, group: *u32, material: *Material, nodes: *[wiring.most]shader.Node) u32 {
    if (which >= list.len) return bars.none;
    const e = &list[which];
    name.* = .{ .bytes = e.name.ptr, .len = e.name.len };
    group.* = @intFromEnum(e.group);
    material.* = .{
        .color = linear(e.color),
        .metallic = e.metal,
        .roughness = e.rough,
        .emission = e.light,
        .glass = e.glass,
        .ior = e.ior,
        .pattern = e.pattern,
        .second = linear(e.second),
        .pattern_scale = e.scale,
        .mapped = false,
        .relief = 1,
    };
    return if (e.recipe) |recipe| @intCast(graph.material(recipe, nodes)) else 0;
}

test "los materiales hechos valen y no se repiten" {
    var nodes: [wiring.most]shader.Node = undefined;
    var name: bars.Text = undefined;
    var group: u32 = undefined;
    var m: Material = undefined;
    for (list, 0..) |e, i| {
        const count = edilpir_library(i, &name, &group, &m, &nodes);
        try std.testing.expectEqual(e.recipe != null, count > 0);
        for (m.color) |c| try std.testing.expect(c >= 0 and c <= 1);
        for (list[0..i]) |other| try std.testing.expect(!std.mem.eql(u8, other.name, e.name));
    }
    try std.testing.expectEqual(bars.none, edilpir_library(list.len, &name, &group, &m, &nodes));
}
