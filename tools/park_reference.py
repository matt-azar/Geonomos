"""Read a reviewed reference by commit ID. Only write verified files into a new directory."""

import hashlib
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = "matt-azar/dinosaur-park"
MODULES = {
    "native/src": "rng height_field spatial storage owned map route upkeep jobs check rows erosion water_survey ground",
    "engine": (
        "clock finance resources resource_test pack slots format save catalog world world_grid world_test "
        "command_queue events entities entity_test visitor_codec vehicle_motion generation/terrain"
    ),
    "engine/viewer": "camera mesh types bounds model_data minimap png",
}


def files(tree, options):
    names = {f"{folder}/{name}.zig" for folder, words in MODULES.items() for name in words.split()}
    names.update(
        {
            "engine/park_log.zig",
            "engine/desktop_lock.zig",
            "engine/benchmark.zig",
            "engine/vehicle_dock.zig",
            "engine/viewer/bindings.zig",
            "engine/viewer/tree_brush.zig",
            "engine/sound/mixer.zig",
        }.intersection(tree)
    )
    if "--standalone" in options:
        names.update(
            p
            for p in tree
            if p.startswith(("engine/", "native/src/"))
            and p.endswith((".zig", ".json", ".land", ".dpt", ".csv", ".txt"))
        )
    if "--models" in options:
        names.update(("engine/viewer/glb.zig", "engine/viewer/dino_math.zig"))
        names.update(
            p
            for p in tree
            if p.startswith("assets/models/") and p.endswith((".glb", "_albedo.png", "_normal.png", "_orm.png"))
        )
    return sorted(names)


def fetch(destination, rev, options):
    if not re.fullmatch("[a-f0-9]{40}", rev) or set(options) - {"--standalone", "--models"}:
        raise ValueError("expected a reviewed full SHA and optional --standalone or --models")
    destination.mkdir()
    result = json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/git/trees/{rev}?recursive=1"]))
    if result.get("truncated"):
        raise ValueError("incomplete reference tree")
    tree = {item["path"]: item for item in result["tree"] if item["type"] == "blob"}

    def download(path):
        if not re.fullmatch(r"[A-Za-z0-9_./-]+", path) or ".." in path.split("/"):
            raise ValueError(f"invalid reference path {path}")
        item = tree[path]
        if item["mode"] not in ("100644", "100755"):
            raise ValueError(f"not a regular file: {path}")
        body = subprocess.check_output(
            [
                "gh",
                "api",
                f"repos/{REPO}/git/blobs/{item['sha']}",
                "-H",
                "Accept: application/vnd.github.raw+json",
            ]
        )
        if hashlib.sha1(b"blob %d\x00" % len(body) + body).hexdigest() != item["sha"]:
            raise ValueError(f"unexpected contents for {path}")
        output = destination / path
        output.parent.mkdir(exist_ok=True, parents=True)
        output.write_bytes(body)

    names = files(tree, options)
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(download, names))
    print(f"{len(names)} files verified at {rev}")


if __name__ == "__main__":
    fetch(Path(sys.argv[1]), sys.argv[2], sys.argv[3:])
