# Alder Reach

A small nature reserve demonstrates how to build a management simulation with Geonomos. Its admission prices, landscape and animal behavior are example code in [examples/valley](../examples/valley). The engine never imports the example.

## Test an investment

With Zig 0.17.1, run both layouts for one minute and again for six minutes at 15 ticks per second.

```sh
zig build valley
zig build valley -- --expand
zig build valley -- --ticks 5400
zig build valley -- --expand --ticks 5400
```

| Duration | Lookouts | Visits | Wildlife sightings | Funds |
| --- | ---: | ---: | ---: | ---: |
| 1 min | 2 | 25 | 22 | $759 |
| 1 min | 3 | 27 | 23 | $666 |
| 6 min | 2 | 133 | 116 | $1,957 |
| 6 min | 3 | 171 | 140 | $2,205 |

Both start with $480. Three trail cells and a third lookout cost $110. Each lookout adds room for four guests. A guest pays $5 at their destination and another $7 if there's a deer within 2.75 cells at that instant. Providing more destinations increases capacity. Placing them far from habitat makes wildlife harder to see. The result above is for one fixed layout and seed.

## Continue a run

```sh
zig build valley -- --expand --ticks 311 --save partial.geo
zig build valley -- --load partial.geo --ticks 589 --save resumed.geo
zig build valley -- --expand --ticks 900 --save full.geo
cmp full.geo resumed.geo
```

Use `--ticks 0` to inspect a file without advancing it. Checkpoints include the terrain, buildings, funds, visitor trips, deer, next arrival, simulation time and random seed. Each host rebuilds routes and its wildlife index on load. Undo history is local to a session.

## Replay a session

```sh
zig build valley -- --expand --ticks 900 --record walk.geor --save full.geo
zig build valley -- --replay walk.geor --save verified.geo
cmp full.geo verified.geo
```

Open `walk.geor` from **Open save or replay** in the browser. Adjust the speed, move the camera, inspect cells or skip ahead. **Return** or Escape restores your original reserve. Only a verified ending enables **Continue here**. Confirming replaces your reserve with the replay result, including up to 24 undoable edits. You can keep recording from that point. A failed check discards the preview.

Use **Download replay** to export a browser session for the same CLI check. Pass `--ticks 900` alongside `--replay` to simulate another minute after verification. A `.geo` checkpoint begins a new recording when loaded. A `.geor` recording includes the entire starting checkpoint, accepted edits and undos, their timing in simulation ticks and the final clock. It omits camera movement, sounds and previews. It requires compatible simulation rules. An older build can disagree even if it understands the file.

The example limits each recording to 1 MiB, 32,000 inputs and 24 hours of simulated time. If a recording exceeds a limit, use **Download save** to preserve your progress. Playback checks detect differences between runs. They do not authenticate a player or score.

## How the example fits together

