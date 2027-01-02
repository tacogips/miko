"""Verify that each injected fault reaches its designated assertion."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil

from verify import CONSUMER, ROOT, run

PACKAGES = ("agent", "process", "wire", "codex", "claude", "acp", "cursor", "pi_rpc", "httpturn", CONSUMER)
MUTANTS = (
    ("unknown", "agent/limits.odin", "if access == .Locked do return .Stop",
     "if access == .Locked && what == .Tool do return .Stop", "codex unknown item"),
    ("picture", "codex/frames.odin", '"plan", "contextCompaction":',
     '"plan", "contextCompaction", "imageView":', "codex known tool"),
    ("accepted", "agent/limits.odin", "if refused != {} do",
     "if refused != {} && !accepted do", "codex contradicted limit"),
    ("gate", "agent/limits.odin", "if unproven != {} && !accepted do",
     "if false do", "codex unproven refused"),
    ("late", "acp/exchange.odin", 'if complete_only && env.kind == .Notification',
     'if false && complete_only && env.kind == .Notification', "acp late tool"),
)


def verify_one(programs, work, mutant):
    name, filename, before, after, expected = mutant
    tree = work / f"mutant-{name}"
    for package in PACKAGES:
        dst = tree / package
        dst.mkdir(parents=True)
        for source in (ROOT / package).glob("*.odin"):
            shutil.copy2(source, dst / source.name)
    target = tree / filename
    source = target.read_text()
    if source.count(before) != 1:
        raise ValueError(f"{name}: expected one anchor in {filename}")
    # Removing the picture from the tool list avoids a duplicate case label
    # while asserting that the harmless list alone defines the boundary.
    if name == "picture":
        tool_case = ', "imageView":\n\t\treturn .Tool'
        if source.count(tool_case) != 1:
            raise ValueError(f"{name}: expected one imageView tool case in {filename}")
        source = source.replace(tool_case, ':\n\t\treturn .Tool')
    target.write_text(source.replace(before, after))
    binary = tree / "consumer"
    run(["odin", "check", CONSUMER, "-vet"], tree / "check.log", cwd=tree)
    run(["odin", "build", CONSUMER, "-vet", "-o:none", f"-out:{binary}"], tree / "build.log", cwd=tree)
    folder = tree / "run"
    folder.mkdir()
    log = tree / "run.log"
    result = run([binary, programs, folder], log, cwd=tree, check=False)
    failures = [line for line in log.read_text().splitlines() if line.startswith("FAIL ")]
    if result != 1 or failures[:1] != [f"FAIL {expected}"]:
        raise ValueError(f"{name}: wanted FAIL {expected}, got exit {result} and {failures[:1]}; {log}")


def verify_controls(programs: Path, work: Path):
    with ThreadPoolExecutor(max_workers=3) as pool:
        futures = [pool.submit(verify_one, programs, work, mutant) for mutant in MUTANTS]
        for future in futures:
            future.result()
