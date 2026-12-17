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
    const desktop = b.addModule("geonomos_desktop", .{
        .root_source_file = b.path("desktop/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "geonomos", .module = geo }},
    });
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = desktop })).step);
    const game = b.addExecutable(.{
        .name = "alder-reach",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/valley/desktop.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "geonomos", .module = geo },
                .{ .name = "geonomos_desktop", .module = desktop },
            },
        }),
    });
    const install_desktop = b.step("desktop", "Install the standalone game and model viewer");
    install_desktop.dependOn(&b.addInstallArtifact(game, .{}).step);
    const viewer = b.addExecutable(.{
        .name = "model-viewer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/models/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "geonomos", .module = geo },
                .{ .name = "geonomos_desktop", .module = desktop },
            },
        }),
    });
    install_desktop.dependOn(&b.addInstallArtifact(viewer, .{}).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = viewer.root_module })).step);
    const inspect = b.addRunArtifact(viewer);
    inspect.addPassthruArgs();
    b.step("inspect", "View a GLB file or inspect the animated mill").dependOn(&inspect.step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = game.root_module })).step);
    const launch = b.addRunArtifact(game);
    launch.addPassthruArgs();
    b.step("play", "Run Alder Reach in a native window").dependOn(&launch.step);
    const host_test = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/valley/check_desktop.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "geonomos", .module = geo },
                .{ .name = "geonomos_desktop", .module = desktop },
            },
        }),
        .filters = &.{"full native window"},
    }));
    host_test.has_side_effects = true;
    host_test.setEnvironmentVariable("SDL_AUDIODRIVER", "dummy");
    if (target.result.os.tag == .linux) {
        host_test.setEnvironmentVariable("SDL_VIDEODRIVER", "offscreen");
        host_test.setEnvironmentVariable("LIBGL_ALWAYS_SOFTWARE", "1");
    }
    const check_desktop = b.step("check-desktop", "Exercise the game and model viewer in hidden windows");
    check_desktop.dependOn(&host_test.step);
    const viewer_test = b.addRunArtifact(viewer);
    viewer_test.addArg("--check");
    viewer_test.has_side_effects = true;
    if (target.result.os.tag == .linux) {
        viewer_test.setEnvironmentVariable("SDL_VIDEODRIVER", "offscreen");
        viewer_test.setEnvironmentVariable("LIBGL_ALWAYS_SOFTWARE", "1");
    }
    check_desktop.dependOn(&viewer_test.step);
    const api = b.addLibrary(.{ .name = "geonomos", .root_module = geo });
    const reference = b.addInstallDirectory(.{
        .source_dir = api.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate searchable Zig API documentation").dependOn(&reference.step);

    const replay = b.addSystemCommand(&.{"node"});
    replay.addFileArg(b.path("tools/check-replay.mjs"));
    replay.addArg("--check");
    replay.addFileArg(b.path("tools/check-web.mjs"));
    inline for (.{
        .{ "reserve", "examples/reserve.zig", "run", "Simulate one day in a reserve" },
        .{ "crossing", "examples/crossing.zig", "crossing", "Plan a crossing through a flooded valley" },
        .{ "orchard", "examples/orchard.zig", "orchard", "Simulate pollinators and save or restore a checkpoint" },
        .{ "mill", "examples/mill.zig", "mill", "Compare sawmill staffing with limited production and delivery space" },
        .{ "dispatch", "examples/dispatch.zig", "dispatch", "Assign deliveries with limited gate access" },
        .{ "depot", "examples/depot.zig", "depot", "Schedule a delivery through a sliding gate" },
        .{ "market", "examples/market.zig", "market", "Compare two market layouts over five days" },
        .{ "geo-pack", "tools/pack.zig", "pack", "Create, inspect or verify a game resource pack" },
        .{ "valley", "examples/valley/main.zig", "valley", "Manage an alpine reserve using the same simulation as the 3D demo" },
        .{ "routes", "bench/routes.zig", "bench-routes", "Compare A* and shared routes for 1,024 visitors" },
        .{ "batch", "bench/batch.zig", "bench-batch", "Compare independent paths across one, two and four workers" },
        .{ "dispatch-bench", "bench/dispatch.zig", "bench-dispatch", "Compare full paths, costs and shared fields for delivery assignments" },
        .{ "spatial", "bench/spatial.zig", "bench-spatial", "Measure matching and caching nearby agents" },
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
        if (comptime std.mem.eql(u8, spec[2], "orchard") or std.mem.eql(u8, spec[2], "valley") or std.mem.eql(u8, spec[2], "bench-batch") or std.mem.eql(u8, spec[2], "pack")) run.addPassthruArgs();
        b.step(spec[2], spec[3]).dependOn(&run.step);
        if (comptime !std.mem.startsWith(u8, spec[1], "bench/")) {
            b.installArtifact(program);
            tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = program.root_module })).step);
        }
        if (comptime std.mem.eql(u8, spec[0], "orchard") or std.mem.eql(u8, spec[0], "valley")) {
            replay.addArg("--" ++ spec[0]);
            replay.addArtifactArg(program);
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
    replay.addArg("--wasm");
    replay.addFileArg(wasm.getEmittedBin());
    b.step("check-replay", "Verify fixed native and WebAssembly saves and recordings with Node.js").dependOn(&replay.step);
    b.step("wasm", "Build the freestanding reserve for WebAssembly").dependOn(&web_wasm.step);

    const bundle = b.addSystemCommand(&.{"python3"});
    bundle.addFileArg(b.path("tools/bundle.py"));
    bundle.addFileArg(b.path("examples/valley/web/index.html"));
    bundle.addFileArg(wasm.getEmittedBin());
    const document = bundle.addOutputFileArg("alder-reach.html");
    for ([_][]const u8{
        "web/renderer.js",                     "web/input.js",                       "web/audio.js",
        "examples/valley/web/controls.js",     "examples/valley/web/icons.svg",      "desktop/shaders/layout.glsl",
        "desktop/shaders/depth.glsl",          "desktop/shaders/lit.glsl",           "desktop/shaders/surface.glsl",
        "examples/valley/shaders/deform.glsl", "examples/valley/shaders/shade.glsl", "examples/valley/web/style.css",
        "examples/valley/web/app.js",
    }) |asset| bundle.addFileArg(b.path(asset));
    const web = b.step("web", "Build the offline interactive WebGL 2 reserve");
    web.dependOn(&web_wasm.step);
    web.dependOn(&b.addInstallFile(document, "web/alder-reach.html").step);
}
