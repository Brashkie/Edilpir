//! El objetivo de la cámara y el acabado de la imagen: resplandor, exposición, contraste,
//! color y viñeta.
//!
//! El desenfoque lo hace `trace.zig` al lanzar los rayos. Lo de aquí se aplica a la imagen
//! ya sin ruido, con la luz todavía sin recortar, y no obliga a repetir el render.

const std = @import("std");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const a = memory.a;
const must = memory.must;

const F = @Vector(4, f32);
/// Rojo, verde, azul y uno libre.
const Dot = [4]f32;

/// Con todo a cero no cambia nada.
pub const Lens = extern struct {
    /// Radio de la abertura, en metros: a más, más se desenfoca lo que no está a `focus`.
    aperture: f32 = 0,
    /// Distancia a la que se enfoca, o 0 para enfocar lo que haya en el centro.
    focus: f32 = 0,
    /// En pasos: cada uno dobla la luz.
    exposure: f32 = 0,
    /// De -1 a 1.
    contrast: f32 = 0,
    saturation: f32 = 0,
    warmth: f32 = 0,
    /// De 0 a 1.
    bloom: f32 = 0,
    vignette: f32 = 0,

    pub fn clean(l: Lens) Lens {
        var c = l;
        inline for (.{
            .{ "aperture", 0, 100 },  .{ "focus", 0, 1e6 }, .{ "exposure", -10, 10 }, .{ "contrast", -1, 1 },
            .{ "saturation", -1, 1 }, .{ "warmth", -1, 1 }, .{ "bloom", 0, 1 },       .{ "vignette", 0, 1 },
        }) |f| @field(c, f[0]) = std.math.clamp(@field(l, f[0]), f[1], f[2]);
        return c;
    }

    /// Si hay algo más que cambiar la exposición.
    pub fn grades(l: Lens) bool {
        return l.contrast != 0 or l.saturation != 0 or l.warmth != 0 or l.bloom > 0 or l.vignette > 0;
    }
};

/// Reducciones de la imagen que se suman para hacer el resplandor.
const levels = 7;
/// Un punto suelto muy brillante no debe llenar la imagen.
const brightest = 64.0;

const Level = struct {
    from: usize = 0,
    w: usize = 0,
    h: usize = 0,
};

/// Reservas que se aprovechan de una imagen a otra.
pub const Finish = struct {
    /// Luz de cada píxel.
    image: []align(64) Dot = &.{},
    glow: []align(64) Dot = &.{},

    pub fn free(f: *Finish) void {
        a.free(f.image);
        a.free(f.glow);
        f.* = .{};
    }

    /// Sitio para la luz de una imagen de ese tamaño.
    pub fn room(f: *Finish, count: usize) [*]Dot {
        grow(&f.image, count);
        return f.image.ptr;
    }

    fn grow(list: *[]align(64) Dot, count: usize) void {
        if (list.len >= count) return;
        a.free(list.*);
        list.* = &.{};
        list.* = must(a.alignedAlloc(Dot, 64, count));
    }

    /// Lleva a `out` lo que hay en `image`.
    pub fn run(f: *Finish, pool: *tasks.Pool, wanted: Lens, exposure: f32, width: usize, height: usize, out: [*]u32) void {
        f.apply(pool, wanted, exposure, width, height, .{ .light = f.image.ptr }, out);
    }

    /// Lo mismo sobre una imagen que ya está hecha. La luz se deduce de cada color.
    pub fn retouch(pool: *tasks.Pool, lens: Lens, width: usize, height: usize, image: [*]u32) void {
        const table = guess();
        var f: Finish = .{};
        defer f.free();
        f.apply(pool, lens, 1, width, height, .{ .codes = .{ .image = image, .table = &table } }, image);
    }

    pub fn apply(f: *Finish, pool: *tasks.Pool, wanted: Lens, exposure: f32, width: usize, height: usize, source: Source, out: [*]u32) void {
        const lens = wanted.clean();
        var all: [levels]Level = @splat(.{});
        var count: usize = 0;
        if (lens.bloom > 0) {
            var from: usize = 0;
            var w = width;
            var h = height;
            while (count < levels and @min(w, h) >= 4) : (count += 1) {
                w = (w + 1) / 2;
                h = (h + 1) / 2;
                all[count] = .{ .from = from, .w = w, .h = h };
                from += w * h;
            }
            grow(&f.glow, from);
            for (0..count) |k| {
                const big: Level = if (k == 0) .{ .w = width, .h = height } else all[k - 1];
                const c: Shrink = .{
                    .in = if (k == 0) source else .{ .light = f.glow.ptr + big.from },
                    .out = f.glow.ptr + all[k].from,
                    .big = big,
                    .small = all[k],
                    // Solo resplandece lo que deslumbra.
                    .gain = if (k == 0) exposure * std.math.exp2(lens.exposure) else 0,
                };
                tasks.split(pool, all[k].h, 8, c, Shrink.part);
            }
            var k = count;
            while (k > 1) : (k -= 1) {
                const c: Add = .{ .small = f.glow.ptr + all[k - 1].from, .from = all[k - 1], .out = f.glow.ptr + all[k - 2].from, .to = all[k - 2] };
                tasks.split(pool, all[k - 2].h, 8, c, Add.part);
            }
        }
        const c: Grade = .{
            .lens = lens,
            .image = source,
            .glow = if (count > 0) f.glow.ptr else null,
            .small = all[0],
            .strength = lens.bloom / @as(f32, @floatFromInt(@max(count, 1))),
            .gain = exposure * std.math.exp2(lens.exposure),
            .w = width,
            .h = height,
            .out = out,
        };
        tasks.split(pool, height, 8, c, Grade.part);
    }
};

