const std = @import("std");

pub const owner = "PuerNya";
pub const name = "meta-magic_mount-zig";
pub const url = "https://github.com/" ++ owner ++ "/" ++ name;
pub const raw_master_url = url ++ "/raw/master";

test "repository metadata matches the canonical GitHub remote" {
    try std.testing.expectEqualStrings("https://github.com/PuerNya/meta-magic_mount-zig", url);
    try std.testing.expectEqualStrings(url ++ "/raw/master", raw_master_url);
}
