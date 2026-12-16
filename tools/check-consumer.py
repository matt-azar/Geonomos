"""Test independent Geonomos consumers from a local source package."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tools" / "consumer"


def package(source):
    """Reproducible tracked sources with working-tree contents and Git modes."""
    files = subprocess.check_output(["git", "ls-files", "--stage", "-z"], cwd=ROOT)
    with source.open("wb") as raw, gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.GNU_FORMAT) as archive:
            for entry in files.decode("utf-8").split("\0"):
                if not entry:
                    continue
                meta, name = entry.split("\t", 1)
                mode, _, stage = meta.split()
                if mode not in ("100644", "100755") or stage != "0":
                    raise ValueError(f"Expected a tracked source file at {name}")
                if name.startswith(".github/") or name == ".gitignore":
                    continue
                info = tarfile.TarInfo("geonomos/" + name)
                info.mode = 0o755 if mode == "100755" else 0o644
                with (ROOT / name).open("rb") as f:
                    info.size = os.fstat(f.fileno()).st_size
                    archive.addfile(info, f)


def bindings(editor, work, env):
    """Use the selected editor's actual layout and built-in method hashes."""
    for flag in ["--dump-gdextension-interface", "--dump-extension-api"]:
        subprocess.run([editor, "--headless", flag], cwd=work, env=env, check=True)
    api = json.loads((work / "extension_api.json").read_text(encoding="utf-8"))
    header = api["header"]
    if (header["version_major"], header["version_minor"]) < (4, 7):
        raise SystemExit("This optional fixture uses the Godot 4.7 GDExtension API.")
    if struct.calcsize("P") != 8 or sys.byteorder != "little":
        raise SystemExit("The optional fixture currently targets little-endian 64-bit editors.")
    layout = ("double" if header["precision"] == "double" else "float") + "_64"
    table = next(t for t in api["builtin_class_sizes"] if t["build_configuration"] == layout)
    sizes = {t["name"]: t["size"] for t in table["sizes"]}
    methods = {
        (c["name"], method["name"]): method["hash"]
        for c in api["builtin_classes"] for method in c.get("methods", [])
    }
    lines = ["#include <stdint.h>"]
    for label, key in [("Name", "StringName"), ("String", "String"), ("Bytes", "PackedByteArray"),
                       ("Ints", "PackedInt32Array"), ("Floats", "PackedFloat32Array")]:
        size = sizes[key]
        if size % 8:
            raise ValueError(f"Unexpected {key} layout")
        lines.append(f"typedef struct {{ uint64_t words[{size // 8}]; }} Host{label};")
    for label, key, name in [("BYTE_SIZE", "PackedByteArray", "size"),
                             ("BYTE_RESIZE", "PackedByteArray", "resize"),
                             ("FLOAT_SIZE", "PackedFloat32Array", "size"),
                             ("INT_RESIZE", "PackedInt32Array", "resize")]:
        lines.append(f"#define {label}_HASH {methods[key, name]}LL")
    (work / "host_api.h").write_text("\n".join(lines) + "\n", encoding="ascii")


def verify(editor, project, env):
    args = [editor, "--headless", "--path", project]
    # Godot 4.7.2 on Linux can abort at exit if a newly discovered class
    # loads midway through its first scan. Let the editor discover the files
    # without executing addons, then load the extension in a normal import.
    for stage, flags in [("discovery", ["--recovery-mode"]), ("import", [])]:
        result = subprocess.run(args + ["--import", *flags], cwd=project, env=env,
                                capture_output=True, text=True, timeout=120)
        if result.returncode or "ERROR:" in result.stderr:
            print(result.stdout, result.stderr, file=sys.stderr)
            raise SystemExit(f"Godot {stage} failed ({result.returncode})")
        listing = project / ".godot" / "extension_list.cfg"
        if not listing.exists() or "res://probe.gdextension" not in listing.read_text(encoding="utf-8").splitlines():
            raise SystemExit(f"Godot {stage} did not list the extension")
        print(f"Godot {stage} passed", flush=True)
    check = subprocess.run(args + ["--script", "res://verify.gd", "--quit-after", "120"],
                           cwd=project, env=env, capture_output=True, text=True, timeout=60)
    print(check.stdout, end="")
    if check.returncode or "GEONOMOS_HOST_OK" not in check.stdout or "ERROR:" in check.stderr:
        print(check.stderr, file=sys.stderr)
        raise SystemExit(f"Godot consumer check failed ({check.returncode})")


