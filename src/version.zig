const std = @import("std");

pub const major: u32 = 1;
pub const minor: u32 = 0;
pub const patch: u32 = 0;

pub const text = std.fmt.comptimePrint("{d}.{d}.{d}", .{ major, minor, patch });
pub const code: u32 = major * 100000 + minor * 1000 + patch;

test "version derivatives stay consistent with components" {
    const parsed = try std.SemanticVersion.parse(text);
    try std.testing.expectEqual(@as(u64, major), parsed.major);
    try std.testing.expectEqual(@as(u64, minor), parsed.minor);
    try std.testing.expectEqual(@as(u64, patch), parsed.patch);
    try std.testing.expectEqual(major * 100000 + minor * 1000 + patch, code);
}
