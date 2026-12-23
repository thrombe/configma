const std = @import("std");
const zh = @import("zhottem");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // only utils.zig is needed from zhottem (it pulls in its sibling files)
    const utils_mod = b.createModule(.{
        .root_source_file = b.dependencyFromBuildZig(zh, .{}).path("src/utils.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "configma",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("utils", utils_mod);
    // needed for getpwnam/seteuid/statx
    exe.root_module.link_libc = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run configma");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "utils", .module = utils_mod },
        },
    });
    test_mod.link_libc = true;

    const test_filter = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains one of these strings",
    ) orelse &.{};

    const tests = b.addTest(.{ .root_module = test_mod, .filters = test_filter });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path("."));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}
