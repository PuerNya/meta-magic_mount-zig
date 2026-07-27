#!/bin/sh
set -eu

binary=${1:?usage: e2e_mount.sh /path/to/meta-mm}
root=$(mktemp -d /tmp/mm-zig-e2e.XXXXXX)

cleanup() {
    case "$root" in
        /tmp/mm-zig-e2e.*) rm -rf -- "$root" ;;
        *) echo "refusing to clean unexpected path: $root" >&2 ;;
    esac
}
trap cleanup EXIT INT TERM

mkdir -p \
    "$root/data/adb/magic_mount" \
    "$root/data/adb/modules/demo/system/etc" \
    "$root/data/adb/modules/demo/system/bin" \
    "$root/data/adb/modules/demo/system/replace" \
    "$root/data/adb/modules/demo/system/vendor" \
    "$root/data/adb/modules/demo/system/my_part" \
    "$root/data/adb/modules/magic_mount_zig" \
    "$root/data/sources" \
    "$root/system/etc" \
    "$root/system/bin" \
    "$root/system/replace" \
    "$root/vendor" \
    "$root/my_part" \
    "$root/proc/self/attr" \
    "$root/mnt"
cp "$binary" "$root/meta-mm"

printf '%s\n' \
    'mountsource = "KSU"' \
    'partitions = ["my_part"]' \
    'umount = false' > "$root/data/adb/magic_mount/config.toml"
printf '%s\n' \
    'bind /data/sources/existing /system/bin/custom-existing' \
    'bind /data/sources/missing /system/new/path/custom-missing' > "$root/data/adb/magic_mount/custom"
printf '%s\n' \
    'id=demo' \
    'name=Demo' \
    'version=1' \
    'author=Test' \
    'description=Demo' > "$root/data/adb/modules/demo/module.prop"
printf '%s\n' 'module-content' > "$root/data/adb/modules/demo/system/etc/demo"
printf '%s\n' 'new-content' > "$root/data/adb/modules/demo/system/etc/new-file"
ln -s '/module-target' "$root/data/adb/modules/demo/system/etc/module-link"
mknod "$root/data/adb/modules/demo/system/etc/deleted" c 0 0
printf '%s\n' 'direct-content' > "$root/data/adb/modules/demo/system/bin/direct"
printf '%s\n' 'replacement-content' > "$root/data/adb/modules/demo/system/replace/new"
: > "$root/data/adb/modules/demo/system/replace/.replace"
printf '%s\n' 'vendor-module' > "$root/data/adb/modules/demo/system/vendor/partition-file"
printf '%s\n' 'extra-module' > "$root/data/adb/modules/demo/system/my_part/partition-file"
printf '%s\n' 'system-content' > "$root/system/etc/demo"
printf '%s\n' 'delete-me' > "$root/system/etc/deleted"
printf '%s\n' 'old-direct' > "$root/system/bin/direct"
printf '%s\n' 'old-custom' > "$root/system/bin/custom-existing"
printf '%s\n' 'hidden' > "$root/system/replace/old"
printf '%s\n' 'vendor-system' > "$root/vendor/partition-file"
printf '%s\n' 'extra-system' > "$root/my_part/partition-file"
ln -s '/vendor' "$root/system/vendor"
printf '%s\n' 'custom-existing-content' > "$root/data/sources/existing"
printf '%s\n' 'custom-missing-content' > "$root/data/sources/missing"
printf '%s\n' 'id=magic_mount_zig' 'description=old' > "$root/data/adb/modules/magic_mount_zig/module.prop"
printf '%s\n' 'u:r:init:s0' > "$root/proc/self/attr/current"

unshare -m sh -eu -c '
    mount --make-rprivate /
    test_root=$1
    mount -t proc proc "$test_root/proc"
    chroot "$test_root" /meta-mm
    test "$(cat "$test_root/system/etc/demo")" = "module-content"
    test "$(cat "$test_root/system/etc/new-file")" = "new-content"
    test "$(cat "$test_root/system/bin/direct")" = "direct-content"
    test "$(cat "$test_root/system/bin/custom-existing")" = "custom-existing-content"
    test "$(cat "$test_root/system/new/path/custom-missing")" = "custom-missing-content"
    test "$(cat "$test_root/system/replace/new")" = "replacement-content"
    test "$(cat "$test_root/vendor/partition-file")" = "vendor-module"
    test "$(cat "$test_root/my_part/partition-file")" = "extra-module"
    test ! -e "$test_root/system/etc/deleted"
    test ! -e "$test_root/system/replace/old"
    test "$(readlink "$test_root/system/etc/module-link")" = "/module-target"
    grep -q "^description=\[.*mount files/symbol 7\]" "$test_root/data/adb/modules/magic_mount_zig/module.prop"
    options=$(findmnt -n -o OPTIONS --target "$test_root/system/etc")
    case ",$options," in
        *,ro,*) ;;
        *) echo "tmpfs directory is not read-only: $options" >&2; exit 1 ;;
    esac
    direct_options=$(findmnt -n -o OPTIONS --target "$test_root/system/bin/direct")
    case ",$direct_options," in
        *,ro,*) ;;
        *) echo "direct bind is not read-only: $direct_options" >&2; exit 1 ;;
    esac
    custom_options=$(findmnt -n -o OPTIONS --target "$test_root/system/new/path/custom-missing")
    case ",$custom_options," in
        *,ro,*) ;;
        *) echo "custom bind is not read-only: $custom_options" >&2; exit 1 ;;
    esac
    test -z "$(find "$test_root/mnt" -mindepth 1 -maxdepth 1 -print -quit)"
    test -z "$(findmnt -rn -o TARGET | grep "^$test_root/mnt/" || true)"
    printf "mounted_files=6\nmounted_symlinks=1\ntmpfs_options=%s\ndirect_options=%s\ncustom_options=%s\n" "$options" "$direct_options" "$custom_options"
' sh "$root"
