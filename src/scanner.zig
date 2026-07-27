const std = @import("std");
const defs = @import("defs.zig");
const fs = @import("fs_utils.zig");

const Allocator = std.mem.Allocator;
const PropertySelection = enum { all, id_only };

pub fn validateModuleId(id: []const u8) !void {
    if (id.len < 2 or !std.ascii.isAlphabetic(id[0])) return error.InvalidModuleId;
    for (id[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return error.InvalidModuleId;
    }
}

const Properties = struct {
    id: ?[]u8 = null,
    name: ?[]u8 = null,
    version: ?[]u8 = null,
    author: ?[]u8 = null,
    description: ?[]u8 = null,

    const Field = enum { id, name, version, author, description };

    fn field(key: []const u8) ?Field {
        if (std.mem.eql(u8, key, "id")) return .id;
        if (std.mem.eql(u8, key, "name")) return .name;
        if (std.mem.eql(u8, key, "version")) return .version;
        if (std.mem.eql(u8, key, "author")) return .author;
        if (std.mem.eql(u8, key, "description")) return .description;
        return null;
    }

    fn slot(properties: *Properties, target: Field) *?[]u8 {
        return switch (target) {
            .id => &properties.id,
            .name => &properties.name,
            .version => &properties.version,
            .author => &properties.author,
            .description => &properties.description,
        };
    }

    fn put(properties: *Properties, allocator: Allocator, target: Field, value: []u8) void {
        const destination = properties.slot(target);
        if (destination.*) |old| allocator.free(old);
        destination.* = value;
    }

    fn get(properties: *const Properties, target: Field) ?[]const u8 {
        return switch (target) {
            .id => properties.id,
            .name => properties.name,
            .version => properties.version,
            .author => properties.author,
            .description => properties.description,
        };
    }

    fn take(properties: *Properties, target: Field) []u8 {
        const source = properties.slot(target);
        const value = source.*.?;
        source.* = null;
        return value;
    }

    fn complete(properties: *const Properties) bool {
        return properties.id != null and properties.name != null and properties.version != null and properties.author != null and properties.description != null;
    }

    fn deinit(properties: *Properties, allocator: Allocator) void {
        if (properties.id) |value| allocator.free(value);
        if (properties.name) |value| allocator.free(value);
        if (properties.version) |value| allocator.free(value);
        if (properties.author) |value| allocator.free(value);
        if (properties.description) |value| allocator.free(value);
        properties.* = undefined;
    }
};

fn decodeUnicodeEscape(input: []const u8, index: *usize) !u21 {
    if (index.* + 4 >= input.len) return error.InvalidUnicodeEscape;
    const first = std.fmt.parseUnsigned(u16, input[index.* + 1 .. index.* + 5], 16) catch return error.InvalidUnicodeEscape;
    if (first >= 0xD800 and first <= 0xDBFF) {
        if (index.* + 10 >= input.len or input[index.* + 5] != '\\' or input[index.* + 6] != 'u') return error.InvalidUnicodeEscape;
        const second = std.fmt.parseUnsigned(u16, input[index.* + 7 .. index.* + 11], 16) catch return error.InvalidUnicodeEscape;
        if (second < 0xDC00 or second > 0xDFFF) return error.InvalidUnicodeEscape;
        index.* += 10;
        return 0x10000 + ((@as(u21, first) - 0xD800) << 10) + (@as(u21, second) - 0xDC00);
    }
    if (first >= 0xDC00 and first <= 0xDFFF) return error.InvalidUnicodeEscape;
    index.* += 4;
    return first;
}

fn unescapeProperty(allocator: Allocator, input: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, input, '\\') == null) return allocator.dupe(u8, input);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacityPrecise(allocator, input.len);
    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        if (input[index] != '\\' or index + 1 == input.len) {
            try output.append(allocator, input[index]);
            continue;
        }
        index += 1;
        if (input[index] == 'u') {
            const codepoint = try decodeUnicodeEscape(input, &index);
            var encoded: [4]u8 = undefined;
            const encoded_len = try std.unicode.utf8Encode(codepoint, &encoded);
            try output.appendSlice(allocator, encoded[0..encoded_len]);
            continue;
        }
        try output.append(allocator, switch (input[index]) {
            't' => '\t',
            'r' => '\r',
            'n' => '\n',
            'f' => 0x0c,
            else => input[index],
        });
    }
    return output.toOwnedSlice(allocator);
}

