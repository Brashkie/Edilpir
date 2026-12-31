//! Pistas de animación: claves en orden, con uno o varios valores cada una. Varios
//! dueños comparten la misma lista hasta que uno la cambia.

const std = @import("std");
const memory = @import("memory.zig");

pub const ease_smooth = 0;
pub const ease_linear = 1;
pub const ease_hold = 2;

/// Más de una hora a 24 fotogramas por segundo.
const max_frame = 100_000;
/// Lo que no cabe aquí tampoco sirve para nada en una escena.
const limit = 1e9;
/// Valores por clave como mucho: `fixed` guarda un bit por cada uno y lado.
pub const widest = 16;

pub const Keys = struct {
    refs: memory.Count = .init(1),
    width: u32,
    frames: std.ArrayListUnmanaged(f32) = .empty,
    values: std.ArrayListUnmanaged(f32) = .empty,
    /// Cómo se va de cada clave a la siguiente.
    eases: std.ArrayListUnmanaged(u32) = .empty,
    /// Por clave, las pendientes con las que se llega y con las que se sale, en
    /// unidades por fotograma.
    slopes: std.ArrayListUnmanaged(f32) = .empty,
    /// Por clave, un bit por cada pendiente que se ha fijado a mano: los de
    /// llegada desde el 0 y los de salida desde el 16. Las demás son automáticas.
    fixed: std.ArrayListUnmanaged(u32) = .empty,

    /// Pendiente de la curva `k` en la clave `i`, al llegar (0) o al salir (1). La
    /// automática es cero en un máximo o un mínimo y en lo demás está limitada, de
    /// modo que la curva no se pasa de sus claves.
    pub fn slope(s: *const Keys, i: usize, k: usize, side: usize) f32 {
        const w = s.width;
        if (s.fixed.items[i] & bit(k, side) != 0) return s.slopes.items[(i * 2 + side) * w + k];
        const frames = s.frames.items;
        if (i == 0 or i + 1 == frames.len) return 0;
        const at = s.values.items[i * w + k];
        const last = s.values.items[(i - 1) * w + k];
        const next = s.values.items[(i + 1) * w + k];
        const before = (at - last) / (frames[i] - frames[i - 1]);
        const after = (next - at) / (frames[i + 1] - frames[i]);
        if (before * after <= 0) return 0;
        const mean = (next - last) / (frames[i + 1] - frames[i - 1]);
        const most = 3.0 * @min(@abs(before), @abs(after));
        return std.math.clamp(mean, -most, most);
    }

    /// Primera clave posterior a un instante.
    fn later(s: *const Keys, at: f32) usize {
        var next: usize = 0;
        var end = s.frames.items.len;
        while (next < end) {
            const middle = (next + end) / 2;
            if (s.frames.items[middle] <= at) next = middle + 1 else end = middle;
        }
        return next;
    }

    fn sample(s: *const Keys, at: f32, out: []f32) void {
        const next = s.later(at);
        const i = if (next == 0) 0 else next - 1;
        const w = s.width;
        const frames = s.frames.items;
        const values = s.values.items;
        const ease = s.eases.items[i];
        if (next == 0 or next == frames.len or frames[i] == at or ease == ease_hold) {
            @memcpy(out, values[i * w ..][0..w]);
            return;
        }
        const span = frames[next] - frames[i];
        const t = (at - frames[i]) / span;
        for (out, 0..) |*o, k| {
            const a = values[i * w + k];
            const b = values[next * w + k];
            if (ease == ease_linear) {
                o.* = a + (b - a) * t;
                continue;
            }
            const from = s.slope(i, k, 1) * span;
            const to = s.slope(next, k, 0) * span;
            const t2 = t * t;
            const t3 = t2 * t;
            o.* = a + (b - a) * (3.0 * t2 - 2.0 * t3) + from * (t3 - 2.0 * t2 + t) + to * (t3 - t2);
        }
    }

    fn free(s: *Keys) void {
        inline for (.{ "frames", "values", "eases", "slopes", "fixed" }) |f| @field(s, f).deinit(memory.a);
        memory.a.destroy(s);
    }

    fn copy(s: *const Keys) *Keys {
        const new = memory.create(Keys);
        new.* = .{ .width = s.width };
        inline for (.{ "frames", "values", "eases", "slopes", "fixed" }) |f| {
            @field(new, f) = memory.must(@field(s, f).clone(memory.a));
        }
        return new;
    }

    fn insert(s: *Keys, i: usize, frame: f32, value: []const f32, ease: u32, slopes: []const f32, fixed: u32) void {
        const a = memory.a;
        memory.must(s.frames.insert(a, i, frame));
        memory.must(s.values.insertSlice(a, i * s.width, value));
        memory.must(s.eases.insert(a, i, ease));
        memory.must(s.slopes.insertSlice(a, i * s.width * 2, slopes));
        memory.must(s.fixed.insert(a, i, fixed));
    }

    fn drop(s: *Keys, i: usize) void {
        const w = s.width;
        _ = s.frames.orderedRemove(i);
        s.values.replaceRangeAssumeCapacity(i * w, w, &.{});
        _ = s.eases.orderedRemove(i);
        s.slopes.replaceRangeAssumeCapacity(i * w * 2, w * 2, &.{});
        _ = s.fixed.orderedRemove(i);
    }
};

