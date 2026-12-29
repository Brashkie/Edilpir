//! Compresión DEFLATE, con los filtros de PNG. Trabaja con datos propios, así que
//! no comprueba los índices.

const std = @import("std");

inline fn difference(kind: u8, x: u8, a: u8, b: u8, c: u8) u8 {
    return x -% switch (kind) {
        1 => a,
        2 => b,
        4 => paeth(a, b, c),
        else => 0,
    };
}

pub inline fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const da = @abs(p - a);
    const db = @abs(p - b);
    const dc = @abs(p - c);
    return if (da <= db and da <= dc) a else if (db <= dc) b else c;
}

/// Prepara una imagen 0x00RRGGBB para PNG: en cada fila elige el filtro que deja
/// los números más pequeños. `out` mide `(3 * width + 1) * height`.
pub fn pngRows(pixels: [*]const u32, width: usize, height: usize, out: [*]u8) void {
    @setRuntimeSafety(false);
    const row = width * 3;
    for (0..height) |y| {
        const line = pixels[y * width ..][0..width];
        const above: ?[]const u32 = if (y > 0) pixels[(y - 1) * width ..][0..width] else null;
        const target = out[y * (row + 1) ..][0 .. row + 1];
        var best: u64 = std.math.maxInt(u64);
        inline for (.{ 0, 1, 2, 4 }) |kind| {
            if (fill(kind, line, above, null) < best) {
                best = fill(kind, line, above, null);
                target[0] = kind;
            }
        }
        switch (target[0]) {
            inline 0, 1, 2, 4 => |kind| _ = fill(kind, line, above, target[1..]),
            else => unreachable,
        }
    }
}

inline fn fill(comptime kind: u8, line: []const u32, above: ?[]const u32, out: ?[]u8) u64 {
    @setRuntimeSafety(false);
    var sum: u64 = 0;
    var left: u32 = 0;
    var corner: u32 = 0;
    for (line, 0..) |p, x| {
        const up = if (above) |a| a[x] else 0;
        inline for (.{ 16, 8, 0 }, 0..) |shift, k| {
            const v = difference(kind, @truncate(p >> shift), @truncate(left >> shift), @truncate(up >> shift), @truncate(corner >> shift));
            if (out) |bytes| bytes[x * 3 + k] = v;
            sum += @min(v, 0 -% v);
        }
        left = p;
        corner = up;
    }
    return sum;
}

const window = 32768;
const block_tokens = 65536;

/// Memoria de trabajo de `deflate`.
pub const Work = struct {
    /// Última posición, más uno, de cada grupo de cuatro bytes.
    head: [window]u32,
    /// La anterior con el mismo grupo.
    previous: [window]u32,
    /// Un byte, o `longitud << 16 | distancia`.
    tokens: [block_tokens]u32,
};

