//! El lector de números de Opus. Casi todo va en una sola cifra enorme que se deshace por
//! partes según lo probable que era cada cosa; desde el final, al revés, van bits sueltos.

const std = @import("std");

pub const Range = struct {
    data: []const u8,
    at: usize = 0,
    /// Bits sueltos ya leídos desde el final.
    loose: usize = 0,
    total: i32 = 9,
    wide: u32 = 128,
    value: u32 = 0,
    rest: u32 = 0,

    pub fn init(data: []const u8) Range {
        var r: Range = .{ .data = data };
        r.rest = r.byte();
        r.value = 127 - (r.rest >> 1);
        r.fill();
        return r;
    }

    fn byte(r: *Range) u32 {
        if (r.at >= r.data.len) return 0;
        r.at += 1;
        return r.data[r.at - 1];
    }

    fn fill(r: *Range) void {
        while (r.wide <= 1 << 23) {
            r.total += 8;
            r.wide <<= 8;
            const before = r.rest;
            r.rest = r.byte();
            const next = (before << 8 | r.rest) >> 1 & 0xFF;
            r.value = (r.value << 8) +% (255 - next) & 0x7FFF_FFFF;
        }
    }

    /// Los bits gastados, contando de más.
    pub fn told(r: *const Range) i32 {
        return r.total - (32 - @as(i32, @clz(r.wide)));
    }

    /// Lo mismo en octavos de bit.
    pub fn eighths(r: *const Range) i32 {
        var log: i32 = 32 - @as(i32, @clz(r.wide));
        var x = r.wide >> @intCast(log - 16);
        for (0..3) |_| {
            x = x * x >> 15;
            const one = x >> 16;
            log = 2 * log + @as(i32, @intCast(one));
            x >>= @intCast(one);
        }
        return r.total * 8 - log;
    }

    /// Dónde cae el siguiente valor entre `of` posibles. Después hay que llamar a `take`.
    pub fn look(r: *const Range, of: u32) u32 {
        return of - @min(r.value / (r.wide / of) + 1, of);
    }

    pub fn take(r: *Range, from: u32, to: u32, of: u32) void {
        const unit = r.wide / of;
        const over = unit * (of - to);
        r.value -%= over;
        r.wide = if (from > 0) unit * (to - from) else r.wide - over;
        r.fill();
    }

    /// Un valor de una tabla al revés, de las que suman `1 << size`.
    pub fn pick(r: *Range, table: []const u8, size: u5) u32 {
        const unit = r.wide >> size;
        var high = r.wide;
        for (table, 0..) |t, i| {
            const low = unit * t;
            if (r.value >= low) {
                r.value -= low;
                r.wide = high - low;
                r.fill();
                return @intCast(i);
            }
            high = low;
        }
        // La tabla acaba en cero, así que aquí no se llega.
        return @intCast(table.len - 1);
    }

    /// Un sí o no; el sí tiene una posibilidad entre `1 << rare`.
    pub fn flag(r: *Range, rare: u5) bool {
        const low = r.wide >> rare;
        const yes = r.value < low;
        if (yes) r.wide = low else {
            r.value -= low;
            r.wide -= low;
        }
        r.fill();
        return yes;
    }

    /// Bits sueltos, del final.
    pub fn bits(r: *Range, n: u5) u32 {
        var out: u32 = 0;
        for (0..n) |i| {
            const place = r.loose >> 3;
            if (place < r.data.len) {
                out |= @as(u32, r.data[r.data.len - 1 - place] >> @intCast(r.loose & 7) & 1) << @intCast(i);
            }
            r.loose += 1;
        }
        r.total += n;
        return out;
    }

    /// Uno de `of` valores igual de probables.
    pub fn even(r: *Range, of: u32) u32 {
        const size: u6 = @intCast(32 - @clz(of - 1));
        if (size <= 8) {
            const v = r.look(of);
            r.take(v, v + 1, of);
            return v;
        }
        const less: u5 = @intCast(size - 8);
        const high = ((of - 1) >> less) + 1;
        const v = r.look(high);
        r.take(v, v + 1, high);
        return @min(v << less | r.bits(less), of - 1);
    }
};
