//! Un vídeo `.mp4` o `.mov`, para pedirle la imagen que se quiera.
//!
//! Casi todas sus imágenes dependen de otras: para llegar a una hay que empezar por la
//! última suelta que haya antes. Por eso se guarda por dónde se iba, y seguir hacia delante
//! solo cuesta una imagen.

const std = @import("std");
const picture = @import("picture.zig");
const memory = @import("memory.zig");
const mp4 = @import("mp4.zig");
const h264 = @import("h264.zig");
const h265 = @import("h265.zig");
const vp9 = @import("vp9.zig");
const av1 = @import("far1.zig");
const crew = @import("crew.zig");
const reel = @import("reel.zig");
const Allocator = std.mem.Allocator;
const Report = picture.Report;
const Failure = picture.Failure;
const a = memory.a;

const Sample = struct {
    from: usize,
    len: usize,
    /// Su puesto en el orden en que se enseñan.
    tag: u32,
    key: bool,
};

/// El que toca según cómo venga el vídeo.
const Decoder = union(enum) {
    first: h264.Decoder,
    second: h265.Decoder,
    third: vp9.Decoder,
    fourth: av1.Decoder,

    fn init(code: [4]u8) Decoder {
        return if (std.mem.eql(u8, &code, "vp09")) .{ .third = .{ .keep = 17 } } else if (std.mem.eql(u8, &code, "av01")) .{ .fourth = .{ .keep = 17 } } else if (isNew(code)) .{ .second = .{ .keep = 17 } } else .{ .first = .{ .keep = 17 } };
    }
    fn deinit(d: *Decoder) void {
        switch (d.*) {
            inline else => |*own| own.deinit(),
        }
    }
    fn setup(d: *Decoder, head: []const u8, report: *Report) Failure!void {
        switch (d.*) {
            inline else => |*own| own.setup(head) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => report.say(own.why),
            },
        }
    }
    fn restart(d: *Decoder) void {
        switch (d.*) {
            inline else => |*own| own.restart(),
        }
    }
    fn has(d: *const Decoder, tag: u32) bool {
        return switch (d.*) {
            inline else => |*own| own.find(tag) != null,
        };
    }
    /// Descifra la primera de `all`; `tag` es la que hace falta.
    fn decode(d: *Decoder, data: []const u8, all: []const Sample, tag: u32, report: *Report) Failure!void {
        switch (d.*) {
            inline else => |*own, which| {
                own.wanted = tag;
                (switch (which) {
                    .first, .third, .fourth => own.decode(data[all[0].from..][0..all[0].len], all[0].tag),
                    // De paso, va leyendo las que vienen detrás.
                    .second => blk: {
                        while (own.frames.items.len <= @min(h265.ahead, all.len - 1)) {
                            const s = &all[own.frames.items.len];
                            if (!(own.feed(data[s.from..][0..s.len], s.tag) catch |e| break :blk e)) break;
                        }
                        break :blk own.advance();
                    },
                }) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unsupported => return report.say(own.why),
                    // Se tapa con la anterior.
                    error.Damaged => {},
                };
            },
        }
    }
    /// La que se pidió, o la última si aquella no ha salido.
    fn look(d: *const Decoder, tag: u32) ?View {
        switch (d.*) {
            .first => |*own| {
                const p = own.find(tag) orelse own.last orelse return null;
                const s = &(own.current orelse return null);
                var out: View = .{ .width = own.wide * 16, .height = own.tall * 16, .crop = s.crop, .full = s.full, .matrix = s.matrix, .ten = s.ten, .transfer = s.transfer, .fields = !s.whole, .planes = undefined };
                for (&out.planes, &p.planes) |*o, *plane| o.* = .{ .data = plane.data, .stride = plane.stride };
                return out;
            },
            .second => |*own| {
                const p = own.find(tag) orelse own.last orelse return null;
                const s = &(own.current orelse return null);
                var out: View = .{ .width = s.width, .height = s.height, .crop = s.crop, .full = s.full, .matrix = s.matrix, .ten = s.ten, .transfer = s.transfer, .planes = undefined };
                for (&out.planes, 0..) |*o, k| {
                    const plane = own.plane(k);
                    const grain: usize = if (s.ten) 2 else 1;
                    o.* = .{ .data = p.data[plane.from * grain ..], .stride = plane.stride * grain };
                }
                return out;
            },
            .third => |*own| {
                const p = own.find(tag) orelse own.last orelse return null;
                const width = std.mem.alignForward(usize, p.width, 2);
                const height = std.mem.alignForward(usize, p.height, 2);
                var out: View = .{ .width = width, .height = height, .crop = .{ 0, width - p.width, 0, height - p.height }, .full = own.full, .matrix = own.matrix, .ten = p.ten, .transfer = own.transfer, .planes = undefined };
                const grain: usize = if (p.ten) 2 else 1;
                for (&out.planes, p.from, p.stride) |*o, from, stride| o.* = .{ .data = p.data[from * grain ..], .stride = stride * grain };
                return out;
            },
            .fourth => |*own| {
                const p = own.look(tag, true) orelse return null;
                const width = std.mem.alignForward(usize, p.width, 2);
                const height = std.mem.alignForward(usize, p.height, 2);
                var out: View = .{ .width = width, .height = height, .crop = .{ 0, width - p.width, 0, height - p.height }, .full = p.full, .matrix = p.matrix, .ten = p.ten, .transfer = p.transfer, .planes = undefined };
                for (&out.planes, &p.planes) |*o, *plane| o.* = .{ .data = plane.data[0..plane.size], .stride = plane.stride };
                return out;
            },
        }
    }
};

