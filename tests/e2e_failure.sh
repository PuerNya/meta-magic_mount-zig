#!/bin/sh
set -eu

binary=${1:?usage: e2e_failure.sh /path/to/meta-mm}
root=$(mktemp -d /tmp/mm-zig-failure.XXXXXX)

cleanup() {
    case "$root" in
        /tmp/mm-zig-failure.*) rm -rf -- "$root" ;;
        *) echo "refusing to clean unexpected path: $root" >&2 ;;
    esac
}
trap cleanup EXIT INT TERM

mkdir -p \
    "$root/data/adb/magic_mount" \
    "$root/data/adb/modules/demo/system/etc" \
    "$root/data/adb/modules/magic_mount_zig" \
    "$root/data/sources" \
    "$root/system/etc" \
    "$root/proc" \
    "$root/mnt"
cp "$binary" "$root/meta-mm"
printf '%s\n' 'mountsource = "KSU"' 'partitions = []' 'umount = false' > "$root/data/adb/magic_mount/config.toml"
printf '%s\n' 'bind /data/sources/custom /system/custom-target' > "$root/data/adb/magic_mount/custom"
printf '%s\n' 'id=../invalid' > "$root/data/adb/modules/demo/module.prop"
printf '%s\n' 'new-content' > "$root/data/adb/modules/demo/system/etc/new-file"
printf '%s\n' 'id=magic_mount_zig' 'description=old' > "$root/data/adb/modules/magic_mount_zig/module.prop"
printf '%s\n' 'source-content' > "$root/data/sources/custom"
printf '%s\n' 'original-target' > "$root/system/custom-target"

unshare -m sh -eu -c '
    mount --make-rprivate /
    test_root=$1
    mount -t proc proc "$test_root/proc"
    if chroot "$test_root" /meta-mm; then
        echo "expected Magic Mount failure" >&2
        exit 1
    fi
    test "$(cat "$test_root/system/custom-target")" = "original-target"
    test -z "$(find "$test_root/mnt" -mindepth 1 -maxdepth 1 -print -quit)"
    test -z "$(findmnt -rn -o TARGET | grep "^$test_root/mnt/" || true)"
    printf "failure_rollback=ok\nbind_stage_skipped=ok\n"
' sh "$root"
