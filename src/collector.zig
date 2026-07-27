const std = @import("std");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");
const node_mod = @import("node.zig");
const parser = @import("parser.zig");
const scanner = @import("scanner.zig");
const linux = @import("linux.zig");

const Allocator = std.mem.Allocator;
const Node = node_mod.Node;

const IgnoreIndex = struct {
    commands: []const parser.Command,
    paths: std.StringHashMap(void),
    indexed: bool,

    fn init(allocator: Allocator, commands: []const parser.Command) !IgnoreIndex {
        var ignore_count: usize = 0;
        for (commands) |command| switch (command) {
            .ignore => ignore_count += 1,
            .mount => {},
        };
        var result: IgnoreIndex = .{
            .commands = commands,
            .paths = .init(allocator),
            .indexed = ignore_count > 8,
        };
        errdefer result.paths.deinit();
        if (result.indexed) {
            try result.paths.ensureTotalCapacity(@intCast(ignore_count));
            for (commands) |command| switch (command) {
                .ignore => |source| result.paths.putAssumeCapacity(source, {}),
                .mount => {},
            };
        }
        return result;
    }

    fn deinit(index: *IgnoreIndex) void {
        index.paths.deinit();
        index.* = undefined;
    }

    fn contains(index: *const IgnoreIndex, path: []const u8) bool {
        if (std.mem.eql(u8, std.fs.path.basename(path), defs.replace_dir_file_name)) return true;
        if (index.indexed) return index.paths.contains(path);
        for (index.commands) |command| switch (command) {
            .ignore => |source| if (std.mem.eql(u8, source, path)) return true,
            .mount => {},
        };
        return false;
    }
};

fn mapKind(kind: std.Io.File.Kind) node_mod.FileType {
    return switch (kind) {
        .directory => .directory,
        .sym_link => .symlink,
        .file => .regular_file,
        .whiteout, .character_device => .whiteout,
        else => .whiteout,
    };
}

fn collectDirectory(allocator: Allocator, io: std.Io, parent: *Node, path: []const u8, ignores: *const IgnoreIndex) !bool {
    var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    var has_file = false;
    while (try iterator.next(io)) |entry| {
        const child_path = try std.fs.path.join(allocator, &.{ path, entry.name });
        defer allocator.free(child_path);
        if (parent.children.get(entry.name)) |existing| {
            if (existing.file_type == .directory and entry.kind == .directory) {
                has_file = (try collectDirectory(allocator, io, existing, child_path, ignores)) or existing.replace or has_file;
            }
            continue;
        }
        const stat = std.Io.Dir.cwd().statFile(io, child_path, .{ .follow_symlinks = false }) catch continue;
        const kind: node_mod.FileType = if (linux.isWhiteout(child_path)) .whiteout else mapKind(stat.kind);
        const child = try Node.create(allocator, entry.name, kind, child_path);
        var child_owned = true;
        errdefer if (child_owned) child.destroy(allocator);
        child.skip = ignores.contains(child_path);
        if (child.file_type == .directory) {
            const marker = try std.fs.path.join(allocator, &.{ child_path, defs.replace_dir_file_name });
            defer allocator.free(marker);
            child.replace = fs.exists(io, marker) or linux.isOpaque(child_path, defs.replace_dir_xattr);
        }
        child_owned = false;
        const inserted = try parent.merge(allocator, child);
        if (inserted.file_type == .directory) {
            has_file = (try collectDirectory(allocator, io, inserted, child_path, ignores)) or inserted.replace or has_file;
        } else {
            has_file = true;
        }
    }
    return has_file;
}

fn validModule(allocator: Allocator, io: std.Io, path: []const u8) !bool {
    const content = fs.readChildFileAlloc(allocator, io, path, "module.prop", fs.one_mib) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(content);
    try scanner.validateModuleProperties(allocator, content);
    return true;
}

fn relocate(allocator: Allocator, root: *Node, system: *Node, name: []const u8) !void {
    const child = system.takeChild(name) orelse return;
    _ = try root.merge(allocator, child);
}

