//! Pinta los bloques de AV1 ya leídos: primero lo que se adivina y luego lo que faltaba.

const std = @import("std");
const blocks = @import("blocks1.zig");
const guess = @import("guess1.zig");
const turns = @import("turns1.zig");
const warps = @import("warps1.zig");
const Picture = @import("sheet1.zig").Picture;
const Frame = blocks.Frame;
const Block = blocks.Block;
const Mode = blocks.Mode;
const Strip = blocks.Strip;
const most = guess.most;

/// Dónde está el trozo que se pinta, en cuadros de 4.
const Bounds = struct { row_to: usize, col_from: usize, col_to: usize };

pub fn Paint(comptime depth: comptime_int) type {
    return struct {
        const P = @This();
        const G = guess.Guess(depth);
        const T = G.T;
        const Turn = turns.Turn(depth);

        f: *const Frame,
        refs: *const [8]?*const Picture,
        out: *Picture,
        strip: *const Strip,
        bounds: Bounds,
        /// Por qué bloque y por qué valor va.
        next: usize = 0,
        word: usize = 0,

        /// Qué cuadros de 4 del cuadro grande están ya pintados: una fila más por arriba y una
        /// columna más por la izquierda.
        ready: [3][34]u64 = undefined,
        corner: [2]usize = undefined,
        row: usize = undefined,
        col: usize = undefined,
        /// Hasta dónde llega la luz del bloque.
        light: [2]usize = undefined,
        smooth: [2]bool = undefined,

        one: [most * most]i16 align(32) = undefined,
        two: [most * most]i16 align(32) = undefined,
        other: [most * most]T align(32) = undefined,
        mask: [most * most]u8 align(32) = undefined,
        spare: [(most + 8) * (most + 8)]T align(32) = undefined,

        /// Prepara para otra fila, sin tocar lo que no hace falta.
        pub fn start(p: *P, f: *const Frame, refs: *const [8]?*const Picture, out: *Picture, strip: *const Strip, bounds: Bounds) void {
            p.f = f;
            p.refs = refs;
            p.out = out;
            p.strip = strip;
            p.bounds = bounds;
            p.next = 0;
            p.word = 0;
        }

        /// Pinta el cuadro grande `index` de la fila.
        pub fn square(p: *P, index: usize, row: usize, col: usize) void {
            const n: usize = if (p.f.s.large) 32 else 16;
            p.corner = .{ row, col };
            for (0..p.f.planes()) |plane| {
                const s: u1 = @intFromBool(plane > 0);
                const all = &p.ready[plane];
                const across = ((p.bounds.col_to - col) >> s) + 1;
                all[0] = if (across >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(across)) - 1;
                const down = (p.bounds.row_to - row) >> s;
                for (all[1..][0 .. (n >> s) + 1], 0..) |*v, y| v.* = @intFromBool(y < down and y < n >> s);
            }
            const end = p.strip.ends.items[index];
            while (p.next < end) : (p.next += 1) p.block(p.strip.blocks.items[p.next]);
        }

        fn block(p: *P, index: u32) void {
            const f = p.f;
            const b = &f.blocks[index];
            p.row = index / f.cols;
            p.col = index % f.cols;
            const planes: usize = if (b.chroma) 3 else 1;
            if (b.inter) {
                for (0..planes) |plane| p.inter(b, plane);
                if (!b.skip) blocks.walk(f, b, p.row, p.col, p) catch unreachable;
                for (0..planes) |plane| {
                    const s: u1 = @intFromBool(plane > 0);
                    p.done(plane, p.row >> s, p.col >> s, @max(blocks.wide(b.size) >> s, 1), @max(blocks.tall(b.size) >> s, 1));
                }
                return;
            }
            if (f.s.edge_filter) p.look(b);
            for (0..2) |i| if (b.colors[i] > 0) p.colors(b, i);
            blocks.walk(f, b, p.row, p.col, p) catch unreachable;
        }

        fn done(p: *P, plane: usize, r: usize, c: usize, w: usize, h: usize) void {
            const s: u1 = @intFromBool(plane > 0);
            const x = c - (p.corner[1] >> s);
            const y = r - (p.corner[0] >> s);
            const bits = ((@as(u64, 1) << @intCast(w)) - 1) << @intCast(x + 1);
            for (p.ready[plane][y + 1 ..][0..h]) |*v| v.* |= bits;
        }

        /// Una pieza: lo adivinado, si sale de lo de al lado, y lo que falta.
        pub fn piece(p: *P, b: *const Block, plane: usize, r: usize, c: usize, tx: u8) error{}!void {
            const s: u1 = @intFromBool(plane > 0);
            const x = c * 4;
            const y = r * 4;
            const out = p.out.at(T, plane, x, y);
            const stride = p.out.stride[plane];
            const w_log = @as(u3, blocks.tx_wide[tx]) + 2;
            const h_log = @as(u3, blocks.tx_tall[tx]) + 2;
            const w = @as(usize, 1) << w_log;
            const h = @as(usize, 1) << h_log;
            if (!b.inter) {
                if (b.colors[s] == 0) {
                    const mode = if (plane == 0) b.mode else if (b.uv == Mode.cfl) Mode.dc else b.uv;
                    const around = p.near(b, plane, r, c, w, h);
                    G.intra(out, stride, w_log, h_log, .{ .mode = mode, .angle = b.angle[s], .recursive = if (plane == 0) b.recursive else 255 }, &around);
                    if (plane > 0 and b.uv == Mode.cfl) {
                        const own_w = (p.light[0] - 2 * x) / 2;
                        const own_h = (p.light[1] - 2 * y) / 2;
                        const alpha = b.cfl[plane - 1];
                        if (alpha != 0) G.fromLuma(out, stride, w, h, p.out.at(T, 0, 2 * x, 2 * y), p.out.stride[0], own_w, own_h, alpha);
                    }
                }
                if (plane == 0) p.light = .{ x + w, y + h };
            }
            if (!b.skip) {
                const words = p.strip.words.items;
                const head = words[p.word];
                const own = words[p.word + 1 ..][0 .. head & 0xFFFF];
                p.word += 1 + own.len;
                if (own.len > 0) {
                    if (b.lossless) Turn.addExact(own, out, stride) else Turn.add(tx, @intCast(head >> 16), own, out, stride);
                }
            }
            if (!b.inter) p.done(plane, r, c, w >> 2, h >> 2);
        }

        // ------------------------------------------------------ de al lado

        fn near(p: *const P, b: *const Block, plane: usize, r: usize, c: usize, w: usize, h: usize) guess.Around {
            const s: u1 = @intFromBool(plane > 0);
            const right = ((p.f.cols * 4) >> s) - c * 4;
            const below = ((p.f.rows * 4) >> s) - r * 4;
            const x = c - (p.corner[1] >> s);
            const y = r - (p.corner[0] >> s);
            const all = &p.ready[plane];
            const more = all[y] >> @intCast(x + (w >> 2) + 1) & 1 == 1;
            const low = all[y + (h >> 2) + 1] >> @intCast(x) & 1 == 1;
            return .{
                .up = b.up[s] or r > p.row >> s,
                .left = b.left[s] or c > p.col >> s,
                .above = @min(right, if (more) 2 * w else w),
                .beside = @min(below, if (low) 2 * h else h),
                .right = right,
                .below = below,
                .filed = p.f.s.edge_filter,
                .smooth = p.smooth[s],
            };
        }

        /// Si los de al lado son suaves, para la luz y para el color.
        fn look(p: *P, b: *const Block) void {
            const f = p.f;
            const Look = struct {
                fn soft(o: *const Block, color: bool) bool {
                    if (color and o.refs[0] > 0) return false;
                    const m = if (color) o.uv else o.mode;
                    return m >= Mode.smooth and m < Mode.paeth;
                }
            };
            p.smooth = @splat(false);
            const row = p.row;
            const col = p.col;
            if (b.up[0] and Look.soft(f.at(row - 1, col), false)) p.smooth[0] = true;
            if (b.left[0] and Look.soft(f.at(row, col - 1), false)) p.smooth[0] = true;
            if (!b.chroma) return;
            if (b.up[1] and Look.soft(f.at((row & ~@as(usize, 1)) - 1, col | 1), true)) p.smooth[1] = true;
            if (b.left[1] and Look.soft(f.at(row | 1, (col & ~@as(usize, 1)) - 1), true)) p.smooth[1] = true;
        }

        fn colors(p: *P, b: *const Block, i: usize) void {
            const f = p.f;
            const s: u1 = @intCast(i);
            const own = &p.strip.palettes.items[b.extra];
            const w = @max((blocks.wide(b.size) * 4) >> s, 4);
            const h = @max((blocks.tall(b.size) * 4) >> s, 4);
            const map = p.strip.maps.items[own.maps[i]..][0 .. w * h];
            const x = (p.col >> s) * 4;
            const y = (p.row >> s) * 4;
            const seen_w = @min(w, ((f.cols * 4) >> s) - x);
            const seen_h = @min(h, ((f.rows * 4) >> s) - y);
            for (if (i == 0) 0 else 1..if (i == 0) 1 else 3) |plane| {
                for (0..seen_h) |k| {
                    const line = p.out.at(T, plane, x, y + k);
                    for (line[0..seen_w], map[k * w ..][0..seen_w]) |*to, v| to.* = @intCast(own.colors[plane][v]);
                }
            }
        }

        // ---------------------------------------------------- de otras imágenes

        fn inter(p: *P, b: *const Block, plane: usize) void {
            const f = p.f;
            const s: u1 = @intFromBool(plane > 0);
            const w4 = blocks.wide(b.size);
            const h4 = blocks.tall(b.size);
            const x = (p.col >> s) * 4;
            const y = (p.row >> s) * 4;
            const w = @max(w4 * 4 >> s, 4);
            const h = @max(h4 * 4 >> s, 4);
            if (b.mixed()) {
                const way: u8 = ([4]u8{ Mode.dc, Mode.v, Mode.h, Mode.smooth })[b.ii_mode];
                const around = p.near(b, plane, y / 4, x / 4, w, h);
                G.intra(p.out.at(T, plane, x, y), p.out.stride[plane], @intCast(@ctz(w)), @intCast(@ctz(h)), .{ .mode = way }, &around);
            }
            if (plane > 0 and (w4 == 1 or h4 == 1)) {
                // El color de los bloques pequeños sale de varios, cada uno con su movimiento.
                const row = p.row & ~@as(usize, 1);
                const col = p.col & ~@as(usize, 1);
                const alone = for (row..row + @max(h4, 2)) |r| {
                    if (for (col..col + @max(w4, 2)) |c| {
                        if (f.at(r, c).refs[0] <= 0) break true;
                    } else false) break true;
                } else false;
                if (!alone) {
                    const pw = w4 * 2;
                    const ph = h4 * 2;
                    for (0..h / ph) |r| for (0..w / pw) |c| {
                        p.predict(b, f.at(row + r, col + c), plane, x + c * pw, y + r * ph, pw, ph);
                    };
                    return;
                }
            }
            // Lo que se sale de la imagen no hace falta.
            const seen_w = @min(w, std.mem.alignForward(usize, ((f.cols * 4) >> s) - x, 8));
            const seen_h = @min(h, std.mem.alignForward(usize, ((f.rows * 4) >> s) - y, 8));
            p.predict(b, b, plane, x, y, seen_w, seen_h);
            if (b.motion == .overlap) p.overlap(b, plane, w, h);
        }

        fn predict(p: *P, b: *const Block, from: *const Block, plane: usize, x: usize, y: usize, w: usize, h: usize) void {
            const f = p.f;
            const out = p.out.at(T, plane, x, y);
            const stride = p.out.stride[plane];
            const color = plane > 0;
            if (from.pair()) {
                p.copy(true, b, from, 0, plane, x, y, w, h, &p.one, most);
                p.copy(true, b, from, 1, plane, x, y, w, h, &p.two, most);
                switch (b.blend) {
                    .distance => {
                        const s = &f.s;
                        const fore = @abs(s.distance(f.h.orders[@intCast(from.refs[0])], f.h.order));
                        const back = @abs(s.distance(f.h.orders[@intCast(from.refs[1])], f.h.order));
                        G.average(out, stride, &p.one, &p.two, w, h, guess.farWeights(@min(fore, 31), @min(back, 31)));
                    },
                    .wedge => {
                        const step = blocks.wide(b.size) * 4;
                        const mask = guess.Wedges.get(b.size, b.turned, b.wedge, step * blocks.tall(b.size) * 4);
                        G.blend(out, stride, &p.one, &p.two, w, h, mask, step, color);
                    },
                    .difference => {
                        if (!color) G.compare(&p.mask, &p.one, &p.two, w, h, b.turned);
                        G.blend(out, stride, &p.one, &p.two, w, h, &p.mask, most, color);
                    },
                    else => G.average(out, stride, &p.one, &p.two, w, h, .{ 8, 8 }),
                }
                return;
            }
            if (!b.mixed()) return p.copy(false, b, from, 0, plane, x, y, w, h, out, stride);
            p.copy(false, b, from, 0, plane, x, y, w, h, &p.other, most);
            if (b.blend == .wedge) {
                const step = blocks.wide(b.size) * 4;
                G.join(out, stride, &p.other, w, h, guess.Wedges.get(b.size, false, b.wedge, step * blocks.tall(b.size) * 4), step, color);
            } else {
                const s: u1 = @intFromBool(color);
                guess.nearMask(&p.mask, b.ii_mode, blocks.wide(b.size) * 4 >> s, blocks.tall(b.size) * 4 >> s);
                G.join(out, stride, &p.other, w, h, &p.mask, most, false);
            }
        }

        /// Lo que sale de una de las imágenes, torcido si hace falta.
        fn copy(p: *P, comptime rough: bool, b: *const Block, from: *const Block, i: usize, plane: usize, x: usize, y: usize, w: usize, h: usize, out: [*]if (rough) i16 else T, stride: usize) void {
            const f = p.f;
            const ref: usize = @intCast(@max(from.refs[i], 0));
            if (w >= 8 and h >= 8 and !f.h.whole) {
                const local = b.motion == .warp;
                if (local) {
                    const m = &p.strip.shapes.items[b.extra];
                    if (m.kind > 0) if (warps.shear(&m.m)) |s| return p.bend(rough, &m.m, s, ref, plane, x, y, w, h, out, stride);
                }
                if ((b.mode == Mode.global or b.mode == Mode.global_global) and f.h.moves[ref].kind > 1 and !f.scaled[ref]) {
                    const m = &f.h.moves[ref].m;
                    if (warps.shear(m)) |s| return p.bend(rough, m, s, ref, plane, x, y, w, h, out, stride);
                }
            }
            p.straight(rough, from, i, plane, x, y, w, h, out, stride);
        }

        /// Hasta qué punto llega una imagen.
        fn reach(p: *const P, from: *const Picture, plane: usize, own: bool) [2]i32 {
            const s: u1 = @intFromBool(plane > 0);
            if (own) return .{ @intCast(((p.f.cols * 4) >> s) - 1), @intCast(((p.f.rows * 4) >> s) - 1) };
            return .{ @intCast(((from.width + s) >> s) - 1), @intCast(((from.height + s) >> s) - 1) };
        }

        fn straight(p: *P, comptime rough: bool, from: *const Block, i: usize, plane: usize, x: usize, y: usize, w: usize, h: usize, out: [*]if (rough) i16 else T, stride: usize) void {
            const f = p.f;
            const s: u1 = @intFromBool(plane > 0);
            const ref: usize = @intCast(@max(from.refs[i], 0));
            const pic: *const Picture = if (from.copy) p.out else p.refs[ref].?;
            const all = pic.at(T, plane, 0, 0);
            const step = pic.stride[plane];
            const last = p.reach(pic, plane, from.copy);
            const move = from.moves[i];
            // En dieciseisavos de punto.
            const at_x = @as(i32, @intCast(x << 4)) + ((2 * @as(i32, move[1])) >> s);
            const at_y = @as(i32, @intCast(y << 4)) + ((2 * @as(i32, move[0])) >> s);
            if (f.scaled[ref]) {
                const by = [2]i64{ ratio(pic.width, f.h.width), ratio(pic.height, f.h.height) };
                var at: [2]i32 = undefined;
                for (&at, [2]i32{ at_x, at_y }, by) |*to, v, k| {
                    to.* = @intCast(warps.round((@as(i64, v) + 8) * k - (8 << 14), 8) + 32);
                }
                const steps = [2]i32{ @intCast((by[0] + 8) >> 4), @intCast((by[1] + 8) >> 4) };
                return G.scale(rough, all, step, from.filters, at, steps, last, w, h, out, stride);
            }
            const px = at_x >> 4;
            const py = at_y >> 4;
            const fx: usize = @intCast(at_x & 15);
            const fy: usize = @intCast(at_y & 15);
            const wide: i32 = @intCast(w);
            const tall: i32 = @intCast(h);
            if (px >= 3 and py >= 3 and px + wide + 4 <= last[0] and py + tall + 4 <= last[1]) {
                const start_at = all + @as(usize, @intCast(py)) * step + @as(usize, @intCast(px));
                return G.move(rough, start_at, step, from.filters, fx, fy, w, h, out, stride);
            }
            // Cerca del borde se repite el último punto.
            const line = most + 8;
            for (0..h + 7) |r| {
                const row = all + @as(usize, @intCast(std.math.clamp(py - 3 + @as(i32, @intCast(r)), 0, last[1]))) * step;
                const to = p.spare[r * line ..][0 .. w + 7];
                const left = px - 3;
                const skip: usize = @intCast(std.math.clamp(-left, 0, wide + 7));
                const end: usize = @intCast(std.math.clamp(last[0] + 1 - left, 0, wide + 7));
                @memset(to[0..skip], row[0]);
                if (end > skip) @memcpy(to[skip..end], row[@intCast(left + @as(i32, @intCast(skip)))..][0 .. end - skip]);
                @memset(to[@max(end, skip)..], row[@intCast(last[0])]);
            }
            G.move(rough, p.spare[3 * line + 3 ..].ptr, line, from.filters, fx, fy, w, h, out, stride);
        }

        fn ratio(from: usize, own: usize) i64 {
            return @intCast(((from << 14) + own / 2) / own);
        }

        fn bend(p: *P, comptime rough: bool, m: *const [6]i32, s: warps.Shear, ref: usize, plane: usize, x: usize, y: usize, w: usize, h: usize, out: [*]if (rough) i16 else T, stride: usize) void {
            const by: u1 = @intFromBool(plane > 0);
            const pic = p.refs[ref].?;
            const last = p.reach(pic, plane, false);
            var j: usize = 0;
            while (j < h) : (j += 8) {
                var i: usize = 0;
                while (i < w) : (i += 8) {
                    const sx: i64 = @intCast((x + i + 4) << by);
                    const sy: i64 = @intCast((y + j + 4) << by);
                    const far = 1 << 30;
                    const dx: i32 = @intCast(std.math.clamp((m[2] * sx + m[3] * sy + m[0]) >> by, -far, far));
                    const dy: i32 = @intCast(std.math.clamp((m[4] * sx + m[5] * sy + m[1]) >> by, -far, far));
                    G.bend(rough, pic.at(T, plane, 0, 0), pic.stride[plane], dx, dy, s, last, 8, 8, out + j * stride + i, stride);
                }
            }
        }

        /// Mezcla cerca de los bordes con lo que daría el movimiento de los vecinos.
        fn overlap(p: *P, b: *const Block, plane: usize, w: usize, h: usize) void {
            const f = p.f;
            const s: u1 = @intFromBool(plane > 0);
            const stride = p.out.stride[plane];
            const wide = blocks.wide(b.size);
            const tall = blocks.tall(b.size);
            if (b.up[0] and (if (plane > 0) blocks.chromaSize(b.size) else b.size) >= 3) {
                var many: usize = 0;
                var c = p.col;
                while (many < @min(4, blocks.wide_log[b.size]) and c < @min(f.cols, p.col + wide)) {
                    const o = f.at(p.row - 1, c | 1);
                    const step: usize = std.math.clamp(blocks.wide(o.size), 2, 16);
                    if (o.refs[0] > 0) {
                        many += 1;
                        const pw = @min(w, step * 4 >> s);
                        const ph: usize = @min(h >> 1, @as(usize, 32) >> s);
                        const x = c * 4 >> s;
                        const y = p.row * 4 >> s;
                        p.straight(false, o, 0, plane, x, y, pw, ph, &p.other, most);
                        G.fade(p.out.at(T, plane, x, y), stride, &p.other, pw, ph, true);
                    }
                    c += step;
                }
            }
            if (!b.left[0]) return;
            var many: usize = 0;
            var r = p.row;
            while (many < @min(4, blocks.tall_log[b.size]) and r < @min(f.rows, p.row + tall)) {
                const o = f.at(r | 1, p.col - 1);
                const step: usize = std.math.clamp(blocks.tall(o.size), 2, 16);
                if (o.refs[0] > 0) {
                    many += 1;
                    const pw: usize = @min(w >> 1, @as(usize, 32) >> s);
                    const ph = @min(h, step * 4 >> s);
                    const x = p.col * 4 >> s;
                    const y = r * 4 >> s;
                    p.straight(false, o, 0, plane, x, y, pw, ph, &p.other, most);
                    G.fade(p.out.at(T, plane, x, y), stride, &p.other, pw, ph, false);
                }
                r += step;
            }
        }
    };
}
