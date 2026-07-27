const std = @import("std");
const fs = @import("fs_utils.zig");

const Allocator = std.mem.Allocator;

pub const Mount = struct {
    storage: []u8,
    source_len: usize,

    pub fn source(mount: *const Mount) []const u8 {
        return mount.storage[0..mount.source_len];
    }

    pub fn target(mount: *const Mount) []const u8 {
        return mount.storage[mount.source_len..];
    }
};

pub const Command = union(enum) {
    mount: Mount,
    ignore: []u8,

    pub fn deinit(command: *Command, allocator: Allocator) void {
        switch (command.*) {
            .mount => |mount| allocator.free(mount.storage),
            .ignore => |source| allocator.free(source),
        }
        command.* = undefined;
    }
};

pub const CommandList = struct {
    items: std.ArrayList(Command) = .empty,

    pub fn deinit(list: *CommandList, allocator: Allocator) void {
        for (list.items.items) |*command| command.deinit(allocator);
        list.items.deinit(allocator);
        list.* = undefined;
    }
};

const Tokens = struct {
    values: [3][]const u8 = .{ "", "", "" },
};

fn tokenize(line: []const u8) Tokens {
    var result: Tokens = .{};
    var count: usize = 0;
    var index: usize = 0;
    while (index < line.len and count < result.values.len) {
        while (index < line.len and std.ascii.isWhitespace(line[index])) : (index += 1) {}
        if (index == line.len or line[index] == '#') break;

        const start = index;
        if (line[index] == '\'' or line[index] == '"') {
            const quote = line[index];
            index += 1;
            while (index < line.len and line[index] != quote) : (index += 1) {}
            if (index < line.len) index += 1;
        } else {
            while (index < line.len and !std.ascii.isWhitespace(line[index]) and line[index] != '#') : (index += 1) {}
        }
        result.values[count] = line[start..index];
        count += 1;
    }
    return result;
}

fn pathInput(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    var input = raw;
    const first_quote = raw[0] == '\'' or raw[0] == '"';
    const last_quote = raw[raw.len - 1] == '\'' or raw[raw.len - 1] == '"';
    if (first_quote != last_quote) return null;
    if (first_quote) {
        if (raw.len < 2 or raw[0] != raw[raw.len - 1]) return null;
        input = raw[1 .. raw.len - 1];
    }
    if (input.len == 0) return null;
    return input;
}

fn copyPath(destination: []u8, input: []const u8) usize {
    var length: usize = 0;
    for (input) |byte| {
        if (!std.ascii.isControl(byte)) {
            destination[length] = byte;
            length += 1;
        }
    }
    return length;
}

pub fn parsePath(allocator: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    const input = pathInput(raw) orelse return null;
    var result = try allocator.alloc(u8, input.len);
    errdefer allocator.free(result);
    const length = copyPath(result, input);
    if (length == 0) {
        allocator.free(result);
        return null;
    }
    if (length != result.len) result = try allocator.realloc(result, length);
    return result;
}

fn parseMount(allocator: Allocator, source_raw: []const u8, target_raw: []const u8) Allocator.Error!?Mount {
    const source_input = pathInput(source_raw) orelse return null;
    const target_input = pathInput(target_raw) orelse return null;
    var storage = try allocator.alloc(u8, source_input.len + target_input.len);
    errdefer allocator.free(storage);
    const source_len = copyPath(storage, source_input);
    if (source_len == 0) {
        allocator.free(storage);
        return null;
    }
    const target_len = copyPath(storage[source_len..], target_input);
    if (target_len == 0) {
        allocator.free(storage);
        return null;
    }
    const total_len = source_len + target_len;
    if (total_len != storage.len) storage = try allocator.realloc(storage, total_len);
    return .{ .storage = storage, .source_len = source_len };
}

pub fn parseLine(allocator: Allocator, line: []const u8) Allocator.Error!?Command {
    const tokens = tokenize(line);
    return parseCommandTokens(allocator, &tokens);
}

fn parseCommandTokens(allocator: Allocator, tokens: *const Tokens) Allocator.Error!?Command {
    if (tokens.values[1].len == 0) return null;
    if (std.mem.eql(u8, tokens.values[0], "ignore")) {
        const source = try parsePath(allocator, tokens.values[1]) orelse return null;
        return .{ .ignore = source };
    }
    if (std.mem.eql(u8, tokens.values[0], "bind")) {
        if (tokens.values[2].len == 0) return null;
        const mount = try parseMount(allocator, tokens.values[1], tokens.values[2]) orelse return null;
        return .{ .mount = mount };
    }
    return null;
}

pub fn includePath(allocator: Allocator, line: []const u8) Allocator.Error!?[]u8 {
    const tokens = tokenize(line);
    return includePathTokens(allocator, &tokens);
}

fn includePathTokens(allocator: Allocator, tokens: *const Tokens) Allocator.Error!?[]u8 {
    if (tokens.values[1].len == 0) return null;
    if (!std.mem.eql(u8, tokens.values[0], "file") and !std.mem.eql(u8, tokens.values[0], "add")) return null;
    return parsePath(allocator, tokens.values[1]);
}

pub fn parseText(allocator: Allocator, content: []const u8) Allocator.Error!CommandList {
    var result: CommandList = .{};
    errdefer result.deinit(allocator);
    if (content.len != 0) try result.items.ensureTotalCapacityPrecise(allocator, std.mem.countScalar(u8, content, '\n') + 1);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (try parseLine(allocator, line)) |value| {
            result.items.appendAssumeCapacity(value);
        }
    }
    return result;
}

