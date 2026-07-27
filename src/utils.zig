const std = @import("std");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");
const ksu = @import("ksu.zig");

pub fn replaceDescription(allocator: std.mem.Allocator, property: []const u8, description: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var lines = std.mem.splitScalar(u8, property, '\n');
    var found = false;
    var first = true;
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        if (!first) try output.writer.writeByte('\n');
        first = false;
        if (std.mem.startsWith(u8, line, "description")) {
            try output.writer.print("description={s}", .{description});
            found = true;
        } else {
            try output.writer.writeAll(line);
        }
    }
    if (!found) {
        if (!first) try output.writer.writeByte('\n');
        try output.writer.print("description={s}", .{description});
    }
    try output.writer.writeByte('\n');
    return output.toOwnedSlice();
}

fn legacyUpdateDescription(allocator: std.mem.Allocator, io: std.Io, description: []const u8) !void {
    const old = try fs.readFileAlloc(allocator, io, defs.module_prop, fs.one_mib);
    defer allocator.free(old);
    const updated = try replaceDescription(allocator, old, description);
    defer allocator.free(updated);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, defs.module_prop, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, updated);
    try atomic.replace(io);
}

pub fn updateDescription(init: std.process.Init, status: ksu.Status, files: u32, symbols: u32) !void {
    const allocator = init.gpa;
    var description_buffer: [256]u8 = undefined;
    const description = try std.fmt.bufPrint(&description_buffer, "[😋 mount files/symbol {d}] An implementation of a metamodule using Magic Mount.", .{files + symbols});
    var environment = try init.environ_map.clone(allocator);
    defer environment.deinit();
    try environment.put("KSU_MODULE", defs.module_id);
    try environment.put("AP_MODULE", defs.module_id);
    const command = if (status.available) "ksud" else "apd";
    const argv = [_][]const u8{ command, "module", "config", "set", "override.description", description, "--temp" };
    const result = std.process.run(allocator, init.io, .{
        .argv = &argv,
        .environ_map = &environment,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch return legacyUpdateDescription(allocator, init.io, description);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) try legacyUpdateDescription(allocator, init.io, description);
}

test "description replacement is deterministic and preserves properties" {
    const allocator = std.testing.allocator;
    const output = try replaceDescription(allocator, "id=x\ndescription=old\nauthor=y\n", "new");
    defer allocator.free(output);
    try std.testing.expectEqualStrings("id=x\ndescription=new\nauthor=y\n", output);
}
