//! Reparto de trabajo entre hilos que duermen cuando no hay nada que hacer.
//!
//! Un encargo son `count` tareas numeradas. Quien lo hace trabaja también, y cada hilo
//! va tomando la siguiente que nadie ha empezado. Nunca se espera a que llegue alguien:
//! solo a que acaben las ya empezadas. Por eso un encargo puede hacer otros, varios
//! hilos pueden encargar a la vez, y todo sale adelante aunque los demás estén ocupados.
//!
//! Los hilos siguen atentos un momento antes de dormirse, porque despertarlos cuesta
//! más que muchas de las tareas de la física.

const std = @import("std");
const builtin = @import("builtin");
const memory = @import("memory.zig");
const Atomic = std.atomic.Value;
const Futex = std.Thread.Futex;

pub const Task = *const fn (*const anyopaque, usize) callconv(.c) void;

/// Vueltas que se dan mirando si hay algo antes de dormir: unas decenas de microsegundos.
const patience = 1500;
/// Encargos a la vez. Si no queda sitio, quien encarga lo hace solo.
const places = 32;
const most_threads = 256;

/// En `unfinished`: quien encargó está dormido esperando.
const waiting: u32 = 1 << 31;

const Job = struct {
    /// Arriba, el número de encargo que ha pasado por este sitio; abajo, las tareas que
    /// nadie ha empezado. Quien consigue restar una sabe que lo demás no cambiará hasta
    /// que la acabe, y no puede confundir un encargo con el siguiente.
    left: Atomic(u64) align(std.atomic.cache_line) = .init(0),
    task: Task = undefined,
    context: *const anyopaque = undefined,
    count: u32 = 0,
    unfinished: Atomic(u32) = .init(0),
    taken: Atomic(bool) = .init(false),

    /// Hace tareas hasta que no quedan por empezar. Falso si no había ninguna.
    fn work(j: *Job) bool {
        var any = false;
        var seen = j.left.load(.acquire);
        while (@as(u32, @truncate(seen)) > 0) {
            if (j.left.cmpxchgWeak(seen, seen - 1, .acquire, .acquire)) |now| {
                seen = now;
                continue;
            }
            any = true;
            j.task(j.context, j.count - @as(u32, @truncate(seen)));
            if (j.unfinished.fetchSub(1, .acq_rel) == waiting + 1) Futex.wake(&j.unfinished, 1);
            seen = j.left.load(.acquire);
        }
        return any;
    }

    /// Espera a que acaben las que han empezado otros.
    fn wait(j: *Job) void {
        for (0..patience) |_| {
            if (j.unfinished.load(.acquire) == 0) return;
            std.atomic.spinLoopHint();
        }
        while (true) {
            const now = j.unfinished.load(.acquire);
            if (now & ~waiting == 0) return;
            if (now & waiting == 0 and j.unfinished.cmpxchgWeak(now, now | waiting, .acquire, .acquire) != null) continue;
            Futex.wait(&j.unfinished, now | waiting);
        }
    }
};

