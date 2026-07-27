const std = @import("std");
const config_mod = @import("config.zig");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");
const parser_mod = @import("parser.zig");
const scanner = @import("scanner.zig");
const bind_mount = @import("bind_mount.zig");
const ksu = @import("ksu.zig");
const linux = @import("linux.zig");
const magic_mount = @import("magic_mount.zig");
const unmount_mod = @import("unmount_list.zig");
const utils = @import("utils.zig");

fn writeJson(value: anytype, writer: *std.Io.Writer) !void {
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}

fn readCustom(allocator: std.mem.Allocator, io: std.Io) !struct {
    parser: parser_mod.FileParser,
    lists: config_mod.CustomLists,
} {
    var file_parser = parser_mod.FileParser.init(allocator, io);
    errdefer file_parser.deinit();
    try file_parser.parseFile(defs.custom_list_path);
    const lists = try config_mod.splitCommands(allocator, file_parser.commands.items.items);
    return .{ .parser = file_parser, .lists = lists };
}

pub fn showConfig(allocator: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer) !void {
    var config = try config_mod.loadOrDefault(allocator, io, defs.config_file);
    defer config.deinit(allocator);
    var custom = try readCustom(allocator, io);
    defer custom.parser.deinit();
    defer custom.lists.deinit(allocator);

    const api: config_mod.ApiConfig = .{
        .mountsource = config.mountsource,
        .partitions = config.partitions.items,
        .umount = config.umount,
        .disable_umount = !config.umount,
        .ignoreList = custom.lists.ignores.items,
        .customMounts = custom.lists.mounts.items,
    };
    try writeJson(api, writer);
}

pub fn saveConfig(allocator: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, writer: *std.Io.Writer) !void {
    const payload_hex = try config_mod.payloadArg(args);
    const payload_json = try config_mod.decodeHex(allocator, payload_hex);
    defer allocator.free(payload_json);
    const parsed = try config_mod.parsePayload(allocator, payload_json);
    defer parsed.deinit();

    var config = try config_mod.loadOrDefault(allocator, io, defs.config_file);
    defer config.deinit(allocator);
    try config.apply(allocator, parsed.value);
    try config_mod.save(config, allocator, io, defs.config_file);

    if (parsed.value.ignores() != null or parsed.value.mounts() != null) {
        var current = try readCustom(allocator, io);
        defer current.parser.deinit();
        defer current.lists.deinit(allocator);
        const ignores = parsed.value.ignores() orelse current.lists.ignores.items;
        const mounts = parsed.value.mounts() orelse current.lists.mounts.items;
        try config_mod.writeCustomList(allocator, io, defs.custom_list_path, ignores, mounts);
    }
    try writeJson(.{ .ok = true }, writer);
}

pub fn generateConfig(allocator: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer) !void {
    var config = try config_mod.Config.initDefault(allocator);
    defer config.deinit(allocator);
    try config_mod.save(config, allocator, io, defs.config_file);
    try config_mod.writeCustomList(allocator, io, defs.custom_list_path, &.{}, &.{});
    try writeJson(.{ .ok = true }, writer);
}

pub fn version(writer: *std.Io.Writer) !void {
    try writeJson(.{ .version = defs.version }, writer);
}

pub fn modules(allocator: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer) !void {
    var config = try config_mod.loadOrDefault(allocator, io, defs.config_file);
    defer config.deinit(allocator);
    var list = try scanner.listModules(allocator, io, defs.module_path, config.partitions.items);
    defer list.deinit(allocator);
    try writeJson(list.items.items, writer);
}

pub fn temporaryPath(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var random: [10]u8 = undefined;
    io.random(&random);
    var name: [10]u8 = undefined;
    for (random, 0..) |byte, index| name[index] = alphabet[byte % alphabet.len];
    return std.fs.path.join(allocator, &.{ "/mnt", &name });
}

fn cleanup(io: std.Io, path: []const u8) void {
    linux.unmountDetach(path) catch {};
    fs.cwd().deleteTree(io, path) catch {};
}

pub fn mountAll(init: std.process.Init) !magic_mount.Stats {
    if (init.environ_map.get("KSU_LATE_LOAD") != null and init.environ_map.get("KSU") != null) return error.UnsupportedLateLoad;
    const allocator = init.gpa;
    const io = init.io;
    var config = try config_mod.load(allocator, io, defs.config_file);
    defer config.deinit(allocator);
    const config_text = try config.writeToml(allocator);
    defer allocator.free(config_text);
    std.log.info("Magic Mount Starting\nconfig info:\n{s}", .{config_text});
    const current_context = try fs.readFileAlloc(allocator, io, "/proc/self/attr/current", 4096);
    defer allocator.free(current_context);
    std.log.debug("current selinux: {s}", .{current_context});
    var file_parser = parser_mod.FileParser.init(allocator, io);
    defer file_parser.deinit();
    try file_parser.parseFile(defs.custom_list_path);

    const status = ksu.detect();
    var unmounts = unmount_mod.UnmountList.init(allocator, io, config.umount and status.available and status.umount_supported);
    defer unmounts.deinit();
    const temp_path = try temporaryPath(allocator, io);
    defer allocator.free(temp_path);
    try fs.cwd().createDirPath(io, temp_path);
    errdefer fs.cwd().deleteTree(io, temp_path) catch {};
    try linux.mount(config.mountsource, temp_path, "tmpfs", 0);
    defer ksu.flushTryUmount(status, &unmounts) catch {};
    defer cleanup(io, temp_path);

    const stats = try magic_mount.run(
        allocator,
        io,
        temp_path,
        defs.module_path,
        config.mountsource,
        config.partitions.items,
        file_parser.commands.items.items,
        &unmounts,
    );
    try utils.updateDescription(init, status, stats.mounted_files, stats.mounted_symlinks);
    try bind_mount.run(allocator, io, file_parser.commands.items.items, temp_path, &unmounts);
    return stats;
}

test "temporary paths are random ten-character alphanumeric names" {
    const allocator = std.testing.allocator;
    var names = std.StringHashMap(void).init(allocator);
    defer {
        var iterator = names.keyIterator();
        while (iterator.next()) |name| allocator.free(name.*);
        names.deinit();
    }
    for (0..100) |_| {
        const path = try temporaryPath(allocator, std.testing.io);
        defer allocator.free(path);
        const name = std.fs.path.basename(path);
        try std.testing.expectEqual(@as(usize, 10), name.len);
        for (name) |byte| try std.testing.expect(std.ascii.isAlphanumeric(byte));
        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);
        try names.put(owned, {});
    }
    try std.testing.expectEqual(@as(usize, 100), names.count());
}
