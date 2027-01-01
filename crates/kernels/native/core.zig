//! Núcleo de cálculo que se compila una sola vez, sin instrucciones especiales:
//! matemáticas, mallas, escultura, esqueletos, animación, documento e interfaz.

const std = @import("std");
const m = @import("math.zig");
const shader = @import("shader.zig");
const compose = @import("compose.zig");
const behave = @import("behave.zig");

/// Solo actúa en las compilaciones de prueba: dice qué ha pasado y para.
pub const panic = std.debug.simple_panic;

comptime {
    @export(&m.rotation, .{ .name = "edilpir_rotation" });
    @export(&m.euler, .{ .name = "edilpir_euler" });
    @export(&m.inverse, .{ .name = "edilpir_inverse" });
    @export(&m.nearestTurn, .{ .name = "edilpir_nearest_turn" });
    @export(&shader.attach, .{ .name = "edilpir_shader_attach" });
    @export(&shader.check, .{ .name = "edilpir_shader_check" });
    @export(&compose.check, .{ .name = "edilpir_compose_check" });
    @export(&shader.average, .{ .name = "edilpir_shader_average" });
    @export(&behave.check, .{ .name = "edilpir_behave_check" });
    @export(&behave.looks, .{ .name = "edilpir_behave_looks" });
    @export(&behave.step, .{ .name = "edilpir_behave_run" });
    _ = @import("graph.zig");
    _ = @import("geometry.zig");
    _ = @import("gizmo.zig");
    _ = @import("glow.zig");
    _ = @import("menus.zig");
    _ = @import("bars.zig");
    _ = @import("bvh.zig");
    _ = @import("render.zig");
    _ = @import("sculpt.zig");
    _ = @import("stroke.zig");
    _ = @import("rig.zig");
    _ = @import("outline.zig");
    _ = @import("solid.zig");
    _ = @import("sky.zig");
    _ = @import("skeleton.zig");
    _ = @import("bind.zig");
    _ = @import("side.zig");
    _ = @import("shelf.zig");
    _ = @import("code.zig");
    _ = @import("library.zig");
    _ = @import("montage.zig");
    _ = @import("physics.zig");
    _ = @import("skin.zig");
    _ = @import("tasks.zig");
    _ = @import("comb.zig");
    _ = @import("strands.zig");
    _ = @import("sparks.zig");
    _ = @import("crowd.zig");
    _ = @import("shatter.zig");
    _ = @import("track.zig");
    _ = @import("scene.zig");
    _ = @import("select.zig");
    _ = @import("reach.zig");
    _ = @import("timeline.zig");
    _ = @import("ui.zig");
    _ = @import("unique.zig");
    _ = @import("view.zig");
    _ = @import("walk.zig");
    _ = @import("gait.zig");
}
