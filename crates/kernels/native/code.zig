//! El editor de código: el texto de un script, el cursor, deshacer y los colores. Guarda
//! su propia copia del texto; quien llama la recoge cuando cambia.

const std = @import("std");
const memory = @import("memory.zig");
const interface = @import("ui.zig");
const bars = @import("bars.zig");
const menus = @import("menus.zig");
const Ui = interface.Ui;
const Rect = interface.Rect;
const Allocator = std.mem.Allocator;

/// Lo que se hace con el teclado. Coincide con `Move` en `crates/app/src/editor/code.rs`.
const Move = enum(u32) { left, right, up, down, home, end, page_up, page_down, back, delete, enter, tab, undo, redo, all, line };

/// Un cambio: en ese sitio se quitó una cosa y se puso otra.
const Change = struct {
    at: usize,
    removed: []u8,
    added: []u8,
    /// Dónde estaba el cursor antes.
    before: usize,
};

const Fault = extern struct { line: u32, text: bars.Text };

/// Lo que se enseña además del texto. Coincide con `Given` en `code.rs`.
const Given = extern struct {
    gap: i32,
    /// De quién es, o nada.
    name: bars.Text,
    tongue: u32,
    /// Con cuántos más lo comparte.
    shared: u32,
    /// 0 nada, 1 comprobando, 2 bien, 3 con errores, 4 preparando la partida.
    state: u32,
    focused: bool,
    faults: [*]const Fault,
    fault_count: usize,
    notes: [*]const bars.Text,
    note_count: usize,
};

const tongues = [_][]const u8{ "C", "Zig", "Ensamblador", "Fortran" };
const none = bars.none;
/// Deshacer guarda esto como mucho.
const most_changes = 500;
/// Un texto más largo no es un script.
const most_text = 1 << 20;

// ---------------------------------------------------------------- lo que se puede usar

const Word = struct { []const u8, []const u8 };

/// Lo de `edilpir.h`, para sugerirlo y explicarlo.
const words = [_]Word{
    .{ "al_empezar", "(yo) · una vez, al empezar a jugar o al crear una copia" },
    .{ "al_actualizar", "(yo, segundos) · en cada imagen" },
    .{ "al_tocar", "(yo, jugador) · cuando el jugador empieza a tocarlo" },
    .{ "posicion", "(objeto) da punto, en metros" },
    .{ "giro", "(objeto) da grados en cada eje" },
    .{ "tamano", "(objeto) da escala en cada eje" },
    .{ "poner", "(objeto, x, y, z) · lo lleva a ese sitio" },
    .{ "poner_giro", "(objeto, x, y, z) · en grados" },
    .{ "poner_tamano", "(objeto, x, y, z) · 1 es el normal" },
    .{ "mover", "(objeto, x, y, z) · lo desplaza; multiplica por segundos para una velocidad" },
    .{ "girar", "(objeto, x, y, z) · le suma grados" },
    .{ "avanzar", "(objeto, metros) · hacia donde mira" },
    .{ "mirar_a", "(objeto, punto) · lo pone de cara, sin inclinarlo" },
    .{ "jugador", "() da el objeto de quien juega" },
    .{ "buscar", "(\"nombre\") da el objeto, o 0" },
    .{ "nombre", "(objeto) da su nombre en la lista" },
    .{ "existe", "(objeto) da si no se ha borrado" },
    .{ "visible", "(objeto) da si se ve" },
    .{ "mostrar", "(objeto, sí o no)" },
    .{ "colorear", "(objeto, rojo, verde, azul) · de 0 a 1" },
    .{ "brillar", "(objeto, cuánto) · 0 lo apaga" },
    .{ "copiar", "(objeto) da otro igual, con el mismo script" },
    .{ "borrar", "(objeto)" },
    .{ "memoria", "(objeto) da 16 números suyos, que empiezan en 0" },
    .{ "distancia", "(objeto, objeto) da metros" },
    .{ "se_tocan", "(objeto, objeto) da si se tocan sus cajas" },
    .{ "hay_paso", "(punto, punto) da si no hay nada en medio" },
    .{ "tiempo", "() da segundos de partida" },
    .{ "azar", "(desde, hasta) da un número entre los dos" },
    .{ "tecla", "('W') da si está pulsada; también ESPACIO, ARRIBA, BOTON..." },
    .{ "tecla_pulsada", "('E') da si se acaba de pulsar" },
    .{ "raton_x", "() da lo que se ha movido a los lados" },
    .{ "raton_y", "() da lo que se ha movido arriba y abajo" },
    .{ "saltar", "(metros) · el jugador" },
    .{ "en_suelo", "() da si el jugador pisa algo" },
    .{ "empujar", "(objeto, x, y, z) · suma velocidad a un cuerpo o al jugador" },
    .{ "puntos", "(cuántos) · los suma al marcador" },
    .{ "puntos_total", "() da los que lleva" },
    .{ "ganar", "()" },
    .{ "perder", "() · vuelve al principio" },
    .{ "sonar", "(hercios, segundos)" },
    .{ "mensaje", "(\"texto\", valores...) · en la pantalla" },
    .{ "escribir", "(\"texto\", valores...) · aquí debajo, para buscar errores" },
    .{ "ESPACIO", "una tecla" },
    .{ "INTRO", "una tecla" },
    .{ "MAYUS", "una tecla" },
    .{ "ARRIBA", "una tecla" },
    .{ "ABAJO", "una tecla" },
    .{ "IZQUIERDA", "una tecla" },
    .{ "DERECHA", "una tecla" },
    .{ "BOTON", "el del ratón" },
    .{ "Objeto", "algo de la escena; 0 es ninguno" },
    .{ "Punto", "x, y, z" },
};