pub fn isNew(code: [4]u8) bool {
    return for ([_]*const [4]u8{ "hvc1", "hev1", "dvh1", "dvhe" }) |n| {
        if (std.mem.eql(u8, &code, n)) break true;
    } else false;
}

/// Una imagen descifrada, tal como la deja cualquiera de ellos.
const View = struct {
    planes: [3]struct { data: []const u8, stride: usize },
    width: usize,
    height: usize,
    crop: [4]usize,
    full: bool,
    matrix: u32,
    /// Diez bits por punto, en dos bytes.
    ten: bool = false,
    transfer: u32 = 2,
    /// Las filas pares y las impares pueden ser de momentos distintos.
    fields: bool = false,

    /// Una fila sin los dientes que deja lo que se mueve cuando la imagen viene en dos campos:
    /// donde los hay, el segundo se cambia por la media de las filas del primero.
    fn calm(v: *const View, k: usize, y: usize, room: []u8) []const u8 {
        const tall = if (k == 0) v.height else v.height / 2;
        const own = v.row(k, y, room);
        if (!v.fields or y & 1 == 0 or y < 2 or y + 2 >= tall or own.len > widest) return own;
        var rooms: [4][widest]u8 = undefined;
        var near: [4][]const u8 = undefined;
        for (&near, &rooms, [4]usize{ y - 2, y - 1, y + 1, y + 2 }) |*o, *r, at| o.* = v.row(k, at, r);
        for (room[0..own.len], own, near[0], near[1], near[2], near[3]) |*o, x, far, up, down, low| {
            const a_ = @as(i32, up) - x;
            const b = @as(i32, down) - x;
            // Las dos del otro campo se apartan hacia el mismo lado, y las del suyo se parecen.
            const teeth = a_ * b > 64 and @abs(@as(i32, far) - x) + @abs(@as(i32, low) - x) < @abs(a_) + @abs(b);
            o.* = if (teeth) @intCast((@as(u32, up) + down + 1) >> 1) else x;
        }
        return room[0..own.len];
    }
    const widest = 4096;

    /// Una fila de un plano a ocho bits. `room` es para cuando hay que pasarla.
    fn row(v: *const View, k: usize, y: usize, room: []u8) []const u8 {
        const from = v.planes[k].data[y * v.planes[k].stride ..];
        const n = if (k == 0) v.width else v.width / 2;
        if (!v.ten) return from[0..n];
        for (room[0..n], v.wide(k, y)) |*o, x| o.* = @intCast(@min((x + 2) >> 2, 255));
        return room[0..n];
    }
    fn wide(v: *const View, k: usize, y: usize) []const u16 {
        const n = if (k == 0) v.width else v.width / 2;
        const from: []align(2) const u8 = @alignCast(v.planes[k].data[y * v.planes[k].stride ..][0 .. n * 2]);
        return std.mem.bytesAsSlice(u16, from);
    }
};

/// Por dónde va una lectura. Con dos se pueden ver a la vez dos trozos del mismo vídeo.
const Reader = struct {
    decoder: Decoder,
    /// La siguiente que toca descifrar.
    next: usize = std.math.maxInt(usize),
    used: u64 = 0,
};