/// La luz que se vería como cada valor.
pub fn guess() [256]f32 {
    var table: [256]f32 = undefined;
    for (&table, 0..) |*light, code| {
        var low: f32 = 0;
        var high: f32 = whitest;
        for (0..24) |_| {
            const middle = (low + high) / 2;
            if (Grade.shown(all4(middle))[0] * 255 < @as(f32, @floatFromInt(code))) low = middle else high = middle;
        }
        light.* = high;
    }
    return table;
}

/// La luz con la que `shown` llega al blanco.
const whitest = 12.1;

/// De dónde sale la luz de cada píxel.
pub const Source = union(enum) {
    light: [*]const Dot,
    /// Todos los rojos seguidos, después los verdes y los azules.
    planes: struct { at: [*]const f32, count: usize },
    codes: struct { image: [*]const u32, table: *const [256]f32 },

    pub inline fn at(s: Source, i: usize) F {
        switch (s) {
            .light => |light| return light[i],
            .planes => |p| return .{ p.at[i], p.at[p.count + i], p.at[p.count * 2 + i], 0 },
            .codes => |c| {
                const p = c.image[i];
                return .{ c.table[p >> 16 & 255], c.table[p >> 8 & 255], c.table[p & 255], 0 };
            },
        }
    }
};

inline fn all4(x: f32) F {
    return @splat(x);
}

const lumas = F{ 0.2126, 0.7152, 0.0722, 0 };

inline fn luma(c: F) f32 {
    return @reduce(.Add, c * lumas);
}

/// Reduce a la mitad con un filtro suave de cuatro por cuatro.
const Shrink = struct {
    in: Source,
    out: [*]Dot,
    big: Level,
    small: Level,
    /// Si no es 0, deja solo lo que pasa de blanco.
    gain: f32,

    const weights = [4]f32{ 0.125, 0.375, 0.375, 0.125 };

    fn part(s: Shrink, _: usize, from: usize, to: usize) void {
        for (from..to) |y| {
            var rows: [4]usize = undefined;
            for (&rows, 0..) |*row, i| row.* = @min((2 * y + i) -| 1, s.big.h - 1) * s.big.w;
            for (s.out[y * s.small.w ..][0..s.small.w], 0..) |*out, x| {
                var sum: F = all4(0);
                for (rows, weights) |row, wy| for (weights, 0..) |wx, i| {
                    var c: F = s.in.at(row + @min((2 * x + i) -| 1, s.big.w - 1));
                    if (s.gain != 0) c = bright(c * all4(s.gain));
                    sum += c * all4(wx * wy);
                };
                out.* = sum;
            }
        }
    }

    inline fn bright(c: F) F {
        const light = luma(c);
        const keep = @max(light - 1.0, 0.0) / @max(light, 1e-6);
        return @min(c * all4(keep), all4(brightest));
    }
};

/// Lo de una imagen a la mitad de tamaño en el punto (x, y) de la grande.
inline fn enlarged(small: [*]const Dot, l: Level, x: usize, y: usize) F {
    const near = small + y / 2 * l.w;
    const far = small + (if (y % 2 == 1) @min(y / 2 + 1, l.h - 1) else (y / 2) -| 1) * l.w;
    const i = x / 2;
    const j = if (x % 2 == 1) @min(i + 1, l.w - 1) else i -| 1;
    return @as(F, near[i]) * all4(0.5625) + (@as(F, near[j]) + @as(F, far[i])) * all4(0.1875) + @as(F, far[j]) * all4(0.0625);
}

const Add = struct {
    small: [*]const Dot,
    from: Level,
    out: [*]Dot,
    to: Level,

    fn part(s: Add, _: usize, from: usize, to: usize) void {
        for (from..to) |y| for (s.out[y * s.to.w ..][0..s.to.w], 0..) |*out, x| {
            out.* = @as(F, out.*) + enlarged(s.small, s.from, x, y);
        };
    }
};