fn bit(value: usize, side: usize) u32 {
    return @as(u32, 1) << @intCast(value + side * 16);
}

/// Sin claves es nula, y eso es lo que vale a ceros.
pub const Track = extern struct {
    keys: ?*Keys = null,

    pub fn isEmpty(t: Track) bool {
        return t.keys == null;
    }

    pub fn count(t: Track) usize {
        return if (t.keys) |k| k.frames.items.len else 0;
    }

    /// Fotograma de una clave.
    pub fn frameOf(t: Track, i: usize) u32 {
        return @intFromFloat(t.keys.?.frames.items[i]);
    }

    pub fn retain(t: Track) Track {
        if (t.keys) |k| memory.retain(&k.refs);
        return t;
    }

    pub fn release(t: *Track) void {
        if (t.keys) |k| if (memory.release(&k.refs)) k.free();
        t.keys = null;
    }

    /// Las claves, para cambiarlas sin que lo noten los demás dueños.
    pub fn own(t: *Track) ?*Keys {
        const k = t.keys orelse return null;
        if (memory.single(&k.refs)) return k;
        const new = k.copy();
        t.release();
        t.keys = new;
        return new;
    }

    pub fn find(t: Track, at: u32) ?usize {
        const k = t.keys orelse return null;
        const wanted: f32 = @floatFromInt(at);
        const next = k.later(wanted);
        return if (next > 0 and k.frames.items[next - 1] == wanted) next - 1 else null;
    }

    /// Pone una clave o cambia la que hay. Una nueva sigue el paso de la anterior.
    pub fn set(t: *Track, frame: u32, value: []const f32) void {
        const at = @min(frame, max_frame);
        if (t.keys == null) {
            t.keys = memory.create(Keys);
            t.keys.?.* = .{ .width = @intCast(value.len) };
        }
        const k = t.own().?;
        std.debug.assert(k.width == value.len and value.len <= widest);
        if (t.find(at)) |i| {
            @memcpy(k.values.items[i * k.width ..][0..k.width], value);
            return;
        }
        const i = k.later(@floatFromInt(at));
        const eases = k.eases.items;
        const ease = if (eases.len == 0) ease_smooth else eases[if (i == 0) 0 else i - 1];
        const flat: [widest * 2]f32 = @splat(0);
        k.insert(i, @floatFromInt(at), value, ease, flat[0 .. k.width * 2], 0);
    }

    pub fn setEase(t: *Track, frame: u32, ease: u32) void {
        const i = t.find(frame) orelse return;
        t.own().?.eases.items[i] = ease;
    }

    /// La última clave que no es posterior a un instante o, si no hay, la primera.
    pub fn before(t: Track, frame: u32) ?usize {
        const k = t.keys orelse return null;
        const next = k.later(@floatFromInt(frame));
        return if (next == 0) 0 else next - 1;
    }

    pub fn remove(t: *Track, frame: u32) bool {
        const i = t.find(frame) orelse return false;
        if (t.count() == 1) t.release() else t.own().?.drop(i);
        return true;
    }

    /// Cambia una clave de sitio. Si el destino está ocupado no hace nada.
    pub fn shift(t: *Track, from: u32, to: u32) bool {
        const at = @min(to, max_frame);
        const i = t.find(from) orelse return false;
        if (t.find(at) != null) return false;
        const k = t.own().?;
        const w = k.width;
        var value: [widest]f32 = undefined;
        var slopes: [widest * 2]f32 = undefined;
        @memcpy(value[0..w], k.values.items[i * w ..][0..w]);
        @memcpy(slopes[0 .. w * 2], k.slopes.items[i * w * 2 ..][0 .. w * 2]);
        const ease = k.eases.items[i];
        const fixed = k.fixed.items[i];
        k.drop(i);
        k.insert(k.later(@floatFromInt(at)), @floatFromInt(at), value[0..w], ease, slopes[0 .. w * 2], fixed);
        return true;
    }

    /// Mueve todas las claves a la vez. Las que quedarían antes del comienzo se juntan en
    /// una sola, con lo que valía la pista en ese momento.
    pub fn slide(t: *Track, by: i32) void {
        if (by == 0) return;
        const k = t.own() orelse return;
        const move: f32 = @floatFromInt(by);
        const w = k.width;
        if (k.frames.items[0] + move < 0) {
            var value: [widest]f32 = undefined;
            k.sample(-move, value[0..w]);
            const ease = k.eases.items[k.later(-move) -| 1];
            while (k.frames.items.len > 0 and k.frames.items[0] + move <= 0) k.drop(0);
            const flat: [widest * 2]f32 = @splat(0);
            k.insert(0, -move, value[0..w], ease, flat[0 .. w * 2], 0);
        }
        while (k.frames.items.len > 1 and k.frames.items[k.frames.items.len - 1] + move > max_frame) k.drop(k.frames.items.len - 1);
        for (k.frames.items) |*f| f.* = std.math.clamp(f.* + move, 0, max_frame);
    }

    /// Multiplica un valor en todas las claves.
    pub fn grow(t: *Track, value: usize, by: f32) void {
        const k = t.own() orelse return;
        for (0..k.frames.items.len) |i| {
            k.values.items[i * k.width + value] *= by;
            for (0..2) |side| k.slopes.items[(i * 2 + side) * k.width + value] *= by;
        }
    }

    /// Valores en un instante. Falso si no hay claves.
    pub fn sample(t: Track, at: f32, out: []f32) bool {
        const k = t.keys orelse return false;
        std.debug.assert(out.len == k.width);
        k.sample(at, out);
        return true;
    }

    pub fn equal(x: Track, y: Track) bool {
        const a = x.keys orelse return y.keys == null;
        const b = y.keys orelse return false;
        if (a == b) return true;
        if (a.width != b.width) return false;
        inline for (.{ "frames", "values", "slopes" }) |f| {
            if (!std.mem.eql(f32, @field(a, f).items, @field(b, f).items)) return false;
        }
        return std.mem.eql(u32, a.eases.items, b.eases.items) and std.mem.eql(u32, a.fixed.items, b.fixed.items);
    }
};

