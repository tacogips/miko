#!/usr/bin/env python3
"""Mutation controls for the custom-model consumer and the name check.

usage: mutations.py FIXTURE_DIR WORK

Copies the packages and the consumer into WORK/mutant-<name>, never touching
the checkout. An unmutated copy must pass. Each mutation then replaces anchors
that must each occur exactly once, and the build must succeed, the run must end
within 60 seconds with exit status 1, and the first failure must be the label.
The name check must reject a mutated copy of every production file with the
stated finding.
"""

import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ["agent", "process", "wire", "claude", "codex", "cursor", "acp", "pi_rpc", "httpturn"]
CONSUMER = Path("tests/custom_models/consumer")
CHECK = ROOT / "tests/custom_models/check_names.py"

# The quote case of wb_put_json, anchored past its opening byte because a second
# escaper in the file has the same case.
WB_PUT_JSON_QUOTE = """return false
\t}
\tfor i in 0 ..< len(s) {
\t\tch := s[i]
\t\tok := true
\t\tswitch ch {
\t\tcase '"':
\t\t\tok = wb_put(b, "\\\\\\"")
"""

# name, file, [(anchor, replacement)], required label
MUTATIONS = [
    ("tilde", "agent/model.odin", [("> 0x7e", ">= 0x7e")], "FAIL claude model"),
    ("short_limit", "agent/model.odin", [("MODEL_LIMIT :: 256", "MODEL_LIMIT :: 128")], "FAIL claude limit"),
    ("dash", "agent/model.odin", [(" || s[0] == '-'", "")], "FAIL claude refused"),
    ("codex_quote", "codex/wire.odin", [(WB_PUT_JSON_QUOTE, WB_PUT_JSON_QUOTE.replace('"\\\\\\""', '"\\""'))], "FAIL codex model"),
    ("brace", "acp/launch.odin", [
        ("n += 6 if s[i] == '{' else 2", "n += 2"),
        ("  case '{': at += copy(buf[at:], `\\u007b`)\n", ""),
    ], "FAIL opencode config"),
    ("slash", "httpturn/requests.odin", [("b == '~'", "b == '~' || b == '/'")], "FAIL gemini target"),
    ("exact", "cursor/options.odin", [("form == .Exact", "false")], "FAIL cursor effort"),
]

SELECT = "\tmodel := i.model_override if i.model_override != \"\" else c.model\n"

# name, file, anchor, text inserted after it, required finding
NAME_MUTATIONS = [
    ("family_match", "cursor/options.odin", SELECT, '\t_ = has_prefix(model, "composer-")\n', "MATCH cursor/options.odin"),
    ("unknown_match", "cursor/options.odin", SELECT, '\t_ = model == "zzz-1"\n', "MATCH cursor/options.odin"),
    ("constant", "agent/model.odin", "MODEL_LIMIT :: 256\n", 'EXAMPLE :: "gpt-x"\n', "NAME agent/model.odin"),
]


def copy_tree(target: Path) -> None:
    for package in PACKAGES:
        (target / package).mkdir(parents=True)
        for source in (ROOT / package).glob("*.odin"):
            shutil.copy(source, target / package / source.name)
    (target / CONSUMER).mkdir(parents=True)
    for source in (ROOT / CONSUMER).glob("*.odin"):
        shutil.copy(source, target / CONSUMER / source.name)


def copy_production(target: Path) -> None:
    sys.path.insert(0, str(CHECK.parent))
    from check_names import production

    for source in production(ROOT):
        destination = target / source.relative_to(ROOT)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(source, destination)


def replace_once(name: str, path: Path, anchor: str, replacement: str) -> None:
    text = path.read_text()
    if text.count(anchor) != 1:
        sys.exit(f"{name}: anchor occurs {text.count(anchor)} times: {anchor!r}")
    path.write_text(text.replace(anchor, replacement))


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
        for anchor, replacement in edits:
            replace_once(name, target / file, anchor, replacement)
        result = build_and_run(target, fixtures)
        first = next((line for line in result.stderr.splitlines() if line.startswith("FAIL ")), "")
        if result.returncode != 1 or first != label:
            print(f"{name}: exit {result.returncode}, wanted {label!r}, got:\n{result.stderr}", file=sys.stderr)
            return 1
        print(f"mutation control: {name} rejected by {label!r}", flush=True)

    for name, file, anchor, inserted, finding in NAME_MUTATIONS:
        target = work / f"names-{name}"
        copy_production(target)
        replace_once(name, target / file, anchor, anchor + inserted)
        result = subprocess.run(
            [sys.executable, "-B", str(CHECK), str(target)], capture_output=True, text=True, timeout=60,
        )
        if result.returncode != 1 or not any(line.startswith(finding + ":") for line in result.stdout.splitlines()):
            print(f"{name}: exit {result.returncode}, wanted {finding!r}, got:\n{result.stdout}", file=sys.stderr)
            return 1
        print(f"mutation control: {name} rejected by {finding!r}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
