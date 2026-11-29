//! Build script for Project 1 (X-Ray).
//!
//!   zig build                                  build the `xray` CLI into zig-out/bin
//!   zig build tests -Dtarget=aarch64-linux-musl -Dupto=3
//!                                              cross-compile stage00..stage03 test
//!                                              binaries into zig-out/tests (what ./quest does)
//!   zig build test-03                          build AND run stage 03's tests (Linux only)
//!
//! Prefer `./quest test NN` from the repo root: it runs stages 00..NN in order,
//! inside Docker when you are not on Linux.
const std = @import("std");

const stage_count = 9;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const upto = b.option(u8, "upto", "Highest stage whose tests `zig build tests` compiles (default 8)") orelse stage_count - 1;

    // The library everything imports as @import("xray").
    const xray_mod = b.addModule("xray", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The CLI.
    const exe = b.addExecutable(.{
        .name = "xray",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "xray", .module = xray_mod }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the xray CLI (Linux only; use ./quest run on macOS)").dependOn(&run_cmd.step);

    // Shared test helpers.
    const harness = b.createModule(.{
        .root_source_file = b.path("tests/harness.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests_step = b.step("tests", "Compile stage test binaries 00..upto into zig-out/tests (no run)");

    for (0..stage_count) |i| {
        const name = b.fmt("stage{d:0>2}", .{i});
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "xray", .module = xray_mod },
                .{ .name = "harness", .module = harness },
            },
        });
        const t = b.addTest(.{
            .name = name,
            .root_module = mod,
            .test_runner = .{ .path = b.path("tests/runner.zig"), .mode = .simple },
        });

        if (i <= upto) {
            const install = b.addInstallArtifact(t, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } });
            tests_step.dependOn(&install.step);
        }

        const run = b.addRunArtifact(t);
        b.step(b.fmt("test-{d:0>2}", .{i}), b.fmt("Build and run the stage {d:0>2} tests (Linux only)", .{i})).dependOn(&run.step);
    }
}
