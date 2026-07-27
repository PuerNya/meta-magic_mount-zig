const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs_utils.zig");

const cwd = fs.cwd;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 6 and std.mem.eql(u8, args[1], "--install")) {
        try installArtifact(init.gpa, init.io, args[2], args[3], args[4], args[5]);
        return;
    }
    if (args.len == 4 and std.mem.eql(u8, args[1], "--clean-output")) {
        try cleanPreviousProducts(init.io, args[2], args[3]);
        return;
    }
    if (args.len < 6 or (args.len - 4) % 2 != 0) {
        std.debug.print("package-target is required: arm64, armv7, or x86_64\n", .{});
        return error.InvalidArguments;
    }

    const stage = args[1];
    const archive = args[2];
    const module_prop = args[3];

    try cwd().createDirPath(init.io, std.fs.path.dirname(stage) orelse ".");
    try cwd().createDirPath(init.io, std.fs.path.dirname(archive) orelse ".");
    try removeObsoleteUniversalArchives(init.io);
    try cwd().deleteTree(init.io, stage);
    try cwd().createDirPath(init.io, stage);
    try copyTree(init.gpa, init.io, "module", stage, true);
    cwd().deleteFile(init.io, try std.fs.path.join(init.arena.allocator(), &.{ stage, ".gitignore" })) catch {};
    try cwd().writeFile(init.io, .{
        .sub_path = try std.fs.path.join(init.arena.allocator(), &.{ stage, "module.prop" }),
        .data = module_prop,
    });

    var index: usize = 4;
    while (index < args.len) : (index += 2) {
        const destination = try std.fs.path.join(init.arena.allocator(), &.{ stage, "bin", args[index], "magic_mount_zig" });
        try cwd().copyFile(args[index + 1], cwd(), destination, init.io, .{ .make_path = true, .replace = true });
    }

    try addChecksums(init.gpa, init.io, stage);
    cwd().deleteFile(init.io, archive) catch {};
    try createArchive(init.gpa, init.io, stage, archive);
}

fn installArtifact(allocator: std.mem.Allocator, io: std.Io, root: []const u8, binary_name: []const u8, module_prop: []const u8, artifact: []const u8) !void {
    const binary_path = try std.fs.path.join(allocator, &.{ root, "bin", binary_name });
    defer allocator.free(binary_path);
    const property_path = try std.fs.path.join(allocator, &.{ root, "module", "module.prop" });
    defer allocator.free(property_path);

    try fs.ensureParent(io, binary_path);
    try cwd().copyFile(artifact, cwd(), binary_path, io, .{ .make_path = true, .replace = true });
    try fs.writeFile(io, property_path, module_prop);
}

fn cleanPreviousProducts(io: std.Io, output_path: []const u8, current_prefix: []const u8) !void {
    var output = cwd().openDir(io, output_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer output.close(io);

    var iterator = output.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, ".temp-zig-")) {
            try output.deleteTree(io, entry.name);
            continue;
        }
        if (entry.kind != .file or !isProductArchive(entry.name)) continue;
        if (!std.mem.startsWith(u8, entry.name, current_prefix)) {
            try output.deleteFile(io, entry.name);
        }
    }
}

fn isProductArchive(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "magic_mount_zig-") and std.mem.endsWith(u8, name, ".zip");
}

fn removeObsoleteUniversalArchives(io: std.Io) !void {
    var output = try cwd().openDir(io, ".output", .{ .iterate = true });
    defer output.close(io);
    var iterator = output.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or
            !std.mem.startsWith(u8, entry.name, "magic_mount_zig-") or
            std.mem.indexOf(u8, entry.name, "-universal") == null or
            !std.mem.endsWith(u8, entry.name, ".zip")) continue;
        try output.deleteFile(io, entry.name);
    }
}

fn copyTree(allocator: std.mem.Allocator, io: std.Io, source: []const u8, destination: []const u8, skip_gitignore: bool) !void {
    try cwd().createDirPath(io, destination);
    var source_dir = try cwd().openDir(io, source, .{ .iterate = true });
    defer source_dir.close(io);
    var iterator = source_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (skip_gitignore and std.mem.eql(u8, entry.name, ".gitignore")) continue;
        const source_path = try std.fs.path.join(allocator, &.{ source, entry.name });
        defer allocator.free(source_path);
        const destination_path = try std.fs.path.join(allocator, &.{ destination, entry.name });
        defer allocator.free(destination_path);
        switch (entry.kind) {
            .directory => try copyTree(allocator, io, source_path, destination_path, false),
            .file => try cwd().copyFile(source_path, cwd(), destination_path, io, .{ .make_path = true, .replace = true }),
            else => {},
        }
    }
}

