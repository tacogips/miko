#!/usr/bin/env python3
"""Compile and run the offline strict limits acceptance check."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import subprocess
import sys
from time import monotonic

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

TIMEOUT = 1800
FIXTURE = "tests/strict_limits/fixture"
CONSUMER = "tests/strict_limits/consumer"


def run(args, log, cwd=ROOT, check=True):
    with log.open("wb") as output:
        result = subprocess.run(
            [str(arg) for arg in args], cwd=cwd, stdout=output,
            stderr=subprocess.STDOUT, timeout=TIMEOUT,
        )
    print(f"{args[0]} exit {result.returncode}: {log}", flush=True)
    if result.returncode and check:
        print(log.read_text(errors="replace"), end="", flush=True)
        raise subprocess.CalledProcessError(result.returncode, args)
    return result.returncode


def verify(work, controls):
    print(f"Strict limits verification directory {work}", flush=True)
    modes = () if controls else check_modes.modes()
    with ThreadPoolExecutor(max_workers=2) as pool:
        checks = [
            pool.submit(run, ["odin", "check", package, "-vet"], work / f"check-{name}.log")
            for name, package in (("fixture", FIXTURE), ("consumer", CONSUMER))
        ]
        for check in checks:
            check.result()
        targets = [("fixture", FIXTURE, "none")]
        targets.extend((f"consumer-{mode}", CONSUMER, mode) for mode in modes)
        builds = [
            pool.submit(
                run, ["odin", "build", package, "-vet", f"-o:{mode}", f"-out:{work / name}"],
                work / f"build-{name}.log",
            )
            for name, package, mode in targets
        ]
        for build in builds:
            build.result()
    fixture = work / "fixture"
    warm = work / "warm"
    warm.mkdir()
    started = monotonic()
    result = subprocess.run([fixture], cwd=warm, stdin=subprocess.DEVNULL, timeout=60)
    print(f"Fixture warm launch took {monotonic() - started:.2f} s, exit {result.returncode}", flush=True)
    if result.returncode != 95:
        raise RuntimeError(f"Fixture without a scenario exited {result.returncode}, expected 95")

    # macOS scans each new program file at first launch, which can exceed a turn limit.
    # The links share the scanned file.
    programs = work / "bin"
    programs.mkdir()
    for name in ("codex", "claude", "acp", "cursor", "pi"):
        os.link(fixture, programs / name)
    for mode in modes:
        folder = work / f"run-{mode}"
        folder.mkdir()
        run([work / f"consumer-{mode}", programs, folder], work / f"run-{mode}.log")
    if controls or check_modes.release():
        from mutations import verify_controls
        verify_controls(programs, work)


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    with TemporaryDirectory(prefix="tmp-", dir=work) as tmp:
        for name in ("TMPDIR", "TMP", "TEMP"):
            os.environ[name] = tmp
        verify(work, sys.argv[2:] == ["--controls"])


if __name__ == "__main__":
    main()