pub const Film = struct {
    code: [4]u8 = @splat(0),
    head: []const u8,
    samples: []const Sample,
    /// Dónde está, en el archivo, la que va en cada puesto.
    places: []const u32,
    /// La que se ve en cada fotograma.
    shown: []const u32,
    turns: u2,
    readers: [2]?Reader = .{ null, null },
    clock: u64 = 0,

    pub fn close(f: *Film) void {
        for (&f.readers) |*r| if (r.*) |*own| own.decoder.deinit();
        a.free(f.head);
        a.free(f.samples);
        a.free(f.places);
        a.free(f.shown);
        a.destroy(f);
    }

    /// Desde dónde hay que empezar para llegar a la imagen `at`.
    fn start(f: *const Film, at: usize) usize {
        const tag = f.samples[at].tag;
        var i = at;
        while (i > 0) : (i -= 1) {
            // Las que se ven antes que la suelta todavía dependen de lo anterior a ella.
            if (f.samples[i].key and f.samples[i].tag <= tag) return i;
        }
        return 0;
    }

    fn reader(f: *Film, i: usize) Failure!*Reader {
        if (f.readers[i] == null) f.readers[i] = .{ .decoder = .init(f.code) };
        return &f.readers[i].?;
    }

    pub fn picture_(f: *Film, data: []const u8, index: usize, report: *Report) Failure!*const Decoder {
        const tag = f.shown[@min(index, f.shown.len - 1)];
        const at: usize = f.places[tag];
        f.clock += 1;
        const from = f.start(at);
        var best: usize = 0;
        var cost: usize = std.math.maxInt(usize);
        for (&f.readers, 0..) |*r, i| if (r.*) |*own| {
            if (own.decoder.has(tag)) {
                own.used = f.clock;
                return &own.decoder;
            }
            if (own.next <= at and own.next >= from and at - own.next < cost) {
                best = i;
                cost = at - own.next;
            }
        };
        if (cost == std.math.maxInt(usize)) {
            // Se empieza de nuevo, con la que lleve más tiempo sin usarse.
            for (f.readers, 0..) |r, i| {
                const old = if (r) |own| own.used else 0;
                if (old < (if (f.readers[best]) |own| own.used else 0)) best = i;
            }
            const r = try f.reader(best);
            if (r.next == std.math.maxInt(usize)) try r.decoder.setup(f.head, report);
            r.decoder.restart();
            r.next = from;
        }
        const r = &f.readers[best].?;
        r.used = f.clock;
        while (r.next <= at) {
            r.next += 1;
            try r.decoder.decode(data, f.samples[r.next - 1 ..], tag, report);
        }
        return &r.decoder;
    }

    /// La imagen, lista para mezclarla.
    pub fn frame(f: *Film, own: Allocator, data: []const u8, index: usize, key: f32, out: *picture.Opened, report: *Report) Failure!void {
        const tag = f.shown[@min(index, f.shown.len - 1)];
        const d = try f.picture_(data, index, report);
        const p = d.look(tag) orelse return report.say("esa parte del vídeo está dañada");
        const image = try color(own, &p, f.turns, key > 0);
        if (key > 0) reel.mixable(image, key);
        try reel.present(own, image, out);
    }
};

/// Pasa de luz y dos colores a rojo, verde y azul, sin los bordes que sobran y girada como
/// se grabó.
fn color(own: Allocator, p: *const View, turns: u2, straight: bool) Allocator.Error!picture.Image {
    const w = p.width - p.crop[0] - p.crop[1];
    const h = p.height - p.crop[2] - p.crop[3];
    const pixels = try own.alloc(u32, w * h);
    const threads = (h + Rows.many - 1) / Rows.many;
    // Las que tienen más brillo del que cabe en una pantalla corriente se pasan aparte.
    const bright = p.ten and (p.transfer == 16 or p.transfer == 18);
    const size = 6 * (p.width + 32);
    var rows: Rows = .{ .view = p, .by = weights(p, h, straight), .out = pixels, .width = w, .height = h, .glow = null, .size = size, .room = try own.alloc(i16, size * threads) };
    if (bright) {
        const glow = try own.create(Glow);
        glow.* = .init(p, straight);
        rows.glow = glow;
    }
    crew.run(threads, &rows, Rows.run);
    if (turns == 0) return .{ .width = w, .height = h, .pixels = pixels };
    const turned = try own.alloc(u32, w * h);
    if (turns == 2) {
        for (turned, 0..) |*o, i| o.* = pixels[w * h - 1 - i];
        return .{ .width = w, .height = h, .pixels = turned };
    }
    for (0..h) |y| for (0..w) |x| {
        turned[if (turns == 1) x * h + h - 1 - y else (w - 1 - x) * h + y] = pixels[y * w + x];
    };
    return .{ .width = h, .height = w, .pixels = turned };
}

/// Cuánto pesan el rojo y el azul en la luz.
fn shares(matrix: u32, h: usize) [2]f32 {
    return switch (matrix) {
        1 => .{ 0.2126, 0.0722 },
        9, 10 => .{ 0.2627, 0.0593 },
        4, 5, 6, 7 => .{ 0.299, 0.114 },
        else => if (h >= 720) .{ 0.2126, 0.0722 } else .{ 0.299, 0.114 },
    };
}

fn weights(p: *const View, h: usize, straight: bool) Weights {
    const kr, const kb = shares(p.matrix, h);
    const kg = 1 - kr - kb;
    const light: f32 = if (p.full) 1 else 255.0 / 219.0;
    const tone: f32 = if (p.full) 1 else 255.0 / 224.0;
    const fixed = struct {
        fn fixed(x: f32) i16 {
            return @intFromFloat(@round(x * (1 << 13)));
        }
    }.fixed;
    return .{
        .low = if (p.full) 0 else 16,
        .light = fixed(light),
        .red = fixed(2 * (1 - kr) * tone),
        .green = .{ fixed(-2 * (1 - kb) * kb / kg * tone), fixed(-2 * (1 - kr) * kr / kg * tone) },
        .blue = fixed(2 * (1 - kb) * tone),
        .swap = !straight,
    };
}

