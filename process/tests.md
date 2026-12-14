# Provider isolation: tests

## Round 1 status (historical, coordinator verified)

The coordinator passed the offline suite after the package split.
Both providers also built separately with the sibling package absent.
Process shutdown passed a separate Raven audit of 25 theorem declarations,
nine fixed Quint runs, five signal-count mutation checks, 100 replays
and 1,000 simulations. Descriptor-count tests use one worker because
descriptor ownership is measured across the entire test process.
The escalation fixture acknowledges readiness before shutdown.
The full suite now includes these checks. No provider login was tested.

## Rehomed tests

| Old location | New location | Notes |
| --- | --- | --- |
| `claude/json_test.odin` | `wire/json_test.odin` | Moved with `json.odin`. |
| `claude/bounds_test.odin` (counters) | `wire/bounds_test.odin` | `counters.turn` is now `counters.total`. |
| `claude/differential_test.odin` (counter, remaining_ms, JSON oracles) | `wire/differential_test.odin`, `process/clock_test.odin` | Naive stream model, u128 oracles, `core:json` marshal. |
| `claude/regression_test.odin` (wipe tests) | `wire/wipe_test.odin` | Private helpers move with code. |
| `claude/*` env, PATH, executable checks | `process/env_test.odin`, `process/path_test.odin` | Includes `build_envp` allocation-failure sweep. |
| `claude/process_test.odin` spawn/shutdown | `process/child_test.odin` | Claude keeps driver-level cases. |
| `codex/boundary_test.odin` abs_clean/under | `process/path_test.odin` | Codex no longer imports `claude`. |
| `codex/integration_test.odin` helpers | uses `process.*` probes | `probe_pid_alive`, `probe_group_alive`, `probe_open_descriptors`. |

## New tests

- `process/stop_test.odin`: fixed runs, exhaustive depth-8 walk checking
  `stop_safe` after every enabled step, op-name round trip, released absorbing.
- `process/child_test.odin`: cat round trip, TERM of sleep, ignored-TERM
  escalation, injected jump clock for overrun (asserts invariant only; timing
  race), lost-ownership (no signal, no wait), launch failures, broken pipe,
  descriptor stability.
- `codex/boundary_test.odin`: schema allocation-failure test; `validate_turn`
  on `temp_allocator` scratch.
- Formal: `process/stop.qnt` fixed runs, `process/proofs/Stop.lean`,
  `process/replay` with `--mutate-signals` negative control.

## Dependency gates

`mise run verify:packages` and `test:isolated` (tests/isolated/check.py builds a
consumer with each driver while its sibling is absent from the tree).

## Round 2 additions

The coordinator ran the offline suite against staged copies with the
pinned Raven dependency. Both builds covered 32 process, 19 wire, 76 Claude
and 63 agent tests. Isolated builds included fixtures, consumers, replay,
tests and a forbidden import check with the sibling driver absent.

- `process/stop_test.odin`: failed-wait, lost-has-no-wait, release-final and
  overrun-sends-nothing cases; `stop_enabled` is pure; the exhaustive walk now
  expects **44** visited states, `4 * (1 + 3 + 7)` (was 36 = `4 * (1 + 3 + 5)`).
- `process/child_test.odin`: event streams are now literal
  (`Close_Pipes, Residual_Kill, Reap` after a clean exit; `Close_Pipes,
  Release_Lost` after loss, with no `Kill` and no `Reap`);
  `test_confirmed_loss_by_echild...` (a foreign `waitpid` makes `waitid` return
  ECHILD; `Exit_Info.err == ECHILD`); `test_failed_waitpid...` (status consumed
  elsewhere while the driver believes the exit: `Reap_Failed`, `res.reap_failed`,
  second shutdown is a no-op).
- `process/path_test.odin`: tracking allocator proves only the hit stays
  allocated and no bad free occurs.
- `claude/life_test.odin`: release is never a success, never a phantom reap,
  final, and needs exit plus closed pipes. `claude/process_test.odin`:
  `process_lost_status_after_a_primary_error_is_reported_through_close` (a
  spawn hook kills and reaps the leader and flips the token; the turn fails with
  `Cancelled`, close reports `Transport/ECHILD`).
- `codex/integration_test.odin`: lost status through `run_turn` and through a
  session `close_session` (`reaps == 0`, `releases == 1`, `unconsumed`,
  `rejects == 0`); directory executable, regular-file working directory and
  overlong paths are `InvalidParams` with no spawn; an allocation-failure sweep
  that includes `output_schema_json`.
