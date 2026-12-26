# Agent package test report

Scope: `agent/` only. Odin dev-2026-12, macOS Metal. Protocol 1.0.

## Status: nothing was compiled, run or proved

Every `odin`, `quint` and `lean` invocation in this stage was refused pending approval, so no test result exists. Read-only `grep` and `ls` worked, and `grep` outside the repository was blocked. Treat every claim below as read-only review, not as a passing check. No log exists under `.raven` for this stage.

| Check | Status | Evidence |
|---|---|---|
| `odin check agent` | not run | refused |
| `odin test agent` (debug and speed) | not run | refused |
| `lean agent/proofs/*.lean` | not run | refused |
| `quint` check, test and run | not run | refused |
| Replay build and run | not run | refused |
| Line-continuation scan (`grep '\\$'`) | passed | no match in `agent/*.odin` or `agent/replay/main.odin` |
| Fixture present | passed | `tests/vendors.tsv` has 14 rows |

## Commands for the coordinator

Run from the repository root, in the foreground, with logs under `.raven`. Record exit status, seed and bounds for each.

```sh
mkdir -p .raven
odin check agent -vet -no-entry-point
odin test agent -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/agent-debug
odin test agent -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/agent-speed
.raven/raven lean prove agent/proofs/Saturation.lean
.raven/raven lean prove agent/proofs/Agent.lean
.raven/raven quint check agent/agent.qnt
quint test agent/agent.qnt --match '_run$' --backend typescript --seed=12345
RAVEN_RUNNER=agent/replay .raven/raven quint test agent/agent.qnt safe 100 60 12345
quint run agent/agent.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1
```

`mise run test:agent` and `mise run verify:turn` run the same commands. Debug and speed builds both matter: the allocation sweep and bad-memory failure mode behave differently with and without optimization.

## Round 2 tester pass (read-only; execution refused again)

`odin check agent -vet -no-entry-point` was attempted from the tester stage and refused ("requires approval"), so Round 2 is still unverified by any tool. I read `session.odin`, `stream_order_test.odin`, `redact.odin` guard code, `machine.odin`, `scripted.odin`, `helpers_test.odin`, `types.odin` and `tests/stream_order.tsv` against each other.

Defects found in the new tests and fixed in `stream_order_test.odin`:

1. **Compile error.** `oracle_scrub` returned `strings.replace_all(...)` directly. That procedure returns `(string, bool)`, so a one-result procedure cannot return it. It now takes the first value.
2. **Wrong oracle for adjacent secrets.** Corpus entry `sk-abcdef123456sk-abcdef123456` gives `[redacted][redacted]` from `replace_all`, but production scrubs a whole text to one marker per run. A stream cut between the two secrets (a held prefix or an interleaved event) gives two markers, so streamed text depends on where cuts fall. The partition and snapshot properties would have failed on that entry whatever the implementation did. The oracle now merges adjacent markers (`collapse_markers`), and streamed text is collapsed before comparing. `result_text` is compared exactly, because it is one whole-text scrub. This weakens nothing about disclosure: `leaks` is still checked on every event text.

Hand-simulated against `session.odin` and found consistent: tsv rows `defect_a_think_leak`, `defect_b_reorder`, `late_cancel_held_tail` (trip:5) and `late_cancel_queued_warning` (trip:7), the poll sequence of `test_default_local_wait_is_cancelled_between_slices` (trip 5 trips on the second slice poll), and the `blocked_scenario` result `see [redacted] tail sk-a`. The queue insertion loop in `turn_release` always advances `pos` (a cut is greater than `pos` by construction and `straddle_end` only moves it forward), so it terminates. No name collisions in the package for the new file-private symbols. I did not hand-simulate the other eleven tsv rows or the seeded properties; they are checked only by running.

Remaining first-compile risks, in order: `inject_at` and `remove_range` result shapes in `session.odin`; `strings.write_u64`, `strconv.parse_u64` and `parse_int` signatures; `-vet` shadowing in `turn_insert` (two `err` in sibling scopes); the untyped `{snap, post}` literal passed to `strings.concatenate`; `#directory + "tests/..."` as a constant.

