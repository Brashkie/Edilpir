//! Lo que AV1 hace con una imagen ya pintada: suavizar las junturas, quitar los reflejos de
//! los bordes, ensancharla si venía estrecha, restaurarla y ponerle grano.

const std = @import("std");
const codes = @import("codes1.zig");
const heads = @import("heads1.zig");
const blocks = @import("blocks1.zig");
const cross = @import("pixels9.zig").cross;
const Picture = @import("sheet1.zig").Picture;
const Frame = blocks.Frame;
const Block = blocks.Block;

/// Las cuentas van por franjas de 64 filas, que son 16 cuadros.
pub const band = 16;
/// Los cuadros de 4 que caben a lo ancho de la imagen más grande.
pub const most_cols = 1024 + 32;

/// Cuánto se suavizan las junturas de cada clase de bloque.
pub const Softness = struct {
    plain: [4][8][8][2]u8 = undefined,

    pub fn make(h: *const heads.Head) Softness {
        var s: Softness = undefined;
        for (&s.plain, 0..) |*a, i| for (a, 0..) |*b, part| for (b, 0..) |*c, ref| for (c, 0..) |*to, kind| {
            to.* = level(h, i, part, ref, kind, 0);
        };
        return s;
    }

    fn level(h: *const heads.Head, i: usize, part: usize, ref: usize, kind: usize, delta: i32) u8 {
        var v = std.math.clamp(delta + h.soft[i], 0, 63);
        if (h.parts and h.has[part][1 + i]) v = std.math.clamp(v + h.value[part][1 + i], 0, 63);
        if (h.soft_varies) {
            const by: u5 = @intCast(v >> 5);
            v += h.soft_refs[ref] << by;
            if (ref > 0) v += h.soft_modes[kind] << by;
            v = std.math.clamp(v, 0, 63);
        }
        return @intCast(v);
    }

    fn of(s: *const Softness, h: *const heads.Head, b: *const Block, i: usize) u8 {
        const kind: usize = @intFromBool(b.mode >= blocks.Mode.nearest and b.mode != blocks.Mode.global and b.mode != blocks.Mode.global_global);
        const ref: usize = @intCast(@max(b.refs[0], 0));
        const delta: i32 = b.soft[if (h.delta_soft_many) i else 0];
        if (delta == 0) return s.plain[i][b.part][ref][kind];
        return level(h, i, b.part, ref, kind, delta);
    }
};

/// Lo que pide cada juntura: lo que se mira a cada lado y la fuerza. Cero es que nada.
threadlocal var marks: [band][most_cols]u16 = undefined;

