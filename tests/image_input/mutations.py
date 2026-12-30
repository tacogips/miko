#!/usr/bin/env python3
"""Each image-input mutation must fail at its designated acceptance check."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
TIMEOUT = 1800
PACKAGES = ("agent", "process", "wire", "claude", "codex", "cursor", "acp", "pi_rpc", "httpturn")
CONSUMER = Path("tests/image_input/consumer")
MUTANTS = {
    "capability": ("acp capability", [
        ("acp/exchange.odin", "len(images) != 0 && !accepts_images", "false"),
    ]),
    "unknown_yes": ("acp unknown", [
        ("acp/options.odin", "answer := agent.Image_Answer.Unknown", "answer := agent.Image_Answer.Yes"),
    ]),
    "order": ("claude bytes", [
        ("claude/request.odin", "for img, i in images {", "for _, i in images {\n\t\timg := images[len(images) - i - 1]"),
    ]),
    "base64": ("claude refused", [
        ("agent/images.odin", "!valid_base64(img.data_base64)", "false"),
    ]),
    "count": ("claude refused", [
        ("agent/images.odin", "IMAGE_COUNT_LIMIT :: 20", "IMAGE_COUNT_LIMIT :: 21"),
    ]),
    "cursor_no": ("cursor message", [
        ("cursor/public.odin", "answer = .No, reason = IMAGE_REFUSAL",
         "answer = .Yes, limits = agent.default_image_limits()"),
        ("cursor/options.odin", "if len(i.images) != 0 {", "if false {"),
    ]),
    "echo": ("pi echo", [
        ("pi_rpc/driver.odin", "chunk = wire.elide(&t.elide, chunk)", ""),
    ]),
    "reserve": ("codex large", [
        ("codex/turn.odin", "size, fits := turn_frame_size(", "_, fits := turn_frame_size("),
        ("codex/turn.odin", "if !wb_reserve(&h.outbox, size + 4096) {", "if false {"),
    ]),
}


def copy_sources(target):
    for package in (*map(Path, PACKAGES), CONSUMER):
        dest = target / package
        dest.mkdir(parents=True)
        for source in (ROOT / package).glob("*.odin"):
            shutil.copy2(source, dest)


def run_case(work, fixtures, name, expected, edits):
    target = work / ("mutant-" + name)
    copy_sources(target)
    for filename, anchor, replacement in edits:
        path = target / filename
        text = path.read_text()
        if text.count(anchor) != 1:
            raise ValueError(f"{name}: expected one anchor in {filename}")
        path.write_text(text.replace(anchor, replacement))
    binary = target / "consumer"
    subprocess.run(["odin", "check", str(target / CONSUMER), "-vet"],
                   check=True, timeout=TIMEOUT)
    subprocess.run(["odin", "build", str(target / CONSUMER), "-o:none", f"-out:{binary}"],
                   check=True, timeout=TIMEOUT)
    directory = target / "run"
    directory.mkdir()
    scenario = "all" if not expected else "large" if name == "reserve" else "small"
    result = subprocess.run([binary, fixtures, directory, scenario], capture_output=True,
                            text=True, timeout=TIMEOUT)
    first = next((line for line in result.stderr.splitlines() if line.startswith("FAIL ")), "")
    if expected and (result.returncode != 1 or first != f"FAIL {expected}"):
        sys.exit(f"{name}: exit {result.returncode}, wanted FAIL {expected}\n{result.stdout}{result.stderr}")
    if not expected and result.returncode:
        sys.exit(f"unmutated control: exit {result.returncode}\n{result.stdout}{result.stderr}")
    print(f"mutation control: {name} {'rejected by FAIL ' + expected if expected else 'passed'}", flush=True)


def main():
    fixtures, work = map(lambda arg: Path(arg).resolve(), sys.argv[1:])
    run_case(work, fixtures, "none", "", [])
    with ThreadPoolExecutor(max_workers=3) as pool:
        checks = [
            pool.submit(run_case, work, fixtures, name, expected, edits)
            for name, (expected, edits) in MUTANTS.items()
        ]
        for check in checks:
            check.result()


if __name__ == "__main__":
    main()
