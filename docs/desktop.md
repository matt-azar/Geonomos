# Standalone desktop runtime

`zig build play` starts [Alder Reach](alder-reach.md) in a native window. `zig build desktop` installs `zig-out/bin/alder-reach`, with `.exe` on Windows. The executable embeds its shaders, artwork and fonts and can run outside the checkout. It uses Geonomos for its frame loop, input mapping, rendering, game state and save handling. The host needs a driver with OpenGL 3.3 core support and the SDL 2 runtime. Neither C headers nor development packages are needed.

| System | Runtime |
| --- | --- |
| Debian or Ubuntu | `sudo apt install libsdl2-2.0-0` and a working OpenGL driver |
| Windows x64 | Put the matching official 64-bit SDL2.dll next to the executable |
| macOS | Install the SDL2 framework in `/Library/Frameworks` or install `sdl2` from Homebrew |

Use Zig 0.17.1. The tested runtime here is Linux x86-64 with SDL 2.32 and Mesa. Windows x64 and macOS arm64 are cross-compilation targets. Test on the actual machines before distributing builds for those systems. The desktop backend currently supports one window on the main thread.

## Play and inspect

Use `zig build play -- --map --size 1100x760 --ticks 900 --capture survey.png` to capture a live map at tick 900.

| Input | Action |
| --- | --- |
| Click or drag with Inspect | Select a subject or pan the camera |
| Right drag, Q and E | Orbit around the focus point |
| WASD, arrows or middle drag | Pan |
| Wheel, + and −, Home | Zoom or return home |
| 1 to 8 | Choose Inspect, Trail, Bridge, Lookout, Tree, Raise, Lower or Clear |
| Ctrl/Cmd + Z | Undo construction if the edit is still safe |
| Space, period | Pause or resume, step one tick while paused |
| M | Toggle sound, initially muted |
| G | Toggle the [visitor map](management.md#inspect-a-running-world). Scroll to zoom, Home to reset, click to recenter or Esc to close |
| P | Toggle mean and 95th percentile frame times and peak triangle count |
| V, B, F | Select the next guest, next deer or toggle follow |
| Escape | Cancel the current gesture, selection, tool or replay, then open the menu |
| F1, F11, F12 | Guide, full screen, capture PNG |
| F5, F9 | Quick save or restore |
| F6, F10 | Save or watch a recording |

The game prints its per-user data directory on startup. F5, F6 and F12 each replace one file there, named `alder-reach.geo`, `alder-reach.geor` and `alder-reach.png` respectively. Drop a compatible save or replay into the window or use `--load` or `--replay`. A replay advances in its own world. Return preserves the current game, and Continue becomes available after verification. Menus pause simulation time. The desktop example suspends on focus loss and limits the time processed after an operating-system stall to one second per frame.

```sh
zig build valley -- --expand --ticks 900 --save zig-out/expanded.geo
zig build play -- --load zig-out/expanded.geo
zig build play -- --size 1280x800 --ticks 92 --capture zig-out/reserve.png
```

The last command draws a single frame in a hidden window. On a headless Linux machine with Mesa, use `SDL_VIDEODRIVER=offscreen LIBGL_ALWAYS_SOFTWARE=1` for this command. The program can capture a frame of a loaded world too. `--ticks` applies after loading.

## Inspect an animated model

`zig build desktop` also installs `zig-out/bin/model-viewer`. Run it without arguments for the windmill or pass a [supported GLB](model.md#supported-export-profile). Place any external [PNG](png.md) base-color textures beside the model. The viewer renders opaque materials with live shadows. It retains normal and metallic/roughness map names for client use and only samples the base-color map.

```sh
zig build inspect
zig build inspect -- examples/models/windmill.glb --clip Turn --time 1.5
zig build inspect -- --time 1.5 --capture zig-out/mill.png
```

Drag to orbit, scroll to zoom, use the left and right arrows to select a clip and Space to pause. Home resets the view, F11 toggles full screen and Escape exits. Capture runs in a hidden window and requires an unused output name. The [original model generator](../tools/make-windmill.py) uses Blender 4.3. The viewer embeds the finished model.

## Build a client

Add the dependency as in [getting started](getting-started.md). Import both modules from the same dependency instance.

```zig
const dep = b.dependency("geonomos", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("geonomos", dep.module("geonomos"));
exe.root_module.addImport("geonomos_desktop", dep.module("geonomos_desktop"));
```

1. Use `Window.open` to create the context, and defer its destruction until all device resources are released. `Loop.run` delivers events to `app.event(window, event)`, elapsed nanoseconds to `app.update(ns)` and logical and physical pixel sizes to `app.draw(size, drawable)`. The loop presents the back buffer. Returning false from the event handler ends the loop.
2. Build a `geometry.Camera` or use `Orbit` to pan and zoom a horizontal map. Input and UI share logical window coordinates. Use `Orbit.ndc` for picking and `Orbit.project` for world labels. Always draw the scene at the drawable size.
3. Build [meshes and instances](scene.md). Use `scene.Draw.fromBatch` to borrow each batch while submitting it to `Renderer.draw`. A revision change refreshes static geometry and shadows. Use `moving` for changing instances, `changing_mesh` for per-frame vertices and `animated` for time-dependent materials. Keep styles and batch order stable within a revision. Stationary data edited in place needs an explicit revision change.
4. Set `sun` to a camera spanning the shadow casters. The renderer builds an orthographic shadow map before view culling. It caches stationary color **and depth** across frames. A preview pass can omit detail and reduce scene resolution during camera motion. Set a culling margin for shader deformation, or disable culling with `null`.
5. Use `ui.Painter` with a premultiplied RGBA atlas for controls and labels. `ui.HitMap` maps the same rectangles to actions in paint order. A null action blocks clicks on panel backgrounds. The current grid font covers printable ASCII. Apps supply their own artwork, colors and layout.

The [example](../examples/valley/desktop.zig) owns its simulation, [input policy](../examples/valley/client.zig), [UI](../examples/valley/hud.zig), [sound effects](../examples/valley/sound.zig) and [materials](../examples/valley/shaders). The reusable [runtime](../desktop/root.zig) has no game-specific types or assets. See [audio](audio.md) for WAV loading, mixing and playback.

The [viewer](../examples/models/main.zig) uses `Renderer.Frame.fromPerspective(camera, revision)` with a [perspective camera](perspective.md). Pass `pose.draws` after sampling the animation. Keep indices, UVs and `scene.Albedo` pixels stable until the revision changes. Set `live_shadows` during renderer initialization for moving casters. This redraws the light pass and stationary receivers each frame.

## Reproduce the checks

The viewer check renders two animation phases into a hidden window, reads back the frames and verifies that attaching and removing a texture changes and restores the image.

`zig build test` includes window-independent checks of the camera, UI, input, game edits and saves. `zig build check-desktop` adds a [hidden window test](../examples/valley/check_desktop.zig) that creates an actual GL context. Linux uses SDL's offscreen driver and software Mesa. The test drives the event queue, checks the back buffer, builds and undoes a lookout, follows a visitor, resizes, captures a PNG, saves and replays the same reference game as the CLI. All files go to a temporary directory. Exact pixels may differ between drivers.

The checked-in atlas is built from the example's own SVG icons and a rasterized subset of the Liberation fonts. See [font license](../examples/valley/FONT-LICENSE.txt). Only artwork changes require regenerating it. Use the [browser check dependencies](alder-reach.md), the matching Debian `fonts-liberation` files and `node tools/bake-ui.cjs /path/to/font/directory`. The script checks the font hashes. Set `CHROME_BIN` to select a local Chromium. The normal game build does not run this tool.