/// Las filas de una imagen, repartidas entre los hilos.
const Rows = struct {
    const many = 32;

    view: *const View,
    by: Weights,
    out: []u32,
    width: usize,
    height: usize,
    glow: ?*const Glow,
    size: usize,
    room: []i16,

    fn run(r: *Rows, i: usize) void {
        const p = r.view;
        const w = r.width;
        const own = r.room[i * r.size ..][0..r.size];
        const colors = own[0 .. 2 * (w + 32)];
        const bytes = std.mem.sliceAsBytes(own[2 * (w + 32) ..]);
        const each = p.width + 32;
        for (i * many..@min((i + 1) * many, r.height)) |y| {
            const at = y + p.crop[2];
            const out = r.out[y * w ..][0..w];
            if (r.glow) |g| {
                g.row(p, at, out);
                continue;
            }
            // El color de cada fila cae entre dos de las suyas.
            const near = at / 2;
            const other = if (at & 1 == 0) near -| 1 else @min(near + 1, p.height / 2 - 1);
            for (0..2) |k| widen(p.calm(1 + k, near, bytes[0..each]), p.calm(1 + k, other, bytes[each..][0..each]), p.crop[0] / 2, colors[k * (w + 32) ..][0..w]);
            row(p.calm(0, at, bytes[0..each])[p.crop[0]..][0..w], colors[0..w], colors[w + 32 ..][0..w], &r.by, out);
        }
    }
};

/// El vídeo de mucho brillo (HDR) de los móviles, para una pantalla corriente: lo normal se
/// ve como es y las luces se aprietan poco a poco en lo que queda hasta el blanco.
const Glow = struct {
    /// De lo que va en el archivo a luz; 1 es un papel blanco.
    light: [1024]f32,
    /// Lo que sube el conjunto según lo claro que sea.
    lift: [1025]f32,
    /// De luz a lo que se enseña.
    out: [4097]u8,
    low: f32,
    scale: [2]f32,
    red: f32,
    green: [2]f32,
    blue: f32,
    swap: bool,

    fn init(p: *const View, straight: bool) Glow {
        var g: Glow = undefined;
        const kr, const kb = shares(p.matrix, 1080);
        const kg = 1 - kr - kb;
        g.low = if (p.full) 0 else 64;
        g.scale = if (p.full) .{ 1.0 / 1023.0, 1.0 / 1023.0 } else .{ 1.0 / 876.0, 1.0 / 896.0 };
        g.red = 2 * (1 - kr);
        g.blue = 2 * (1 - kb);
        g.green = .{ -2 * (1 - kb) * kb / kg, -2 * (1 - kr) * kr / kg };
        g.swap = !straight;
        const paper: f32 = 203;
        for (&g.light, 0..) |*o, i| {
            const x = @as(f32, @floatFromInt(i)) / 1023;
            if (p.transfer == 18) {
                o.* = if (x <= 0.5) x * x / 3 else (@exp((x - 0.55991073) / 0.17883277) + 0.28466892) / 12;
            } else {
                const root = std.math.pow(f32, x, 1.0 / 78.84375);
                o.* = 10000 / paper * std.math.pow(f32, @max(root - 0.8359375, 0) / (18.8515625 - 18.6875 * root), 1.0 / 0.1593017578125);
            }
        }
        for (&g.lift, 0..) |*o, i| o.* = if (p.transfer == 18) 1000 / paper * std.math.pow(f32, @as(f32, @floatFromInt(i)) / 1024, 0.2) else 1;
        for (&g.out, 0..) |*o, i| {
            const x = @as(f32, @floatFromInt(i)) / 4096;
            // La tabla va por la raíz, que lo oscuro necesita más finura.
            const v = x * x;
            const y = if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
            o.* = @intFromFloat(@round(y * 255));
        }
        return g;
    }

    fn row(g: *const Glow, p: *const View, y: usize, out: []u32) void {
        const lights = p.wide(0, y);
        const near = [2][]const u16{ p.wide(1, y / 2), p.wide(2, y / 2) };
        const beside = if (y & 1 == 0) y / 2 -| 1 else @min(y / 2 + 1, p.height / 2 - 1);
        const other = [2][]const u16{ p.wide(1, beside), p.wide(2, beside) };
        for (out, p.crop[0]..) |*o, x| {
            const next = @min(x / 2 + (x & 1), p.width / 2 - 1);
            var c: [2]f32 = undefined;
            for (&c, near, other) |*v, a_, b| {
                const sum = 3 * (@as(u32, a_[x / 2]) + a_[next]) + b[x / 2] + b[next];
                v.* = (@as(f32, @floatFromInt(sum)) / 8 - 512) * g.scale[1];
            }
            const l = (@as(f32, @floatFromInt(lights[x])) - g.low) * g.scale[0];
            var rgb: [3]f32 = undefined;
            for (&rgb, [3]f32{ l + g.red * c[1], l + g.green[0] * c[0] + g.green[1] * c[1], l + g.blue * c[0] }) |*v, e| {
                v.* = g.light[@intFromFloat(@min(@max(e, 0), 1) * 1023 + 0.5)];
            }
            const whole = 0.2627 * rgb[0] + 0.678 * rgb[1] + 0.0593 * rgb[2];
            const lift = g.lift[@intFromFloat(@min(whole, 1) * 1024)];
            // Los colores más vivos de este vídeo no caben: se quedan en el borde.
            var v = [3]f32{
                1.6605 * rgb[0] - 0.5876 * rgb[1] - 0.0728 * rgb[2],
                -0.1246 * rgb[0] + 1.1329 * rgb[1] - 0.0083 * rgb[2],
                -0.0182 * rgb[0] - 0.1006 * rgb[1] + 1.1187 * rgb[2],
            };
            const most = @max(v[0], v[1], v[2]) * lift;
            const knee = 0.5;
            const by = if (most <= knee) lift else lift * (1 - (1 - knee) * @exp(-(most - knee) / (1 - knee))) / most;
            var bytes: [4]u8 = .{ 0, 0, 0, 255 };
            for (&v, 0..) |*e, k| bytes[if (g.swap) 2 - k else k] = g.out[@intFromFloat(@sqrt(@min(@max(e.* * by, 0), 1)) * 4096)];
            o.* = @bitCast(bytes);
        }
    }
};