## Round 2 additions (also not run in this session)

`stream_order_test.odin` and `tests/stream_order.tsv` were added for review findings 1 to 5, and `proofs/Agent.lean` gained counter arithmetic theorems. The 51 native tests keep their code; the poll counts in the three poll-indexed tests are unchanged because those turns deliver no events. Expected result of the commands above: 51 old plus 12 new tests pass in debug and speed, Lean accepts `Agent.lean` with only the standard axioms, and the Quint and replay commands are unchanged because `machine.odin`, `agent.qnt` and `replay/main.odin` were not touched.

| Finding | Tests |
|---|---|
| 1 split secret and order | `test_archived_stream_order_regressions` (rows `defect_a_*`, `defect_b_reorder`, `queue_order_across_channels`, `secret_spans_usage`), `test_partition_interleave_never_discloses_and_keeps_text_exact` (4000 seeded partitions and interleavings against an oracle written in the test), `test_delivery_follows_arrival_order_across_channels` (4000 seeds, every output byte mapped to its driver event), `test_snapshot_then_deltas_partitioned_and_interleaved`, `test_allocation_failure_sweep_over_a_blocked_queue` |
| 2 answer on arrival | rows `answer_held_think_blank_final`, `answer_interleaved_truncation`, `answer_snapshot_while_held`, plus the partition test's exact `result_text` check |
| 3 late cancel, no emission after cancel | rows `late_cancel_*`, `test_late_token_emits_nothing_from_the_completion_flush`, `test_false_sink_stops_all_later_emission_in_any_queue_state`, `test_token_tripped_inside_sink_stops_later_emission` |
| 4 catalog | `CATALOG` is file private; the differential test uses `vendor_info`, so it needs no change |
| 5 local wait | `test_default_local_wait_sleeps_then_retries`, `test_default_local_wait_is_cancelled_between_slices` (real sleeps of 15 ms and about 10 ms) |
| 6 gaps | `test_whitespace_only_image_metadata_is_rejected`, `test_fatal_failure_takes_precedence_over_cancellation`, corrected check command |

When a property fails it prints the script in the tsv mini-language. Minimize it by hand, add one row to `tests/stream_order.tsv` and keep it.

## What the tests cover (by reading)

| Design matrix row | Tests |
|---|---|
| Catalog differential | `test_catalog_matches_reference_table` reads `tests/vendors.tsv` itself: 14 rows, 9 columns, ids, both defaults, five flags, ordered pricing keys, round trip. `test_catalog_ids_are_unique_and_protocol_version` |
| Parser and prices | `test_parse_rejects_everything_but_exact_ids` (case, whitespace, NUL, aliases), `test_invalid_vendor_values_are_zero`, `test_pricing_preserves_model_bytes_and_antigravity_order` |
| Recording driver | `test_validation_rejects_before_open`, `test_missing_callbacks_are_invalid_params`, `test_probe_sees_exact_inputs_and_clamped_policy` (borrowed images and schema by pointer identity, clamped policy, one-based attempt) |
| Stream | `test_stream_snapshot_thinking_usage_and_fallback`, `test_explicit_final_wins_and_keeps_zero_usage`, `test_empty_reply_fails_and_closes`, `test_nil_sink_discards_but_accumulates` |
| Cancellation | `test_pre_cancel_makes_no_calls`, `test_cancel_during_open_closes_once_without_prompt`, `test_cancel_just_before_success_discards_result`, `test_cancel_during_backoff_stops_retries`, `test_false_sink_cancels_without_retry_or_more_output`, `test_core_rejects_emits_after_stop` |
| Retry boundaries | `test_retry_boundaries_and_virtual_time` (0, 1, 2, 10, 11, unsigned maxima, inverted delays, zero delays, against an independent `expected_wait_total`), `test_default_policy_waits_once_for_500ms`, `test_no_retry_for_permanent_unknown_or_after_events`, `test_retry_never_applies_to_non_transport_kinds`, plus `retry_test.odin` vectors |
| Errors and cleanup | `test_open_failure_has_no_handle_and_no_close`, `test_nil_handle_is_a_protocol_error`, `test_close_failure_is_separate_from_primary_outcome`, `test_exhausted_and_reused_scripts_fail_deterministically` |
| Redaction | `redact_test.odin`: longest match and overlap, split at every byte, snapshot then delta, cross-channel order, flush on success and discard on failure, scrubbed errors, warnings and stop reason, borrowed-input independence, config description |
| Allocation | `test_allocation_failure_sweep_never_leaks` (fail every allocation index 0 to 399 over a scenario with secrets, snapshot, usage and close error), `test_pricing_allocation_failure_and_ownership`, `test_long_streams_and_repeated_turns_are_stable` (3000 chunks, three turns) |
| Machine | `retry_test.odin` machine tests and `test_machine_safe_after_every_run` |

