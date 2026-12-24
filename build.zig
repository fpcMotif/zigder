const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 18) {
        @compileError("zigder requires Zig 0.18.x.");
    }
}

const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0"><dict>
    \\<key>CFBundleIdentifier</key><string>dev.fpcmotif.zigder</string>
    \\<key>CFBundleName</key><string>zigder</string>
    \\<key>CFBundleDisplayName</key><string>zigder</string>
    \\<key>CFBundleExecutable</key><string>zigder</string>
    \\<key>CFBundlePackageType</key><string>APPL</string>
    \\<key>CFBundleShortVersionString</key><string>0.1.0</string>
    \\<key>CFBundleVersion</key><string>1</string>
    \\<key>LSMinimumSystemVersion</key><string>14.0</string>
    \\<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    \\<key>NSHighResolutionCapable</key><true/>
    \\</dict></plist>
    \\
;

fn createAppModule(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    nanoui_mod: ?*std.Build.Module,
) *std.Build.Module {
    const imports: []const std.Build.Module.Import = if (nanoui_mod) |m|
        &.{.{ .name = "nanoui", .module = m }}
    else
        &.{};
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports,
    });
    if (target.result.os.tag == .macos) {
        mod.linkFramework("CoreServices", .{});
        mod.linkFramework("CoreGraphics", .{});
        mod.linkFramework("ImageIO", .{});
    }
    return mod;
}

const test_shards = 8;
const fast_group_shards = 3;

const fast_groups = [_][]const []const u8{
    &.{ "tests.ui.", "tests.state.", "tests.app.", "tests.commands.", "tests.media." },
    &.{
        "tests.properties.",
        "tests.properties_ui.",
        "tests.properties_overlay.",
        "tests.properties_listing.",
        "tests.properties_guards.",
        "tests.properties_search.",
        "tests.properties_undo.",
        "tests.invariants_machines.",
    },
    &.{
        "tests.test.",
        "tests.search.",
        "tests.engine.",
        "tests.fileops.",
        "tests.invariants_engine.",
        "tests.invariants_fs.",
        "tests.invariants_index.",
        "tests.invariants_paths.",
        "tests.invariants_search.",
        "tests.properties_engine.",
        "tests.properties_fsops.",
        "tests.properties_index.",
        "tests.properties_search_large.",
    },
};