fn meaning(word: []const u8) ?[]const u8 {
    for (words) |w| if (std.mem.eql(u8, w[0], word)) return w[1];
    return null;
}

const keywords = [4][]const []const u8{
    &.{ "auto", "bool", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "false", "float", "for", "if", "int", "long", "return", "short", "signed", "sizeof", "static", "struct", "switch", "true", "typedef", "union", "unsigned", "void", "while", "NULL", "Objeto", "Punto" },
    &.{ "and", "bool", "break", "catch", "comptime", "const", "continue", "defer", "else", "enum", "error", "f32", "f64", "false", "fn", "for", "i32", "if", "inline", "null", "or", "orelse", "pub", "return", "struct", "switch", "true", "try", "u32", "u64", "u8", "undefined", "unreachable", "usize", "var", "void", "while" },
    &.{ "add", "addss", "and", "call", "cmp", "comiss", "divss", "dword", "ja", "jb", "je", "jmp", "jne", "lea", "mov", "movaps", "movss", "mulss", "pop", "ptr", "push", "ret", "sub", "subss", "xor", "xorps" },
    &.{ "abs", "allocatable", "allocate", "call", "case", "character", "contains", "cycle", "do", "else", "elseif", "end", "enddo", "endif", "exit", "false", "function", "if", "implicit", "in", "inout", "integer", "intent", "interface", "logical", "max", "merge", "min", "module", "none", "not", "only", "optional", "or", "and", "out", "parameter", "pointer", "program", "punto", "real", "result", "return", "save", "select", "stop", "subroutine", "target", "then", "true", "type", "use", "value", "while" },
};

const Tint = enum { plain, keyword, call, number, string, comment, sign };

fn color(t: Tint) u32 {
    // Sobre un fondo claro, los mismos tonos más oscuros.
    const light = interface.back & 0xFF > 128;
    return switch (t) {
        .plain => interface.text_color,
        .keyword => if (light) 0x8A3FB0 else 0xC792EA,
        .call => if (light) 0x1F5FBF else 0x82B1FF,
        .number => if (light) 0xB3550E else 0xF6A97A,
        .string => if (light) 0x3C7A1E else 0xB5D98A,
        .comment => if (light) 0x7C8594 else 0x7E8798,
        .sign => interface.dim,
    };
}

fn letter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Trozos de un color, desde el principio del texto.
const Painter = struct {
    text: []const u8,
    tongue: u32,
    at: usize = 0,

    /// Dónde acaba el trozo que empieza en `at`, y qué es.
    fn next(p: *Painter) struct { usize, Tint } {
        const t = p.text;
        const start = p.at;
        const c = t[start];
        const rest = t[start..];
        var end = start + 1;
        const tint: Tint = kind: {
            // En Fortran se comenta con «!», y «//» une textos.
            if (if (p.tongue == 3) c == '!' or c == '#' else std.mem.startsWith(u8, rest, "//") or (c == '#' and p.tongue != 1)) {
                end = start + (std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len);
                break :kind if (c == '#') .keyword else .comment;
            }
            if (std.mem.startsWith(u8, rest, "/*") and p.tongue != 1 and p.tongue != 3) {
                end = if (std.mem.indexOfPos(u8, t, start + 2, "*/")) |e| e + 2 else t.len;
                break :kind .comment;
            }
            if (c == '"' or c == '\'') {
                while (end < t.len and t[end] != c and t[end] != '\n') end += if (t[end] == '\\' and p.tongue != 3 and end + 1 < t.len) 2 else 1;
                if (end < t.len and t[end] == c) end += 1;
                break :kind .string;
            }
            if (std.ascii.isDigit(c)) {
                while (end < t.len and (letter(t[end]) or t[end] == '.')) end += 1;
                break :kind .number;
            }
            if (letter(c) or c == '@') {
                while (end < t.len and letter(t[end])) end += 1;
                const word = t[start..end];
                // Fortran no distingue las mayúsculas.
                for (keywords[@min(p.tongue, 3)]) |k| if (if (p.tongue == 3) std.ascii.eqlIgnoreCase(k, word) else std.mem.eql(u8, k, word)) break :kind .keyword;
                if (meaning(word) != null or c == '@') break :kind .call;
                break :kind if (end < t.len and t[end] == '(') .call else .plain;
            }
            if (std.ascii.isWhitespace(c)) break :kind .plain;
            break :kind .sign;
        };
        p.at = end;
        return .{ end, tint };
    }
};

// ---------------------------------------------------------------------- el texto

