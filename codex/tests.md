# Codex driver test status

Scope: `codex/` only. No edits to `mise.toml`, other packages, git state or network.

## What I could and could not do in this step

Every shell execution in this step (`odin`, `mise`, compound commands) required approval and was not granted. I could only read files. **I ran nothing myself and I added no new test code.** New Odin written without a compiler could break the native suite, which last passed after the final source edit (see below), so I judged that worse than leaving it unchanged.

## Evidence from the coordinator's logs (not my runs)

File mtimes were compared with log mtimes to check that each log postdates the sources it covers.

| Check | Log | Result | Covers current sources? |
| --- | --- | --- | --- |
| `test:codex`, `-o:none` then `-o:speed`, `ODIN_TEST_THREADS=1`, `FAIL_ON_BAD_MEMORY=true` | `.raven/co-codex-native2.log` (07:20:56) | 46 tests passed in each mode | Yes. Newer than the last edits to `boundary_test.odin` (07:18:36), `integration_test.odin` (07:20:40), `frames.odin` (07:17:31) and `options.odin` (07:13:54). |
| `verify:codex` Lean | `.raven/co-full-codex3.log` | Axiom audit ok: 164 declarations, 49 theorems, only `propext`, `Classical.choice` and `Quot.sound` | Yes. `Codex.lean` last changed 07:12:05, before that log. |
| `verify:codex` Quint and replay | `.raven/co-verify-codex-5.log` (07:14:10) | 24 `_run` traces passed. 24 traces replayed. 100 traces replayed through `raven quint test`. `quint run` found no violation. | Yes. `driver.qnt` (07:12:57), `machine.odin` and `replay/main.odin` are all older than the log. |
| `verify:codex` mutation runs | `mise.toml` expects exit 1 and "mismatch" for `--mutate-reaps` and `--mutate-correlation` | I did not see a separate log line for the mutation result. | Unconfirmed. |

An earlier `co-full-codex3.log` shows a `boundary_test.odin` syntax error at the local `foreign` name. The file was edited afterwards (`foreign` no longer appears as a local) and the later native log is clean.

## Existing coverage (46 tests, read from the sources)

- **Boundary, no subprocess (`boundary_test.odin`, 30 tests):**
  - **Correlation:** typed-id matching, malformed envelopes, signed error replies, foreign and unscoped notices, conflicting aliases and early-notice replay and overflow.
  - **Completion and results:** completion only on an explicit matching `completed`, tool activity failing closed, usage handling, reasoning dedupe, retry warnings and fatal errors.
  - **Denials and framing:** deterministic denial for every known server request, request denial during negotiation, and framing limits.
  - **Cancellation and encoding:** cancel and interrupt ordering, a refused sink, request encoding, validation, path and base64 helpers, and `Wbuf` wiping.
  - **Differential:** `test_core_reply_vectors_match_the_lean_examples` and `test_scope_classify_vectors` pin vectors that the Lean proofs also state. `test_core_never_succeeds_without_completion` checks the pure core.
- **Integration with the real fixture subprocess (`integration_test.odin`, 16 tests):**
  - **Success and wire:** end-to-end success with usage, byte-exact request encoding at the child and all stream shapes.
  - **Failure and delivery:** typed failures with no retry, and acknowledgement followed by disconnect treated as uncertain.
  - **Open and cancel:** open-failure rollback, cancel before open, interrupt escalation within bounds and close without a prompt.
  - **Ownership and allocation:** admission rejected before spawn, a direct lifecycle that releases each resource once, a repeated-turn leak test and an allocation-failure sweep.
- **Model checks:** Lean (`proofs/Codex.lean`) and Quint (`driver.qnt`, replayed by `replay/main.odin` against the production `core_step`).

## Gaps and limitations

- **No new tests.** The differential layer is thin. The only independent oracle is the Lean/Quint vectors that the code shares with `core_step`. A differential test against a separately written reference decoder, such as a table-driven oracle for `wire.odin` encoding fed random-ish inputs, was not written because I could not compile it.
- **Mutation runs unconfirmed** (see the table).
- **Wire shapes unchecked.** The fixed thread config and the JSON-RPC shapes are checked against the fixture and the reference sources only. They have not been checked against a real Codex binary, because live calls are forbidden.
- **Timing paths.** The escalation and bounded-cleanup tests use real wall-clock time (TERM, then KILL, then a 2 s reap). They could be slow or flaky on a heavily loaded host. `ODIN_TEST_THREADS=1` is required.
- **Mac only.** The reaping relies on `waitid` polling under macOS. Linux is not covered.

## Exact commands to confirm (repo root, foreground)

```
odin check codex -no-entry-point -vet
mise run test:codex
mise run verify:codex
mise run test
```

`mise run test:codex` builds the fixture in its private run directory and runs the native tests. `mise run verify:codex` runs the fixed traces and both mutation controls. Run `mise exec -- bin/raven verify codex` for the proof, models and sampled replay. Record the exit status and full log path for each command.

## Kept conversations

`mise run --jobs 2 test:conversations` exercises the public API with an offline
peer that persists threads across processes. Unit tests check builder bytes,
confirmation fields and baseline arithmetic. The consumer checks pre-prompt
refusals, a lost response after exposure, interruption, steering and reaping.
`mise run verify:conversation-controls` injects the negative controls.

`bin/raven verify --jobs 2 codex` checks the bounded Ephemeral and kept-mode
harnesses, simulates all three modes, replays the named runs through Odin and
checks the Lean theorem on rejection of a kept prompt.