def starter(root, optimize):
    """Ship only sources and the pinned archive. Test a fresh extraction."""
    work = root / "pine_grove"
    work.mkdir()
    subprocess.run(["zig", "init", "--minimal"], cwd=work, check=True)
    shutil.copy2(root / "geonomos.tar.gz", work)
    subprocess.run(["zig", "fetch", "--save=geonomos", "geonomos.tar.gz"], cwd=work, check=True)
    for name in ("build.zig", "main.zig", "README.md"):
        shutil.copy2(ROOT / "examples" / "starter" / name, work)
    shutil.copy2(ROOT / "LICENSE", work)
    bundle = root / "pine-grove.zip"
    files = ["README.md", "LICENSE", "build.zig", "build.zig.zon", "main.zig", "geonomos.tar.gz"]
    with zipfile.ZipFile(bundle, "w", zipfile.ZIP_DEFLATED) as out:
        for name in files:
            out.write(work / name, "pine-grove/" + name)
    with zipfile.ZipFile(bundle) as archive:
        archive.extractall(root / "extracted")
    extracted = root / "extracted" / "pine-grove"
    if (extracted / "geonomos.tar.gz").read_bytes() != (root / "geonomos.tar.gz").read_bytes():
        raise ValueError("Embedded engine package changed in transit")
    env = dict(os.environ)
    if sys.platform == "linux":
        env.update(SDL_VIDEODRIVER="offscreen", LIBGL_ALWAYS_SOFTWARE="1")
    subprocess.run(["zig", "build", f"-Doptimize={optimize}"], cwd=extracted, env=env, check=True)
    exe = "pine-grove.exe" if os.name == "nt" else "pine-grove"
    subprocess.run([extracted / "zig-out" / "bin" / exe, "--check"], cwd=root,
                   env=env, timeout=45, check=True)


def receipt(root, desktop):
    """Report local hashes. Only associate the files with a clean commit."""
    names = ["geonomos.tar.gz"] + (["pine-grove.zip"] if desktop else [])
    sha = {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in names}
    manifest = (root / "consumer" / "build.zig.zon").read_text(encoding="utf-8")
    hashes = re.findall(r'\.hash\s*=\s*"(geonomos-[^"]+)"', manifest)
    if len(hashes) != 1:
        raise ValueError("Expected a single Geonomos dependency hash from zig fetch")
    package_hash = hashes[0]
    if desktop and package_hash not in (root / "pine_grove" / "build.zig.zon").read_text(encoding="utf-8"):
        raise ValueError("Desktop and headless clients pinned different package hashes")
    clean = not subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT)
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip() if clean else None
    result = {
        "commit": revision, "zig": subprocess.check_output(["zig", "version"], text=True).strip(),
        "package_hash": package_hash, "sha256": sha,
    }
    (root / "geonomos.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    return names + ["geonomos.json"]


def run(root, editor, optimize, desktop):
    package(root / "geonomos.tar.gz")
    work = root / "consumer"
    project = root / "host"
    project.mkdir()
    work.mkdir()
    for name in ("build.zig", "build.zig.zon", "probe.zig", "adapter.c"):
        shutil.copy2(FIXTURE / name, work)
    subprocess.run(["zig", "fetch", "--save=geonomos", "../geonomos.tar.gz"], cwd=work, check=True)
    build = ["zig", "build", f"-Doptimize={optimize}"]
    if editor:
        home = root / "home"
        home.mkdir()
        env = dict(os.environ, HOME=str(home), XDG_CACHE_HOME=str(home / "cache"),
                   XDG_DATA_HOME=str(home / "data"), XDG_CONFIG_HOME=str(home / "config"))
        bindings(editor, work, env)
        build.append("-Dgodot=true")
    subprocess.run(build, cwd=work, check=True)
    output = work / "zig-out"
    exe = "probe.exe" if os.name == "nt" else "probe"
    subprocess.run([output / "bin" / exe], cwd=project, check=True)
    if desktop:
        starter(root, optimize)
    if editor:
        for name in ("project.godot", "verify.gd", "probe.gdextension"):
            shutil.copy2(FIXTURE / name, project)
        lib = "probe.dll" if os.name == "nt" else "libprobe.dylib" if sys.platform == "darwin" else "libprobe.so"
        shutil.copy2(output / ("bin" if os.name == "nt" else "lib") / lib, project)
        verify(editor, project, env)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--desktop", action="store_true", help="Build and check the extracted desktop starter")
    parser.add_argument("--godot", nargs="?", const="godot", help="Also test with a Godot 4.7 editor")
    parser.add_argument("--package", action="store_true", help="Keep the tested source archive in zig-out")
    parser.add_argument("--optimize", choices=("debug", "safe", "fast", "small"), default="debug")
    opts = parser.parse_args()
    editor = shutil.which(opts.godot) if opts.godot else None
    if opts.godot and not editor:
        parser.error("Could not find the selected Godot editor")
    cache = ROOT / ".zig-cache"
    cache.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="consumer-", dir=cache) as temp:
        run(Path(temp), editor, opts.optimize, opts.desktop)
        if opts.package:
            for name in receipt(Path(temp), opts.desktop):
                target = ROOT / "zig-out" / name
                target.parent.mkdir(exist_ok=True)
                os.replace(Path(temp) / name, target)
                print(f"Verified {target}")