fn parsePropertyLine(allocator: Allocator, result: *Properties, logical_line: []const u8, comptime selection: PropertySelection) !void {
    const line = std.mem.trim(u8, logical_line, " \t\r");
    if (line.len == 0 or line[0] == '#' or line[0] == '!') return;
    var split_at: ?usize = null;
    var escaped = false;
    for (line, 0..) |byte, index| {
        if (!escaped and (byte == '=' or byte == ':' or std.ascii.isWhitespace(byte))) {
            split_at = index;
            break;
        }
        escaped = !escaped and byte == '\\';
        if (byte != '\\') escaped = false;
    }
    const index = split_at orelse return;
    const raw_key = std.mem.trimEnd(u8, line[0..index], " \t");
    var value_start = index;
    while (value_start < line.len and std.ascii.isWhitespace(line[value_start])) : (value_start += 1) {}
    if (value_start < line.len and (line[value_start] == '=' or line[value_start] == ':')) value_start += 1;
    while (value_start < line.len and std.ascii.isWhitespace(line[value_start])) : (value_start += 1) {}
    const raw_value = line[value_start..];
    const target = if (std.mem.indexOfScalar(u8, raw_key, '\\') == null)
        Properties.field(raw_key)
    else target: {
        const key = try unescapeProperty(allocator, raw_key);
        defer allocator.free(key);
        break :target Properties.field(key);
    };
    const field = target orelse return;
    if (comptime selection == .id_only) if (field != .id) return;
    const value = try unescapeProperty(allocator, raw_value);
    errdefer allocator.free(value);
    result.put(allocator, field, value);
}

fn hasContinuation(line: []const u8) bool {
    var backslashes: usize = 0;
    var index = line.len;
    while (index > 0 and line[index - 1] == '\\') : (index -= 1) backslashes += 1;
    return backslashes % 2 == 1;
}

fn parseProperties(allocator: Allocator, content: []const u8, comptime selection: PropertySelection) !Properties {
    var result: Properties = .{};
    errdefer result.deinit(allocator);
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(allocator);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line_with_cr| {
        const raw_line = std.mem.trimEnd(u8, raw_line_with_cr, "\r");
        const continuation = hasContinuation(raw_line);
        if (logical.items.len == 0 and !continuation) {
            try parsePropertyLine(allocator, &result, raw_line, selection);
            continue;
        }
        const fragment = if (continuation) raw_line[0 .. raw_line.len - 1] else raw_line;
        try logical.appendSlice(allocator, if (logical.items.len == 0) fragment else std.mem.trimStart(u8, fragment, " \t"));
        if (continuation) continue;
        try parsePropertyLine(allocator, &result, logical.items, selection);
        logical.clearRetainingCapacity();
    }
    if (logical.items.len != 0) try parsePropertyLine(allocator, &result, logical.items, selection);
    return result;
}

pub fn validateModuleProperties(allocator: Allocator, content: []const u8) !void {
    var properties = try parseProperties(allocator, content, .id_only);
    defer properties.deinit(allocator);
    try validateModuleId(properties.id orelse return error.InvalidModuleId);
}

pub const Rules = struct {
    default_mode: []const u8,
    paths: struct {} = .{},
};

