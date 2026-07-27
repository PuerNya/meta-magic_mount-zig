const std = @import("std");

pub const UnmountList = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    paths: std.StringHashMapUnmanaged(void) = .empty,
    enabled: bool,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, enabled: bool) UnmountList {
        return .{ .allocator = allocator, .io = io, .enabled = enabled };
    }

    pub fn deinit(list: *UnmountList) void {
        var iterator = list.paths.keyIterator();
        while (iterator.next()) |path| list.allocator.free(path.*);
        list.paths.deinit(list.allocator);
        list.* = undefined;
    }

    pub fn add(list: *UnmountList, path: []const u8) !void {
        if (!list.enabled) return;
        list.mutex.lockUncancelable(list.io);
        defer list.mutex.unlock(list.io);
        const result = try list.paths.getOrPut(list.allocator, path);
        if (result.found_existing) return;
        errdefer _ = list.paths.remove(path);
        const owned = try list.allocator.dupe(u8, path);
        result.key_ptr.* = owned;
        result.value_ptr.* = {};
    }

    pub fn count(list: *UnmountList) usize {
        list.mutex.lockUncancelable(list.io);
        defer list.mutex.unlock(list.io);
        return list.paths.count();
    }
};

fn addMany(list: *UnmountList, thread_index: usize) void {
    var buffer: [64]u8 = undefined;
    for (0..2000) |index| {
        const path = std.fmt.bufPrint(&buffer, "/system/{d}/{d}", .{ thread_index % 4, index % 100 }) catch unreachable;
        list.add(path) catch @panic("allocation failure in race test");
    }
}

test "concurrent registration is race-safe and deduplicated" {
    var list = UnmountList.init(std.testing.allocator, std.testing.io, true);
    defer list.deinit();
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, addMany, .{ &list, index });
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, 400), list.count());
}

test "disabled list does not allocate" {
    var list = UnmountList.init(std.testing.allocator, std.testing.io, false);
    defer list.deinit();
    try list.add("/system/a");
    try std.testing.expectEqual(@as(usize, 0), list.count());
}