- [land.zig](../examples/valley/land.zig) generates 40 × 32 cells with shared corner heights. The river is defined by a table of bends and a shore profile.
- [reserve.zig](../examples/valley/reserve.zig) owns the world. Every tick it admits guests, moves deer, builds a spatial snapshot, resolves visits and then removes departures. Stable handles keep random decisions independent of storage order.
- [paths.zig](../examples/valley/paths.zig) holds one reverse search per destination. Guests on the same trip share all route work. The travellers on a segment finish that step before choosing the next one.
- [recording.zig](../examples/valley/recording.zig) uses the [replay API](simulation.md#recorded-input) to verify each edit and the final state in a separate world. The browser advances that world in bounded batches so the viewer can exit at any time.
- [editor.zig](../examples/valley/editor.zig) calculates a price from unique changes. A draft goes into a private copy of the map. A second navigation cache checks lookout access and active journeys. A successful commit swaps caches, replaces the map and records the edit. A rejected edit changes none of the live data. The last 24 edits can be undone, with the same validation against current occupants.

Copying the map is inexpensive here. Large worlds can use the [editing APIs](world.md) with dirty rectangles or independently staged chunks.

## Check host compatibility

Run `zig build check-replay` with Node.js 22.2 or newer. This builds both hosts and the orchard, exchanges files in a disposable directory, tests failed loads and compares six SHA-256 digests. This catches changes in both builds even if they still agree with each other. The [reference values](../tools/check-replay.mjs) describe the current v1 scenarios. Review the effect on existing saves and recordings before updating them.

For a manual check, `zig build wasm` writes a freestanding WebAssembly module to `zig-out/web/valley.wasm`. It has no imports. After generating the files above, run the following commands.

```sh
node tools/check-web.mjs zig-out/web/valley.wasm partial.geo full.geo web.geo walk.geor web.geor
zig build valley -- --load web.geo --ticks 589 --save native.geo
cmp native.geo full.geo
zig build valley -- --replay web.geor --save from-web.geo
cmp web.geor.geo from-web.geo
```

The script builds the expansion through the host interface, checks a preview and a failed edit, compares the first 311 ticks, rejects a damaged checkpoint and then loads the native save. At tick 900 it compares every byte again. It checks a native replay and exports a different one including undo, a speed change and a paused edit. The final commands resume and replay those files on the native host. This verifies simulation state. Rasterization and wall-clock input timing can vary between machines.

## Play the 3D version

Run `zig build play` for the standalone game. See [desktop controls, saves and captures](desktop.md). Both graphical versions use the same world, animated models, picking logic and material shaders.

Run `zig build web` with Zig 0.17.1 and Python 3. Open `zig-out/web/alder-reach.html` with a WebGL 2 browser. The package contains its WebAssembly module, renderer, artwork, controls and sound generator. It makes no network requests. If your browser blocks local HTML files, run `python3 -m http.server 8000 --bind 127.0.0.1 --directory zig-out/web` from this repository and visit [the local file](http://127.0.0.1:8000/alder-reach.html).

Try building the expansion above. Select **Trail** and drag south from the existing path at (23, 18) to (23, 21), using the one-based coordinates shown by Inspect. Add a **Lookout** at (23, 22). Inspect the new tower to check the present admission price. Finish with three open lookouts and 25 sightings. You can keep playing after meeting both goals.

| Action | Mouse and keyboard | Touch |
| --- | --- | --- |
| Inspect a structure or cell | Click in Inspect mode | Tap |
| Inspect a guest or deer | Click, or press V for the next visitor and B for the next deer | Tap the guest or deer |
| Follow the selection | F or Follow | Tap Follow |
| Select tool | Toolbar or keys 1–8 | Toolbar |
| Trail, trees or clearing | Drag with the tool | Drag with one finger |
| Bridge, tower or brush | Click | Tap |
| Pan | Drag with Inspect, Shift-drag, WASD or arrows | Drag with Inspect or use two fingers |
| Zoom | Wheel, + or − | Pinch |
| Orbit | Right-drag or Q and E | Twist with two fingers |
| Face north or recenter | Compass or Home | Compass or target button |
| Pause or resume | Space | Time controls |
| Undo | Ctrl Z or Command Z | Undo |
| Field guide | H or the goal panel | Goal panel |

The normal pace is 15 ticks per second, with 1,800 ticks per displayed day. The menu and hidden tabs freeze the host clock. The browser accepts up to one second of elapsed time per frame to avoid unbounded catch-up after a stall. A pause and speed setting are stored in the checkpoint. The CLI advances an explicit number of ticks even if the browser was paused.

Quick save uses a single local browser slot. Browsers can restrict storage on local files. Use **Download save** to keep an independent copy, transfer to another browser or run `zig build valley -- --load alder-reach-900.geo --ticks 900` with your actual filename. **Open save or replay** also accepts CLI checkpoints. Audio is opt-in. No personal data or saves leave the device.

### Watch a journey

Choose **Inspect** and tap a guest crossing the river. The dots mark the [route](navigation.md#inspect-a-journey) from the guest's next cell. The panel shows the destination and remaining **simulation** seconds, rounded up. A visitor who has reached a lookout pauses to enjoy the view. This stop counts toward the estimated time back to the lodge. Selecting a deer shows its home range instead.

**Follow** centers the camera on the selected guest or deer. Zoom and orbit still work. Near the center, a [cutaway](scene.md#send-a-scene-to-a-browser) reveals the subject behind trees or buildings. Pan to release the camera and keep the details open. When a guest leaves the reserve the selection stops, even if a new guest takes the same slot. You can use these controls during replay without changing the recording.

### Browser checks

```sh
zig build web
npm ci --prefix tools --ignore-scripts --no-audit --no-fund
CHROME_BIN=/usr/bin/chromium node tools/check-browser.cjs
```

The optional test requires Node.js 20 or later and Chromium. It serves the generated document from an intercepted local origin in an offline test context, rejects other requests, and exercises the live WebGL renderer, placement, prices, undo, file round trips, corrupt data, audio, mouse and touch. The test dependency is separate from the Zig engine and the offline page.
