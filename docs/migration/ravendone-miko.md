# Raven commands only, without the `.raven` link

Base `ffa42d8`, pinned Raven `a3db4be`. Binding practice: `vendor/raven/README.md` ("Verify a project", "Check a Quint model",
"Move an existing project to Rust and Veil", "Update a project with a coding agent") and `vendor/raven/docs/migration/`.

"Output directory" means what `raven home` prints. NOTES is the notes directory of this workflow; it is outside the repository.
Everything marked *tried* was run in a private clone that never had a `.raven` entry. The logs are `NOTES/design-*.log`.

## 1. Verified gap

| Fact at the base | Where |
| --- | --- |
| No task works in a fresh clone. `builds:prepare` starts `vendor/raven/cli/build_paths.py`, which Raven deleted, and `build:raven` depends on it | `mise.toml:31`, `:223–227` |
| The first Raven binary is built inside the link | `mise.toml:33–35` |
| `verify:packages` runs a dependency helper that uses the same deleted file | `.agents/skills/odin-package-design/scripts/deps.py:43,67,70` |
| Tasks write fixed names or private directories below `.raven` | `mise.toml`: `test:consumer`, `test:agent`, `verify:claude`, `verify:stop-traces` |
| Scripts write below `.raven` | `tests/isolated/check.py:12,28,46-50`, `tests/httpturn/isolated.py:15`, `tests/reference.sh:3-4` |
| Two test helpers create `.raven` in the working directory when `RAVEN_RUN_DIR` is unset | `claude/fixture_root_test.odin:10`, `codex/fixture_root_test.odin:10` |
| No model checker ran. `safe` of all eight models was only simulated, 1000 samples of 60 steps | `quint run` and `raven quint test` lines of `mise.toml` |
| `progress` of two models is checked by no task | `process/stop.qnt:129`, `claude/driver.qnt:221` |
| `Delivery.lean`, `host.qnt`, `provider.qnt` are run by no task | `docs/odin-followup-miko/` |
| `java` is pinned and nothing uses it | `mise.toml:4` |
| No task covers all formal files | `raven verify --list` without configuration: 37 parts, 2 unresolved |

What does not apply, one line each:

- Metal, Gekko, windows: this repository has no such code.
- Generated bindings, typed decoders, extractions: there are none, so patterns P5 to P9 have no use here.
- `raven init`: replays import `vendor/raven/quint-odin` directly, and that stays.
- P10, P11 (setup script, demo project, copied Raven tests): none is tracked. P1, P2, P3, P4 and P12 apply.
- Veil installation: `raven veil install --check` says ready. The project never installs, moves or configures it.

## 2. User journey

```text
git submodule update --init --checkout vendor/raven
mise trust && mise install
mise run build:raven              # builds bin/raven
bin/raven veil install --check    # once per machine; if not ready: bin/raven veil install
mise run test
```

- `bin/raven verify --list` shows every proof, model and replay. `bin/raven verify codex` runs those of one package.
- `mise run verify:formal` runs all of them.
- An old checkout runs `bin/raven builds unlink` once. The two links go, the output stays. If `.raven` is a real directory,
  `mise run builds:migrate` moves it and then drops the links.

## 3. Invariants

- I1 No tracked file writes to or reads from `.raven/`, and none calls a helper that Raven deleted. Section 9 names the exceptions.
- I2 No task creates `.raven` or `_apalache-out`.
- I3 There is one source of the directory. A task gets `RAVEN_RUN_DIR` from `bin/raven builds run`; nothing else computes a path.
- I4 Each task run has its own directory, so outputs with separate names stay separate, also when two tasks run at once.
- I5 Every tracked `.qnt`, `.lean` and `.itf.json` file is a part of `raven verify` or a `skip` with a reason; `unresolved` is 0.
- I6 No mutation control, native test, fixed run or isolation check is lost. No bound becomes smaller.
- I7 The product does not change: production packages get no code edit.
- I8 A consumer with its own `.raven` keeps working.

## 4. Package boundaries and API