pub fn collectModuleFiles(allocator: Allocator, io: std.Io, module_dir: []const u8, extra: []const []u8, commands: []const parser.Command) !?*Node {
    var ignores = try IgnoreIndex.init(allocator, commands);
    defer ignores.deinit();
    const root = try Node.createRoot(allocator, "");
    errdefer root.destroy(allocator);
    const system = try Node.createRoot(allocator, "system");
    var system_owned = true;
    errdefer if (system_owned) system.destroy(allocator);

    var modules = std.Io.Dir.cwd().openDir(io, module_dir, .{ .iterate = true }) catch {
        system.destroy(allocator);
        root.destroy(allocator);
        return null;
    };
    defer modules.close(io);
    var iterator = modules.iterate();
    var has_file = false;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const module_path = try std.fs.path.join(allocator, &.{ module_dir, entry.name });
        defer allocator.free(module_path);
        if (!try validModule(allocator, io, module_path)) continue;

        if (try fs.anyChildExists(allocator, io, module_path, &.{ defs.disable_file_name, defs.remove_file_name, defs.skip_mount_file_name })) continue;
        const module_system = try std.fs.path.join(allocator, &.{ module_path, "system" });
        defer allocator.free(module_system);
        if (!fs.isDirectory(io, module_system)) continue;
        has_file = (try collectDirectory(allocator, io, system, module_system, &ignores)) or has_file;
    }
    if (!has_file) {
        system.destroy(allocator);
        root.destroy(allocator);
        return null;
    }

    const builtin = [_]struct { name: []const u8, require_symlink: bool }{
        .{ .name = "vendor", .require_symlink = true },
        .{ .name = "system_ext", .require_symlink = true },
        .{ .name = "product", .require_symlink = true },
        .{ .name = "odm", .require_symlink = false },
    };
    for (builtin) |partition| {
        const root_path = try std.fs.path.join(allocator, &.{ "/", partition.name });
        defer allocator.free(root_path);
        const system_path = try std.fs.path.join(allocator, &.{ "/system", partition.name });
        defer allocator.free(system_path);
        const system_stat = fs.statNoFollow(io, system_path);
        if (fs.isDirectory(io, root_path) and (!partition.require_symlink or (system_stat != null and system_stat.?.kind == .sym_link))) try relocate(allocator, root, system, partition.name);
    }
    for (extra) |partition| {
        var is_builtin = std.mem.eql(u8, partition, "system");
        for (builtin) |item| if (std.mem.eql(u8, partition, item.name)) {
            is_builtin = true;
            break;
        };
        if (is_builtin) continue;
        const root_path = try std.fs.path.join(allocator, &.{ "/", partition });
        defer allocator.free(root_path);
        if (fs.isDirectory(io, root_path)) try relocate(allocator, root, system, partition);
    }
    system_owned = false;
    _ = try root.merge(allocator, system);
    return root;
}

test "collect modules filters markers and builds replace and ignore nodes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "valid/system/etc");
    try temp.dir.writeFile(io, .{ .sub_path = "valid/module.prop", .data = "id=valid\n" });
    try temp.dir.writeFile(io, .{ .sub_path = "valid/system/etc/a", .data = "a" });
    try temp.dir.writeFile(io, .{ .sub_path = "valid/system/etc/.replace", .data = "" });
    try temp.dir.createDirPath(io, "disabled/system");
    try temp.dir.writeFile(io, .{ .sub_path = "disabled/module.prop", .data = "id=disabled\n" });
    try temp.dir.writeFile(io, .{ .sub_path = "disabled/disable", .data = "" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    const root_path = path_buffer[0..path_len];
    const ignored_path = try std.fs.path.join(allocator, &.{ root_path, "valid", "system", "etc", "a" });
    defer allocator.free(ignored_path);
    var commands = [_]parser.Command{.{ .ignore = try allocator.dupe(u8, ignored_path) }};
    defer commands[0].deinit(allocator);

    const root = (try collectModuleFiles(allocator, io, root_path, &.{}, &commands)) orelse unreachable;
    defer root.destroy(allocator);
    const system = root.children.get("system").?;
    const etc = system.children.get("etc").?;
    try std.testing.expect(etc.replace);
    try std.testing.expect(etc.children.get("a").?.skip);
    try std.testing.expect(etc.children.get(".replace").?.skip);
    try std.testing.expectEqual(@as(usize, 5), root.countRecursive());
}

test "invalid module id aborts magic collection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "invalid/system");
    try temp.dir.writeFile(io, .{ .sub_path = "invalid/module.prop", .data = "id=../bad\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    try std.testing.expectError(error.InvalidModuleId, collectModuleFiles(allocator, io, path_buffer[0..path_len], &.{}, &.{}));
}

fn collectOnce(allocator: Allocator, path: []const u8) !void {
    const root = (try collectModuleFiles(allocator, std.testing.io, path, &.{}, &.{})) orelse return error.EmptyCollection;
    defer root.destroy(allocator);
}

test "collector releases ownership on every allocation failure" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "module/system/etc");
    try temp.dir.writeFile(io, .{ .sub_path = "module/module.prop", .data = "id=module\n" });
    try temp.dir.writeFile(io, .{ .sub_path = "module/system/etc/file", .data = "content" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, collectOnce, .{path_buffer[0..path_len]});
}
