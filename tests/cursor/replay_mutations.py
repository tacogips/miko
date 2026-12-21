"""Negative controls for the Cursor settlement replay.

Each control makes the replay emulate a defective production machine and
requires the designated trace to be rejected with the designated mismatch:
a removed join (release never recorded), an admitted duplicate terminal result
and a relaunch after an unknown outcome. The pristine traces must replay
before the controls and again after them.

usage: replay_mutations.py REPLAY_BINARY TRACE_DIRECTORY
"""
import pathlib
import subprocess
import sys

# (flag, trace, field that must be reported as a mismatch)
CONTROLS = (
    ("--mutate-join", "success_run", "released"),
    ("--mutate-join", "cancel_run", "released"),
    ("--mutate-duplicate", "duplicate_run", "terminals"),
    ("--mutate-retry", "retry_run", "launches"),
)
MINIMUM_TRACES = 12


def replay(runner, args):
    result = subprocess.run([runner, *map(str, args)], capture_output=True, text=True, timeout=120)
    return result.returncode, result.stdout + result.stderr


runner, directory = sys.argv[1], pathlib.Path(sys.argv[2])
traces = sorted(directory.glob("*_run.itf.json"))
if len(traces) < MINIMUM_TRACES:
    raise SystemExit(f"expected at least {MINIMUM_TRACES} traces, found {len(traces)}")

code, output = replay(runner, traces)
if code != 0:
    raise SystemExit(f"pristine traces did not replay: {output}")

for flag, name, field in CONTROLS:
    trace = directory / f"{name}.itf.json"
    if not trace.is_file():
        raise SystemExit(f"missing trace {trace}")
    code, output = replay(runner, [flag, trace])
    (directory / f"{name}{flag}.log").write_text(output)
    if code != 1 or f"mismatch {field}" not in output:
        raise SystemExit(f"control {flag} on {name} was not rejected as designated: {output}")
    print(f"control {flag} {name}: rejected with a {field} mismatch")

code, output = replay(runner, traces)
if code != 0:
    raise SystemExit(f"pristine traces did not replay after the controls: {output}")
print(f"pristine replay ok before and after: {len(traces)} traces")
