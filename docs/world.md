# Building and editing a world

The editor and the simulation can share the same row-major grids. A cell covers the square between four adjacent corners. Cell (0, 0) spans the origin to one cell size in X and Z. Positive Y points up.

## From a click to a cell

1. Build an orthographic `geometry.Camera.orbit` from a center, yaw and pitch in radians, a vertical span in world units and the viewport width divided by its height.
2. Convert a pointer to normalized coordinates. X goes from −1 at the left edge to 1 at the right. Y goes from 1 at the top to −1 at the bottom.
3. Call `camera.ray(x, y, distance)` with a distance beyond the visible landscape. Pass the ray to `field.pick`. It visits cells in ray order and intersects the same two triangles used by `field.heightAt`.
4. Use the returned cell coordinates for a grid tool, or the world-space hit point for a brush. A miss returns null. The picker sees the ground only. Handle objects and a water plane separately when appropriate.

## Preview, commit and undo

`layout.Stroke` enumerates a drag as a four-connected line, including both endpoints. Reverse the drag to visit exactly the same cells in reverse order. `layout.Footprint.init` checks rectangular placements against bounds before yielding any cells.

Use a `layout.Plan(Tile)` to stage a set of edits. Each change records its previous and proposed values. Staging the same cell again revises the proposal. Staging its original value cancels the change. The application can inspect the resulting unique cells once to calculate the price or reject an illegal footprint.

```zig
var plan = geo.layout.Plan(Tile).init(allocator);
defer plan.deinit();
var stroke = geo.layout.Stroke.init(start, end);
while (stroke.next()) |p| try plan.set(tiles, p.index(width), .trail);
try checkBudgetAndAccess(plan.changes());
try plan.apply(tiles, .forward);
```

Apply `.reverse` to undo. Each apply checks every affected cell before its first write. A competing edit to a touched cell returns `error.Conflict`. An unrelated edit is preserved. Do not apply the same plan to a resized layer. Applications own any money, undo history and navigation invalidation associated with a commit.

A `terrain.Brush` prepares a `terrain.Edit` for a circular raise, lower or level operation. `preview` takes a read-only view and returns the half-open cell rectangle affected by the corner changes. Validate the proposed terrain against buildings and routes, then apply the edit to the corresponding writable corner slice. Rebuild render geometry and movement costs for the affected cells, including any extra margin needed by a normal or cost filter.

The [indexed terrain guide](scene.md#build-indexed-terrain) shows how to upload changed vertices and seam normals to a renderer. Terrain patches and their bounds are derived data. Rebuild them from the saved corner heights.

## Moving through the grid

A `motion.Walker` records one segment at a time. At rest call `depart(next_cell, duration_in_ticks)` after checking navigation. Call `advance` on each fixed tick. It signals arrival once. Before moving again, reconsider routes if the map changed. A longer duration can represent a diagonal, a slow surface or a slower animal.

Render with `position(width, cell_size, alpha)`. It interpolates X and Z without mutating the walker. Sample terrain height at the resulting position or use a bridge deck height. Check `valid(width, depth)` before using decoded handles as indices. A legal adjacent segment can still be blocked by a game rule.