pub const FileParser = struct {
    allocator: Allocator,
    io: std.Io,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    commands: CommandList = .{},

    pub fn init(allocator: Allocator, io: std.Io) FileParser {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(parser: *FileParser) void {
        var iterator = parser.visited.keyIterator();
        while (iterator.next()) |key| parser.allocator.free(key.*);
        parser.visited.deinit(parser.allocator);
        parser.commands.deinit(parser.allocator);
        parser.* = undefined;
    }

    pub fn parseFile(parser: *FileParser, path: []const u8) !void {
        const result = try parser.visited.getOrPut(parser.allocator, path);
        if (result.found_existing) return;
        var owned: ?[]u8 = null;
        errdefer {
            _ = parser.visited.remove(path);
            if (owned) |value| parser.allocator.free(value);
        }
        const owned_path = try parser.allocator.dupe(u8, path);
        owned = owned_path;
        result.key_ptr.* = owned_path;
        result.value_ptr.* = {};

        const content = fs.readFileAlloc(parser.allocator, parser.io, path, 16 * fs.one_mib) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parser.allocator.free(content);
        if (content.len != 0) try parser.commands.items.ensureUnusedCapacity(parser.allocator, std.mem.countScalar(u8, content, '\n') + 1);

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const tokens = tokenize(line);
            if (try includePathTokens(parser.allocator, &tokens)) |include| {
                defer parser.allocator.free(include);
                try parser.parseFile(include);
            } else if (try parseCommandTokens(parser.allocator, &tokens)) |value| {
                var command = value;
                errdefer command.deinit(parser.allocator);
                try parser.commands.items.append(parser.allocator, command);
            }
        }
    }
};

fn parseOwnedCommands(allocator: Allocator) !void {
    var commands = try parseText(allocator, "bind '/source path' /target\nignore /system/a\n");
    defer commands.deinit(allocator);
}

test "command parsing releases ownership on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseOwnedCommands, .{});
}

test "parse paths, bind, ignore, comments and malformed quotes" {
    const allocator = std.testing.allocator;
    const path = (try parsePath(allocator, "'/path with spaces'")) orelse unreachable;
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/path with spaces", path);
    try std.testing.expect((try parsePath(allocator, "'/mixed\"")) == null);

    var list = try parseText(allocator,
        \\# comment
        \\bind '/source path' "/target path" ignored
        \\ignore /system/app
        \\bad /ignored
    );
    defer list.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqualStrings("/source path", list.items.items[0].mount.source());
    try std.testing.expectEqualStrings("/target path", list.items.items[0].mount.target());
    try std.testing.expectEqualStrings("/system/app", list.items.items[1].ignore);
}

test "control characters are removed" {
    const allocator = std.testing.allocator;
    const path = (try parsePath(allocator, "/path\x00with\x01control")) orelse unreachable;
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/pathwithcontrol", path);

    var commands = try parseText(allocator, "bind /source\x00path /target\x01path\n");
    defer commands.deinit(allocator);
    try std.testing.expectEqualStrings("/sourcepath", commands.items.items[0].mount.source());
    try std.testing.expectEqualStrings("/targetpath", commands.items.items[0].mount.target());
}

fn parseRaceWorker(failed: *std.atomic.Value(bool)) void {
    for (0..1000) |_| {
        var list = parseText(std.heap.smp_allocator, "bind '/source path' /target\nignore /system/a\n") catch {
            failed.store(true, .release);
            return;
        };
        if (list.items.items.len != 2) failed.store(true, .release);
        list.deinit(std.heap.smp_allocator);
    }
}

test "parser is reentrant under concurrent pressure" {
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, parseRaceWorker, .{&failed});
    for (threads) |thread| thread.join();
    try std.testing.expect(!failed.load(.acquire));
}

test "large rule set stays within time and memory budgets" {
    const allocator = std.testing.allocator;
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    for (0..5000) |index| try input.writer.print("bind /source/{d} /target/{d}\n", .{ index, index });

    var memory: [2 * 1024 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    var list = try parseText(fixed.allocator(), input.written());
    defer list.deinit(fixed.allocator());
    const elapsed_ns = start.untilNow(std.testing.io).raw.toNanoseconds();
    try std.testing.expectEqual(@as(usize, 5000), list.items.items.len);
    try std.testing.expect(elapsed_ns < 5 * std.time.ns_per_s);
    try std.testing.expect(fixed.end_index <= memory.len);
}

test "file includes are recursive and cycle-safe" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const first = try std.fs.path.join(allocator, &.{ root, "first" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ root, "second" });
    defer allocator.free(second);
    const first_text = try std.fmt.allocPrint(allocator, "bind /a /b\nfile \"{s}\"\n", .{second});
    defer allocator.free(first_text);
    const second_text = try std.fmt.allocPrint(allocator, "ignore /c\nadd \"{s}\"\n", .{first});
    defer allocator.free(second_text);
    try temp.dir.writeFile(io, .{ .sub_path = "first", .data = first_text });
    try temp.dir.writeFile(io, .{ .sub_path = "second", .data = second_text });

    var file_parser = FileParser.init(allocator, io);
    defer file_parser.deinit();
    try file_parser.parseFile(first);
    try std.testing.expectEqual(@as(usize, 2), file_parser.commands.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), file_parser.visited.count());
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseFileOnce, .{first});
}

fn parseFileOnce(allocator: Allocator, path: []const u8) !void {
    var file_parser = FileParser.init(allocator, std.testing.io);
    defer file_parser.deinit();
    try file_parser.parseFile(path);
    if (file_parser.commands.items.items.len != 2 or file_parser.visited.count() != 2) return error.UnexpectedParseResult;
}
