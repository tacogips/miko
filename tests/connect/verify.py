#!/usr/bin/env python3
"""Build and run the offline connection fixtures and Quint replay."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

TIMEOUT = 1800
FIXTURE = "tests/connect/fixture"
CONSUMER = "tests/connect/consumer"


def run(args, log, *, cwd=ROOT, expected=0, diagnostic=None):
    args = [str(arg) for arg in args]
    with log.open("w") as evidence:
        print(args, file=evidence, flush=True)
        try:
            done = subprocess.run(
                args, cwd=cwd, timeout=TIMEOUT, stdout=evidence, stderr=subprocess.STDOUT
            )
        except subprocess.TimeoutExpired:
            print(f"timed out after {TIMEOUT} seconds", file=evidence, flush=True)
            raise
        print(f"exit {done.returncode}", file=evidence)
    output = log.read_text(errors="replace")
    print(f"{output.rstrip()}\nComplete log: {log}", flush=True)
    if done.returncode != expected or diagnostic and not diagnostic(output):
        raise RuntimeError(f"unexpected result: {log}")


def build(package, output, mode, *, cwd=ROOT):
    run(["odin", "check", package, "-vet"], output.with_suffix(".check.log"), cwd=cwd)
    run(["odin", "build", package, "-vet", f"-o:{mode}", f"-out:{output}"],
        output.with_suffix(".build.log"), cwd=cwd)


def unit(work, modes):
    for mode in modes:
        binary = work / f"unit-{mode}"
        run(["odin", "test", "connect", "-vet", f"-o:{mode}",
             "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
             f"-out:{binary}"], binary.with_suffix(".log"))


def replay(work):
    binary = work / "replay"
    build("connect/replay", binary, "none")
    traces = work / "traces"
    traces.mkdir()
    traces = traces.resolve(strict=True)
    model = ROOT / "connect/connection.qnt"
    run(["quint", "test", model, "--match", "_run$", "--backend", "rust", "--seed=12345",
         "--out-itf", traces / "{test}.itf.json"], work / "quint.log")
    names = set(re.findall(r"(?m)^\s*run (\w+_run)\s*=", model.read_text()))
    outputs = sorted(traces.glob("*_run.itf.json"))
    if not names or {p.name.removesuffix(".itf.json") for p in outputs} != names:
        raise RuntimeError(f"Quint did not emit the declared runs: {traces}")
    run([binary, ROOT / "tests/connect/init.itf.json", *outputs], work / "replay.log")
    run([binary, "--mutate-runs", traces / "login_run.itf.json"], work / "mutated.log",
        expected=1, diagnostic=lambda text: bool(re.search(r"(?m)^mismatch open_runs expected ", text)))


def acceptance(work, modes):
    fixture = work / "fixture"
    build(FIXTURE, fixture, "none")
    programs = work / "bin"
    programs.mkdir()
    programs = programs.resolve(strict=True)
    for name in ("codex", "claude", "agy", "cursor-agent", "pi"):
        shutil.copy2(fixture, programs / name)
    for mode in modes:
        binary = work / f"consumer-{mode}"
        build(CONSUMER, binary, mode)
        run_dir = work / f"run-{mode}"
        run_dir.mkdir()
        run([binary, programs, run_dir.resolve(strict=True)], binary.with_suffix(".log"))
    return programs


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    flags = sys.argv[2:]
    if flags not in ([], ["--controls"]):
        raise SystemExit("usage: verify.py RAVEN_RUN_DIR [--controls]")
    tmp = work / "tmp"
    tmp.mkdir()
    for name in ("TMPDIR", "TMP", "TEMP"):
        os.environ[name] = str(tmp.resolve(strict=True))
    print(f"Connection verification directory {work}", flush=True)
    modes = check_modes.modes()
    if flags:
        programs = acceptance(work, modes[:1])
    else:
        with ThreadPoolExecutor(max_workers=3) as pool:
            results = (pool.submit(unit, work, modes), pool.submit(replay, work),
                       pool.submit(acceptance, work, modes))
            programs = results[2].result()
            for result in results[:2]:
                result.result()
    if flags or check_modes.release():
        from mutations import check_controls
        check_controls(programs, work)


if __name__ == "__main__":
    main()
