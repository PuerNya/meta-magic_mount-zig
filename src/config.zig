const std = @import("std");
const parser = @import("parser.zig");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");

const Allocator = std.mem.Allocator;

pub const CustomMount = struct {
    source: []const u8,
    target: []const u8,
};

pub const Payload = struct {
    mountsource: ?[]const u8 = null,
    partitions: ?[]const []const u8 = null,
    umount: ?bool = null,
    disable_umount: ?bool = null,
    ignoreList: ?[]const []const u8 = null,
    ignore_list: ?[]const []const u8 = null,
    customMounts: ?[]const CustomMount = null,
    custom_mounts: ?[]const CustomMount = null,

    pub fn ignores(payload: Payload) ?[]const []const u8 {
        return payload.ignoreList orelse payload.ignore_list;
    }

    pub fn mounts(payload: Payload) ?[]const CustomMount {
        return payload.customMounts orelse payload.custom_mounts;
    }
};

pub const Config = struct {
    mountsource: []u8,
    partitions: std.ArrayList([]u8) = .empty,
    umount: bool = false,

    pub fn initDefault(allocator: Allocator) !Config {
        return .{ .mountsource = try allocator.dupe(u8, "KSU") };
    }

    pub fn deinit(config: *Config, allocator: Allocator) void {
        allocator.free(config.mountsource);
        for (config.partitions.items) |partition| allocator.free(partition);
        config.partitions.deinit(allocator);
        config.* = undefined;
    }

    pub fn parse(allocator: Allocator, content: []const u8) !Config {
        var config = try initDefault(allocator);
        errdefer config.deinit(allocator);

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const equal = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidToml;
            const key = std.mem.trim(u8, line[0..equal], " \t");
            const value = std.mem.trim(u8, line[equal + 1 ..], " \t");

            if (std.mem.eql(u8, key, "mountsource")) {
                const parsed = try parseTomlString(allocator, value);
                allocator.free(config.mountsource);
                config.mountsource = parsed;
            } else if (std.mem.eql(u8, key, "umount")) {
                if (std.mem.eql(u8, value, "true")) config.umount = true else if (std.mem.eql(u8, value, "false")) config.umount = false else return error.InvalidToml;
            } else if (std.mem.eql(u8, key, "partitions")) {
                for (config.partitions.items) |partition| allocator.free(partition);
                config.partitions.clearRetainingCapacity();
                try parseStringArray(allocator, value, &config.partitions);
            }
        }
        return config;
    }

    pub fn apply(config: *Config, allocator: Allocator, payload: Payload) !void {
        if (payload.mountsource) |source| {
            const owned = try allocator.dupe(u8, source);
            allocator.free(config.mountsource);
            config.mountsource = owned;
        }
        if (payload.partitions) |partitions| {
            var replacement: std.ArrayList([]u8) = .empty;
            errdefer {
                for (replacement.items) |partition| allocator.free(partition);
                replacement.deinit(allocator);
            }
            try replacement.ensureTotalCapacityPrecise(allocator, partitions.len);
            for (partitions) |partition| replacement.appendAssumeCapacity(try allocator.dupe(u8, partition));
            for (config.partitions.items) |partition| allocator.free(partition);
            config.partitions.deinit(allocator);
            config.partitions = replacement;
        }
        if (payload.umount) |enabled| {
            config.umount = enabled;
        } else if (payload.disable_umount) |disabled| {
            config.umount = !disabled;
        }
    }

    pub fn writeToml(config: Config, allocator: Allocator) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();
        try output.writer.writeAll("mountsource = ");
        try writeTomlString(&output.writer, config.mountsource);
        try output.writer.writeAll("\npartitions = [");
        for (config.partitions.items, 0..) |partition, index| {
            if (index != 0) try output.writer.writeAll(", ");
            try writeTomlString(&output.writer, partition);
        }
        try output.writer.print("]\numount = {}\n", .{config.umount});
        return output.toOwnedSlice();
    }
};

