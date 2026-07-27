const std = @import("std");
const builtin = @import("builtin");
const app = @import("app.zig");

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = logFn,
};

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    // Zig 0.17 emits a strong DWARF relocation for this weak symbol on x86_64 Debug.
    if (comptime builtin.abi == .android and !(builtin.cpu.arch == .x86_64 and builtin.mode == .Debug)) {
        var message_buffer: [2048:0]u8 = undefined;
        const message = std.fmt.bufPrint(message_buffer[0 .. message_buffer.len - 1], format, args) catch return;
        message_buffer[message.len] = 0;
        const priority: c_int = switch (level) {
            .debug => 3,
            .info => 4,
            .warn => 5,
            .err => 6,
        };
        const android_log_write = @extern(*const fn (c_int, [*:0]const u8, [*:0]const u8) callconv(.c) c_int, .{
            .name = "__android_log_write",
            .linkage = .weak,
        });
        if (android_log_write) |write| {
            _ = write(priority, "MagicMount", message_buffer[0..message.len :0]);
        } else {
            std.log.defaultLog(level, scope, format, args);
        }
    } else {
        std.log.defaultLog(level, scope, format, args);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &file_writer.interface;

    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "show-config")) {
            try app.showConfig(init.gpa, init.io, stdout);
        } else if (std.mem.eql(u8, args[1], "save-config")) {
            try app.saveConfig(init.gpa, init.io, args[2..], stdout);
        } else if (std.mem.eql(u8, args[1], "gen-config")) {
            try app.generateConfig(init.gpa, init.io, stdout);
        } else if (std.mem.eql(u8, args[1], "modules")) {
            try app.modules(init.gpa, init.io, stdout);
        } else if (std.mem.eql(u8, args[1], "version")) {
            try app.version(stdout);
        }
    } else {
        const stats = try app.mountAll(init);
        std.log.info("mounted files: {d}, mounted symlinks: {d}, ignored: {d}", .{
            stats.mounted_files,
            stats.mounted_symlinks,
            stats.ignored_files,
        });
    }
    try stdout.flush();
}
