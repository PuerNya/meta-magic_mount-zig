const std = @import("std");
const repository = @import("src/repository.zig");
const version = @import("src/version.zig");

const BuildMode = enum { release, debug };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const test_optimize = b.standardOptimizeOption(.{});
    const mode = b.option(BuildMode, "build-mode", "Binary profile: release or debug") orelse .release;
    const git_count = std.mem.trim(u8, b.run(&.{ "git", "rev-list", "--count", "HEAD" }), " \t\r\n");

    const app_module = createAppModule(b, target, mode);
    const exe = b.addExecutable(.{
        .name = "meta-mm",
        .root_module = app_module,
    });
    const module_prop = moduleProperty(b, git_count, "arm64", "");
    const packager = b.addExecutable(.{
        .name = "zig-packager",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/packager.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }),
    });
    const install = b.addRunArtifact(packager);
    install.addArgs(&.{
        "--install",
        b.fmt(".output/{s}", .{installDirectoryName(target.result)}),
        exe.out_filename,
        module_prop,
    });
    install.addArtifactArg(exe);
    b.getInstallStep().dependOn(&install.step);

    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();
    const run_step = b.step("run", "Run magic_mount_zig");
    run_step.dependOn(&run_exe.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_tests.step);

    const benchmark_exe = b.addExecutable(.{
        .name = "benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const run_benchmark = b.addRunArtifact(benchmark_exe);
    const benchmark_step = b.step("benchmark", "Run performance and memory budgets");
    benchmark_step.dependOn(&run_benchmark.step);

    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("tests") }, .check = true });
    b.step("fmt", "Check Zig formatting").dependOn(&fmt.step);

    const webui = b.addSystemCommand(&.{ "nub", "run", "build" });
    webui.setCwd(b.path("webui"));
    b.step("webui", "Build the WebUI into module/webroot").dependOn(&webui.step);

    addPackageStep(b, packager, webui, mode, git_count);
}

fn installDirectoryName(target: std.Target) []const u8 {
    return switch (target.abi) {
        .android, .androideabi => "zig-out-android",
        else => if (target.os.tag == .linux) "zig-out-linux" else "zig-out",
    };
}

fn moduleProperty(b: *std.Build, git_count: []const u8, target: []const u8, mode_suffix: []const u8) []const u8 {
    return b.fmt(
        \\id=magic_mount_zig
        \\name=meta-magic_mount-zig
        \\version=v{s}-{s}{s}
        \\versionCode={d}
        \\author=mmzig developers
        \\updateJson={s}/update/update-{s}.json
        \\description=An implementation of a metamodule using Magic Mount, Based on MKSU, Template is from meta-overlay.
        \\actionIcon=launcher.png
        \\metamodule=1
        \\
    , .{ version.text, git_count, mode_suffix, version.code, repository.raw_master_url, target });
}

fn createAppModule(b: *std.Build, target: std.Build.ResolvedTarget, mode: BuildMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = if (mode == .release) .ReleaseSmall else .Debug,
        .strip = mode == .release,
        .unwind_tables = if (mode == .release) .none else .async,
        .omit_frame_pointer = mode == .release,
        .error_tracing = mode == .debug,
    });
}

fn addPackageStep(b: *std.Build, packager: *std.Build.Step.Compile, webui: *std.Build.Step.Run, mode: BuildMode, git_count: []const u8) void {
    const selected = b.option([]const u8, "package-target", "Required package architecture: arm64, armv7, or x86_64") orelse "missing";
    const mode_suffix = if (mode == .debug) "-debug" else "";
    const module_prop = moduleProperty(b, git_count, selected, mode_suffix);

    const clean_output = b.addRunArtifact(packager);
    clean_output.has_side_effects = true;
    clean_output.addArgs(&.{
        "--clean-output",
        ".output",
        b.fmt("magic_mount_zig-{s}-{s}-", .{ version.text, git_count }),
    });

    const run = b.addRunArtifact(packager);
    run.step.dependOn(&clean_output.step);
    run.step.dependOn(&webui.step);
    run.addArgs(&.{
        b.fmt(".output/.temp-zig-{s}", .{@tagName(mode)}),
        b.fmt(".output/magic_mount_zig-{s}-{s}-{s}{s}.zip", .{ version.text, git_count, selected, mode_suffix }),
        module_prop,
    });

    const targets = [_]struct { option: []const u8, abi: []const u8, query: std.Target.Query }{
        .{ .option = "arm64", .abi = "arm64-v8a", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android } },
        .{ .option = "armv7", .abi = "armeabi-v7a", .query = .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .androideabi } },
        .{ .option = "x86_64", .abi = "x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android } },
    };
    const check_android = b.step("check-android", "Compile all supported Android ABIs");
    for (targets) |item| {
        const resolved_target = b.resolveTargetQuery(item.query);
        const check_binary = b.addExecutable(.{
            .name = b.fmt("magic_mount_zig-{s}-{s}", .{ item.option, @tagName(mode) }),
            .root_module = createAppModule(b, resolved_target, mode),
        });
        check_android.dependOn(&check_binary.step);
        if (std.mem.eql(u8, selected, item.option)) {
            const binary = b.addExecutable(.{
                .name = "magic_mount_zig",
                .root_module = createAppModule(b, resolved_target, mode),
            });
            run.addArg(item.abi);
            run.addArtifactArg(binary);
        }
    }
    const package_step = b.step("package", "Build one architecture-specific module ZIP");
    if (std.mem.eql(u8, selected, "arm64") or std.mem.eql(u8, selected, "armv7") or std.mem.eql(u8, selected, "x86_64")) {
        package_step.dependOn(&run.step);
    } else {
        package_step.dependOn(&b.addFail("-Dpackage-target is required: arm64, armv7, or x86_64").step);
    }

    const updater = b.addExecutable(.{
        .name = "update-manifest",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/update_manifest.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }),
    });
    const run_update = b.addRunArtifact(updater);
    run_update.addArgs(&.{ git_count, selected });
    b.step("update", "Update the architecture-specific update manifest").dependOn(&run_update.step);
}
