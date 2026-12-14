# Provider isolation: implementation

## Round 1 status (historical, coordinator verified)

The coordinator passed the offline suite after the package split.
Both providers also built separately with the sibling package absent.
Process shutdown passed a separate Raven audit of 25 theorem declarations,
nine fixed Quint runs, five signal-count mutation checks, 100 replays
and 1,000 simulations. Descriptor-count tests use one worker because
descriptor ownership is measured across the entire test process.
The escalation fixture acknowledges readiness before shutdown.
The full suite now includes these checks. No provider login was tested.
Those numbers describe the Round 1 machine; they are not re-claimed for the
Round 2 changes below.

## Round 2 (response to `process/review.md`)

These changes passed the coordinator's staged offline run. See
[tests.md](tests.md) for the executed checks and remaining gaps.

### Finding 1: no signal outside `stop_step`

`shutdown` no longer re-sends SIGKILL inside the overrun wait. The group had
already been killed at `Escalate`, KILL cannot be caught, and the wait only
observes. Signals are now exactly `Term`, `Escalate`, `Residual_Kill`, so
`signals_le_three` and `signals == bn(termed)+bn(escalated)+bn(residual)` hold
for the production code. New Quint run `overrun_sends_nothing_run`, new Lean
theorem `overrun_sends_nothing`.

### Finding 2: operations equal physical actions

`Stop_Op.Reap` is split into `Reap_Ok` (waitpid returned the status),
`Reap_Fail` (waitpid on a confirmed exit failed) and `Release_Lost` (ownership
lost; no syscall). `Stop` gains `reap_failed`. `shutdown` asks
`stop_enabled(.Reap_Ok)` before calling `waitpid` and applies the outcome op
afterwards, so `reaped` is never set before the status was obtained.
`Stop_Event` is now: `Term`, `Kill` (escalation), `Overrun`, `Close_Pipes`,
`Residual_Kill` (a real second signal, emitted only when sent), `Reap`,
`Reap_Failed`, `Release_Lost`. The phantom `Kill` and `Reap` after loss are gone.
`inspect_exit` records the waitid errno in `Exit_Info.err`: `ECHILD` is the
confirmed loss; any other non-EINTR errno is also treated as loss (the identity
cannot be verified, so nothing may signal or wait on the pid) but is
distinguishable.

Drivers: `claude/life.odin` and `codex/machine.odin` gain a `Release` op with
`releases` and `unconsumed`; `life_live = spawns - reaps - releases`. A release
needs an observed exit and closed pipes but no kill, is final (no reap or
second release), and a released attempt is never a success (Claude `Finish`
requires `!unconsumed`). `Residual_Kill` maps to the model's `Kill` only when
the group was not already killed; `Reap_Failed`/`Release_Lost` map to `Release`.
`claude/driver.qnt`, `codex/driver.qnt`, both `replay/main.odin` (new
`releases`, `unconsumed` fields) and `Claude.lean` (`Own`) / `Codex.lean`
(`Leader`) cover the new logic directly.

Claude records `Handle.reap_fault` in `cleanup_child` whatever the turn outcome
is, and `close_session` returns `Transport/ECHILD` after the `CloseTimeout`
check, so a lost or failed reap after a primary error is no longer swallowed.
Codex `reap_fault` is now set exactly when `res.lost || res.reap_failed`.
Claude gained a `Handle.spawn_hook` test seam (matching Codex).

### Finding 3: allocation, wiping, preflight

- `codex/turn.odin` passes `prompt_turn`'s `scratch` to `validate_turn`.
- `process.find_executable` frees each rejected candidate (any allocator is
  acceptable; test uses a tracking allocator).
- Claude `drain_available`/`pump` zero their stack read buffers.
- Codex `open_session` wipes `model`, `sys`, `wd`, `ch` on both rollback paths;
  `deliver` wipes `copy_id` when the append fails. *(Round 1/2 text claimed
  `queue_line` already wiped its copy; that was wrong. Round 3 fixes it, see
  below.)*
- Codex preflights `PATH_MAX_BYTES` for executable and working directory and
  `system_prompt < frame_bytes` before any copy.

### Finding 4: deferred `codex/review.md` items

- 6: `h.reasoned` is bounded by `REASONED_MAX` (1024), failing `.Protocol`
  (`P_REASONED_LIMIT`). A partly drained outbox is compacted once the written
  prefix reaches `OUTBOX_COMPACT` (64 KiB): `wb_drop_front` wipes the vacated
  tail and the marks are rebased.
- 8.2: before initialization only whitespace-only lines and plain banners
  whose first non-blank byte is not `{`/`[` are dropped; padded JSON is parsed.
- 8.3: a blank line after initialization is `.Protocol` (`P_BLANK_LINE`).
- 8.4: a server request whose `params` is neither absent, null nor an object is
  an envelope error; conflicting identity aliases on a request fail with
  `P_ALIAS_CONFLICT` and nothing is answered or displayed.
