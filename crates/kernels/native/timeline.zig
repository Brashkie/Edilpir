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
const scenes = @import("scene.zig");
const Sound = scenes.Sound;
const Clip = scenes.Clip;
const lossy = std.math.lossyCast;

const max_frame = 100_000;
const handle_color = 0xF0F0F0;
const colors = [3]u32{ 0xE8606A, 0x7CC850, 0x5C90F5 };
/// De las claves de los objetos y de la cámara.
const key_colors = [2]u32{ 0xFFA028, 0x6CC04A };
const sound_back = 0x24505A;
const sound_wave = 0x5CC4D8;
/// De una imagen, un vídeo, un título y un color.
const clip_colors = [4]u32{ 0x3A5A8C, 0x6A4A94, 0x8A6A2C, 0x4C6A3C };
/// Lo último solo lo ven los nodos de la composición.
const blends = [5][]const u8{ "Normal", "Sumar", "Multiplicar", "Trama", "Solo en nodos" };
const eases = [3][]const u8{ "Suave", "Lineal", "Salto" };
const sizes = [3][]const u8{ "1280x720", "1920x1080", "640x360" };
const formats = [4][]const u8{ "Vídeo MP4", "Vídeo AVI", "GIF", "Imágenes" };

/// Menos fotogramas a la vista no ayudan.
const closest = 4.0;
/// Lo que hay que mover el ratón, en píxeles, para que cuente como arrastre.
const dead = 3;

// -------------------------------------------------------------------- estado

const Grab = extern struct {
    what: enum(u32) { none, head, key, slope, sound, left, right, clip, clip_left, clip_right, clip_key } = .none,
    /// De una clave de la regla.
    camera: bool = false,
    frame: u32 = 0,
    /// De la gráfica: dónde se pulsó, si ya se está moviendo, y qué lado.
    moving: bool = false,
    start: [2]i32 = .{ 0, 0 },
    offset: f32 = 0,
    side: u32 = 0,
    /// De un sonido: lo que se saltaba y lo que sonaba. De un clip, lo primero y lo que
    /// duraba.
    held: [2]f32 = .{ 0, 0 },

    fn ofSound(g: *const Grab) bool {
        return g.what == .sound or g.what == .left or g.what == .right;
    }
    fn ofClip(g: *const Grab) bool {
        return switch (g.what) {
            .clip, .clip_left, .clip_right, .clip_key => true,
            else => false,
        };
    }
};

const Graph = extern struct {
    open: bool = false,
    group: u32 = 0,
    /// Se ve el material, o la luz si manda la cámara, y no el movimiento.
    look: bool = false,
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
    /// Sonido elegido, contando desde 1.
    sound: u32 = 0,
    /// Lo elegido en el montaje, igual.
    clip: u32 = 0,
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
    kind: enum(u32) { camera, bone, object, material, world, clip },
    /// Hay claves de movimiento y también de material o de luz.
    both: bool,
    sounds: *const [scenes.most_sounds]Sound,
    clips: *const Clips,
    /// Lo que se está escribiendo en el título elegido, si se está.
    writing: bool,
    words: [*]const u8,
    word_len: usize,
};

const Clips = [scenes.most_clips]Clip;

/// La clave de una pista más cercana a un punto de la pantalla, si hay alguna a mano.
fn nearest(t: Track, axis: Axis, x: i32, reach: i32) ?u32 {
    var best: ?u32 = null;
    var least: u32 = @intCast(reach);
    for (0..t.count()) |i| {
        const f = t.frameOf(i);
        const away = @abs(axis.pixel(f) - x);
        if (axis.shows(f) and away < least) {
            least = away;
            best = f;
        }
    }
    return best;
}