/// Con trece bits tras la coma.
const Weights = struct { low: i16, light: i16, red: i16, green: [2]i16, blue: i16, swap: bool };

/// Una fila de color al doble de ancho, mezclada con la de al lado. Ocho veces mayor.
fn widen(near: []const u8, other: []const u8, from: usize, out: []i16) void {
    @setRuntimeSafety(false);
    const V = @Vector(8, i16);
    const last = near.len - 1;
    var i: usize = 0;
    while (2 * i + 16 <= out.len and from + i + 9 <= near.len) : (i += 8) {
        const load = struct {
            inline fn load(p: *const [8]u8) V {
                return @as(@Vector(8, u8), p.*);
            }
        }.load;
        const at = from + i;
        const three: V = @splat(3);
        const zero: V = @splat(512);
        const v = load(near[at..][0..8]) * three + load(other[at..][0..8]) - zero;
        const u = load(near[at + 1 ..][0..8]) * three + load(other[at + 1 ..][0..8]) - zero;
        out[2 * i ..][0..16].* = std.simd.interlace(.{ v + v, v + u });
    }
    while (2 * i < out.len) : (i += 1) {
        const at = @min(from + i, last);
        const next = @min(at + 1, last);
        const v = 3 * @as(i16, near[at]) + other[at] - 512;
        const u = 3 * @as(i16, near[next]) + other[next] - 512;
        out[2 * i] = 2 * v;
        if (2 * i + 1 < out.len) out[2 * i + 1] = v + u;
    }
}

/// Todo en 16 bits, que es lo que cualquier procesador multiplica de ocho en ocho.
fn row(light: []const u8, blue: []const i16, red: []const i16, by: *const Weights, out: []u32) void {
    @setRuntimeSafety(false);
    const V = @Vector(8, i16);
    const do = struct {
        /// La mitad alta del producto.
        inline fn times(x: V, y: i16) V {
            const W = @Vector(8, i32);
            return @truncate(@as(W, x) * @as(W, @as(V, @splat(y))) >> @splat(16));
        }
        inline fn end(x: V) @Vector(8, u16) {
            return @intCast(@min(@max((x + @as(V, @splat(9))) >> @splat(4), @as(V, @splat(0))), @as(V, @splat(255))));
        }
    };
    var i: usize = 0;
    while (i < out.len) : (i += 8) {
        var y: V = undefined;
        var u: V = undefined;
        var v: V = undefined;
        const n = @min(8, out.len - i);
        if (n == 8) {
            y = @as(@Vector(8, u8), light[i..][0..8].*);
            u = blue[i..][0..8].*;
            v = red[i..][0..8].*;
        } else for (0..8) |k| {
            const at = i + @min(k, n - 1);
            y[k] = light[at];
            u[k] = blue[at];
            v[k] = red[at];
        }
        // Quedan cuatro bits tras la coma.
        const base = do.times((y - @as(V, @splat(by.low))) << @splat(7), by.light);
        u <<= @splat(4);
        v <<= @splat(4);
        const r = do.end(base + do.times(v, by.red));
        const g = do.end(base + do.times(u, by.green[0]) + do.times(v, by.green[1]));
        const b = do.end(base + do.times(u, by.blue));
        const low = (if (by.swap) b else r) | g << @splat(8);
        const high = (if (by.swap) r else b) | @as(@Vector(8, u16), @splat(0xFF00));
        const all: [8]u32 = @bitCast(std.simd.interlace(.{ low, high }));
        if (n == 8) out[i..][0..8].* = all else @memcpy(out[i..], all[0..n]);
    }
}

