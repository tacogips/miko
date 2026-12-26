# Claude driver test report

Scope: `claude/` only. Odin dev-2026-12, macOS Metal. Offline: no credentials, network or real provider.

## Status: nothing was compiled or run

Every `odin`, `mise`, `lean` and `quint` invocation, and every shell write (`sed`, redirected `tee`), was refused for approval in this stage. Only Read, Write, Edit and read-only inspection worked. Every test below was written and reviewed by reading, then left unexecuted. Treat all of it as unverified until the coordinator runs the commands. No log exists under `.raven` for this stage. An unexecuted test is not evidence of a pass.

| Check | Status | Evidence |
|---|---|---|
| `odin check claude -no-entry-point -vet` | not run | refused |
| `odin build claude/tests/fixture` | not run | refused |
| `odin test claude` (debug and `-o:speed`) | not run | refused |
| `lean`, `quint`, replay | not run | out of scope for this stage |

## Defects found by review and fixed in scope

The new allocation tests were designed around one bug class, and review found it in three places. `strings.concatenate` with `#optional_allocator_error` returns `""` on failure. Three call sites then carried on with an empty string.

| File | Effect before the fix | Fix |
|---|---|---|
| `request.odin`, `build_request` | A failing allocation silently turned the `Instructions:` block into an empty text block. This dropped the caller's system prompt, which breaks "never silently omit requested features". | Check the error and return `.OutOfMemory`. |
| `options.odin`, `open_session` env entries | A failing allocation put an empty string into `envp` instead of failing open. | Check the error and return `.OutOfMemory`. |
| `options.odin`, `resolve_claude` | A failing allocation turned the candidate path into `""`, so the search skipped that directory and ended in `ENOENT` instead of `.OutOfMemory`. | Check the error and return `.OutOfMemory`. |

`alloc_request_encoding_fails_closed` and `alloc_open_fails_closed_without_leaking_a_handle` cover the first two. Nothing covers `resolve_claude` under allocation failure, since the open sweep sets an absolute executable.

## New test files

| File | Kind | Reference used | Process |
|---|---|---|---|
| `differential_test.odin` | Differential | Whole-buffer feed, a byte-at-a-time naive model, a `u128` oracle, `core:encoding/json` | no |
| `boundary_test.odin` | Boundary | Hand-computed zero, cap − 1, cap, cap + 1 and u64 maximum vectors | no (one preflight test uses an unspawned `/usr/bin/false`) |
| `alloc_test.odin` | Allocation | Sticky failing allocator over an arena, swept over every allocation index | no |
| `integration_test.odin` | Integration | The fixture built from `claude/tests/fixture` | yes |

### `differential_test.odin`

* `differential_every_chunking_matches_whole_buffer`
  * Nine streams: normal, CRLF, Unicode with a surrogate pair escape and literal emoji, and seven failing streams.
  * Chunk plans: fixed sizes 1, 2, 3, 5, 7, 16, 64 and 1000, plus 120 seeded random plans.
  * Compares failure kind and code, answer source, snapshot, accumulated text, session id, result text, stop reason, final usage, retained bytes, the whole `Life` record and every event.
* `differential_unicode_text_survives_every_split` pins the decoded text of the Unicode stream.
* `differential_take_bytes_matches_naive_model` replays 4000 seeded random streams with small caps byte by byte and through the per-line `take_bytes` segmentation `feed` uses. Both must agree on accept or reject and on final counters.
* `differential_checked_arithmetic_matches_u128` checks `add_checked`, `add3_checked`, `remaining_ms` and `accept_count` against `u128` over edge values.
* `differential_take_bytes_matches_u128_oracle_at_extremes` checks `take_bytes` against `u128` over eight edge values per parameter, with rejection preserving counters.
* `differential_request_encoding_matches_core_json_decoder` decodes the stdin record with `core:encoding/json`. It covers nine tricky strings (quotes, backslashes, control bytes, U+2028, shell metacharacters, embedded JSON) with and without a system prompt. It also checks the request is one line.
* `differential_json_parser_matches_core_marshal` checks the driver's JSON parser against `json.marshal` output.

### `boundary_test.odin`

