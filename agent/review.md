# Package `agent` Independent Review

**Verdict: CHANGES REQUESTED**

Scope: `agent/` only, reviewed against Noko `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7` (`core/{vendor,types,mod,secret,error}.rs`, `executor.rs`), Bukko `de61b845` (`src/ai/{noko_adapter,context,mod}.rs`), `tests/vendors.tsv`, and `agent/design.md` (protocol 1.0). No source code was edited.

The catalog, frozen public API, retry arithmetic, Lean proofs, Quint state machine, replay harness, and memory ownership are strong and pass every executable check run in this review. However, independent inspection of `agent/session.odin` uncovered **three concrete functional/security bugs** in cross-channel stream queuing, completion ordering, and late-cancellation flushing that violate `design.md` invariants and are not covered by the current tests.

---

## Actionable Findings

### 1. [High] Split-secret leak and out-of-order text corruption in `turn_accept` / `turn_drain` / `turn_flush`

* **Where:** `agent/session.odin:136-144` (`turn_blocker`), `201-239` (`turn_drain`, `turn_accept`), `265-290` (`turn_flush`).
* **Violated invariants (`agent/design.md`):**
  * *"Protect split secrets in consecutive text and thinking chunks, separately per channel. Hold possible matching suffixes until resolved, emit safe prefixes promptly, and preserve delivery order across channels."* (lines 174)
  * *"Event delivery is ordered and synchronous."* (line 159)
* **Defect A — Full secret leak on `turn_flush`:**
  Suppose secret `S = "sk-abcdef123456"` and the driver emits:
  1. `TextDelta("sk-abc")` -> held in `text_guard` (`blk == .Text`).
  2. `ThinkingDelta("sk-abc")` -> queued (`channel != .Text`).
  3. `Warning("w")` (or `Usage` / `PermissionDenied`) -> queued.
  4. `ThinkingDelta("def123456")` -> queued.
  5. `Finish({result_text = "ok"})` -> `turn_flush`:
     * Iteration 1 flushes `text_guard` (`"sk-abc"`), then `turn_drain` pops `ThinkingDelta("sk-abc")` (now `think_guard` holds `"sk-abc"`, `blk == .Think`) and **stops** at `t.queue[0] == Warning("w")`.
     * Iteration 2 sees `blk == .Think` and calls `guard_flush(&t.think_guard)` **while `ThinkingDelta("def123456")` is still waiting in `t.queue`**. Because `"sk-abc"` alone is not a complete match, `host_emit` emits `ThinkingDelta("sk-abc")` in the clear; then `turn_drain` pops `Warning("w")` and `ThinkingDelta("def123456")`, emitting `"def123456"` in the clear.
     * The host receives `"sk-abc"` + `"def123456"` = verbatim **`"sk-abcdef123456"`**.
  The symmetric sequence (`ThinkingDelta("sk-abc")`, `TextDelta("sk-abc")`, `Warning("w")`, `TextDelta("def123456")`, `Finish`) leaks the full secret on the streamed `TextDelta` channel (and likewise for `ResponseSnapshot("see sk-abc")` followed by `Warning("w")` and `TextDelta("def123456")`).
* **Defect B — Mid-stream out-of-order corruption (and secret leak) in `turn_accept`:**
  Suppose any secret starts with `"s"` (e.g., `"sk-abcdef123456"`) and the driver emits:
  1. `ThinkingDelta("s")` -> `think_guard` holds `"s"` (`blk == .Think`).
  2. `TextDelta("s")` -> queued.
  3. `Warning("w")` -> queued.
  4. `TextDelta("1")` -> queued.
  5. `ThinkingDelta("o")` -> resolves `think_guard` (`"so"`), calls `turn_drain`, which pops `TextDelta("s")` (`text_guard` now holds `"s"`, `blk == .Text`, `t.answer == "s"`) and stops at `Warning("w")`. Now `t.queue == [Warning("w"), TextDelta("1")]`.
  6. `TextDelta("2")` -> `turn_accept` sees `blk == .Text && channel_of(.TextDelta) == .Text`, **bypasses `t.queue`**, and feeds `"2"` directly into `t.answer` and `text_guard` ahead of the queued `TextDelta("1")`.
  7. `text_guard` resolves `"s2"`, then `turn_drain` pops `Warning("w")` and `TextDelta("1")`.
  8. Both the host stream and `out.result.result_text` become **`"s21"` instead of `"s12"`**.
