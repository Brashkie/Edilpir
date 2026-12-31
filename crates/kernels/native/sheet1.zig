//! Las imágenes de AV1 y lo que se guarda con ellas para hacer las siguientes.

const std = @import("std");
const codes = @import("codes1.zig");
const heads = @import("heads1.zig");
const Allocator = std.mem.Allocator;

/// De dónde salió cada cuadro de 8. Cero es que no salió de ninguna anterior.
pub const Trail = struct {
    move: [2]i16 = .{ 0, 0 },
    ref: u8 = 0,
};

pub const Picture = struct {
    data: []align(64) u8,
    /// Lo que se ve; se reserva hasta completar los cuadros grandes.
    width: usize,
    height: usize,
    ten: bool,
    /// Dónde empieza cada plano y lo que mide su fila, en puntos.
    from: [3]usize,
    stride: [3]usize,
    /// Cuántos la necesitan todavía.
    users: usize = 0,

    head: heads.Head = .{},
    modes: codes.Modes = .{},
    levels: codes.Levels = codes.levels[0],
    trail: []Trail = &.{},
    parts: []u8 = &.{},

    pub fn make(a: Allocator, width: usize, height: usize, ten: bool) Allocator.Error!*Picture {
        const w = std.mem.alignForward(usize, width, 128) + 64;
        const h = std.mem.alignForward(usize, height, 128);
        const n = w * h;
        const p = try a.create(Picture);
        errdefer a.destroy(p);
        const data = try a.alignedAlloc(u8, 64, n * 3 / 2 * @as(usize, if (ten) 2 else 1));
        // Así nunca hay puntos que valgan más de lo que cabe.
        if (ten) @memset(std.mem.bytesAsSlice(u16, data), 512) else @memset(data, 128);
        p.* = .{ .data = data, .width = width, .height = height, .ten = ten, .from = .{ 0, n, n * 5 / 4 }, .stride = .{ w, w / 2, w / 2 } };
        return p;
    }

    /// Le hace sitio a lo que se guarda de cada cuadro.
    pub fn grow(p: *Picture, a: Allocator, cols: usize, rows: usize) Allocator.Error!void {
        const n = cols * rows;
        if (p.parts.len == n) return;
        a.free(p.trail);
        p.trail = &.{};
        a.free(p.parts);
        p.parts = &.{};
        p.trail = try a.alloc(Trail, n / 4);
        p.parts = try a.alloc(u8, n);
    }

    pub fn free(p: *Picture, a: Allocator) void {
        a.free(p.trail);
        a.free(p.parts);
        a.free(p.data);
        a.destroy(p);
    }

    pub fn at(p: *const Picture, comptime T: type, plane: usize, x: usize, y: usize) [*]T {
        const all: [*]T = @ptrCast(@alignCast(p.data.ptr));
        return all + p.from[plane] + y * p.stride[plane] + x;
    }
};