* Frame cap counts the CR, and LF alone never counts toward the frame.
* Turn cap counts every delimiter, including one that bites on the LF alone.
* Unterminated oversize data fails on the first excess byte, with a frame buffer that never grows past the cap.
* Trailing garbage after valid JSON is rejected.
* Nesting depth through a frame: 63 nested arrays are accepted and 64 are rejected as `P_JSON_LIMIT`.
* Request size at the exact byte, using `build_request`. A request of exactly the cap is accepted and cap − 1 gives `.InvalidParams` without the unknown or retry flags. The driver-level case uses prompts of 1024, 1025, 100000 and 10000000 bytes against `/usr/bin/false`.
* Options edges per field and partial-zero defaulting.
* Usage sum at u64 edges: fresh, creation and read each at maximum, one over maximum, a value too large for u64, negative, fractional and string counts. Cache counts without fresh input never invent a context size, and a reported zero is kept.
* Cost: zero kept, negative omitted, string omitted.
* Context window selection: exact init model, then selected model, then sole entry. Ambiguous, unmatched-window and invalid entries are omitted.
* Snapshot replacement and retained-byte accounting.
* Nested assistant output is ignored.

### `alloc_test.odin`

* `alloc_interpreter_fails_closed_on_every_allocation`
  * Two streams, with a sticky failure injected from allocation 1 up to the first clean run.
  * Each run either matches the reference exactly, or has latched `.OutOfMemory` with a sealed and safe lifecycle.
  * Delivered events are always a prefix of the reference events.
  * The stop operation is shown to allocate nothing.
* `alloc_request_encoding_fails_closed` requires success to be byte-identical to the reference.
* `alloc_open_fails_closed_without_leaking_a_handle` requires a nil handle on `.OutOfMemory`, and a `close` that allocates nothing.
* `alloc_frame_buffer_stays_bounded_over_many_frames`.

### `integration_test.odin` (needs the fixture)

* `integration_one_session_serves_repeated_attempts`: three attempts on one handle give identical events and results.
* `integration_failed_attempt_leaves_no_state_for_the_next`: no accumulation across failing attempts.
* `integration_many_turns_of_every_outcome_leak_nothing`: ten outcome scenarios in three rounds. It asserts one attempt and no close error, and that the process-wide lowest free descriptor stays constant.
* `integration_driver_allocates_only_from_the_turn_scratch`: a tracking allocator under the scratch arena must be empty after destroy, with no bad frees.
* `integration_only_allowed_environment_reaches_the_child`: synthetic secrets and `DYLD_INSERT_LIBRARIES` in the base environment never reach the fixture, which exits 96 on any foreign variable.
* `integration_environment_override_of_path_is_applied_not_merged`.
* `integration_claude_resolves_in_path_order_and_only_through_absolute_components`: uses symlinks under `.raven/claude-path-test` and does not spawn.
* `integration_byte_at_a_time_child_output_equals_burst_output`: a real child writing one byte at a time against a burst child.
* `integration_cancel_racing_a_denial_emits_one_denial_and_nothing_after`.

## Commands for the coordinator

Run from the repository root, in the foreground. Record exit status and the full log path for each.

```sh
mkdir -p .raven
mise exec -- odin check claude -vet -no-entry-point
mise exec -- odin build claude/tests/fixture -out:.raven/claude-fixture
mise exec -- odin test claude -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-tests-debug
mise exec -- odin test claude -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-tests-speed
# Descriptor-count assertions need a single test thread:
mise exec -- odin test claude -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=claude.integration_many_turns_of_every_outcome_leak_nothing,claude.integration_one_session_serves_repeated_attempts -out:.raven/claude-tests-fd
```

The fixture must exist before `odin test claude`. Debug and speed builds both matter: the allocation sweeps and the bad-memory failure mode differ between them.

## Known limitations and risks of unexecuted tests

* **Possible compile errors.** Likely spots:
  * `core:encoding/json` `marshal` and `unmarshal` argument forms.
  * Foreign `dup`, `close` and `symlink` declarations with `link_name`.
  * `Tracking_Allocator` field names.
  * Struct and ternary literals.
  * Run `odin check` first and fix inside `claude/`.