// ------------------------------------------------------------------- abrir

pub const Plan = struct { rate: f32, shown: []const u32, places: []const u32, samples: []const Sample };

/// Qué imagen toca en cada fotograma, a un ritmo fijo.
pub fn plan(own: Allocator, t: *const mp4.Track) Allocator.Error!Plan {
    const all = t.samples.items;
    const places = try own.alloc(u32, all.len);
    for (places, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, places, all, struct {
        fn less(s: []mp4.Sample, x: u32, y: u32) bool {
            return s[x].when < s[y].when;
        }
    }.less);
    const samples = try own.alloc(Sample, all.len);
    for (places, 0..) |at, tag| samples[at] = .{ .from = all[at].from, .len = all[at].len, .key = all[at].key, .tag = @intCast(tag) };

    const seconds = struct {
        fn seconds(x: i64, scale: u32) f64 {
            return @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(scale));
        }
    }.seconds;
    // Lo normal entre una y otra: la mitad tarda menos y la mitad más.
    const gaps = try own.alloc(f64, @max(all.len, 2) - 1);
    @memset(gaps, 1.0 / 30.0);
    for (places[0 .. places.len - 1], places[1..], gaps[0 .. places.len - 1]) |x, y, *g| g.* = seconds(all[y].when -| all[x].when, t.scale);
    std.mem.sort(f64, gaps, {}, std.sort.asc(f64));
    var usual = gaps[gaps.len / 2];
    const first = all[places[0]].when;
    const last = all[places[places.len - 1]].when;
    if (places.len > 1) {
        const mean = seconds(last -| first, t.scale) / @as(f64, @floatFromInt(places.len - 1));
        // Las horas pueden venir redondeadas: en los `.webm`, a milésimas.
        if (@abs(mean - usual) < @max(usual * 0.02, 0.0011)) usual = mean;
    }
    usual = std.math.clamp(usual, 1.0 / 240.0, 10);

    // Los que empiezan muy tarde es que se cortaron de una emisión.
    var from = t.start;
    if (t.edits.len == 0 and seconds(first -| from, t.scale) > 1) from = first;
    const end = @min(seconds(last -| from, t.scale) + usual, seconds(t.end -| from, t.scale));
    const count: usize = @intFromFloat(std.math.clamp(@round(end / usual), 1, reel.most_frames));
    const shown = try own.alloc(u32, count);
    var at: usize = 0;
    for (shown, 0..) |*o, i| {
        const now = @as(f64, @floatFromInt(i)) * usual;
        // La más cercana, que las horas vienen redondeadas.
        while (at + 1 < places.len and @abs(seconds(all[places[at + 1]].when -| from, t.scale) - now) <= @abs(seconds(all[places[at]].when -| from, t.scale) - now)) at += 1;
        o.* = @intCast(at);
    }
    return .{ .rate = @floatCast(1 / usual), .shown = shown, .places = places, .samples = samples };
}

fn openFilm(own: Allocator, data: []const u8, report: *Report) Failure!*Film {
    var all = try mp4.read(own, data);
    const t = all.first(.image) orelse return report.say("el vídeo está vacío o dañado");
    const p = try plan(own, t);
    const f = try a.create(Film);
    f.* = .{ .head = &.{}, .samples = &.{}, .places = &.{}, .shown = &.{}, .turns = t.turns };
    errdefer f.close();
    f.code = t.code;
    f.head = try a.dupe(u8, t.head);
    f.samples = try a.dupe(Sample, p.samples);
    f.places = try a.dupe(u32, p.places);
    f.shown = try a.dupe(u32, p.shown);
    return f;
}

// ---------------------------------------------------------------- frontera

/// Nulo si no se puede leer.
export fn edilpir_film_open(data: [*]const u8, size: usize) ?*Film {
    var own = std.heap.ArenaAllocator.init(a);
    defer own.deinit();
    var report: Report = .{};
    return openFilm(own.allocator(), data[0..size], &report) catch null;
}

export fn edilpir_film_close(f: *Film) void {
    f.close();
}

/// La imagen de un fotograma. `data` es el mismo archivo con el que se abrió.
export fn edilpir_film_frame(f: *Film, data: [*]const u8, size: usize, index: usize, key: f32, out: *picture.Opened) ?*picture.Arena {
    const own = picture.arena() orelse return null;
    out.count = 0;
    var report: Report = .{};
    f.frame(own.allocator(), data[0..size], index, key, out, &report) catch reel.fail(own, out, &report);
    return own;
}

// ----------------------------------------------------------------- pruebas

const testing = std.testing;

