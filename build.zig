const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const geo = b.addModule("geonomos", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.step("test", "Check the random streams and reserve simulation");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = geo })).step);

    inline for (.{
        .{ "reserve", "examples/reserve.zig", "run", "Simulate one day in a reserve" },
        .{ "rng-bench", "bench/rng.zig", "bench", "Measure entity stream creation and draws" },
    }) |spec| {
        const program = b.addExecutable(.{
            .name = spec[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(spec[1]),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "geonomos", .module = geo }},
            }),
        });
        b.step(spec[2], spec[3]).dependOn(&b.addRunArtifact(program).step);
        if (comptime std.mem.eql(u8, spec[2], "run")) {
            b.installArtifact(program);
            tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = program.root_module })).step);
        }
    }
}