- 9 (Lean/Quint scope of the core) and the Quint `progress`/`do_reply_neither`
  gap remain open; only the new release logic received direct coverage.

### Finding 5: tests and docs

See `process/tests.md`. `_unused_c` was removed from `codex/integration_test.odin`.
`tests/isolated/check.py` and `mise.toml` belong to the coordinator and were not
touched. Round 1's "36-prefix" stop walk is now **44** prefixes
(`4 * (1 + 3 + 7)`): the exit branch has seven nodes (seen, closed, `Reap_Ok`,
`Reap_Fail`, residual, residual then `Reap_Ok`, residual then `Reap_Fail`) and
the loss branch three (lost, closed, `Release_Lost`). If the coordinator's gate
derives this number from the graph it must be updated; no import edge changed.

### Round 2 verification

    odin check process -no-entry-point -vet   (and wire, claude, codex)
    mise run test:neutral test:process test:codex verify:stop-traces verify:claude verify:codex verify:packages test:isolated
    mise run test

`mise.toml` minima still hold: `verify:stop-traces` needs at least 9 fixed runs
(now 13), `verify:claude` 10 (now 14), `verify:codex` 24 (now 27). The mutation
loops use named traces that still exist (`success`, `term`, `escalation`,
`overrun`, `loss_after_term`).

## New packages

### `process/` (Darwin process lifetime; imports only `core:*` and `base:*`)

| File | Contents |
| --- | --- |
| `sys_darwin.odin` | Private libc bindings and helpers: `close_raw`, `set_cloexec`, `set_nonblock`, `raise_fd`, `make_pipe`, `spawn_child` (file actions and attributes destroyed on every path), `file_type`, `reap_child`, `decode_status`. Public errno constants. |
| `clock.odin` | `now_ms`, `sleep_ms` (slice-clamped), saturating `remaining_ms`. |
| `stop.odin` | Pure `Stop` machine (`stop_step`, `stop_safe`, `stop_op_name/parse`). Every signal, close and wait in `shutdown` is gated by it. |
| `child.odin` | `Child`, `launch`, `read_some`, `write_some`, `wait_ready`, `inspect_exit`, `shutdown`, observer events, probes for tests. |
| `path.odin` | Text and path checks (`valid_text`, `restricted_arg`, `abs_clean`, `under`, `path_confined`), regular-executable and searchable-dir checks, PATH search `find_executable`. |
| `env.odin` | `check_env`, `lookup_env`, `plan_env`, `build_envp` (wipes partial copies on failure), `wipe_envp`. |
| `stop.qnt`, `proofs/Stop.lean`, `replay/main.odin` | Quint model, Lean proofs and ITF replay for the new `Stop` machine. |

Behaviour preserved from the drivers' former copies: pipes are CLOEXEC and
raised above stdio; the parent writer has `F_SETNOSIGPIPE`; the leader is
inspected with `waitid(WNOWAIT)` and consumed by exactly one `waitpid`;
confirmed ownership loss means no signal and no wait; shutdown order is close
stdin, TERM, grace, KILL, reap budget, overrun latch, close pipes, residual
group KILL, reap.

### `wire/` (genuinely shared framing and JSON; imports `core:*`, `base:*`)

`json.odin`, `wipe.odin` (moved from `claude/`, package renamed), and
`bounds.odin` (`accept_count`, `Stream_Counters`, `take_bytes`,
`next_segment`). The LF counts toward the total only; CR is a payload byte.

## Changed packages

### `claude/`
- Deleted: `sys_darwin.odin`, `json.odin`, `wipe.odin`, `json_test.odin`.
- `bounds.odin` keeps only `add_checked`/`add3_checked`.
- `options.odin`: model validation via `process.restricted_arg`; `resolve_claude`
  wraps `process.find_executable`; env built with `plan_env`/`build_envp`;
  `close_session` also wipes `system_prompt` and the envp.
- `frames.odin`, `session.odin`: `Run` holds `process.Child`, `wire.Stream_Counters`,
  `wire.Wipe_Arena`, plus `lost`, `exit_clean`, `exit_code`. Spawn, read, write,
  poll and teardown go through `process.*`; `cleanup_child` calls
  `process.shutdown` with observers that drive the existing `Life` transitions.
  Round 1 left `Life` (`life.odin`) and `driver.qnt` unchanged; Round 2 adds
  the `Release` op (see below).
- Public API (`Options`, `driver`, events) unchanged; Bukko/Noko callers unaffected.

### `codex/`
- No non-test or test file imports `claude`. No provider alias remains.
- `options.odin`: `Handle` uses `process.Child`, `wire.Stream_Counters`,
  `wire.Wipe_Arena`; `exiting` and `env_blob` removed; local `make_error`,
  `valid_model`, `env_fault_error`. `release_handle` wipes reasoned,
  system_prompt, model, codex_home, thread_id, turn_id and envp. `close_session`
  reports a reap fault as Transport/ECHILD.