No package, import edge or public declaration changes. The only new formal source is `codex/driver_bounded.qnt`.
Two test helpers change behaviour (`fixture_root` in `claude` and `codex`): without `RAVEN_RUN_DIR` the test fails with
`RAVEN_RUN_DIR is not set: run this suite through raven builds run` and creates nothing. Before, it made `.raven` and then failed
because the fixture was missing. The signature `fixture_root(t) -> (string, bool)` stays.

`tests/isolated/check.py`, `tests/httpturn/isolated.py` and `tests/reference.sh` read `RAVEN_RUN_DIR` and stop with the name of
their task when it is unset. In `tests/isolated/check.py` the staged copy gets a directory `out`, and the child processes get
`RAVEN_RUN_DIR` set to it, because the copied tests look for their fixture there.

## 5. Ownership and failures

| State | Result |
| --- | --- |
| Submodule missing | `build:raven` fails with Odin's message; `deps.py` names the submodule |
| Two runs build Raven at once | each builds in its own `bin/new.*` and renames; a running image is never overwritten |
| Task passes | `raven builds run` removes its directory |
| Task fails | the directory stays and its path is printed |
| Veil missing | `tool veil` fails, the checks are blocked, the log names the install command |
| Path with spaces | all uses are quoted; the output directory of the trial had spaces |
| **Output directory below `TMPDIR`** | `test:acp` fails with `invalid scratch root`. The driver refuses a working directory below its scratch root (`acp/driver.odin:86-88`). This is the product's rule and is not new. Put `RAVEN_BUILD_ROOT` outside `TMPDIR` |

Memory and threads: no new allocation, thread, callback or handle. `fixture_root` keeps its temporary allocator.

## 6. What Lean and Quint must establish

There is no new state machine or arithmetic, so no new proof. Existing verdicts must stay, and finite models get an exhaustive check.
The old check was the simulation in every row.

| Model | New check | Measured |
| --- | --- | --- |
| `acp/exposure.qnt` | Veil `safe` | holds, 56 states |
| `process/stop.qnt` | Veil `safe`, `progress` | holds, 44 states |
| `cursor/driver.qnt` | Veil `safe` | holds, 1205 states |
| `pi_rpc/recovery.qnt` | Veil `safe` | holds, 3339 states |
| `httpturn/settlement.qnt` | Veil `safe` | holds, 3641 states |
| `claude/driver.qnt` | Veil `safe`, `progress` | holds, 11248 states |
| `codex/driver.qnt` | simulation as before | Veil: no verdict in three minutes; `events` and `denials` count without a limit |
| `codex/driver_bounded.qnt` (new) | Veil `safe` | holds, 463814 states |
| `agent/agent.qnt` | simulation as before | Veil: no verdict, exit 3, Lean's recursion limit; `total_events` also counts without a limit |
| `host.qnt`, `provider.qnt` | their runs, now executed | pass |

56 and 44 were confirmed by a separate breadth-first count written by hand from the guards (`NOTES/design-state-count.py`).
No verdict changed. No Java remains: no check needs it, and TLC could not finish the two unbounded models either.

`codex/driver_bounded.qnt`, exact content:

```quint
// The state graph of driver.qnt is infinite: `events` and `denials` only count up.
// This harness keeps every action and stops a path after its third event or
// second denial, so Veil can visit every remaining state (raven.json).
module driver_bounded {
  import driver.* from "./driver"

  action step_bounded = all { s.events <= 2, s.denials <= 1, step }
}
```

It does not replace the simulation of `driver.qnt`, which also reaches longer event sequences.

## 7. `raven.json`

Exact content, *tried*: 46 parts, 1 skipped, 0 unresolved.

```json
{
  "version": 1,
  "models": {
    "acp/exposure.qnt": {"verify": ["safe"]},
    "claude/driver.qnt": {"verify": ["safe", "progress"]},
    "codex/driver_bounded.qnt": {"init": "init", "step": "step_bounded", "verify": ["safe"]},
    "cursor/driver.qnt": {"verify": ["safe"]},
    "httpturn/settlement.qnt": {"verify": ["safe"]},
    "pi_rpc/recovery.qnt": {"verify": ["safe"]},
    "process/stop.qnt": {"verify": ["safe", "progress"]}
  },
  "traces": {"tests/httpturn/stop_after_evidence.itf.json": "httpturn/replay"},
  "skip": {"agent/tests/cancelled_event.itf.json": "A trace the replay must refuse. agent/tests/replay_controls.py runs it in verify:turn."}
}
```

