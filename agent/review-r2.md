# Package `agent` Independent Review — Round 2

**Verdict: CHANGES REQUESTED**

Scope: `agent/` only, reviewed against `agent/review.md` (Round 1 findings 1–6), `agent/design.md` (protocol 1.0), Noko `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`, Bukko `de61b845`, `tests/vendors.tsv`, and coordinator fixes in `agent/retry.odin`, `agent/machine.odin`, and `agent/session.odin`. No source code was edited.

All six Round 1 findings are resolved in the Odin implementation and tests: the new arrival-fed per-channel guard + ordered `Slot` queue design (`agent/session.odin`, `agent/redact.odin`) passes `odin check -vet`, all 63/63 native tests (`51` original + `12` new) in both debug and speed modes with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, the consumer catalog and stream suites (`tests/consumer`, `tests/stream`), and all Quint and replay checks with zero leaks and zero bad frees.

However, independent execution caught **one blocking proof-gate failure** in `agent/proofs/Agent.lean`: `.raven/raven lean prove agent/proofs/Agent.lean` exits `1` (which breaks `mise run verify:saturation` and `mise run test`).

---

## Round 1 Finding Disposition

| # | Round 1 Finding | Status | Verification |
|---|---|---|---|
| 1 | [High] Split-secret leak & out-of-order text corruption | **Resolved** | `turn_accept_stream` feeds each channel's `Guard` immediately in arrival order; single ordered queue (`Anchor`/`Fragment`/`Event`) with per-channel raw-byte `mark`; `turn_release` + `straddle_end` keep secrets intact and preserve cross-channel order. Verified by 16 archived scripts (`agent/tests/stream_order.tsv`), 4000-trial partition/interleave and 4000-trial arrival-order tests, 1500-trial snapshot test, 200-step blocked-queue OOM sweep, and 44 consumer stream partitions (`tests/stream`). |
| 2 | [High] Queued `TextDelta`/`ResponseSnapshot` omitted from `result_text` or false `EmptyResponse` | **Resolved** | `t.answer` and `t.last_usage` are updated on arrival in `turn_accept_stream` (`session.odin:296-306`) and `turn_accept` (`session.odin:335-336`). Verified by `answer_held_think_blank_final`, `answer_interleaved_truncation`, `answer_snapshot_while_held`, and exact `result_text` checks in seeded properties. |
| 3 | [Medium] Late cancellation before `Finish` flushes held tails / queued events | **Resolved** | `turn_drive` polls `turn_sync_cancel(t)` immediately after `d.prompt` returns (`session.odin:594`) and skips `turn_complete` when `t.cancelled` (`session.odin:607`); `host_emit` polls `turn_poll(t)` before every emission (`session.odin:132`). Verified by `late_cancel_held_tail`, `late_cancel_queued_warning`, 1500-trial false-sink and sink-trip tests, 1000-trial late-token flush test, and `tests/stream` `check_late_cancel`. |
| 4 | [Low] `CATALOG` exported as mutable global | **Resolved** | `CATALOG` is `@(private = "file")` (`agent/catalog.odin:7`). |
| 5 | [Low] Missing test coverage for `turn_local_wait` (`driver.wait == nil`) | **Resolved** | Covered by `test_default_local_wait_sleeps_then_retries` and `test_default_local_wait_is_cancelled_between_slices` (`agent/stream_order_test.odin:831-884`). |
| 6 | [Low] Minor docs, whitespace image check, fatal precedence, visibility | **Resolved** | `tests.md:25` fixed `odin check` command; `validate_request` (`session.odin:443`) uses `is_blank` on image metadata (`test_whitespace_only_image_metadata_is_rejected`); `test_fatal_failure_takes_precedence_over_cancellation` added; internal queue/channel symbols and `LOCAL_WAIT_SLICE_MS` are `@(private = "file")`. |

---

## Actionable Findings

### 1. [High / Blocking] `.raven/raven lean prove agent/proofs/Agent.lean` fails (exit `1`) on unused variable `h`, and two discard/flush theorems are vacuous

* **Where:** `agent/proofs/Agent.lean:209` (`guard_discard_empty`) and `agent/proofs/Agent.lean:226-227` (`flush_readies_all`).
* **Observed failure (`.raven/review-r2/lean-agent.log`, exit `1`):**
  ```text
  agent/proofs/Agent.lean:226:49: error: Variable name `h` is not explicitly referenced.
  ```
  Because `.raven/raven lean prove` is invoked by `mise run verify:saturation` and `mise run test` (`mise.toml:51`), this blocks the test suite.
