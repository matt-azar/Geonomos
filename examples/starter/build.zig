//! Build in a new Zig project with Geonomos added to build.zig.zon.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const engine = b.dependency("geonomos", .{ .target = target, .optimize = optimize });
    const app = b.addExecutable(.{
        .name = "pine-grove",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "geonomos", .module = engine.module("geonomos") },
                .{ .name = "desktop", .module = engine.module("geonomos_desktop") },
            },
        }),
    });
    b.installArtifact(app);
    const run = b.addRunArtifact(app);
    run.addPassthruArgs();
    b.step("run", "Plant and grow a pine grove").dependOn(&run.step);
}
