"""Exercise the real replay CLI with deterministic ITF acceptance controls."""
import copy
import json
import subprocess
import sys
from pathlib import Path

binary, directory = sys.argv[1:]
base = json.loads(Path('agent/tests/cancelled_event.itf.json').read_text())
rows = base['states']

def run(name, states, expected, diagnosis=''):
    trace = dict(base, states=states)
    path = Path(directory) / (name + '.itf.json')
    path.write_text(json.dumps(trace))
    result = subprocess.run([binary, str(path)], text=True, capture_output=True)
    output = result.stdout + result.stderr
    if result.returncode != expected or (diagnosis and diagnosis not in output):
        print(name, 'exit', result.returncode, output, file=sys.stderr)
        sys.exit(1)

run('cancelled_event', rows, 1, 'step 5 action event kind ACTION_REJECTED')
invalid = copy.deepcopy(rows[:1]); invalid[0]['in_ok'] = True
run('invalid_init', invalid, 1, 'step 0 action init kind ACTION_REJECTED')
invalid = copy.deepcopy(rows[:2]); invalid[1]['in_ok'] = True
run('invalid_step', invalid, 1, 'step 1 action start_open kind ACTION_REJECTED')
live = copy.deepcopy(rows[:4]); event = copy.deepcopy(rows[5]); event['cancelled'] = False
live.append(event)
run('live_event', live, 0)
valid = copy.deepcopy(rows[:5]); done = copy.deepcopy(valid[-1]); done.update(op='prompt_done', phase='closing', verdict='cancelled'); valid.append(done)
close = copy.deepcopy(done); close.update(op='close_done', in_ok=True, phase='terminal', acquired=False, closes={'#bigint':'1'}); valid.append(close)
idle = copy.deepcopy(close); idle.update(op='idle', in_ok=False); valid.append(idle)
run('cancelled_finish', valid, 0)
print('replay controls ok')