The scripted driver is also exercised by the replay's `--scenarios` mode, which runs the six Quint scenarios through `run_turn`.

## Review performed instead of execution

I traced these tests by hand against `session.odin`, `machine.odin`, `redact.odin` and `scripted.odin`:

* Cancellation poll counts in the three poll-indexed tests (`trip_after` 1, 3 and 4) match the poll sequence in `turn_drive`: before open, after open, loop top, after the prompt, then the wait.
* `test_core_rejects_emits_after_stop` expects 4 rejected emits out of 5: the second emit stops the sink and emits 3 to 5 are refused by `core_emit`.
* The sweep's expected text `snap [redacted] [redacted] tail sk-` follows from the snapshot replacing `a sk-abc`, then the delta append, with the trailing `sk-` a proper prefix that is not a match.
* Every `switch` over `Decision`, `Verdict`, `Phase` and `Event_Kind` is exhaustive. All imports in the package are used. No line continuations remain.
* Allocation paths: each owned buffer has a matching release on success, cancel and out-of-memory paths (`turn_teardown`, `turn_free_final`, `turn_abandon`, `free_outcome`).

### Change made

`redact.odin` `describe_config`: the nested helper `put` took a parameter named `b`, which shadows the enclosing local `b: Buf` and would fail `-vet` if the shadowing check reaches into procedure literals. Renamed the parameter to `target`. No behavior change.

### No defects found by reading beyond that

I found no logic defect in the transition machine, retry arithmetic, guard hold logic or outcome ownership. That is a review result, not evidence of correctness.

## Most likely first-compile failures

Ordered by my estimate. None is confirmed.

1. `core:os` in `catalog_test.odin`: `os.read_entire_file` is assumed to return `(data, err: Error)` with `err == nil` meaning success. If this build returns a `bool`, change the comparison and the format verb.
2. `mem.dynamic_arena_init`, `dynamic_arena_allocator` and `dynamic_arena_destroy` argument lists in `run_turn`. Check against `core/mem` in this toolchain.
3. `-vet` shadowing: named results `ok` and `err` against inner `ok` declarations in `turn_complete` and `scrub_string`. Rename on first complaint.
4. `volatile_store` in `wipe_bytes`: untyped constant `0` against `u8`.
5. `testing.expect_value` on `bit_set` and struct operands in `session_test.odin`, which needs `%v`-printable and comparable types.
6. `#directory + "../tests/vendors.tsv"` as a constant string expression in `catalog_test.odin`.

## Limitations

* No execution evidence of any kind. The suite is unverified until the commands above pass.
* Tests use a virtual clock and never sleep. The real `time.sleep` wait path (`turn_local_wait`, used when a driver supplies no `wait`) has no test. Add one with a 1 to 20 ms delay and a cancel flag if the coordinator wants it covered.
* The allocation sweep covers allocation failures in the core. It cannot cover a driver that allocates from `scratch`, since the scripted driver never does. A provider package needs its own test.
* Redaction covers literal values only, as the design states. Encoded variants are out of scope.
* No failing trace exists, so `agent/tests/` was not created.
* Lean proofs cover natural-number arithmetic. They say nothing about Odin compilation, memory safety or transport behavior. Quint and replay results are sampled, not exhaustive.