Raven's defaults equal the old settings: 1000 samples, 100 replayed traces, 60 steps, seed 12345. The replays of `acp`, `pi_rpc` and
`httpturn` had 30 steps before and now have 60. These three also gain the 1000-sample simulation.

## 8. Tasks

```toml
[tasks."verify:formal"]
description = "Every proof, model, invariant and replay that raven verify finds (raven verify --list names them)"
depends = ["build:raven"]
run = "bin/raven verify --jobs 2"
```

It is first in `depends` of `[tasks.test]`. `--jobs 2` keeps at most two heavy searches at once. Measured on a loaded machine: 210 s
for everything except `codex`, 33 s for `codex`, and about 90 s more for the bounded harness.

`mise.toml` also gets `[env]` with `_.path = ["./bin"]` and loses `java`. `build:raven` becomes:

```toml
[tasks."build:raven"]
description = "Build bin/raven from the pinned submodule"
# Renamed into place: a running image that is overwritten gets killed on macOS.
run = '''
set -eu
mkdir -p bin
new=$(mktemp -d bin/new.XXXXXXXX)
trap 'rm -rf "$new"' EXIT
odin build vendor/raven/cli -o:none -out:"$new/raven"
mv -f "$new/raven" bin/raven
'''
```

The gate refuses a removed task name, so no name goes. Lines leave the tasks, and `verify:saturation`, which only proved, becomes an
alias with `depends = ["verify:formal"]`. `builds:prepare` runs `bin/raven home --create`; `builds:migrate` runs
`bin/raven builds migrate`, then `bin/raven builds unlink`.

| Task | Lines that leave | Covered by this line of `raven verify --list` |
| --- | --- | --- |
| `verify:saturation` | both proofs | `proof agent/proofs/Saturation.lean`, `proof agent/proofs/Agent.lean` |
| `verify:turn` | check, runs, 100 traces, 1000 samples | `model agent/agent.qnt`, `replay agent/replay` |
| `verify:claude` | proof, check, 100 traces, 1000 samples | `proof claude/proofs/Claude.lean`, `model`, `check claude/driver.qnt`, `replay claude/replay` |
| `verify:codex` | the same four | `proof codex/proofs/Codex.lean`, `model codex/driver.qnt`, `check codex/driver_bounded.qnt`, `replay codex/replay` |
| `verify:stop-traces` | the same four | `proof process/proofs/Stop.lean`, `model`, `check process/stop.qnt`, `replay process/replay` |
| `test:cursor` | the same four, and a `grep` for `sorry` | `proof cursor/proofs/Cursor.lean`, `model`, `check cursor/driver.qnt`, `replay cursor/replay` |
| `test:acp` | proof, check, 100 traces | `proof acp/proofs/Exposure.lean`, `model`, `check acp/exposure.qnt`, `replay acp/replay` |
| `test:pi-rpc` | proof, check, 100 traces | `proof pi_rpc/proofs/Bounds.lean`, `model`, `check pi_rpc/recovery.qnt`, `replay pi_rpc/replay` |
| `test:httpturn` | proof, check, 100 traces, the checked-in trace | `proof httpturn/proofs/Settlement.lean`, `model`, `check httpturn/settlement.qnt`, both `replay httpturn/replay` lines |
| `verify:full-access` | proof, and a `grep` for `sorry` | `proof agent/proofs/Tools.lean` |

The two `grep` lines are redundant: `raven lean prove` treats warnings as errors and refuses `sorryAx` in its axiom audit.

