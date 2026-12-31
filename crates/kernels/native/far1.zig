//! El trato con el lector de AV1 (`av1.zig`), que se compila aparte.

const std = @import("std");

pub const Told = enum(c_int) { fine, full, unsupported, damaged };

pub const Seen = extern struct {
    planes: [3]extern struct { data: [*]const u8, size: usize, stride: usize } = undefined,
    width: usize,
    height: usize,
    full: bool,
    ten: bool,
    matrix: u32,
    transfer: u32,
};

const Light = opaque {};
extern fn edilpir_av1_open(keep: usize) ?*Light;
extern fn edilpir_av1_close(d: *Light) void;
extern fn edilpir_av1_restart(d: *Light) void;
extern fn edilpir_av1_setup(d: *Light, head: [*]const u8, size: usize) Told;
extern fn edilpir_av1_decode(d: *Light, data: [*]const u8, size: usize, tag: u32) Told;
extern fn edilpir_av1_why(d: *const Light, size: *usize) [*]const u8;
extern fn edilpir_av1_look(d: *const Light, tag: u32, any: bool, out: *Seen) bool;

/// Se usa como los otros lectores.
pub const Decoder = struct {
    keep: usize,
    /// La ponen todos los lectores; a este no le hace falta.
    wanted: u32 = 0,
    why: []const u8 = "el vídeo está dañado",
    own: ?*Light = null,

    pub const Failure = error{ Damaged, Unsupported, OutOfMemory };

    pub fn deinit(d: *Decoder) void {
        if (d.own) |own| edilpir_av1_close(own);
    }

    fn check(d: *Decoder, told: Told) Failure!void {
        switch (told) {
            .fine => {},
            .full => return error.OutOfMemory,
            .damaged => return error.Damaged,
            .unsupported => {
                var size: usize = 0;
                const text = edilpir_av1_why(d.own.?, &size);
                d.why = text[0..size];
                return error.Unsupported;
            },
        }
    }

    pub fn setup(d: *Decoder, head: []const u8) Failure!void {
        if (d.own == null) d.own = edilpir_av1_open(d.keep) orelse return error.OutOfMemory;
        return d.check(edilpir_av1_setup(d.own.?, head.ptr, head.len));
    }

    pub fn restart(d: *Decoder) void {
        if (d.own) |own| edilpir_av1_restart(own);
    }

    pub fn decode(d: *Decoder, data: []const u8, tag: u32) Failure!void {
        const own = d.own orelse return error.Damaged;
        return d.check(edilpir_av1_decode(own, data.ptr, data.len, tag));
    }

    pub fn find(d: *const Decoder, tag: u32) ?Seen {
        return d.look(tag, false);
    }

    /// La imagen `tag` o, si no está y vale otra (`any`), la última.
    pub fn look(d: *const Decoder, tag: u32, any: bool) ?Seen {
        var out: Seen = undefined;
        return if (d.own != null and edilpir_av1_look(d.own.?, tag, any, &out)) out else null;
    }
};