fn parseTomlString(allocator: Allocator, raw: []const u8) ![]u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return error.InvalidToml;
    const content = raw[1 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, content, '\\') == null) return allocator.dupe(u8, content);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacityPrecise(allocator, content.len);
    var index: usize = 1;
    while (index < raw.len - 1) : (index += 1) {
        if (raw[index] != '\\') {
            try output.append(allocator, raw[index]);
            continue;
        }
        index += 1;
        if (index >= raw.len - 1) return error.InvalidToml;
        try output.append(allocator, switch (raw[index]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '"' => '"',
            '\\' => '\\',
            else => return error.InvalidToml,
        });
    }
    return output.toOwnedSlice(allocator);
}

fn writeTomlString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| switch (byte) {
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

fn parseStringArray(allocator: Allocator, raw: []const u8, output: *std.ArrayList([]u8)) !void {
    if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return error.InvalidToml;
    const content = raw[1 .. raw.len - 1];
    if (content.len != 0) try output.ensureTotalCapacityPrecise(allocator, output.items.len + std.mem.countScalar(u8, content, ',') + 1);
    var values = std.mem.splitScalar(u8, content, ',');
    while (values.next()) |raw_value| {
        const value = std.mem.trim(u8, raw_value, " \t");
        if (value.len == 0) continue;
        const parsed = try parseTomlString(allocator, value);
        errdefer allocator.free(parsed);
        output.appendAssumeCapacity(parsed);
    }
}

pub fn load(allocator: Allocator, io: std.Io, path: []const u8) !Config {
    const content = try fs.readFileAlloc(allocator, io, path, fs.one_mib);
    defer allocator.free(content);
    return Config.parse(allocator, content) catch Config.initDefault(allocator);
}

pub fn loadOrDefault(allocator: Allocator, io: std.Io, path: []const u8) !Config {
    return load(allocator, io, path) catch Config.initDefault(allocator);
}

pub fn save(config: Config, allocator: Allocator, io: std.Io, path: []const u8) !void {
    const content = try config.writeToml(allocator);
    defer allocator.free(content);
    try fs.writeFile(io, path, content);
}

pub fn decodeHex(allocator: Allocator, hex: []const u8) ![]u8 {
    if (hex.len % 2 != 0) return error.InvalidHex;
    const result = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(result);
    _ = std.fmt.hexToBytes(result, hex) catch return error.InvalidHex;
    return result;
}

pub fn payloadArg(args: []const [:0]const u8) ![]const u8 {
    var index: usize = 0;
    while (index + 1 < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--payload")) return args[index + 1];
    }
    return error.MissingPayload;
}

pub fn parsePayload(allocator: Allocator, json: []const u8) !std.json.Parsed(Payload) {
    return std.json.parseFromSlice(Payload, allocator, json, .{ .ignore_unknown_fields = true });
}

pub const CustomLists = struct {
    ignores: std.ArrayList([]const u8) = .empty,
    mounts: std.ArrayList(CustomMount) = .empty,

    pub fn deinit(lists: *CustomLists, allocator: Allocator) void {
        lists.ignores.deinit(allocator);
        lists.mounts.deinit(allocator);
        lists.* = undefined;
    }
};

pub fn splitCommands(allocator: Allocator, commands: []const parser.Command) !CustomLists {
    var lists: CustomLists = .{};
    errdefer lists.deinit(allocator);
    var ignore_count: usize = 0;
    for (commands) |command| switch (command) {
        .ignore => ignore_count += 1,
        .mount => {},
    };
    try lists.ignores.ensureTotalCapacityPrecise(allocator, ignore_count);
    try lists.mounts.ensureTotalCapacityPrecise(allocator, commands.len - ignore_count);
    for (commands) |command| switch (command) {
        .ignore => |source| lists.ignores.appendAssumeCapacity(source),
        .mount => |mount| lists.mounts.appendAssumeCapacity(.{ .source = mount.source(), .target = mount.target() }),
    };
    return lists;
}

fn writeCustomPath(writer: *std.Io.Writer, path: []const u8) !void {
    const has_whitespace = for (path) |byte| {
        if (std.ascii.isWhitespace(byte)) break true;
    } else false;
    if (has_whitespace) try writer.print("\"{s}\"", .{path}) else try writer.writeAll(path);
}

pub fn customListText(allocator: Allocator, ignores: []const []const u8, mounts: []const CustomMount) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    for (ignores) |path| {
        try output.writer.writeAll("ignore ");
        try writeCustomPath(&output.writer, path);
        try output.writer.writeByte('\n');
    }
    for (mounts) |mount| {
        try output.writer.writeAll("bind ");
        try writeCustomPath(&output.writer, mount.source);
        try output.writer.writeByte(' ');
        try writeCustomPath(&output.writer, mount.target);
        try output.writer.writeByte('\n');
    }
    return output.toOwnedSlice();
}

