//! El reparto entre los procesadores, para lo que se compila aparte del núcleo: usa los
//! mismos hilos sin llevar otra copia de `tasks.zig`.

const std = @import("std");
const builtin = @import("builtin");

extern fn edilpir_pool_shared() callconv(.c) *anyopaque;
extern fn edilpir_pool_run(*anyopaque, usize, *const anyopaque, *const fn (*const anyopaque, usize) callconv(.c) void) callconv(.c) void;

/// Hace `task(of, i)` para cada `i`, en cualquier orden.
pub fn run(count: usize, of: anytype, comptime task: fn (@TypeOf(of), usize) void) void {
    const Work = struct {
        fn one(context: *const anyopaque, i: usize) callconv(.c) void {
            task(@constCast(@ptrCast(@alignCast(context))), i);
        }
    };
    if (builtin.is_test) {
        for (0..count) |i| task(of, i);
    } else edilpir_pool_run(edilpir_pool_shared(), count, of, Work.one);
}

pub const Atomic = std.atomic.Value(u32);

/// Con este bit puesto ya no va a avanzar más.
pub const closed_bit: u32 = 1 << 31;

/// Espera a que otra fila pase de `n`. Falso si se quedó a medias.
pub fn past(v: *const Atomic, n: usize) bool {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const now = v.load(.acquire);
        if (now & ~closed_bit > n) return true;
        if (now & closed_bit != 0) return false;
        // Casi siempre falta muy poco.
        if (tries < 200) std.atomic.spinLoopHint() else std.Thread.Futex.wait(v, now);
    }
}

/// Dice por dónde va. Avisar cada vez costaría más que lo que se espera.
pub fn tell(v: *Atomic, n: usize, whole: usize) void {
    v.store(@intCast(n), .release);
    if (n & 7 == 0 or n >= whole) std.Thread.Futex.wake(v, 1);
}