pub fn Clean(comptime depth: comptime_int) type {
    return struct {
        const T = if (depth == 8) u8 else u16;
        const top = (1 << depth) - 1;
        const more = depth - 8;

        // ------------------------------------------------------ junturas

        /// Suaviza las junturas de una franja: `down` son las que van tumbadas.
        pub fn soften(f: *const Frame, s: *const Softness, pic: *Picture, at: usize, comptime down: bool) void {
            const h = &f.h;
            for (0..f.planes()) |plane| {
                if (plane > 0 and h.soft[1 + plane] == 0) continue;
                mark(f, s, plane, at, down);
                const by: u1 = @intFromBool(plane > 0);
                const rows: usize = @min(band, f.rows - at * band) >> by;
                const cols = f.cols >> by;
                const stride = pic.stride[plane];
                const from = pic.at(T, plane, 0, (at * band * 4) >> by);
                if (down) {
                    for (0..rows) |r| {
                        const line = marks[r][0..cols];
                        var c: usize = 0;
                        while (c < cols) {
                            const m = line[c];
                            if (m == 0) {
                                c += 1;
                                continue;
                            }
                            const p = from + r * 4 * stride + c * 4;
                            if (c + 4 <= cols and line[c + 1] == m and line[c + 2] == m and line[c + 3] == m) {
                                one(16, true, p, stride, m, h.sharp);
                                c += 4;
                            } else if (c + 2 <= cols and line[c + 1] == m) {
                                one(8, true, p, stride, m, h.sharp);
                                c += 2;
                            } else {
                                one(4, true, p, stride, m, h.sharp);
                                c += 1;
                            }
                        }
                    }
                } else {
                    var r: usize = 0;
                    while (r < rows) : (r += 2) {
                        const both = r + 1 < rows;
                        for (0..cols) |c| {
                            const m = marks[r][c];
                            const n = if (both) marks[r + 1][c] else 0;
                            if (m | n == 0) continue;
                            const p = from + r * 4 * stride + c * 4;
                            if (m == n) {
                                one(8, false, p, stride, m, h.sharp);
                            } else {
                                if (m != 0) one(4, false, p, stride, m, h.sharp);
                                if (n != 0) one(4, false, p + 4 * stride, stride, n, h.sharp);
                            }
                        }
                    }
                }
            }
        }

        /// Mira qué junturas hay en la franja y qué pide cada una.
        fn mark(f: *const Frame, s: *const Softness, plane: usize, at: usize, comptime down: bool) void {
            const h = &f.h;
            const by: u1 = @intFromBool(plane > 0);
            const first = (at * band) >> by;
            const rows: usize = @min(band, f.rows - at * band) >> by;
            const cols = f.cols >> by;
            const i: usize = if (plane == 0) @intFromBool(down) else plane + 1;
            // Lo que se sale de la imagen no se toca.
            const seen_cols = @min(cols, ((h.width + 3) / 4 + by) >> by);
            const seen_rows = ((h.height + 3) / 4 + by) >> by;
            for (0..rows) |r| {
                const line = marks[r][0..cols];
                @memset(line, 0);
                const y = first + r;
                if (y >= seen_rows or (down and y == 0)) continue;
                const row = (y << by) | by;
                var c: usize = 0;
                while (c < seen_cols) {
                    const col = (c << by) | by;
                    const b = f.at(row, col);
                    const tx = if (plane == 0) f.tx[row * f.cols + col] else blocks.chromaTx(b);
                    const w = @as(usize, 1) << blocks.tx_wide[tx];
                    const tall = @as(usize, 1) << blocks.tx_tall[tx];
                    const end = @min(c + w, seen_cols);
                    defer c = end;
                    if (down) {
                        if (y & (tall - 1) != 0) continue;
                    } else if (c == 0) continue;
                    const size = if (plane > 0) blocks.chromaSize(b.size) else b.size;
                    if (b.skip and b.inter) {
                        if (if (down) y & (blocks.tall(size) - 1) != 0 else c & (blocks.wide(size) - 1) != 0) continue;
                    }
                    const own = s.of(h, b, i);
                    // De pie hay una; tumbada, una por cada cuadro.
                    for (c..if (down) end else c + 1) |k| {
                        const row2 = if (down) row - (@as(usize, 1) << by) else row;
                        const col2 = if (down) (k << by) | by else col - (@as(usize, 1) << by);
                        const o = f.at(row2, col2);
                        const strength = if (own != 0) own else s.of(h, o, i);
                        if (strength == 0) continue;
                        const tx2 = if (plane == 0) f.tx[row2 * f.cols + col2] else blocks.chromaTx(o);
                        const reach = if (down) @min(blocks.tx_tall[tx], blocks.tx_tall[tx2]) else @min(blocks.tx_wide[tx], blocks.tx_wide[tx2]);
                        const kind: u16 = if (reach == 0) 0 else if (plane > 0) 1 else if (reach == 1) 2 else 3;
                        line[k] = 0x100 | kind << 6 | strength;
                    }
                }
            }
        }

        fn one(comptime lanes: comptime_int, comptime down: bool, p: [*]T, stride: usize, m: u16, sharp: u32) void {
            const strength: i16 = @intCast(m & 63);
            const shift: u4 = if (sharp > 4) 2 else @intFromBool(sharp > 0);
            var limit = strength >> shift;
            if (sharp > 0) limit = @min(limit, @as(i16, @intCast(9 - sharp)));
            limit = @max(limit, 1);
            const limits = [3]i16{ (2 * (strength + 2) + limit) << more, limit << more, (strength >> 4) << more };
            switch (@as(u2, @intCast(m >> 6 & 3))) {
                inline else => |kind| edge(lanes, down, ([4]comptime_int{ 2, 3, 4, 7 })[kind], p, stride, limits),
            }
        }

        fn edge(comptime lanes: comptime_int, comptime down: bool, comptime half: comptime_int, p: [*]T, stride: usize, limits: [3]i16) void {
            @setRuntimeSafety(false);
            const V = @Vector(lanes, i16);
            const many = 2 * half;
            var s: [many]V = undefined;
            if (down) {
                inline for (0..many) |i| s[i] = @intCast(@as(@Vector(lanes, T), (p + i * stride - half * stride)[0..lanes].*));
                const last = filter(lanes, half, &s, limits) orelse return;
                inline for (0..many) |i| {
                    if (i >= last and i < many - last) (p + i * stride - half * stride)[0..lanes].* = @as(@Vector(lanes, T), @intCast(s[i]));
                }
                return;
            }
            // De lado hay que tumbarlo, y se hace de ocho en ocho o de cuatro en cuatro.
            const step = if (half == 2 or lanes == 4) 4 else 8;
            const side = if (half == 7) 8 else if (half == 2) 2 else 4;
            const chunks = 2 * side / step;
            var all: [2 * side]V = undefined;
            const from = p - side;
            inline for (0..chunks) |k| {
                var got: [lanes / step][step]@Vector(step, i16) = undefined;
                inline for (0..lanes / step) |g| {
                    var rows: [step]@Vector(step, i16) = undefined;
                    inline for (0..step) |y| rows[y] = @intCast(@as(@Vector(step, T), (from + (g * step + y) * stride + k * step)[0..step].*));
                    got[g] = cross(step, i16, rows);
                }
                inline for (0..step) |x| all[k * step + x] = if (lanes == step) got[0][x] else std.simd.join(got[0][x], got[1][x]);
            }
            inline for (0..many) |i| s[i] = all[side - half + i];
            const last = filter(lanes, half, &s, limits) orelse return;
            inline for (0..many) |i| all[side - half + i] = s[i];
            inline for (0..chunks) |k| {
                // Los más lejanos casi nunca cambian.
                const far = chunks == 4 and (k == 0 or k == 3);
                if (!far or last < 4) inline for (0..lanes / step) |g| {
                    var cols: [step]@Vector(step, i16) = undefined;
                    inline for (0..step) |x| cols[x] = std.simd.extract(all[k * step + x], g * step, step);
                    const rows = cross(step, i16, cols);
                    inline for (0..step) |y| (from + (g * step + y) * stride + k * step)[0..step].* = @as(@Vector(step, T), @intCast(rows[y]));
                };
            }
        }

        /// Dice cuál es el primero que ha cambiado, o nada si no ha cambiado ninguno.
        inline fn filter(comptime lanes: comptime_int, comptime half: comptime_int, s: *[2 * half]@Vector(lanes, i16), limits: [3]i16) ?usize {
            @setRuntimeSafety(false);
            const V = @Vector(lanes, i16);
            const M = @Vector(lanes, u16);
            const Look = struct {
                inline fn far(a: V, b: V) V {
                    return @max(a, b) - @min(a, b);
                }
                inline fn yes(b: @Vector(lanes, bool)) M {
                    return @select(u16, b, @as(M, @splat(0xFFFF)), @as(M, @splat(0)));
                }
            };
            const far = Look.far;
            const yes = Look.yes;
            const p0 = s[half - 1];
            const p1 = s[half - 2];
            const q0 = s[half];
            const q1 = s[half + 1];
            const near = @max(far(p1, p0), far(q1, q0));
            var worst = near;
            if (half >= 3) worst = @max(worst, far(s[half - 3], p1), far(s[half + 2], q1));
            if (half >= 4) worst = @max(worst, far(s[half - 4], s[half - 3]), far(s[half + 3], s[half + 2]));
            const jump = far(p0, q0) * @as(V, @splat(2)) + (far(p1, q1) >> @splat(1));
            const on = yes(worst <= @as(V, @splat(limits[1]))) & yes(jump <= @as(V, @splat(limits[0])));
            if (@reduce(.Or, on) == 0) return null;

            const old = s.*;
            var flat: M = @splat(0);
            if (half >= 3) {
                var bump = @max(near, far(s[half - 3], p0), far(s[half + 2], q0));
                if (half >= 4) bump = @max(bump, far(s[half - 4], p0), far(s[half + 3], q0));
                flat = yes(bump <= @as(V, @splat(1 << more))) & on;
            }
            const rough = on & ~flat;
            if (@reduce(.Or, rough) != 0) {
                const low: V = @splat(-(1 << (depth - 1)));
                const high: V = @splat((1 << (depth - 1)) - 1);
                const Hold = struct {
                    inline fn hold(x: V) V {
                        return @min(@max(x, @as(V, @splat(-(1 << (depth - 1))))), @as(V, @splat((1 << (depth - 1)) - 1)));
                    }
                };
                const hold = Hold.hold;
                const busy = yes(near > @as(V, @splat(limits[2])));
                const a: V = @bitCast(@as(M, @bitCast(hold(p1 - q1))) & busy);
                const by = hold(a + (q0 - p0) * @as(V, @splat(3)));
                const f1 = @min(by + @as(V, @splat(4)), high) >> @splat(3);
                const f2 = @min(by + @as(V, @splat(3)), high) >> @splat(3);
                const f3: V = @bitCast(@as(M, @bitCast((f1 + @as(V, @splat(1))) >> @splat(1))) & ~busy);
                _ = low;
                put(lanes, &s[half], q0 - f1, rough);
                put(lanes, &s[half - 1], p0 + f2, rough);
                put(lanes, &s[half + 1], q1 - f3, rough);
                put(lanes, &s[half - 2], p1 + f3, rough);
            }
            if (half < 3) return 0;
            var wide: M = @splat(0);
            if (half == 7) {
                var bump: V = @splat(0);
                inline for (0..3) |i| bump = @max(bump, far(old[i], p0), far(old[13 - i], q0));
                wide = yes(bump <= @as(V, @splat(1 << more))) & flat;
            }
            const some = flat & ~wide;
            if (@reduce(.Or, some) != 0) {
                const n = if (half == 3) 2 else 3;
                spread(lanes, half, n, 3, half == 3, &old, s, some);
            }
            if (half == 7) {
                if (@reduce(.Or, wide) == 0) return 4;
                spread(lanes, 7, 6, 4, true, &old, s, wide);
            }
            return if (half == 7) 1 else 0;
        }

        inline fn put(comptime lanes: comptime_int, to: *@Vector(lanes, i16), v: @Vector(lanes, i16), which: @Vector(lanes, u16)) void {
            const V = @Vector(lanes, i16);
            const x = @min(@max(v, @as(V, @splat(0))), @as(V, @splat(top)));
            to.* = @select(i16, which != @as(@Vector(lanes, u16), @splat(0)), x, to.*);
        }

        /// La media de los de alrededor, en la que los del medio cuentan doble.
        inline fn spread(comptime lanes: comptime_int, comptime half: comptime_int, comptime n: comptime_int, comptime log: comptime_int, comptime double: bool, old: *const [2 * half]@Vector(lanes, i16), s: *[2 * half]@Vector(lanes, i16), which: @Vector(lanes, u16)) void {
            const V = @Vector(lanes, i16);
            const Look = struct {
                inline fn get(v: *const [2 * half]V, comptime i: comptime_int) V {
                    return v[std.math.clamp(i, -(n + 1), n) + half];
                }
            };
            var sum: V = @splat(1 << (log - 1));
            inline for (0..2 * n + 1) |j| sum += Look.get(old, @as(comptime_int, j) - 2 * n);
            inline for (0..2 * n) |k| {
                const i: comptime_int = @as(comptime_int, k) - n;
                var t = sum + old[i + half];
                if (double) t += Look.get(old, i - 1) + Look.get(old, i + 1);
                s[i + half] = @select(i16, which != @as(@Vector(lanes, u16), @splat(0)), t >> @splat(log), s[i + half]);
                sum += Look.get(old, i + 1 + n) - Look.get(old, i - n);
            }
        }

        // ------------------------------------------- reflejos de los bordes

        const wide_room = 64 + 16;
        const Room = [(64 + 4) * wide_room]i16;
        /// Lo que hay fuera de la imagen: ni es el mayor ni es el menor, y queda lejísimos.
        const nothing = std.math.minInt(i16);

        /// Quita los reflejos de una franja. Lee de `from` y escribe en `to`.
        pub fn dering(f: *const Frame, from: *const Picture, to: *Picture, at: usize) void {
            const h = &f.h;
            const rows: usize = @min(band, f.rows - at * band);
            for (0..f.planes()) |plane| {
                const by: u1 = @intFromBool(plane > 0);
                const w = (f.cols * 4) >> by;
                for (0..(rows * 4) >> by) |y| {
                    const line = ((at * band * 4) >> by) + y;
                    @memcpy(to.at(T, plane, 0, line)[0..w], from.at(T, plane, 0, line)[0..w]);
                }
            }
            var col: usize = 0;
            while (col < f.cols) : (col += band) {
                const which = f.cdef[at * f.cdef_cols + (col >> 4)];
                if (which < 0) continue;
                const force = h.cdef[@intCast(which)];
                if (@as(u32, @bitCast(force)) == 0) continue;
                const cols: usize = @min(band, f.cols - col);
                var ways: [8][8]u8 = undefined;
                var jumps: [8][8]u32 = undefined;
                var some = false;
                var r: usize = 0;
                while (r < rows) : (r += 2) {
                    var c: usize = 0;
                    while (c < cols) : (c += 2) {
                        const row = at * band + r;
                        const x = col + c;
                        const still = f.at(row, x).skip and f.at(row, x + 1).skip and f.at(row + 1, x).skip and f.at(row + 1, x + 1).skip;
                        ways[r >> 1][c >> 1] = 255;
                        if (still) continue;
                        some = true;
                        ways[r >> 1][c >> 1] = 0;
                        if (force[0] | force[2] != 0) {
                            const found = direction(from.at(T, 0, x * 4, row * 4), from.stride[0]);
                            ways[r >> 1][c >> 1] = @intCast(found[0]);
                            jumps[r >> 1][c >> 1] = found[1];
                        }
                    }
                }
                if (!some) continue;
                for (0..f.planes()) |plane| {
                    const by: u2 = @intFromBool(plane > 0);
                    const strong: i16 = @intCast(force[by * 2]);
                    const weak: i16 = @intCast(force[by * 2 + 1]);
                    if (strong | weak == 0) continue;
                    const s: u1 = @intCast(by);
                    var room: Room align(32) = undefined;
                    take(f, from, plane, col, at * band, cols, rows, &room);
                    const damping = h.damping + more - by;
                    for (0..rows >> 1) |j| for (0..cols >> 1) |i| {
                        const way = ways[j][i];
                        if (way == 255) continue;
                        var first = strong << more;
                        if (plane == 0 and strong != 0) {
                            const jump = jumps[j][i];
                            const by_jump: i16 = if (jump >> 6 != 0) @min(31 - @as(i16, @clz(jump >> 6)), 12) else 0;
                            first = if (jump != 0) (first * (4 + by_jump) + 8) >> 4 else 0;
                        }
                        if (first == 0 and weak == 0) continue;
                        const x = (col * 4 + i * 8) >> s;
                        const y = (at * band * 4 + j * 8) >> s;
                        const n = @as(usize, 8) >> s;
                        const src = room[(j * n + 2) * wide_room + i * n + 2 ..].ptr;
                        const out = to.at(T, plane, x, y);
                        const turned: usize = if (strong == 0) 0 else way;
                        const taps = [2]i16{ if (first >> more & 1 == 1) 3 else 4, if (first >> more & 1 == 1) 3 else 2 };
                        const strengths = [2]i16{ first, weak << more };
                        if (s == 0) rub(8, src, out, to.stride[plane], turned, taps, strengths, damping) else rub(4, src, out, to.stride[plane], turned, taps, strengths, damping);
                    };
                }
            }
        }

        /// Copia un cuadro de 64 con dos puntos más por cada lado.
        fn take(f: *const Frame, from: *const Picture, plane: usize, col: usize, row: usize, cols: usize, rows: usize, room: *Room) void {
            @setRuntimeSafety(false);
            const by: u1 = @intFromBool(plane > 0);
            const w = (cols * 4) >> by;
            const h = (rows * 4) >> by;
            const left = col > 0;
            const right = col + cols < f.cols;
            const x = (col * 4) >> by;
            const y = (row * 4) >> by;
            for (0..h + 4) |k| {
                const line = room[k * wide_room ..][0 .. w + 4];
                if ((k < 2 and row == 0) or (k >= h + 2 and row + rows >= f.rows)) {
                    @memset(line, nothing);
                    continue;
                }
                const p = from.at(T, plane, x, y + k) - 2 * from.stride[plane];
                for (line[2..][0..w], p[0..w]) |*to, v| to.* = @intCast(v);
                for (0..2) |i| {
                    line[i] = if (left) @intCast((p - 2)[i]) else nothing;
                    line[w + 2 + i] = if (right) @intCast(p[w + i]) else nothing;
                }
            }
        }

        inline fn rub(comptime n: comptime_int, src: [*]const i16, out: [*]T, stride: usize, way: usize, taps: [2]i16, strengths: [2]i16, damping: i32) void {
            @setRuntimeSafety(false);
            const V = @Vector(8, i16);
            const N = @Vector(8, u16);
            const shifts = [2]u4{ calm(damping, strengths[0]), calm(damping, strengths[1]) };
            const Look = struct {
                inline fn get(p: [*]const i16) V {
                    if (n == 8) return p[0..8].*;
                    return std.simd.join(@as(@Vector(4, i16), p[0..4].*), @as(@Vector(4, i16), (p + wide_room)[0..4].*));
                }
                inline fn pull(diff: V, strength: i16, shift: u4) V {
                    const far: N = @abs(diff);
                    const least = @as(N, @splat(@as(u16, @intCast(strength)))) -| (far >> @splat(shift));
                    const m: V = @intCast(@min(far, least));
                    const sign = diff >> @splat(15);
                    return (m ^ sign) - sign;
                }
            };
            var steps: [6]isize = undefined;
            for (0..2) |k| {
                for ([3]usize{ way, (way + 2) & 7, (way + 6) & 7 }, 0..) |d, i| {
                    const s = codes.cdef_directions[d][k];
                    steps[k * 3 + i] = @as(isize, s[0]) * wide_room + s[1];
                }
            }
            const rows = if (n == 8) 8 else 2;
            for (0..rows) |y| {
                const p = src + y * wide_room * (if (n == 8) 1 else 2);
                const x = Look.get(p);
                var sum: V = @splat(0);
                var high = x;
                var low: N = @bitCast(x);
                inline for (0..2) |k| inline for (0..3) |i| {
                    const strength = strengths[if (i == 0) 0 else 1];
                    if (strength != 0) {
                        const weight: i16 = if (i == 0) taps[k] else 2 - k;
                        inline for (.{ steps[k * 3 + i], -steps[k * 3 + i] }) |s| {
                            const v = Look.get(p + @as(usize, @bitCast(s)));
                            sum += Look.pull(v -% x, strength, shifts[if (i == 0) 0 else 1]) * @as(V, @splat(weight));
                            high = @max(high, v);
                            low = @min(low, @as(N, @bitCast(v)));
                        }
                    }
                };
                const by = (@as(V, @splat(8)) + sum + (sum >> @splat(15))) >> @splat(4);
                const v: @Vector(8, T) = @intCast(@max(@min(x + by, high), @as(V, @bitCast(low))));
                if (n == 8) {
                    out[y * stride ..][0..8].* = v;
                } else {
                    out[2 * y * stride ..][0..4].* = std.simd.extract(v, 0, 4);
                    out[(2 * y + 1) * stride ..][0..4].* = std.simd.extract(v, 4, 4);
                }
            }
        }

        fn calm(damping: i32, strength: i16) u4 {
            if (strength == 0) return 0;
            return @intCast(@max(0, damping - (15 - @as(i32, @clz(strength)))));
        }

        /// Hacia dónde van las líneas de un cuadro de 8, y cuánto se nota.
        fn direction(p: [*]const T, stride: usize) [2]u32 {
            @setRuntimeSafety(false);
            const V = @Vector(8, i16);
            const H = @Vector(4, i16);
            var a: [6][24]i16 = @splat(@splat(0));
            var down: V = @splat(0);
            var cost: [8]u32 = @splat(0);
            for (0..8) |i| {
                const raw: @Vector(8, T) = p[i * stride ..][0..8].*;
                const x = @as(V, @intCast(raw >> @splat(more))) - @as(V, @splat(128));
                const back = std.simd.reverseOrder(x);
                const pairs: H = std.simd.deinterlace(2, x)[0] + std.simd.deinterlace(2, x)[1];
                const back_pairs = std.simd.reverseOrder(pairs);
                const Look = struct {
                    inline fn add(comptime n: comptime_int, to: []i16, v: @Vector(n, i16)) void {
                        to[0..n].* = @as(@Vector(n, i16), to[0..n].*) + v;
                    }
                };
                Look.add(8, a[0][i..], x);
                Look.add(4, a[1][i..], pairs);
                Look.add(4, a[2][i..], back_pairs);
                Look.add(8, a[3][i..], back);
                Look.add(8, a[4][3 - i / 2 ..], x);
                Look.add(8, a[5][i / 2 ..], x);
                down += x;
                const across: i32 = @reduce(.Add, x);
                cost[2] += @intCast(across * across);
            }
            for (@as([8]i16, down)) |v| cost[6] += @intCast(@as(i32, v) * v);
            cost[2] *= 105;
            cost[6] *= 105;
            const Look = struct {
                inline fn square(v: i16) u32 {
                    return @intCast(@as(i32, v) * v);
                }
            };
            const square = Look.square;
            for ([2]usize{ 0, 4 }, [2]usize{ 0, 3 }) |to, k| {
                for (0..7) |i| cost[to] += (square(a[k][i]) + square(a[k][14 - i])) * codes.div_table[i + 1];
                cost[to] += square(a[k][7]) * 105;
            }
            for ([4]usize{ 1, 3, 5, 7 }, [4]usize{ 1, 2, 4, 5 }) |to, k| {
                for (0..5) |j| cost[to] += square(a[k][3 + j]);
                cost[to] *= 105;
                for (0..3) |j| cost[to] += (square(a[k][j]) + square(a[k][10 - j])) * codes.div_table[2 * j + 2];
            }
            var best: u32 = 0;
            for (cost, 0..) |v, i| if (v > cost[best]) {
                best = @intCast(i);
            };
            return .{ best, (cost[best] - cost[(best + 4) & 7]) >> 10 };
        }

        // ------------------------------------------------------- ensanchar

        /// Ensancha las filas de una franja, cuando la imagen se guardó más estrecha.
        pub fn stretch(f: *const Frame, from: *const Picture, to: *Picture, at: usize) void {
            for (0..f.planes()) |plane| {
                const by: u5 = @intFromBool(plane > 0);
                const w: i32 = @intCast((f.h.width + by) >> by);
                const wide: i32 = @intCast((f.h.wide + by) >> by);
                const h = (f.h.height + by) >> by;
                const step = @divTrunc((w << 14) + @divTrunc(wide, 2), wide);
                const err = wide * step - (w << 14);
                const start = (@divTrunc(-((wide - w) << 13) + @divTrunc(wide, 2), wide) + 128 - @divTrunc(err, 2)) & 16383;
                const last: i32 = @intCast(((f.cols * 4) >> by) - 1);
                const first = (at * band * 4) >> by;
                for (first..@min(h, first + (@as(usize, band * 4) >> by))) |y| {
                    const p = from.at(T, plane, 0, y);
                    for (to.at(T, plane, 0, y)[0..@intCast(wide)], 0..) |*o, x| {
                        const s = start + @as(i32, @intCast(x)) * step - (1 << 14);
                        const k = &codes.upscale_filter[@intCast((s & 16383) >> 8)];
                        var sum: i32 = 64;
                        for (k, 0..) |t, i| sum += t * @as(i32, p[@intCast(std.math.clamp((s >> 14) + @as(i32, @intCast(i)) - 3, 0, last))]);
                        o.* = @intCast(std.math.clamp(sum >> 7, 0, top));
                    }
                }
            }
        }

        // ------------------------------------------------------- restaurar

        const line_room = 512;
        /// Los puntos de un trozo, con tres más por cada lado.
        const Lines = [64 + 6][line_room]i16;

        /// Restaura una franja, que va ocho filas por encima de las otras. `raw` es la imagen
        /// antes de quitarle los reflejos.
        pub fn restore(f: *const Frame, raw: *const Picture, from: *const Picture, to: *Picture, at: usize) void {
            for (0..f.planes()) |plane| {
                const by: u5 = @intFromBool(plane > 0);
                const width = (f.h.wide + by) >> by;
                const height = (f.h.height + by) >> by;
                const tall = @as(usize, 64) >> by;
                const lift = @as(usize, 8) >> by;
                const y0 = (at * tall) -| lift;
                const y1 = @min(at * tall + tall - lift, height);
                if (y0 >= y1) continue;
                for (y0..y1) |y| @memcpy(to.at(T, plane, 0, y)[0..width], from.at(T, plane, 0, y)[0..width]);
                if (f.h.restore[plane] == .none) continue;
                const unit = @as(usize, 1) << f.h.unit[plane];
                const cols = f.unit_cols[plane];
                const row = @min(f.unit_rows[plane] - 1, (y0 + (if (at == 0) 0 else lift)) / unit);
                for (0..cols) |c| {
                    const u = &f.units[plane][row * cols + c];
                    if (u.kind == .none) continue;
                    var x = c * unit;
                    const end = if (c + 1 == cols) width else x + unit;
                    while (x < end) {
                        const w: usize = @min(end - x, 256);
                        var lines: Lines align(32) = undefined;
                        gather(raw, from, plane, x, y0, w, y1 - y0, at * tall + tall - lift, width, height, &lines);
                        const out = to.at(T, plane, x, y0);
                        const stride = to.stride[plane];
                        if (u.kind == .wiener) wiener(&lines, u.taps, w, y1 - y0, out, stride) else guided(&lines, u, w, y1 - y0, out, stride);
                        x += w;
                    }
                }
            }
        }

        fn gather(raw: *const Picture, from: *const Picture, plane: usize, x: usize, y: usize, w: usize, h: usize, limit: usize, width: usize, height: usize, lines: *Lines) void {
            @setRuntimeSafety(false);
            for (0..h + 6) |k| {
                const line = lines[k][0 .. w + 6];
                var p: [*]const T = undefined;
                if (y + k < 3) {
                    p = from.at(T, plane, 0, 0);
                } else {
                    const own = @min(y + k - 3, height - 1);
                    p = if (own < y) raw.at(T, plane, 0, @max(own, y - 2)) else if (own >= limit) raw.at(T, plane, 0, @min(own, limit + 1)) else from.at(T, plane, 0, own);
                }
                const n = @min(w + 3, width - x);
                for (line[3..][0..n], p[x..][0..n]) |*to, v| to.* = @intCast(v);
                if (n < w + 3) @memset(line[3 + n ..], line[2 + n]);
                for (line[0..3], 0..) |*to, i| to.* = @intCast(p[(x + i) -| 3]);
                // Se calcula de ocho en ocho, así que algo se mira de más allá.
                lines[k][w + 6 ..][0..32].* = @splat(0);
            }
        }

        fn wiener(lines: *const Lines, taps: [2][3]i8, w: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const V = @Vector(8, i32);
            const S = @Vector(8, i16);
            var mid: Lines align(32) = undefined;
            const Look = struct {
                inline fn sum(p: [7]S, k: [3]i8) V {
                    const middle = 128 - 2 * (@as(i32, k[0]) + k[1] + k[2]);
                    var s = @as(V, p[3]) * @as(V, @splat(middle));
                    inline for (0..3) |i| s += @as(V, @as(V, p[i]) + p[6 - i]) * @as(V, @splat(k[i]));
                    return s;
                }
            };
            const low = -(1 << (depth + 3));
            const high = (1 << (depth + 5)) - 1 + low;
            for (0..h + 6) |y| {
                const p: [*]const i16 = &lines[y];
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    var v: [7]S = undefined;
                    inline for (0..7) |i| v[i] = p[x + i ..][0..8].*;
                    const s = (Look.sum(v, taps[1]) + @as(V, @splat(4))) >> @splat(3);
                    mid[y][x..][0..8].* = @as(S, @intCast(@min(@max(s, @as(V, @splat(low))), @as(V, @splat(high)))));
                }
            }
            for (0..h) |y| {
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    var v: [7]S = undefined;
                    inline for (0..7) |i| v[i] = mid[y + i][x..][0..8].*;
                    const s = (Look.sum(v, taps[0]) + @as(V, @splat(1024))) >> @splat(11);
                    const o: @Vector(8, T) = @intCast(@min(@max(s, @as(V, @splat(0))), @as(V, @splat(top))));
                    store(out + y * stride + x, o, w - x);
                }
            }
        }

        /// Escribe ocho, o los que queden: lo de más allá es de otro.
        inline fn store(p: [*]T, v: @Vector(8, T), left: usize) void {
            if (left >= 8) {
                p[0..8].* = v;
            } else {
                const all: [8]T = v;
                @memcpy(p[0..left], all[0..left]);
            }
        }

        const ratios = blk: {
            @setEvalBranchQuota(2000);
            var t: [256]u16 = undefined;
            for (&t, 0..) |*v, z| v.* = if (z == 255) 256 else if (z == 0) 1 else ((z << 8) + z / 2) / (z + 1);
            break :blk t;
        };

        fn guided(lines: *const Lines, u: *const blocks.Unit, w: usize, h: usize, out: [*]T, stride: usize) void {
            @setRuntimeSafety(false);
            const V = @Vector(8, i32);
            const set = codes.sgr_params[u.set];
            var flat: [2][64][line_room / 2 + 8]i32 align(32) = undefined;
            if (set[0] != 0) box(2, lines, set[1], w, h, &flat[0]);
            if (set[2] != 0) box(1, lines, set[3], w, h, &flat[1]);
            const w0: V = @splat(if (set[0] != 0) u.x[0] else 0);
            const w2: V = @splat(if (set[2] != 0) 128 - @as(i32, u.x[0]) - u.x[1] else 0);
            for (0..h) |y| {
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    const p = @as(V, @as(@Vector(8, i16), lines[y + 3][x + 3 ..][0..8].*)) << @splat(4);
                    // Los tres pesos suman 128, así que basta con lo que se aparta.
                    var v = (p << @splat(7)) + @as(V, @splat(1024));
                    if (set[0] != 0) v += w0 * (@as(V, flat[0][y][x..][0..8].*) - p);
                    if (set[2] != 0) v += w2 * (@as(V, flat[1][y][x..][0..8].*) - p);
                    const o: @Vector(8, T) = @intCast(@min(@max(v >> @splat(11), @as(V, @splat(0))), @as(V, @splat(top))));
                    store(out + y * stride + x, o, w - x);
                }
            }
        }

        fn box(comptime r: comptime_int, lines: *const Lines, eps: anytype, wide: usize, h: usize, out: *[64][line_room / 2 + 8]i32) void {
            @setRuntimeSafety(false);
            const w = std.mem.alignForward(usize, wide, 8);
            const V = @Vector(8, u32);
            const side = 2 * r + 1;
            const n = side * side;
            const n2e: u32 = n * n * @as(u32, @intCast(eps));
            const s: u32 = ((1 << 20) + n2e / 2) / n2e;
            const over: u32 = ((1 << 12) + n / 2) / n;
            const Row = [line_room / 2 + 16]i32;
            var as: [66]Row align(32) = undefined;
            var bs: [66]Row align(32) = undefined;
            const all = w + 14;
            // Con el lado grande solo hacen falta las filas alternas.
            var y: usize = 0;
            while (y < h + 2) : (y += if (r == 2) 2 else 1) {
                var tall: [line_room]u32 align(32) = undefined;
                var tall2: [line_room]u32 align(32) = undefined;
                var x: usize = 0;
                while (x < all) : (x += 8) {
                    var one_: V = @splat(0);
                    var two: V = @splat(0);
                    inline for (0..side) |k| {
                        const v: @Vector(8, u16) = @bitCast(@as(@Vector(8, i16), lines[y + 2 - r + k][x..][0..8].*));
                        one_ += v;
                        two += @as(V, v) * @as(V, v);
                    }
                    tall[x..][0..8].* = one_;
                    tall2[x..][0..8].* = two;
                }
                x = 0;
                while (x < w + 2) : (x += 8) {
                    var b: V = @splat(0);
                    var a: V = @splat(0);
                    inline for (0..side) |k| {
                        b += @as(V, tall[x + 2 - r + k ..][0..8].*);
                        a += @as(V, tall2[x + 2 - r + k ..][0..8].*);
                    }
                    if (more > 0) a = (a + @as(V, @splat(1 << (2 * more) >> 1))) >> @splat(2 * more);
                    const d = if (more > 0) (b + @as(V, @splat(1 << more >> 1))) >> @splat(more) else b;
                    const p = a * @as(V, @splat(n)) -| d * d;
                    const z: [8]u32 = @min((p *% @as(V, @splat(s)) +% @as(V, @splat(1 << 19))) >> @splat(20), @as(V, @splat(255)));
                    var ratio: [8]u32 = undefined;
                    inline for (&ratio, z) |*to, v| to.* = ratios[v];
                    const a2: V = ratio;
                    const b2 = (@as(V, @splat(256)) - a2) * b * @as(V, @splat(over));
                    as[y][x..][0..8].* = @as(@Vector(8, i32), @intCast(a2));
                    bs[y][x..][0..8].* = @as(@Vector(8, i32), @intCast((b2 + @as(V, @splat(1 << 11))) >> @splat(12)));
                }
            }
            const I = @Vector(8, i32);
            for (0..h) |i| {
                var x: usize = 0;
                while (x < w) : (x += 8) {
                    const p: I = @as(@Vector(8, i16), lines[i + 3][x + 3 ..][0..8].*);
                    var sums: [2]I = undefined;
                    inline for (.{ &as, &bs }, 0..) |t, k| {
                        const Look = struct {
                            inline fn get(row: *const Row, at: usize) I {
                                return row[at..][0..8].*;
                            }
                        };
                        const get = Look.get;
                        if (r == 2) {
                            if (i & 1 == 1) {
                                const m = &t[i + 1];
                                sums[k] = get(m, x + 1) * @as(I, @splat(6)) + (get(m, x) + get(m, x + 2)) * @as(I, @splat(5));
                            } else {
                                const c = &t[i];
                                const d = &t[i + 2];
                                sums[k] = (get(c, x + 1) + get(d, x + 1)) * @as(I, @splat(6)) + (get(c, x) + get(c, x + 2) + get(d, x) + get(d, x + 2)) * @as(I, @splat(5));
                            }
                        } else {
                            const c = &t[i];
                            const m = &t[i + 1];
                            const d = &t[i + 2];
                            const near = get(m, x) + get(m, x + 1) + get(m, x + 2) + get(c, x + 1) + get(d, x + 1);
                            const far = get(c, x) + get(c, x + 2) + get(d, x) + get(d, x + 2);
                            sums[k] = (near << @splat(2)) + far * @as(I, @splat(3));
                        }
                    }
                    const by: u5 = if (r == 2 and i & 1 == 1) 8 else 9;
                    const v = sums[0] * p + sums[1] + @as(I, @splat(@as(i32, 1) << (by - 1)));
                    out[i][x..][0..8].* = v >> @splat(by);
                }
            }
        }
    };
}

