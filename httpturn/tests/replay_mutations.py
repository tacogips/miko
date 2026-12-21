"""Differential negative control for the httpturn settlement replay.

Per control: the pristine trace replays (exit 0). Flipping one boolean in the
first state of a designated operation is rejected (exit 1, naming the field).
The original bytes, written back unchanged, replay again.

usage: replay_mutations.py REPLAY_BINARY TRACE_DIRECTORY
"""
import json
import pathlib
import subprocess
import sys

# (trace, operation, boolean field that is true at that operation)
CONTROLS = (
    ("success_run", "eof", "evidence"),
    ("stop_after_evidence_run", "cancel", "unknown"),
    ("status_run", "status_429", "head"),
    ("redirect_run", "status_302", "stopped"),
    ("late_usage_run", "usage", "trailer"),
)


def replay(runner, path):
    result = subprocess.run([runner, str(path)], capture_output=True, text=True, timeout=120)
    return result.returncode, result.stdout + result.stderr


runner, directory = sys.argv[1], pathlib.Path(sys.argv[2])
for trace, op, field in CONTROLS:
    source = directory / (trace + ".itf.json")
    original = source.read_bytes()

    code, output = replay(runner, source)
    if code != 0:
        raise SystemExit(f"pristine {trace} did not replay: {output}")

    data = json.loads(original)
    rows = [row for row in data["states"] if row["op"] == op and row["s"].get(field) is True]
    if not rows:
        raise SystemExit(f"{trace} has no {op} state with {field}=true")
    rows[0]["s"][field] = False
    mutant = directory / f"{trace}-{field}-mutated.itf.json"
    mutant.write_text(json.dumps(data))
    code, output = replay(runner, mutant)
    (directory / f"{trace}-{field}-mutated.log").write_text(output)
    if code != 1 or f"mismatch {field}" not in output:
        raise SystemExit(f"mutation {trace}/{op}/{field} was not rejected as designated: {output}")

    restored = directory / f"{trace}-{field}-restored.itf.json"
    restored.write_bytes(original)
    code, output = replay(runner, restored)
    if code != 0:
        raise SystemExit(f"restored {trace} did not replay: {output}")
    print(f"control {trace}/{op}/{field}: pristine ok, mutation rejected, restored ok")