pub const AppModule = struct {
    id: []u8,
    name: []u8,
    version: []u8,
    author: []u8,
    description: []u8,
    mode: []const u8,
    is_mounted: bool,
    enabled: bool,
    source_path: []u8,
    rules: Rules,

    fn deinit(module: *AppModule, allocator: Allocator) void {
        allocator.free(module.id);
        allocator.free(module.name);
        allocator.free(module.version);
        allocator.free(module.author);
        allocator.free(module.description);
        allocator.free(module.source_path);
        module.* = undefined;
    }
};

pub const ModuleList = struct {
    items: std.ArrayList(AppModule) = .empty,

    pub fn deinit(list: *ModuleList, allocator: Allocator) void {
        for (list.items.items) |*module| module.deinit(allocator);
        list.items.deinit(allocator);
        list.* = undefined;
    }
};

fn lessThan(_: void, left: AppModule, right: AppModule) bool {
    return std.mem.order(u8, left.id, right.id) == .lt;
}

pub fn listModules(allocator: Allocator, io: std.Io, module_path: []const u8, extra: []const []u8) !ModuleList {
    var result: ModuleList = .{};
    errdefer result.deinit(allocator);
    var directory = std.Io.Dir.cwd().openDir(io, module_path, .{ .iterate = true }) catch return result;
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const path = try std.fs.path.join(allocator, &.{ module_path, entry.name });
        var keep_path = false;
        defer if (!keep_path) allocator.free(path);
        const content = fs.readChildFileAlloc(allocator, io, path, "module.prop", fs.one_mib) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer allocator.free(content);
        var properties = parseProperties(allocator, content, .all) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer properties.deinit(allocator);
        if (!properties.complete()) continue;
        validateModuleId(properties.id.?) catch continue;

        var has_mount_files = try fs.childIsDirectory(allocator, io, path, "system");
        if (!has_mount_files) for (extra) |partition| {
            if (try fs.childIsDirectory(allocator, io, path, partition)) {
                has_mount_files = true;
                break;
            }
        };
        const disabled = try fs.anyChildExists(allocator, io, path, &.{ defs.disable_file_name, defs.remove_file_name });
        const skip_mount = try fs.childExists(allocator, io, path, defs.skip_mount_file_name);
        const mounted = has_mount_files and !disabled and !skip_mount;
        const mode: []const u8 = if (mounted) "magic" else "ignore";

        var module: AppModule = .{
            .id = properties.take(.id),
            .name = properties.take(.name),
            .version = properties.take(.version),
            .author = properties.take(.author),
            .description = properties.take(.description),
            .mode = mode,
            .is_mounted = mounted,
            .enabled = !disabled,
            .source_path = path,
            .rules = .{ .default_mode = mode },
        };
        keep_path = true;
        errdefer module.deinit(allocator);
        try result.items.append(allocator, module);
    }
    std.mem.sort(AppModule, result.items.items, {}, lessThan);
    return result;
}

test "module id validation" {
    try validateModuleId("testModule");
    try validateModuleId("a.b-c_d");
    try std.testing.expectError(error.InvalidModuleId, validateModuleId("123test"));
    try std.testing.expectError(error.InvalidModuleId, validateModuleId("a"));
    try std.testing.expectError(error.InvalidModuleId, validateModuleId("test@test"));
}

test "properties parsing and escapes" {
    const allocator = std.testing.allocator;
    var properties = try parseProperties(allocator, "id=test\\-id\nname: Test\\ Module\n# ignored\n", .all);
    defer properties.deinit(allocator);
    try std.testing.expectEqualStrings("test-id", properties.get(.id).?);
    try std.testing.expectEqualStrings("Test Module", properties.get(.name).?);
}