**What stays in the tasks:** the fixed runs of seven models with their minimum counts and required names, the replay build with
`-vet`, `--mutate-reaps`, `--mutate-correlation`, `--mutate-signals`, `replay_controls.py`, all `replay_mutations.py`, the
`--scenarios` run, native tests, consumers, isolation checks and source mutants. The controls need named traces of fixed runs, and
no Raven command hands those out: `quint test --after-replay` offers only random ones. So these seven tasks still call the pinned
`quint test ... --out-itf` directly.

## 9. Files

By hand, all contained in `NOTES/design-prototype.patch` (*tried*): `mise.toml`, `.gitignore` (drop `/.raven` and `/_apalache-out`, add `/bin/`),
`tests/isolated/check.py`, `tests/httpturn/isolated.py`, `tests/reference.sh`, the two `fixture_root_test.odin`, comments in
`claude/replay/main.odin`, `process/replay/main.odin` and three `*_test.odin` files, and `deps.py` with its `SKILL.md` as exact copies of
`vendor/raven/.agents/skills/odin-package-design/`. New: `raven.json`, `codex/driver_bounded.qnt`.

By rule. Search: `git grep -n -F .raven -- '*.md' ':!vendor'`.

- **D1, prompts** (`.riela/workflows/*/prompts/*.md`, 16 files). Replace `Generated files only under .raven.` by
  `Generated files only in the directory that raven home --create prints.` Replace any other `.raven/` by `$(raven home)/`.
  Append to each file the line of section 10 for its role.
- **D2, instructions** in `agent/design.md`, `agent/tests.md`, `claude/design.md`, `claude/tests.md`, `codex/design.md`, `codex/tests.md:54`,
  `cursor/design.md`, `httpturn/design.md`, `process/design.md`, `docs/odin-followup-miko/design.md:26-44`. A command block that names
  `.raven` becomes the current commands: `odin check PACKAGE -vet -no-entry-point`, the `mise run` task of the package, and
  `bin/raven verify PACKAGE`. In running text `under .raven` becomes `in Raven's output directory`, and `.raven/reference` becomes
  `reference in Raven's output directory`. Change nothing else in these files.
- **D3, records stay.** They tell what was run and neither read nor write anything: `*/review*.md`, `*/implementation.md`,
  `codex/tests.md:15-17`, `docs/odin-followup-miko/tests.md`, the result table in `docs/odin-followup-miko/design.md:75-78`, and
  `docs/migration/miko-*.md`.

After the change the search for `.raven` outside `vendor` finds only D3, this document, one line each in `README.md` and `AGENTS.md`
about `raven builds unlink`, the description of `builds:migrate`, and the fallback `.raven/raven` inside `deps.py`, which is Raven's own text.

**No tracked file is deleted.** Two are unused and go on the operator's list: the link `lean-odin`
(`git grep -n lean-odin -- ':!vendor' ':!docs/migration'` finds nothing) and `scripts/__pycache__/check_modes.cpython-313.pyc`, a tracked cache.
`test:isolated` and `test:httpturn` ran Python without `-B` and rewrote that cache in the trial; both now use `-B`.

## 10. Text for AGENTS.md

Replace the sentence of line 6 up to "under .raven." by:

> Raven's output goes to the directory that `raven home --create` prints. A task takes `RAVEN_RUN_DIR` from `bin/raven builds run`.
> An old checkout removes its `.raven` link once with `bin/raven builds unlink`.

Replace the last sentence of line 26 by "Keep Raven traces and verification binaries in Raven's output directory." Add:

> ## Fewer runs
>
> - While coding: `odin check` and the tests of the changed package.
> - Part finished: only its models and proofs, `bin/raven verify PACKAGE`.
> - Review: read the logs. Repeat only what is missing, failed or outdated.
> - Same inputs, options and Raven commit already passed: reuse the result.
> - Complete suite, `mise run test`: once, before the merge.
> - What must hold: `raven quint verify MODEL --invariant NAME`. What must be violated: `raven quint refute MODEL NAME`.
>   Three minutes each, two at a time. Exit 3 is no verdict and never a pass.

Role lines for D1: `design.md` and `implement.md` get the first two rules, `test.md` the second and fourth, `review.md` the third and fourth.

