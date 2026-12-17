#!/usr/bin/env bash
# Isolate the viewer's actual orbit, culling, minimap and terrain routines.
set -euo pipefail
viewer=$(cd "${1:?pass a trusted engine/viewer directory}" && pwd)
native=$(cd "${2:?pass a trusted native/src directory}" && pwd)
cd "$(dirname "$0")/.."
mkdir -p .zig-cache
temp=$(mktemp -d "$PWD/.zig-cache/viewer.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
mkdir -p "$temp/viewer" "$temp/native"
cp "$viewer"/{camera,mesh,types,bounds,model_data,minimap}.zig "$temp/viewer/"
cp "$native"/{map,storage,owned,upkeep,height_field}.zig "$temp/native/"
# Zig resolves paths referenced only by unused declarations and game tests.
# Leave these modules empty so accidentally using any such path fails to build.
mkdir "$temp/data"
touch "$temp"/{clock,dinos,entities,simulation,venue_design,data/roof_heights}.zig
touch "$temp"/viewer/{residents,scenery,font,hud,overlay,overlay_shapes}.zig
cat > "$temp/reference.zig" <<'ZIG'
pub const camera = @import("viewer/camera.zig");
pub const bounds = @import("viewer/bounds.zig");
pub const minimap = @import("viewer/minimap.zig");
ZIG
cat > "$temp/native/park.zig" <<'ZIG'
pub const map = @import("map.zig");
pub const storage = @import("storage.zig");
ZIG
zig test --dep geonomos --dep reference --dep park -Mroot=tools/compare-perspective.zig \
    -Mgeonomos=src/root.zig --dep park "-Mreference=$temp/reference.zig" "-Mpark=$temp/native/park.zig"
