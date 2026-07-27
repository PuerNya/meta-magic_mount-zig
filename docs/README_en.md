<div align="center">

![meta-magic_mount-zig](./mmzig.svg)

# meta-magic_mount-zig

[![Version][version-badge]][version-url]
[![GitHub Downloads][download-badge]][download-url]

[中文](README.md) | [Русский](README_ru.md)

</div>

[version-badge]: https://img.shields.io/github/v/release/PuerNya/meta-magic_mount-zig?logo=github
[version-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/latest
[download-badge]: https://img.shields.io/github/downloads/PuerNya/meta-magic_mount-zig/total?logo=github&logoColor=green
[download-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/

A Zig Magic Mount metamodule for KernelSU and APatch. It merges files from enabled modules into a
mount tree and applies them without modifying read-only system partitions. It also provides a
WebUI, custom bind mounts, whiteouts, directory replacement, and extra-partition support.

## Compatibility

- Root platform: KernelSU or APatch.
- Architectures: arm64-v8a, armeabi-v7a, and x86_64.
- Magisk installation and universal packages are not provided.

## Installation

1. Download the package matching your device from the latest
   [release](https://github.com/PuerNya/meta-magic_mount-zig/releases/latest):
   - `arm64` for arm64-v8a
   - `armv7` for armeabi-v7a
   - `x86_64` for x86_64
2. Install the ZIP from the KernelSU or APatch module manager.
3. Complete the installation as directed by the manager. A default configuration is created on the
   first installation.
4. Adjust settings from the module WebUI. The WebUI calls the bundled `meta-mm` executable directly.

The installer verifies the SHA-256 digest of packaged files and extracts only the binary for the
current architecture.

## Configuration

Main configuration: `/data/adb/magic_mount/config.toml`

```toml
mountsource = "KSU"
umount = false
partitions = []
```

On a first-time APatch installation, `mountsource` is initialized to `"APatch"`.

The WebUI is the recommended way to edit the configuration. For manual editing, these are the supported fields:

| Field | Type | Description |
| --- | --- | --- |
| `mountsource` | string | tmpfs mount source label. Defaults to `"KSU"` on KernelSU and `"APatch"` on APatch. |
| `umount` | boolean | Registers compatible KernelSU try-umount paths. This is disabled automatically on KernelSU v4. |
| `partitions` | string array | Extra partitions to scan and relocate, such as `"mi_ext"` or `"my_stock"`. |

## Custom rules

Rules file: `/data/adb/magic_mount/custom`

```text
# Ignore a source file from a module
ignore /data/adb/modules/example/system/app/Example.apk

# Read-only bind a source to a target
bind "/data/local/tmp/source file" "/system/etc/target file"

# Recursively include other rule files; add and file are equivalent
file /data/adb/magic_mount/extra.rules
add /data/adb/magic_mount/more.rules
```

Rules support single quotes, double quotes, paths containing whitespace, and trailing comments.
Control characters are removed. Recursive includes use a per-parse visited set, so include cycles do
not recurse indefinitely.

A custom bind target must be absolute and cannot contain `..`. When the target is missing, the tool
builds a temporary mirror from the nearest existing non-root ancestor. Any remount or registration
failure detaches the mount and rolls the operation back.

## Mount behavior

- Scans `/data/adb/modules` and skips modules containing `disable`, `remove`, or `skip_mount`.
- Merges `system` and configured extra partitions. The first scanned module owns a conflicting path.
- Supports regular files, directories, symlinks, character-device `0:0` whiteouts, `.replace`, and
  `trusted.overlay.opaque=y`.
- Creates tmpfs mounts only when needed and copies mode, uid, gid, and `security.selinux` metadata.
- Remounts bound module files read-only. A Magic Mount failure cleans up temporary mounts and prevents
  the custom bind stage from running.
- Relocates `vendor`, `system_ext`, `product`, `odm`, and custom partitions when applicable.
- Updates the module description with mounted-file and mounted-symlink counts after completion.

## Command-line interface

Installed binary: `/data/adb/modules/magic_mount_zig/meta-mm`

| Command | Purpose |
| --- | --- |
| `meta-mm` | Run the complete Magic Mount and custom bind flow. |
| `meta-mm show-config` | Print configuration, ignore rules, and custom mounts as JSON. |
| `meta-mm save-config --payload <hex>` | Decode a hex-encoded JSON payload and save the fields it contains. |
| `meta-mm gen-config` | Generate the default configuration and an empty rules file. |
| `meta-mm modules` | Print sorted modules and mount state as JSON. |
| `meta-mm version` | Print the version as JSON. |

## Building from source

Requirements:

- Zig `0.17.0-dev.947+36069a2a7`
- Node.js 24 or later
- Nub 0.6 (the exact version is declared in `webui/package.json`)

Install WebUI dependencies first:

```sh
cd webui
nub ci
cd ..
```

An architecture must be selected explicitly:

```sh
zig build package -Dpackage-target=arm64
zig build package -Dpackage-target=armv7
zig build package -Dpackage-target=x86_64
```

The default `-Dbuild-mode=release` uses `ReleaseSmall` and strips debug information.
`-Dbuild-mode=debug` keeps DWARF, error tracing, unwind tables, and frame pointers.

ZIP files are written to `.output/magic_mount_zig-<version>-<git-count>-<arch>[-debug].zip`.
A plain `zig build` installs to `.output/zig-out`; Linux and Android cross-builds use
`.output/zig-out-linux` and `.output/zig-out-android` respectively.

## Validation status

```sh
zig build fmt
zig build test
zig build test -Doptimize=ReleaseSafe
zig build check-android -Dbuild-mode=release
zig build check-android -Dbuild-mode=debug
zig build benchmark
```

Current device-independent validation covers 40 Zig tests, Windows native, Linux musl, all three
Android ABIs, WebUI lint/typecheck/build, WSL root mount E2E, and six architecture/mode release
packages. Across 50 ReleaseFast samples, the median for 20,000 rules is
`1.324 ms / 1,137,812 B`; the median for 5,001 nodes is `0.595 ms / 889,733 B`.
Physical Android/KSU/APatch device testing is outside the current acceptance scope.

## Contributing

See [CONTRIBUTING.md](../CONTRIBUTING.md) for development setup, checks, and commit conventions.

## Acknowledgements

- [5ec1cff/KernelSU](https://github.com/5ec1cff/KernelSU/blob/52f1f575ce2bd0ca46ebf644fd00a838af9f344e/userspace/ksud/src/magic_mount.rs): original Magic Mount implementation
- [Tools-cx-app/meta-magic_mount-rs](https://github.com/Tools-cx-app/meta-magic_mount-rs): source of the original implementation, WebUI, and module icon

## License

This project is licensed under the [GNU General Public License v3.0](../LICENSE).
