const std = @import("std");
const fs = @import("fs_utils.zig");
const repository = @import("repository.zig");
const version = @import("version.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    const git_count = args[1];
    const target = args[2];
    if (!std.mem.eql(u8, target, "arm64") and !std.mem.eql(u8, target, "armv7") and !std.mem.eql(u8, target, "x86_64"))
        return error.InvalidTarget;
    const json = try std.fmt.allocPrint(init.gpa,
        \\{{
        \\  "version": "{s}",
        \\  "versionCode": {d},
        \\  "zipUrl": "{s}/releases/download/v{s}/magic_mount_zig-{s}-{s}-{s}.zip",
        \\  "changelog": "{s}/update/changelog.md"
        \\}}
        \\
    , .{ version.text, version.code, repository.url, version.text, version.text, git_count, target, repository.raw_master_url });
    defer init.gpa.free(json);
    const output_path = try std.fmt.allocPrint(init.gpa, "update/update-{s}.json", .{target});
    defer init.gpa.free(output_path);
    try fs.writeFile(init.io, output_path, json);
}
