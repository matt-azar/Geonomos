"""Compare two disposable standalone simulator builds. See docs/separation.md."""

import argparse
import shutil
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path

from stress_park import stress

ROOT = Path(__file__).resolve().parents[1]


def span(text, start, stop, replacement):
    if text.count(start) != 1:
        raise ValueError(f"review changed reference around {start!r}")
    a = text.index(start)
    b = text.index(stop, a + len(start))
    return text[:a] + replacement + text[b:]


def adapter(path, transform):
    text = path.read_text()
    updated = transform(text)
    if updated == text:
        raise ValueError(f"adapter did not apply to {path.name}")
    path.write_text(updated)


def substitute(root):
    """Only called on our own temporary copy. Keep game schemas and policies."""
    engine = root / "engine"
    native = root / "native/src"
    for name in ("standalone", "world", "animals", "main"):
        adapter(native / f"{name}.zig", lambda s: s.replace('@import("rng.zig")', '@import("geonomos").rng'))
    (native / "rng.zig").unlink()

    (engine / "command_queue.zig").write_text("""
pub fn Queue(comptime Action: type) type {
    return @import("geonomos").commands.Queue(Action, .{});
}
""")
    adapter(
        engine / "events.zig",
        lambda s: span(
            s,
            "pub const Stream = struct",
            "const t = std.testing;",
            'pub const Stream = @import("geonomos").events.Stream(Event, capacity);\n\n',
        ),
    )

    # Keep the game's clock fields and speed validation for save compatibility.
    def clock(s):
        s = span(
            s,
            "    pub fn frame(",
            "\n    }",
            """
    fn portable(self: Clock) @import("geonomos").Clock {
        return .{ .hz = HZ, .tick = self.tick, .speed_milli = @as(u16,self.speed)*1000,
            .phase = @as(u64,self.phase)*1000, .paused = self.paused };
    }
    pub fn frame(self: *Clock, ns: u64) !u8 {
        try self.validate();
        var c = self.portable();
        try c.accumulateLimited(ns, MAX_TICKS);
        self.phase = @intCast(@divExact(c.phase,1000));
        return @intCast(c.pending);""",
        )
        return span(
            s,
            "    pub fn step(",
            "\n    }",
            """
    pub fn step(self: *Clock) !u64 {
        var c = self.portable();
        self.tick = try c.step();
        return self.tick;""",
        )

    adapter(engine / "clock.zig", clock)

    # Standalone CLI only. Keep its list storage and reporting interface.
    adapter(
        native / "jobs.zig",
        lambda s: (
            (ROOT / "tools/park_jobs.zig").read_text()
            + "\n"
            + s[s.index("pub fn Lists(") : s.index("/// Configure the standalone pool")]
        ),
    )

    adapter(
        native / "rows.zig",
        lambda s: (ROOT / "tools/park_rows.zig").read_text() + "\n" + s[s.index("pub fn names(") :],
    )

    (engine / "resources.zig").write_text("""
const res = @import("geonomos").resources;
pub const Store = res.Store;
pub const Entry = res.Entry;
pub const options = res.Options{ .magic = "DPASSET1".* };
pub const max_name = res.max_name;
pub const max_entries = options.max_entries;
""")
    (engine / "pack.zig").write_text("""
const std = @import("std");
pub fn build(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, names: []const []const u8) ![]u8 {
    return @import("geonomos").resources.buildFiles(a, io, dir, names, @import("resources.zig").options);
}
""")
    for name, args in (("main", "init.gpa, init.io, args[2]"), ("catalog", "allocator, io, path")):
        io, path = args.rsplit(", ", 1)
        adapter(
            engine / f"{name}.zig",
            lambda s, args=args, io=io, path=path: s.replace(
                f"resources.Store.open({args})",
                f"resources.Store.open({io}, .cwd(), {path}, resources.options)",
            ),
        )

    # Keep the game's map, approach policy and wire fields. Replace the
    # transient motor logic, including re-opening a partially closed leaf.
    adapter(
        engine / "park_gates.zig",
        lambda s: span(
            s,
            "            if (v.timer > 0)",
            "            v.publish(m);",
            """
            const gates = @import("geonomos").gates;
            var drive = gates.Motor{ .travelled = v.slide, .remaining = v.timer };
            _ = drive.tick(.{ .travel = steps, .clearance = clear, .hold = hold });
            v.slide = @intCast(drive.travelled);
            v.timer = @intCast(drive.remaining);
""",
        ),
    )


