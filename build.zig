const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const geo = b.addModule("geonomos", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.step("test", "Test engine modules and headless examples");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = geo })).step);

    inline for (.{
        .{ "reserve", "examples/reserve.zig", "run", "Simulate one day in a reserve" },
        .{ "crossing", "examples/crossing.zig", "crossing", "Plan a crossing through a flooded valley" },
        .{ "orchard", "examples/orchard.zig", "orchard", "Simulate pollinators and save or restore a checkpoint" },
        .{ "valley", "examples/valley/main.zig", "valley", "Manage an alpine reserve using the same simulation as the 3D demo" },
        .{ "routes", "bench/routes.zig", "bench-routes", "Compare A* and shared routes for 1,024 visitors" },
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
        const run = b.addRunArtifact(program);
        if (comptime std.mem.eql(u8, spec[2], "orchard") or std.mem.eql(u8, spec[2], "valley")) run.addPassthruArgs();
        b.step(spec[2], spec[3]).dependOn(&run.step);
        if (comptime !std.mem.startsWith(u8, spec[1], "bench/")) {
            b.installArtifact(program);
            tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = program.root_module })).step);
        }
    }

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const web_geo = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = wasm_target,
        .optimize = .small,
    });
    const wasm = b.addExecutable(.{
        .name = "valley",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/valley/wasm.zig"),
            .target = wasm_target,
            .optimize = .small,
            .imports = &.{.{ .name = "geonomos", .module = web_geo }},
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.export_memory = true;
    wasm.stack_size = 2 * 1024 * 1024;
    const web_wasm = b.addInstallFile(wasm.getEmittedBin(), "web/valley.wasm");
    b.step("wasm", "Build the freestanding reserve for WebAssembly").dependOn(&web_wasm.step);
}
