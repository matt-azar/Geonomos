#!/usr/bin/env bash
# Read a trusted, pinned revision without touching a Dinosaur Park checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
head=$(gh api repos/matt-azar/dinosaur-park/branches/dev --jq .commit.sha)
echo "Dinosaur Park dev: $head"
if [[ $# == 0 ]]; then
    echo "To compile selected files after review: $0 $head [--standalone] [--models]"
    exit 0
fi
echo "Reference: $1  Geonomos checkout: $(git rev-parse HEAD)  Zig: $(zig version)"
mkdir -p .zig-cache
temp=$(mktemp -d "$PWD/.zig-cache/park.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
export TMPDIR="$temp"
source_dir="$temp/source"
python3 tools/park_reference.py "$source_dir" "$@"
game="$source_dir/engine"
native="$source_dir/native/src"
cat > "$source_dir/reference.zig" <<'ZIG'
pub const rows = @import("native/src/rows.zig");
pub const commands = @import("engine/command_queue.zig");
pub const events = @import("engine/events.zig");
pub const pack = @import("engine/pack.zig");
pub const resources = @import("engine/resources.zig");
ZIG
compare() {
    zig test --dep geonomos --dep reference "-Mroot=tools/$1.zig" \
        -Mgeonomos=src/root.zig "-Mreference=$2"
}
compare compare "$native/rng.zig"
compare compare-clock "$game/clock.zig"
compare compare-runtime "$source_dir/reference.zig"
compare compare-finance "$game/finance.zig"
compare compare-resources "$source_dir/reference.zig"
compare compare-png "$game/viewer/png.zig"
bash tools/compare-systems.sh "$native"
bash tools/compare-hydrology.sh "$source_dir"
bash tools/compare-vehicle.sh "$source_dir"
bash tools/compare-slots.sh "$source_dir"
bash tools/compare-perspective.sh "$game/viewer" "$native"
if [[ -f "$game/benchmark.zig" && -f "$game/viewer/bindings.zig" && -f "$game/viewer/tree_brush.zig" && -f "$game/sound/mixer.zig" ]]; then
    bash tools/compare-management.sh "$game"
fi
shift
for option in "$@"; do
    case "$option" in
        --standalone) python3 -B tools/standalone.py "$source_dir" ;;
        --models)
            bash tools/compare-glb.sh "$game/viewer" "$source_dir"/assets/models/*.glb
            zig run -OReleaseSafe --dep geonomos --dep reference -Mroot=tools/compare-png.zig \
                -Mgeonomos=src/root.zig "-Mreference=$game/viewer/png.zig" -- "$source_dir"/assets/models/*.png
            ;;
    esac
done
