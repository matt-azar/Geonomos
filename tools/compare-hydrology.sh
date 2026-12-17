#!/usr/bin/env bash
# Only compile a trusted, pinned set of reference files in a temporary tree.
set -euo pipefail
source_dir=$(cd "${1:?pass the root of the game checkout}" && pwd)
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
mkdir "$temp/native" "$temp/engine"
cp "$source_dir"/native/src/{erosion,water_survey,height_field,spatial,storage,owned,map,upkeep}.zig "$temp/native/"
cp "$source_dir"/engine/{world_grid,world,world_test}.zig "$source_dir"/engine/generation/terrain.zig "$temp/engine/"

# The survey uses only the allocator from the host layer. Bind that single
# name to the standalone allocator in this test, leaving both sources intact.
echo 'pub const allocator = @import("owned.zig").allocator;' > "$temp/native/gdext.zig"
cat > "$temp/native/root.zig" <<'ZIG'
pub const map = @import("map.zig");
pub const storage = @import("storage.zig");
pub const erosion = @import("erosion.zig");
pub const survey = @import("water_survey.zig").survey;
pub const Pairs = @import("spatial.zig").List(i32);
ZIG
cat > "$temp/engine/root.zig" <<'ZIG'
pub const terrain = @import("terrain.zig");
pub const Grid = @import("world_grid.zig").Grid;
ZIG
zig test --dep geonomos --dep reference --dep park -Mroot=tools/compare-hydrology.zig \
    -Mgeonomos=src/root.zig --dep park -Mreference="$temp/engine/root.zig" \
    -Mpark="$temp/native/root.zig" --test-filter 'hydrology:'
