"""Exercise multi-chunk animal jobs through the unmodified simulator CLI."""

import json
import re
import subprocess
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory

COUNT = 1025
RELEASE = 60 + (COUNT + 1) // 2
STEPS = 30


def _scenario(source, work):
    # Only the temporary sandbox uses accelerated incubation. Keep ordinary
    # prices, species, movement and decision rules for the simulation itself.
    catalog = json.loads((source / "engine/data/game.json").read_bytes())
    catalog["settings"].update(incubation=0.05, start_money=10_000_000)
    (work / "fast.json").write_text(json.dumps(catalog), encoding="utf-8")
    species = min(catalog["species"], key=lambda row: row["cost"])["id"]
    edits = [
        dict(tool="level", x=42, z=5, width=44, depth=53, amount=2),
        dict(tool="clear", x=46, z=16, width=36, depth=36),
    ]
    for x, z, axis in [(46, 16, "x"), (46, 52, "x"), (46, 16, "z"), (82, 16, "z")]:
        edits.append(dict(tool="fence", x=x, z=z, axis=axis, length=36))
    orders = [{"tick": 0, "action": {"edit": edits}}]

    def add(tick, action, **params):
        orders.append({"tick": tick, "action": {action: params}})

    add(0, "build", type="park_hq", x=54, z=9)
    add(0, "build", type="hatchery", x=57, z=12)
    for i in range(COUNT):
        add(60 + i // 2, "incubate", species=species)
    # Release in one tick so no animal has wandered onto a later cell.
    for i in range(COUNT):
        add(RELEASE, "release_hatchling", species=species, x=47 + i % 34, z=17 + i // 34)
    # Leave gaps in different chunks and exercise the pending command queue.
    for delay, index in [(4, 0), (15, 777), (20, 255), (23, 510), (29, 1024)]:
        add(RELEASE + delay, "sell", kind="dinosaur", index=index, generation=1)
    (work / "herd.json").write_text(json.dumps(orders), encoding="utf-8")


def _compare(label, actual, expected):
    if actual != expected:
        raise RuntimeError(f"{label} differs ({sha256(actual).hexdigest()} vs {sha256(expected).hexdigest()})")


def stress(source, work, control, trial):
    """Compare the original with one and four threads and the candidate with four."""
    with TemporaryDirectory(dir=Path(work).resolve(), prefix="herd-") as temp:
        directory = Path(temp)
        _scenario(Path(source), directory)

        def run(program, *args):
            return subprocess.run(
                [Path(program).resolve(), *map(str, args)], cwd=directory, check=True, stdout=subprocess.PIPE
            ).stdout

        def prepare(program, label, threads):
            island, ready = label + ".island", label + ".ready"
            run(program, "new", 12345, 128, "--mode", "sandbox", "--catalog", "fast.json", "--save", island)
            log = run(program, "commands", island, "herd.json", RELEASE, "--threads", threads, "--save", ready)
            if b'"kind":"rejected"' in log or log.count(b'"kind":"hatchling_released"') != COUNT:
                raise RuntimeError(f"{label} failed to release {COUNT} animals")
            return log, (directory / ready).read_bytes()

        opening, staged = prepare(control, "original", 1)
        candidate, copy = prepare(trial, "candidate", 4)
        _compare("Herd opening events", candidate, opening)
        _compare("Herd release checkpoint", copy, staged)
        # The CLI supports either event output or job stats per invocation.
        # Run both paths from the same checkpoint and check both results.
        events = run(control, "events", "original.ready", STEPS, "--threads", 1, "--save", "one.end")
        if b'"kind":"rejected"' in events or events.count(b'"kind":"sold"') != 5:
            raise RuntimeError("Herd sale sequence failed")
        end = (directory / "one.end").read_bytes()
        for label, program, start in [
            ("original", control, "candidate.ready"),
            ("candidate", trial, "original.ready"),
        ]:
            result = run(program, "events", start, STEPS, "--threads", 4, "--save", label + ".end")
            _compare(f"{label} herd events", result, events)
            _compare(f"{label} herd checkpoint", (directory / (label + ".end")).read_bytes(), end)
            report = run(program, "run", start, STEPS, "--threads", 4, "--stats", "--save", label + ".stats")
            _compare(f"{label} herd stats checkpoint", (directory / (label + ".stats")).read_bytes(), end)
            jobs = re.search(rb"^JOBS threads=4 caller_chunks=(\d+) worker_chunks=(\d+)$", report, re.M)
            if not jobs or int(jobs[2]) == 0:
                raise RuntimeError(f"{label} did not report any helper chunks")
            if f"dinosaurs={COUNT - 5} ".encode() not in report:
                raise RuntimeError(f"{label} has the wrong final herd size")
            print(f"Herd {label}", jobs[0].decode(), flush=True)
        _compare(
            "Herd verification", run(trial, "verify", "original.end"), run(control, "verify", "candidate.end")
        )
        log = opening + events
        print(
            f"Herd {COUNT} animals, {len(log.splitlines())} events through tick {RELEASE + STEPS}", flush=True
        )
        print("Herd events SHA-256", sha256(log).hexdigest(), flush=True)
        print("Herd checkpoint SHA-256", sha256(end).hexdigest(), flush=True)