test "los colores salen como dice la fórmula" {
    const by: Weights = .{ .low = 16, .light = 9539, .red = 13075, .green = .{ -3209, -6660 }, .blue = 16525, .swap = false };
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..300) |_| {
        var y: [11]u8 = undefined;
        var near: [6]u8 = undefined;
        var all: [2][11]i16 = undefined;
        var c: [2]u8 = undefined;
        r.bytes(&y);
        for (&all, &c) |*line, *v| {
            v.* = r.int(u8);
            near = @splat(v.*);
            widen(&near, &near, 0, line);
        }
        var out: [11]u32 = undefined;
        row(&y, &all[0], &all[1], &by, &out);
        for (y, out) |light, got| {
            const l = 1.16438 * (@as(f64, @floatFromInt(light)) - 16);
            const u = @as(f64, @floatFromInt(c[0])) - 128;
            const v = @as(f64, @floatFromInt(c[1])) - 128;
            const own: [4]u8 = @bitCast(got);
            for (own[0..3], [3]f64{ l + 1.59603 * v, l - 0.39176 * u - 0.81297 * v, l + 2.01723 * u }) |g, want| {
                try testing.expectApproxEqAbs(std.math.clamp(want, 0, 255), @as(f64, @floatFromInt(g)), 0.75);
            }
        }
    }
}

/// Vídeos de 90 x 54 y doce imágenes: uno con imágenes que dependen de las de después y
/// sonido, otro grabado de lado, dos de H.265, uno de H.264 con diez bits, dos de VP9, dos de AV1 y uno entrelazado. Los de
/// H.265, VP9 y AV1 van con ocho y con diez bits. Los números son los de sus puntos, sacados con
/// otro programa.
const small = [_]struct { data: []const u8, tall: u32 = 54, sums: [12]u32 }{
    .{ .data = @embedFile("woven.mp4"), .sums = .{ 0xe4fd86c5, 0x34886006, 0x613ff644, 0x4932525e, 0xd5bf303a, 0xf6b3bcc4, 0x57e604a7, 0x7f8a92d3, 0x22720090, 0x8f478bda, 0x8605bcb9, 0x34c4d488 } },
    .{ .data = @embedFile("turned.mp4"), .sums = .{
        0x826da418,
        0x34634069,
        0x5741e0b9,
        0x56a7f83f,
        0x3866ebaf,
        0x1aca59de,
        0xff608e99,
        0xf4f2bcfc,
        0x5d5cb06d,
        0x2b1d0390,
        0xb202514a,
        0x33a6fe8,
    } },
    .{ .data = @embedFile("folded.mp4"), .sums = .{ 0x71ba8527, 0xf99bd5f4, 0xe4d5863b, 0x4bcd27c7, 0xad14d2b7, 0xd1e5b1da, 0xb6c919d2, 0x40ed4dc2, 0xaa83b3df, 0x1c3b46e6, 0x6f683acb, 0x94f82739 } },
    .{ .data = @embedFile("deep.mp4"), .sums = .{ 0xd69585a0, 0x5431c066, 0xd7a7bcc7, 0x9b451d3f, 0x82b9ba61, 0x2946476e, 0xbd545, 0xbea15fc0, 0xa058f40b, 0xfedf1ab8, 0x5743d1cf, 0xe73df079 } },
    .{ .data = @embedFile("inked.mp4"), .sums = .{ 0x8dabc4b, 0xf8316c1c, 0x286f7e27, 0x167a2b6b, 0x3a5fc97e, 0xe3f8564c, 0x9f2babf0, 0x55cc40ee, 0x2b70d21a, 0x136efd1f, 0x8b23f33d, 0x24a02591 } },
    .{ .data = @embedFile("light.webm"), .sums = .{ 0x7a0aebae, 0xc2cb6de9, 0xe45550b8, 0xe3a93232, 0x8c610d19, 0xfbbc7d9e, 0x85eb9690, 0xd705091f, 0x20b43fb0, 0xf7b3de0, 0xb24990fa, 0x64f7d7ce } },
    .{ .data = @embedFile("lightdeep.webm"), .sums = .{ 0x536a89cf, 0x919b49ad, 0xcc08b46, 0x3a88da16, 0x2beb8311, 0x8606371a, 0xb1f192bc, 0x2f19c9b5, 0xbbb8625e, 0x3a535f86, 0x7987f552, 0xd962b4fa } },
    .{ .data = @embedFile("bright.mp4"), .sums = .{ 0x93874707, 0x4283abde, 0x275b6a5d, 0x2504ab7, 0x87cd9bd3, 0x41c08558, 0xfbc997c4, 0xcdb7e322, 0xa0a4fd36, 0x29de3b11, 0x41cb8d62, 0x8b28dc9e } },
    .{ .data = @embedFile("brightdeep.webm"), .sums = .{ 0x7325fca6, 0xe604fdfc, 0xca24ea2c, 0x532665fd, 0x591c3118, 0xc51e1057, 0x52acef8e, 0x8449b4ff, 0xb3021f5f, 0x537d18f6, 0x1f14c50d, 0xd41844aa } },
    .{ .data = @embedFile("lined.mp4"), .tall = 56, .sums = .{ 0xce07c642, 0xcee7aae5, 0xbaf892, 0x9f74ea0f, 0x78f55ca5, 0x4fab232, 0xd8a5363a, 0xc68543f9, 0x44a65275, 0x2c0c75e5, 0xf59af96f, 0x6186281f } },
};

