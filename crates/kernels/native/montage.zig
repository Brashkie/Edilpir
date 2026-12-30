//! Pone encima de una imagen las capas del montaje. Las filas se reparten entre los hilos y
//! cada una la mezcla `layers.c`.

const std = @import("std");
const builtin = @import("builtin");
const tasks = @import("tasks.zig");
const drift = @import("drift.zig");

/// Lo que lee `layers.c` de una fila.
const Span = extern struct {
    above: [*]const u32,
    below: [*]const u32,
    lower: f32,
    start: f32,
    step: f32,
    width: i32,
    add: f32,
    cover: f32,
    burn: f32,
};

const native = struct {
    extern fn edilpir_lay_base(out: [*]u32, count: i32, s: *const Span) void;
    extern fn edilpir_lay_wide(out: [*]u32, count: i32, s: *const Span) void;
};

const Level = extern struct { pixels: [*]const u32, width: u32, height: u32 };

const Blend = enum(u32) { normal, add, multiply, screen, _ };

/// Una capa: la imagen con sus reducciones a la mitad, y dónde va, en píxeles.
const Layer = extern struct {
    levels: [*]const Level,
    count: usize,
    at: [2]f32,
    size: [2]f32,
    opacity: f32,
    blend: Blend,
};

const Work = struct {
    out: [*]u32,
    width: usize,
    level: Level,
    low: [2]f32,
    high: [2]f32,
    /// Lo que mide cada píxel en la imagen.
    step: [2]f32,
    span: Span,
    top: usize,
    origin: [2]f32,

    fn part(w: Work, _: usize, from: usize, to: usize) void {
        const lay = if (builtin.cpu.arch == .x86_64 and drift.ready()) &native.edilpir_lay_wide else &native.edilpir_lay_base;
        // Los píxeles que la imagen solo cubre en parte, a cada lado.
        const left: usize = @intFromFloat(w.low[0]);
        const right: usize = @intFromFloat(@ceil(w.high[0]));
        for (from + w.top..to + w.top) |y| {
            const v = @max(w.along(y, 1), 0);
            const last = w.level.height - 1;
            const above = @min(@as(u32, @intFromFloat(v)), last);
            var s = w.span;
            s.above = w.level.pixels + above * w.level.width;
            s.below = w.level.pixels + @min(above + 1, last) * w.level.width;
            s.lower = if (above == last) 0 else v - @as(f32, @floatFromInt(above));
            const tall = w.covered(y, 1);
            const line = w.out + y * w.width;
            var x = left;
            while (x < right) {
                const wide = w.covered(x, 0);
                const count = if (wide < 1) 1 else @max(@as(usize, @intFromFloat(@floor(w.high[0]))), x + 1) - x;
                var own = s;
                own.start = w.along(x, 0);
                inline for (.{ "add", "cover", "burn" }) |f| @field(own, f) *= wide * tall;
                lay(line + x, @intCast(count), &own);
                x += count;
            }
        }
    }

    /// En qué punto de la imagen cae el centro de un píxel.
    fn along(w: *const Work, i: usize, axis: usize) f32 {
        return (@as(f32, @floatFromInt(i)) + 0.5 - w.origin[axis]) * w.step[axis] - 0.5;
    }

    /// Qué parte de un píxel tapa la imagen.
    fn covered(w: *const Work, i: usize, axis: usize) f32 {
        const at: f32 = @floatFromInt(i);
        return std.math.clamp(@min(at + 1, w.high[axis]) - @max(at, w.low[axis]), 0, 1);
    }
};