* **Root cause:**
  1. `flush_readies_all` takes `(recorded : mark ≤ fed)` as a hypothesis and states `mark ≤ fed` directly as its conclusion, leaving `base` and `h : base ≤ fed` unused.
  2. `guard_discard_empty` states `fed - fed = 0 ∧ base ≤ fed` (trivially `0 = 0` and its own hypothesis `h`), instead of modeling `guard_discard`'s actual state update `g.base += g.pending.n` (`agent/redact.odin:401`), i.e., `base' = base + (fed - base)`.
* **Fix:**
  Restate both theorems in terms of the actual post-discard/post-flush `base' = base + (fed - base)` so that `h : base ≤ fed` is genuinely required by `omega` and the theorems correspond directly to `agent/redact.odin:400-403`:
  ```lean
  theorem guard_discard_empty (base fed : Nat) (h : base ≤ fed) :
      base + (fed - base) = fed ∧ fed - (base + (fed - base)) = 0 := by omega

  theorem flush_readies_all (base fed mark : Nat) (h : base ≤ fed) (recorded : mark ≤ fed) :
      mark ≤ base + (fed - base) := by omega
  ```
  Then re-run `.raven/raven lean prove agent/proofs/Agent.lean` and verify exit `0` with only standard axioms (`propext`, `Classical.choice`, `Quot.sound`).

---

### 2. [Low] Minor cleanup and test-coverage observations (non-blocking)

* **Unused legacy guard helpers in `agent/redact.odin`:** `guard_holding`, `guard_push`, `guard_replace`, and `guard_flush` (`agent/redact.odin:374, 406, 421, 426`) have no callers anywhere in `agent/` (neither production code nor tests) after `session.odin` switched to `guard_feed` / `guard_safe_len` / `guard_commit` / `guard_discard`. Keep only if intentionally retained as internal utilities, or remove to reduce dead surface.
* **Multi-secret overlapping stream-order fuzzing:** `agent/stream_order_test.odin` exercises a single non-self-overlapping secret (`sk-abcdef123456`). Code inspection of `hold_start`, `covered_run_start`, `straddle_end`, and `turn_release` confirms overlapping multi-secret runs (e.g., `"abcdef"` + `"defghi"`) and length-1 secrets work without splitting or leaking, and single-channel overlaps are tested in `redact_test.odin`; adding an interleaved multi-secret case to `stream_order_test.odin` / `tests/stream_order.tsv` would lock down that interaction as well.
* **Stale Round 1 limitations in `agent/tests.md`:** `agent/tests.md:115` and `118` still claim `turn_local_wait` has no test and `agent/tests/` was not created, contradicting the Round 2 section in the same file.

---

## Independent Verification Evidence

All commands were executed in the foreground from the repository root with complete logs saved under `.raven/review-r2/`.

