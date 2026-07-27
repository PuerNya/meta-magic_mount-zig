const std = @import("std");
const fs = @import("fs_utils.zig");
const linux = @import("linux.zig");
const magic = @import("magic_mount.zig");
const parser = @import("parser.zig");
const unmount_mod = @import("unmount_list.zig");

const Allocator = std.mem.Allocator;

pub fn validateTarget(target: []const u8) !void {
    if (!std.fs.path.isAbsolute(target)) return error.InvalidTarget;
    var components = std.mem.splitAny(u8, target, "/\\");
    while (components.next()) |component| if (std.mem.eql(u8, component, "..")) return error.InvalidTarget;
}

pub const MirrorPaths = struct {
    ancestor: []u8,
    relative: []const u8,

    pub fn deinit(paths: *MirrorPaths, allocator: Allocator) void {
        allocator.free(paths.ancestor);
        paths.* = undefined;
    }
};

fn canonicalPath(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(io, path, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

pub fn mirrorPaths(allocator: Allocator, io: std.Io, target: []const u8) !MirrorPaths {
    try validateTarget(target);
    var ancestor = std.fs.path.dirname(target) orelse return error.TargetHasNoParent;
    while (true) {
        _ = std.Io.Dir.cwd().statFile(io, ancestor, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                const parent = std.fs.path.dirname(ancestor) orelse return error.NoExistingAncestor;
                if (std.mem.eql(u8, parent, ancestor)) return error.NoExistingAncestor;
                ancestor = parent;
                continue;
            },
            else => return err,
        };
        break;
    }
    std.log.debug("bind mirror target={s}, existing ancestor={s}", .{ target, ancestor });
    const canonical = try canonicalPath(allocator, io, ancestor);
    errdefer allocator.free(canonical);
    if (std.mem.eql(u8, canonical, "/") or std.fs.path.dirname(canonical) == null) return error.RefuseRootMirror;
    var relative = target[ancestor.len..];
    relative = std.mem.trimStart(u8, relative, "/\\");
    if (relative.len == 0) return error.TargetAlreadyExists;
    return .{
        .ancestor = canonical,
        .relative = relative,
    };
}

fn validateMirrorTree(allocator: Allocator, io: std.Io, path: []const u8) !void {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    switch (stat.kind) {
        .file, .sym_link => {},
        .directory => {
            var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer directory.close(io);
            var iterator = directory.iterate();
            while (try iterator.next(io)) |entry| {
                const child = try std.fs.path.join(allocator, &.{ path, entry.name });
                defer allocator.free(child);
                try validateMirrorTree(allocator, io, child);
            }
        },
        else => return error.UnsupportedMirrorType,
    }
}

fn mountReadonly(source: []const u8, target: []const u8) !void {
    try linux.bindMount(source, target);
    linux.remountReadonly(target) catch |err| {
        linux.unmountDetach(target) catch {};
        return err;
    };
}

fn mountMissing(allocator: Allocator, io: std.Io, source: []const u8, target: []const u8, temp_root: []const u8) ![]u8 {
    var paths = try mirrorPaths(allocator, io, target);
    errdefer paths.deinit(allocator);
    const slash = std.mem.indexOfScalar(u8, paths.relative, '/') orelse paths.relative.len;
    const first = paths.relative[0..slash];
    const first_path = try std.fs.path.join(allocator, &.{ paths.ancestor, first });
    defer allocator.free(first_path);
    if (std.Io.Dir.cwd().statFile(io, first_path, .{ .follow_symlinks = false })) |_| return error.TargetChanged else |_| {}

    var ancestor_dir = try std.Io.Dir.cwd().openDir(io, paths.ancestor, .{ .iterate = true });
    defer ancestor_dir.close(io);
    var validation_iterator = ancestor_dir.iterate();
    while (try validation_iterator.next(io)) |entry| {
        const entry_path = try std.fs.path.join(allocator, &.{ paths.ancestor, entry.name });
        defer allocator.free(entry_path);
        try validateMirrorTree(allocator, io, entry_path);
    }

    var random: [8]u8 = undefined;
    io.random(&random);
    var name_buffer: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "bind-{x}", .{random});
    const workdir = try std.fs.path.join(allocator, &.{ temp_root, name });
    defer allocator.free(workdir);
    try std.Io.Dir.cwd().createDirPath(io, workdir);
    try linux.bindMount(workdir, workdir);
    errdefer linux.unmountDetach(workdir) catch {};

    var mirror_iterator = ancestor_dir.iterate();
    while (try mirror_iterator.next(io)) |entry| {
        const entry_path = try std.fs.path.join(allocator, &.{ paths.ancestor, entry.name });
        defer allocator.free(entry_path);
        const mirror_path = try std.fs.path.join(allocator, &.{ workdir, entry.name });
        defer allocator.free(mirror_path);
        try magic.mirror(allocator, io, entry_path, mirror_path);
    }
    const mirror_target = try std.fs.path.join(allocator, &.{ workdir, paths.relative });
    defer allocator.free(mirror_target);
    const source_stat = try std.Io.Dir.cwd().statFile(io, source, .{});
    if (source_stat.kind == .directory) {
        try std.Io.Dir.cwd().createDirPath(io, mirror_target);
    } else {
        try fs.ensureParent(io, mirror_target);
        var file = try std.Io.Dir.cwd().createFile(io, mirror_target, .{ .exclusive = true });
        file.close(io);
    }
    try mountReadonly(source, mirror_target);
    try linux.remountReadonly(workdir);
    try linux.moveMount(workdir, paths.ancestor);
    return paths.ancestor;
}

fn mountTarget(allocator: Allocator, io: std.Io, source: []const u8, target: []const u8, temp_root: []const u8) ![]u8 {
    if (std.Io.Dir.cwd().statFile(io, target, .{})) |_| {
        const canonical = try canonicalPath(allocator, io, target);
        errdefer allocator.free(canonical);
        try mountReadonly(source, canonical);
        return canonical;
    } else |err| switch (err) {
        error.FileNotFound => return mountMissing(allocator, io, source, target, temp_root),
        else => return err,
    }
}

pub fn run(allocator: Allocator, io: std.Io, commands: []const parser.Command, temp_root: []const u8, unmounts: *unmount_mod.UnmountList) !void {
    for (commands) |command| switch (command) {
        .ignore => {},
        .mount => |item| {
            const source = item.source();
            if (!fs.exists(io, source)) continue;
            const mounted_target = try mountTarget(allocator, io, source, item.target(), temp_root);
            defer allocator.free(mounted_target);
            unmounts.add(mounted_target) catch |err| {
                linux.unmountDetach(mounted_target) catch {};
                return err;
            };
        },
    };
}

test "bind target validation rejects traversal and root" {
    try validateTarget("/system/bin/sh");
    try std.testing.expectError(error.InvalidTarget, validateTarget("system/bin/sh"));
    try std.testing.expectError(error.InvalidTarget, validateTarget("/system/../data"));
}

test "missing target resolves nearest existing non-root ancestor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "ancestor");
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const target = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "ancestor", "missing", "target" });
    defer allocator.free(target);
    var paths = try mirrorPaths(allocator, io, target);
    defer paths.deinit(allocator);
    const expected = try std.fs.path.join(allocator, &.{ "missing", "target" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, paths.relative);
    try std.testing.expect(std.mem.endsWith(u8, paths.ancestor, "ancestor"));
}
