const std = @import("std");
const collector = @import("collector.zig");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");
const linux = @import("linux.zig");
const node_mod = @import("node.zig");
const parser = @import("parser.zig");
const unmount_mod = @import("unmount_list.zig");

const Allocator = std.mem.Allocator;
const Node = node_mod.Node;

pub const Stats = struct {
    mounted_files: u32 = 0,
    mounted_symlinks: u32 = 0,
    ignored_files: u32 = 0,
};

fn join(allocator: Allocator, parent: []const u8, name: []const u8) ![]u8 {
    if (name.len == 0) return allocator.dupe(u8, parent);
    return std.fs.path.join(allocator, &.{ parent, name });
}

fn kindMatches(kind: std.Io.File.Kind, node_type: node_mod.FileType) bool {
    return switch (node_type) {
        .regular_file => kind == .file,
        .directory => kind == .directory,
        .symlink => kind == .sym_link,
        .whiteout => kind == .whiteout or kind == .character_device,
    };
}

pub fn needsTmpfs(node_type: node_mod.FileType, real_kind: ?std.Io.File.Kind) bool {
    return switch (node_type) {
        .symlink => true,
        .whiteout => real_kind != null,
        else => real_kind == null or !kindMatches(real_kind.?, node_type) or real_kind.? == .sym_link,
    };
}

fn createEmpty(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
}

fn cloneSymlink(io: std.Io, source: []const u8, target: []const u8) !void {
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.Io.Dir.cwd().readLink(io, source, &link_buffer);
    try std.Io.Dir.cwd().symLink(io, link_buffer[0..length], target, .{});
    var context_buffer: [1024]u8 = undefined;
    const context = linux.getXattr(&context_buffer, source, defs.selinux_xattr) catch return;
    try linux.setXattr(target, defs.selinux_xattr, context);
}

pub fn mirror(allocator: Allocator, io: std.Io, source: []const u8, target: []const u8) !void {
    const stat = fs.statNoFollow(io, source) orelse return error.SourceMissing;
    switch (stat.kind) {
        .file => {
            try createEmpty(io, target);
            try linux.bindMount(source, target);
        },
        .directory => {
            try std.Io.Dir.cwd().createDirPath(io, target);
            try linux.copyMetadata(source, target, defs.selinux_xattr);
            var directory = try std.Io.Dir.cwd().openDir(io, source, .{ .iterate = true });
            defer directory.close(io);
            var iterator = directory.iterate();
            while (try iterator.next(io)) |entry| {
                const child_source = try join(allocator, source, entry.name);
                defer allocator.free(child_source);
                const child_target = try join(allocator, target, entry.name);
                defer allocator.free(child_target);
                try mirror(allocator, io, child_source, child_target);
            }
        },
        .sym_link => try cloneSymlink(io, source, target),
        else => return error.UnsupportedMirrorType,
    }
}

