"""Require each deliberate production fault to fail its named acceptance case."""
from concurrent.futures import ThreadPoolExecutor
import shutil

from verify import ROOT, CONSUMER, build, run

PACKAGES = ("agent", "process", "wire", "connect", "codex", "claude", "acp", "cursor", "pi_rpc", CONSUMER)
MUTANTS = {
    "identity": ("replaced", "connect/connection.odin", "id != c.program.id", "id != id"),
    "confirm": ("login confirm", "connect/run.odin",
                "confirmation := run_command(c, .Status, {cancel = o.cancel})",
                "confirmation := Answer{status = .Connected}"),
    "home": ("command exact", "connect/run.odin",
             'names := [?]string{"HOME", "TMPDIR", "PATH", "CODEX_HOME"}',
             'names := [?]string{"OMITTED", "TMPDIR", "PATH", "CODEX_HOME"}'),
    "filter": ("message filter", "connect/lines.odin", "out.last = filtered_message(line)",
               "out.last.len = copy(out.last.data[:], line)"),
}


def check_mutant(programs, work, name, mutation):
    expected, filename, anchor, changed = mutation
    target = work / f"mutant-{name}"
    for package in PACKAGES:
        destination = target / package
        destination.mkdir(parents=True)
        for src in (ROOT / package).glob("*.odin"):
            shutil.copy2(src, destination / src.name)
    target = target.resolve(strict=True)
    path = target / filename
    source = path.read_text()
    if source.count(anchor) != 1:
        raise RuntimeError(f"{name}: expected one mutation site in {filename}")
    path.write_text(source.replace(anchor, changed))
    binary = target / "consumer"
    build(CONSUMER, binary, "none", cwd=target)
    directory = target / "run"
    directory.mkdir()
    run([binary, programs, directory.resolve(strict=True), expected], target / "complete.log",
        cwd=target, expected=1,
        diagnostic=lambda text: next((s for s in text.splitlines() if s.startswith("FAIL ")), "")
        == f"FAIL {expected}")
    print(f"Mutation {name} rejected by FAIL {expected} ({target / 'complete.log'})", flush=True)


def check_controls(programs, work):
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = [pool.submit(check_mutant, programs, work, name, mutation)
                   for name, mutation in MUTANTS.items()]
        for result in results:
            result.result()
