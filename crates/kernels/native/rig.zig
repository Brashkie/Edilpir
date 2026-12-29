//! Los huesos en la vista: dónde se ve cada articulación, cuál hay bajo el ratón y cómo
//! se dibujan.

const std = @import("std");
const m = @import("math.zig");
const interface = @import("ui.zig");
const skeleton = @import("skeleton.zig");
const Camera = @import("view.zig").Camera;
const V = m.V;
const P = m.P;
const F2 = [2]f32;

/// Distancia a la que se acierta una articulación, en píxeles.
const near = 12.0;
const bone_color = 0xE4E8F0;
const edge = 0x101114;
const chosen_color = 0xFFB02E;
const none = std.math.maxInt(u32);
/// Huesos de un esqueleto, como mucho.
const most = 256;

/// Una articulación es un número: el final de cada hueso, y a partir de `count`, el
/// principio de los que no tienen padre. Los demás principios son el final de su padre.
const Rig = extern struct {
    camera: Camera,
    /// La vista en la ventana.
    area: interface.Rect,
    to_world: m.Affine,
    joints: [*]const skeleton.Joint,
    count: usize,
    /// Si se ven con su postura, y no en reposo.
    posing: bool,
    chosen: u32,
    /// Primer extremo de un hueso que aún no tiene el segundo.
    start: P,
    started: bool,

    const Poses = [most]m.Affine;

    /// Lo que lleva a cada hueso del reposo a su sitio en el mundo.
    fn poses(r: *const Rig, out: *Poses) []const m.Affine {
        const count = @min(r.count, most);
        if (r.posing) skeleton.edilpir_bones_pose(r.joints, count, out) else @memset(out[0..count], .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 } });
        return out[0..count];
    }

    fn place(r: *const Rig, all: []const m.Affine, joint: usize) ?V {
        const tail = joint < all.len;
        const i = if (tail) joint else joint - all.len;
        const own = &r.joints[i];
        if (!tail and own.parent != none) return null;
        return m.point(&r.to_world, m.point(&all[i], if (tail) own.tail else own.head));
    }

    fn screen(r: *const Rig, p: V) ?F2 {
        const at = r.camera.project(p, .{ @floatFromInt(r.area.w), @floatFromInt(r.area.h) }) orelse return null;
        const out = F2{ at[0] + @as(f32, @floatFromInt(r.area.x)), at[1] + @as(f32, @floatFromInt(r.area.y)) };
        return if (@abs(out[0]) < 1e5 and @abs(out[1]) < 1e5) out else null;
    }
};

/// Articulación bajo el ratón y dónde está en el mundo, o `none`.
export fn edilpir_rig_pick(r: *const Rig, mouse: *const [2]i32, out: *P) u32 {
    var room: Rig.Poses = undefined;
    const all = r.poses(&room);
    var found: u32 = none;
    var best: f32 = near;
    for (0..all.len * 2) |joint| {
        const p = r.place(all, joint) orelse continue;
        const at = r.screen(p) orelse continue;
        const away = std.math.hypot(at[0] - @as(f32, @floatFromInt(mouse[0])), at[1] - @as(f32, @floatFromInt(mouse[1])));
        if (away < best or (found == none and away <= best)) {
            best = away;
            found = @intCast(joint);
            out.* = p;
        }
    }
    return found;
}

export fn edilpir_rig_draw(u: *interface.Ui, r: *const Rig) void {
    const whole = u.canvas.clip;
    defer u.canvas.clip = whole;
    u.canvas.clip = whole.cut(r.area);
    const c = u.canvas;
    var room: Rig.Poses = undefined;
    const all = r.poses(&room);
    for (all, r.joints[0..all.len], 0..) |*pose, own, i| {
        const a = r.screen(m.point(&r.to_world, m.point(pose, own.head))) orelse continue;
        const b = r.screen(m.point(&r.to_world, m.point(pose, own.tail))) orelse continue;
        // Más ancho cerca del principio, para que se vea hacia dónde va.
        const d = F2{ b[0] - a[0], b[1] - a[1] };
        const length = @max(std.math.hypot(d[0], d[1]), 1);
        const wide = @min(length * 0.1, 9) / length;
        const sides = [2]F2{
            .{ a[0] + d[0] * 0.15 - d[1] * wide, a[1] + d[1] * 0.15 + d[0] * wide },
            .{ a[0] + d[0] * 0.15 + d[1] * wide, a[1] + d[1] * 0.15 - d[0] * wide },
        };
        // Con borde oscuro, para que se vea también sobre una malla clara.
        const color: u32 = if (r.chosen == i) chosen_color else bone_color;
        for ([2]f32{ 4, 1.8 }, [2]u32{ edge, color }) |width, ink| for (sides) |side| {
            c.stroke(a, side, width, ink);
            c.stroke(side, b, width, ink);
        };
    }
    for (0..all.len * 2) |joint| {
        const at = r.screen(r.place(all, joint) orelse continue) orelse continue;
        dot(c, at, if (r.chosen == joint) chosen_color else bone_color);
    }
    if (r.started) if (r.screen(m.point(&r.to_world, r.start))) |at| dot(c, at, chosen_color);
}

fn dot(c: interface.Canvas, at: F2, color: u32) void {
    c.disc(at, 6, edge);
    c.disc(at, 4.3, color);
}

test "se elige la articulación más cercana, también con postura" {
    const up = P{ 0, 1, 0 };
    const zero = P{ 0, 0, 0 };
    const joints = [_]skeleton.Joint{
        .{ .parent = none, .head = zero, .tail = up, .turn = .{ 0, 0, -std.math.pi / 2.0 } },
        .{ .parent = 0, .head = up, .tail = .{ 0, 2, 0 }, .turn = zero },
    };
    var rig: Rig = .{
        .camera = .{ .eye = .{ 0, 0, 5 }, .right = .{ 1, 0, 0 }, .up = up, .forward = .{ 0, 0, -1 }, .tan_half_fov = 0.4, .near = 0.01 },
        .area = .{ .x = 50, .y = 0, .w = 400, .h = 400 },
        .to_world = .{ .{ 1, 0, 0 }, up, .{ 0, 0, 1 }, zero },
        .joints = &joints,
        .count = 2,
        .posing = false,
        .chosen = none,
        .start = zero,
        .started = false,
    };
    var at: P = undefined;
    // 100 píxeles por unidad, con el origen en (250, 200).
    try std.testing.expectEqual(0, edilpir_rig_pick(&rig, &.{ 252, 103 }, &at));
    try std.testing.expectEqual(1, edilpir_rig_pick(&rig, &.{ 250, 0 }, &at));
    try std.testing.expectEqual(2, edilpir_rig_pick(&rig, &.{ 250, 200 }, &at));
    try std.testing.expectEqual(none, edilpir_rig_pick(&rig, &.{ 350, 200 }, &at));
    rig.posing = true;
    try std.testing.expectEqual(0, edilpir_rig_pick(&rig, &.{ 350, 200 }, &at));
    try std.testing.expectApproxEqAbs(1, at[0], 1e-5);
}
