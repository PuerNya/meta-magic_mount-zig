<div align="center">

![meta-magic_mount-zig](./mmzig.svg)

# meta-magic_mount-zig

[![Version][version-badge]][version-url]
[![GitHub Downloads][download-badge]][download-url]

[English](README_en.md) | [Русский](README_ru.md)

</div>

[version-badge]: https://img.shields.io/github/v/release/PuerNya/meta-magic_mount-zig?logo=github
[version-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/latest
[download-badge]: https://img.shields.io/github/downloads/PuerNya/meta-magic_mount-zig/total?logo=github&logoColor=green
[download-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/

面向 KernelSU 和 APatch 的 Zig Magic Mount 元模块。它将已启用模块的文件合并为一棵
挂载树，在不修改只读系统分区的情况下应用模块内容，并提供 WebUI、自定义 bind mount、
whiteout、目录替换和额外分区支持。

## 兼容性

- Root 平台：KernelSU 或 APatch。
- 架构：arm64-v8a、armeabi-v7a、x86_64。
- 不提供 Magisk 安装流程或 universal 包。

## 安装

1. 从 [Releases](https://github.com/PuerNya/meta-magic_mount-zig/releases/latest) 下载与设备架构匹配的包：
   - `arm64`：arm64-v8a
   - `armv7`：armeabi-v7a
   - `x86_64`：x86_64
2. 在 KernelSU 或 APatch 的模块管理器中安装 ZIP。
3. 按管理器提示完成安装；首次安装会自动创建默认配置。
4. 在模块 WebUI 中调整设置。WebUI 会直接调用模块内的 `meta-mm`。

安装器会验证包内文件的 SHA-256，并只解压当前架构对应的二进制。

## 配置

主配置文件：`/data/adb/magic_mount/config.toml`

```toml
mountsource = "KSU"
umount = false
partitions = []
```

APatch 首次安装时会把 `mountsource` 初始化为 `"APatch"`。推荐通过 WebUI 修改配置；

手动编辑时可使用以下字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `mountsource` | 字符串 | tmpfs 挂载来源标识；KernelSU 默认为 `"KSU"`，APatch 默认为 `"APatch"`。 |
| `umount` | 布尔值 | 启用兼容 KernelSU 的 try-umount 登记。KernelSU v4 会自动禁用该功能。 |
| `partitions` | 字符串数组 | 需要额外扫描和重定位的分区，例如 `"mi_ext"` 或 `"my_stock"`。 |

## 自定义规则

规则文件：`/data/adb/magic_mount/custom`

```text
# 忽略某个模块来源文件
ignore /data/adb/modules/example/system/app/Example.apk

# 将来源只读 bind 到目标
bind "/data/local/tmp/source file" "/system/etc/target file"

# 递归包含其他规则文件；add 与 file 语义相同
file /data/adb/magic_mount/extra.rules
add /data/adb/magic_mount/more.rules
```

规则支持单引号、双引号、包含空白的路径和行尾注释。控制字符会被过滤；递归 include
使用独立 visited 集合，因此循环引用不会无限递归。

自定义 bind 的目标必须是绝对路径，不能包含 `..`。目标不存在时，程序会从最近存在的
非根祖先构造临时镜像；任意 remount 或登记失败都会 detach 回滚。

## 挂载行为

- 扫描 `/data/adb/modules`，跳过带有 `disable`、`remove` 或 `skip_mount` 的模块。
- 合并 `system` 与配置的额外分区；同路径冲突保留先扫描模块的所有权。
- 支持普通文件、目录、符号链接、字符设备 `0:0` whiteout、`.replace` 和
  `trusted.overlay.opaque=y`。
- 按需要创建 tmpfs，并复制 mode、uid、gid 和 `security.selinux` 元数据。
- 模块文件 bind 后 remount 为只读；失败时清理临时挂载，不继续执行自定义 bind 阶段。
- 支持 `vendor`、`system_ext`、`product`、`odm` 和自定义分区重定位。
- 完成后更新模块描述中的已挂载文件和符号链接计数。

## 命令行接口

已安装二进制路径：`/data/adb/modules/magic_mount_zig/meta-mm`

| 命令 | 作用 |
| --- | --- |
| `meta-mm` | 执行完整 Magic Mount 和自定义 bind 流程。 |
| `meta-mm show-config` | 以 JSON 输出配置、忽略列表和自定义挂载。 |
| `meta-mm save-config --payload <hex>` | 解码十六进制 JSON payload 并保存出现的字段。 |
| `meta-mm gen-config` | 生成默认配置和空规则文件。 |
| `meta-mm modules` | 以 JSON 输出排序后的模块及挂载状态。 |
| `meta-mm version` | 以 JSON 输出版本。 |

## 从源码构建

要求：

- Zig `0.17.0-dev.947+36069a2a7`
- Node.js 24 或更高版本
- Nub 0.6（版本声明位于 `webui/package.json`）

先安装 WebUI 依赖：

```sh
cd webui
nub ci
cd ..
```

必须明确选择一个架构：

```sh
zig build package -Dpackage-target=arm64
zig build package -Dpackage-target=armv7
zig build package -Dpackage-target=x86_64
```

默认 `-Dbuild-mode=release` 使用 `ReleaseSmall` 并 strip 调试信息；
`-Dbuild-mode=debug` 保留 DWARF、错误追踪、unwind tables 和帧指针。

ZIP 输出到 `.output/magic_mount_zig-<version>-<git-count>-<arch>[-debug].zip`。
裸 `zig build` 安装到 `.output/zig-out`；Linux 和 Android 交叉构建分别使用
`.output/zig-out-linux` 与 `.output/zig-out-android`。

## 验证状态

```sh
zig build fmt
zig build test
zig build test -Doptimize=ReleaseSafe
zig build check-android -Dbuild-mode=release
zig build check-android -Dbuild-mode=debug
zig build benchmark
```

当前设备外验证包括 40 个 Zig 测试、Windows native、Linux musl、三个 Android ABI、
WebUI lint/typecheck/build、WSL root mount E2E 和六种架构/模式发布包。50 次 ReleaseFast
基准中，20,000 条规则中位数为 `1.324 ms / 1,137,812 B`，5,001 节点中位数为
`0.595 ms / 889,733 B`。Android/KSU/APatch 实机测试不在当前验收范围内。

## 贡献

开发环境、检查命令和提交规范见 [CONTRIBUTING.md](../CONTRIBUTING.md)。

## 致谢

- [5ec1cff/KernelSU](https://github.com/5ec1cff/KernelSU/blob/52f1f575ce2bd0ca46ebf644fd00a838af9f344e/userspace/ksud/src/magic_mount.rs)：原始 Magic Mount 实现
- [Tools-cx-app/meta-magic_mount-rs](https://github.com/Tools-cx-app/meta-magic_mount-rs)：原实现，WebUI 及模块图标来源

## 许可证

本项目使用 [GNU General Public License v3.0](../LICENSE)。
