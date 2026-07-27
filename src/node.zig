const std = @import("std");

const Allocator = std.mem.Allocator;

pub const FileType = enum {
    regular_file,
    directory,
    symlink,
    whiteout,
};

pub const Node = struct {
    name: []u8,
    file_type: FileType,
    children: std.StringHashMap(*Node),
    module_path: ?[]u8 = null,
    replace: bool = false,
    skip: bool = false,
    seen: bool = false,

    pub fn create(allocator: Allocator, name: []const u8, file_type: FileType, module_path: ?[]const u8) !*Node {
        const path_len = if (module_path) |path| path.len else 0;
        const allocation = try allocator.alignedAlloc(u8, .of(Node), @sizeOf(Node) + name.len + path_len);
        errdefer allocator.free(allocation);
        const node: *Node = @ptrCast(allocation.ptr);
        const storage = allocation[@sizeOf(Node)..];
        @memcpy(storage[0..name.len], name);
        if (module_path) |path| @memcpy(storage[name.len..], path);
        node.* = .{
            .name = storage[0..name.len],
            .file_type = file_type,
            .children = .init(allocator),
            .module_path = if (module_path != null) storage[name.len..] else null,
        };
        return node;
    }

    pub fn createRoot(allocator: Allocator, name: []const u8) !*Node {
        return create(allocator, name, .directory, null);
    }

    pub fn destroy(node: *Node, allocator: Allocator) void {
        var iterator = node.children.valueIterator();
        while (iterator.next()) |child| child.*.destroy(allocator);
        node.children.deinit();
        const allocation_len = @sizeOf(Node) + node.name.len + if (node.module_path) |path| path.len else 0;
        const allocation: [*]align(@alignOf(Node)) u8 = @ptrCast(node);
        allocator.free(allocation[0..allocation_len]);
    }

    /// Inserts `incoming` if the name is new. For matching directories, recursively
    /// merges children while retaining the first module's metadata, matching the
    /// Rust implementation's occupied-entry behavior. Consumes `incoming`, including
    /// when returning an error.
    pub fn merge(node: *Node, allocator: Allocator, incoming: *Node) !*Node {
        errdefer incoming.destroy(allocator);
        const result = try node.children.getOrPut(incoming.name);
        if (result.found_existing) {
            const existing = result.value_ptr.*;
            if (existing.file_type == .directory and incoming.file_type == .directory) {
                if (existing.children.count() == 0) try existing.children.ensureUnusedCapacity(incoming.children.count());
                var iterator = incoming.children.iterator();
                while (iterator.next()) |entry| {
                    const child = entry.value_ptr.*;
                    incoming.children.removeByPtr(entry.key_ptr);
                    _ = try existing.merge(allocator, child);
                }
            }
            incoming.destroy(allocator);
            return existing;
        }
        result.value_ptr.* = incoming;
        return incoming;
    }

    pub fn takeChild(node: *Node, name: []const u8) ?*Node {
        return if (node.children.fetchRemove(name)) |entry| entry.value else null;
    }

    pub fn countRecursive(node: *const Node) usize {
        var count: usize = 1;
        var iterator = node.children.valueIterator();
        while (iterator.next()) |child| count += child.*.countRecursive();
        return count;
    }
};

fn buildMergedTree(allocator: Allocator) !void {
    const root = try Node.createRoot(allocator, "");
    defer root.destroy(allocator);
    const first = try Node.create(allocator, "etc", .directory, "/m1/system/etc");
    _ = try root.merge(allocator, first);
    const second = try Node.create(allocator, "etc", .directory, "/m2/system/etc");
    var second_owned = true;
    errdefer if (second_owned) second.destroy(allocator);
    _ = try second.merge(allocator, try Node.create(allocator, "a", .regular_file, "/m2/system/etc/a"));
    _ = try second.merge(allocator, try Node.create(allocator, "b", .regular_file, "/m2/system/etc/b"));
    second_owned = false;
    _ = try root.merge(allocator, second);
}

test "node creation and merge release ownership on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildMergedTree, .{});
}

test "node merge preserves first owner and merges directories" {
    const allocator = std.testing.allocator;
    const root = try Node.createRoot(allocator, "");
    defer root.destroy(allocator);
    const first = try Node.create(allocator, "etc", .directory, "/m1/system/etc");
    const first_file = try Node.create(allocator, "a", .regular_file, "/m1/system/etc/a");
    _ = try first.merge(allocator, first_file);
    _ = try root.merge(allocator, first);

    const second = try Node.create(allocator, "etc", .directory, "/m2/system/etc");
    const second_file = try Node.create(allocator, "b", .regular_file, "/m2/system/etc/b");
    _ = try second.merge(allocator, second_file);
    _ = try root.merge(allocator, second);

    const etc = root.children.get("etc").?;
    try std.testing.expectEqualStrings("/m1/system/etc", etc.module_path.?);
    try std.testing.expect(etc.children.contains("a"));
    try std.testing.expect(etc.children.contains("b"));
    try std.testing.expectEqual(@as(usize, 4), root.countRecursive());
}

test "file collision keeps first module" {
    const allocator = std.testing.allocator;
    const root = try Node.createRoot(allocator, "");
    defer root.destroy(allocator);
    _ = try root.merge(allocator, try Node.create(allocator, "build.prop", .regular_file, "/m1/build.prop"));
    _ = try root.merge(allocator, try Node.create(allocator, "build.prop", .whiteout, "/m2/build.prop"));
    const file = root.children.get("build.prop").?;
    try std.testing.expectEqual(.regular_file, file.file_type);
    try std.testing.expectEqualStrings("/m1/build.prop", file.module_path.?);
}