fn addTestShards(
    b: *std.Build,
    step: *std.Build.Step,
    filters: []const []const u8,
    rerun: bool,
    shards: usize,
    module: *std.Build.Module,
) *std.Build.Step.Compile {
    const tests = b.addTest(.{
        .filters = filters,
        .root_module = module,
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    for (0..shards) |shard| {
        const run = b.addRunArtifact(tests);
        run.addArg(b.fmt("--shard={d}/{d}", .{ shard, shards }));
        run.expectExitCode(0);
        run.has_side_effects = rerun;
        step.dependOn(&run.step);
    }
    return tests;
}

fn testNamesOf(b: *std.Build, tests: *std.Build.Step.Compile) std.Build.LazyPath {
    const list = b.addRunArtifact(tests);
    list.addArg("--list");
    return list.captureStdErr(.{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const opt_arg = b.option(std.builtin.Optimize, "optimize", "Prioritize performance, safety, or binary size");
    const app_optimize = opt_arg orelse .fast;
    const test_optimize = opt_arg orelse .debug;
    const portable = b.option(bool, "portable", "Use portable text and CPU rendering") orelse false;
    const filters = b.option([]const []const u8, "test-filter", "Run only matching tests") orelse &.{};
    const rerun = b.option(bool, "rerun", "Run tests even when an identical test binary already passed") orelse false;

    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = app_optimize,
        .portable = portable,
    }).module("nanoui");

    const exe = b.addExecutable(.{
        .name = "zigder",
        .root_module = createAppModule(b, "src/main.zig", target, app_optimize, nanoui),
    });
    b.installArtifact(exe);

    const cli = b.addExecutable(.{
        .name = "zigder-cli",
        .root_module = createAppModule(b, "src/cli.zig", target, app_optimize, nanoui),
    });
    b.installArtifact(cli);

    const plist = b.addWriteFiles().add("Info.plist", info_plist);
    const bundle = b.addSystemCommand(&.{
        "/bin/sh",
        "-c",
        "set -e; mkdir -p \"$1/Contents/MacOS\"; cp \"$2\" \"$1/Contents/MacOS/zigder\"; cp \"$3\" \"$1/Contents/Info.plist\"; /usr/bin/codesign --force --sign - \"$1\" 2>/dev/null; /usr/bin/codesign --verify --strict \"$1\"",
        "bundle",
    });
    const app_dir = bundle.addOutputDirectoryArg("zigder.app");
    bundle.addFileArg(exe.getEmittedBin());
    bundle.addFileArg(plist);
    b.installDirectory(.{
        .source_dir = app_dir,
        .install_dir = .prefix,
        .install_subdir = "zigder.app",
    });

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run zigder").dependOn(&run.step);

    const bench_nanoui = if (app_optimize == .fast)
        nanoui
    else
        b.dependency("nanoui", .{
            .target = target,
            .optimize = .fast,
            .portable = portable,
        }).module("nanoui");
    const bench = b.addExecutable(.{
        .name = "zigder-bench",
        .root_module = createAppModule(b, "src/bench.zig", target, .fast, bench_nanoui),
    });
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    bench_run.has_side_effects = true;
    b.step("bench", "Measure offscreen memory and search speed").dependOn(&bench_run.step);

    const test_nanoui = if (test_optimize == app_optimize)
        nanoui
    else
        b.dependency("nanoui", .{
            .target = target,
            .optimize = test_optimize,
            .portable = portable,
        }).module("nanoui");
    const test_step = b.step("test", "Run zigder tests");
    const all_tests = addTestShards(b, test_step, filters, rerun, test_shards, createAppModule(b, "src/tests.zig", target, test_optimize, test_nanoui));

    const runner_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/test_runner.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    }) });
    test_step.dependOn(&b.addRunArtifact(runner_tests).step);

    const test_fast_step = b.step("test-fast", "Run zigder tests in ReleaseFast");
    if (filters.len != 0) {
        _ = addTestShards(b, test_fast_step, filters, rerun, test_shards, createAppModule(b, "src/tests.zig", target, .fast, bench_nanoui));
    } else {
        const partition_module = b.createModule(.{
            .root_source_file = b.path("tools/partition.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        });
        const partition = b.addRunArtifact(b.addExecutable(.{ .name = "partition", .root_module = partition_module }));
        partition.addFileArg(testNamesOf(b, all_tests));
        for (fast_groups) |group| {
            const group_tests = addTestShards(b, test_fast_step, group, rerun, fast_group_shards, createAppModule(b, "src/tests.zig", target, .fast, bench_nanoui));
            partition.addFileArg(testNamesOf(b, group_tests));
        }
        partition.expectExitCode(0);
        test_fast_step.dependOn(&partition.step);
        test_fast_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = partition_module })).step);
    }

    const lines_exe = b.addExecutable(.{
        .name = "lines",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/lines.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });
    const lines_run = b.addRunArtifact(lines_exe);
    lines_run.has_side_effects = true;
    b.step("lines", "Enforce 600-line limit").dependOn(&lines_run.step);

    const rules_module = b.createModule(.{
        .root_source_file = b.path("tools/rules.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    });
    const rules_run = b.addRunArtifact(b.addExecutable(.{ .name = "rules", .root_module = rules_module }));
    rules_run.has_side_effects = true;
    const rules_test_run = b.addRunArtifact(b.addTest(.{ .root_module = rules_module }));
    const rules_step = b.step("rules", "Enforce read-only views, input-driven UI tests, live doc references, and no new comments");
    rules_step.dependOn(&rules_test_run.step);
    rules_step.dependOn(&rules_run.step);

    const check_step = b.step("check", "Run line limit, rules, Debug tests, and ReleaseFast tests");
    check_step.dependOn(&lines_run.step);
    check_step.dependOn(rules_step);
    check_step.dependOn(test_step);
    check_step.dependOn(test_fast_step);
}
