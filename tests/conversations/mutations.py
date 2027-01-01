#!/usr/bin/env python3
"""Reject each production fault at the first designated acceptance assertion."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import sys

from verify import ROOT, CONSUMER, TIMEOUT

PACKAGES = ("agent", "process", "wire", "claude", "codex", "cursor", "acp", CONSUMER)
MUTANTS = {
    "sandbox": ("codex resume wider", [
        ("codex/conversation.odin", 'found && h.access != .DangerFullAccess', 'found && false'),
        ("codex/conversation.odin", 'found && h.access == .WorkspaceWrite', 'found && false'),
    ]),
    "identity": ("codex resume other id", [
        ("codex/conversation.odin", ' || (h.ask == .Resume && identity != h.ask_id)', ''),
    ]),
    "refusal": ("codex resume refused", [
        ("codex/machine.odin", "c.refused = true", "c.refused = false"),
    ]),
    "create": ("codex create wire", [
        ("codex/conversation.odin", "h.access, h.ask == .Start)", "h.access, true)"),
    ]),
    "usage": ("codex resume usage", [
        ("codex/conversation.odin", "f.value^ -= f.before", "f.value^ -= 0"),
    ]),
    "rejected": ("codex resume rejected", [
        ("codex/machine.odin", "(c.rejected && c.mode == .Ephemeral)", "c.rejected"),
    ]),
    "delete": ("codex delete lost", [
        ("codex/conversation.odin", "e.unknown_outcome = h.thread_written && !e.conversation_refused",
         "e.unknown_outcome = false"),
    ]),
    "home": ("acp create home", [
        ("acp/driver.odin", "if h.options.conversation.mode == .Ephemeral {",
         "if h.options.conversation.mode != .Resume {"),
    ]),
    "lasting": ("acp lasting", [
        ("acp/exchange.odin", "lasting = mode == .Ephemeral", "lasting = true"),
    ]),
    "ephemeral": ("cursor ephemeral", [
        ("cursor/options.odin", "if conversation.mode == .Ephemeral {", "if false {"),
    ]),
}


def run_case(programs, work, name, expected, edits):
    target = work / ("mutant-" + name)
    for package in PACKAGES:
        dest = target / package
        dest.mkdir(parents=True)
        for src in (ROOT / package).glob("*.odin"):
            shutil.copy2(src, dest / src.name)
    for filename, anchor, replacement in edits:
        path = target / filename
        source = path.read_text()
        if source.count(anchor) != 1:
            raise ValueError(f"{name}: expected one anchor in {filename}")
        path.write_text(source.replace(anchor, replacement))
    executable = target / "consumer"
    directory = target / "run"
    directory.mkdir()
    log = target / "complete.log"
    with log.open("w") as evidence:
        for command in (["odin", "check", CONSUMER, "-vet"],
                        ["odin", "build", CONSUMER, "-vet", "-o:none", f"-out:{executable}"],
                        [executable, programs, directory.resolve(strict=True)]):
            result = subprocess.run(command, stdout=evidence, stderr=subprocess.STDOUT, cwd=target, timeout=TIMEOUT)
            print(f"exit {result.returncode} {' '.join(map(str, command))}", file=evidence, flush=True)
            if command[0] == "odin":
                result.check_returncode()
    first = next((line for line in log.read_text().splitlines() if line.startswith("FAIL ")), "")
    if expected and (result.returncode != 1 or first != f"FAIL {expected}"):
        raise RuntimeError(f"{name}: exit {result.returncode}, wanted FAIL {expected}. See {log}")
    if not expected and result.returncode:
        raise RuntimeError(f"unmutated control: exit {result.returncode}. See {log}")
    verdict = f"rejected by FAIL {expected}" if expected else "passed"
    print(f"mutation control {name} {verdict} ({log})", flush=True)


def main():
    programs, work = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    run_case(programs, work, "none", "", [])
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = [pool.submit(run_case, programs, work, name, expected, edits)
                   for name, (expected, edits) in MUTANTS.items()]
        for result in results:
            result.result()


if __name__ == "__main__":
    main()