* **Fix:**
  Decouple per-channel guard processing from cross-channel delivery ordering, or ensure that:
  1. Incoming events for a channel never bypass already-queued events of the same channel in `t.queue`.
  2. `guard_flush` is never called for channel `C` while `t.queue` still contains unprocessed events belonging to channel `C`.
  The cleanest model is to feed each channel's `Guard` immediately in arrival order (so split secrets across any interleaved `Warning`/`Usage`/`PermissionDenied` or opposite-channel events are always detected and per-channel order is never broken) while placing resolved/placeholder delivery slots in a single ordered output queue.
  Add regression tests for both Defect A (both channel directions + snapshot) and Defect B.

---

### 2. [High] Queued `TextDelta` / `ResponseSnapshot` omitted from `out.result.result_text` or causes false `EmptyResponse`

* **Where:** `agent/session.odin:399-438` (`turn_complete`).
* **Violated invariants (`agent/design.md`):**
  * *"Append TextDelta, replace the entire answer on ResponseSnapshot ... A nonblank final result wins unchanged. Otherwise use accumulated text, returning EmptyResponse if that too is blank."* (line 159)
* **Root cause:**
  `t.answer` is only updated inside `turn_process` (`session.odin:157, 168-169`). Whenever `think_guard` is holding a possible secret prefix (`blk == .Think`), subsequent `TextDelta` and `ResponseSnapshot` events are stored in `t.queue` without updating `t.answer`.
  In `turn_complete`:
  * Lines `400-407` read `buf_string(&t.answer)` and reject blank answers with `.EmptyResponse` **before** calling `turn_flush(t)` at line `418`.
  * Comment on line `417` notes this dependency for `usage`, but missed that `t.answer` has the exact same dependency.
* **Concrete failure scenarios** (secret `"sk-abcdef123456"`):
  1. `ThinkingDelta("sk-abc")`, `TextDelta("hello")`, `Finish({})`: `t.answer` is still `""` at line 402 -> returns **`.EmptyResponse`** even though `"hello"` was emitted.
  2. `TextDelta("hello ")`, `ThinkingDelta("sk-abc")`, `TextDelta("world")`, `Finish({})`: `t.answer` is `"hello "` at line 402 -> host receives `"hello world"` during `turn_flush`, while `out.result.result_text` is silently truncated to **`"hello "`**.
  3. `TextDelta("old")`, `ThinkingDelta("sk-abc")`, `ResponseSnapshot("new")`, `Finish({})`: `out.result.result_text` returns **`"old"`** instead of **`"new"`**.
* **Fix:**
  Accumulate raw `t.answer` in `turn_accept` (in arrival order, before queuing) rather than `turn_process`. Because `t.answer` is internal and always scrubbed as a whole in `turn_complete`, updating it on arrival keeps `t.answer` exact and complete even before `turn_flush`, while still allowing `turn_complete` to detect `EmptyResponse` before flushing guards (so unresolved tails remain discarded on `EmptyResponse`).
  Add regression tests for all three cases above.

---

### 3. [Medium] Late cancellation before `Finish` flushes unresolved tails and queued events to host sink

* **Where:** `agent/session.odin:514-525` (`turn_drive`), `418` (`turn_complete`), `121-133` (`host_emit`).
* **Violated invariants (`agent/design.md`):**
  * *"Poll before and after open, at each event, around waits and before committing prompt completion."* (line 157)
  * *"Flush safe residual text on success and discard unresolved tails on failure."* (line 174)
  * *"Cancellation ... just before success -> No later output or retries ... No successful partial reply."* (line 186)