* **Descriptor probes are skipped by default.** The runner uses multiple threads and other tests open pipes concurrently, so the probe only asserts under `ODIN_TEST_THREADS=1`. In the default run those tests still exercise the turns, but only the single-thread run proves no descriptor leak.
* **Assumed parser semantics.** The depth test assumes the frame object counts as depth 1, so 63 nested arrays are accepted. The cost and window cases assume the semantics read in `frames.odin` and `json.odin`.
* **Alloc sweeps.** They use an arena as the inner allocator, so a double free or leak of an individual block is invisible to them. The integration tracking test covers leaks at turn scope only.
* **Not covered:**
  * Retry after a pre-write transport fault. It cannot be injected without a child that fails before reading, and the `setup_hook` seam was not exercised here.
  * `resolve_claude` under allocation failure.
  * More than 256 argv and envp entries. Environment names are capped at five allowed names, so the limit is unreachable through the public API.
  * Reap overrun through a real child. This stays with the lifecycle unit test and Quint's `reap_overrun_run`.
* **`closed` check.** `close_session` marks a handle closed, and nothing reads it afterwards except a second `close`. A `prompt` after `close` is not tested and may not be rejected.
* **Concurrent edits.** Other agents edited `claude/` files, including `implementation.md` and `replay`, during this stage. Files I did not touch beyond the three fixes above were not re-reviewed.

## Round 2 additions (all unexecuted; coordinator must run)

The implementer of round 2 could not run `odin`, `mise`, `quint` or `lean` (approval required). The tests below were written by reading only.

| Test | Finding | What it pins |
|---|---|---|
| `r2_closed_session_is_absorbing_and_never_retries` (`regression_test.odin`) | 1 | Minimized trace `Init, Setup_Fail, Finish, Close, Retry` is disabled; every op but `Init` is a no-op in `Closed`. |
| Quint `closed_not_retryable_run`, `closed_absorbing` in `safe` | 1 | Same trace in the model; replayed by `claude/replay`. |
| `r2_open_preflights_storage_before_any_allocation` | 2 | Exact boundary of the 128 KiB budget; oversized HOME, executable, working_dir and instructions refuse with zero scratch allocations. |
| `r2_open_rejects_a_working_directory_that_is_not_a_directory` | 7 | `/usr/bin/true` as cwd is `.InvalidParams` at open. |
| `process_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure` (fixture `holder_tail`) | 3 | Valid result, then an unterminated tail, descendant holds stdout: `.Protocol`/`P_UNTERMINATED`, no success. |
| `r2_cancel_inside_a_coalesced_chunk_stops_delivery`, `r2_cancel_observed_before_the_callback_delivers_nothing` | 4 | One chunk with two deltas and a tool block: exactly one event, no `PermissionDenied`, `Life.cancelled`. |
| `r2_cancel_after_the_final_snapshot_is_recorded_in_the_lifecycle` | 4 | `decide` with a late cancel: `.Cancelled`, `life.cancelled`, `!life.success`, `life_rejects == 0`. |
| `r2_wipe_arena_zeroes_everything_on_reset`, `r2_append_wiped_zeroes_the_superseded_buffer`, `r2_close_wipes_the_instructions` | 5 | Memory is zero after reset, growth and close. |
| `r2_request_is_one_exact_allocation_with_no_stray_copy` | 5 | One allocation, none on rejection. |
| `r2_recognized_fields_of_the_wrong_type_are_protocol_failures`, `r2_empty_assistant_content_is_clean` | 6 | 22 wrong-kind cases fail with the right code; null and absent stay clean. |
| `integration_claude_resolves_in_path_order...` (extended) | 2, 7 | Later bad component rejects the PATH; a directory named `claude` is skipped; an oversized component is refused. |
| `boundary_*` cost and window cases (changed) | 6 | Negative, string or infinite cost and invalid `contextWindow` now fail with `P_USAGE`. |
| Lean `example : acceptCount 6 0 5 = none` | 7 | Matches `bounds_test.odin`. |

Commands (repository root, foreground), in order:

```sh
mise exec -- odin check claude -vet -no-entry-point
mise exec -- odin build claude/tests/fixture -vet -out:.raven/claude-fixture
mise exec -- odin test claude -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-tests-debug
mise exec -- odin test claude -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-tests-speed
mise exec -- .raven/raven lean prove claude/proofs/Claude.lean
mise exec -- .raven/raven quint check claude/driver.qnt
mise exec -- quint test claude/driver.qnt --match '_run$' --backend typescript --seed=12345 --out-itf '.raven/{test}.itf.json'
mise exec -- quint run claude/driver.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript
mise exec -- quint run claude/driver.qnt --invariant=progress --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript
RAVEN_RUNNER=claude/replay mise exec -- .raven/raven quint test claude/driver.qnt safe 100 60 12345
```
