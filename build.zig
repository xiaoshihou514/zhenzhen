const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{ .name = "zz", .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step("run", "运行 zz").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = root });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "运行单元测试");
    test_step.dependOn(&run_tests.step);

    // zzdev：维护用的命令行工具（示例曲库、地图预处理、样张、配音自检等），不给智能体用。
    const dev_root = b.createModule(.{
        .root_source_file = b.path("src/zzdev.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const dev = b.addExecutable(.{ .name = "zzdev", .root_module = dev_root });
    b.installArtifact(dev);
    const dev_tests = b.addTest(.{ .root_module = dev_root });
    test_step.dependOn(&b.addRunArtifact(dev_tests).step);
}