* **Root cause:**
  After `d.prompt` returns `perr.kind == .None`, `turn_drive` calls `turn_complete(t, result)` at line `515` **before** calling `turn_sync_cancel(t)` at line `524`. Inside `turn_complete`, `turn_flush(t)` calls `host_emit`, which checks only the cached `t.cancelled` flag without polling `t.host_cancel`.
  If the caller's cancellation token tripped after the last `core_emit` and before `d.prompt` returned (for example, right before `Finish` while `text_guard` holds `"sk-ab"` or events sit in `t.queue`), `turn_flush` emits the unresolved tail and queued events to the host sink, and then line `524` immediately cancels the turn.
* **Fix:**
  Call `turn_sync_cancel(t)` immediately after `d.prompt` returns (before the `turn_complete` branch), and skip `turn_complete` when `t.cancelled` is true (keep a second `turn_sync_cancel(t)` after `turn_complete` to propagate a `false` sink return during `turn_flush` to the machine).
  Note: update the poll-indexed cancellation test counts if the poll sequence changes, and add a regression test with a held tail (`"sk-ab"`) + late cancel asserting zero events delivered and `out.err.kind == .Cancelled`.

---

### 4. [Low] `CATALOG` is exported as a mutable global variable

* **Where:** `agent/catalog.odin:7`.
* **Issue:** `CATALOG := [Vendor]Vendor_Info { ... }` is package-exported and mutable. Any consumer importing `agent` can overwrite `agent.CATALOG` entries at runtime. `design.md:171` states *"Catalog literals are static."*
* **Fix:** Mark `CATALOG` `@(private = "file")` (and/or `@(rodata)`).

---

### 5. [Low] Missing test coverage for `turn_local_wait` (nil `driver.wait`)

* **Where:** `agent/session.odin:371-382`; noted in `agent/tests.md:87`.
* **Issue:** The default cancellable local sleep path (`driver.wait == nil`, `design.md:165`) has zero test coverage.
* **Fix:** Add a fast unit test (e.g., 15–20 ms initial delay with `driver.wait = nil`) verifying both normal retry completion and early cancellation across a sleep slice.

---

### 6. [Low] Minor documentation and verification-model gaps

* **`agent/tests.md:25` broken command:** `odin check agent -vet -no-entry-point -out:.raven/agent-check` exits `1` because `odin check` does not accept `-out:`. Correct command is `odin check agent -vet -no-entry-point`.
* **Quint/replay `fatal` (OOM) precedence:** `agent/machine.odin:178-182` gives `r.fatal` precedence over `m.cancelled`, which is not modeled in `agent/agent.qnt:247` (`prompt_done` has no `fatal` flag) or `agent/replay/main.odin:164-169`. That matches the documented scope (`agent.qnt:5`: allocation not modeled), though adding a unit test in `retry_test.odin` specifically checking `fatal && cancelled -> Decision.Failed` would lock down the precedence.
* **Whitespace-only image metadata:** `agent/session.odin:354-358` checks `len(img.mime_type) == 0 || (len(img.data_base64) == 0 && len(img.local_path) == 0)` rather than `is_blank`, so whitespace-only MIME/path/base64 passes validation. Consider `is_blank` if whitespace-only strings should be rejected like `input.prompt`.
* **Internal symbols exported from `session.odin`:** `Channel`, `channel_of`, and `LOCAL_WAIT_SLICE_MS` (`session.odin:8, 75, 367`) are not part of the public contract and can be `@(private = "file")`.

---

## Independent Verification Evidence

All commands were run in the foreground from the repository root with complete logs saved under `.raven/review/`.

