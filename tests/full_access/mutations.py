#!/usr/bin/env python3
"""Mutation controls for the access-level consumer.

usage: mutations.py FIXTURE_DIR WORK

Copies the packages and the consumer into WORK/mutant-<name>, never touching
the checkout. An unmutated copy must pass. Each mutation then replaces anchors
that must each occur exactly once, and the build must succeed, the run must end
within 60 seconds with exit status 1, and the first failure must be the label.
"""

import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ["agent", "process", "wire", "claude", "codex", "cursor", "acp", "pi_rpc"]
CONSUMER = Path("tests/full_access/consumer")

GONE = "gone := t.h.config.access != .Locked && process.inspect_exit(child).state != .Running"

# name, file, [(anchor, replacement)], required label
MUTATIONS = [
    ("downgrade", "claude/request.odin", [('"bypassPermissions"', '"acceptEdits"')], "FAIL claude danger argv"),
    ("double_count", "agent/tools.odin", [("if tool_find(l, id) >= 0 {", "if false {")], "FAIL claude counts"),
    ("retryable", "agent/tools.odin", [
        ("out.unknown_outcome = true", "out.unknown_outcome = e.unknown_outcome"),
        ("out.retryable = false", "out.retryable = e.retryable"),
    ], "FAIL claude outcome"),
    ("echo", "codex/frames.odin", [("if !sandbox_echo_ok(h.access, result) {", "if false {")], "FAIL codex echo"),
    ("orphan", "process/child.odin", [(
        "if stop_step(&st.s, .Residual_Kill) {\n\t\tsignal_group(pid, SIGKILL)\n",
        "if stop_step(&st.s, .Residual_Kill) {\n",
    )], "FAIL claude cancel"),
    ("init", "claude/frames.odin", [(
        "return r.h.access != .Locked && !r.mode_ok",
        "return r.h.access != .Locked && false",
    )], "FAIL claude mode"),
    ("core", "agent/session.odin", [(
        "if result.tools.started > 0 && (!report.ok || t.cancelled) {",
        "if false {",
    )], "FAIL codex empty"),
    ("cursor_wait", "cursor/driver.odin", [(GONE, "gone := false")], "FAIL cursor success child"),
    ("pi_wait", "pi_rpc/driver.odin", [(GONE, "gone := false")], "FAIL pi success child"),
    ("refusal", "pi_rpc/options.odin", [(
        "case .WorkspaceWrite: return nil, false",
        "case .WorkspaceWrite: return PI_DANGER_TOOLS[:], true",
    )], "FAIL pi workspace refused"),
]


def copy_tree(target: Path) -> None:
    for package in PACKAGES:
        (target / package).mkdir(parents=True)
        for source in (ROOT / package).glob("*.odin"):
            shutil.copy(source, target / package / source.name)
    (target / CONSUMER).mkdir(parents=True)
    for source in (ROOT / CONSUMER).glob("*.odin"):
        shutil.copy(source, target / CONSUMER / source.name)


def build_and_run(target: Path, fixtures: Path) -> subprocess.CompletedProcess:
    binary = target / "consumer"
    subprocess.run(["odin", "build", str(target / CONSUMER), f"-out:{binary}"], check=True, timeout=600)
    (target / "run").mkdir()
    return subprocess.run(
        [str(binary), str(fixtures), str(target / "run")],
        capture_output=True, text=True, errors="replace", timeout=60,
    )


def main() -> int:
    fixtures, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()

    control = work / "mutant-none"
    copy_tree(control)
    result = build_and_run(control, fixtures)
    if result.returncode != 0:
        print(f"unmutated copy failed ({result.returncode}):\n{result.stderr}", file=sys.stderr)
        return 1
    print("mutation control: unmutated copy passes", flush=True)

    for name, file, edits, label in MUTATIONS:
        target = work / f"mutant-{name}"
        copy_tree(target)
        path = target / file
        text = path.read_text()
        for anchor, replacement in edits:
            if text.count(anchor) != 1:
                print(f"{name}: anchor occurs {text.count(anchor)} times: {anchor!r}", file=sys.stderr)
                return 1
            text = text.replace(anchor, replacement)
        path.write_text(text)
        result = build_and_run(target, fixtures)
        first = next((line for line in result.stderr.splitlines() if line.startswith("FAIL ")), "")
        if result.returncode != 1 or first != label:
            print(f"{name}: exit {result.returncode}, wanted {label!r}, got:\n{result.stderr}", file=sys.stderr)
            return 1
        print(f"mutation control: {name} rejected by {label!r}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
