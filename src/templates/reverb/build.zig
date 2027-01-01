const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const reverb = b.dependency("reverb", .{ .target = target, .optimize = optimize });

    // The modules your server can @import. To use another package, add it here.
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "reverb", .module = reverb.module("reverb") },
    };

    const exe = b.addExecutable(.{
        .name = "metal_project_name",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
            .link_libc = true, // Reverb needs it on Linux.
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run the server").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run the tests").dependOn(&run_tests.step);
}
