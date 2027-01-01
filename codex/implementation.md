# Codex driver implementation

Historical first-pass status: **written, uncompiled and unrun at the time.** Every shell approval for `odin`, `mise`, `python` and heredocs was denied in this session, so all work was done with Read/Write/Edit only. Expect compile-level fixes on first build. Nothing outside `codex/` was edited (`mise.toml` untouched, no git writes, no network).

## Files

| File | Role |
| --- | --- |
| `machine.odin` | Pure transition function `core_step(c, op, input) -> (enabled, effects)`. Shared by the production pump and the Quint replay. |
| `wire.odin` | JSON encoding (`Wbuf`), fixed request ids (1 initialize, 2 thread/start, 3 turn/start, 4 turn/interrupt), request builders, validation, path/base64/mime checks, scope classification. |
| `frames.odin` | Line framing, envelope decoding, correlation, notice mapping to `agent` events, early-notice queue, denial responses. |
| `options.odin` | `Options`, `driver(options)`, session admission/open/close, environment construction, handle release. |
| `turn.odin` | Single foreground pump (20 ms poll slices), TERM→KILL→reap teardown, `prompt_turn`. |
| `replay/main.odin` | Quint ITF trace replay against `core_step`, with `--mutate-reaps` and `--mutate-correlation`. |
| `driver.qnt` | Independent Quint model plus `_run` tests and the `safe` invariant. |
| `proofs/Codex.lean` | Lean 4 core-only proofs: id admission, scope match, success only on explicit terminal, uncertainty, single release. No `sorry`, no axioms. |
| `tests/fixture/main.odin` | Synthetic app-server subprocess. Scenario is the cwd basename. |
| `boundary_test.odin` | Process-free unit tests feeding frames into a handle. |
| `integration_test.odin` | Real-subprocess tests against `.raven/codex-fixture`, plus leak and allocation-failure sweeps. |

## Behaviour summary

- Reuses `claude` low-level helpers (pipes, spawn, reap, signals, JSON, env checks) rather than reimplementing process glue; `claude` and `agent` are not edited.
- Handshake: `initialize`, `initialized`, `thread/start` (ephemeral, read-only sandbox, `approvalPolicy:"never"`, fixed restricted `config`), then `turn/start`. A request is armed only after its whole line is written.
- Replies are matched by typed integer id. String lookalikes and stale, future or duplicate ids are no-ops. Null, mixed-shape and float ids are malformed.
- Notices are accepted only when both thread and turn ids are present and equal to the bound pair. Notices arriving before the `turn/start` reply are queued (256 entries, 8 MiB), replayed in order after binding, and discarded on any stop.
- Success requires a matching `turn/completed` with status `completed` and no error. A reply or EOF is never completion. Cancellation stays primary; the first terminal decision seals emission.
- Delivery uncertainty: `sent` latches on the first positive write of `turn/start` (partial writes included). `unknown = verdict != Success && sent && !definitive`. `retryable` is always false.
- Server requests get fixed denials per method (unknown methods get -32601). Tool items fail closed. No tools are offered.
- Model, effort and images: optional `model`, `effort` (none/low/medium/high/xhigh/max), `localImage` for confined absolute paths, `data:` URL for inline base64.
- Environment is limited to HOME, CODEX_HOME, TMPDIR, LANG, LC_ALL. HOME, CODEX_HOME and TMPDIR must be isolated under the working directory. No host login data is read.
- Limits: startup 10 s, turn 120 s, settle 500 ms, grace 500 ms, reap 2 s, frame 32 MiB, session 64 MiB.

## Deviations and assumptions

- `Options.trusted_profile` is a caller assertion that the supplied executable is restricted. Without it, open fails with `UnsupportedCapability` before spawn.
- The fixed `THREAD_CONFIG` payload and the wire shapes were written from the design and reference sources and **have not been checked against a real Codex binary** (live calls are forbidden).
- One prompt per handle; attempt must be 1.
- macOS reaping relies on `waitid` polling; the group is killed before reaping, and a held pipe yields `CloseTimeout`.
- Quint mutation traces must reach `decide`; `collision_pending_run` and `foreign_only_run` do not, so `--mutate-reaps` does not affect them. `--mutate-correlation` was added for those.
- `spawn_hook`/`hook_ctx` in `Options` are test seams.

## Unverified checks (coordinator to run from repo root; record exit status and full log path for each)

```
mise exec -- odin check codex -no-entry-point -vet
mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-fixture
mise exec -- odin test codex -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/codex-debug
mise exec -- odin test codex -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/codex-speed
mise exec -- lean codex/proofs/Codex.lean
mise exec -- quint typecheck codex/driver.qnt
d=.raven/codex-traces; mkdir -p "$d"
mise exec -- quint test codex/driver.qnt --match '_run$' --backend typescript --seed=12345 --out-itf "$d/{test}.itf.json"
mise exec -- quint run codex/driver.qnt --invariant=safe --backend typescript --max-samples=1000 --max-steps=60 --seed=12345 --out-itf "$d/sample-{seq}.itf.json"
mise exec -- odin build codex/replay -vet -out:"$d/replay"
# replay every $d/*_run.itf.json and sample-*.itf.json with "$d/replay <trace>"
# replay with --mutate-reaps and --mutate-correlation: both must FAIL
mise run test
```

`mise.toml` needs codex tasks (fixture build, `odin test codex`, Lean, Quint, replay); the coordinator must add them.

## Likely first-build issues

Odin syntax/typing details, `Dynamic_Arena` init signatures in the leak tests, Lean `simp_all` proofs, Quint `run` composition via `open_prefix`, and exact expected text per fixture scenario.

## Kept conversations

`conversation.odin` owns thread-request selection, confirmation, usage baselines,
archive and delete. `envelope.odin` owns envelope and identity decoding. The
handle owns its request ID. The result gets a scratch copy of the returned
ID, so close can wipe the bound ID. The Create hook borrows that bound ID while
running synchronously. Kept turns allow a grace interval to persist on EOF
before the existing TERM and KILL sequence.

See the [conversation migration](../docs/migration/miko-conversations.md) for
verification and provider questions.