fn addChecksums(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) !void {
    var dir = try cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const path = try std.fs.path.join(allocator, &.{ directory, entry.name });
        defer allocator.free(path);
        switch (entry.kind) {
            .directory => try addChecksums(allocator, io, path),
            .file => {
                if (std.mem.endsWith(u8, path, ".sha256")) continue;
                var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                try hashFile(io, path, &digest);
                const encoded = std.fmt.bytesToHex(digest, .lower);
                const hash_path = try std.fmt.allocPrint(allocator, "{s}.sha256", .{path});
                defer allocator.free(hash_path);
                try cwd().writeFile(io, .{ .sub_path = hash_path, .data = &encoded });
            },
            else => {},
        }
    }
}

fn hashFile(io: std.Io, path: []const u8, digest: *[std.crypto.hash.sha2.Sha256.digest_length]u8) !void {
    var file = try cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const length = try file.readPositional(io, &.{&buffer}, offset);
        if (length == 0) break;
        hasher.update(buffer[0..length]);
        offset += length;
    }
    hasher.final(digest);
}

fn createArchive(allocator: std.mem.Allocator, io: std.Io, stage: []const u8, archive: []const u8) !void {
    var entries = try collectArchiveEntries(allocator, io, stage);
    defer {
        for (entries.items) |entry| allocator.free(entry);
        entries.deinit(allocator);
    }
    if (entries.items.len == 0) return error.EmptyArchive;

    const archive_dir = std.fs.path.dirname(archive) orelse ".";
    const archive_name = std.fs.path.basename(archive);
    const absolute_dir = try cwd().realPathFileAlloc(io, archive_dir, allocator);
    defer allocator.free(absolute_dir);
    const absolute_archive = try std.fs.path.join(allocator, &.{ absolute_dir, archive_name });
    defer allocator.free(absolute_archive);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    if (builtin.os.tag == .windows) {
        try argv.appendSlice(allocator, &.{ "tar", "-a", "-cf", absolute_archive, "-C", stage });
    } else {
        try argv.appendSlice(allocator, &.{ "zip", "-9", "-q", "-r", absolute_archive });
    }
    try argv.appendSlice(allocator, entries.items);
    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = if (builtin.os.tag == .windows) .inherit else .{ .path = stage },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("archive command failed: {s}\n", .{result.stderr});
            return error.ArchiveFailed;
        },
        else => return error.ArchiveFailed,
    }
}

fn collectArchiveEntries(allocator: std.mem.Allocator, io: std.Io, stage: []const u8) !std.ArrayList([]const u8) {
    var stage_dir = try cwd().openDir(io, stage, .{ .iterate = true });
    defer stage_dir.close(io);
    var entries: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry);
        entries.deinit(allocator);
    }
    var iterator = stage_dir.iterate();
    while (try iterator.next(io)) |entry| switch (entry.kind) {
        .file, .directory => {
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try entries.append(allocator, name);
        },
        else => {},
    };
    std.mem.sort([]const u8, entries.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    return entries;
}

test "product cleanup removes stale archives and staging only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();

    try temp.dir.createDirPath(io, ".output/.temp-zig-release/bin");
    try temp.dir.writeFile(io, .{ .sub_path = ".output/magic_mount_zig-0.9.0-9-arm64.zip", .data = "stale" });
    try temp.dir.writeFile(io, .{ .sub_path = ".output/magic_mount_zig-1.0.0-1-arm64.zip", .data = "current" });
    try temp.dir.writeFile(io, .{ .sub_path = ".output/notes.txt", .data = "unrelated" });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const output_path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], ".output" });
    defer allocator.free(output_path);
    try cleanPreviousProducts(io, output_path, "magic_mount_zig-1.0.0-1-");

    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, ".output/.temp-zig-release", .{}));
    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, ".output/magic_mount_zig-0.9.0-9-arm64.zip", .{}));
    _ = try temp.dir.statFile(io, ".output/magic_mount_zig-1.0.0-1-arm64.zip", .{});
    _ = try temp.dir.statFile(io, ".output/notes.txt", .{});
}

test "archive inputs are sorted root entries without a dot parent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();

    try temp.dir.createDirPath(io, "stage/webroot");
    try temp.dir.createDirPath(io, "stage/bin");
    try temp.dir.writeFile(io, .{ .sub_path = "stage/module.prop", .data = "id=test\n" });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const stage = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "stage" });
    defer allocator.free(stage);

    var entries = try collectArchiveEntries(allocator, io, stage);
    defer {
        for (entries.items) |entry| allocator.free(entry);
        entries.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 3), entries.items.len);
    try std.testing.expectEqualStrings("bin", entries.items[0]);
    try std.testing.expectEqualStrings("module.prop", entries.items[1]);
    try std.testing.expectEqualStrings("webroot", entries.items[2]);
    for (entries.items) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry, "."));
        try std.testing.expect(!std.mem.startsWith(u8, entry, "./"));
    }
}
