const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs_utils.zig");
const unmount_mod = @import("unmount_list.zig");

const is_linux = builtin.os.tag == .linux;
const linux = if (is_linux) std.os.linux else struct {};
const install_magic_1: usize = 0xDEADBEEF;
const install_magic_2: usize = 0xCAFEBABE;
const ioctl_get_info: u32 = 0x80004b02;
const ioctl_add_try_umount: u32 = 0x40004b12;

const Info = extern struct {
    version: u32 = 0,
    flags: u32 = 0,
};

const AddTryUmount = extern struct {
    arg: u64,
    flags: u32,
    mode: u8,
};

fn driverFd() ?linux.fd_t {
    if (comptime !is_linux) return null;
    var fd: linux.fd_t = -1;
    _ = linux.syscall4(.reboot, install_magic_1, install_magic_2, 0, @intFromPtr(&fd));
    return if (fd >= 0) fd else null;
}

pub const Status = struct {
    fd: if (is_linux) linux.fd_t else i32 = -1,
    version: u32 = 0,
    available: bool = false,
    umount_supported: bool = false,
};

fn supportsUmount(version: u32) bool {
    var leading = version;
    while (leading >= 10) leading /= 10;
    return leading != 4;
}

pub fn detect() Status {
    if (comptime !is_linux) return .{};
    const fd = driverFd() orelse return .{};
    var info: Info = .{};
    if (linux.errno(linux.ioctl(fd, ioctl_get_info, @intFromPtr(&info))) != .SUCCESS) return .{};
    return .{
        .fd = fd,
        .version = info.version,
        .available = true,
        .umount_supported = supportsUmount(info.version),
    };
}

pub fn flushTryUmount(status: Status, list: *unmount_mod.UnmountList) !void {
    if (comptime !is_linux) return error.UnsupportedPlatform;
    if (!status.available or !status.umount_supported or !list.enabled) return;
    list.mutex.lockUncancelable(list.io);
    defer list.mutex.unlock(list.io);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var iterator = list.paths.keyIterator();
    while (iterator.next()) |path| {
        const path_z = try fs.terminate(&path_buffer, path.*);
        var command: AddTryUmount = .{
            .arg = @intFromPtr(path_z),
            .flags = linux.MNT.DETACH,
            .mode = 1,
        };
        if (linux.errno(linux.ioctl(status.fd, ioctl_add_try_umount, @intFromPtr(&command))) != .SUCCESS) return error.TryUmountFailed;
    }
}

test "ioctl command structures preserve C layout" {
    try std.testing.expect(@sizeOf(Info) == 8);
    try std.testing.expect(@offsetOf(AddTryUmount, "arg") == 0);
    try std.testing.expect(@offsetOf(AddTryUmount, "flags") == 8);
    try std.testing.expect(@offsetOf(AddTryUmount, "mode") == 12);
    try std.testing.expect(@sizeOf(AddTryUmount) == 16);
    try std.testing.expect(!supportsUmount(4_000_000));
    try std.testing.expect(!supportsUmount(400));
    try std.testing.expect(supportsUmount(3_000_000));
}