const Engine = struct {
    allocator: Allocator,
    io: std.Io,
    unmounts: *unmount_mod.UnmountList,
    stats: Stats = .{},

    fn regularFile(engine: *Engine, node: *Node, path: []const u8, work_path: []const u8, has_tmpfs: bool) !void {
        const module_path = node.module_path orelse return error.MissingModuleOwner;
        const target = if (has_tmpfs) work_path else path;
        if (has_tmpfs) try createEmpty(engine.io, target);
        try linux.bindMount(module_path, target);
        errdefer linux.unmountDetach(target) catch {};
        try linux.remountReadonly(target);
        if (!std.mem.startsWith(u8, target, "/mnt")) try engine.unmounts.add(target);
        engine.stats.mounted_files += 1;
    }

    fn symlink(engine: *Engine, node: *Node, work_path: []const u8) !void {
        const module_path = node.module_path orelse return error.MissingModuleOwner;
        try cloneSymlink(engine.io, module_path, work_path);
        engine.stats.mounted_symlinks += 1;
    }

    fn doMount(engine: *Engine, node: *Node, parent_path: []const u8, work_parent: []const u8, inherited_tmpfs: bool) anyerror!void {
        const path = try join(engine.allocator, parent_path, node.name);
        defer engine.allocator.free(path);
        const work_path = try join(engine.allocator, work_parent, node.name);
        defer engine.allocator.free(work_path);
        try engine.mountAt(node, path, work_path, inherited_tmpfs);
    }

    fn mountAt(engine: *Engine, node: *Node, path: []const u8, work_path: []const u8, inherited_tmpfs: bool) anyerror!void {
        switch (node.file_type) {
            .regular_file => try engine.regularFile(node, path, work_path, inherited_tmpfs),
            .symlink => try engine.symlink(node, work_path),
            .whiteout => {},
            .directory => try engine.directory(node, path, work_path, inherited_tmpfs),
        }
    }

    fn mountExisting(engine: *Engine, node: *Node, path: []const u8, work_parent: []const u8, has_tmpfs: bool) anyerror!void {
        if (!has_tmpfs and (node.file_type == .regular_file or node.file_type == .whiteout)) {
            return engine.mountAt(node, path, path, false);
        }
        const work_path = try join(engine.allocator, work_parent, node.name);
        defer engine.allocator.free(work_path);
        try engine.mountAt(node, path, work_path, has_tmpfs);
    }

    fn directory(engine: *Engine, node: *Node, path: []const u8, work_path: []const u8, inherited_tmpfs: bool) anyerror!void {
        const path_stat = fs.statNoFollow(engine.io, path);
        var local_tmpfs = !inherited_tmpfs and node.replace and node.module_path != null;
        if (!inherited_tmpfs and !local_tmpfs) {
            var iterator = node.children.iterator();
            while (iterator.next()) |entry| {
                const child = entry.value_ptr.*;
                const real_path = try join(engine.allocator, path, child.name);
                defer engine.allocator.free(real_path);
                const real_stat = fs.statNoFollow(engine.io, real_path);
                const needed = needsTmpfs(child.file_type, if (real_stat) |stat| stat.kind else null);
                if (needed) {
                    if (node.module_path == null) {
                        child.skip = true;
                        engine.stats.ignored_files += 1;
                        continue;
                    }
                    local_tmpfs = true;
                    break;
                }
            }
        }
        const has_tmpfs = inherited_tmpfs or local_tmpfs;
        if (has_tmpfs) {
            try std.Io.Dir.cwd().createDirPath(engine.io, work_path);
            const metadata_source = if (path_stat != null) path else node.module_path orelse return error.MissingMetadataSource;
            try linux.copyMetadata(metadata_source, work_path, defs.selinux_xattr);
        }
        if (local_tmpfs) try linux.bindMount(work_path, work_path);
        errdefer if (local_tmpfs) linux.unmountDetach(work_path) catch {};

        if (path_stat) |stat| if (stat.kind == .directory and !node.replace) {
            var real_directory = try std.Io.Dir.cwd().openDir(engine.io, path, .{ .iterate = true });
            defer real_directory.close(engine.io);
            var real_iterator = real_directory.iterate();
            while (try real_iterator.next(engine.io)) |entry| {
                if (node.children.get(entry.name)) |child| {
                    child.seen = true;
                    if (child.skip) continue;
                    const real_child = try join(engine.allocator, path, entry.name);
                    defer engine.allocator.free(real_child);
                    engine.mountExisting(child, real_child, work_path, has_tmpfs) catch |err| {
                        if (has_tmpfs) return err;
                        engine.stats.ignored_files += 1;
                    };
                } else if (has_tmpfs) {
                    const real_child = try join(engine.allocator, path, entry.name);
                    defer engine.allocator.free(real_child);
                    const work_child = try join(engine.allocator, work_path, entry.name);
                    defer engine.allocator.free(work_child);
                    try mirror(engine.allocator, engine.io, real_child, work_child);
                }
            }
        };

        var children = node.children.iterator();
        while (children.next()) |entry| {
            const child = entry.value_ptr.*;
            if (child.skip or child.seen) continue;
            engine.doMount(child, path, work_path, has_tmpfs) catch |err| {
                if (has_tmpfs) return err;
                engine.stats.ignored_files += 1;
            };
        }

        if (node.replace and node.module_path == null) return error.RootReplace;
        if (local_tmpfs) {
            try linux.remountReadonly(work_path);
            try linux.moveMount(work_path, path);
            linux.makePrivate(path) catch {};
            engine.unmounts.add(path) catch |err| {
                linux.unmountDetach(path) catch {};
                return err;
            };
        }
    }
};

pub fn run(allocator: Allocator, io: std.Io, temp_path: []const u8, module_dir: []const u8, mount_source: []const u8, extra: []const []u8, commands: []const parser.Command, unmounts: *unmount_mod.UnmountList) !Stats {
    const root = (try collector.collectModuleFiles(allocator, io, module_dir, extra, commands)) orelse return .{};
    defer root.destroy(allocator);
    const work_dir = try join(allocator, temp_path, "workdir");
    defer allocator.free(work_dir);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);
    try linux.mount(mount_source, work_dir, "tmpfs", 0);
    errdefer linux.unmountDetach(work_dir) catch {};
    try linux.makePrivate(work_dir);
    var engine: Engine = .{ .allocator = allocator, .io = io, .unmounts = unmounts };
    try engine.directory(root, "/", work_dir, false);
    return engine.stats;
}

test "tmpfs decisions cover missing, type mismatch, symlink and whiteout" {
    try std.testing.expect(!needsTmpfs(.regular_file, .file));
    try std.testing.expect(needsTmpfs(.regular_file, null));
    try std.testing.expect(needsTmpfs(.regular_file, .directory));
    try std.testing.expect(needsTmpfs(.directory, .sym_link));
    try std.testing.expect(needsTmpfs(.symlink, null));
    try std.testing.expect(needsTmpfs(.whiteout, .file));
    try std.testing.expect(!needsTmpfs(.whiteout, null));
}
