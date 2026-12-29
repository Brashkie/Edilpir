const std = @import("std");

const page = std.heap.page_allocator;
const Error = error{OutOfMemory};

/// Lista que solo crece y conserva su sitio al vaciarse.
pub fn Buffer(comptime T: type) type {
    return struct {
        items: []T = &.{},
        room: []T = &.{},

        const Self = @This();

        pub fn reserve(b: *Self, count: usize) Error!void {
            if (count <= b.room.len) return;
            const room = try page.alloc(T, @max(count, b.room.len * 2, 64));
            @memcpy(room[0..b.items.len], b.items);
            if (b.room.len > 0) page.free(b.room);
            b.room = room;
            b.items = room[0..b.items.len];
        }
        pub fn resize(b: *Self, count: usize) Error!void {
            try b.reserve(count);
            b.items = b.room[0..count];
        }
        pub fn clear(b: *Self) void {
            b.items = b.room[0..0];
        }
        pub inline fn push(b: *Self, item: T) Error!void {
            if (b.items.len == b.room.len) try b.reserve(b.items.len + 1);
            b.items = b.room[0 .. b.items.len + 1];
            b.items[b.items.len - 1] = item;
        }
        pub fn free(b: *Self) void {
            if (b.room.len > 0) page.free(b.room);
            b.* = .{};
        }
    };
}

/// Lista ajena que cruza entre lenguajes.
pub fn Slice(comptime T: type) type {
    return extern struct {
        ptr: [*]const T,
        len: usize,

        pub fn of(items: []const T) @This() {
            return .{ .ptr = items.ptr, .len = items.len };
        }
        pub fn get(s: @This()) []const T {
            return s.ptr[0..s.len];
        }
    };
}