// ----------------------------------------------------------------- grano

/// El grano de una imagen: un trozo de ruido por plano y cuánto se nota según lo claro que es
/// cada punto.
pub const Grain = struct {
    g: heads.Grain,
    deep: u5,
    noise: [3][73][82]i16 = undefined,
    curve: [3][257]i32 = undefined,

    const Dice = struct {
        r: u32,
        fn next(d: *Dice, n: u5) u32 {
            const bit = (d.r ^ d.r >> 1 ^ d.r >> 3 ^ d.r >> 12) & 1;
            d.r = d.r >> 1 | bit << 15;
            return d.r >> (16 - n) & ((@as(u32, 1) << n) - 1);
        }
    };

    fn round(v: i32, by: u5) i32 {
        return if (by == 0) v else (v + (@as(i32, 1) << (by - 1))) >> by;
    }

    fn on(s: *const Grain, plane: usize) bool {
        return s.g.many[plane] > 0 or (plane > 0 and s.g.from_luma);
    }

    pub fn make(g: *const heads.Grain, deep: u5, planes: usize) Grain {
        var s: Grain = .{ .g = g.*, .deep = deep };
        const low = -(@as(i32, 128) << (deep - 8));
        const high = -low - 1;
        const n: isize = @intCast(g.lag);
        for (0..planes) |plane| {
            const w: usize = if (plane > 0) 44 else 82;
            const h: usize = if (plane > 0) 38 else 73;
            const noise = &s.noise[plane];
            var dice: Dice = .{ .r = g.seed ^ ([3]u32{ 0, 0xb524, 0x49d8 })[plane] };
            for (noise[0..h]) |*row| for (row[0..w]) |*v| {
                v.* = if (s.on(plane)) @intCast(round(codes.gaussian_sequence[dice.next(11)], 12 - deep + g.scale_shift)) else 0;
            };
            if (s.on(plane)) for (3..h) |y| for (3..w - 3) |x| {
                var sum: i32 = 0;
                var at: usize = 0;
                var r = -n;
                while (r <= 0) : (r += 1) {
                    var c = -n;
                    while (c <= n and (r < 0 or c < 0)) : (c += 1) {
                        sum += g.near[plane][at] * noise[@intCast(@as(isize, @intCast(y)) + r)][@intCast(@as(isize, @intCast(x)) + c)];
                        at += 1;
                    }
                }
                if (plane > 0 and g.many[0] > 0) {
                    const lx = (x - 3) * 2 + 3;
                    const ly = (y - 3) * 2 + 3;
                    const light = &s.noise[0];
                    const all = @as(i32, light[ly][lx]) + light[ly][lx + 1] + light[ly + 1][lx] + light[ly + 1][lx + 1];
                    sum += round(all, 2) * g.near[plane][at];
                }
                noise[y][x] = @intCast(std.math.clamp(noise[y][x] + round(sum, g.near_shift), low, high));
            };
            s.bend(plane);
        }
        return s;
    }

    fn bend(s: *Grain, plane: usize) void {
        const from = if (s.g.from_luma) 0 else plane;
        const points = s.g.points[from][0..s.g.many[from]];
        const curve = &s.curve[plane];
        @memset(curve, 0);
        if (points.len == 0) return;
        @memset(curve[0..points[0][0]], points[0][1]);
        for (points[0 .. points.len - 1], points[1..]) |p, q| {
            const dx = @as(i32, q[0]) - p[0];
            if (dx <= 0) continue;
            const slope = (@as(i32, q[1]) - p[1]) * @divTrunc(65536 + (dx >> 1), dx);
            for (0..@intCast(dx)) |x| curve[p[0] + x] = p[1] + ((@as(i32, @intCast(x)) * slope + 32768) >> 16);
        }
        const last = points[points.len - 1];
        @memset(curve[last[0]..], last[1]);
    }

    fn amount(s: *const Grain, comptime depth: comptime_int, plane: usize, v: i32) i32 {
        const c = &s.curve[plane];
        if (depth == 8) return c[@intCast(v)];
        const x: usize = @intCast(v >> (depth - 8));
        const rest = v & ((1 << (depth - 8)) - 1);
        return c[x] + round((c[x + 1] - c[x]) * rest, depth - 8);
    }

    /// Lo que toca a cada columna de una franja de 32 filas.
    fn offsets(s: *const Grain, line: usize, w: usize, out: *[most_cols / 8 + 1]u8) void {
        var dice: Dice = .{ .r = s.g.seed };
        dice.r ^= @as(u32, @intCast((line * 37 + 178) & 255)) << 8;
        dice.r ^= @intCast((line * 173 + 105) & 255);
        for (out[0 .. (w + 31) / 32]) |*v| v.* = @intCast(dice.next(8));
    }

    /// Pone el grano a una franja de 32 filas.
    pub fn add(s: *const Grain, comptime depth: comptime_int, from: *const Picture, to: *Picture, planes: usize, identity: bool, line: usize) void {
        const T = if (depth == 8) u8 else u16;
        const g = &s.g;
        const w = from.width;
        const low: i32 = -(128 << (depth - 8));
        const high = -low - 1;
        const Mix = struct {
            const thin: [1][2]i32 = .{.{ 23, 22 }};
            const thick: [2][2]i32 = .{ .{ 27, 17 }, .{ 17, 27 } };
        };
        var here: [most_cols / 8 + 1]u8 = undefined;
        var over: [most_cols / 8 + 1]u8 = undefined;
        s.offsets(line, w, &here);
        if (line > 0) s.offsets(line - 1, w, &over);
        for (0..planes) |plane| {
            const by: u5 = @intFromBool(plane > 0);
            const own_w = (w + by) >> by;
            const size = @as(usize, 32) >> by;
            const y0 = line * size;
            const y1 = @min(y0 + size, (from.height + by) >> by);
            const overlap = @as(usize, 2) >> by;
            const mix: []const [2]i32 = if (plane > 0) &Mix.thin else &Mix.thick;
            const least: i32 = if (g.clip) 16 << (depth - 8) else 0;
            const most: i32 = if (!g.clip) (1 << depth) - 1 else if (plane == 0 or identity) 235 << (depth - 8) else 240 << (depth - 8);
            for (y0..y1) |y| {
                const src = from.at(T, plane, 0, y);
                const out = to.at(T, plane, 0, y);
                if (!s.on(plane)) {
                    @memcpy(out[0..own_w], src[0..own_w]);
                    continue;
                }
                var row: [most_cols * 4]i32 = undefined;
                const i = y - y0;
                s.strip(plane, &here, i, own_w, overlap, mix, low, high, &row);
                if (i < overlap and line > 0 and g.overlap) {
                    var old: [most_cols * 4]i32 = undefined;
                    s.strip(plane, &over, i + size, own_w, overlap, mix, low, high, &old);
                    for (row[0..own_w], old[0..own_w]) |*v, o| v.* = std.math.clamp(round(o * mix[i][0] + v.* * mix[i][1], 5), low, high);
                }
                const light = from.at(T, 0, 0, @min(y << by, from.height - 1));
                for (out[0..own_w], src[0..own_w], row[0..own_w], 0..) |*o, v, n, x| {
                    var key: i32 = v;
                    if (plane > 0) {
                        const l = (@as(i32, light[2 * x]) + light[@min(2 * x + 1, w - 1)] + 1) >> 1;
                        key = if (g.from_luma) l else std.math.clamp(((l * (g.luma_mult[plane] - 128) + key * (g.mult[plane] - 128)) >> 6) + ((g.offset[plane] - 256) << (depth - 8)), 0, (1 << depth) - 1);
                    }
                    o.* = @intCast(std.math.clamp(v + round(s.amount(depth, plane, key) * n, g.shift), least, most));
                }
            }
        }
    }

    /// Una fila de ruido, juntando un cuadro con otro.
    fn strip(s: *const Grain, plane: usize, picks: []const u8, i: usize, w: usize, overlap: usize, mix: []const [2]i32, low: i32, high: i32, row: *[most_cols * 4]i32) void {
        const by: u5 = @intFromBool(plane > 0);
        const size = @as(usize, 32) >> by;
        const Look = struct {
            fn start(k: usize, half: bool) usize {
                return if (half) 6 + k else 9 + k * 2;
            }
        };
        var x: usize = 0;
        while (x < w) : (x += size) {
            const pick = picks[x / size];
            const line = &s.noise[plane][Look.start(pick & 15, plane > 0) + i];
            const at = Look.start(pick >> 4, plane > 0);
            const n = @min(size, w - x);
            for (row[x..][0..n], line[at..][0..n]) |*to, v| to.* = v;
            if (x == 0 or !s.g.overlap) continue;
            const before = picks[x / size - 1];
            const old = s.noise[plane][Look.start(before & 15, plane > 0) + i][Look.start(before >> 4, plane > 0) + size ..];
            for (0..@min(overlap, n)) |j| {
                row[x + j] = std.math.clamp(round(old[j] * mix[j][0] + row[x + j] * mix[j][1], 5), low, high);
            }
        }
    }
};