/// Lo que se puede cambiar de algo del montaje.
const Looks = extern struct {
    start: u32 = 0,
    length: u32 = 0,
    blend: u32 = 0,
    skip: f32 = 0,
    rise: f32 = 0,
    fall: f32 = 0,
    opacity: f32 = 0,
    at: [2]f32 = .{ 0, 0 },
    size: f32 = 0,
    zoom: f32 = 0,
    key: f32 = 0,
    color: [3]f32 = .{ 0, 0, 0 },

    fn of(c: *const Clip, now: u32) Looks {
        var l: Looks = .{};
        inline for (std.meta.fields(Looks)) |f| @field(l, f.name) = @field(c, f.name);
        const v = c.look(now);
        l.opacity = v[0];
        l.at = v[1..3].*;
        l.size = v[3];
        l.key = v[4];
        l.color = v[5..8].*;
        return l;
    }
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
    /// Cambiar un sonido, o quitarlo.
    sound: bool = false,
    mute: bool = false,
    split: bool = false,
    which_sound: u32 = 0,
    start: u32 = 0,
    volume: f32 = 0,
    skip: f32 = 0,
    keep: f32 = 0,
    rise: f32 = 0,
    fall: f32 = 0,

    /// Cambiar algo del montaje, partirlo donde está el fotograma actual, ponerlo encima de
    /// lo demás, quitarlo o escribir su texto.
    look: bool = false,
    cut: bool = false,
    raise: bool = false,
    drop: bool = false,
    write: bool = false,
    /// Poner o quitar su clave, cambiar cómo se sigue desde ella, o llevarla de `from` a
    /// `target`.
    key: bool = false,
    step: bool = false,
    slide: bool = false,
    which_clip: u32 = 0,
    looks: Looks = .{},

    fn hear(act: *Act, i: u32, s: *const Sound) void {
        act.which_sound = i;
        inline for (.{ "start", "volume", "skip", "keep", "rise", "fall" }) |f| @field(act, f) = @field(s, f);
    }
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
export fn edilpir_timeline_height(text: i32, gap: i32, graph_open: bool, sounds: *const [scenes.most_sounds]Sound, clips: *const Clips, chosen: bool, fps: u32) i32 {
    const row = text + gap * 2;
    const graph = if (graph_open) row + graphHeight(text) + gap * 2 else 0;
    var rows: [scenes.most_sounds]i32 = undefined;
    var floors: [scenes.most_clips]i32 = undefined;
    const more = if (chosen) row + gap else 0;
    return row * 2 + text + gap + text * 2 + gap * 5 + graph + more + (lanes(sounds, fps, &rows) + storeys(clips, &floors)) * laneHeight(text);
}

/// En qué fila va cada cosa del montaje, contando desde abajo: encima de todo lo de antes
/// que se vea a la vez. Devuelve cuántas hacen falta.
fn storeys(clips: *const Clips, out: *[scenes.most_clips]i32) i32 {
    var most: i32 = 0;
    for (clips, out, 0..) |*c, *row, i| {
        row.* = -1;
        if (c.kind == .none) continue;
        row.* = 0;
        for (clips[0..i], out[0..i]) |*o, other| {
            if (other >= 0 and c.start < o.start +| o.length and o.start < c.start +| c.length) row.* = @max(row.*, other + 1);
        }
        most = @max(most, row.* + 1);
    }
    return most;
}

fn laneHeight(text: i32) i32 {
    return @divTrunc(text * 3, 2);
}

/// Lo que dura un sonido, en fotogramas.
fn lasts(s: *const Sound, fps: u32) f32 {
    const count: f64 = @floatFromInt(s.part()[1]);
    return @floatCast(count / @as(f64, @floatFromInt(@max(s.rate, 1))) * @as(f64, @floatFromInt(fps)));
}

/// Los reparte en filas para que no se tapen. Devuelve cuántas hacen falta.
fn lanes(sounds: *const [scenes.most_sounds]Sound, fps: u32, out: *[scenes.most_sounds]i32) i32 {
    var most: i32 = 0;
    for (sounds, out, 0..) |*s, *row, i| {
        row.* = -1;
        if (s.samples.len == 0) continue;
        const from: f32 = @floatFromInt(s.start);
        const to = from + lasts(s, fps);
        row.* = search: for (0..scenes.most_sounds) |r| {
            for (sounds[0..i], out[0..i]) |*o, other| {
                const start: f32 = @floatFromInt(o.start);
                if (other == @as(i32, @intCast(r)) and from < start + lasts(o, fps) and start < to) break;
            } else break :search @intCast(r);
        } else 0;
        most = @max(most, row.* + 1);
    }
    return most;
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
    const ends = [2]bool{
        u.picture(top.cell(row), .first, "Al principio", false),
        // El de en medio, más ancho: es el que más se usa.
        u.picture(top.cell(row * 2), if (g.playing) .pause else .play, if (g.playing) "Parar" else "Reproducir", g.playing),
    };
    const at_end = u.picture(top.cell(row), .last, "Al final", false);
    if (ends[1]) {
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
    if (ends[0] or at_end) {
        act.go = true;
        act.to = if (at_end) g.end else 0;
    }
    act.timing = u.whole(top.cell(text * 6), "Final", &act.end, .{ 1, max_frame }, 0.25);
    act.timing = u.whole(top.cell(text * 7), "Por segundo", &act.fps, .{ 1, 240 }, 0.1) or act.timing;
    if (act.timing) now = @min(now, act.end);
    act.send = u.button(top.fit("Exportar"), "Exportar", false) and !g.exporting;
    if (u.button(top.fit("Vídeo MP4"), formats[p.format % 4], false)) p.format = (p.format + 1) % 4;
    if (u.button(top.fit("1920x1080"), sizes[p.size % 3], false)) p.size = (p.size + 1) % 3;
    _ = u.whole(top.cell(text * 8), "Muestras", &p.samples, .{ 1, 512 }, 0);

    // ---- claves
    var middle = top;
    middle.x = r.x + gap;
    middle.y += row + gap;
    if (p.sound > scenes.most_sounds or (p.sound > 0 and g.sounds[p.sound - 1].samples.len == 0)) p.sound = 0;
    if (p.clip > scenes.most_clips or (p.clip > 0 and g.clips[p.clip - 1].kind == .none)) p.clip = 0;
    if (p.clip > 0) {
        p.sound = 0;
        looks(u, p, g, act, &middle, now);
    } else if (p.sound > 0) {
        // Con un sonido elegido, sus ajustes en lugar de los de las claves.
        const s = &g.sounds[p.sound - 1];
        act.hear(p.sound - 1, s);
        u.label(middle.cell(text * 8), s.name.slice(), interface.dim);
        act.sound = u.number(middle.cell(text * 8), "Volumen", &act.volume, 0.01, .{ 0, 4 }, false);
        act.sound = u.number(middle.cell(text * 9), "Sube en (s)", &act.rise, 0.02, .{ 0, 60 }, false) or act.sound;
        act.sound = u.number(middle.cell(text * 9), "Baja en (s)", &act.fall, 0.02, .{ 0, 60 }, false) or act.sound;
        act.split = u.button(middle.fit("Partir aquí"), "Partir aquí", false);
        act.mute = u.button(middle.fit("Quitar sonido"), "Quitar sonido", false);
    } else keys(u, p, g, act, &middle, now);

    // ---- regla
    const side = text * 4;
    const ruler: Rect = .{ .x = r.x + side, .y = middle.y + row + gap, .w = r.w - side - gap * 3, .h = text + gap };
    if (ruler.w <= 0) return;
    const axis = Axis.init(p, ruler, act.end, u.input.mouse[0]);
    const strip: Strip = .{ .u = u, .g = g, .axis = axis, .ruler = ruler, .now = now, .text = text };
    strip.draw();
    const first = strip.line(1).y + text;
    var rows: [scenes.most_sounds]i32 = undefined;
    var floors: [scenes.most_clips]i32 = undefined;
    const tall = storeys(g.clips, &floors);
    const second = first + tall * laneHeight(text);
    // Con su propia cuenta: al elegir algo cambian los controles de arriba, y lo que se está
    // pulsando no puede pasar a ser otra cosa.
    u.next = .{ .scope = 1 << 41 | 1 };
    if (tall > 0) reel(u, p, g, act, axis, ruler, first, tall, &floors, now);
    const bottom = second - 1 + lanes(g.sounds, g.fps, &rows) * laneHeight(text);
    u.next = .{ .scope = 1 << 41 | 2 };
    if (bottom >= second) noise(u, p, g, act, axis, ruler, second, bottom, &rows, now);
    u.next = .{ .scope = 1 << 41 | 3 };
    if (p.graph.open) {
        var bar: Row = .{ .u = u, .x = r.x + gap, .y = bottom + gap, .h = row, .end = r.x + r.w - gap, .gap = gap };
        const place: Rect = .{ .x = ruler.x, .y = bar.y + row + gap, .w = ruler.w, .h = graphHeight(text) };
        curves(u, &p.graph, g, act, &bar, place, axis, now);
    }
    const all: Rect = .{ .x = ruler.x - gap * 2, .y = ruler.y, .w = ruler.w + gap * 4, .h = first - 1 - ruler.y };
    u.next = .{ .scope = 1 << 41 | 4 };
    if (u.hold(all)) strip.drag(&p.grab, act) else if (!p.grab.ofSound() and !p.grab.ofClip()) p.grab = .{};
    if (u.input.pressed and p.grab.what == .key) {
        p.sound = 0;
        p.clip = 0;
    }
}

/// Los ajustes de lo elegido en el montaje, en dos filas.
fn looks(u: *Ui, p: *Panel, g: *const Given, act: *Act, middle: *Row, now: u32) void {
    const text: i32 = @intCast(u.font.height);
    const c = &g.clips[p.clip - 1];
    const l = &act.looks;
    act.which_clip = p.clip - 1;
    l.* = .of(c, now);
    const left = middle.x;
    const name = middle.cell(text * 8);
    if (g.writing) u.entry(name, g.words[0..g.word_len], "Escribe") else u.label(name, c.name.slice(), interface.text_color);
    var new = u.number(middle.cell(text * 7), "Opacidad", &l.opacity, 0, .{ 0, 1 }, false);
    new = u.number(middle.cell(text * 7), "Tamaño", &l.size, 0.004, .{ 0.01, 10 }, false) or new;
    new = u.number(middle.cell(text * 5), "X", &l.at[0], 0.002, .{ -2, 3 }, false) or new;
    new = u.number(middle.cell(text * 5), "Y", &l.at[1], 0.002, .{ -2, 3 }, false) or new;
    new = u.number(middle.cell(text * 6), "Crece", &l.zoom, 0.002, .{ -0.9, 4 }, false) or new;
    if (c.kind == .title or c.kind == .card) {
        for ([_][]const u8{ "Rojo", "Verde", "Azul" }, &l.color) |shade, *x| new = u.number(middle.cell(text * 5), shade, x, 0, .{ 0, 1 }, false) or new;
    } else new = u.number(middle.cell(text * 9), "Quitar fondo", &l.key, 0, .{ 0, 1 }, false) or new;
    middle.x = left;
    middle.y += middle.h + middle.gap;
    new = u.number(middle.cell(text * 9), "Aparece en (s)", &l.rise, 0.02, .{ 0, 60 }, false) or new;
    new = u.number(middle.cell(text * 9), "Se va en (s)", &l.fall, 0.02, .{ 0, 60 }, false) or new;
    if (u.button(middle.fit("Solo en nodos"), blends[c.blend % 5], c.blend != 0)) {
        l.blend = (c.blend + 1) % 5;
        new = true;
    }
    act.look = new;
    const here = std.math.clamp(now, c.start, c.start +| (c.length -| 1));
    act.key = u.button(middle.fit("Clave"), "Clave", c.keys.find(here) != null);
    if (c.keys.before(here)) |i| {
        const ease = c.keys.keys.?.eases.items[i] % 3;
        act.step = u.button(middle.fit(eases[0]), eases[ease], false);
        act.new_ease = (ease + 1) % 3;
    }
    if (u.button(middle.fit("Curvas"), "Curvas", p.graph.open)) p.graph.open = !p.graph.open;
    if (c.kind == .title) act.write = u.button(middle.fit("Escribir"), "Escribir", g.writing);
    act.cut = u.button(middle.fit("Partir aquí"), "Partir aquí", false);
    act.raise = u.button(middle.fit("Al frente"), "Al frente", false);
    act.drop = u.button(middle.fit("Quitar"), "Quitar", false);
}

/// Las filas del montaje: lo que tapa a lo demás, arriba.
fn reel(u: *Ui, p: *Panel, g: *const Given, act: *Act, axis: Axis, ruler: Rect, top: i32, tall: i32, floors: *const [scenes.most_clips]i32, now: u32) void {
    const text: i32 = @intCast(u.font.height);
    const high = laneHeight(text);
    const size = @max(@divTrunc(text, 4), 2);
    const all: Rect = .{ .x = ruler.x, .y = top, .w = ruler.w, .h = tall * high - 1 };
    u.canvas.fill(all, interface.back);
    u.label(.{ .x = g.r.x + g.gap, .y = top, .w = text * 4 - g.gap, .h = text }, "Montaje", interface.dim);
    const held = u.hold(all);
    const mouse = u.input.mouse;
    if (u.input.pressed and held) {
        p.clip = 0;
        p.sound = 0;
        p.grab = .{ .what = .clip };
    }
    for (g.clips, floors, 0..) |*c, row, i| {
        if (row < 0) continue;
        const from = axis.place(@floatFromInt(c.start));
        const to = axis.place(@floatFromInt(c.start +| c.length));
        const left = @max(near(from), ruler.x);
        const right = @min(near(to), ruler.x + ruler.w);
        if (right <= left) continue;
        const own: Rect = .{ .x = left, .y = top + (tall - 1 - row) * high, .w = @max(right - left, 2), .h = high - 1 };
        if (u.input.pressed and held and own.contains(mouse)) {
            p.clip = @intCast(i + 1);
            const edge = @min(6, @divTrunc(own.w, 4));
            p.grab = .{ .frame = c.start, .start = mouse, .what = if (mouse[0] < near(from) + edge) .clip_left else if (mouse[0] >= right - edge) .clip_right else .clip, .held = .{ c.skip, @floatFromInt(c.length) } };
            // Los rombos van abajo: encima de ellos se mueve la clave, y no la pieza.
            if (mouse[1] >= own.y + own.h - size * 2 - 3) if (nearest(c.keys, axis, mouse[0], size + 3)) |f| {
                p.grab = .{ .what = .clip_key, .frame = f, .start = mouse };
            };
        }
        u.canvas.fill(own, clip_colors[@intFromEnum(c.kind) - 1]);
        // Cómo aparece y cómo se va.
        const second = @as(f32, @floatFromInt(@max(g.fps, 1))) * axis.scale;
        const low: f32 = @floatFromInt(own.y + own.h - 1);
        const up: f32 = @floatFromInt(own.y);
        const long = to - from;
        if (c.rise > 0) u.canvas.line(own, .{ from, low }, .{ from + @min(c.rise * second, long), up }, interface.text_color);
        if (c.fall > 0) u.canvas.line(own, .{ to - @min(c.fall * second, long), up }, .{ to, low }, interface.text_color);
        if (p.clip == i + 1) border(u, own);
        u.label(.{ .x = own.x + 6, .y = own.y, .w = own.w - 8, .h = own.h }, c.name.slice(), interface.text_color);
        for (0..c.keys.count()) |k| {
            const at = c.keys.frameOf(k);
            if (axis.shows(at)) dot(u, own, axis.pixel(at), own.y + own.h - size - 2, size, true, key_colors[0]);
        }
    }
    if (axis.shows(now)) u.canvas.fill(.{ .x = axis.pixel(now) - 1, .y = top, .w = 2, .h = all.h }, interface.accent);
    if (!held) {
        if (p.grab.ofClip()) p.grab = .{};
        return;
    }
    if (!p.grab.ofClip() or p.clip == 0 or act.drop or act.cut or act.raise or act.key or act.step) return;
    if (!p.grab.moving and @abs(mouse[0] - p.grab.start[0]) <= dead) return;
    p.grab.moving = true;
    const c = &g.clips[p.clip - 1];
    const l = &act.looks;
    act.which_clip = p.clip - 1;
    if (p.grab.what == .clip_key) {
        // Dentro de lo que dura: fuera no se vería.
        act.from = p.grab.frame;
        act.target = std.math.clamp(axis.whole(mouse[0]), c.start, c.start +| (c.length -| 1));
        act.slide = act.target != act.from;
        return;
    }
    l.* = .of(c, now);
    const moved = @round(@as(f32, @floatFromInt(mouse[0] - p.grab.start[0])) / axis.scale);
    const old: f32 = @floatFromInt(p.grab.frame);
    const fps: f32 = @floatFromInt(@max(g.fps, 1));
    const skip, const length = p.grab.held;
    const film = c.kind == .film;
    switch (p.grab.what) {
        .clip_left => {
            // Un vídeo no empieza antes de su comienzo.
            const least = if (film) @max(-old, -@floor(skip * fps)) else -old;
            const by = std.math.clamp(moved, least, @max(length - 1, 0));
            l.start = lossy(u32, old + by);
            l.length = lossy(u32, length - by);
            if (film) l.skip = @max(skip + by / fps, 0);
        },
        .clip_right => {
            const most = if (film) @max(@round((c.whole - skip) * fps), 1) else max_frame;
            l.length = lossy(u32, std.math.clamp(length + moved, 1, most));
        },
        else => l.start = lossy(u32, std.math.clamp(old + moved, 0, max_frame)),
    }
    act.look = l.start != c.start or l.length != c.length or l.skip != c.skip;
}

/// El borde de lo elegido.
fn border(u: *Ui, own: Rect) void {
    for ([_]Rect{
        .{ .x = own.x, .y = own.y, .w = own.w, .h = 1 }, .{ .x = own.x, .y = own.y + own.h - 1, .w = own.w, .h = 1 },
        .{ .x = own.x, .y = own.y, .w = 1, .h = own.h }, .{ .x = own.x + own.w - 1, .y = own.y, .w = 1, .h = own.h },
    }) |edge| u.canvas.fill(edge, interface.text_color);
}

/// Los controles de las claves.
fn keys(u: *Ui, p: *Panel, g: *const Given, act: *Act, middle: *Row, now: u32) void {
    u.label(middle.cell(@as(i32, @intCast(u.font.height)) * 8), g.name[0..g.name_len], interface.dim);
    const here = if (g.camera_only) g.camera.find(now) != null else std.mem.indexOfScalar(u32, g.keys[0..g.key_count], now) != null;
    act.insert = u.button(middle.fit("Poner clave"), "Poner clave", here);
    act.remove = u.button(middle.fit("Quitar clave"), "Quitar clave", false);
    for (eases, 0..) |name, ease| {
        const hit = u.button(middle.fit(name), name, g.ease == ease);
        if (hit and g.ease <= 2 and g.ease != ease) {
            act.ease = true;
            act.new_ease = @intCast(ease);
        }
    }
    if (u.button(middle.fit("Curvas"), "Curvas", p.graph.open)) p.graph.open = !p.graph.open;
}

/// Las filas de sonidos: su forma, elegirlos y moverlos.
fn noise(u: *Ui, p: *Panel, g: *const Given, act: *Act, axis: Axis, ruler: Rect, top: i32, bottom: i32, rows: *const [scenes.most_sounds]i32, now: u32) void {
    const text: i32 = @intCast(u.font.height);
    const high = laneHeight(text);
    const all: Rect = .{ .x = ruler.x, .y = top, .w = ruler.w, .h = bottom - top };
    u.canvas.fill(all, interface.back);
    u.label(.{ .x = g.r.x + g.gap, .y = top, .w = text * 4 - g.gap, .h = text }, "Sonidos", interface.dim);
    const held = u.hold(all);
    const mouse = u.input.mouse;
    if (u.input.pressed and held) {
        p.sound = 0;
        p.clip = 0;
        p.grab = .{ .what = .sound };
    }
    for (g.sounds, rows, 0..) |*s, row, i| {
        if (row < 0) continue;
        const from = axis.place(@floatFromInt(s.start));
        const to = axis.place(@as(f32, @floatFromInt(s.start)) + lasts(s, g.fps));
        const left = @max(near(from), ruler.x);
        const right = @min(near(to), ruler.x + ruler.w);
        if (right <= left) continue;
        const own: Rect = .{ .x = left, .y = top + row * high, .w = @max(right - left, 2), .h = high - 1 };
        if (u.input.pressed and held and own.contains(mouse)) {
            p.sound = @intCast(i + 1);
            // De un borde se recorta. En uno muy corto queda sitio para moverlo.
            const edge = @min(6, @divTrunc(own.w, 4));
            p.grab = .{ .frame = s.start, .start = mouse, .what = if (mouse[0] < near(from) + edge) .left else if (mouse[0] >= near(to) - edge) .right else .sound, .held = .{ s.skip, s.keep } };
        }
        u.canvas.fill(own, sound_back);
        const channels = @max(s.channels, 1);
        const part = s.part();
        const each = @as(f32, @floatFromInt(part[1])) / @max(to - from, 1);
        const count = part[0] + part[1];
        const second = @as(f32, @floatFromInt(@max(g.fps, 1))) * axis.scale;
        var x = left;
        while (x < right) : (x += 1) {
            // Lo más fuerte de lo que cae en este píxel, mirando unas cuantas muestras.
            const px: f32 = @floatFromInt(x);
            const start = part[0] + lossy(usize, (px - from) * each);
            var gain: f32 = 1;
            if (s.rise > 0) gain = @min(gain, (px - from) / (s.rise * second));
            if (s.fall > 0) gain = @min(gain, (to - px) / (s.fall * second));
            const step = @max(lossy(usize, each / 24), 1);
            var most: u32 = 0;
            var k = start;
            while (k < @min(start + lossy(usize, each) + 1, count)) : (k += step) most = @max(most, @abs(@as(i32, s.samples.slice()[k * channels])));
            const tall = @max(lossy(i32, @as(f32, @floatFromInt(most)) * @max(gain, 0) * @as(f32, @floatFromInt(own.h - 2)) / 32768), 1);
            u.canvas.fill(.{ .x = x, .y = own.y + @divTrunc(own.h - tall, 2), .w = 1, .h = tall }, sound_wave);
        }
        if (p.sound == i + 1) border(u, own);
        u.label(.{ .x = own.x + 4, .y = own.y, .w = own.w - 6, .h = own.h }, s.name.slice(), interface.text_color);
    }
    if (axis.shows(now)) u.canvas.fill(.{ .x = axis.pixel(now) - 1, .y = top, .w = 2, .h = bottom - top }, interface.accent);
    if (!held) {
        if (p.grab.ofSound()) p.grab = .{};
        return;
    }
    if (!p.grab.ofSound() or p.sound == 0 or act.mute or act.split) return;
    if (!p.grab.moving and @abs(mouse[0] - p.grab.start[0]) <= dead) return;
    p.grab.moving = true;
    const s = &g.sounds[p.sound - 1];
    const moved = @as(f32, @floatFromInt(mouse[0] - p.grab.start[0])) / axis.scale;
    act.hear(p.sound - 1, s);
    const old: f32 = @floatFromInt(p.grab.frame);
    const fps: f32 = @floatFromInt(@max(g.fps, 1));
    const all_of_it = @as(f32, @floatFromInt(s.samples.len / @max(s.channels, 1))) / @as(f32, @floatFromInt(@max(s.rate, 1)));
    const skip, const keep = p.grab.held;
    const long = if (keep > 0) keep else all_of_it - skip;
    switch (p.grab.what) {
        .left => {
            // Se quita por delante, y lo demás suena cuando sonaba.
            const most = @max(@floor(long * fps) - 1, 0);
            const by = @round(std.math.clamp(moved, -@min(old, @floor(skip * fps)), most));
            act.start = lossy(u32, old + by);
            act.skip = @max(skip + by / fps, 0);
            act.keep = if (keep > 0) keep - by / fps else 0;
        },
        .right => {
            const end = @round(long * fps + moved) / fps;
            act.keep = if (end >= all_of_it - skip) 0 else @max(end, 1 / fps);
        },
        else => act.start = lossy(u32, @min(@max(@round(old + moved), 0), max_frame)),
    }
    act.sound = act.start != s.start or act.skip != s.skip or act.keep != s.keep;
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
        c.fill(ruler, interface.back);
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
            c.fill(own, interface.back);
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
        s.u.label(.{ .x = from + 3, .y = ruler.y, .w = w - 3, .h = text }, label, interface.on_accent);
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
const material_groups = [_]Group{
    .{ .name = "Color", .from = 0, .to = 3, .names = .{ "R", "V", "A" } },
    .{ .name = "Acabado", .from = 3, .to = 5, .names = .{ "Metal", "Rugosidad", "" } },
    .{ .name = "Emisión", .from = 5, .to = 6, .names = .{ "Emisión", "", "" } },
    .{ .name = "Vidrio", .from = 6, .to = 8, .names = .{ "Vidrio", "Refracción", "" } },
    .{ .name = "Color 2", .from = 8, .to = 11, .names = .{ "R", "V", "A" } },
    .{ .name = "Dibujo", .from = 11, .to = 13, .names = .{ "Repeticiones", "Relieve", "" } },
};
const world_groups = [_]Group{
    .{ .name = "Sol", .from = 0, .to = 2, .names = .{ "Giro", "Altura", "" }, .scale = degrees },
    .{ .name = "Luz", .from = 2, .to = 5, .names = .{ "Sol", "Cielo", "Bruma" } },
    .{ .name = "Desenfoque", .from = 5, .to = 6, .names = .{ "Desenfoque", "", "" } },
    .{ .name = "Distancia", .from = 6, .to = 7, .names = .{ "Distancia", "", "" } },
    .{ .name = "Exposición", .from = 7, .to = 8, .names = .{ "Exposición", "", "" } },
    .{ .name = "Tono", .from = 8, .to = 11, .names = .{ "Contraste", "Color", "Calidez" } },
    .{ .name = "Brillos", .from = 11, .to = 13, .names = .{ "Resplandor", "Viñeta", "" } },
};
const clip_groups = [_]Group{
    .{ .name = "Opacidad", .from = 0, .to = 1, .names = .{ "Opacidad", "", "" } },
    .{ .name = "Posición", .from = 1, .to = 3, .names = .{ "X", "Y", "" } },
    .{ .name = "Tamaño", .from = 3, .to = 4, .names = .{ "Tamaño", "", "" } },
    .{ .name = "Fondo", .from = 4, .to = 5, .names = .{ "Fondo", "", "" } },
    .{ .name = "Color", .from = 5, .to = 8, .names = .{ "R", "V", "A" } },
};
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
        .material => &material_groups,
        .world => &world_groups,
        .clip => &clip_groups,
    };
    // Sin las dos cosas no tiene sitio, pero existe, para no cambiar cuál se está usando.
    const other = if (g.kind == .camera or g.kind == .world) "Luz y lente" else "Material";
    if (u.button(bar.cell(if (g.both) text * 6 else 0), other, p.look) and g.both) {
        p.look = !p.look;
        p.group = 0;
        p.chosen = false;
        return;
    }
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

    u.canvas.fill(r, interface.back);
    if (r.w < 2 or r.h < text * 2) return;
    if (t.isEmpty()) {
        const place: Rect = .{ .x = r.x + bar.gap * 2, .y = r.y, .w = r.w - bar.gap * 4, .h = r.h };
        u.label(place, if (g.kind == .clip) "Sin claves: pulsa «Clave», cambia de fotograma y mueve un valor" else "Sin claves: coloca el objeto, o la cámara, y pulsa I", interface.dim);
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
        u.canvas.fill(.{ .x = r.x, .y = y, .w = r.w, .h = 1 }, interface.header);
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
