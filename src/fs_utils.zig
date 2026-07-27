const std = @import("std");

pub const one_mib = 1024 * 1024;

pub fn cwd() std.Io.Dir {
    return .cwd();
}

pub fn terminate(buffer: []u8, value: []const u8) ![*:0]u8 {
    if (value.len >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..value.len], value);
    buffer[value.len] = 0;
    return @ptrCast(buffer.ptr);
}

pub fn exists(io: std.Io, path: []const u8) bool {
    cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn statNoFollow(io: std.Io, path: []const u8) ?std.Io.File.Stat {
    return cwd().statFile(io, path, .{ .follow_symlinks = false }) catch null;
}

pub fn isDirectory(io: std.Io, path: []const u8) bool {
    const stat = cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

pub fn childExists(allocator: std.mem.Allocator, io: std.Io, parent: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(allocator, &.{ parent, name });
    defer allocator.free(path);
    return exists(io, path);
}

pub fn childIsDirectory(allocator: std.mem.Allocator, io: std.Io, parent: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(allocator, &.{ parent, name });
    defer allocator.free(path);
    return isDirectory(io, path);
}

pub fn anyChildExists(allocator: std.mem.Allocator, io: std.Io, parent: []const u8, names: []const []const u8) !bool {
    for (names) |name| if (try childExists(allocator, io, parent, name)) return true;
    return false;
}

pub fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
    return cwd().readFileAlloc(io, path, allocator, .limited(max_bytes));
}

pub fn readChildFileAlloc(allocator: std.mem.Allocator, io: std.Io, parent: []const u8, name: []const u8, max_bytes: usize) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ parent, name });
    defer allocator.free(path);
    return readFileAlloc(allocator, io, path, max_bytes);
}

pub fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try cwd().createDirPath(io, parent);
}

pub fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    try ensureParent(io, path);
    try cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

test "filesystem helpers preserve missing and nested file semantics" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root_buffer[0..root_len], "nested", "file" });
    defer std.testing.allocator.free(path);

    try std.testing.expect(!exists(io, path));
    try writeFile(io, path, "value");
    try std.testing.expect(exists(io, path));
    const content = try readFileAlloc(std.testing.allocator, io, path, 16);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("value", content);
    try std.testing.expect(try childExists(std.testing.allocator, io, std.fs.path.dirname(path).?, "file"));
    try std.testing.expect(try anyChildExists(std.testing.allocator, io, std.fs.path.dirname(path).?, &.{ "missing", "file" }));
}

test "sentinel conversion is bounded and terminated" {
    var buffer: [5]u8 = undefined;
    const value = try terminate(&buffer, "path");
    try std.testing.expectEqualStrings("path", std.mem.span(value));
    try std.testing.expectError(error.NameTooLong, terminate(&buffer, "paths"));
}