test "properties support continuation and unicode escapes" {
    const allocator = std.testing.allocator;
    var properties = try parseProperties(allocator, "name = Hello\\\n  World\ndescription=Zig \\u4F60\\u597D \\uD83D\\uDE00\n", .all);
    defer properties.deinit(allocator);
    try std.testing.expectEqualStrings("HelloWorld", properties.get(.name).?);
    try std.testing.expectEqualStrings("Zig \xE4\xBD\xA0\xE5\xA5\xBD \xF0\x9F\x98\x80", properties.get(.description).?);
    try std.testing.expectError(error.InvalidUnicodeEscape, parseProperties(allocator, "id=bad\\u12\n", .all));
    try std.testing.expectError(error.InvalidUnicodeEscape, parseProperties(allocator, "id=bad\\uD83D\n", .all));
    try std.testing.expectError(error.InvalidUnicodeEscape, parseProperties(allocator, "id=bad\\uDE00\n", .all));
}

test "module property validation reuses Java properties semantics" {
    const allocator = std.testing.allocator;
    try validateModuleProperties(allocator, "identity=ignored\nid=test\\-module\n");
    try std.testing.expectError(error.InvalidModuleId, validateModuleProperties(allocator, "identity=not-an-id\n"));
    try std.testing.expectError(error.InvalidModuleId, validateModuleProperties(allocator, "id=../bad\n"));
}

test "module scanner reports mount states and stable ordering" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    const prop = "name=Test\nversion=1\nauthor=Tester\ndescription=Description\n";
    try temp.dir.createDirPath(io, "zmod/system");
    try temp.dir.writeFile(io, .{ .sub_path = "zmod/module.prop", .data = "id=zmod\n" ++ prop });
    try temp.dir.createDirPath(io, "amod/system");
    try temp.dir.writeFile(io, .{ .sub_path = "amod/module.prop", .data = "id=amod\n" ++ prop });
    try temp.dir.writeFile(io, .{ .sub_path = "amod/disable", .data = "" });
    try temp.dir.createDirPath(io, "bad/system");
    try temp.dir.writeFile(io, .{ .sub_path = "bad/module.prop", .data = "id=../bad\n" ++ prop });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    var modules = try listModules(allocator, io, path_buffer[0..path_len], &.{});
    defer modules.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), modules.items.items.len);
    try std.testing.expectEqualStrings("amod", modules.items.items[0].id);
    try std.testing.expect(!modules.items.items[0].enabled);
    try std.testing.expect(!modules.items.items[0].is_mounted);
    try std.testing.expect(modules.items.items[1].is_mounted);
}

fn scanModulesOnce(allocator: Allocator, path: []const u8) !void {
    var modules = try listModules(allocator, std.testing.io, path, &.{});
    defer modules.deinit(allocator);
    if (modules.items.items.len != 1) return error.UnexpectedModuleCount;
}

test "module scanner releases ownership on every allocation failure" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "module/system");
    try temp.dir.writeFile(io, .{
        .sub_path = "module/module.prop",
        .data = "id=module\nname=Test\nversion=1\nauthor=Tester\ndescription=Description\n",
    });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scanModulesOnce, .{path_buffer[0..path_len]});
}

const ScanRaceContext = struct {
    path: []const u8,
    failed: *std.atomic.Value(bool),
};

fn scanRaceWorker(context: ScanRaceContext) void {
    for (0..200) |_| {
        var modules = listModules(std.heap.smp_allocator, std.testing.io, context.path, &.{}) catch {
            context.failed.store(true, .release);
            return;
        };
        if (modules.items.items.len != 1 or !modules.items.items[0].is_mounted) context.failed.store(true, .release);
        modules.deinit(std.heap.smp_allocator);
    }
}

test "module scanner is reentrant and closes resources under concurrency" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try temp.dir.createDirPath(io, "module/system");
    try temp.dir.writeFile(io, .{
        .sub_path = "module/module.prop",
        .data = "id=module\nname=Test\nversion=1\nauthor=Tester\ndescription=Description\n",
    });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(io, &path_buffer);
    var failed: std.atomic.Value(bool) = .init(false);
    const context: ScanRaceContext = .{ .path = path_buffer[0..path_len], .failed = &failed };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, scanRaceWorker, .{context});
    for (threads) |thread| thread.join();
    try std.testing.expect(!failed.load(.acquire));
}
