#!/usr/bin/env bash
set -euo pipefail
game=$(cd "${1:?pass a trusted engine directory}" && pwd)
cd "$(dirname "$0")/.."
mkdir -p .zig-cache
temp=$(mktemp -d "$PWD/.zig-cache/management.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
cp "$game"/{benchmark,viewer/bindings}.zig "$temp/"
# Unused imports must resolve, but no game or renderer is linked.
touch "$temp"/{simulation,clock,format,benchmark_walk,reserve,park}.zig
# Isolate two pure functions. Leave the game's audio catalog, devices
# and build policies in the reference tree.
{
    echo 'const std = @import("std");'
    sed -n '/^pub const Vec = /,/^pub const Emitter = /{ /^pub const Emitter = /!p; }' "$game/sound/mixer.zig"
    echo 'pub fn gains(p: Vec, reach: f32) [2]f32 { const g=(Listener{}).spatial(p,reach); return .{g.l,g.r}; }'
    sed -n '/^const density = /p; /^fn keep(/,/^}/p' "$game/viewer/tree_brush.zig"
    echo 'pub const densities = density; pub const selected = keep;'
} > "$temp/sampling.zig"
cat > "$temp/reference.zig" <<'ZIG'
pub const sampling = @import("sampling.zig");
pub const input = @import("bindings.zig");
pub const stats = @import("benchmark.zig");
ZIG
zig test --dep geonomos --dep reference -Mroot=tools/compare-management.zig \
    -Mgeonomos=src/root.zig --dep park "-Mreference=$temp/reference.zig" "-Mpark=$temp/park.zig"
