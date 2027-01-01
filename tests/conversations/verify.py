#!/usr/bin/env python3
"""Build each offline program once and exercise saved conversations."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

TIMEOUT = 1800
FIXTURE = "tests/conversations/fixture"
CONSUMER = "tests/conversations/consumer"


def run(args):
    subprocess.run([str(a) for a in args], cwd=ROOT, check=True, timeout=TIMEOUT)


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    controls = sys.argv[2:] == ["--controls"]
    tmp = work / "tmp"
    tmp.mkdir()
    for name in ("TMPDIR", "TMP", "TEMP"):
        os.environ[name] = str(tmp.resolve(strict=True))
    print(f"Conversation verification directory {work}", flush=True)
    modes = () if controls else check_modes.modes()
    packages = {FIXTURE, *([CONSUMER] if modes else [])}
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(run, (["odin", "check", package, "-vet"] for package in sorted(packages))))
        builds = [["odin", "build", FIXTURE, "-vet", "-o:none", f"-out:{work / 'fixture'}"]]
        for mode in modes:
            builds.append(["odin", "build", CONSUMER, "-vet", f"-o:{mode}", f"-out:{work / ('consumer-' + mode)}"])
        list(pool.map(run, builds))

    programs = work / "bin"
    programs.mkdir()
    for name in ("codex", "acp", "cursor"):
        shutil.copy2(work / "fixture", programs / name)
    for mode in modes:
        folder = work / f"run-{mode}"
        folder.mkdir()
        run([work / f"consumer-{mode}", programs, folder.resolve(strict=True)])
    if controls or check_modes.release():
        # The child owns up to three 1800-second build slots, including the
        # control build. It enforces a per-process timeout in each slot.
        run_controls = [sys.executable, "-B", "tests/conversations/mutations.py", programs, work]
        subprocess.run(run_controls, cwd=ROOT, check=True, timeout=14 * TIMEOUT)


if __name__ == "__main__":
    main()