- `turn.odin`: bounded cancel-polling `drain_available`, `observe_exit`,
  `check_exit`, `pump` (zeroed buffer), `teardown` via `process.shutdown`.
- `frames.odin`: `poll_cancel` at every delivery boundary (per segment, per
  drained notice, before and after the event callback), so cancellation works
  during buffered delivery; `drain_early` uses a `draining` flag; `parse_json`
  distinguishes Memory from malformed input; `join_strings` reports allocation
  failure; `handle_request` stops if enqueue fails; new `P_OUTPUT_AFTER_EXIT`.
- `wire.odin` (codex file): `validate_turn` takes a scratch allocator and
  returns OutOfMemory on arena failure; `wb_truncate` for outbox rollback.
- Round 1 left the `Core` machine unchanged; Round 2 adds `Release`.

## codex/review.md findings (Round 1 status; Round 2 closes 6 and 8.2-8.4)

| # | Status |
| --- | --- |
| 1 OOM paths (join_strings, validate_turn scratch) | Fixed |
| 2 lost pid / reap fault at close | Fixed |
| 3 wiping on release, zeroed stack buffers | Fixed |
| 4 enqueue check, cancel polling, outbox truncate | Fixed |
| 5 EINTR retry, tail check at drain, `exiting` removed | Fixed |
| 6 reasoned bound, outbox compaction | Round 2: fixed |
| 7 regular-file and directory checks | Fixed |
| 8.1 disabled Spawn_Fail | Fixed |
| 8.2-8.4 banner whitespace, blank lines, request params | Round 2: fixed |
| 9 Lean/Quint scope | **Deferred** (`Stop` adds direct coverage only for shared process logic) |
| 10 extra tests, stale docs | Partly (tests rehomed/added; codex docs not rewritten) |

## Round 3 (resolves `review-r2.md`; R1 and R2 text above is preserved as history)

- Finding 1 (`claude/driver.qnt` `release_is_final_run` / `--mutate-reaps`):
  fixed by the coordinator in `claude/replay/main.odin` (mutation applies to
  `unconsumed` as well as `done`); all 14 traces rejected under mutation and
  passed without it; `l_inv_step` in `Codex.lean` corrected; staged full
  `mise run test` passed (`.raven/co-provider-pin5.log`). Historical; not rerun here.
- Finding 2: `codex/frames.odin` `queue_line` now calls
  `wire.wipe_string(copy_line)` before faulting when `append(&h.early, ...)`
  fails, so the raw stdout line is wiped on every failure path.
- Finding 3, code:
  - `codex/turn.odin` `observe_exit` (`.Lost`): the primary error is recorded
    with `fault(h, .Transport, process.ECHILD)` *before* `step(h, .Exit_Bad)`.
    Previously `Exit_Bad` stopped the turn as `.Process`/code 0 first, and the
    later fault in `pump` was a no-op. Both orders are legal core ops, so the
    Lean `Core` and Quint model need no new transition; Quint gains
    `lost_before_decision_run` (fault, decide, exit_bad, close_pipes, release,
    close) so the literal sequence is replayed against production.
  - The unused `P_REQUEST_PARAMS` constant is removed (non-object `params` is
    reported as `P_ENVELOPE`).
- Finding 3, tests (`codex/integration_test.odin`, fixture scenario
  `holder_tail` in `codex/tests/fixture/main.odin`):
  - `test_cancel_during_early_replay_stops_delivery_and_releases_queue`
  - `test_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure`
  - `test_allocation_failure_sweep_covers_reasoning_arrays` (shared
    `sweep_allocation_failures` helper; now also fails on any `.Protocol`
    outcome and requires at least one `.OutOfMemory` outcome)
  - `test_lost_status_without_prior_error_is_a_transport_failure`
- Coordinator verification covered the native tests, standalone builds,
  Raven audits and Quint replay with offline fixtures. No live provider
  was invoked.

## Formal coverage for new stateful logic

`Stop` is the only new state machine (Round 2 adds `Release` to the two
driver models, covered in their own Quint and Lean files). `process/stop.qnt`
mirrors the guards of `stop_step` with fixed runs (success, TERM, escalation,
overrun, overrun sends nothing, loss, loss has no wait, failed wait,
release-is-final, no signal to a gone leader) and `safe`/`progress`
invariants. `process/proofs/Stop.lean` proves the inductive invariant, release
absorbing, signal guard (never after loss or release), lost never reaped, and
at most three signals. `process/replay/main.odin` replays ITF traces through the
production `stop_step` and compares every field; `--mutate-signals` is the
negative control.

## Reproduction

Run `mise run test` from the checkout root. Use `mise run verify:stop-traces`,
`mise run verify:claude`, `mise run verify:codex` and `mise run test:isolated`
for the individual models and provider isolation checks.