- `codex/boundary_test.odin`: blank lines after initialization, padded JSON before
  it, whitespace-only line, request `params` of the wrong type, conflicting
  request aliases, `REASONED_MAX` bound, `compact_outbox`, a rejected oversize
  turn keeping an earlier queued frame and its marks, denial not displayed when
  its reply cannot be queued, cancellation between coalesced frames,
  `release_handle` wiping every owned secret, and `Wbuf` growth observed on the
  superseded block.
- Formal: `process/stop.qnt` (+4 runs), `claude/driver.qnt` and `codex/driver.qnt`
  (+3 runs each, `release` action, `unconsumed` invariants), the three Lean files
  (`Stop.lean` new theorems, `Claude.lean` `Own`, `Codex.lean` `Leader`), and the
  three `replay` mains (new fields). The `--mutate-reaps` loops still reject
  the new decided traces (expected `reaps` is shifted by one against an actual
  0 in the release runs).

## Open at the end of Round 2

- Still open from `codex/review.md`: item 9 (Lean/Quint core scope: pending
  phase and direction in `admit`, `progress` invariant, `do_reply_neither`),
  item 10's remaining matrix gaps (parent sentinel in `cfg.env`, FD baseline,
  interrupt-only reply, `Settling` request, retry cap, JSON depth 64/65, split
  secrets, the dead `early_overflow` fixture), a fixture combining a held pipe
  with an unterminated tail for Codex, and a mid-`drain_early` cancellation test.
- `tests/isolated/check.py` scope (full fixture, replay and `odin test` inside
  the isolated tree) is the coordinator's.
- Real Claude/Codex binaries (excluded by scope).

## Round 3 additions

The Codex suite passed all 64 tests in both builds, including the
dedicated wipe test. The isolated builds passed the same suite. The Codex model passed 28 named scenarios.
The held-pipe fixture checks the leader immediately and allows the OS
up to two seconds to reap the orphan. A surviving fixture would sleep
for 30 seconds. A failed fork exits before emitting the expected reply.

| Test | Evidence it provides |
| --- | --- |
| `test_cancel_during_early_replay_stops_delivery_and_releases_queue` | Token flips on the first replayed event; exactly 1 event delivered, `Cancelled`, `h.early` empty, `early_bytes == 0`, `draining` cleared, core safe, child gone. |
| `test_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure` | Leader exits mid-line while a descendant holds stdout: `Protocol`/`P_UNTERMINATED`, no result text, bounded time, leader and group reaped. |
| `test_allocation_failure_sweep_covers_reasoning_arrays` | Every allocation in a reasoning-item turn failed in turn: no leak or bad free, no orphan, never `.Protocol`, at least one `.OutOfMemory`. |
| `test_lost_status_without_prior_error_is_a_transport_failure` | Stolen status without cancel: primary error `Transport`/`ECHILD`. |
| (existing sweeps) | Now also fail on `.Protocol` classification. |

The additional `test_failed_queue_growth_wipes_unpublished_copy` fails the
queue append after a successful copy into a separate arena. It checks the
copied bytes before reuse. A negative control with only the wipe removed
failed on the first retained byte.

## Additional coverage

- `wire/segment_test.odin`: differential test of `next_segment` + `take_bytes`
  against a byte-at-a-time model. It covers every stream of length <= 7 over
  {a, CR, LF}, frame caps 0..4, total caps 0..8 and chunk sizes 1..8. The
  accept/reject outcome must be chunking-independent, and the final counters
  must equal the model's on acceptance. `next_segment_reassembles_input` checks
  that no bytes are lost or invented.
- `process/boundary_test.odin`: exhaustive `abs_clean` comparison with a
  split-based oracle (all strings <= 6 over `/ . a b`), `under` and
  `path_confined` component-wise cases, `restricted_arg` edges, and
  `remaining_ms` saturation.

Round 1 note: no new allocation or integration tests were added then; Round 2
adds them (above).

## Reproduction commands

Run, in this order, from the repository root:

    mise run test:neutral          # process + wire under -o:none and -o:speed
    mise run verify:packages
    mise run test:isolated
    mise run verify:stop-traces
    mise run test:process
    mise run test:codex
    mise run verify:claude verify:codex
    mise run test

Likeliest failures: `-vet` complaints in the new test files, `core:strings`
`split` return arity in `process/boundary_test.odin`, and the unchecked Lean and
Quint files from the implementation step.
