#!/usr/bin/env python3
"""Build once per check and run the offline image-input acceptance suite."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from check_modes import modes

TIMEOUT = 1800
TESTS = {
    "agent": "image_validation,image_base64_and_mime,image_preflight",
    "wire": "image_echo_every_split,image_echo_lf_resets",
    "claude": "image_request_bytes_and_cache,alloc_request_encoding_fails_closed",
    "acp": "image_prompt_capability,image_request_allocation_failures,image_exchange_prewrite",
    "codex": "image_request_reserve_fails_closed",
    "cursor": "image_refusal_message",
    "httpturn": "image_body_allocation_failures",
    "pi_rpc": "image_command_size_and_allocation",
}


def run(args):
    subprocess.run(args, cwd=ROOT, check=True, timeout=TIMEOUT)


def unit(work, package, names):
    run(["odin", "test", package, "-vet", "-debug", "-o:none",
         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
         f"-out:{work / (package + '-tests')}", "--", f"-tests:{names}"])


def fixture(work):
    fixture_dir = work / "bin"
    fixture_dir.mkdir()
    binary = work / "fixture"
    run(["odin", "build", "tests/image_input/fixture", "-vet", "-o:none", f"-out:{binary}"])
    for name in ("claude", "codex", "cursor", "acp", "pi"):
        shutil.copy2(binary, fixture_dir / name)
    return fixture_dir


def main():
    work = Path(sys.argv[1]).resolve()
    with ThreadPoolExecutor(max_workers=2) as pool:
        peer = pool.submit(fixture, work)
        unit_checks = [pool.submit(unit, work, package, tests) for package, tests in TESTS.items()]
        fixture_dir = peer.result()
        for check in unit_checks:
            check.result()
    for mode in modes():
        binary = work / f"consumer-{mode}"
        run_dir = work / f"run-{mode}"
        run_dir.mkdir()
        run(["odin", "build", "tests/image_input/consumer", "-vet", f"-o:{mode}", f"-out:{binary}"])
        run([binary, fixture_dir, run_dir, "all"])
    run([sys.executable, "-B", "tests/image_input/mutations.py", fixture_dir, work])


if __name__ == "__main__":
    main()
