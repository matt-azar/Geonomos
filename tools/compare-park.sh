#!/usr/bin/env bash
# Read a trusted, pinned revision without touching a Dinosaur Park checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=matt-azar/dinosaur-park
head=$(gh api "repos/$repo/branches/dev" --jq .commit.sha)
echo "Dinosaur Park dev: $head"
if [[ $# == 0 ]]; then
    echo "To compile the reference files after review: $0 $head"
    exit 0
fi
if [[ $# != 1 || ! $1 =~ ^[0-9a-f]{40}$ ]]; then
    echo "Expected one full commit ID" >&2
    exit 2
fi
rev=$1
echo "Reference: $rev  Geonomos checkout: $(git rev-parse HEAD)  Zig: $(zig version)"
mkdir -p .zig-cache
temp=$(mktemp -d "$PWD/.zig-cache/park.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
export TMPDIR="$temp"
gh api "repos/$repo/git/trees/$rev?recursive=1" > "$temp/tree.json"
for path in engine/clock.zig native/src/{rng,height_field,spatial,storage,owned,map,route,upkeep,jobs,check}.zig; do
    expected=$(jq -er --arg p "$path" '.tree[] | select(.path == $p and .type == "blob") | .sha' "$temp/tree.json")
    file="$temp/${path##*/}"
    gh api "repos/$repo/contents/$path?ref=$rev" -H 'Accept: application/vnd.github.raw+json' > "$file"
    if [[ $(git hash-object "$file") != "$expected" ]]; then
        echo "Unexpected contents for $path" >&2
        exit 1
    fi
done
for pair in compare:rng compare-clock:clock; do
    zig test --dep geonomos --dep reference "-Mroot=tools/${pair%:*}.zig" \
        -Mgeonomos=src/root.zig "-Mreference=$temp/${pair#*:}.zig"
done
bash tools/compare-systems.sh "$temp"