test "cada imagen sale exacta, en cualquier orden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var report: Report = .{};
    var random = std.Random.DefaultPrng.init(8);
    for (small, 0..) |one, k| {
        const f = try openFilm(arena.allocator(), one.data, &report);
        defer f.close();
        try testing.expectEqual(12, f.shown.len);
        for (0..60) |i| {
            const at = if (i < 12) i else if (i < 24) 23 - i else random.random().uintLessThan(usize, 12);
            const d = try f.picture_(one.data, at, &report);
            try testing.expect(d.has(f.shown[at]));
            const p = d.look(f.shown[at]).?;
            var sum = std.hash.Crc32.init();
            const grain: usize = if (p.ten) 2 else 1;
            for (&p.planes, 0..) |*plane, j| {
                const by: usize = if (j == 0) 1 else 2;
                for (0..54 / by) |y| sum.update(plane.data[y * plane.stride ..][0 .. 90 / by * grain]);
            }
            try testing.expectEqual(one.sums[at], sum.final());
        }
        var out: picture.Opened = undefined;
        out.count = 0;
        try f.frame(arena.allocator(), one.data, 3, 0, &out, &report);
        try testing.expectEqual([2]u32{ if (k != 1) 90 else 54, if (k != 1) one.tall else 90 }, [2]u32{ out.levels[0].width, out.levels[0].height });
    }
}

test "lo que se mueve entre dos campos no deja dientes, y lo quieto no cambia" {
    var data: [16][16]u8 = undefined;
    // Un borde de pie que en las filas impares ya se ha movido cuatro puntos, y una raya fina.
    for (&data, 0..) |*line, y| for (line, 0..) |*o, x| {
        o.* = if (x >= 12) (if (y == 9) 200 else 50) else if (x < 4 + 4 * (y & 1)) 20 else 180;
    };
    const plane = std.mem.asBytes(&data);
    var v: View = .{ .planes = @splat(.{ .data = plane, .stride = 16 }), .width = 16, .height = 16, .crop = @splat(0), .full = false, .matrix = 2 };
    var room: [16]u8 = undefined;
    for (0..16) |y| try testing.expectEqualSlices(u8, &data[y], v.calm(0, y, &room));
    v.fields = true;
    for (3..13) |y| {
        const line = v.calm(0, y, &room);
        try testing.expectEqualSlices(u8, data[2][0..12], line[0..12]);
        try testing.expectEqualSlices(u8, data[y][12..], line[12..]);
    }
}

test "vídeos dañados al azar dan error o imágenes, y no se lee fuera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for (0..1000) |i| {
        const bad = try testing.allocator.dupe(u8, small[i % small.len].data);
        defer testing.allocator.free(bad);
        for (0..r.uintLessThan(usize, 8) + 1) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        const data = bad[0 .. bad.len - if (r.boolean()) 0 else r.uintLessThan(usize, bad.len)];
        _ = arena.reset(.retain_capacity);
        var report: Report = .{};
        const f = openFilm(arena.allocator(), data, &report) catch continue;
        defer f.close();
        for (0..4) |k| {
            var out: picture.Opened = undefined;
            out.count = 0;
            f.frame(arena.allocator(), data, k * 3, 0, &out, &report) catch {};
        }
    }
}

test "lo que brilla más que la pantalla se aprieta sin cambiar lo corriente" {
    var data: [3][4]u16 = @splat(@splat(512));
    const last: *Glow = try testing.allocator.create(Glow);
    defer testing.allocator.destroy(last);
    for ([_]u32{ 16, 18 }) |transfer| {
        var v: View = .{ .planes = undefined, .width = 4, .height = 2, .crop = @splat(0), .full = false, .matrix = 9, .ten = true, .transfer = transfer };
        // Gris oscuro, gris medio, papel blanco y un foco.
        data[0] = if (transfer == 18) .{ 64, 300, 721, 940 } else .{ 64, 300, 572, 760 };
        for (&v.planes, &data) |*p, *d| p.* = .{ .data = std.mem.sliceAsBytes(d), .stride = 0 };
        last.* = .init(&v, true);
        var out: [4]u32 = undefined;
        last.row(&v, 0, &out);
        var before: i32 = -1;
        for (out) |o| {
            const c: [4]u8 = @bitCast(o);
            // Un gris sigue siendo gris.
            try testing.expect(@abs(@as(i32, c[0]) - c[1]) <= 1 and @abs(@as(i32, c[2]) - c[1]) <= 1 and c[3] == 255);
            try testing.expect(c[1] > before);
            before = c[1];
        }
        const paper: [4]u8 = @bitCast(out[2]);
        try testing.expect(paper[1] > 200 and paper[1] < 245 and before > 250);
    }
}
