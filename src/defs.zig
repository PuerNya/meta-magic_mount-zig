const release = @import("version.zig");

pub const version = release.text;
pub const module_id = "magic_mount_zig";

pub const adb = "/data/adb";
pub const module_path = adb ++ "/modules";
pub const magic_mount_path = adb ++ "/magic_mount";
pub const custom_list_path = magic_mount_path ++ "/custom";
pub const config_file = magic_mount_path ++ "/config.toml";
pub const module_prop = module_path ++ "/" ++ module_id ++ "/module.prop";

pub const selinux_xattr = "security.selinux";
pub const replace_dir_xattr = "trusted.overlay.opaque";
pub const replace_dir_file_name = ".replace";
pub const disable_file_name = "disable";
pub const remove_file_name = "remove";
pub const skip_mount_file_name = "skip_mount";