const Grade = struct {
    lens: Lens,
    image: Source,
    glow: ?[*]const Dot,
    small: Level,
    strength: f32,
    gain: f32,
    w: usize,
    h: usize,
    out: [*]u32,

    fn part(g: Grade, _: usize, from: usize, to: usize) void {
        const l = g.lens;
        const cx = @as(f32, @floatFromInt(g.w)) * 0.5;
        const cy = @as(f32, @floatFromInt(g.h)) * 0.5;
        const corner = 1.0 / (cx * cx + cy * cy);
        var tint = F{ 1 + 0.3 * l.warmth, 1, 1 - 0.3 * l.warmth, 0 };
        // Más cálido, pero igual de claro.
        tint /= all4(luma(tint));
        const gain = tint * all4(g.gain);
        for (from..to) |y| {
            const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            for (0..g.w) |x| {
                var c = g.image.at(y * g.w + x) * gain;
                // El resplandor ya lleva la exposición.
                if (g.glow) |glow| c += enlarged(glow, g.small, x, y) * tint * all4(g.strength);
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const shade = 1.0 / (1.0 + l.vignette * 1.5 * (dx * dx + dy * dy) * corner);
                c *= all4(shade * shade);
                const gray = all4(luma(c));
                c = @max(gray + (c - gray) * all4(1 + l.saturation), all4(0));
                var s = shown(c);
                // Una curva en ese que no recorta, o al revés, hacia el gris.
                s = if (l.contrast >= 0)
                    s + (s * s * (all4(3) - all4(2) * s) - s) * all4(l.contrast)
                else
                    s + (all4(0.5) - s) * all4(-0.8 * l.contrast);
                const bytes: @Vector(4, u32) = @intFromFloat(s * all4(255) + all4(0.5));
                g.out[y * g.w + x] = bytes[0] << 16 | bytes[1] << 8 | bytes[2];
            }
        }
    }

    /// La misma curva que `encode` en `image.c`.
    inline fn shown(light: F) F {
        var x = @min(light * all4(0.6), all4(1e4));
        x = x * (all4(2.51) * x + all4(0.03)) / (x * (all4(2.43) * x + all4(0.59)) + all4(0.14));
        x = @min(x, all4(1));
        const p = @sqrt(x);
        const q = @sqrt(p);
        const r = @sqrt(q);
        const s = all4(0.662002687) * p + all4(0.684122060) * q - all4(0.323583601) * r - all4(0.0225411470) * x;
        return @min(@max(s, all4(0)), all4(1));
    }
};

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

test "el acabado hace lo que dice y no se sale en tamaños raros" {
    const pool = tasks.Pool.open(2);
    defer pool.close();
    for ([_][2]usize{ .{ 1, 1 }, .{ 3, 9 }, .{ 64, 40 }, .{ 65, 41 }, .{ 200, 5 } }) |size| {
        const w = size[0];
        const h = size[1];
        var f: Finish = .{};
        defer f.free();
        const light = f.room(w * h);
        const out = try testing.allocator.alloc(u32, w * h);
        defer testing.allocator.free(out);
        for (0..w * h) |i| light[i] = .{ 0.2, 0.2, 0.2, 0 };
        f.run(pool, .{}, 1, w, h, out.ptr);
        const plain = out[0] & 255;
        for (out) |p| try testing.expectEqual(plain * 0x10101, p);
        // Sin nada que deslumbre no hay resplandor.
        f.run(pool, .{ .bloom = 1 }, 1, w, h, out.ptr);
        for (out) |p| try testing.expectEqual(plain * 0x10101, p);
        f.run(pool, .{ .exposure = 1 }, 1, w, h, out.ptr);
        try testing.expect(out[0] & 255 > plain);
        f.run(pool, .{ .warmth = 1 }, 1, w, h, out.ptr);
        try testing.expect(out[0] >> 16 > out[0] & 255);
        f.run(pool, .{ .vignette = 1 }, 1, w, h, out.ptr);
        try testing.expect(out[0] & 255 <= out[h / 2 * w + w / 2] & 255);
        // Una imagen hecha se queda como estaba, o casi, si no se le pide nada.
        for (out, 0..) |*p, i| p.* = @intCast((i * 2654435761) & 0xFFFFFF);
        const before = try testing.allocator.dupe(u32, out);
        defer testing.allocator.free(before);
        Finish.retouch(pool, .{}, w, h, out.ptr);
        for (out, before) |p, q| for ([_]u5{ 0, 8, 16 }) |s| {
            try testing.expect(@abs(@as(i32, @intCast(p >> s & 255)) - @as(i32, @intCast(q >> s & 255))) <= 1);
        };
        Finish.retouch(pool, .{ .saturation = -1, .bloom = 0.5 }, w, h, out.ptr);
        for (out) |p| try testing.expect(p & 255 == p >> 16);
        // Un punto que deslumbra se extiende, y menos cuanto más lejos.
        if (w < 64) continue;
        light[h / 2 * w + w / 2] = .{ 60, 60, 60, 0 };
        f.run(pool, .{ .bloom = 1 }, 1, w, h, out.ptr);
        const near = out[h / 2 * w + w / 2 + 2] & 255;
        const far = out[h / 2 * w + 1] & 255;
        try testing.expect(near > far and far >= plain);
        // Valores absurdos.
        light[0] = .{ 1e30, 0, 1e-30, 0 };
        f.run(pool, .{ .bloom = 9, .contrast = -7, .saturation = 5, .exposure = 400, .vignette = -3 }, 1, w, h, out.ptr);
    }
}
