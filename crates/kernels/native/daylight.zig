//! La luz del mundo: el sol y el cielo, con degradado o con atmósfera. La usan el render y la
//! vista de materiales, y sale igual en los dos.

const m = @import("math.zig");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const stage = @import("stage.zig");
const air = @import("sky.zig");
const World = @import("scene.zig").World;

const V = m.V;
const P = m.P;
const splat = m.splat;

pub const Daylight = struct {
    /// Tablas del cielo, con qué altura del sol y bruma se calcularon, y su resultado.
    model: ?*air.Model = null,
    key: [2]f32 = .{ 0, 0 },
    colors: air.Colors = undefined,
    sun: P = undefined,
    /// El cielo con la intensidad de la escena.
    sky: air.Colors = undefined,
    has_sky: bool = false,

    pub fn table(d: *const Daylight) ?[*]const P {
        return if (d.has_sky) &d.sky else null;
    }

    pub fn update(d: *Daylight, pool: *tasks.Pool, world: *const World) stage.Light {
        const azimuth, const elevation, const power = world.sun;
        const strength = @max(world.sky_strength, 0);
        var light: stage.Light = .{
            .sun_direction = .{ @sin(azimuth) * @cos(elevation), @sin(elevation), @cos(azimuth) * @cos(elevation) },
            .sun = V{ 1.0, 0.93, 0.82 } * splat(@max(power, 0)),
            .zenith = V{ 0.28, 0.48, 0.95 } * splat(strength),
            .horizon = V{ 0.85, 0.92, 1.0 } * splat(strength),
            .ground = V{ 0.22, 0.21, 0.20 } * splat(strength),
        };
        d.has_sky = world.sky == 1;
        if (!d.has_sky) return light;
        const key = [2]f32{ elevation, world.haze };
        const known = d.model != null and d.key[1] == key[1];
        if (!known or d.key[0] != key[0]) {
            if (d.model == null) d.model = memory.create(air.Model);
            air.compute(d.model.?, known, elevation, world.haze, pool, &d.colors, &d.sun);
            d.key = key;
        }
        // Con el sol alto queda tan claro como el degradado.
        const gain = splat(strength * 14.0);
        var mean = splat(0);
        for (&d.sky, &d.colors) |*color, own| {
            const c = @as(V, own) * gain;
            color.* = c;
            mean += c * splat(1.0 / @as(f32, d.sky.len));
        }
        const sun = splat(@max(power, 0) * 1.25) * @as(V, d.sun);
        light.sun = sun;
        light.horizon = mean;
        // El suelo que rodea la escena refleja una parte de lo que recibe.
        light.ground = splat(0.25) * (mean + sun * splat(@max(light.sun_direction[1], 0) / @import("std").math.pi));
        return light;
    }

    pub fn free(d: *Daylight) void {
        if (d.model) |model| memory.a.destroy(model);
        d.model = null;
    }
};
