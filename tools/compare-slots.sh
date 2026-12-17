#!/usr/bin/env bash
# Run the game writer, parser and directory against throwaway saves.
set -euo pipefail
source_dir=$(cd "${1:?pass a trusted game source directory}" && pwd)
cd "$(dirname "$0")/.."
mkdir -p .zig-cache
temp=$(mktemp -d "$PWD/.zig-cache/slots.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
cp "$source_dir"/engine/{clock,format,save,slots,catalog}.zig "$temp/"
# Zig resolves even unused import paths. The fixture never loads a catalog,
# so any dependency on the game data below must fail at compile time.
if [[ -f "$source_dir/engine/desktop_lock.zig" ]]; then
    cp "$source_dir/engine/desktop_lock.zig" "$temp/"
fi
mkdir "$temp/data"
touch "$temp"/{resources,save_test,catalog_test,data/building,data/research,data/species,data/settings}.zig
cat > "$temp/reference.zig" <<'ZIG'
pub const slots = @import("slots.zig");
pub const save = @import("save.zig");
pub const format = @import("format.zig");
ZIG
zig test --dep geonomos --dep reference -Mroot=tools/compare-slots.zig \
    -Mgeonomos=src/root.zig -Mreference="$temp/reference.zig"
