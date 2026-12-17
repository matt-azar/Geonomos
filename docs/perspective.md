# Perspective views and map selection

Use `geo.perspective` for a camera that shows nearby objects larger than distant ones. It takes the same right-handed Y-up world coordinates and yaw and pitch convention as `geo.geometry.Camera`. It works in a headless simulation and requires no window or graphics device.

## Build one view for drawing and input

```zig
const camera = try geo.perspective.Camera.orbit(
    .init(32, 2, 28), // target
    0.55, 0.7,        // yaw and pitch in radians
    24,               // eye-to-target distance
    .{
        .vertical_fov = std.math.pi / 3.0,
        .aspect = 1280.0 / 720.0,
        .near = 0.15,
        .far = 600,
        .depth = .negative_one_to_one,
    },
);
const world_to_clip = camera.matrix();
```

At zero yaw and pitch the eye sits on the positive Z side of the target. Increasing pitch raises the eye. For a fixed eye use `Camera.lookAt(eye, target, up_hint, lens)` with an up hint independent of the viewing direction. Rebuild the camera after moving it or changing the viewport aspect ratio.

The matrix is column-major. Multiply it by `vec4(world_position, 1)` in a vertex shader. Choose `.negative_one_to_one` for conventional OpenGL clip depth or `.zero_to_one` for SDL GPU. Both use positive Y up. The lens controls the near and far clipping planes. A very small near distance reduces the depth precision available for distant objects.

`camera.project(world_point)` returns normalized device coordinates after the perspective divide. It returns null at or behind the eye plane. Offscreen points in front still project, so a caller can position an arrow at the screen edge. `camera.unproject(ndc)` reverses the transform for depth values inside the configured range. Convert a 0 to 1 depth buffer value to `2 * depth - 1` when using the OpenGL convention.

## Pick objects, land and water

`camera.ray(x, y)` takes normalized screen coordinates from −1 to 1. `camera.pixelRay(pointer_x, pointer_y, width, height)` takes continuous coordinates measured from the viewport's upper-left corner. It rejects a pointer outside the viewport. Supply pointer and viewport sizes in the same units. Both rays start at the eye with a unit direction. They are unbounded for use with `geometry.Bounds.intersect` or `geometry.Ray.intersect`.

Use `pick` for a map with a shared water level, or pass null for bare terrain.

```zig
if (camera.pick(field, water_level, pointer_x, pointer_y, width, height)) |hit| {
    const cell = hit.z * field.width + hit.x;
    switch (hit.surface) {
        .land => selectPlot(cell, hit.point),
        .water => selectWater(cell, hit.point),
    }
}
```

The search clips to the lens before testing triangles. It returns the closest exposed terrain or horizontal water surface within the map. Terrain at exactly the water level counts as land. The water surface is selectable from above. A sky click or a point outside the map returns null. The caller decides which cells are editable and which other objects can cover the map.

## Cull a scene and choose detail

Build `var frustum = camera.frustum();` once per view. Set `frustum.distance_limit` to a radial cutoff when distant scenery is hidden by fog. Leave it null to use the six camera planes alone.

- `frustum.visible(local_bounds, transform, padding)` tests a transformed box, including a nonuniform scale, reflection or shear. Supply a nonnegative margin in world units for motion outside the mesh's rest bounds.
- `frustum.sees(sphere)` uses a cheaper sphere test. `geo.perspective.Sphere.fromBounds(local_bounds, transform)` encloses a transformed box. Both visibility tests keep objects touching a plane and can conservatively retain extra objects near corners.
- `camera.coverage(sphere)` estimates the diameter as a fraction of viewport height. The estimate uses forward depth clamped to the near plane. Equal-size models at the same depth receive equal detail even near the sides of a wide screen.
- `geo.perspective.distant(coverage, 0.05, 0.10, was_distant)` switches to a coarse mesh below 4.5% of screen height and switches back at 5.5%. Store the previous choice per object and view. The band prevents rapid swaps when the camera moves slightly.

## Compare against the standalone viewer

The optional [comparison](../tools/compare-perspective.zig) uses trusted source files from the same Dinosaur Park revision. Run it from Geonomos with Zig 0.17.1.

```sh
bash tools/compare-perspective.sh /path/to/engine/viewer /path/to/native/src
```

The script copies the viewer's camera, bounds, mesh, minimap, model and type declarations and the native terrain dependencies into temporary storage. No park art or saved games are needed. It compares 48 view matrices, 12,288 transformed spheres and 2,016 pointer samples on sloped terrain with and without water. The test includes fog culling, coverage for centers beyond the near plane and misses above the horizon. Position tolerance is 0.001 world units because the reference ray marcher refines a stepped search and Geonomos intersects individual triangles. This is a CPU comparison. It does not compare rendered frames or GPU performance.
