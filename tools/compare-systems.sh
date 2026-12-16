#!/usr/bin/env bash
# ./tools/compare-systems.sh /path/to/trusted/native/src
set -euo pipefail
source_dir=$(cd "${1:?pass a trusted native/src directory}" && pwd)
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
cp "$source_dir"/{height_field,spatial,storage,owned,map,route,upkeep,jobs,check}.zig "$temp/"
cat > "$temp/reference.zig" <<'ZIG'
pub const owned = @import("owned.zig");
pub const terrain = @import("height_field.zig");
pub const spatial = @import("spatial.zig");
pub const map = @import("map.zig");
pub const route = @import("route.zig");
pub const jobs = @import("jobs.zig");
ZIG
zig test --dep geonomos --dep reference -Mroot=tools/systems.zig \
  -Mgeonomos=src/root.zig -Mreference="$temp/reference.zig"
if [[ ${2:-} == --bench ]]; then
    zig run -OReleaseFast --dep geonomos --dep reference -Mroot=tools/measure.zig \
        -Mgeonomos=src/root.zig -Mreference="$temp/reference.zig"
fi