// ------------------------------------------------------------------ entradas

/// Las claves tal como están guardadas. Vale hasta el próximo cambio.
const View = extern struct {
    frames: [*]const f32,
    values: [*]const f32,
    eases: [*]const u32,
    slopes: [*]const f32,
    fixed: [*]const u32,
    count: usize,
};

export fn edilpir_track_view(t: *const Track, out: *View) void {
    const k = t.keys orelse return;
    out.* = .{
        .frames = k.frames.items.ptr,
        .values = k.values.items.ptr,
        .eases = k.eases.items.ptr,
        .slopes = k.slopes.items.ptr,
        .fixed = k.fixed.items.ptr,
        .count = k.frames.items.len,
    };
}

export fn edilpir_track_retain(t: *const Track) Track {
    return t.retain();
}

export fn edilpir_track_release(t: *Track) void {
    t.release();
}

export fn edilpir_track_equal(a: *const Track, b: *const Track) bool {
    return a.equal(b.*);
}

export fn edilpir_track_set(t: *Track, frame: u32, value: [*]const f32, width: usize) void {
    t.set(frame, value[0..width]);
}

export fn edilpir_track_set_ease(t: *Track, frame: u32, ease: u32) void {
    t.setEase(frame, ease);
}

export fn edilpir_track_remove(t: *Track, frame: u32) bool {
    return t.remove(frame);
}

export fn edilpir_track_shift(t: *Track, from: u32, to: u32) bool {
    return t.shift(from, to);
}

export fn edilpir_track_slide(t: *Track, by: i32) void {
    t.slide(by);
}

export fn edilpir_track_grow(t: *Track, value: usize, by: f32) void {
    t.grow(value, by);
}

export fn edilpir_track_at(t: *const Track, at: f32, out: [*]f32, width: usize) bool {
    return t.sample(at, out[0..width]);
}

/// Dónde está una clave, o el máximo si no hay.
export fn edilpir_track_find(t: *const Track, frame: u32) usize {
    return t.find(frame) orelse std.math.maxInt(usize);
}

/// La clave que manda en un fotograma, o el máximo si no hay ninguna.
export fn edilpir_track_before(t: *const Track, frame: u32) usize {
    return t.before(frame) orelse std.math.maxInt(usize);
}

pub fn edilpir_track_slope(t: *const Track, frame: u32, value: usize, side: usize, out: *f32) u32 {
    const k = t.keys orelse return 0;
    const i = t.find(frame) orelse return 0;
    if (value >= k.width) return 0;
    out.* = k.slope(i, value, side);
    return if (k.fixed.items[i] & bit(value, side) != 0) 2 else 1;
}