| Check | Command | Exit | Bounds / Seed / Backend | Log Path |
|---|---|---:|---|---|
| `odin check` | `odin check agent -vet -no-entry-point` | `0` | `-vet`, dev-2026-12 | `.raven/review-r2/odin-check.log` |
| `odin test` (debug) | `odin test agent -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/review-r2/agent-debug` | `0` | 63/63 passed (51 + 12), 0 mem issues, seed `221048470839279` | `.raven/review-r2/odin-test-debug.log` |
| `odin test` (speed) | `odin test agent -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/review-r2/agent-speed` | `0` | 63/63 passed (51 + 12), 0 mem issues, seed `221055334139587` | `.raven/review-r2/odin-test-speed.log` |
| Consumer catalog diff | `odin build tests/consumer -vet -o:none -out:.raven/review-r2/catalog-none && .raven/review-r2/catalog-none > .raven/review-r2/catalog-none.tsv && diff -u tests/vendors.tsv .raven/review-r2/catalog-none.tsv` | `0` | 14/14 rows exact match | `.raven/review-r2/consumer-build-none.log`, `.raven/review-r2/consumer-diff.log` |
| Consumer stream (`none`) | `odin build tests/stream -vet -o:none -out:.raven/review-r2/stream-none && .raven/review-r2/stream-none` | `0` | 44 partitions (0 mismatches, 0 unmasked) + order + late cancel | `.raven/review-r2/stream-build-none.log`, `.raven/review-r2/stream-run-none.log` |
| Consumer stream (`speed`) | `odin build tests/stream -vet -o:speed -out:.raven/review-r2/stream-speed && .raven/review-r2/stream-speed` | `0` | 44 partitions (0 mismatches, 0 unmasked) + order + late cancel | `.raven/review-r2/stream-build-speed.log`, `.raven/review-r2/stream-run-speed.log` |
| Lean `Saturation.lean` | `.raven/raven lean prove agent/proofs/Saturation.lean` | `0` | 10 decls, 9 theorems; axioms: `propext`, `Classical.choice`, `Quot.sound` | `.raven/review-r2/lean-saturation.log` |
| Lean `Agent.lean` | `.raven/raven lean prove agent/proofs/Agent.lean` | **`1`** | **Failed:** `Agent.lean:226:49` unused variable `h` (Finding 1) | `.raven/review-r2/lean-agent.log` |
| Quint check | `.raven/raven quint check agent/agent.qnt` | `0` | Quint 0.35.0 | `.raven/review-r2/quint-check.log` |
| Quint fixed runs (`_run$`) | `quint test agent/agent.qnt --match '_run$' --backend typescript --seed=12345` | `0` | 6/6 passed, backend `typescript`, seed `12345` | `.raven/review-r2/quint-test-runs.log` |
| Quint default tests | `quint test agent/agent.qnt --backend typescript --seed=12345` | `0` | 6/6 passed (`*_runTest`), backend `typescript`, seed `12345` | `.raven/review-r2/quint-test-default.log` |
| Quint invariant run | `quint run agent/agent.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `0` | 1000 samples, max 60 steps, backend `typescript`, seed `12345` (`0x3039`) | `.raven/review-r2/quint-run.log` |
| Replay build | `odin build agent/replay -out:.raven/review-r2/agent-replay` | `0` | Odin dev-2026-12 | `.raven/review-r2/odin-build-replay.log` |
| Replay end-to-end scenarios | `.raven/review-r2/agent-replay --scenarios` | `0` | 6/6 scenarios passed through `run_turn` | `.raven/review-r2/replay-scenarios.log` |
| Replay 100 ITF traces | `RAVEN_RUNNER=agent/replay .raven/raven quint test agent/agent.qnt safe 100 60 12345` | `0` | 100 traces, max 60 steps, seed `12345`, `leaks=0 bad_frees=0` | `.raven/review-r2/raven-quint-replay.log` |

---

## Independent Audit Summary

* **Stream queue & redaction (`session.odin`, `redact.odin`):**
  * Feeding guards immediately on arrival (`turn_accept_stream`) guarantees split secrets across arbitrary interleaved `Warning`/`Usage`/`PermissionDenied` or opposite-channel events are assembled contiguously and never prematurely flushed.
  * `turn_release` splits `[0, h)` at the earliest non-fragment slot with `s.mark[c] > g.base + pos`, extends interior cuts via `straddle_end(&t.secrets, data, end)` (bounded by `len(data) == h`, strictly advancing on each extension), and always makes progress (`pos < end <= h`).
  * `ResponseSnapshot` discards the prior text tail (`guard_discard` sets `base = fed`), clears and replaces `t.answer` immediately, and passes `force_first = true` so even an all-prefix snapshot emits `ResponseSnapshot("")` in arrival order ahead of subsequent deltas.
  * `turn_abandon` discards unresolved tails on failure while delivering already-released fragments and queued non-stream events in order unless `t.cancelled || t.oom`.
* **Cancellation & coordinator fixes preserved:**
  * `retry.odin` (`next_delay` overflow-safe subtraction, `retry_delay` saturation early-exit), `machine.odin` (`machine_safe` waits bound), `session.odin:674` (`unknown_outcome` preserved on `.Cancelled`), and `session.odin:132` (unconditional `turn_poll(t)` before every `host_emit`) are intact.
  * `turn_drive` polls `turn_sync_cancel(t)` after `d.prompt` returns and skips `turn_complete` when cancelled; a false sink or external cancellation during `turn_flush` latches `t.cancelled`, stops all subsequent host emissions, propagates `machine_cancel(m)`, and leaves a zero `Turn_Result`.
* **Frozen API, ownership & wiping:**
  * `types.odin`, `machine.odin`, `retry.odin`, `scripted.odin`, `agent.qnt`, and `replay/main.odin` are unchanged from Round 1; frozen public declarations match `design.md` verbatim.
  * `release_owned` wipes queued strings with `volatile_store` before freeing; `turn_pump` releases delivered slots before `remove_range`; `turn_abandon` and `turn_teardown` release all remaining slots and buffers with zero leaks/bad frees across debug, speed, and the 200-step blocked-queue allocation sweep.
* **Proof & model scope:**
  * `Saturation.lean` passes with standard axioms. `Agent.lean` fails `.raven/raven lean prove` on line 226 (Finding 1); its theorems cover natural-number arithmetic over retry policy and guard/queue counters only (not Odin compilation, memory safety, or secret non-disclosure, which rest on the test suites).
  * Quint and replay remain sampled (1000 invariant traces, 100 replayed ITF traces, 6 fixed scenarios) and cover session lifecycle/retry/cancellation/close rather than stream text.