pub const Pool = struct {
    jobs: [places]Job = @splat(.{}),
    /// Cambia cada vez que hay algo nuevo.
    news: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    asleep: Atomic(u32) = .init(0),
    closing: Atomic(bool) = .init(false),
    workers: []std.Thread = &.{},

    /// `threads` cuenta al que encarga; con 1 no se crea ninguno. Si el sistema no da
    /// tantos, se sigue con los que haya.
    pub fn open(threads: usize) *Pool {
        const p = memory.create(Pool);
        p.* = .{};
        const list = memory.must(memory.a.alloc(std.Thread, @min(@max(threads, 1), most_threads) - 1));
        var count: usize = 0;
        for (list) |*t| {
            t.* = std.Thread.spawn(.{ .stack_size = 2 << 20 }, serve, .{p}) catch break;
            t.setName("edilpir") catch {};
            count += 1;
        }
        // Los que no se han podido crear no ocupan nada.
        p.workers = memory.must(memory.a.realloc(list, count));
        return p;
    }

    pub fn close(p: *Pool) void {
        p.closing.store(true, .seq_cst);
        _ = p.news.fetchAdd(1, .seq_cst);
        Futex.wake(&p.news, std.math.maxInt(u32));
        for (p.workers) |t| t.join();
        memory.a.free(p.workers);
        memory.a.destroy(p);
    }

    /// El de todo el programa, con un hilo por núcleo. Se crea la primera vez que hace
    /// falta y no se cierra. En las pruebas del núcleo no hay: lo hace todo quien llama.
    pub fn shared() ?*Pool {
        if (builtin.is_test) return null;
        if (common.load(.acquire)) |p| return p;
        opening.lock();
        defer opening.unlock();
        if (common.load(.acquire)) |p| return p;
        const p = open(std.Thread.getCpuCount() catch 1);
        common.store(p, .release);
        return p;
    }

    var common: Atomic(?*Pool) = .init(null);
    var opening: std.Thread.Mutex = .{};

    fn serve(p: *Pool) void {
        while (true) {
            // Se apunta antes de mirar: si llega algo mientras, no se duerme.
            const seen = p.news.load(.seq_cst);
            if (p.closing.load(.seq_cst)) return;
            var any = false;
            for (&p.jobs) |*j| any = j.work() or any;
            if (any) continue;
            for (0..patience) |_| {
                if (p.news.load(.monotonic) != seen) break;
                std.atomic.spinLoopHint();
            } else {
                _ = p.asleep.fetchAdd(1, .seq_cst);
                Futex.wait(&p.news, seen);
                _ = p.asleep.fetchSub(1, .seq_cst);
            }
        }
    }

    fn place(p: *Pool) ?*Job {
        for (&p.jobs) |*j| {
            if (!j.taken.load(.monotonic) and !j.taken.swap(true, .acquire)) return j;
        }
        return null;
    }

    /// Hace `task(context, 0..count)` y vuelve cuando han acabado todas.
    pub fn run(p: *Pool, count: usize, context: *const anyopaque, task: Task) void {
        if (count > 1 and count < waiting and p.workers.len > 0) if (p.place()) |j| {
            j.task = task;
            j.context = context;
            j.count = @intCast(count);
            j.unfinished.store(j.count, .monotonic);
            const turn = (j.left.load(.monotonic) >> 32) +% 1;
            j.left.store(turn << 32 | count, .release);
            _ = p.news.fetchAdd(1, .seq_cst);
            const asleep = p.asleep.load(.seq_cst);
            if (asleep > 0) Futex.wake(&p.news, @min(asleep, j.count - 1));
            _ = j.work();
            j.wait();
            j.taken.store(false, .release);
            return;
        };
        for (0..count) |i| task(context, i);
    }
};

/// Trata como cero lo que mide menos de 1e-38. El procesador tarda cien veces más con
/// esos números, y salen solos: en lo que casi está quieto, y en el cuarto carril de los
/// vectores de tres, que lleva lo que hubiera antes. El modo es de cada hilo, y hay que
/// dejarlo como estaba porque el resto del programa cuenta con el normal.
pub const Brisk = struct {
    before: Register,

    const Register = if (builtin.cpu.arch == .aarch64) u64 else u32;

    pub fn begin() Brisk {
        const before = get();
        set(before | switch (builtin.cpu.arch) {
            // Tanto lo que entra como lo que sale.
            .x86_64 => 1 << 6 | 1 << 15,
            .aarch64 => 1 << 24,
            else => 0,
        });
        return .{ .before = before };
    }

    pub fn end(b: Brisk) void {
        set(b.before);
    }

    fn get() Register {
        var now: Register = 0;
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile ("stmxcsr (%[now])"
                :
                : [now] "r" (&now),
                : "memory"
            ),
            .aarch64 => now = asm volatile ("mrs %[now], fpcr"
                : [now] "=r" (-> u64),
            ),
            else => {},
        }
        return now;
    }

    fn set(new: Register) void {
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile ("ldmxcsr (%[new])"
                :
                : [new] "r" (&new),
                : "memory"
            ),
            .aarch64 => asm volatile ("msr fpcr, %[new]"
                :
                : [new] "r" (new),
            ),
            else => {},
        }
    }
};

/// Trozos en los que se parten `n` cosas que se hacen de `grain` en `grain`. No depende
/// de cuántos hilos hay, para que tampoco dependa el resultado.
pub fn parts(n: usize, grain: usize) usize {
    return std.math.clamp(n / grain, 1, most_parts);
}
pub const most_parts = 64;

