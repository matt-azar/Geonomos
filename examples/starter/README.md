# Pine Grove

A small standalone Geonomos game. Click an empty plot to plant a tree or a planted plot to clear it. A tree reaches full height after 31 growth ticks. Space pauses the clock. Escape closes the window.

The offline starter archive includes Zig source, a generated project manifest, and a local copy of the engine. Install Zig 0.17.1 and SDL2 with an OpenGL 3.3 driver. Extract the whole folder and run the following command from the directory containing `build.zig`.

```sh
zig build run
```

`zig build` installs the executable in `zig-out/bin`. On Windows place the official SDL2.dll beside it, then run `zig-out\bin\pine-grove.exe`. To check a hidden window, run `zig build run -- --check`. The check clicks the center plot through the native input queue, renders once and exits. On headless Linux use `SDL_VIDEODRIVER=offscreen LIBGL_ALWAYS_SOFTWARE=1 zig build run -- --check` with SDL2 and Mesa EGL installed.

The example uses the public `geonomos` and `geonomos_desktop` modules. Change `Grove.update` for the growth rule, `plant` for the click action or the two meshes in `main` to change the art. Keep `geonomos.tar.gz` alongside `build.zig.zon` for fresh builds. No browser, editor, downloaded assets or network connection are required.

Working from a Geonomos checkout instead of the offline starter? Run `python3 tools/check-consumer.py --desktop --package` at the repository root to create `zig-out/pine-grove.zip`. The packaging script runs `zig init --minimal` to assign a fresh package identity and pins the engine archive before testing the extracted project.
