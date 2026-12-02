const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zcordis — the runtime kernel zharness is built on top of.
    const cordis_dep = b.dependency("zcordis", .{
        .target = target,
        .optimize = optimize,
    });
    const cordis_mod = cordis_dep.module("cordis");

    // ── zharness executable ───────────────────────────────────────────────
    // Single root module: src/ shares one namespace (zcordis/zeepseek pattern),
    // so files cross-import via relative `@import("agent/agent.zig")` paths.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("cordis", cordis_mod);

    const exe = b.addExecutable(.{
        .name = "zh",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    run_exe.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zh");
    run_step.dependOn(&run_exe.step);

    // ── unit tests ────────────────────────────────────────────────────────
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("cordis", cordis_mod);

    // In Zig 0.17 --test-filter is a compile-time flag (the test runner no
    // longer parses it at runtime), so hand it to the test compile step.
    const test_filter: []const []const u8 = if (b.option([]const u8, "test-filter", "Only run tests whose name contains this string")) |filter| &.{filter} else &.{};
    const test_exe = b.addTest(.{
        .name = "zharness-tests",
        .root_module = test_mod,
        .filters = test_filter,
    });
    const run_tests = b.addRunArtifact(test_exe);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Benchmark harness. Always ReleaseFast: timings from a Debug build are
    // meaningless. The run step depends on install so startup timing can exec
    // the freshly built ./zig-out/bin/zh.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    bench_mod.addImport("cordis", cordis_mod);
    const bench_exe = b.addExecutable(.{
        .name = "zh-bench",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.step.dependOn(b.getInstallStep());
    const bench_step = b.step("bench", "Run micro-benchmarks");
    bench_step.dependOn(&run_bench.step);

    // Release artifacts: stripped ReleaseSmall binaries for the two supported
    // OS/arch pairs on each side, installed under zig-out/dist/ with stable
    // names (so a release workflow can attach them directly).
    const release_step = b.step("release", "Build stripped macOS/Linux binaries into zig-out/dist/");
    const ReleaseTarget = struct {
        query: std.Target.Query,
        name: []const u8,
    };
    const release_targets = [_]ReleaseTarget{
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "zharness-macos-aarch64" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .name = "zharness-macos-x86_64" },
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl }, .name = "zharness-linux-aarch64" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }, .name = "zharness-linux-x86_64" },
    };
    for (release_targets) |rt| {
        const q = b.resolveTargetQuery(rt.query);
        const dep = b.dependency("zcordis", .{ .target = q, .optimize = .ReleaseSmall });
        const rm = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = q,
            .optimize = .ReleaseSmall,
            .strip = true,
            .link_libc = true,
        });
        rm.addImport("cordis", dep.module("cordis"));
        const rel_exe = b.addExecutable(.{ .name = rt.name, .root_module = rm });
        const inst = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = "dist" } },
            .dest_sub_path = rt.name,
        });
        release_step.dependOn(&inst.step);
    }
}