pub const length_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
pub const length_extra = [29]u4{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
pub const distance_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
pub const distance_extra = [30]u4{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

/// Último tramo de una tabla que empieza en `value` o antes.
fn bucket(bases: []const u16, value: u32) usize {
    @setRuntimeSafety(false);
    var low: usize = 0;
    var high = bases.len;
    while (high - low > 1) {
        const middle = (low + high) / 2;
        if (bases[middle] <= value) low = middle else high = middle;
    }
    return low;
}

/// Bits en el orden de DEFLATE. Si no caben, deja de escribir y lo anota.
const Bits = struct {
    out: []u8,
    at: usize = 0,
    buffer: u64 = 0,
    count: u6 = 0,
    full: bool = false,

    fn put(b: *Bits, value: u32, size: u5) void {
        @setRuntimeSafety(false);
        b.buffer |= @as(u64, value) << b.count;
        b.count += size;
        while (b.count >= 8) b.byte();
    }
    fn byte(b: *Bits) void {
        @setRuntimeSafety(false);
        if (b.at < b.out.len) b.out[b.at] = @truncate(b.buffer) else b.full = true;
        b.at += 1;
        b.buffer >>= 8;
        b.count -|= 8;
    }
};

/// Código de Huffman canónico con longitudes de hasta `limit` bits.
fn Code(comptime size: usize, comptime limit: u8) type {
    return struct {
        const Self = @This();
        uses: [size]u32 = @splat(0),
        lengths: [size]u8 = @splat(0),
        codes: [size]u16 = @splat(0),

        fn build(c: *Self) void {
            @setRuntimeSafety(false);
            while (!c.assign()) {
                // Demasiado largo: con frecuencias más parecidas, el árbol se achata.
                for (&c.uses) |*n| n.* = if (n.* > 0) n.* / 2 + 1 else 0;
            }
            var count: [16]u16 = @splat(0);
            for (c.lengths) |l| count[l] += 1;
            count[0] = 0;
            var next: [16]u16 = @splat(0);
            for (1..16) |l| next[l] = (next[l - 1] + count[l - 1]) << 1;
            for (c.lengths, &c.codes) |l, *code| {
                if (l == 0) continue;
                code.* = @bitReverse(next[l]) >> @intCast(16 - @as(u8, l));
                next[l] += 1;
            }
        }

        fn assign(c: *Self) bool {
            var weights: [size * 2]u64 = undefined;
            var parents: [size * 2]u16 = undefined;
            var alive: [size]u16 = undefined;
            var live: usize = 0;
            @memset(&c.lengths, 0);
            for (c.uses, 0..) |n, i| {
                if (n == 0) continue;
                weights[i] = n;
                alive[live] = @intCast(i);
                live += 1;
            }
            if (live == 1) c.lengths[alive[0]] = 1;
            if (live < 2) return true;
            var nodes: usize = size;
            while (live > 1) : (nodes += 1) {
                var pair: [2]u16 = undefined;
                for (&pair) |*smallest| {
                    var best: usize = 0;
                    for (alive[0..live], 0..) |n, i| {
                        if (weights[n] < weights[alive[best]]) best = i;
                    }
                    smallest.* = alive[best];
                    live -= 1;
                    alive[best] = alive[live];
                }
                weights[nodes] = weights[pair[0]] + weights[pair[1]];
                parents[pair[0]] = @intCast(nodes);
                parents[pair[1]] = @intCast(nodes);
                alive[live] = @intCast(nodes);
                live += 1;
            }
            for (c.uses, 0..) |n, i| {
                if (n == 0) continue;
                var depth: u8 = 0;
                var at: usize = i;
                while (at != nodes - 1) : (at = parents[at]) depth += 1;
                if (depth > limit) return false;
                c.lengths[i] = depth;
            }
            return true;
        }

        fn put(c: *const Self, bits: *Bits, symbol: usize) void {
            @setRuntimeSafety(false);
            bits.put(c.codes[symbol], @intCast(c.lengths[symbol]));
        }
    };
}

fn writeBlock(bits: *Bits, tokens: []const u32, last: bool) void {
    @setRuntimeSafety(false);
    var literals = Code(286, 15){};
    var distances = Code(30, 15){};
    literals.uses[256] = 1;
    distances.uses[0] = 1; // siempre debe haber algún código
    for (tokens) |t| {
        if (t < 256) {
            literals.uses[t] += 1;
        } else {
            literals.uses[257 + bucket(&length_base, t >> 16)] += 1;
            distances.uses[bucket(&distance_base, t & 0xFFFF)] += 1;
        }
    }
    literals.build();
    distances.build();

    // Las longitudes de los códigos van a su vez comprimidas.
    var all: [316]u8 = undefined;
    @memcpy(all[0..286], &literals.lengths);
    @memcpy(all[286..], &distances.lengths);
    var runs: [316][2]u8 = undefined; // símbolo y repeticiones que le siguen
    var used: usize = 0;
    var lengths = Code(19, 7){};
    var i: usize = 0;
    while (i < all.len) {
        var run: usize = 1;
        while (i + run < all.len and all[i + run] == all[i]) run += 1;
        const entry: [2]u8 = if (all[i] == 0 and run >= 11) blk: {
            run = @min(run, 138);
            break :blk .{ 18, @intCast(run - 11) };
        } else if (all[i] == 0 and run >= 3) blk: {
            break :blk .{ 17, @intCast(run - 3) };
        } else if (i > 0 and all[i] == all[i - 1] and run >= 3) blk: {
            run = @min(run, 6);
            break :blk .{ 16, @intCast(run - 3) };
        } else blk: {
            run = 1;
            break :blk .{ all[i], 0 };
        };
        runs[used] = entry;
        used += 1;
        lengths.uses[entry[0]] += 1;
        i += run;
    }
    lengths.build();

    bits.put(@intFromBool(last), 1);
    bits.put(2, 2); // códigos propios
    bits.put(286 - 257, 5);
    bits.put(30 - 1, 5);
    bits.put(19 - 4, 4);
    for ([19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }) |s| bits.put(lengths.lengths[s], 3);
    for (runs[0..used]) |r| {
        lengths.put(bits, r[0]);
        switch (r[0]) {
            16 => bits.put(r[1], 2),
            17 => bits.put(r[1], 3),
            18 => bits.put(r[1], 7),
            else => {},
        }
    }
    for (tokens) |t| {
        if (t < 256) {
            literals.put(bits, t);
            continue;
        }
        const l = bucket(&length_base, t >> 16);
        literals.put(bits, 257 + l);
        bits.put((t >> 16) - length_base[l], length_extra[l]);
        const d = bucket(&distance_base, t & 0xFFFF);
        distances.put(bits, d);
        bits.put((t & 0xFFFF) - distance_base[d], distance_extra[d]);
    }
    literals.put(bits, 256);
}

/// Comprime en formato DEFLATE. Devuelve los bytes escritos, o 0 si no caben.
pub fn deflate(data: [*]const u8, size: usize, out: [*]u8, capacity: usize, work: *Work) usize {
    @setRuntimeSafety(false);
    // Por puntero: leer `work.head[i]` directamente copia antes la tabla entera.
    const head = &work.head;
    const previous = &work.previous;
    const tokens = &work.tokens;
    @memset(head, 0);
    var bits = Bits{ .out = out[0..capacity] };
    var used: usize = 0;
    var at: usize = 0;
    while (at < size) {
        var length: usize = 0;
        var distance: usize = 0;
        if (at + 4 <= size) {
            var candidate: usize = head[slot(data + at)];
            const most = @min(size - at, 258);
            for (0..24) |_| {
                if (candidate == 0 or at - (candidate - 1) >= window) break;
                const from = candidate - 1;
                // Solo interesa si mejora la que ya hay.
                if (length < most and data[from + length] == data[at + length]) {
                    const same = equalBytes(data + from, data + at, most);
                    if (same > length) {
                        length = same;
                        distance = at - from;
                        if (same >= @min(most, good_match)) break;
                    }
                }
                const older = previous[from % window];
                if (older >= candidate) break; // ya sobrescrita
                candidate = older;
            }
        }
        if (length < 4) length = 1;
        tokens[used] = if (length == 1) data[at] else @intCast(length << 16 | distance);
        used += 1;
        for (at..at + length) |i| {
            if (i + 4 > size) break;
            const h = slot(data + i);
            previous[i % window] = head[h];
            head[h] = @intCast(i + 1);
        }
        at += length;
        if (used == block_tokens and at < size) {
            writeBlock(&bits, tokens, false);
            used = 0;
        }
    }
    writeBlock(&bits, tokens[0..used], true);
    if (bits.count > 0) bits.byte();
    return if (bits.full) 0 else bits.at;
}

/// Con una coincidencia así de larga no compensa buscar otra mejor.
const good_match = 64;

/// Cuántos bytes seguidos coinciden, hasta `most`.
inline fn equalBytes(a: [*]const u8, b: [*]const u8, most: usize) usize {
    var n: usize = 0;
    while (n + 8 <= most) : (n += 8) {
        const change = std.mem.readInt(u64, a[n..][0..8], .little) ^ std.mem.readInt(u64, b[n..][0..8], .little);
        if (change != 0) return n + @ctz(change) / 8;
    }
    while (n < most and a[n] == b[n]) n += 1;
    return n;
}

inline fn slot(p: [*]const u8) usize {
    return (std.mem.readInt(u32, p[0..4], .little) *% 0x9E3779B1) >> 17;
}
