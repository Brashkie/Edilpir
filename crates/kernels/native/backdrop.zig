//! El fondo de la vista de trabajo.

pub fn backdrop(y: usize, height: u32) u32 {
    const t = (@as(f32, @floatFromInt(@as(u32, @intCast(y)))) + 0.5) / @as(f32, @floatFromInt(height));
    var color: u32 = 0;
    for ([3][2]f32{ .{ 66, 32 }, .{ 70, 33 }, .{ 78, 38 } }) |c| {
        color = color << 8 | @as(u32, @intFromFloat(c[0] + (c[1] - c[0]) * t));
    }
    return color;
}
