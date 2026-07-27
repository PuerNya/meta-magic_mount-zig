const std = @import("std");
const node_mod = @import("node.zig");
const parser = @import("parser.zig");

fn populateNodes(allocator: std.mem.Allocator, parent: *node_mod.Node, count: usize) !void {
    for (0..count) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "file-{d}", .{index});
        _ = try parent.merge(allocator, try node_mod.Node.create(allocator, name, .regular_file, "/module/file"));
    }
}

fn populatedDirectory(allocator: std.mem.Allocator, count: usize) !*node_mod.Node {
    const directory = try node_mod.Node.createRoot(allocator, "shared");
    errdefer directory.destroy(allocator);
    try populateNodes(allocator, directory, count);
    return directory;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    for (0..20_000) |index| try input.writer.print("bind /source/{d} /target/{d}\n", .{ index, index });

    const parse_memory = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(parse_memory);
    var parse_fixed = std.heap.FixedBufferAllocator.init(parse_memory);
    const parse_start = std.Io.Clock.Timestamp.now(init.io, .awake);
    var commands = try parser.parseText(parse_fixed.allocator(), input.written());
    const parse_ns = parse_start.untilNow(init.io).raw.toNanoseconds();
    const parse_bytes = parse_fixed.end_index;
    const command_count = commands.items.items.len;
    commands.deinit(parse_fixed.allocator());

    const tree_memory = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(tree_memory);
    var tree_fixed = std.heap.FixedBufferAllocator.init(tree_memory);
    const tree_allocator = tree_fixed.allocator();
    const tree_start = std.Io.Clock.Timestamp.now(init.io, .awake);
    const root = try node_mod.Node.createRoot(tree_allocator, "");
    errdefer root.destroy(tree_allocator);
    try populateNodes(tree_allocator, root, 5_000);
    const tree_ns = tree_start.untilNow(init.io).raw.toNanoseconds();
    const tree_bytes = tree_fixed.end_index;
    const node_count = root.countRecursive();
    root.destroy(tree_allocator);

    const merge_memory = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(merge_memory);
    var merge_fixed = std.heap.FixedBufferAllocator.init(merge_memory);
    const merge_allocator = merge_fixed.allocator();
    const merge_root = try node_mod.Node.createRoot(merge_allocator, "");
    errdefer merge_root.destroy(merge_allocator);
    _ = try merge_root.merge(merge_allocator, try node_mod.Node.createRoot(merge_allocator, "shared"));
    const incoming = try populatedDirectory(merge_allocator, 5_000);
    const merge_start = std.Io.Clock.Timestamp.now(init.io, .awake);
    _ = try merge_root.merge(merge_allocator, incoming);
    const merge_ns = merge_start.untilNow(init.io).raw.toNanoseconds();
    const merge_bytes = merge_fixed.end_index;
    merge_root.destroy(merge_allocator);

    const collision_memory = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(collision_memory);
    var collision_fixed = std.heap.FixedBufferAllocator.init(collision_memory);
    const collision_allocator = collision_fixed.allocator();
    const collision_root = try node_mod.Node.createRoot(collision_allocator, "");
    errdefer collision_root.destroy(collision_allocator);
    _ = try collision_root.merge(collision_allocator, try populatedDirectory(collision_allocator, 5_000));
    const collision_incoming = try populatedDirectory(collision_allocator, 5_000);
    const collision_start = std.Io.Clock.Timestamp.now(init.io, .awake);
    _ = try collision_root.merge(collision_allocator, collision_incoming);
    const collision_ns = collision_start.untilNow(init.io).raw.toNanoseconds();
    const collision_bytes = collision_fixed.end_index;
    collision_root.destroy(collision_allocator);

    if (parse_ns >= 5 * std.time.ns_per_s or tree_ns >= 5 * std.time.ns_per_s or merge_ns >= 5 * std.time.ns_per_s or collision_ns >= 5 * std.time.ns_per_s) return error.PerformanceBudgetExceeded;
    var output_buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(init.io, &output_buffer);
    try std.json.Stringify.value(.{
        .parser = .{
            .rules = command_count,
            .elapsed_ns = parse_ns,
            .peak_allocator_bytes = parse_bytes,
            .budget_bytes = parse_memory.len,
        },
        .node_tree = .{
            .nodes = node_count,
            .elapsed_ns = tree_ns,
            .peak_allocator_bytes = tree_bytes,
            .budget_bytes = tree_memory.len,
        },
        .node_merge = .{
            .nodes = 5_000,
            .elapsed_ns = merge_ns,
            .peak_allocator_bytes = merge_bytes,
            .budget_bytes = merge_memory.len,
        },
        .node_collision = .{
            .nodes = 5_000,
            .elapsed_ns = collision_ns,
            .peak_allocator_bytes = collision_bytes,
            .budget_bytes = collision_memory.len,
        },
    }, .{}, &file_writer.interface);
    try file_writer.interface.writeByte('\n');
    try file_writer.interface.flush();
}
