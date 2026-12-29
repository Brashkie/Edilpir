//! El panel de animación: controles, regla con las claves, y editor de curvas.
//!
//! Dibuja y decide qué se ha hecho, pero no toca el documento: lo que hay que cambiar
//! sale en `Act`, y quien llama lo aplica con su historial. El estado del panel es de
//! quien llama y coincide con el de `crates/app/src/editor/timeline.rs`.

const std = @import("std");
const track = @import("track.zig");
const interface = @import("ui.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Track = track.Track;
const lossy = std.math.lossyCast;

const max_frame = 100_000;
const back = 0x1B1D21;
const grid = 0x2B2E34;
const handle_color = 0xF0F0F0;
const colors = [3]u32{ 0xE8606A, 0x7CC850, 0x5C90F5 };
/// De las claves de los objetos y de la cámara.
const key_colors = [2]u32{ 0xFFA028, 0x6CC04A };
const sizes = [3][]const u8{ "1280x720", "1920x1080", "640x360" };
const formats = [3][]const u8{ "Imágenes", "Vídeo AVI", "GIF" };

/// Menos fotogramas a la vista no ayudan.
const closest = 4.0;
/// Lo que hay que mover el ratón, en píxeles, para que cuente como arrastre.
const dead = 3;

// -------------------------------------------------------------------- estado

const Grab = extern struct {
    what: enum(u32) { none, head, key, slope } = .none,
    /// De una clave de la regla.
    camera: bool = false,
    frame: u32 = 0,
    /// De la gráfica: dónde se pulsó, si ya se está moviendo, y qué lado.
    moving: bool = false,
    start: [2]i32 = .{ 0, 0 },
    offset: f32 = 0,
    side: u32 = 0,
};

const Graph = extern struct {
    open: bool = false,
    group: u32 = 0,
    /// Clave elegida: si hay, qué valor y en qué fotograma.
    chosen: bool = false,
    value: u32 = 0,
    frame: u32 = 0,
    grab: Grab = .{},
    /// Valores de abajo y de arriba. Se conservan mientras se arrastra.
    range: [2]f32 = .{ 0, 0 },
};

const Panel = extern struct {
    /// Pasos de rueda pendientes: de zoom y de desplazamiento.
    wheel: [2]f32 = .{ 0, 0 },
    /// Primer y último fotograma a la vista, si no se ven todos.
    zoomed: bool = false,
    view: [2]f32 = .{ 0, 0 },
    grab: Grab = .{},
    /// De las imágenes que se exportan: cuál de `sizes`, y muestras por píxel.
    size: u32 = 0,
    samples: u32 = 32,
    /// Cuál de `formats`.
    format: u32 = 0,
    graph: Graph = .{},
};

/// Lo que enseña.
const Given = extern struct {
    r: Rect,
    gap: i32,
    now: u32,
    end: u32,
    fps: u32,
    playing: bool,
    exporting: bool,
    /// No hay nada seleccionado, y manda la cámara.
    camera_only: bool,
    /// Cómo se sigue desde la clave que manda, o más de 2 si no hay.
    ease: u32,
    name: [*]const u8,
    name_len: usize,
    /// Fotogramas con claves de lo seleccionado, en orden.
    keys: [*]const u32,
    key_count: usize,
    camera: *const Track,
    /// Lo que se ve en la gráfica, y qué es.
    curve: ?*const Track,
    kind: enum(u32) { camera, bone, object },
};

/// Lo que hay que hacer. Cada cosa vale si está su marca.
const Act = extern struct {
    /// Dejar de reproducir, y empezar o parar.
    stop: bool = false,
    toggle: bool = false,
    send: bool = false,
    insert: bool = false,
    remove: bool = false,
    timing: bool = false,
    end: u32 = 0,
    fps: u32 = 0,
    go: bool = false,
    to: u32 = 0,
    ease: bool = false,
    new_ease: u32 = 0,
    /// Mover las claves de un fotograma a otro: las de la cámara o las de lo
    /// seleccionado, y si se ha hecho desde la gráfica.
    shift: bool = false,
    camera: bool = false,
    from: u32 = 0,
    target: u32 = 0,
    graph: bool = false,
    /// Cambiar un valor de la curva, o sus pendientes: un bit por lado, y un número no
    /// finito para que vuelva a ser automática.
    set: bool = false,
    sides: u32 = 0,
    frame: u32 = 0,
    which: u32 = 0,
    value: f32 = 0,
    slope: f32 = 0,
};

// ----------------------------------------------------------------------- eje

/// Del tiempo a la pantalla.
const Axis = struct {
    x: f32,
    /// Píxeles por fotograma.
    scale: f32,
    from: f32,
    to: f32,

    /// El de la regla, después de aplicar la rueda.
    fn init(p: *Panel, ruler: Rect, last: u32, mouse: i32) Axis {
        const end: f32 = @floatFromInt(last);
        const wide: f32 = @floatFromInt(ruler.w);
        var from, var to = if (p.zoomed) p.view else .{ 0, end };
        const zoom, const slide = p.wheel;
        p.wheel = .{ 0, 0 };
        const closer: f32 = @floatCast(std.math.pow(f64, 1.25, -zoom));
        const span = std.math.clamp((to - from) * closer, @min(closest, end), end);
        // Lo que está bajo el ratón no se mueve.
        const share = std.math.clamp(@as(f32, @floatFromInt(mouse - ruler.x)) / wide, 0, 1);
        from += (to - from - span) * share - slide * span * 0.1;
        from = @max(@min(from, end - span), 0);
        to = @min(from + span, end);
        p.zoomed = span < end;
        p.view = .{ from, to };
        return .{ .x = @floatFromInt(ruler.x), .scale = wide / (to - from), .from = from, .to = to };
    }

    fn place(a: Axis, at: f32) f32 {
        return a.x + (at - a.from) * a.scale;
    }
    fn pixel(a: Axis, at: u32) i32 {
        return near(a.place(@floatFromInt(at)));
    }
    fn frame(a: Axis, x: i32) f32 {
        return a.from + (@as(f32, @floatFromInt(x)) - a.x) / a.scale;
    }
    /// Fotograma entero que se señala, siempre dentro de lo que se ve.
    fn whole(a: Axis, x: i32) u32 {
        return lossy(u32, @min(@max(@round(a.frame(x)), @ceil(a.from)), @floor(a.to)));
    }
    fn shows(a: Axis, at: u32) bool {
        const f: f32 = @floatFromInt(at);
        return f >= a.from and f <= a.to;
    }
};

fn near(x: f32) i32 {
    return lossy(i32, @round(x));
}

/// Separación entre los números de la regla.
fn rulerStep(end: u32, width: i32, room: i32) u32 {
    const most: u32 = @intCast(@max(@divTrunc(width, @max(room, 1)), 1));
    var power: u32 = 1;
    for (0..6) |_| {
        for ([3]u32{ 1, 2, 5 }) |s| if (end / (s * power) <= most) return s * power;
        power *= 10;
    }
    return max_frame;
}

/// Paso redondo para que quepan unas `count` líneas.
fn niceStep(range: f32, count: f32) f32 {
    const raw = @max(range / count, 1e-6);
    // En f32 a veces sale un poco menos de lo que es, y el paso sería el siguiente.
    const power: f32 = @floatCast(std.math.pow(f64, 10, @floor(@log10(@as(f64, raw)))));
    for ([4]f32{ 1, 2, 5, 10 }) |s| if (s * power >= raw) return s * power;
    return power * 10;
}

// --------------------------------------------------------------------- panel

fn graphHeight(text: i32) i32 {
    return text * 10;
}

/// Dos filas de controles, la regla y dos filas finas de claves. Las curvas añaden otra
/// fila de controles y la gráfica.
export fn edilpir_timeline_height(text: i32, gap: i32, graph_open: bool) i32 {
    const row = text + gap * 2;
    const graph = if (graph_open) row + graphHeight(text) + gap * 2 else 0;
    return row * 2 + text + gap + text * 2 + gap * 4 + graph;
}

/// Reparte una fila de izquierda a derecha. Lo que no cabe se queda sin sitio, y así no
/// se dibuja ni se pulsa.
const Row = struct {
    u: *Ui,
    x: i32,
    y: i32,
    h: i32,
    end: i32,
    gap: i32,

    fn cell(c: *Row, w: i32) Rect {
        defer c.x += w + c.gap;
        return .{ .x = c.x, .y = c.y, .w = if (c.x + w <= c.end) w else 0, .h = c.h };
    }

    /// Sitio para un botón.
    fn fit(c: *Row, name: []const u8) Rect {
        return c.cell(c.u.font.width(name) + c.gap * 5);
    }
};

export fn edilpir_timeline(u: *Ui, p: *Panel, g: *const Given, act: *Act) void {
    act.* = .{};
    const r = g.r;
    const gap = g.gap;
    const text: i32 = @intCast(u.font.height);
    const row = text + gap * 2;
    u.canvas.fill(r, interface.panel);
    u.next = .{ .scope = 1 << 41 };

    var top: Row = .{ .u = u, .x = r.x + gap, .y = r.y + gap, .h = row, .end = r.x + r.w - gap, .gap = gap };
    if (u.button(top.fit("Reproducir"), if (g.playing) "Parar" else "Reproducir", g.playing)) {
        act.toggle = true;
    } else if (u.input.pressed) act.stop = true;
    var now = g.now;
    act.end = g.end;
    act.fps = g.fps;
    // Un fotograma posterior al final se respeta mientras no se cambie.
    if (u.whole(top.cell(text * 9), "Fotograma", &now, .{ 0, @max(g.end, g.now) }, 0)) {
        act.stop = true;
        act.go = true;
        act.to = now;
    }
    act.timing = u.whole(top.cell(text * 6), "Final", &act.end, .{ 1, max_frame }, 0.25);
    act.timing = u.whole(top.cell(text * 7), "Por segundo", &act.fps, .{ 1, 240 }, 0.1) or act.timing;
    if (act.timing) now = @min(now, act.end);
    act.send = u.button(top.fit("Exportar"), "Exportar", false) and !g.exporting;
    if (u.button(top.fit("Vídeo AVI"), formats[p.format % 3], false)) p.format = (p.format + 1) % 3;
    if (u.button(top.fit("1920x1080"), sizes[p.size % 3], false)) p.size = (p.size + 1) % 3;
    _ = u.whole(top.cell(text * 8), "Muestras", &p.samples, .{ 1, 512 }, 0);

    // ---- claves
    var middle = top;
    middle.x = r.x + gap;
    middle.y += row + gap;
    u.label(middle.cell(text * 8), g.name[0..g.name_len], interface.dim);
    const here = if (g.camera_only) g.camera.find(now) != null else std.mem.indexOfScalar(u32, g.keys[0..g.key_count], now) != null;
    act.insert = u.button(middle.fit("Poner clave"), "Poner clave", here);
    act.remove = u.button(middle.fit("Quitar clave"), "Quitar clave", false);
    for ([_][]const u8{ "Suave", "Lineal", "Salto" }, 0..) |name, ease| {
        const hit = u.button(middle.fit(name), name, g.ease == ease);
        if (hit and g.ease <= 2 and g.ease != ease) {
            act.ease = true;
            act.new_ease = @intCast(ease);
        }
    }
    if (u.button(middle.fit("Curvas"), "Curvas", p.graph.open)) p.graph.open = !p.graph.open;

    // ---- regla
    const side = text * 4;
    const ruler: Rect = .{ .x = r.x + side, .y = middle.y + row + gap, .w = r.w - side - gap * 3, .h = text + gap };
    if (ruler.w <= 0) return;
    const axis = Axis.init(p, ruler, act.end, u.input.mouse[0]);
    const strip: Strip = .{ .u = u, .g = g, .axis = axis, .ruler = ruler, .now = now, .text = text };
    strip.draw();
    const bottom = strip.line(1).y + text - 1;
    if (p.graph.open) {
        var bar: Row = .{ .u = u, .x = r.x + gap, .y = bottom + gap, .h = row, .end = r.x + r.w - gap, .gap = gap };
        const place: Rect = .{ .x = ruler.x, .y = bar.y + row + gap, .w = ruler.w, .h = graphHeight(text) };
        curves(u, &p.graph, g, act, &bar, place, axis, now);
    }
    const all: Rect = .{ .x = ruler.x - gap * 2, .y = ruler.y, .w = ruler.w + gap * 4, .h = bottom - ruler.y };
    if (u.hold(all)) strip.drag(&p.grab, act) else p.grab = .{};
}

/// La regla y las dos filas de claves.
const Strip = struct {
    u: *Ui,
    g: *const Given,
    axis: Axis,
    ruler: Rect,
    now: u32,
    /// Alto de la letra, que es también el de cada fila.
    text: i32,

    fn line(s: Strip, i: i32) Rect {
        return .{ .x = s.ruler.x, .y = s.ruler.y + s.ruler.h + s.g.gap + i * s.text, .w = s.ruler.w, .h = s.text - 1 };
    }

    fn count(s: Strip, camera: bool) usize {
        return if (camera) s.g.camera.count() else s.g.key_count;
    }

    fn key(s: Strip, camera: bool, i: usize) u32 {
        return if (camera) s.g.camera.frameOf(i) else s.g.keys[i];
    }

    /// Medio ancho del rombo de una clave.
    fn size(s: Strip) i32 {
        return @divTrunc(s.text, 2) - 1;
    }

    fn draw(s: Strip) void {
        const c = s.u.canvas;
        const font = &s.u.font;
        const axis = s.axis;
        const ruler = s.ruler;
        const text = s.text;
        const gap = s.g.gap;
        var room: [16]u8 = undefined;
        c.fill(ruler, back);
        const step = rulerStep(lossy(u32, @ceil(axis.to - axis.from)), ruler.w, text * 3);
        var f = std.math.divCeil(u32, lossy(u32, @ceil(axis.from)), step) catch 0;
        f *= step;
        while (f <= lossy(u32, @floor(axis.to))) : (f += step) {
            const x = axis.pixel(f);
            c.fill(.{ .x = x, .y = ruler.y + ruler.h - gap, .w = 1, .h = gap }, interface.dim);
            // El indicador lleva su propio número.
            if (axis.shows(s.now) and @abs(x - axis.pixel(s.now)) <= text * 2) continue;
            const number = std.fmt.bufPrint(&room, "{}", .{f}) catch continue;
            const w = font.width(number);
            s.u.label(.{ .x = @min(x + 3, ruler.x + ruler.w - w), .y = ruler.y, .w = w, .h = text }, number, interface.dim);
        }
        for ([_][]const u8{ if (s.g.camera_only) "Mundo" else "Objetos", "Cámara" }, key_colors, 0..) |name, color, i| {
            const own = s.line(@intCast(i));
            c.fill(own, back);
            s.u.label(.{ .x = s.g.r.x + gap, .y = own.y, .w = text * 4 - gap, .h = own.h }, name, interface.dim);
            for (0..s.count(i == 1)) |k| {
                const at = s.key(i == 1, k);
                if (axis.shows(at)) dot(s.u, null, axis.pixel(at), own.y + @divTrunc(text, 2), s.size(), true, color);
            }
        }
        if (!axis.shows(s.now)) return;
        const x = axis.pixel(s.now);
        c.fill(.{ .x = x - 1, .y = ruler.y, .w = 2, .h = s.line(1).y + text - 1 - ruler.y }, interface.accent);
        const label = std.fmt.bufPrint(&room, "{}", .{s.now}) catch return;
        const w = font.width(label) + 6;
        const from = @min(@max(x - @divTrunc(w, 2), ruler.x), @max(ruler.x + ruler.w - w, ruler.x));
        c.fill(.{ .x = from, .y = ruler.y, .w = w, .h = text }, interface.accent);
        s.u.label(.{ .x = from + 3, .y = ruler.y, .w = w - 3, .h = text }, label, interface.text_color);
    }

    fn drag(s: Strip, grab: *Grab, act: *Act) void {
        const mouse = s.u.input.mouse;
        const pointed = s.axis.whole(mouse[0]);
        if (s.u.input.pressed) grab.* = s.under(mouse) orelse .{ .what = .head };
        switch (grab.what) {
            .head => if (pointed != s.now) {
                act.go = true;
                act.to = pointed;
            },
            .key => if (pointed != grab.frame) {
                act.shift = true;
                act.camera = grab.camera;
                act.from = grab.frame;
                act.target = pointed;
            },
            else => {},
        }
    }

    /// La clave que está bajo el ratón.
    fn under(s: Strip, mouse: [2]i32) ?Grab {
        for ([_]bool{ false, true }) |camera| {
            const own = s.line(@intFromBool(camera));
            if (mouse[1] < own.y or mouse[1] >= own.y + own.h) continue;
            var best: ?u32 = null;
            var least: u32 = @intCast(s.size() + 3);
            for (0..s.count(camera)) |i| {
                const f = s.key(camera, i);
                const away = @abs(s.axis.pixel(f) - mouse[0]);
                if (s.axis.shows(f) and away < least) {
                    least = away;
                    best = f;
                }
            }
            if (best) |f| return .{ .what = .key, .camera = camera, .frame = f };
        }
        return null;
    }
};

/// Marcador cuadrado, o rombo si `turned`. Con `clip`, solo si su centro está dentro.
fn dot(u: *Ui, clip: ?Rect, x: i32, y: i32, size: i32, turned: bool, color: u32) void {
    if (clip) |c| if (!c.contains(.{ x, y })) return;
    var d = -size;
    while (d <= size) : (d += 1) {
        const half = if (turned) size - @as(i32, @intCast(@abs(d))) else size;
        u.canvas.fill(.{ .x = x - half, .y = y + d, .w = half * 2 + 1, .h = 1 }, color);
    }
}

// -------------------------------------------------------------------- curvas

/// Valores que se ven a la vez, porque comparten unidades.
const Group = struct {
    name: []const u8,
    from: u32,
    to: u32,
    names: [3][]const u8 = .{ "X", "Y", "Z" },
    /// De las unidades internas a las que se enseñan.
    scale: f32 = 1,
};

const degrees: f32 = 180.0 / std.math.pi;
const camera_groups = [_]Group{
    .{ .name = "Punto", .from = 0, .to = 3 },
    .{ .name = "Distancia", .from = 3, .to = 4, .names = .{ "Distancia", "", "" } },
    .{ .name = "Ángulos", .from = 4, .to = 6, .names = .{ "Giro", "Inclinación", "" }, .scale = degrees },
};
const bone_groups = [_]Group{.{ .name = "Rotación", .from = 0, .to = 3, .scale = degrees }};
const object_groups = [_]Group{
    .{ .name = "Posición", .from = 0, .to = 3 },
    .{ .name = "Rotación", .from = 3, .to = 6, .scale = degrees },
    .{ .name = "Escala", .from = 6, .to = 9 },
};

/// Del valor a la pantalla, y al revés.
const Scale = struct {
    y: f32,
    high: f32,
    /// Unidades por píxel.
    unit: f32,

    fn place(s: Scale, v: f32) f32 {
        return s.y + (s.high - v) / s.unit;
    }
    fn value(s: Scale, y: i32) f32 {
        return s.high - (@as(f32, @floatFromInt(y)) - s.y) * s.unit;
    }
};

const Values = [track.widest]f32;

fn sampled(t: Track, at: f32) Values {
    var out: Values = @splat(0);
    if (t.keys) |k| _ = t.sample(at, out[0..k.width]);
    return out;
}

/// Un punto de control de la clave elegida.
const Handle = struct { side: u32, at: [2]f32 };

fn far(a: [2]f32, mouse: [2]i32) f32 {
    return std.math.hypot(a[0] - @as(f32, @floatFromInt(mouse[0])), a[1] - @as(f32, @floatFromInt(mouse[1])));
}

/// Controles en `bar` y curvas en `r`, con el mismo eje de tiempo que la regla.
fn curves(u: *Ui, p: *Graph, g: *const Given, act: *Act, bar: *Row, r: Rect, axis: Axis, now: u32) void {
    const text: i32 = @intCast(u.font.height);
    const left = bar.x;
    const groups: []const Group = switch (g.kind) {
        .camera => &camera_groups,
        .bone => &bone_groups,
        .object => &object_groups,
    };
    if (p.group >= groups.len) {
        p.group = 0;
        p.chosen = false;
    }
    for (groups, 0..) |group, i| {
        if (u.button(bar.cell(text * 5), group.name, p.group == i) and p.group != i) {
            p.group = @intCast(i);
            p.chosen = false;
        }
    }
    const group = groups[p.group];
    // Lo que se cambia aquí se ve ya en este mismo fotograma.
    var t: Track = if (g.curve) |c| c.retain() else .{};
    defer t.release();
    // Una clave de otro grupo no se puede enseñar en este, y al cambiar de objeto o
    // quitar claves la elegida puede ya no estar.
    p.chosen = p.chosen and p.value >= group.from and p.value < group.to and t.find(p.frame) != null;

    // Valor y pendientes de la elegida. Sin ella los controles no tienen sitio, pero
    // existen, para no cambiar cuál se está usando.
    const k = if (p.chosen) p.value else group.from;
    const frame = if (p.chosen) p.frame else 0;
    act.frame = frame;
    act.which = k;
    const room = if (p.chosen) text * 9 else 0;
    var value = sampled(t, @floatFromInt(frame))[k] * group.scale;
    if (u.number(bar.cell(room), group.names[k - group.from], &value, if (group.scale == 1) 0.01 else 0.5, null, false) and p.chosen) {
        act.set = true;
        act.value = value / group.scale;
        track.edilpir_track_set_value(&t, frame, k, act.value);
    }
    var out: f32 = 0;
    const fixed = p.chosen and (track.edilpir_track_slope(&t, frame, k, 0, &out) == 2 or track.edilpir_track_slope(&t, frame, k, 1, &out) == 2);
    if (u.button(bar.cell(room), "Pendiente automática", !fixed) and fixed) {
        act.sides = 3;
        act.slope = std.math.nan(f32);
        for (0..2) |side| track.edilpir_track_set_slope(&t, frame, k, side, act.slope);
    }

    u.canvas.fill(r, back);
    if (r.w < 2 or r.h < text * 2) return;
    if (t.isEmpty()) {
        const place: Rect = .{ .x = r.x + bar.gap * 2, .y = r.y, .w = r.w - bar.gap * 4, .h = r.h };
        u.label(place, "Sin claves: coloca el objeto, o la cámara, y pulsa I", interface.dim);
    }

    // ---- escala vertical
    if (p.grab.what == .none) {
        var low: f32 = std.math.floatMax(f32);
        var high = -low;
        for (0..@intCast(r.w)) |x| {
            for (sampled(t, axis.frame(r.x + @as(i32, @intCast(x))))[group.from..group.to]) |v| {
                low = @min(low, v);
                high = @max(high, v);
            }
        }
        // Una curva plana queda en el centro.
        const least: f32 = if (group.scale == 1) 0.5 else 10.0 / degrees;
        const margin = @max((high - low) * 0.15, least, @max(@abs(high), @abs(low)) * 1e-5);
        p.range = .{ low - margin, high + margin };
    }
    const low, const high = p.range;
    const scale: Scale = .{ .y = @floatFromInt(r.y), .high = high, .unit = (high - low) / @as(f32, @floatFromInt(r.h)) };

    const step = niceStep((high - low) * group.scale, @floatFromInt(@divTrunc(r.h, text * 2)));
    const first = @ceil(low * group.scale / step);
    for (0..64) |i| {
        const v = (first + @as(f32, @floatFromInt(i))) * step;
        const y = lossy(i32, scale.place(v / group.scale));
        if (y <= r.y) break;
        u.canvas.fill(.{ .x = r.x, .y = y, .w = r.w, .h = 1 }, grid);
        const place: Rect = .{ .x = left, .y = y -| @divTrunc(text, 2), .w = r.x - left - bar.gap, .h = text };
        if (place.y < r.y or place.y +| text > r.y + r.h) continue;
        const decimals: usize = lossy(usize, std.math.clamp(-@floor(@log10(step)), 0, 4));
        var written: [64]u8 = undefined;
        u.label(place, std.fmt.bufPrint(&written, "{d:.[1]}", .{ v, decimals }) catch "...", interface.dim);
    }
    const x_now = lossy(i32, axis.place(@floatFromInt(now)));
    if (r.contains(.{ x_now, r.y })) u.canvas.fill(.{ .x = x_now - 1, .y = r.y, .w = 2, .h = r.h }, interface.accent);

    // ---- curvas y claves
    const Look = struct {
        t: Track,
        axis: Axis,
        scale: Scale,
        fn point(l: @This(), v: usize, f: u32) [2]f32 {
            const at: f32 = @floatFromInt(f);
            return .{ l.axis.place(at), l.scale.place(sampled(l.t, at)[v]) };
        }
    };
    const look: Look = .{ .t = t, .axis = axis, .scale = scale };
    const count = t.count();
    if (count > 0) for (group.from..group.to, 0..) |v, i| {
        var last = scale.place(sampled(t, axis.frame(r.x))[v]);
        for (1..@intCast(r.w)) |dx| {
            const x = r.x + @as(i32, @intCast(dx));
            const next = scale.place(sampled(t, axis.frame(x))[v]);
            const at: f32 = @floatFromInt(x);
            for ([_]f32{ 0, 1 }) |down| interface.edilpir_ui_line(&u.canvas, &r, &.{ at - 1, last + down }, &.{ at, next + down }, colors[i]);
            last = next;
        }
    };
    const size = @max(@divTrunc(text, 4), 2);
    for (group.from..group.to, 0..) |v, i| for (0..count) |j| {
        const f = t.frameOf(j);
        const on = p.chosen and p.value == v and p.frame == f;
        const at = look.point(v, f);
        dot(u, r, near(at[0]), near(at[1]), size + @intFromBool(on), true, if (on) interface.text_color else colors[i]);
    };
    // Las pendientes van a un tercio del tramo, donde estaría el punto de control de una
    // curva de Bézier.
    var handles: [2]Handle = undefined;
    var used: usize = 0;
    if (p.chosen) if (t.find(p.frame)) |i| for (0..2) |side| {
        if (if (side == 0) i == 0 else i + 1 == count) continue;
        const before = if (side == 0) i - 1 else i;
        if (t.keys.?.eases.items[before] != track.ease_smooth) continue;
        const own: f32 = @floatFromInt(p.frame);
        const reach = (@as(f32, @floatFromInt(t.frameOf(if (side == 0) i - 1 else i + 1))) - own) / 3;
        const slope = t.keys.?.slope(i, k, side);
        const at = [2]f32{ axis.place(own + reach), scale.place(sampled(t, own)[k] + slope * reach) };
        handles[used] = .{ .side = @intCast(side), .at = at };
        used += 1;
        interface.edilpir_ui_line(&u.canvas, &r, &look.point(k, p.frame), &at, handle_color);
    };
    // Después de las dos líneas, para que ninguna los tape.
    for (handles[0..used]) |h| dot(u, r, near(h.at[0]), near(h.at[1]), size - 1, false, handle_color);

    // ---- ratón
    if (!u.hold(r)) {
        p.grab = .{};
        return;
    }
    const mouse = u.input.mouse;
    if (u.input.pressed) {
        const most = @as(f32, @floatFromInt(size)) + 4;
        p.grab = grab: {
            for (handles[0..used]) |h| if (far(h.at, mouse) <= most) break :grab .{ .what = .slope, .side = h.side, .start = mouse };
            var least = std.math.inf(f32);
            p.chosen = false;
            for (group.from..group.to) |v| for (0..count) |j| {
                const f = t.frameOf(j);
                const d = far(look.point(v, f), mouse);
                if (d > most or d >= least) continue;
                least = d;
                p.chosen = true;
                p.value = @intCast(v);
                p.frame = f;
            };
            if (!p.chosen) break :grab .{ .what = .head };
            // Se mide desde donde se ha pulsado, no desde el centro.
            const offset = scale.value(mouse[1]) - (high - (look.point(p.value, p.frame)[1] - scale.y) * scale.unit);
            break :grab .{ .what = .key, .start = mouse, .offset = offset };
        };
    }
    const pointed = axis.whole(mouse[0]);
    if (p.grab.what == .head) {
        if (pointed != now) {
            act.go = true;
            act.to = pointed;
        }
        return;
    }
    const moved = @max(@abs(mouse[0] - p.grab.start[0]), @abs(mouse[1] - p.grab.start[1]));
    if (!p.chosen or !(p.grab.moving or moved > dead)) return;
    p.grab.moving = true;
    act.frame = p.frame;
    act.which = p.value;
    if (p.grab.what == .key) {
        act.set = true;
        act.value = scale.value(mouse[1]) - p.grab.offset;
        // Con Mayús solo cambia el valor.
        if (!u.input.fine and pointed != p.frame) {
            act.shift = true;
            act.graph = true;
            act.camera = g.kind == .camera;
            act.from = p.frame;
            act.target = pointed;
        }
    } else if (p.grab.what == .slope) {
        // No puede pasar al otro lado de su clave.
        const least = @max(0.05, axis.frame(1) - axis.frame(0));
        const own: f32 = @floatFromInt(p.frame);
        const away = axis.frame(mouse[0]) - own;
        const reach = if (p.grab.side == 0) @min(away, -least) else @max(away, least);
        act.slope = (scale.value(mouse[1]) - sampled(t, own)[p.value]) / reach;
        // Con Mayús solo se mueve este lado, y queda un pico.
        act.sides = if (u.input.fine) @as(u32, 1) << @intCast(p.grab.side) else 3;
    }
}

// -------------------------------------------------------------- reproducción

/// Fotograma que toca `seconds` después de empezar en `from`. En `wait`, los segundos que
/// faltan para el siguiente.
export fn edilpir_playback(seconds: f64, from: u32, end: u32, fps: u32, wait: *f64) u32 {
    const rate: f64 = @floatFromInt(@max(fps, 1));
    const passed = @max(seconds, 0) * rate;
    wait.* = (1 - (passed - @floor(passed))) / rate;
    return @intCast((from + lossy(u64, passed)) % (@as(u64, end) + 1));
}

// ------------------------------------------------------------------- pruebas

const testing = std.testing;

test "los pasos de la regla y de la gráfica son redondos y caben" {
    try testing.expectEqual(1, rulerStep(10, 500, 40));
    try testing.expectEqual(10, rulerStep(100, 500, 40));
    try testing.expectEqual(20_000, rulerStep(max_frame, 300, 60));
    try testing.expectEqual(max_frame, rulerStep(max_frame, 0, 60));
    for ([_]f32{ 0.0013, 0.7, 5.2, 360, 1e6 }) |range| {
        const s = niceStep(range, 5);
        try testing.expect(range / s <= 5.001 and range / s > 1.9);
    }
    try testing.expectEqual(0.2, niceStep(1, 5));
}

test "acercar deja quieto lo que está bajo el ratón" {
    const ruler: Rect = .{ .x = 100, .y = 0, .w = 1000, .h = 20 };
    var p: Panel = .{};
    const before = Axis.init(&p, ruler, 200, 400);
    try testing.expect(!p.zoomed and before.whole(400) == 60);
    p.wheel = .{ 3, 0 };
    const after = Axis.init(&p, ruler, 200, 400);
    try testing.expectApproxEqAbs(60, after.frame(400), 1e-3);
    try testing.expect(p.zoomed and after.to - after.from < 110);
    // Por mucho que se acerque o se desplace no se sale.
    p.wheel = .{ 99, -500 };
    const near_end = Axis.init(&p, ruler, 200, 400);
    try testing.expectApproxEqAbs(200, near_end.to, 1e-3);
    try testing.expectApproxEqAbs(closest, near_end.to - near_end.from, 1e-3);
    p.wheel = .{ -99, 0 };
    try testing.expectEqual(200, Axis.init(&p, ruler, 200, 400).to);
    try testing.expect(!p.zoomed);
}

test "la reproducción da la vuelta y no se atasca" {
    var wait: f64 = 0;
    try testing.expectEqual(3, edilpir_playback(0.125, 0, 100, 24, &wait));
    try testing.expectApproxEqAbs(1.0 / 24.0, wait, 1e-9);
    try testing.expectEqual(1, edilpir_playback(3.0 / 24.0 + 1e-6, 99, 100, 24, &wait));
    try testing.expectEqual(0, edilpir_playback(1e30, 0, 0, 0, &wait));
    try testing.expectEqual(5, edilpir_playback(-1, 5, 9, 24, &wait));
}