def build(root, output, candidate=False):
    args = ["zig", "build-exe", "-OReleaseSafe"]
    if candidate:
        args += ["--dep", "geonomos"]
    args += ["--dep", "park", f"-Mroot={root}/engine/main.zig", "-OReleaseSafe"]
    if candidate:
        args += ["--dep", "geonomos"]
    args += [f"-Mpark={root}/native/src/standalone.zig"]
    if candidate:
        args += ["-OReleaseSafe", f"-Mgeonomos={ROOT}/src/root.zig"]
        # The opening does not guarantee an active gate. Run the game's
        # focused save, clearance and closing test on the adapter as well.
        gate = [
            "zig",
            "test",
            "--test-filter",
            "a driver opens a pair",
            "--dep",
            "geonomos",
            "--dep",
            "park",
            f"-Mroot={root}/engine/park_gates.zig",
            "--dep",
            "geonomos",
            f"-Mpark={root}/native/src/standalone.zig",
            f"-Mgeonomos={ROOT}/src/root.zig",
        ]
        gate_source = (root / "engine/park_gates.zig").read_text()
        if 'test "a driver opens a pair' not in gate_source:
            raise ValueError("review changed standalone gate test")
        subprocess.run(gate, check=True, cwd=output.parent)
    subprocess.run([*args, f"-femit-bin={output}"], check=True, cwd=output.parent)


def run(program, *args):
    return subprocess.run(
        [program, *map(str, args)], check=True, stdout=subprocess.PIPE, cwd=program.parent
    ).stdout


def equal(label, actual, expected):
    if actual != expected:
        raise RuntimeError(f"{label} differs: {sha256(actual).hexdigest()} vs {sha256(expected).hexdigest()}")
    print(label, len(actual), "bytes", sha256(actual).hexdigest(), flush=True)


def compare(source, work):
    candidate = work / "copy"
    for folder in ("engine", "native/src"):
        shutil.copytree(
            source / folder,
            candidate / folder,
            ignore=shutil.ignore_patterns(".git", ".zig-cache", "zig-out", "zig-pkg"),
        )
    substitute(candidate)
    control, trial = work / "control", work / "trial"
    with ThreadPoolExecutor(2) as pool:
        original = pool.submit(build, source, control)
        build(candidate, trial, True)
        original.result()
    original_pack, new_pack = work / "control.pack", work / "trial.pack"
    for program, dest in ((control, original_pack), (trial, new_pack)):
        run(program, "pack", dest, source, "engine/data/game.json", "engine/examples/park.json")
    equal("Pack", new_pack.read_bytes(), original_pack.read_bytes())
    equal("Pack listing", run(trial, "assets", original_pack), run(control, "assets", new_pack))
    plan = source / "engine/examples/park.json"
    start = work / "initial"
    other = work / "other"
    run(control, "new", 12345, 128, "--save", start)
    run(trial, "new", 12345, 128, "--save", other)
    equal("Island", other.read_bytes(), start.read_bytes())
    for fps, steps in ((3, 48), (59, 120)):
        base, paced = work / f"base-{fps}", work / f"trial-{fps}"
        report = run(control, "pace", start, fps, 2, 4, "--save", base)
        if f"steps={steps} ".encode() not in report:
            raise RuntimeError("unexpected reference frame budget")
        equal(f"Pacing at {fps} FPS", run(trial, "pace", start, fps, 2, 4, "--save", paced), report)
        equal("Paced checkpoint", paced.read_bytes(), base.read_bytes())
    final = work / "final"
    baseline = run(control, "commands", start, plan, 41200, "--threads", 1, "--save", final)
    if not baseline or b'"kind":"rejected"' in baseline:
        raise RuntimeError("the control opening failed")
    # Cross-load both ways while requests are still pending.
    for first, second in ((control, trial), (trial, control)):
        mid = work / f"{first.name}.mid"
        other = work / f"{second.name}.resumed"
        events = run(first, "commands", start, plan, 1100, "--threads", 4, "--save", mid)
        events += run(second, "events", mid, 40100, "--threads", 4, "--save", other)
        equal(f"{first.name} -> {second.name} log", events, baseline)
        equal("Resumed checkpoint", other.read_bytes(), final.read_bytes())
    other = work / "uninterrupted"
    candidate_log = run(trial, "commands", start, plan, 41200, "--threads", 4, "--save", other)
    equal(f"Uninterrupted log ({len(baseline.splitlines())} events)", candidate_log, baseline)
    equal("Uninterrupted checkpoint", other.read_bytes(), final.read_bytes())
    equal("Verification", run(trial, "verify", final), run(control, "verify", final))
    stress(source, work, control, trial)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="trusted standalone sources with engine/ and native/src/")
    options = parser.parse_args()
    (ROOT / ".zig-cache").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / ".zig-cache") as temp:
        compare(options.archive.resolve(), Path(temp))


if __name__ == "__main__":
    main()