pub fn writeCustomList(allocator: Allocator, io: std.Io, path: []const u8, ignores: []const []const u8, mounts: []const CustomMount) !void {
    const content = try customListText(allocator, ignores, mounts);
    defer allocator.free(content);
    try fs.writeFile(io, path, content);
}

pub const ApiConfig = struct {
    moduledir: []const u8 = defs.module_path,
    mountsource: []const u8,
    partitions: []const []u8,
    umount: bool,
    disable_umount: bool,
    ignoreList: []const []const u8,
    customMounts: []const CustomMount,
};

test "config TOML parse and serialize" {
    const allocator = std.testing.allocator;
    var value = try Config.parse(allocator,
        \\mountsource = "APatch"
        \\partitions = ["vendor", "my_stock"]
        \\umount = true
    );
    defer value.deinit(allocator);
    try std.testing.expectEqualStrings("APatch", value.mountsource);
    try std.testing.expectEqual(@as(usize, 2), value.partitions.items.len);
    try std.testing.expect(value.umount);
    const encoded = try value.writeToml(allocator);
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "my_stock") != null);
}

test "payload aliases, priority and hex" {
    const allocator = std.testing.allocator;
    const decoded = try decodeHex(allocator, "74657374");
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("test", decoded);
    try std.testing.expectError(error.InvalidHex, decodeHex(allocator, "abc"));

    const parsed = try parsePayload(allocator, "{\"umount\":true,\"disable_umount\":true,\"ignore_list\":[\"/x\"]}");
    defer parsed.deinit();
    var config = try Config.initDefault(allocator);
    defer config.deinit(allocator);
    try config.apply(allocator, parsed.value);
    try std.testing.expect(config.umount);
    try std.testing.expectEqualStrings("/x", parsed.value.ignores().?[0]);
}

test "custom list quoting" {
    const allocator = std.testing.allocator;
    const text = try customListText(allocator, &.{"/system/app"}, &.{.{
        .source = "/data/local/test app",
        .target = "/system/priv-app",
    }});
    defer allocator.free(text);
    try std.testing.expectEqualStrings("ignore /system/app\nbind \"/data/local/test app\" /system/priv-app\n", text);
}

test "config and custom list filesystem round trip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const config_path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "nested", "config.toml" });
    defer allocator.free(config_path);
    const custom_path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "nested", "custom" });
    defer allocator.free(custom_path);
    var value = try Config.initDefault(allocator);
    defer value.deinit(allocator);
    value.umount = true;
    try value.partitions.append(allocator, try allocator.dupe(u8, "vendor"));
    try save(value, allocator, io, config_path);
    var loaded = try load(allocator, io, config_path);
    defer loaded.deinit(allocator);
    try std.testing.expect(loaded.umount);
    try std.testing.expectEqualStrings("vendor", loaded.partitions.items[0]);
    try writeCustomList(allocator, io, custom_path, &.{"/system/app"}, &.{});
    const custom = try std.Io.Dir.cwd().readFileAlloc(io, custom_path, allocator, .limited(1024));
    defer allocator.free(custom);
    try std.testing.expectEqualStrings("ignore /system/app\n", custom);
}

test "invalid readable TOML falls back and strings round trip escapes" {
    const allocator = std.testing.allocator;
    var config = try Config.parse(allocator, "mountsource = \"A\\\"B\"\npartitions = []\numount = false\n");
    defer config.deinit(allocator);
    try std.testing.expectEqualStrings("A\"B", config.mountsource);
    const text = try config.writeToml(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "A\\\"B") != null);
}