## 11. Acceptance

| | Check | Expected, and why |
| --- | --- | --- |
| A1 | Clone without `.raven`, commands of section 2 up to `build:raven`, then `bin/raven verify --list` | exit 0; 46 parts: 11 `*.lean`, 8 replay builds, 11 `*.qnt` models, 7 checks from `raven.json`, 8 model replays, 1 checked-in trace |
| A2 | `ls -a` after A1 and after `verify:formal` | no `.raven`, no `_apalache-out` |
| A3 | `mise run verify:formal` | 46 passed. The logs of `acp/exposure.qnt` and `process/stop.qnt` say 56 and 44 states, as counted by hand |
| A4 | each changed task | exit 0 |
| A5 | Stand-in consumer: a directory with its own real `.raven` and this repository in `vendor/miko`. Build the Codex fixture into `.raven/run`, set `RAVEN_RUN_DIR` to it, run `odin test vendor/miko/codex` from the consumer's root | 73 tests pass; nothing is created in `vendor/miko` |
| A6 | The searches of section 9 | only the listed exceptions |

Mutation controls, each in a scratch copy, never in the checkout:

| | Change | Must happen | Tried |
| --- | --- | --- | --- |
| M1 | `codex/driver.qnt`: remove `may_emit(x)` from the condition in `request_step` | `raven verify codex/driver_bounded.qnt` exit 1, log ends `violated safe` | yes: `violated safe: veil, 13 states`, while the 1000-sample simulation of the same part **passed** |
| M2 | `process/stop.odin`, `Release_Lost`: `!s.pipes_closed` becomes `s.pipes_closed` | the part `replay process/replay` fails at `release_lost`; the model part passes | yes |
| M3 | run `odin test codex` and `tests/isolated/check.py` without `RAVEN_RUN_DIR` | exit 1 with the message of section 4; no `.raven` appears | yes |

M1 is the reason for the harness: it finds what the old check missed.

Already *tried* with the patch, all exit 0: `verify:packages`, `test:consumer`, `verify:turn`, `verify:codex`, `verify:stop-traces`, `test:agent`,
`test:isolated`, `test:process`, `verify:claude`, `builds:prepare`, `test:acp` (output outside `TMPDIR`), `test:pi-rpc`, `test:codex`,
`test:cursor`, `test:httpturn`, and the workflow's type check. Not run in the design: `test:neutral`, `verify:full-access`,
`verify:custom-models`, `verify:image-input`, `test:reference`, `builds:migrate`, `test:release`, and `mise run test` as a whole.

## 12. Consumers

Looked at read only.

- **Noko** calls `odin test vendor/miko/codex` and builds fixtures and consumers of this repository (`mise.toml:155-205`, `scripts/check-noko.sh`).
  Every such call runs inside `raven builds run`, so `RAVEN_RUN_DIR` is set. It must change nothing. `odin/agentpolicy/check.py` and
  `odin/agentusage/check.py` copy the whole `vendor/miko`; an ignored `bin/` would be copied too, which is harmless.
- **Bukko** imports the packages and names directories in dependency rules. It calls no script, task or test here. Nothing to change.
- **Both**: a `.raven` or `_apalache-out` link inside `vendor/miko` is no longer ignored and makes the submodule look dirty.
  Run `raven builds unlink --project vendor/miko` once per checkout. The consumer's own `.raven` is not touched.

## 13. Instructions

After each edit to Odin or Python run the workflow's type check. Build only what you run.

1. `git status` must be clean, the submodule at `a3db4be`. `bin/raven` does not exist yet.
2. `git apply NOTES/design-prototype.patch`. Compare `mise.toml` with section 8. Write `raven.json` and `codex/driver_bounded.qnt` from
   sections 7 and 6. If the patch does not apply, `python3 NOTES/design-rewrite.py CHECKOUT` makes the same edits and stops at the first text it does not find.
