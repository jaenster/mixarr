// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .os_tag = .linux, .abi = .musl } });
    const optimize = b.standardOptimizeOption(.{});

    const sqlite = b.dependency("sqlite", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    mod.addCSourceFile(.{
        .file = sqlite.path("sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=0", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1", "-DSQLITE_DQS=0" },
    });

    const exe = b.addExecutable(.{ .name = "mixarr", .root_module = mod, .linkage = .static });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Build unit tests (run them in a Linux container)");
    test_step.dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = "../test/mixarr-test" }).step);
}
