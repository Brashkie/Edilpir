//! Memoria del documento: reserva y cuenta de dueños.

const std = @import("std");
const builtin = @import("builtin");

pub const a = if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;

/// Cuántos dueños tiene algo. Varios hilos pueden soltarlo a la vez.
pub const Count = std.atomic.Value(u32);

pub fn retain(refs: *Count) void {
    _ = refs.fetchAdd(1, .monotonic);
}

/// Devuelve si ya no queda ninguno y hay que liberarlo.
pub fn release(refs: *Count) bool {
    return refs.fetchSub(1, .acq_rel) == 1;
}

/// Si quien pregunta es el único dueño.
pub fn single(refs: *const Count) bool {
    return refs.load(.acquire) == 1;
}

/// Sin memoria no se puede seguir: lo mismo que hace Rust.
pub fn must(result: anytype) @typeInfo(@TypeOf(result)).error_union.payload {
    return result catch @panic("sin memoria");
}

pub fn create(comptime T: type) *T {
    return must(a.create(T));
}

/// Sitio para muchos elementos iguales, uno detrás de otro: al recorrerlos en orden
/// el procesador se adelanta. Lo que se libera se reutiliza y no se devuelve.
pub fn Pool(comptime T: type) type {
    return struct {
        lock: std.Thread.Mutex = .{},
        free: ?*Slot = null,
        /// Lo que queda por estrenar.
        fresh: []Slot = &.{},

        const Self = @This();
        /// Los 8 bytes de más evitan un tamaño potencia de 2, con el que todos los
        /// elementos caerían en los mismos sitios de la caché.
        const Slot = extern struct { own: extern union { next: ?*Slot, item: T }, spare: u64 = 0 };
        const block = 256;

        pub fn create(p: *Self) *T {
            if (builtin.is_test) return must(a.create(T));
            p.lock.lock();
            defer p.lock.unlock();
            if (p.free) |slot| {
                p.free = slot.own.next;
                return &slot.own.item;
            }
            if (p.fresh.len == 0) p.fresh = must(std.heap.page_allocator.alloc(Slot, block));
            defer p.fresh = p.fresh[1..];
            return &p.fresh[0].own.item;
        }

        pub fn destroy(p: *Self, item: *T) void {
            if (builtin.is_test) return a.destroy(item);
            p.lock.lock();
            defer p.lock.unlock();
            const slot: *Slot = @ptrCast(item);
            slot.own = .{ .next = p.free };
            p.free = slot;
        }
    };
}