const Code = struct {
    a: Allocator,
    text: std.ArrayListUnmanaged(u8) = .{},
    cursor: usize = 0,
    /// El otro extremo de lo elegido; el mismo sitio, si no hay nada.
    mark: usize = 0,
    /// Columna que se intenta conservar al subir y bajar.
    wish: ?usize = null,
    done: std.ArrayListUnmanaged(Change) = .{},
    undone: std.ArrayListUnmanaged(Change) = .{},
    /// Lo siguiente que se escriba se deshace aparte.
    cut: bool = true,
    first: f32 = 0,
    aside: f32 = 0,
    wheel: f32 = 0,
    /// Líneas que caben, para pasar página.
    seen: usize = 20,
    /// Hay que llevar la vista hasta el cursor.
    chase: bool = false,

    fn slice(c: *const Code) []const u8 {
        return c.text.items;
    }

    fn range(c: *const Code) [2]usize {
        return .{ @min(c.cursor, c.mark), @max(c.cursor, c.mark) };
    }

    fn forget(c: *Code, list: *std.ArrayListUnmanaged(Change)) void {
        for (list.items) |x| {
            c.a.free(x.removed);
            c.a.free(x.added);
        }
        list.clearRetainingCapacity();
    }

    /// Pone `new` en lugar de lo que hay entre dos sitios.
    fn replace(c: *Code, from: usize, to: usize, new: []const u8, join: bool) !void {
        if (from == to and new.len == 0) return;
        if (c.text.items.len - (to - from) + new.len > most_text) return;
        c.forget(&c.undone);
        const last = if (c.done.items.len > 0) &c.done.items[c.done.items.len - 1] else null;
        // Lo que se escribe seguido se deshace junto.
        if (join and !c.cut and last != null and from == to and last.?.at + last.?.added.len == from) {
            const l = last.?;
            l.added = try c.a.realloc(l.added, l.added.len + new.len);
            @memcpy(l.added[l.added.len - new.len ..], new);
        } else {
            if (c.done.items.len >= most_changes) {
                const x = c.done.orderedRemove(0);
                c.a.free(x.removed);
                c.a.free(x.added);
            }
            try c.done.append(c.a, .{
                .at = from,
                .removed = try c.a.dupe(u8, c.slice()[from..to]),
                .added = try c.a.dupe(u8, new),
                .before = c.cursor,
            });
        }
        c.cut = !join;
        try c.text.replaceRange(c.a, from, to - from, new);
        c.go(from + new.len, false);
    }

    fn go(c: *Code, to: usize, keep: bool) void {
        c.cursor = @min(to, c.text.items.len);
        if (!keep) c.mark = c.cursor;
        c.wish = null;
        c.chase = true;
    }

    /// Deshace o rehace un paso.
    fn step(c: *Code, back: bool) !void {
        const from, const to = if (back) .{ &c.done, &c.undone } else .{ &c.undone, &c.done };
        const x = from.pop() orelse return;
        const old, const new = if (back) .{ x.added, x.removed } else .{ x.removed, x.added };
        try c.text.replaceRange(c.a, x.at, old.len, new);
        try to.append(c.a, x);
        c.go(if (back) x.before else x.at + new.len, false);
        c.cut = true;
    }

    fn lineStart(c: *const Code, at: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, c.slice()[0..at], '\n')) |i| i + 1 else 0;
    }

    fn lineEnd(c: *const Code, at: usize) usize {
        return std.mem.indexOfScalarPos(u8, c.slice(), at, '\n') orelse c.text.items.len;
    }

    fn before(c: *const Code, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (c.slice()[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    fn after(c: *const Code, at: usize) usize {
        var i = at;
        while (i < c.text.items.len) {
            i += 1;
            if (i == c.text.items.len or c.slice()[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    /// El principio o el final de la palabra.
    fn jump(c: *const Code, at: usize, way: bool) usize {
        const t = c.slice();
        var i = at;
        if (way) {
            while (i < t.len and !letter(t[i])) i += 1;
            while (i < t.len and letter(t[i])) i += 1;
        } else {
            while (i > 0 and !letter(t[i - 1])) i -= 1;
            while (i > 0 and letter(t[i - 1])) i -= 1;
        }
        return i;
    }

    fn column(c: *const Code, at: usize) usize {
        return std.unicode.utf8CountCodepoints(c.slice()[c.lineStart(at)..at]) catch 0;
    }

    /// El sitio de una columna en la línea que empieza en `start`.
    fn spot(c: *const Code, start: usize, wanted: usize) usize {
        const end = c.lineEnd(start);
        var i = start;
        for (0..wanted) |_| {
            if (i >= end) break;
            i = c.after(i);
        }
        return @min(i, end);
    }

    fn lineAt(c: *const Code, number: usize) usize {
        var i: usize = 0;
        for (0..number) |_| i = (std.mem.indexOfScalarPos(u8, c.slice(), i, '\n') orelse return i) + 1;
        return i;
    }

    fn row(c: *const Code, at: usize) usize {
        return std.mem.count(u8, c.slice()[0..at], "\n");
    }

    fn vertical(c: *Code, lines: usize, down: bool, keep: bool) void {
        const wanted = c.wish orelse c.column(c.cursor);
        const now = c.row(c.cursor);
        const last = c.row(c.text.items.len);
        const to = if (down) @min(now + lines, last) else now -| lines;
        const edge = if (down and now == last) c.text.items.len else if (!down and now == 0) @as(usize, 0) else c.spot(c.lineAt(to), wanted);
        c.go(edge, keep);
        c.wish = wanted;
    }

    /// La palabra que se está escribiendo, si hay algo que la complete.
    fn begun(c: *const Code) []const u8 {
        const t = c.slice();
        if (c.cursor != c.mark or (c.cursor < t.len and letter(t[c.cursor]))) return "";
        var i = c.cursor;
        while (i > 0 and letter(t[i - 1])) i -= 1;
        return if (c.cursor - i >= 2) t[i..c.cursor] else "";
    }

    fn offers(c: *const Code, out: *[6]Word) []const Word {
        const part = c.begun();
        var n: usize = 0;
        if (part.len == 0) return out[0..0];
        for (words) |w| {
            if (n == out.len) break;
            if (!std.mem.startsWith(u8, w[0], part)) continue;
            // Ya está entera, y no hay otra más larga.
            if (w[0].len == part.len and n == 0) return out[0..0];
            out[n] = w;
            n += 1;
        }
        return out[0..n];
    }

    /// Mete o saca las líneas elegidas.
    fn shift(c: *Code, out: bool) !void {
        const from, const to = c.range();
        const start = c.lineStart(from);
        const end = c.lineEnd(if (to > from and to > 0 and c.slice()[to - 1] == '\n') to - 1 else to);
        var new: std.ArrayListUnmanaged(u8) = .{};
        defer new.deinit(c.a);
        var it = std.mem.splitScalar(u8, c.slice()[start..end], '\n');
        var some = false;
        while (it.next()) |line| {
            if (some) try new.append(c.a, '\n');
            some = true;
            if (out) {
                var n: usize = 0;
                while (n < 4 and n < line.len and line[n] == ' ') n += 1;
                try new.appendSlice(c.a, line[n..]);
            } else {
                if (line.len > 0) try new.appendSlice(c.a, "    ");
                try new.appendSlice(c.a, line);
            }
        }
        try c.replace(start, end, new.items, false);
        c.mark = start;
    }

    fn press(c: *Code, move: Move, ctrl: bool, keep: bool) !void {
        const from, const to = c.range();
        const chosen = from != to;
        const t = c.slice();
        if (move != .back and move != .delete and move != .undo and move != .redo) c.cut = true;
        switch (move) {
            .left => c.go(if (chosen and !keep) from else if (ctrl) c.jump(c.cursor, false) else c.before(c.cursor), keep),
            .right => c.go(if (chosen and !keep) to else if (ctrl) c.jump(c.cursor, true) else c.after(c.cursor), keep),
            .up => c.vertical(1, false, keep),
            .down => c.vertical(1, true, keep),
            .page_up => c.vertical(c.seen, false, keep),
            .page_down => c.vertical(c.seen, true, keep),
            .home => {
                const start = c.lineStart(c.cursor);
                var text = start;
                while (text < t.len and t[text] == ' ') text += 1;
                // Primero donde empieza lo escrito, y después el borde.
                c.go(if (ctrl) 0 else if (c.cursor == text) start else text, keep);
            },
            .end => c.go(if (ctrl) t.len else c.lineEnd(c.cursor), keep),
            .back => {
                if (chosen) return c.replace(from, to, "", false);
                if (from == 0) return;
                const start = c.lineStart(from);
                const margin = std.mem.allEqual(u8, t[start..from], ' ') and from > start;
                const back = if (ctrl) c.jump(from, false) else if (margin) from - ((from - start - 1) % 4 + 1) else c.before(from);
                try c.replace(back, from, "", false);
            },
            .delete => try c.replace(from, if (chosen) to else if (ctrl) c.jump(from, true) else c.after(from), "", false),
            .enter => {
                // Con el margen de la línea, y uno más tras abrir una llave.
                const start = c.lineStart(from);
                var margin: usize = 0;
                while (start + margin < from and t[start + margin] == ' ') margin += 1;
                const opens = std.mem.trimRight(u8, t[start..from], " ");
                const inside = opens.len > 0 and (opens[opens.len - 1] == '{' or opens[opens.len - 1] == '(');
                var new: std.ArrayListUnmanaged(u8) = .{};
                defer new.deinit(c.a);
                try new.append(c.a, '\n');
                try new.appendNTimes(c.a, ' ', margin + if (inside) @as(usize, 4) else 0);
                const at = from + new.items.len;
                if (inside and to < t.len and (t[to] == '}' or t[to] == ')')) {
                    try new.append(c.a, '\n');
                    try new.appendNTimes(c.a, ' ', margin);
                }
                try c.replace(from, to, new.items, false);
                c.go(at, false);
            },
            .tab => {
                if (keep or (chosen and std.mem.indexOfScalar(u8, t[from..to], '\n') != null)) return c.shift(keep);
                var room: [6]Word = undefined;
                const all = c.offers(&room);
                if (all.len > 0) {
                    const part = c.begun();
                    try c.replace(c.cursor, c.cursor, all[0][0][part.len..], false);
                    const call = std.mem.startsWith(u8, all[0][1], "(");
                    if (call and (c.cursor == c.text.items.len or c.slice()[c.cursor] != '(')) {
                        const empty = std.mem.startsWith(u8, all[0][1], "()");
                        try c.replace(c.cursor, c.cursor, "()", false);
                        if (!empty) c.go(c.cursor - 1, false);
                    }
                    return;
                }
                const spaces = "    ";
                try c.replace(from, to, spaces[0 .. 4 - c.column(from) % 4], false);
            },
            .undo => try c.step(true),
            .redo => try c.step(false),
            .all => {
                c.mark = 0;
                c.cursor = t.len;
            },
            .line => {
                // Repite la línea debajo.
                const start = c.lineStart(c.cursor);
                const end = c.lineEnd(c.cursor);
                const copy = try std.mem.concat(c.a, u8, &.{ "\n", t[start..end] });
                defer c.a.free(copy);
                const at = c.cursor + copy.len;
                try c.replace(end, end, copy, false);
                c.go(at, false);
            },
        }
    }

    fn write(c: *Code, u: u21) !void {
        var room: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(u, &room) catch return;
        const from, const to = c.range();
        const t = c.slice();
        const next: u8 = if (to < t.len) t[to] else '\n';
        // Lo que se cierra solo no se escribe dos veces.
        if (from == to and n == 1 and room[0] == next and std.mem.indexOfScalar(u8, ")}]\"", room[0]) != null) return c.go(to + 1, false);
        if (from == to and n == 1 and room[0] == '}') {
            // Una llave que cierra va un margen más atrás.
            const start = c.lineStart(from);
            const margin = t[start..from];
            if (margin.len >= 4 and std.mem.allEqual(u8, margin, ' ')) {
                // Si la que se puso sola espera en la línea de abajo, es esa.
                const back = margin.len - 4;
                const below = t[@min(from + 1, t.len)..];
                const waits = from < t.len and next == '\n' and below.len > back and below[back] == '}' and std.mem.allEqual(u8, below[0..back], ' ');
                return c.replace(from - 4, if (waits) from + back + 2 else from, "}", false);
            }
        }
        if (from == to and n == 1 and (std.ascii.isWhitespace(next) or next == ')' or next == '}')) {
            if (std.mem.indexOfScalar(u8, "([{", room[0])) |i| {
                const closed = [2]u8{ room[0], ")]}"[i] };
                try c.replace(from, to, &closed, false);
                return c.go(from + 1, false);
            }
        }
        const word = letter(room[0]);
        // Cada palabra se deshace por su cuenta.
        if (!word) c.cut = true;
        try c.replace(from, to, room[0..n], from == to);
        if (!word) c.cut = true;
    }

    /// Un texto de fuera: con espacios en vez de tabuladores y sin retornos de Windows.
    fn clean(c: *Code, data: []const u8) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .{};
        errdefer out.deinit(c.a);
        for (data) |b| switch (b) {
            '\t' => try out.appendSlice(c.a, "    "),
            '\n', ' '...0xFF => try out.append(c.a, b),
            else => {},
        };
        return out.toOwnedSlice(c.a);
    }
};

// ---------------------------------------------------------------------- lo que se llama

export fn edilpir_code_open() *Code {
    const c = memory.must(memory.a.create(Code));
    c.* = .{ .a = memory.a };
    return c;
}

export fn edilpir_code_close(c: *Code) void {
    c.forget(&c.done);
    c.forget(&c.undone);
    c.done.deinit(c.a);
    c.undone.deinit(c.a);
    c.text.deinit(c.a);
    memory.a.destroy(c);
}

/// Otro texto. Lo de antes ya no se puede deshacer.
export fn edilpir_code_load(c: *Code, data: [*]const u8, len: usize) void {
    const new = memory.must(c.clean(data[0..len]));
    defer c.a.free(new);
    c.text.clearRetainingCapacity();
    memory.must(c.text.appendSlice(c.a, new));
    c.forget(&c.done);
    c.forget(&c.undone);
    const row = @min(c.cursor, c.text.items.len);
    c.go(if (row < c.text.items.len and c.slice()[row] & 0xC0 == 0x80) c.before(row) else row, false);
    c.chase = false;
    c.cut = true;
}

export fn edilpir_code_text(c: *const Code, out: *bars.Text) void {
    out.* = .{ .bytes = c.text.items.ptr, .len = c.text.items.len };
}

/// Lo elegido.
export fn edilpir_code_chosen(c: *const Code, out: *bars.Text) void {
    const from, const to = c.range();
    out.* = .{ .bytes = c.text.items.ptr + from, .len = to - from };
}

/// Devuelve si ha cambiado el texto.
export fn edilpir_code_press(c: *Code, move: Move, ctrl: bool, shift: bool) bool {
    const steps = .{ c.done.items.len, c.undone.items.len, c.text.items.len };
    memory.must(c.press(move, ctrl, shift));
    return steps[0] != c.done.items.len or steps[1] != c.undone.items.len or steps[2] != c.text.items.len;
}

export fn edilpir_code_type(c: *Code, unit: u32) void {
    if (unit >= 32 and unit != 127 and unit < 0x110000) memory.must(c.write(@intCast(unit)));
}

/// Pega un texto donde está el cursor, o en lugar de lo elegido.
export fn edilpir_code_paste(c: *Code, data: [*]const u8, len: usize) void {
    const new = memory.must(c.clean(data[0..len]));
    defer c.a.free(new);
    const from, const to = c.range();
    memory.must(c.replace(from, to, new, false));
}

/// Lleva el cursor a una línea, desde 1.
export fn edilpir_code_go(c: *Code, line: u32) void {
    const start = c.lineAt(line -| 1);
    var at = start;
    while (at < c.text.items.len and c.slice()[at] == ' ') at += 1;
    c.go(at, false);
}

export fn edilpir_code_wheel(c: *Code, steps: f32, sideways: bool) void {
    if (sideways) c.aside = @max(c.aside - steps * 40, 0) else c.wheel += steps;
}

export fn edilpir_code_height(text: i32, gap: i32) i32 {
    return text * 24 + gap * 6;
}

/// Lo que pide de `act`: jugar, abrir y cerrar.
export fn edilpir_code_panel(u: *Ui, r: *const Rect, mono: *const interface.Font, c: *Code, g: *const Given, shell: *menus.Shell, act: *bars.Act) void {
    act.* = .{};
    const whole = u.canvas.clip;
    defer u.canvas.clip = whole;
    u.canvas.clip = whole.cut(r.*);
    u.canvas.fill(r.*, interface.panel);
    u.next = .{ .scope = 1 << 46 };
    const text: i32 = @intCast(u.font.height);
    const gap = g.gap;
    const high = text + gap * 2;
    const top = r.y + gap;

    // La cabecera, de derecha a izquierda.
    var x = r.x + r.w - high - gap;
    if (u.picture(.{ .x = x, .y = top, .w = high, .h = high }, .close, "Cerrar el código", false)) act.ask(.code, 0);
    x -= high + gap;
    const play: Rect = .{ .x = x, .y = top, .w = high, .h = high };
    shell.explain(u, play, "Jugar con lo escrito", "F5", false);
    if (u.picture(play, .play, "Jugar con el script", false)) act.ask(.walk, 0);
    const state = switch (g.state) {
        1 => "Comprobando...",
        2 => "Bien escrito",
        3 => if (g.fault_count == 1) "Un error" else "Hay errores",
        4 => "Preparando la partida...",
        else => "",
    };
    const good = 0x5CB85C;
    const bad = 0xE5534B;
    x -= u.font.width(state) + text;
    u.label(.{ .x = x, .y = top, .w = r.w, .h = high }, state, if (g.state == 2) good else if (g.state == 3) bad else interface.dim);
    u.canvas.icon(.code, .{ .x = r.x + gap * 2, .y = top + gap, .w = text, .h = text }, interface.accent);
    var room: [200]u8 = undefined;
    const named = g.name.slice();
    const title = if (named.len == 0) "Elige un objeto con script" else if (g.shared > 0) bars.print(&room, "{s} · {s} · lo comparte con {d} más", .{ named, tongues[@min(g.tongue, 3)], g.shared }) else bars.print(&room, "{s} · {s}", .{ named, tongues[@min(g.tongue, 3)] });
    const from = r.x + gap * 3 + text;
    u.label(.{ .x = from, .y = top, .w = x - from - gap, .h = high }, title, interface.text_color);

    // Debajo, lo que ayuda: el error, lo que hace la palabra o lo que han escrito.
    const line_high: i32 = @intCast(mono.height + 3);
    const notes: i32 = @intCast(@min(g.note_count, 5));
    const box: Rect = .{ .x = r.x + gap, .y = top + high + gap, .w = r.w - gap * 2, .h = r.h - high * 2 - gap * 4 - notes * line_high };
    if (box.w <= 0 or box.h <= 0 or named.len == 0) return;
    u.canvas.card(box, u.corner(), interface.back, if (g.focused) interface.accent else interface.outline);
    u.note("código", box);
    drawText(c, u, mono, box.inset(1), line_high, g, shell);

    var y = box.y + box.h + gap;
    const row = c.row(c.cursor);
    const wrong = for (g.faults[0..g.fault_count]) |f| {
        if (f.line == row + 1) break f;
    } else if (g.fault_count > 0) g.faults[0] else null;
    const t = c.slice();
    var a = c.cursor;
    while (a > 0 and letter(t[a - 1])) a -= 1;
    var b = c.cursor;
    while (b < t.len and letter(t[b])) b += 1;
    const place = bars.print(room[150..], "{d}:{d}", .{ row + 1, c.column(c.cursor) + 1 });
    const own = u.font.width(place);
    u.label(.{ .x = box.x + box.w - own - gap, .y = y, .w = own + 2, .h = high }, place, interface.dim);
    const line: Rect = .{ .x = box.x + gap, .y = y, .w = box.w - own - gap * 4, .h = high };
    if (wrong) |f| {
        u.canvas.icon(.warning, .{ .x = line.x, .y = y + gap, .w = text, .h = text }, bad);
        var first: [48]u8 = undefined;
        const at = if (f.line == 0) "" else bars.print(&first, "Línea {d}: ", .{f.line});
        const after = line.x + text + gap;
        u.label(.{ .x = after, .y = y, .w = line.w - text - gap, .h = high }, at, bad);
        const w = u.font.width(at);
        u.label(.{ .x = after + w, .y = y, .w = line.w - text - gap - w, .h = high }, f.text.slice(), interface.text_color);
        if (f.line > 0 and u.hot(line) and u.input.pressed) edilpir_code_go(c, f.line);
    } else if (meaning(t[a..b])) |m| {
        const w = u.font.width(t[a..b]);
        u.label(line, t[a..b], color(.call));
        u.label(.{ .x = line.x + w, .y = y, .w = line.w - w, .h = high }, m, interface.dim);
    } else u.label(line, "Tab completa lo que empiezas · F5 juega · Ctrl Z deshace · Esc vuelve a la escena", interface.dim);
    y += high;
    for (g.notes[g.note_count - @as(usize, @intCast(notes)) .. g.note_count]) |n| {
        _ = u.canvas.write(mono, line.x, y, box.x + box.w, n.slice(), interface.dim);
        y += line_high;
    }
}

fn at_least(v: usize) f32 {
    return @floatFromInt(v);
}

fn cell(mono: *const interface.Font) i32 {
    return @max(mono.width("0"), 1);
}

/// El texto en su caja, con los números de línea, y lo que hace el ratón en él.
fn drawText(c: *Code, u: *Ui, mono: *const interface.Font, box: Rect, high: i32, g: *const Given, shell: *menus.Shell) void {
    const outer = u.canvas.clip;
    defer u.canvas.clip = outer;
    u.canvas.clip = outer.cut(box);
    const wide = cell(mono);
    const lines = c.row(c.text.items.len) + 1;
    const digits: i32 = if (lines >= 1000) 4 else 3;
    const margin = wide * (digits + 2);
    const seen = at_least(@intCast(box.h)) / @as(f32, @floatFromInt(high));
    c.seen = @max(@as(usize, @intFromFloat(seen)) -| 1, 1);
    const bar = @divTrunc(@as(i32, @intCast(u.font.height)), 2);
    c.first -= c.wheel * 3;
    c.wheel = 0;
    const row = c.row(c.cursor);
    const span = @max(@divTrunc(box.w - margin - bar, wide), 1);
    if (c.chase) {
        const r: f32 = @floatFromInt(row);
        c.first = std.math.clamp(c.first, r - seen + 2, r);
        const x: f32 = @floatFromInt(@as(i32, @intCast(c.column(c.cursor))) * wide);
        c.aside = std.math.clamp(c.aside, x - @as(f32, @floatFromInt((span - 2) * wide)), x);
        c.chase = false;
    }
    c.first = u.scroll(.{ .x = box.x + box.w - bar - 1, .y = box.y, .w = bar, .h = box.h }, c.first, seen, @as(f32, @floatFromInt(lines)) + seen * 0.5);
    c.aside = @max(c.aside, 0);
    const field: Rect = .{ .x = box.x, .y = box.y, .w = box.w - bar - 2, .h = box.h };
    const start = box.y + 2 - @as(i32, @intFromFloat(c.first * @as(f32, @floatFromInt(high))));
    const left = box.x + margin - @as(i32, @intFromFloat(c.aside));

    // El ratón pone el cursor, elige arrastrando y, con dos clics, la palabra.
    const using = u.hold(field);
    if (u.over(field) and !(u.input.busy and !using)) shell.pointer = 3;
    if (using) {
        const down = @divFloor(u.input.mouse[1] - start, high);
        const line = std.math.clamp(down, 0, @as(i32, @intCast(lines - 1)));
        const column = @max(@divFloor(u.input.mouse[0] - left + @divTrunc(wide, 2), wide), 0);
        const at = c.spot(c.lineAt(@intCast(line)), @intCast(column));
        if (u.input.pressed) {
            c.go(at, u.input.fine);
            c.cut = true;
            if (u.input.twice) {
                c.mark = c.jump(c.after(at), false);
                c.cursor = c.jump(c.mark, true);
            }
        } else if (u.input.drag[0] != 0 or u.input.drag[1] != 0) c.go(at, true);
    }

    const from, const to = c.range();
    const first: usize = @intFromFloat(c.first);
    var painter: Painter = .{ .text = c.slice(), .tongue = g.tongue };
    var line: usize = 0;
    var x = left;
    const visible = first + @as(usize, @intFromFloat(seen)) + 2;
    const text_clip = u.canvas.clip.cut(.{ .x = box.x + margin - 2, .y = box.y, .w = field.w - margin + 2, .h = box.h });
    // Lo de detrás de las letras: la línea del cursor, las que fallan y lo elegido.
    const all = u.canvas.clip;
    for (first..@min(visible, lines)) |n| {
        const y = start + @as(i32, @intCast(n)) * high;
        const wrong = for (g.faults[0..g.fault_count]) |f| {
            if (f.line == n + 1) break true;
        } else false;
        if (wrong) u.canvas.shade(.{ .x = field.x, .y = y, .w = field.w, .h = high }, 0xE5534B, 60) else if (n == row and g.focused) u.canvas.fill(.{ .x = field.x, .y = y, .w = field.w, .h = high }, interface.stripe);
        var room: [12]u8 = undefined;
        const number = bars.print(&room, "{d}", .{n + 1});
        const shade = if (wrong) 0xE5534B else if (n == row) interface.text_color else interface.dim;
        _ = u.canvas.write(mono, field.x + wide * (digits + 1) - mono.width(number), y + 1, field.x + margin, number, shade);
        if (from != to) {
            const a = c.lineAt(n);
            const b = c.lineEnd(a);
            if (to > a and from <= b) {
                u.canvas.clip = text_clip;
                const p = c.column(@max(from, a));
                const q = c.column(@min(to, b)) + @intFromBool(to > b);
                u.canvas.fill(.{ .x = left + @as(i32, @intCast(p)) * wide, .y = y, .w = @as(i32, @intCast(q -| p)) * wide, .h = high }, interface.tinted);
                u.canvas.clip = all;
            }
        }
    }
    u.canvas.clip = text_clip;
    while (painter.at < painter.text.len and line < visible) {
        const begin = painter.at;
        const end, const tint = painter.next();
        var rest = painter.text[begin..end];
        while (true) {
            const cut = std.mem.indexOfScalar(u8, rest, '\n');
            const part = rest[0 .. cut orelse rest.len];
            if (part.len > 0) {
                if (line >= first and tint != .plain or line >= first and part[0] != ' ') _ = u.canvas.write(mono, x, start + @as(i32, @intCast(line)) * high + 1, box.x + box.w, part, color(tint));
                x += @as(i32, @intCast(std.unicode.utf8CountCodepoints(part) catch part.len)) * wide;
            }
            const n = cut orelse break;
            rest = rest[n + 1 ..];
            line += 1;
            x = left;
        }
    }
    if (g.focused) {
        const at = left + @as(i32, @intCast(c.column(c.cursor))) * wide;
        const y = start + @as(i32, @intCast(row)) * high;
        u.canvas.fill(.{ .x = at, .y = y, .w = 2, .h = high }, interface.accent);
        // Lo que puede ir detrás de lo que se escribe.
        var room: [6]Word = undefined;
        const offers = c.offers(&room);
        if (offers.len > 0) {
            var w: i32 = 0;
            for (offers) |o| w = @max(w, mono.width(o[0]));
            const tall = high * @as(i32, @intCast(offers.len)) + 6;
            const above = y + high + tall > box.y + box.h;
            const list: Rect = .{ .x = at, .y = if (above) y - tall else y + high, .w = w + wide * 2, .h = tall };
            u.canvas.clip = all;
            u.canvas.card(list, u.corner(), interface.popup, interface.rim);
            for (offers, 0..) |o, i| {
                const oy = list.y + 3 + @as(i32, @intCast(i)) * high;
                if (i == 0) u.canvas.fill(.{ .x = list.x + 1, .y = oy, .w = list.w - 2, .h = high }, interface.tinted);
                _ = u.canvas.write(mono, list.x + wide, oy + 1, list.x + list.w, o[0], interface.text_color);
            }
        }
    }
}

const testing = std.testing;

fn typed(c: *Code, list: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(list)).iterator();
    while (it.nextCodepoint()) |u| if (u == '\n') try c.press(.enter, false, false) else try c.write(u);
}

test "se escribe, se corrige y se deshace por palabras" {
    var own: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(own.deinit() == .ok);
    var c: Code = .{ .a = own.allocator() };
    defer {
        c.forget(&c.done);
        c.forget(&c.undone);
        c.done.deinit(c.a);
        c.undone.deinit(c.a);
        c.text.deinit(c.a);
    }
    try typed(&c, "void f() {\nañ = 1;\n}");
    try testing.expectEqualStrings("void f() {\n    añ = 1;\n}", c.slice()[0 .. std.mem.lastIndexOfScalar(u8, c.slice(), '}').? + 1]);
    try testing.expectEqual(2, c.row(c.cursor));
    const whole = try c.a.dupe(u8, c.slice());
    defer c.a.free(whole);
    var steps: usize = 0;
    while (c.done.items.len > 0) : (steps += 1) try c.step(true);
    try testing.expect(c.text.items.len == 0 and steps > 5 and steps < 20);
    while (c.undone.items.len > 0) try c.step(false);
    try testing.expectEqualStrings(whole, c.slice());
    // Las flechas pasan por encima de letras de dos bytes, y conservan la columna.
    c.go(c.lineStart(c.lineAt(1)) + 4, false);
    try c.press(.right, false, false);
    try c.press(.right, false, true);
    try testing.expectEqualStrings("ñ", c.slice()[c.range()[0]..c.range()[1]]);
    try c.press(.end, false, false);
    const column = c.column(c.cursor);
    try c.press(.up, false, false);
    try c.press(.down, false, false);
    try testing.expectEqual(column, c.column(c.cursor));
    // Meter y sacar líneas enteras.
    try c.press(.all, false, false);
    try c.press(.tab, false, false);
    try testing.expect(std.mem.startsWith(u8, c.slice(), "    void"));
    try c.press(.tab, false, true);
    try testing.expect(std.mem.startsWith(u8, c.slice(), whole[0..20]));
    // Una función a medias se completa con sus paréntesis.
    try c.press(.all, false, false);
    try typed(&c, "bri");
    try c.press(.tab, false, false);
    try testing.expectEqualStrings("brillar()", c.slice());
    try testing.expectEqual(8, c.cursor);
    try typed(&c, "yo)");
    try testing.expectEqualStrings("brillar(yo)", c.slice());
}

test "cualquier tecla en cualquier sitio" {
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    const c = edilpir_code_open();
    defer edilpir_code_close(c);
    const some = "int añ = 3; /* ¿? */ \"x\\\"y\" // fin\n#define A 'b'\n\tif (x) {\n}\r\n";
    for (0..6000) |i| {
        switch (r.uintLessThan(u32, 12)) {
            0 => edilpir_code_paste(c, some, some.len),
            1...4 => edilpir_code_type(c, if (r.boolean()) r.uintLessThan(u32, 300) else "({})\"[]a_"[r.uintLessThan(usize, 9)]),
            5 => if (i % 97 == 0) edilpir_code_load(c, some, r.uintLessThan(usize, 9)),
            6 => edilpir_code_go(c, r.uintLessThan(u32, 40)),
            else => _ = edilpir_code_press(c, @enumFromInt(r.uintLessThan(u32, 16)), r.boolean(), r.boolean()),
        }
        try testing.expect(c.cursor <= c.text.items.len and c.mark <= c.text.items.len);
        try testing.expect(std.unicode.utf8ValidateSlice(c.slice()));
        try testing.expect(std.unicode.utf8ValidateSlice(c.slice()[0..c.cursor]));
        var painter: Painter = .{ .text = c.slice(), .tongue = @intCast(i % 4) };
        while (painter.at < c.text.items.len) {
            const before = painter.at;
            _ = painter.next();
            try testing.expect(painter.at > before and painter.at <= c.text.items.len);
        }
        if (c.text.items.len > 4000) edilpir_code_load(c, some, 0);
    }
}