/// Llama a `body(context, trozo, desde, hasta)` con cada trozo, en modo `Brisk`. Si solo
/// hay uno, no molesta a nadie.
pub fn split(pool: ?*Pool, n: usize, grain: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) void {
    const Work = struct {
        context: @TypeOf(context),
        n: usize,
        count: usize,

        fn part(raw: *const anyopaque, i: usize) callconv(.c) void {
            const w: *const @This() = @ptrCast(@alignCast(raw));
            const brisk = Brisk.begin();
            defer brisk.end();
            body(w.context, i, w.n * i / w.count, w.n * (i + 1) / w.count);
        }
    };
    const work: Work = .{ .context = context, .n = n, .count = parts(n, grain) };
    if (work.count > 1) if (pool) |p| return p.run(work.count, &work, Work.part);
    for (0..work.count) |i| Work.part(&work, i);
}

// ----------------------------------------------------------------- frontera

export fn edilpir_pool_open(threads: usize) *Pool {
    return .open(threads);
}

export fn edilpir_pool_shared() *Pool {
    return Pool.shared().?;
}

export fn edilpir_pool_close(p: *Pool) void {
    p.close();
}

export fn edilpir_pool_threads(p: *const Pool) usize {
    return p.workers.len + 1;
}

export fn edilpir_pool_run(p: *Pool, count: usize, context: *const anyopaque, task: Task) void {
    p.run(count, context, task);
}

// ------------------------------------------------------------------ pruebas

const testing = std.testing;

const Tally = struct {
    pool: *Pool,
    hits: []Atomic(u32),

    fn one(raw: *const anyopaque, i: usize) callconv(.c) void {
        const t: *const Tally = @ptrCast(@alignCast(raw));
        _ = t.hits[i].fetchAdd(1, .monotonic);
    }
    /// Cada tarea encarga otras.
    fn deep(raw: *const anyopaque, _: usize) callconv(.c) void {
        const t: *const Tally = @ptrCast(@alignCast(raw));
        t.pool.run(t.hits.len, t, one);
    }
    fn many(t: *const Tally, rounds: usize) void {
        for (0..rounds) |_| t.pool.run(t.hits.len, t, one);
    }
    fn expect(t: *const Tally, times: u32) !void {
        for (t.hits) |*h| try testing.expectEqual(times, h.swap(0, .monotonic));
    }
};

test "cada tarea se hace una vez, con encargos dentro de otros y desde varios hilos" {
    for ([_]usize{ 1, 2, 8 }) |threads| {
        const pool = Pool.open(threads);
        defer pool.close();
        var hits: [97]Atomic(u32) = @splat(.init(0));
        const t: Tally = .{ .pool = pool, .hits = &hits };
        for (0..2000) |i| {
            pool.run(1 + i % hits.len, &t, Tally.one);
            // De vez en cuando se deja que se duerman.
            if (i % 200 == 0) std.time.sleep(1_000_000);
        }
        for (&hits, 0..) |*h, k| {
            var times: u32 = 0;
            for (0..2000) |i| times += @intFromBool(k < 1 + i % hits.len);
            try testing.expectEqual(times, h.swap(0, .monotonic));
        }
        for (0..50) |_| pool.run(40, &t, Tally.deep);
        try t.expect(2000);
        // Más encargos a la vez que sitios.
        var callers: [40]std.Thread = undefined;
        for (&callers) |*c| c.* = try std.Thread.spawn(.{}, Tally.many, .{ &t, 100 });
        for (callers) |c| c.join();
        try t.expect(4000);
    }
}

test "los trozos cubren todo sin repetir y no dependen de los hilos" {
    const pool = Pool.open(4);
    defer pool.close();
    const Cover = struct {
        hits: []Atomic(u32),
        fn part(c: @This(), _: usize, from: usize, to: usize) void {
            for (c.hits[from..to]) |*h| _ = h.fetchAdd(1, .monotonic);
        }
    };
    var hits: [5000]Atomic(u32) = @splat(.init(0));
    for ([_]usize{ 0, 1, 15, 16, 33, 4999, 5000 }) |n| {
        split(pool, n, 16, Cover{ .hits = &hits }, Cover.part);
        split(null, n, 16, Cover{ .hits = &hits }, Cover.part);
        for (&hits, 0..) |*h, i| try testing.expectEqual(@as(u32, if (i < n) 2 else 0), h.swap(0, .monotonic));
    }
}

test "en modo rápido lo diminuto es cero, y después vuelve a valer" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var tiny: f32 = 1e-40;
    const p: *volatile f32 = &tiny;
    const brisk = Brisk.begin();
    const quick = p.* * 1e10;
    brisk.end();
    try testing.expectEqual(0, quick);
    try testing.expect(p.* * 1e10 > 0);
}