3. `mise run build:raven`, then `bin/raven veil install --check`. If it does not say ready, stop and report.
4. `bin/raven verify --list` must print the counts of A1. Save it as `NOTES/formal-list.log`.
5. AGENTS.md as in section 10. README, "Development": the commands of section 2, one sentence that generated files go to the directory
   that `raven home` prints, the line about `raven builds unlink`, and `verify:formal`. ODIN-PACKAGES.md: add `mise run verify:formal`
   to the command block.
6. Rules D1 and D2. Then the search of section 9 and `git grep -n -E 'build_paths|_apalache-out|raven-quint|mktemp -d \.raven' -- ':!vendor'`.
   List what remains and why.
7. Look at both links in this checkout, note `bin/raven home`, run `bin/raven builds unlink`, and check that `bin/raven home` prints the
   same directory. Without this step the links show up as untracked files with a machine path in them.
8. Run what section 11 lists as not run, except `test:release` (optimized builds are excluded) and `builds:migrate`, which you try in a scratch
   clone with a real `.raven` holding one file. `test:reference` needs a sibling Noko checkout; report it as not run if there is none.
   Then `mise run verify:formal`.
9. A1, A2, A5 and M1 to M3 in a scratch clone with `RAVEN_BUILD_ROOT` outside `TMPDIR`. The scratch copies of the design are not reused.
10. The workflow's memory safety check against the base. No machine path or user name in a tracked file: search for the home directory and the volume name.
11. Notes, `NOTES/implementation.md`: the tables of sections 6 and 8 with your own results, remaining Java (none), the two models without an
    exhaustive verdict, the run counts of section 14, the consumer list, the operator's list, every deviation, everything that did not run.
    The independent gate runs `mise run test` once; do not repeat it before.

## 14. Runs saved

Counted from the task lines. The implementer confirms the numbers.

| | Before | After |
| --- | --- | --- |
| Lean proofs in one full suite | 10 | 11 (`Delivery.lean` was not checked) |
| Random searches of the eight models | 13 | 8, plus one for the harness |
| Exhaustive checks | 0 | 7 |
| Fixed-run passes of the eight models | 8 | 15 (`raven verify`, and seven tasks that need the traces) |
| Formal calls when only a native test task is repeated, for example `test:httpturn` | 1 proof, 1 check, 1 random search, 1 fixed pass | 1 fixed pass |

A complete suite is therefore not much shorter, and it checks more. The saving is in daily work: repeating a native task no longer repeats
proofs (`Settlement.lean` alone took 104 s), and one package can be verified alone.

## 15. Findings and what stays open

- **Raven:** no defect that blocks. The list of binary inputs P9 in `raven-native.md` lacks `formal/*.odin`; this repository does not use the list.
- `agent/agent.qnt` has no exhaustive check. It would need split actions and a limit on events. That changes the model and belongs in its own slice.
- `codex` is exhaustive only up to three events and two denials.
- The alias `verify:saturation`, the link `lean-odin` and the tracked cache file: for the operator.
- `scripts/odin_paths.py` stays; it serves AGENTS.md's rule for private run directories and is no Raven helper.

## Gekko gaps

None. No user interface code. Seen duplicated with Emaki and Bukko: `scripts/check_modes.py`, `scripts/odin_paths.py` and `deps.py`.

## Implementation verification

On the pinned toolchain, `mise run --jobs 2 verify:formal` exited 0 in 105 seconds with 46 passes,
one documented skip, and no unresolved parts. The ACP and Stop checks separately confirmed
56 and 44 states. Neither output link existed after the run.

A local clone with the pinned submodule built Raven and listed the same 46 parts without either
output link. The stand-in consumer passed 73 Codex tests. M1 failed its exhaustive safety check
and produced a witness through `raven quint refute`. M2 failed replay at `release_lost` with the
model passing. Both M3 invocations failed with the missing `RAVEN_RUN_DIR` diagnostic and created
no link. Migration moved a sentinel from a real legacy directory to Raven's configured output.

`test:neutral`, `verify:full-access`, `verify:custom-models`, `verify:image-input`, the prebuild type
check and the Odin safety check passed. The full suite is pending the independent gate.
The optimized release suite and sibling Noko reference comparison were outside the verification run.
