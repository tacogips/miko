import json
import pathlib
import subprocess
import sys

runner, directory = sys.argv[1], pathlib.Path(sys.argv[2])
for trace, op, field in (
    ("exposure_run", "write", "exposed"),
    ("completion_run", "finish", "terminal"),
    ("selection_run", "select", "selected"),
    ("refusal_run", "select", "refused"),
):
    source = directory / (trace + ".itf.json")
    data = json.loads(source.read_text())
    candidates = [row for row in data["states"] if row["op"] == op and row[field] is True]
    if not candidates:
        raise SystemExit(f"missing {op} state with {field}=true in {source}")
    candidates[0][field] = False
    mutant = directory / (trace + "-mutated.itf.json")
    mutant.write_text(json.dumps(data))
    result = subprocess.run([runner, str(mutant)], capture_output=True, text=True)
    output = result.stdout + result.stderr
    (directory / (trace + "-mutated.log")).write_text(output)
    if result.returncode != 1 or f"field {field}: expected false actual true" not in output:
        raise SystemExit(f"mutation {field} did not produce the expected mismatch: {output}")