export fn edilpir_montage_draw(pool: ?*tasks.Pool, out: [*]u32, width: usize, height: usize, layer: *const Layer) void {
    const o = layer.opacity;
    if (layer.count == 0 or !(o > 0)) return;
    var low: [2]f32 = undefined;
    var high: [2]f32 = undefined;
    for (0..2, [2]usize{ width, height }) |k, most| {
        if (!std.math.isFinite(layer.at[k]) or !std.math.isFinite(layer.size[k]) or !(layer.size[k] > 0)) return;
        low[k] = @max(layer.at[k], 0);
        high[k] = @min(layer.at[k] + layer.size[k], @as(f32, @floatFromInt(most)));
        if (!(high[k] > low[k])) return;
    }
    // La más pequeña de las que todavía tienen un punto por píxel.
    var which: usize = 0;
    while (which + 1 < layer.count and @as(f32, @floatFromInt(layer.levels[which + 1].width)) >= layer.size[0] * 0.98 and
        @as(f32, @floatFromInt(layer.levels[which + 1].height)) >= layer.size[1] * 0.98) which += 1;
    const level = layer.levels[which];
    const step = [2]f32{ @as(f32, @floatFromInt(level.width)) / layer.size[0], @as(f32, @floatFromInt(level.height)) / layer.size[1] };
    const span: Span = .{
        .above = undefined,
        .below = undefined,
        .lower = 0,
        .start = 0,
        .step = step[0],
        .width = @intCast(level.width),
        .add = if (layer.blend == .multiply) 0 else o,
        .cover = if (layer.blend == .add or layer.blend == .screen) 0 else o,
        .burn = switch (layer.blend) {
            .multiply => -o,
            .screen => o,
            else => 0,
        },
    };
    const top: usize = @intFromFloat(low[1]);
    const bottom: usize = @intFromFloat(@ceil(high[1]));
    const work: Work = .{ .out = out, .width = width, .level = level, .low = low, .high = high, .step = step, .span = span, .top = top, .origin = layer.at };
    tasks.split(pool, bottom - top, 16, work, Work.part);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

fn drawn(pixel: u32, below: u32, blend: Blend, opacity: f32, at: [2]f32, size: [2]f32) [16]u32 {
    var out: [16]u32 = @splat(below);
    const level: Level = .{ .pixels = @ptrCast(&pixel), .width = 1, .height = 1 };
    edilpir_montage_draw(null, &out, 4, 4, &.{ .levels = @ptrCast(&level), .count = 1, .at = at, .size = size, .opacity = opacity, .blend = blend });
    return out;
}

test "cada mezcla da lo que debe" {
    const all = [2]f32{ 4, 4 };
    const gray = 0x808080;
    try testing.expectEqual(0x204060, drawn(0xFF204060, gray, .normal, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(0x506070, drawn(0xFF204060, gray, .normal, 0.5, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(gray, drawn(0, gray, .normal, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(0xA0C0E0, drawn(0xFF204060, gray, .add, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(0xFFFFFF, drawn(0xFFFFFFFF, gray, .add, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(gray, drawn(0xFFFFFFFF, gray, .multiply, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(0, drawn(0xFF000000, gray, .multiply, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(0xFFFFFF, drawn(0xFFFFFFFF, gray, .screen, 1, .{ 0, 0 }, all)[5]);
    try testing.expectEqual(gray, drawn(0xFF000000, gray, .screen, 1, .{ 0, 0 }, all)[5]);
}

test "los bordes a medias se mezclan a medias y nada se sale" {
    const o = drawn(0xFFFFFFFF, 0, .normal, 1, .{ 0.5, 1.25 }, .{ 2, 1.5 });
    try testing.expectEqual(0, o[1]);
    try testing.expectEqual(0x606060, o[4]);
    try testing.expectEqual(0xBFBFBF, o[5]);
    try testing.expectEqual(0x606060, o[6]);
    try testing.expectEqual(0, o[7]);
    var random = std.Random.DefaultPrng.init(2);
    const r = random.random();
    var pixels: [35]u32 = undefined;
    for (&pixels) |*p| p.* = r.int(u32) | 0xFF000000;
    const level: Level = .{ .pixels = &pixels, .width = 7, .height = 5 };
    var out: [40 * 30 + 2]u32 = undefined;
    for (0..20_000) |_| {
        out[0] = 77;
        out[out.len - 1] = 77;
        const place = [4]f32{ r.floatNorm(f32) * 40, r.floatNorm(f32) * 30, @exp(r.floatNorm(f32) * 3), @exp(r.floatNorm(f32) * 3) };
        edilpir_montage_draw(null, out[1..].ptr, 40, 30, &.{ .levels = @ptrCast(&level), .count = 1, .at = place[0..2].*, .size = place[2..4].*, .opacity = r.float(f32), .blend = @enumFromInt(r.uintLessThan(u32, 4)) });
        try testing.expect(out[0] == 77 and out[out.len - 1] == 77);
    }
}

test "las dos versiones dan lo mismo" {
    if (builtin.cpu.arch != .x86_64 or !drift.ready()) return;
    var random = std.Random.DefaultPrng.init(6);
    const r = random.random();
    var rows: [2][33]u32 = undefined;
    for (&rows) |*row| for (row) |*p| {
        p.* = r.int(u32);
    };
    for (0..3000) |_| {
        const o = r.float(f32);
        const s: Span = .{ .above = &rows[0], .below = &rows[1], .lower = r.float(f32), .start = r.float(f32) * 40 - 5, .step = r.float(f32) * 2, .width = 33, .add = o, .cover = o, .burn = if (r.boolean()) o else 0 };
        var a: [61]u32 = undefined;
        for (&a) |*p| p.* = r.int(u32) & 0xFFFFFF;
        var b = a;
        native.edilpir_lay_base(&a, a.len, &s);
        native.edilpir_lay_wide(&b, b.len, &s);
        try testing.expectEqualSlices(u32, &a, &b);
    }
}