| Check | Command | Exit | Bounds / Seed / Backend | Log Path |
|---|---|---:|---|---|
| `odin check` (from `tests.md`) | `odin check agent -vet -no-entry-point -out:.raven/review/agent-check` | `1` | Rejected `-out:` flag (see Finding 6) | `.raven/review/odin-check.log` |
| `odin check` (fixed) | `odin check agent -vet -no-entry-point` | `0` | `-vet`, dev-2026-12 | `.raven/review/odin-check-no-out.log` |
| `odin test` (debug) | `odin test agent -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/review/agent-debug` | `0` | 51/51 passed, 0 mem issues, seed `219613540104347` | `.raven/review/odin-test-debug.log` |
| `odin test` (speed) | `odin test agent -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/review/agent-speed` | `0` | 51/51 passed, 0 mem issues, seed `219676633544821` | `.raven/review/odin-test-speed.log` |
| Consumer differential | `odin build tests/consumer -vet -o:none -out:.raven/review/catalog-none && .raven/review/catalog-none > .raven/review/catalog-none.tsv && diff -u tests/vendors.tsv .raven/review/catalog-none.tsv` | `0` | 14/14 rows exact match | `.raven/review/consumer-build-none.log`, `.raven/review/consumer-diff.log` |
| Lean `Saturation.lean` | `.raven/raven lean prove agent/proofs/Saturation.lean` | `0` | 10 decls, 9 theorems; axioms: `propext`, `Classical.choice`, `Quot.sound` | `.raven/review/lean-saturation.log` |
| Lean `Agent.lean` | `.raven/raven lean prove agent/proofs/Agent.lean` | `0` | 82 decls, 49 theorems; axioms: `propext`, `Classical.choice`, `Quot.sound` (no `sorry`/`admit`) | `.raven/review/lean-agent.log` |
| Quint typecheck/check | `.raven/raven quint check agent/agent.qnt` | `0` | Quint 0.35.0 | `.raven/review/quint-check.log` |
| Quint fixed runs (`_run$`) | `quint test agent/agent.qnt --match '_run$' --backend typescript --seed=12345` | `0` | 6/6 passed, backend `typescript`, seed `12345` | `.raven/review/quint-test-runs.log` |
| Quint default tests | `quint test agent/agent.qnt --backend typescript --seed=12345` | `0` | 6/6 passed (`*_runTest`), backend `typescript`, seed `12345` | `.raven/review/quint-test-default.log` |
| Quint invariant run | `quint run agent/agent.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `0` | 1000 samples, max 60 steps, 45 initial states (`5×3×3`), backend `typescript`, seed `12345` (`0x3039`) | `.raven/review/quint-run.log` |
| Replay build (`-vet`) | `odin build agent/replay -vet -out:.raven/review/agent-replay` | `1` | Errors only in `vendor/raven/quint-odin` (`replay.odin`, `contract.odin`, `itf.odin`), none in `agent/replay` | `.raven/review/odin-build-replay.log` |
| Replay build | `odin build agent/replay -out:.raven/review/agent-replay` | `0` | Odin dev-2026-12 | `.raven/review/odin-build-replay-novet.log` |
| Replay end-to-end scenarios | `.raven/review/agent-replay --scenarios` | `0` | 6/6 scenarios passed through `run_turn`, 0 leaks, 0 bad frees | `.raven/review/replay-scenarios.log` |
| Replay 100 ITF traces | `RAVEN_RUNNER=agent/replay .raven/raven quint test agent/agent.qnt safe 100 60 12345` | `0` | 100 traces, max 60 steps, seed `12345`, `leaks=0 bad_frees=0` | `.raven/review/raven-quint-replay.log` |
| Replay negative mutation | Clean ITF + mutated `states[-1].opens += 1` via `.raven/review/agent-replay` | `0` / `1` | Clean passed; mutated failed with `STATE_MISMATCH` (`field opens: expected 1 actual 0`) | `.raven/review/replay-clean.log`, `.raven/review/replay-mutated.log` |

---

## Independent Audit Summary

### Functional Parity (Noko + Bukko + `design.md`)
* **Frozen declarations (`types.odin`, `catalog.odin`, `retry.odin`, `session.odin`, `scripted.odin`):** All types, enum orders, constants, callback signatures, and procedure signatures match the frozen declaration block in `agent/design.md:8-108` verbatim.
* **Catalog (`catalog.odin`):** All 14 vendors match Noko `core/vendor.rs` (`Vendor::ALL` order, IDs, default executables, default API key env names, all 5 boolean flags, exact byte parser, invalid enum guard, and `pricing_lookup_keys` with Antigravity `gemini/<model>` prefixing). Confirmed by diff against `tests/vendors.tsv`.
* **Defaults & policy (`catalog.odin`, `session.odin`):** `default_config` sets protocol `"1.0"`, retry `{2, 500, 4000}` (matching Bukko `noko_adapter.rs`), `.NoTools`, `.None` permissions, `web_search = false`, empty `vendor_session_id`, `session_reuse = false`. Non-`NoTools`, non-`None` permissions, `web_search = true`, bad version/vendor/effort, empty/duplicate env names, blank prompt with no images, and missing driver hooks are all rejected before `open` without echoing request values.
* **Retry & session lifecycle (`retry.odin`, `machine.odin`, `session.odin`, `scripted.odin`):** Retry eligibility (`Transport`, `retryable`, `!unknown_outcome`, `attempt_events == 0`, `!cancelled`, `attempts < max_attempts`), open rollback / nil-handle protocol error, single close on all acquired paths, separate sanitized `close_error` + close warning, and virtual-clock scripted driver match `design.md` — except for Findings 1–3 in `session.odin`.

### Proof & Model Correspondence
* **Lean (`agent/proofs/Agent.lean`, `agent/proofs/Saturation.lean`):**
  * `clampAttempts`, `clampInitial`, `clampMaximum`, `remaining` match `retry.odin` directly.
  * `Saturation.lean` (`nextDelay`, `safeSubtraction`, `doublingFits`, `saturates`, `fixedPoint`) bridges `retry.odin`'s exact overflow-safe subtraction branch (`previous >= maximum - min(previous, maximum)`) and loop early-exit to `Agent.lean`'s `next` and `delay` over `Nat`.
  * All 10 clamp vectors, 6 delay vectors, and 4 `next` vectors match `agent/retry_test.odin`.
  * Axiom audit confirms zero `sorry`/`admit` and only standard Lean axioms. Scope is arithmetic over naturals only (does not prove Odin compilation, memory safety, or session/stream behavior).
* **Quint & Replay (`agent/agent.qnt`, `agent/replay/main.odin`):**
  * `agent.qnt` accurately models `agent/machine.odin` (excluding `r.fatal`; see Finding 6), records `op` and all `in_*` inputs in every post-state, and defines `safe` over state variables.
  * `replay/main.odin` decodes `Action` and `Expected` separately with `require_exact_fields` over all 30 fields, invokes the real production `machine_*` and `retry_delay` procedures, never copies expected values into actual state, checks `faults == 0` and every modeled observable at init and each step, and fails deterministically on expected-counter mutation.
  * Coverage is sampled (1000 traces for invariant checking, 100 traces for replay, 6 fixed scenarios).

### Ownership, Memory Safety & Disclosure
* **Ownership & leaks:** `Outcome` strings are deep-copied into caller allocator `a`; `free_outcome` frees and zeroes the struct; `turn_teardown` wipes and frees `Buf`s (`answer`, `out`, guard pending buffers), wipes and frees queued strings, frees `Secrets`, and destroys the scratch `Dynamic_Arena`. Debug and speed test runs pass with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and an allocation-failure sweep (indices `0..399`).
* **Redaction & wiping:** `wipe_bytes` uses `intrinsics.volatile_store`. `secrets_collect` matches `design.md:173` rules (effective API key env any length, `extra_env` any length, `env` >= 8 bytes with case-insensitive `KEY`/`TOKEN`/`SECRET`/`PASSWORD`). `scrub_into` merges overlapping/adjacent ranges cleanly. `describe_config` prints `[REDACTED]` for env values and hides arguments, system prompt, and session IDs. Streamed cross-channel redaction is broken by Finding 1 and late-cancel flushing by Finding 3.
