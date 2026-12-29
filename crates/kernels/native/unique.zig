//! Numera claves repetidas: las iguales reciben el mismo número, por orden de aparición.
//!
//! Se reparten en montones según su mezcla, así que las iguales caen en el mismo, y cada
//! montón se resuelve aparte con una tabla que cabe en la caché.

const std = @import("std");
const memory = @import("memory.zig");
const tasks = @import("tasks.zig");
const a = memory.a;
const must = memory.must;

const Key = [3]u32;
const none: u32 = std.math.maxInt(u32);
const heaps = 64;
const grain = 1 << 14;

fn mixed(k: Key) u64 {
    var h = (@as(u64, k[0]) << 32 | k[1]) *% 0x9E3779B97F4A7C15;
    h = (h ^ h >> 32 ^ k[2]) *% 0xD6E8FEB86659FD93;
    return h ^ h >> 32;
}

const Work = struct {
    keys: []const Key,
    counts: [][heaps]u32,
    /// Números de las claves, por montones y en orden dentro de cada uno.
    order: []u32,
    starts: [heaps + 1]u32 = undefined,
    /// Por clave, la primera igual a ella. Al final, su número.
    out: []u32,
    /// Cuántas primeras hay hasta cada parte.
    fresh: [tasks.most_parts + 1]u32 = @splat(0),
    firsts: [*]u32,

    fn count(w: *Work, part: usize, from: usize, to: usize) void {
        const own = &w.counts[part];
        @memset(own, 0);
        for (w.keys[from..to]) |k| own[mixed(k) % heaps] += 1;
    }
    fn scatter(w: *Work, part: usize, from: usize, to: usize) void {
        const own = &w.counts[part];
        for (w.keys[from..to], from..) |k, i| {
            const at = &own[mixed(k) % heaps];
            w.order[at.*] = @intCast(i);
            at.* += 1;
        }
    }
    fn heap(raw: *const anyopaque, h: usize) callconv(.c) void {
        const w: *const Work = @ptrCast(@alignCast(raw));
        const own = w.order[w.starts[h]..w.starts[h + 1]];
        const table = must(a.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, own.len * 2 + 2)));
        defer a.free(table);
        @memset(table, none);
        for (own) |i| {
            const key = w.keys[i];
            var at: usize = @intCast((mixed(key) >> 6) & (table.len - 1));
            w.out[i] = while (true) : (at = (at + 1) & (table.len - 1)) {
                const known = table[at];
                if (known == none) {
                    table[at] = i;
                    break i;
                }
                if (@reduce(.And, @as(@Vector(3, u32), w.keys[known]) == @as(@Vector(3, u32), key))) break known;
            };
        }
    }
    fn number(w: *Work, part: usize, from: usize, to: usize) void {
        var n: u32 = 0;
        for (w.out[from..to], from..) |first, i| n += @intFromBool(first == i);
        w.fresh[part + 1] = n;
    }
    /// En `order`, que ya no hace falta, el número de cada primera.
    fn name(w: *Work, part: usize, from: usize, to: usize) void {
        var n = w.fresh[part];
        for (w.out[from..to], from..) |first, i| if (first == i) {
            w.order[i] = n;
            w.firsts[n] = @intCast(i);
            n += 1;
        };
    }
    fn finish(w: *Work, _: usize, from: usize, to: usize) void {
        for (w.out[from..to]) |*o| o.* = w.order[o.*];
    }
};

/// En `out`, el número de cada clave; en `firsts`, la primera con cada número. Devuelve
/// cuántas distintas hay. En las dos listas caben todas.
export fn edilpir_unique(keys: [*]const Key, n: usize, out: [*]u32, firsts: [*]u32) usize {
    const pool = tasks.Pool.shared();
    const order = must(a.alloc(u32, n));
    defer a.free(order);
    const counts = must(a.alloc([heaps]u32, tasks.parts(n, grain)));
    defer a.free(counts);
    var w: Work = .{ .keys = keys[0..n], .counts = counts, .order = order, .out = out[0..n], .firsts = firsts };
    tasks.split(pool, n, grain, &w, Work.count);
    var total: u32 = 0;
    for (0..heaps) |h| {
        w.starts[h] = total;
        for (counts) |*c| {
            const own = c[h];
            c[h] = total;
            total += own;
        }
    }
    w.starts[heaps] = total;
    tasks.split(pool, n, grain, &w, Work.scatter);
    if (pool != null and n > grain) pool.?.run(heaps, &w, Work.heap) else for (0..heaps) |h| Work.heap(&w, h);
    tasks.split(pool, n, grain, &w, Work.number);
    for (1..w.fresh.len) |i| w.fresh[i] += w.fresh[i - 1];
    tasks.split(pool, n, grain, &w, Work.name);
    tasks.split(pool, n, grain, &w, Work.finish);
    return w.fresh[tasks.most_parts];
}

test "numera por orden de aparición" {
    var random = std.Random.DefaultPrng.init(1);
    const r = random.random();
    var keys: [40_000]Key = undefined;
    var out: [keys.len]u32 = undefined;
    var firsts: [keys.len]u32 = undefined;
    for ([_]usize{ 0, 1, 2, 500, keys.len }) |n| for ([_]u32{ 1, 3, 40 }) |variety| {
        for (keys[0..n]) |*k| for (k) |*x| {
            x.* = r.uintLessThan(u32, variety) *% 0x10001;
        };
        const count = edilpir_unique(&keys, n, &out, &firsts);
        var known: std.AutoHashMap(Key, u32) = .init(std.testing.allocator);
        defer known.deinit();
        for (keys[0..n], out[0..n], 0..) |k, o, i| {
            const slot = try known.getOrPut(k);
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(known.count() - 1);
                try std.testing.expectEqual(i, firsts[slot.value_ptr.*]);
            }
            try std.testing.expectEqual(slot.value_ptr.*, o);
        }
        try std.testing.expectEqual(known.count(), count);
    };
}