/// Un número no finito devuelve la pendiente a la automática.
pub export fn edilpir_track_set_slope(t: *Track, frame: u32, value: usize, side: usize, slope: f32) void {
    const i = t.find(frame) orelse return;
    if (value >= t.keys.?.width) return;
    const k = t.own().?;
    const own = std.math.isFinite(slope);
    k.slopes.items[(i * 2 + side) * k.width + value] = if (own) std.math.clamp(slope, -limit, limit) else 0;
    k.fixed.items[i] &= ~bit(value, side);
    if (own) k.fixed.items[i] |= bit(value, side);
}

pub export fn edilpir_track_set_value(t: *Track, frame: u32, value: usize, to: f32) void {
    const i = t.find(frame) orelse return;
    if (value >= t.keys.?.width or !std.math.isFinite(to)) return;
    const k = t.own().?;
    k.values.items[i * k.width + value] = std.math.clamp(to, -limit, limit);
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

fn sampled(t: Track, at: f32) ![2]f32 {
    var out: [2]f32 = undefined;
    try testing.expect(t.sample(at, &out));
    return out;
}

test "las curvas pasan por sus claves y no se salen" {
    var t: Track = .{};
    defer t.release();
    const frames = [_]u32{ 0, 10, 20, 40 };
    const values = [_][2]f32{ .{ 0, 1 }, .{ 5, 1 }, .{ 5, 3 }, .{ 9, 0 } };
    for (frames, values) |f, v| t.set(f, &v);
    for ([_]u32{ ease_smooth, ease_linear, ease_hold }) |ease| {
        for (frames) |f| t.setEase(f, ease);
        for (frames, values) |f, v| try testing.expectEqual(v, try sampled(t, @floatFromInt(f)));
        try testing.expectEqual(values[0], try sampled(t, -5));
        try testing.expectEqual(values[3], try sampled(t, 99));
        if (ease == ease_linear) try testing.expectEqual([2]f32{ 2.5, 1 }, try sampled(t, 5));
        if (ease == ease_hold) try testing.expectEqual([2]f32{ 5, 1 }, try sampled(t, 19.9));
    }
    for (frames) |f| t.setEase(f, ease_smooth);
    var last: f32 = 0;
    for (0..401) |i| {
        const v = try sampled(t, @as(f32, @floatFromInt(i)) * 0.1);
        try testing.expect(v[0] >= last - 1e-5 and v[1] >= -1e-5 and v[1] <= 3.0 + 1e-5);
        last = v[0];
    }
    // Una pendiente fijada solo cambia su valor y su lado.
    var other = t.retain();
    defer other.release();
    edilpir_track_set_slope(&t, 10, 0, 1, 2);
    var s: f32 = undefined;
    try testing.expect(edilpir_track_slope(&t, 10, 0, 1, &s) == 2 and s == 2);
    try testing.expect(edilpir_track_slope(&t, 10, 0, 0, &s) == 1 and s == 0);
    try testing.expect((try sampled(t, 15))[0] > 6 and !t.equal(other));
    try testing.expectEqual((try sampled(other, 15))[1], (try sampled(t, 15))[1]);
    try testing.expectEqual(try sampled(other, 9), try sampled(t, 9));
}

test "todas las claves se mueven y crecen a la vez" {
    var t: Track = .{};
    defer t.release();
    t.slide(5);
    for ([_]u32{ 4, 10, 20 }, [_][2]f32{ .{ 0, 1 }, .{ 6, 1 }, .{ 9, 3 } }) |f, v| t.set(f, &v);
    t.setEase(4, ease_linear);
    var old = t.retain();
    defer old.release();
    t.slide(7);
    for (0..30) |f| try testing.expectEqual(try sampled(old, @floatFromInt(f)), try sampled(t, @floatFromInt(f + 7)));
    // Las que se salen por delante se juntan en una, y lo demás vale lo mismo.
    t.slide(-14);
    try testing.expect(t.count() == 3 and t.frameOf(0) == 0 and t.frameOf(1) == 3);
    for (0..4) |f| try testing.expectApproxEqAbs((try sampled(old, @floatFromInt(f + 7)))[0], (try sampled(t, @floatFromInt(f)))[0], 1e-5);
    t.slide(-90);
    try testing.expect(t.count() == 1 and t.frameOf(0) == 0);
    try testing.expectEqual([2]f32{ 9, 3 }, try sampled(t, 0));
    t.slide(max_frame + 9);
    try testing.expectEqual(max_frame, t.frameOf(0));
    t.grow(1, 2);
    try testing.expectEqual([2]f32{ 9, 6 }, try sampled(t, 0));
}
