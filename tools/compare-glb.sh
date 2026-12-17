#!/usr/bin/env bash
# Run with a trusted engine/viewer directory and one or more rigged GLBs.
set -euo pipefail
viewer=${1:?pass a trusted engine/viewer directory}
shift
if [[ $# == 0 ]]; then echo "Expected at least one rigged GLB" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/.zig-cache"
temp=$(mktemp -d "$root/.zig-cache/rig.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
cp "$viewer"/{glb,model_data,dino_math,mesh,types}.zig "$temp/"
# Only the decoder and the viewer's animation math are used. Leave out
# test fixtures and the game's procedural animation and simulation.
touch "$temp/glb_test.zig"
cat > "$temp/park.zig" <<'ZIG'
pub const pose_apply = struct { pub const Quat = [4]f32; };
ZIG
cat > "$temp/reference.zig" <<'ZIG'
pub const decoder = @import("glb.zig");
pub const model = @import("model_data.zig");
pub const math = @import("dino_math.zig");
ZIG
zig run --dep geonomos --dep reference "-Mroot=$root/tools/compare-glb.zig" \
    "-Mgeonomos=$root/src/root.zig" --dep park "-Mreference=$temp/reference.zig" "-Mpark=$temp/park.zig" \
    -- "$@"
