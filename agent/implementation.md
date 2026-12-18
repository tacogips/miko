# Package agent: implementation notes

Scope: `agent/` only. Implements the frozen declarations of `design.md` (protocol 1.0) for Odin `dev-2026-12` on macOS. Nothing outside `agent/` was written. No vendor/, tests/vendors.tsv, mise.toml, project metadata or credentials were touched. No git writes, network, dependency changes or GUI launches.

## Verification status

**Nothing was compiled, run or proved.** In this session every `odin`, `lean` and `mise exec` invocation was refused pending approval, so the code was written with Read/Write/Edit only and checked by reading. Treat every item below as unverified until the coordinator runs it. First compile errors are the most likely finding; the riskiest spots are listed at the end.

Commands, from the repository root, foreground, each with its exit status and complete log kept under `.raven`:

```text
mise exec -- odin check agent -no-entry-point
mise exec -- odin test agent -out:.raven/agent-tests
mise exec -- lean agent/proofs/Agent.lean
mise exec -- quint typecheck agent/agent.qnt
mise exec -- quint test agent/agent.qnt
mise exec -- quint run agent/agent.qnt --invariant=safe --max-samples=200 --max-steps=30 --seed=<recorded seed>
mise exec -- odin build agent/replay -out:.raven/agent-replay
.raven/agent-replay --scenarios
# traces: generate ITF with `quint run ... --out-itf=.raven/agent-traces/{seed}-{#}.itf.json` (or raven-quint simulate), then
.raven/agent-replay .raven/agent-traces/*.itf.json
```

Record model backend, bounds, seed and initial states for each run. If replay fails, keep the seed and path, shrink with `raven-quint shrink PATH.itf.json NEW.itf.json`, reproduce, and keep only the minimized trace under `agent/tests/`. No failing trace exists yet, so `agent/tests/` was not created.

## Round 2: stream queue (review.md findings 1 to 6)

Status: **written but not compiled, run or proved in this session.** Every `odin`, `lean` and `quint` command was refused pending approval, so the 51 native tests, the model and the new tests are unverified here. The commands in `tests.md` are the verification handoff.

Why the round 1 queue was replaced. It was one FIFO of raw events behind a held tail, and guards were fed only when an entry reached the head. That head-of-line blocking made the tail's own continuation wait behind the event that waited for the tail, so flush released the tail early (secret disclosed), and an arrival could bypass queued same-channel events (reordered text). No patch to the FIFO fixes both, so the design changed:

* **Guards are fed on arrival.** `turn_accept_stream` feeds the channel guard immediately and in order. A secret split across any interleaved warning, usage, denial or other-channel event is therefore always seen whole. `Guard` gained `base` (raw bytes that left the pending tail) and `fed` (raw bytes appended), with `fed - base = pending.n`.
* **One ordered delivery queue** of `Slot`s. `Anchor` marks a stream event's arrival and emits nothing, `Fragment` is already scrubbed released text, `Event` is a warning, denial or usage scrubbed at arrival. Each Anchor and Event carries `mark`, the raw bytes fed per channel before it arrived, and is delivered only when `base >= mark` on both channels. Fragments are always deliverable. With an empty queue and nothing held the event is delivered directly with no allocation.
* **Placement.** Released bytes `[a, b)` are cut at the marks of queued entries and each piece is inserted before the first entry that arrived after it (`turn_release`). A cut inside a secret match moves to the match end (`straddle_end`), so a secret spanning an interleaved entry becomes one marker placed before that entry. Adjacent but separate matches at a cut give two markers instead of one; the final result is still scrubbed whole.
* **Answer and usage on arrival** (finding 2). `t.answer` and `last_usage` are updated in `turn_accept_stream` and `turn_accept`, so `EmptyResponse` is decided on the complete answer and the flush only delivers.
* **Late cancel** (finding 3). `turn_drive` polls the token right after `d.prompt` returns and skips `turn_complete` when cancelled, so a held tail and queued events are never flushed to a cancelled sink. A false sink during the flush latches via the flag alone (no extra poll). `host_emit` now polls before every emission, so nothing more reaches the sink once the token trips, even within one burst of queued entries. A failed turn still delivers already released text and queued events unless cancelled.
* **Findings 4 to 6.** `CATALOG` is file private. `Channel`, `channel_of` and `LOCAL_WAIT_SLICE_MS` are gone or file private. Image metadata uses `is_blank`. `turn_local_wait`, the whitespace image check and fatal precedence over cancel have tests. `tests.md` has the corrected `odin check` command.
* **Preserved.** `machine.odin` (including the retry and `unknown_outcome` rules), `retry.odin`, `agent.qnt` and `replay/main.odin` are unchanged, and so is the poll sequence for turns without emissions, so the poll-indexed tests keep their counts. Poll counts for turns that deliver events grow by one per host emission.
* **Proofs.** `proofs/Agent.lean` gained arithmetic over the counters: guard invariants, readiness monotonicity, the empty-tail fast path, flush readiness, exact range partition and loop progress. They do not prove secret non-disclosure; that rests on `stream_order_test.odin` and the archived rows. The Quint model and replay do not cover text, so they are unaffected.
* **Tests.** `stream_order_test.odin` adds seeded partition/interleave properties judged by an independent oracle (exact per-channel text, exact answer, no secret in any event, warnings and usage in order), an arrival-order property that maps every output byte back to its driver event, snapshot rebuild, sink-false and token-trip cancellation sweeps, a late-token flush check, a blocked-queue allocation sweep, the default local wait, whitespace images and the fatal-over-cancel precedence. `tests/stream_order.tsv` archives 16 minimized scripts (one line each) that the test replays through `run_turn`; add a row when a property fails, using the script text it prints.

## Files

| File | Purpose |
|---|---|
| `types.odin` | The frozen public declarations, verbatim from design.md. |
| `catalog.odin` | 14-vendor table, `vendor_all/info/parse_vendor`, pricing keys, `default_config`, `effective_api_key_env`, `dup_string/free_string`. |
| `retry.odin` | `clamp_retry`, `next_delay`, `retry_delay`, `remaining_attempts`. |
| `machine.odin` | Transport-independent `Machine`: phases, verdict, every transition as a checked procedure, `machine_safe`. Used by `run_turn`, `agent.qnt` and replay. |
| `redact.odin` | Checked growth `Buf`, secret selection, scrubber, per-channel stream `Guard`, `sanitize_error`, `describe_config`. |
| `session.odin` | `run_turn`, `free_outcome`, `validate_request`, stream ordering and cleanup. |
| `scripted.odin` | Offline `scripted_driver` with a virtual clock. |
| `*_test.odin` | Odin tests (catalog differential, retry/machine, redaction, session, allocation, stream order). |
| `tests/stream_order.tsv` | Archived minimized stream-order scripts replayed by `test_archived_stream_order_regressions`. |
| `proofs/Agent.lean` | Retry arithmetic theorems and boundary vectors. |
| `agent.qnt` | Quint model, independent `safe`, six fixed runs. |
| `replay/main.odin` | Typed replay of ITF traces on the production `Machine`, plus end-to-end `run_turn` scenarios. |

## Decisions beyond design.md

* **Machine split.** `run_turn` owns I/O and memory; every state change goes through the `machine_*` procedures. Illegal calls only bump `faults`, which tests and replay require to be 0.
* **Order of early checks.** Pre-cancel is tested before validation (design table order), so a cancelled turn with a bad config still reports `Cancelled` with zero calls.
* **Cancellation latch.** The core hands drivers its own `Cancel` and `Event_Sink`. The token reports true once the host token, a false sink return, or a false `wait` fired. A false emit is rejected thereafter even if a driver ignores it. Emits outside a prompt are rejected.
* **Verdict precedence.** In `machine_prompt_done`: fatal (allocation) > cancelled > success > retry > failure. A cancelled turn returns `Cancelled` with no message and a zero result. Open failure while cancelled also reports `Cancelled`.
* **Retry delay.** The delay for retry k is a pure function of k (`retry_delay`), identical to the model's cursor and to `delay` in Lean. A zero delay skips the wait call but still polls cancellation.
* **Stream protection.**
  * Secrets are collected from `env` and `extra_env` per design (effective API variable any length; `extra_env` any length; `env` values of at least 8 bytes with KEY/TOKEN/SECRET/PASSWORD in the upper-cased name). Empty values are ignored.
  * Overlapping and adjacent matches merge into one `[redacted]` run. The hold point is the earliest suffix that is a proper prefix of a secret, extended back to the start of any complete match it touches.
  * A snapshot clears the pending tail and holds its own suffix. Hosts rebuild the answer as: snapshot replaces, deltas append, final flush appends.
  * Delivery order across channels: see "Round 2: stream queue" below. A held tail with a never-completing prefix keeps later events queued until flush (success) or discard (failure). Queue growth is bounded by what the driver emits.
  * Streamed chunks that are each a full secret get one marker each, while the whole-answer scrub merges adjacent matches into one marker. Both forms are safe; the final result is what Bukko should store.
  * Blank means ASCII whitespace only (space, tab, CR, LF, VT, FF).
* **Final text.** A nonblank `result_text` wins unchanged (then scrubbed); otherwise the raw accumulated answer; both scrubbed as a whole. The accumulated answer and the last usage event are recorded when the event arrives, not when it is delivered, so a held tail cannot truncate or blank them.
* **Close warning.** Sent once when close fails, with the scrubbed close message or the fixed text `session close failed`, only while the sink is still accepting and cancellation has not fired.
* **Errors from the core.** Messages are fixed strings: version, vendor, tools, permissions, web search, environment, input, hooks. Request values are never echoed. Driver errors keep kind, code, `unknown_outcome` and `retryable` and get a scrubbed message. Allocation failure while copying an error yields a message-free `OutOfMemory`.
* **Policy enforcement.** `Tool_Policy` other than `NoTools`, `Permission_Mode.Ask` and `web_search` fail with `UnsupportedCapability` before open. The config has no MCP registration field, so none can be granted.
* **Ownership.** Strings in an `Outcome` are copies in the caller's allocator; `free_outcome` releases them and zeroes the struct. The turn's scratch arena (`mem.Dynamic_Arena` over `a`) is destroyed after the outcome is built. Text buffers use `a` directly so superseded blocks are freed; buffers holding raw driver text are wiped before release.
* **Extra public helpers** (not part of the frozen surface): `vendor_valid`, `effective_api_key_env`, `dup_string`, `free_string`, `is_blank`, `validate_request`, `describe_config`, the `Machine` API, `retry_delay`/`next_delay`/`remaining_attempts`, the redaction primitives.
* `describe_config` is the only config formatter; it prints env names with `[REDACTED]` and counts for arguments. Do not use `%v` on a `Session_Config`.

## Proof and model scope

* `Agent.lean`: naturals only. Clamp bounds and equations, idempotence, capped doubling, 120000 intermediate bound, every delay at most 60000, decreasing attempt budget with the exhausted case, total wait at most 540000, and ten clamp vectors plus six delay vectors shared with `retry_test.odin`. No `sorry`, `admit` or axioms are intended; run the axiom audit (`#print axioms` lines are included). The theorems say nothing about the Odin code beyond the shared vectors.
* `agent.qnt`: the ownership, attempt, retry, cancellation and close protocol only; no text, secrets or allocation. The `g_*` variables are tripwires that `safe` requires to stay false; they are weak by construction. The strong content is the numeric and phase conjuncts in `safe` and the asserts of the six runs. `*_runTest` aliases exist because `quint test` matches `.*Test$` by default.
* Replay compares phase, verdict, flags, all counters, policy and next wait, and the schedule cursor (via production `retry_delay`) after every step including init. It never reads expected fields into state. Sampled coverage only.
* Scenario mode runs the six fixed scenarios through `run_turn` and compares kind, calls, attempts, host events and virtual elapsed time with the values the Quint runs assert.

## Not covered here

Provider transports, executable and credential lookup, Bukko integration, model discovery, tool execution and interactive permissions remain with other packages. No test reads the network, environment, home directory or any file except `tests/vendors.tsv`.

## Where a first compile is most likely to fail

1. `quint-odin` API shapes in `replay/main.odin` (`or_return` on `Decode_Error`, `check_field` argument types) were copied from `examples/counter_declarative` and `driver_test.odin`, not compiled.
2. `mem.dynamic_arena_init/allocator/destroy` and `mem.Allocator_Mode` member names in `helpers_test.odin`.
3. Odin parsing of the constant slice-of-slice literal in `test_no_retry_for_permanent_unknown_or_after_events`.
4. Lean tactics: `agent_arith` falls back from `omega` to `Nat.min_def` splitting; `clamp_idempotent` relies on `simp`; `delay_succ_le` relies on `rfl` for the structural equation.
5. Quint: `run x = y` aliases, `.then(all { assert(...), action })`, and the `val` blocks inside actions.
6. Timing in the cancellation tests depends on the exact poll sequence in `run_turn` (before open, after open, before each prompt, after each prompt, inside waits). The comments in each test list the sequence; a change to polling order needs those counts updated.
