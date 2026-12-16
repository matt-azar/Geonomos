//! Standalone package test. check-consumer.py supplies the dependency in a
//! clean directory. Both entry points import the very same Geonomos module.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dependency = b.dependency("geonomos", .{ .target = target, .optimize = optimize });
    const geo = dependency.module("geonomos");
    const options = std.Build.Module.CreateOptions{
        .root_source_file = b.path("probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "geonomos", .module = geo }},
    };
    const exe = b.addExecutable(.{ .name = "probe", .root_module = b.createModule(options) });
    b.installArtifact(exe);
    if (b.option(bool, "godot", "Also build the native engine host fixture") orelse false) {
        const host = b.createModule(options);
        host.link_libc = true;
        host.addIncludePath(b.path("."));
        host.addCSourceFile(.{ .file = b.path("adapter.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        b.installArtifact(b.addLibrary(.{ .name = "probe", .linkage = .dynamic, .root_module = host }));
    }
}
