# Provider Isolation Independent Review — Round 2

**Verdict: CHANGES REQUESTED**

Scope: Independent Round 2 verification of `process/`, `wire/`, `claude/`, `codex/`, and `tests/isolated/` against `AGENTS.md`, `ODIN-PACKAGES.md`, `.agents/skills/odin-package-design/SKILL.md`, `process/design.md`, `process/review.md` (Round 1), `process/implementation.md`, `process/tests.md`, `codex/review.md`, `claude/design.md`, `codex/design.md`, and `agent/session.odin` on Odin `dev-2026-12` (macOS arm64). No source code, tests, `mise.toml`, `process/review.md`, or existing driver design/review documents were modified; only `process/review-r2.md` was written.

## Executive Summary

Round 2 made substantial, well-structured progress and resolved almost all Round 1 defects cleanly—**all four packages compile cleanly under `-vet`**, **all Lean 4 proofs (`Stop.lean`, `Claude.lean`, `Codex.lean`) pass axiom audits with zero holes**, **all native/integration tests pass with zero leaks under both `-debug -o:none` and `-o:speed`**, and **11 of the 12 `mise run test` gates pass** (including `verify:stop-traces`, `verify:codex`, `verify:packages`, and the coordinator's expanded `test:isolated` gate covering consumer, fixture, replay, `-debug -o:none` + `-o:speed` `odin test`, and injected test-only negative import checks for both providers with the sibling absent).

Round 1 coordinator-verified results remain preserved as historical baselines (`process`: 28 tests, `wire`: 19, `claude`: 74, `codex`: 47; `Stop.lean`: 73 decls / 25 theorems; `stop.qnt`: 9 runs; `claude/driver.qnt`: 11 runs; `codex/driver.qnt`: 24 runs; `Stop` walk: 36 states). Measured Round 2 deltas:

* **Native & integration tests (all passing, 0 leaks, 0 bad frees):** `process` `28 -> 32` (`+4`), `wire` `19 -> 19` (`+0`), `claude` `74 -> 76` (`+2`), `codex` `47 -> 59` (`+12`), `agent` `63 -> 63` (`+0`).
* **Formal proofs & models:**
  * `process/proofs/Stop.lean`: `73 -> 80` decls, `25 -> 29` theorems (standard axioms only); `process/stop.qnt`: `9 -> 13` fixed runs; `process/stop_test.odin`: exhaustive depth-8 walk `36 -> 44` (`4 * (1 + 3 + 7)` — independently verified against the split `Reap_Ok`/`Reap_Fail`/`Release_Lost` transition graph).
  * `claude/proofs/Claude.lean`: `56 -> 108` decls, `33 -> 47` theorems (standard axioms only); `claude/driver.qnt`: `11 -> 14` fixed runs.
  * `codex/proofs/Codex.lean`: `164 -> 215` decls, `49 -> 65` theorems (standard axioms only); `codex/driver.qnt`: `24 -> 27` fixed runs.
* **Round 1 Findings 1–5 disposition:**
  * **Finding 1 (overrun `SIGKILL` loop):** **Resolved.** `process/child.odin:430-441` no longer signals in the overrun wait; every signal is gated by `stop_step` (`Term`, `Escalate`, `Residual_Kill`) and matches `Stop.lean` (`overrun_sends_nothing`, `signals_le_three`) and `stop.qnt`.
  * **Finding 2 (literal physical shutdown, lost/failed `waitpid`, Claude `reap_fault`):** **Resolved in code/proofs, but introduced a blocking `verify:claude` regression (see Round 2 Finding 1 below).** `Stop_Op` cleanly splits `Reap_Ok`, `Reap_Fail`, `Release_Lost`; `waitpid` runs before setting `reaped`/`reap_failed`; phantom `.Kill`/`.Reap` events are gone; `inspect_exit` captures `Exit_Info.err`; `claude/options.odin` + `claude/session.odin` report `reap_fault` via `close_session` without replacing primary errors; both driver models add `Release` (`releases`, `unconsumed`).
  * **Finding 3 (allocator boundary, `find_executable` leak, wiping, preflight):** **Mostly resolved; one wiping omission remains (see Round 2 Finding 2).** `codex/turn.odin:261` now passes `prompt_turn`'s `scratch` to `validate_turn`; `process/path.odin:184` frees rejected candidates (verified with `Tracking_Allocator`); Claude stack read buffers are zeroed; Codex rollback paths wipe `model`/`sys`/`wd`/`ch`/`envp` and preflight `PATH_MAX_BYTES` + `system_prompt < frame_bytes`; `deliver` wipes `copy_id` on append failure—**except `codex/frames.odin:844-847` (`queue_line`) still does not wipe `copy_line` on append failure**.
  * **Finding 4 (deferred `codex/review.md` items 6 and 8.2–8.4):** **Resolved.** `REASONED_MAX` (`1024`, `P_REASONED_LIMIT`), `compact_outbox` + `wb_drop_front` (64 KiB threshold with tail wiping and mark rebasing), pre-init whitespace/banner classification, post-init blank-line rejection (`P_BLANK_LINE`), server request non-object/non-null `params` rejection, and `scope == .Conflict` (`P_ALIAS_CONFLICT`) are implemented and unit-tested.
  * **Finding 5 (regression tests, isolated gate, status docs):** **Partially resolved (see Round 2 Finding 3).** Coordinator expanded `tests/isolated/check.py`; `_unused_c` removed; `test_wbuf_wipes_superseded_storage` now observes superseded memory; 12 new Codex and 2 new Claude tests were added. However, three specifically requested Round 1 regression tests remain missing (`drain_early` mid-replay cancellation, Codex held-pipe unterminated tail, and `reasoning` array OOM coverage inside the sweep), and `process/implementation.md` / `process/tests.md` remain unexecuted (because Round 2 implement/test shells blocked `odin`/`mise`).

Because **`mise run verify:claude` currently fails (`exit=1`)** (which blocks `mise run test`) and two medium-severity gaps from Round 1 Findings 3 and 5 remain open, the Round 2 verdict is **CHANGES REQUESTED**.

---

## Actionable Findings

### 1. [High] `claude/driver.qnt` `release_is_final_run` never reaches `done == true`, breaking `mise run verify:claude` (and `mise run test`)

* **Where:** `claude/driver.qnt:305-308` (`release_is_final_run`), `claude/replay/main.odin:74-75`, `mise.toml:97-102`.
* **Observed failure:** `mise run verify:claude` exits `1` (`[verify:claude] ERROR task failed`) immediately after `Replayed 14 traces`. Per-trace mutation diagnostics (`.raven/provider-isolation-review-r2/claude-diag/`) confirm 13/14 fixed traces are rejected by `--mutate-reaps` with `exit=1: mismatch reaps expected ...`, while `release_is_final_run.itf.json` exits `0` (`Replayed 1 traces`).
* **Root cause:** `mise.toml:97-102` runs `claude/replay --mutate-reaps "$trace"` on every generated `*_run.itf.json` and requires `exit=1` matching `^mismatch reaps expected `. `claude/replay/main.odin:74-75` activates the reap-count shift only when `l.done` is `true` (`if mutate.reaps && l.done { shift = 1 }`). Every other `_run` in `claude/driver.qnt` calls `do_finish` (setting `done = true`), and `codex/driver.qnt:444-447` (`release_is_final_run`) calls `do_decide` (setting `done = true`). In `claude/driver.qnt:305-308`, `release_is_final_run` stops right after `.then(do_release)` without `.then(do_finish)`, so `l.done` is `false` in every state of the trace and `--mutate-reaps` is never triggered.
* **Fix:** In `claude/driver.qnt:305-308`, keep the post-release finality assertion (`not(g_reap(s))`, `not(g_release(s))`, `live(s) == 0`) and chain `.then(do_finish)` (or `.then(do_finish).then(do_close)` with an intermediate `.expect(...)`), so `s.done == true` is reached without weakening `mise.toml`. Re-run `mise run verify:claude` and `mise run test` to confirm all 14 traces are rejected by `--mutate-reaps` and the full suite exits `0`.

---

### 2. [Medium] `codex/frames.odin` (`queue_line`) leaves `copy_line` unwiped on `append` OOM failure (and `process/implementation.md` misstates it)

* **Where:** `codex/frames.odin:839-847` (`queue_line`), `process/implementation.md:71-72`.
* **Violated invariants:**
  * `process/design.md:145-148`: *"Wipe owned sensitive bytes before reset, replacement, free or scratch abandonment, including ... early queues."*
  * Round 1 Finding 3 (`process/review.md:67, 72`): *"call `wire.wipe_string(copy_id)` / `wire.wipe_string(copy_line)` on `append` failure in `codex/frames.odin`."*
* **Root cause:** At `codex/frames.odin:839-847`:
  ```odin
  copy_line, cok := agent.dup_string(string(h.line.data[:h.line.n]), h.scratch)
  ...
  if _, err := append(&h.early, copy_line); err != nil {
      fault(h, .Memory, 0)
      return
  }
  ```
  When `append(&h.early, copy_line)` fails, `fault(h, .Memory, 0)` transitions to `.Stopped` and invokes `release_early(h)`, which only wipes slices already stored inside `h.early`. Because `copy_line` was never appended, its raw stdout JSON bytes remain unwiped in `h.scratch`. `process/implementation.md:71-72` erroneously claims *"`queue_line` already wiped its copy on failure at the call site; it was re-read and left unchanged."*
* **Fix:** Call `wire.wipe_string(copy_line)` before `fault(h, .Memory, 0)` at `codex/frames.odin:845` (mirroring `deliver` at `codex/frames.odin:735`), and correct `process/implementation.md:71-72`.

---

### 3. [Medium] Remaining Round 1 Finding 5 regression-test omissions, Codex pre-shutdown lost-PID error mapping, unused code constant, and unexecuted workflow docs

* **Where:** `codex/boundary_test.odin`, `codex/integration_test.odin:815-858`, `codex/tests/fixture/main.odin:294-302, 437-448`, `codex/turn.odin:68-71, 116-119`, `codex/frames.odin:29`, `process/implementation.md`, `process/tests.md`.
* **Details:**
  1. **Missing Round 1 Finding 5 regression tests (`process/review.md:97`):**
     * **Mid-`drain_early` cancellation:** No test flips the cancel token while `drain_early` is replaying queued notices (verifying immediate sealing into `.Settling`, draining `early_pending` down to `0` without emitting subsequent queued display events, and single wipe of `h.early`). Static review confirms `codex/frames.odin:901-922` handles this transition properly, but it has no regression test (noted open in `process/tests.md:96`).
     * **Codex held-pipe unterminated tail:** `codex/tests/fixture/main.odin` was not updated in Round 2; no Codex integration test exercises a descendant holding stdout open behind an unterminated partial line after leader exit (`drain_available` -> `P_UNTERMINATED`, noted open in `process/tests.md:95-96`, whereas Claude has `holder_tail`).
     * **Reasoning-array OOM coverage:** `test_allocation_failure_sweep_covers_schema_and_never_leaks` (`codex/integration_test.odin:815-858`) states *"A turn schema and reasoning arrays inside a failing-allocation sweep"*, but uses scenario `encode_schema` (`codex/tests/fixture/main.odin:294-302`), which emits no `reasoning` item with `summary`/`content` arrays. Add a sweep or targeted OOM unit test exercising `join_strings` (`summary`/`content`) so `Reason.Memory` vs `Reason.Protocol` is directly verified.
  2. **Pre-shutdown lost-PID primary error classification in Codex (`codex/turn.odin:68-71, 116-119`):** When `check_exit(h)` returns `true` (`.Lost`) during `pump`, `observe_exit` calls `step(h, .Exit_Bad)` first, which transitions `live_phase` to `.Stopped` with `c.reason = .Process` and `h.fail_code = 0`. Line 117's `fault(h, .Transport, process.ECHILD)` then returns early because `h.core.phase == .Stopped`. If no earlier cancel/error occurred, the primary turn error is reported as `.Process` (`code = 0`) instead of `.Transport` (`code = ECHILD`). Setting `h.fail_code = process.ECHILD` and calling `fault(h, .Transport, process.ECHILD)` before `step(h, .Exit_Bad)` on `.Lost` aligns with `claude/session.odin:297-299`.
  3. **Unused diagnostic constant (`codex/frames.odin:29`):** `P_REQUEST_PARAMS :: 26` is defined and never referenced (`decode_envelope` returns `false`, emitting `P_ENVELOPE`). Remove it or wire it consistently.
  4. **Stale/unexecuted documentation (`process/implementation.md`, `process/tests.md`):** Both files still report Round 2 as uncompiled/unrun (and `process/tests.md:101-105, 133-135` still carries Round 1's obsolete warning that `wire/segment_test.odin` and `process/boundary_test.odin` were never compiled). After resolving Findings 1–3 and running the suite, update both documents with executed Round 2 deltas while preserving Round 1 coordinator-verified results as historical.

*(Informational / explicitly tracked low-severity items: `codex/review.md` items 9 — deeper `Codex.lean` phase/direction/shape scope and `codex/driver.qnt` `progress`/`do_reply_neither` — and 10's broader acceptance-matrix extras such as parent sentinel env stripping and FD-baseline checks remain documented in `process/tests.md:91-96`.)*

---

## Independent Verification Evidence

All commands were executed in the foreground from `.` on Odin `dev-2026-12` (macOS arm64) with complete logs saved under `.raven/provider-isolation-review-r2/`. No source files, tests, `mise.toml`, or git state were modified, and no live providers, credentials, or network endpoints were used.

| Check | Command | Exit | Bounds / Seed / Backend / Details | Log Path |
|---|---|---:|---|---|
| Direct imports & FFI audit | `grep -rn 'import \|foreign ' agent process wire claude codex --include='*.odin'` | `0` | Zero `codex -> claude`, `claude -> codex`, `agent -> driver`, `process -> driver/wire`, or `wire -> project` imports; production Darwin FFI lives solely in `process/sys_darwin.odin` | `.raven/provider-isolation-review-r2/imports-and-ffi.log` |
| Vet checks (`process`, `wire`, `claude`, `codex`) | `mise exec -- odin check <pkg> -no-entry-point -vet` | `0` | All 4 packages exited `0` with 0 warnings | `.raven/provider-isolation-review-r2/check-{process,wire,claude,codex}.log` |
| Structural package gate | `mise run verify:packages` | `0` | `agent`, `process`, `wire` pull only themselves; `claude` pulls `{agent, claude, process, wire}`; `codex` pulls `{agent, codex, process, wire}` | `.raven/provider-isolation-review-r2/verify-packages.log` |
| Isolated provider trees (`tests/isolated/check.py`) | `mise run test:isolated` | `0` | `claude`: consumer, fixture, replay, 76/76 tests in `-debug -o:none` (3.71 s, seed `225522131833044`) & `-o:speed` (2.66 s, seed `225617107468851`), negative sibling import rejected; `codex`: consumer, fixture, replay, 59/59 tests in `-debug -o:none` (2.37 s, seed `225627186428367`) & `-o:speed` (1.96 s, seed `225704303330875`), negative sibling import rejected; 0 leaks | `.raven/provider-isolation-review-r2/test-isolated.log` |
| Neutral suites (`-o:none` & `-o:speed`) | `mise run test:neutral` | `0` | `process`: 32/32 (`-o:none` 368 ms seed `225146233478806`, `-o:speed` 372 ms seed `225170590718742`, 44-state Stop walk passes); `wire`: 19/19 (`-o:none` 1.01 s seed `225173025472327`, `-o:speed` 24 ms seed `225198469020432`); 1 thread, `FAIL_ON_BAD_MEMORY=true`, 0 leaks | `.raven/provider-isolation-review-r2/test-neutral.log` |
| Neutral debug suites | `mise exec -- odin test <pkg> -vet -debug -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | `process`: 32/32 (360 ms, seed `225381577524898`); `wire`: 19/19 (986 ms, seed `225384100382064`); 0 leaks | `.raven/provider-isolation-review-r2/test-process-debug.log`, `.raven/provider-isolation-review-r2/test-wire-debug.log` |
| Claude fixture + tests + consumer | `mise run test:process` | `0` | 76/76 `claude` tests in `-o:none` (2.47 s, seed `225201109984250`) and `-o:speed` (2.23 s, seed `225265271944847`), consumer passed in both modes; 0 leaks | `.raven/provider-isolation-review-r2/test-process.log` |
| Codex fixture + tests (`-o:none` & `-o:speed`) | `mise run test:codex` | `0` | 59/59 `codex` tests in `-o:none` (2.83 s, seed `225300083168442`) and `-o:speed` (2.14 s, seed `225357269046677`); 0 leaks | `.raven/provider-isolation-review-r2/test-codex.log` |
| `process` Stop formal gate | `mise run verify:stop-traces` | `0` | `Stop.lean` axiom audit ok (80 decls, 29 theorems, standard axioms only); `stop.qnt`: 13/13 `_run` passed, 13 fixed replayed, 5 `--mutate-signals` rejected (`exit=1`), 100 sampled traces (`seed=12345`, `max-steps=60`, `.raven/traces.7000300945`) replayed, 1000-sample `safe` 0 violations (50.62 s) | `.raven/provider-isolation-review-r2/verify-stop-traces.log` |
| `process/stop.qnt` extra invariants | `mise exec -- quint run process/stop.qnt --invariant={progress,no_signal_when_gone} --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `0` | `progress`: 0 violations; `no_signal_when_gone`: 0 violations | `.raven/provider-isolation-review-r2/quint-stop-progress.log`, `.raven/provider-isolation-review-r2/quint-stop-no_signal_when_gone.log` |
| Claude formal gate | `mise run verify:claude` | **`1`** | **FAILED (Finding 1):** `Claude.lean` ok (108 decls, 47 theorems), `driver.qnt` check ok, 14/14 `_run` passed & replayed, then `--mutate-reaps` failed on `release_is_final_run.itf.json` (`exit=0`) | `.raven/provider-isolation-review-r2/verify-claude.log` |
| Claude per-trace mutation & remaining checks | `claude/replay --mutate-reaps` per trace + 100-sample replay + 1000-sample `safe` & `progress` | `0` (diag) | 13/14 traces rejected (`exit=1`, `mismatch reaps expected ...`); `release_is_final_run.itf.json` exited `0`; 100-sample replay (`.raven/traces.0715358136`, `seed=12345`, `max-steps=60`) passed; 1000-sample `safe` & `progress` 0 violations | `.raven/provider-isolation-review-r2/claude-diag/`, `.raven/provider-isolation-review-r2/quint-claude-progress.log` |
| Codex formal gate | `mise run verify:codex` | `0` | `Codex.lean` ok (215 decls, 65 theorems, standard axioms only); `driver.qnt`: 27/27 `_run` passed, 27 replayed, both `--mutate-reaps` and `--mutate-correlation` rejected (`exit=1`), 100 sampled traces (`.raven/traces.1305360033`, `seed=12345`, `max-steps=60`) replayed, 1000-sample `safe` 0 violations (140.58 s) | `.raven/provider-isolation-review-r2/verify-codex.log` |
| Codex new-run per-trace mutations | `codex/replay {--mutate-reaps,--mutate-correlation}` on `lost_release_run`, `failed_wait_run`, `release_is_final_run` | `0` (diag) | All 3 new runs rejected (`exit=1`) by both `--mutate-reaps` (`mismatch reaps expected 1 actual 0`) and `--mutate-correlation` (`mismatch pending expected 1 actual 0`) | `.raven/provider-isolation-review-r2/codex-diag/` |
| Remaining repository tasks | `mise run test:consumer`, `verify:saturation`, `test:agent`, `verify:turn` | `0` | `test:consumer`: 44 partitions 0 mismatches (`none`/`speed`); `verify:saturation`: `Saturation.lean` (10/9) & `Agent.lean` (103/70) ok; `test:agent`: 63/63 debug & speed; `verify:turn`: 6 `_run`, 100 replayed (`.raven/traces.4229717103`), 1000-sample `safe` 0 violations | `.raven/provider-isolation-review-r2/{test-consumer,verify-saturation,test-agent,verify-turn}.log` |

---

## Independent Audit Summary

* **Physical-action correspondence:** `process/stop.odin`, `process/child.odin`, `process/stop.qnt`, `process/proofs/Stop.lean`, and `process/replay/main.odin` are now in literal 1-to-1 correspondence across all physical actions (`Term`, `Escalate`, `Overrun`, `Close_Pipes`, `Residual_Kill`, `Reap_Ok`, `Reap_Fail`, `Release_Lost`) with zero phantom observer events and zero signals outside `stop_step`.
* **Preserved invariants & test hygiene:** Test readiness marker polling in `process/child_test.odin:158-177`, updated 44-node (`4 * (1 + 3 + 7)`) exhaustive `Stop` walk derivation in `process/stop_test.odin:137-145`, owned `Rig` strings in `codex/boundary_test.odin:55-57`, public caller APIs (`Options`, `driver`, error kinds/codes), strict package isolation, and historical Round 1 coordinator records are all preserved intact.
* **What must happen before approval:** Fix `claude/driver.qnt:305-308` (`release_is_final_run`) so `mise run verify:claude` passes all per-trace `--mutate-reaps` checks (Finding 1), add `wire.wipe_string(copy_line)` in `codex/frames.odin:845` (Finding 2), close the three remaining Round 1 Finding 5 regression-test gaps + pre-shutdown lost-PID error code in Codex and refresh `process/implementation.md` / `process/tests.md` (Finding 3), then run `mise run test` cleanly to exit `0`.
