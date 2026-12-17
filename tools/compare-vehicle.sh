#!/usr/bin/env bash
# Use a trusted, pinned game checkout. Never build inside that checkout.
set -euo pipefail
source_dir=$(cd "${1:?pass a game source directory}" && pwd)
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
cp "$source_dir"/engine/{vehicle_motion,clock,entities,entity_test,visitor_codec}.zig "$temp/"
cp "$source_dir"/native/src/{storage,map,owned,height_field,ground,upkeep}.zig "$temp/"
cat > "$temp/reference.zig" <<'ZIG'
pub const motion = @import("vehicle_motion.zig");
pub const entities = @import("entities.zig");
ZIG
# Compare the geometric primitives independently of game-specific garage rules.
if [[ -f "$source_dir/engine/vehicle_dock.zig" ]]; then
    dock="$source_dir/engine/vehicle_dock.zig"
    {
        echo 'const std = @import("std"); const park = @import("park"); const pi: f64 = std.math.pi;'
        sed -n '/^const Pose = struct {/,/^    fn clear(/{ /^    fn clear(/!p; }' "$dock"
        echo '};'
        sed -n '/^const Piece = /p; /^fn arc(/,/^}/p; /^fn tangent(/,/^}/p' "$dock"
        echo 'pub const solve = tangent;'
    } > "$temp/dock.zig"
    echo 'pub const dock = @import("dock.zig");' >> "$temp/reference.zig"
fi
cat > "$temp/native.zig" <<'ZIG'
pub const map = @import("map.zig");
pub const ground = @import("ground.zig");
pub const storage = @import("storage.zig");
// canPullOut reads only the cell size through the world's map.
pub const world = struct {
    const State = struct { map: map.Map };
    var state: State = undefined;
    pub fn get() *State { return &state; }
};
ZIG
zig test --dep geonomos --dep reference --dep park -Mroot=tools/compare-vehicle.zig \
    -Mgeonomos=src/root.zig --dep park -Mreference="$temp/reference.zig" \
    -Mpark="$temp/native.zig" --test-filter 'standalone driver'
