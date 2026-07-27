const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs_utils.zig");

const is_linux = builtin.os.tag == .linux;
const linux = if (is_linux) std.os.linux else struct {};

pub const MountFlags = if (is_linux) linux.MS else struct {
    pub const RDONLY = 1;
    pub const REMOUNT = 32;
    pub const BIND = 4096;
    pub const MOVE = 8192;
    pub const REC = 16384;
    pub const PRIVATE = 1 << 18;
};

fn check(result: usize) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    if (linux.errno(result) != .SUCCESS) return error.SystemCallFailed;
}

pub fn mount(source: ?[]const u8, target: []const u8, filesystem: ?[]const u8, flags: u32) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target_z = try fs.terminate(&target_buffer, target);
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_z = if (source) |value| try fs.terminate(&source_buffer, value) else null;
    var filesystem_buffer: [256]u8 = undefined;
    const filesystem_z = if (filesystem) |value| try fs.terminate(&filesystem_buffer, value) else null;
    try check(linux.mount(
        source_z,
        target_z,
        filesystem_z,
        flags,
        0,
    ));
}

pub fn bindMount(source: []const u8, target: []const u8) !void {
    return mount(source, target, null, MountFlags.BIND);
}

pub fn remountReadonly(target: []const u8) !void {
    return mount(null, target, null, MountFlags.REMOUNT | MountFlags.BIND | MountFlags.RDONLY);
}

pub fn moveMount(source: []const u8, target: []const u8) !void {
    return mount(source, target, null, MountFlags.MOVE);
}

pub fn makePrivate(target: []const u8) !void {
    return mount(null, target, null, MountFlags.PRIVATE | MountFlags.REC);
}

pub fn unmountDetach(target: []const u8) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target_z = try fs.terminate(&target_buffer, target);
    try check(linux.umount2(target_z, linux.MNT.DETACH));
}

pub fn getXattr(path_buffer: []u8, path: []const u8, name: []const u8) ![]u8 {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    var path_z_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try fs.terminate(&path_z_buffer, path);
    var name_buffer: [256]u8 = undefined;
    const name_z = try fs.terminate(&name_buffer, name);
    const result = linux.lgetxattr(path_z, name_z, path_buffer.ptr, path_buffer.len);
    if (linux.errno(result) != .SUCCESS) return error.XattrUnavailable;
    return path_buffer[0..result];
}

pub fn setXattr(path: []const u8, name: []const u8, value: []const u8) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try fs.terminate(&path_buffer, path);
    var name_buffer: [256]u8 = undefined;
    const name_z = try fs.terminate(&name_buffer, name);
    try check(linux.lsetxattr(path_z, name_z, value.ptr, value.len, 0));
}

pub fn isOpaque(path: []const u8, xattr_name: []const u8) bool {
    var buffer: [16]u8 = undefined;
    const value = getXattr(&buffer, path, xattr_name) catch return false;
    return std.mem.eql(u8, value, "y");
}

pub fn copyMetadata(source: []const u8, target: []const u8, selinux_xattr: []const u8) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_z = try fs.terminate(&source_buffer, source);
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target_z = try fs.terminate(&target_buffer, target);
    var stat: linux.Statx = undefined;
    try check(linux.statx(linux.AT.FDCWD, source_z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &stat));
    try check(linux.chmod(target_z, @intCast(stat.mode & 0o7777)));
    try check(linux.chown(target_z, stat.uid, stat.gid));
    var context_buffer: [1024]u8 = undefined;
    const context = getXattr(&context_buffer, source, selinux_xattr) catch return;
    try setXattr(target, selinux_xattr, context);
}

pub fn isWhiteout(path: []const u8) bool {
    if (comptime !is_linux) return false;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = fs.terminate(&path_buffer, path) catch return false;
    var stat: linux.Statx = undefined;
    check(linux.statx(linux.AT.FDCWD, path_z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &stat)) catch return false;
    const file_type = stat.mode & 0o170000;
    return file_type == 0o020000 and stat.rdev_major == 0 and stat.rdev_minor == 0;
}

test "non-Linux backend rejects privileged operations" {
    if (builtin.os.tag != .linux) {
        try std.testing.expectError(error.UnsupportedPlatform, bindMount("a", "b"));
    }
}
