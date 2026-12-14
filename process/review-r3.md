# Provider Isolation Independent Review — Round 3

**Verdict: APPROVED** *(with minor non-blocking documentation refresh notes)*

Scope: Independent Round 3 verification of `process/`, `wire/`, `claude/`, `codex/`, and `tests/isolated/` against `AGENTS.md`, `ODIN-PACKAGES.md`, `.agents/skills/odin-package-design/SKILL.md`, `process/design.md`, `process/review.md` (Round 1), `process/review-r2.md` (Round 2), `process/implementation.md`, `process/tests.md`, `codex/review.md`, `claude/design.md`, `codex/design.md`, and `agent/session.odin` on Odin `dev-2026-12` (`dev-2026-12-nightly:709b1cf`, macOS arm64). No source code, tests, `mise.toml`, `process/review.md`, `process/review-r2.md`, or existing driver design/review documents were modified; only `process/review-r3.md` was written.

---

## Executive Summary

All three Round 2 findings (`process/review-r2.md`) are resolved in code, tests, and formal verification, and **all 12 `mise run test` gates pass cleanly (`exit=0`, `79.66s`)** on the current checkout with **zero leaks, zero bad frees, zero `-vet` warnings, zero proof holes, and strict provider isolation**.

Historical baselines remain preserved:
* **Round 1 (coordinator verified):** `process`: 28 tests, `wire`: 19, `claude`: 74, `codex`: 47; `Stop.lean`: 73 decls / 25 theorems; `stop.qnt`: 9 runs; `claude/driver.qnt`: 11 runs; `codex/driver.qnt`: 24 runs; `Stop` exhaustive walk: 36 states.
* **Round 2 / staged pin5 (coordinator verified, `.raven/co-provider-pin5.log`):** `process`: 32, `wire`: 19, `claude`: 76, `codex`: 59, `agent`: 63; `Stop.lean`: 80/29 (`13` runs); `Claude.lean`: 108/47 (`14` runs); `Codex.lean`: 215/65 (`27` runs); `Stop` walk: 44 states.

Measured **Round 3 deltas** (relative to Round 2 / pin5):
* **Native & integration tests (all passing under `-debug -o:none`, `-o:none`, `-o:speed`, and isolated trees; 0 leaks, 0 bad frees):**
  * `process`: `32 -> 32` (`+0`, 44-state exhaustive `Stop` walk passes)
  * `wire`: `19 -> 19` (`+0`)
  * `claude`: `76 -> 76` (`+0`)
  * `codex`: `59 -> 64` (`+5`: four Round 3 implementer tests + direct residual-byte wiping test `test_failed_queue_growth_wipes_unpublished_copy`)
  * `agent`: `63 -> 63` (`+0`)
* **Formal proofs & models:**
  * `process/proofs/Stop.lean`: `80` decls / `29` theorems (standard axioms only); `process/stop.qnt`: `13` fixed runs, `safe`/`progress`/`no_signal_when_gone` 0 violations.
  * `claude/proofs/Claude.lean`: `108` decls / `47` theorems (standard axioms only); `claude/driver.qnt`: `14` fixed runs, **all `14/14` individually rejected under `--mutate-reaps`**, `safe`/`progress` 0 violations.
  * `codex/proofs/Codex.lean`: `215` decls / `65` theorems (standard axioms only, `l_inv_step` verified); `codex/driver.qnt`: `27 -> 28` fixed runs (`+1`: `lost_before_decision_run`), `safe` 0 violations.

*(Timeline note on this review session: an initial pass before the coordinator's 08:36–08:39 integration update caught the uncompiled Round 3 typo `kind == .Memory` at `codex/integration_test.odin:869`. The coordinator updated `codex/integration_test.odin` to `kind == .OutOfMemory`, added `fork() < 0` guards to `codex/tests/fixture/main.odin`, and added `test_failed_queue_growth_wipes_unpublished_copy`. All authoritative verification evidence below was re-run from scratch against the finalized checkout.)*

---

## Disposition of Round 2 Findings

### 1. [Resolved & Revalidated] `verify:claude` `--mutate-reaps` regression & `l_inv_step` proof
* **Where:** `claude/replay/main.odin:76`, `codex/proofs/Codex.lean:294-296`, `mise.toml:85-109`.
* **Verification:**
  * `claude/replay/main.odin:76` now applies the `--mutate-reaps` shift whenever `l.done || l.unconsumed`. This preserves `claude/driver.qnt`'s `release_is_final_run` stopping right after `do_release` (directly exercising post-release finality) while ensuring `--mutate-reaps` rejects any reap mismatch on unconsumed releases as well as completed turns.
  * Independently confirmed all `14/14` named traces pass unmodified replay and all `14/14` are individually rejected by `claude/replay --mutate-reaps` (`exit=1`, `^mismatch reaps expected `).
  * `codex/proofs/Codex.lean:294-296` (`l_inv_step`) splits explicitly on `o.unconsumed` and passes `.raven/raven lean prove` cleanly (`215` declarations, `65` theorems, only `propext`/`Classical.choice`/`Quot.sound`).
  * `mise run verify:claude` exits `0`; `.raven/co-provider-pin5.log` remains preserved as historical record.

### 2. [Resolved & Verified] `codex/frames.odin` (`queue_line`) wipe on `append` OOM failure
* **Where:** `codex/frames.odin:843-847`, `codex/integration_test.odin:987-1021`.
* **Verification:**
  * `codex/frames.odin:844` now calls `wire.wipe_string(copy_line)` before `fault(h, .Memory, 0)` when `append(&h.early, copy_line)` fails, matching `deliver` (`codex/frames.odin:733-737`).
  * `test_failed_queue_growth_wipes_unpublished_copy` (`codex/integration_test.odin:987-1021`) pre-fills a 128-byte backing buffer with `0xa5`, lets `agent.dup_string` copy `"pending-event-93"` into a `mem.Arena` over that buffer, forces `append(&h.early, copy_line)` to fail via a `Failing` allocator (`fail_from = 0`), and directly inspects `buffer[arena.offset - len(secret):arena.offset]` byte-by-byte before arena release/reuse—asserting every byte is `0`, `h.core.reason == .Memory`, `len(h.early) == 0`, and `h.early_bytes == 0`. Passes under `-debug -o:none`, `-o:none`, `-o:speed`, and isolated builds.

### 3. [Resolved in Code/Tests/Proofs; Minor Doc Refresh Noted] Round 2 Finding 3 sub-items
* **Mid-`drain_early` cancellation:** **Resolved.** `test_cancel_during_early_replay_stops_delivery_and_releases_queue` (`codex/integration_test.odin:931-963`) runs the `early` fixture (`DELTA_HEL`, `FOREIGN_DELTA`, `DELTA_LO`, `DONE`, `REPLY3`), flips the cancel flag inside `replay_probe_emit` on the first replayed notice, and verifies `perr.kind == .Cancelled`, `seen.count == 1`, `len(h.early) == 0`, `h.early_bytes == 0`, `!h.draining`, `core_safe(&h.core)`, and child reaped.
* **Codex held-pipe unterminated tail:** **Resolved.** `holder_tail` (`codex/tests/fixture/main.odin:452-468`, with `if pid < 0 { exit(71) }` guard matching `group_holder`) forks a descendant holding stdout open while the leader writes `REPLY3`, `DELTA_HEL`, and a partial JSON fragment without `\n` before `exit(0)`. `test_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure` (`codex/integration_test.odin:968-983`) asserts `Protocol`/`P_UNTERMINATED`, empty `result_text`, bounded completion (`< 5000 ms`), and leader + process-group reaping (`expect_reaped`).
* **Reasoning-array OOM coverage:** **Resolved.** Shared `sweep_allocation_failures` (`codex/integration_test.odin:852-898`) and `test_allocation_failure_sweep_covers_reasoning_arrays` (`codex/integration_test.odin:909-912`, scenario `reasoning` with `REASON_DONE_1`/`REASON_DONE_3`) fail every allocation in turn, asserting 0 leaks, 0 bad frees, no orphaned child, never `.Protocol`, eventual success, and `saw_memory` (`kind == .OutOfMemory`). The schema sweep (`encode_schema`) inherits the same strengthened assertions.
* **Codex pre-shutdown lost-PID error classification:** **Resolved.** `codex/turn.odin:68-74` (`observe_exit` `.Lost`) calls `fault(h, .Transport, process.ECHILD)` *before* `step(h, .Exit_Bad)`, ensuring a lost leader without prior error surfaces as `Transport`/`ECHILD` instead of `Process`/`0` (matching `claude/session.odin`). Directly verified by `test_lost_status_without_prior_error_is_a_transport_failure` (`codex/integration_test.odin:735-754`) and modeled by `codex/driver.qnt:439-443` (`lost_before_decision_run`), which passes replay and rejects both `--mutate-reaps` and `--mutate-correlation`.
* **Unused constant `P_REQUEST_PARAMS`:** **Resolved.** Removed from `codex/frames.odin` (zero remaining references).

---

## Non-Blocking Follow-up Notes (Informational)

None of the items below block approval; all code, tests, proofs, and repository gates are green.

1. **Documentation sync (`process/implementation.md`, `process/tests.md`):** Because the Round 3 implement/test steps could not execute `odin`/`mise` and the coordinator subsequently applied final test fixes (`kind == .OutOfMemory`, `fork() < 0`, and `test_failed_queue_growth_wipes_unpublished_copy`), both markdown notes still carry pre-execution disclaimers:
   * `process/implementation.md:196` attributes `l_inv_step` to `Claude.lean`; the theorem is in `codex/proofs/Codex.lean:294` (`Claude.lean` defines `o_inv_step`).
   * `process/implementation.md:18-22, 218-224` and `process/tests.md:45-51, 95-96, 101-118, 120-135, 152-154` still retain Round 1/2/3 "not compiled / not run" banners, quote `59 -> 63 expected` Codex tests instead of the actual verified `64`, omit `test_failed_queue_growth_wipes_unpublished_copy`, and note the residual-byte test as open. Updating these sections with the executed Round 3 results (while keeping Round 1 and pin5 baselines as historical) will bring the workflow docs fully in sync with the tree.
2. **Literal ordering in `codex/driver.qnt:439-443` (`lost_before_decision_run`):** The run executes `do_fault -> do_decide -> do_exit_bad` (equivalent to loss observed during `teardown` after an earlier fault), whereas `codex/turn.odin:72-73` + `306` executes `fault -> step(.Exit_Bad)` inside `pump` before `step(.Decide)` (`do_fault -> do_exit_bad -> do_decide`). Both orders are enabled in `core_step` and reach the identical post-state (`verdict = .Failed`, `unconsumed = true`, `releases = 1`, `reaps = 0`, `group_killed = false`, `closes = 1`).
3. **Previously tracked deferred `codex/review.md` items:** Items 9 (broader `Codex.lean` phase/direction/shape model and `driver.qnt` `progress`/`do_reply_neither`) and 10's broader acceptance-matrix extras remain tracked in `process/tests.md:91-96`.

---

## Independent Verification Evidence

All commands were executed in the foreground from `.` on Odin `dev-2026-12-nightly:709b1cf` (macOS arm64) with complete logs saved under `.raven/provider-isolation-review-r3/`. No source files, tests, `mise.toml`, or git state were modified, and no live providers, credentials, or network endpoints were used.

| Check | Command | Exit | Bounds / Seed / Backend / Details | Log Path |
|---|---|---:|---|---|
| Direct imports & FFI audit | `grep -rn 'import \|foreign ' agent process wire claude codex --include='*.odin'` | `0` | Zero `codex -> claude`, `claude -> codex`, `agent -> driver`, `process -> driver/wire`, or `wire -> project` imports; all production Darwin FFI lives solely in `process/sys_darwin.odin` | `.raven/provider-isolation-review-r3/imports-and-ffi.log` |
| Vet checks (`process`, `wire`, `claude`, `codex`) | `mise exec -- odin check <pkg> -no-entry-point -vet` | `0` | All 4 packages exited `0` with 0 warnings | `.raven/provider-isolation-review-r3/check-{process,wire,claude,codex}-v2.log` |
| Structural package gate | `mise run verify:packages` | `0` | `agent`, `process`, `wire` pull only themselves; `claude` pulls `{agent, claude, process, wire}`; `codex` pulls `{agent, codex, process, wire}` | `.raven/provider-isolation-review-r3/verify-packages-v2.log` |
| Isolated provider trees (`tests/isolated/check.py`) | `mise run test:isolated` | `0` | `claude`: consumer, fixture, replay, 76/76 tests in `-debug -o:none` & `-o:speed`, negative sibling import rejected; `codex`: consumer, fixture, replay, 64/64 tests in `-debug -o:none` & `-o:speed` (in `mise run test` log), negative sibling import rejected; 0 leaks | `.raven/provider-isolation-review-r3/test-isolated.log`, `.raven/provider-isolation-review-r3/mise-run-test.log` |
| Neutral suites (`-o:none` & `-o:speed`) | `mise run test:neutral` | `0` | `process`: 32/32 (`-o:none` 391 ms seed `226250113198531`, `-o:speed` 370 ms seed `226275513765969`, 44-state Stop walk); `wire`: 19/19 (`-o:none` 878 ms seed `226277577347292`, `-o:speed` 29 ms seed `226303301483988`); 0 leaks | `.raven/provider-isolation-review-r3/test-neutral.log` |
| Debug test suites (all 4 packages) | `mise exec -- odin test <pkg> -vet -debug -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | `process`: 32/32 (321 ms, seed `226520893382999`); `wire`: 19/19 (277 ms, seed `226523048454271`); `claude`: 76/76 (2.04 s, seed `226524880129620`); `codex`: 64/64 (2.18 s, seed `226528228233866`); 0 leaks, 0 bad frees | `.raven/provider-isolation-review-r3/test-{process,wire,claude,codex}-debug.log` |
| Claude fixture + tests + consumer | `mise run test:process` | `0` | 76/76 `claude` tests in `-o:none` (2.51 s, seed `226305385076134`) and `-o:speed` (2.06 s, seed `226335324348487`), consumer passed in both modes; 0 leaks | `.raven/provider-isolation-review-r3/test-process.log` |
| Codex fixture + tests (`-o:none` & `-o:speed`) | `mise run test:codex` | `0` | 64/64 `codex` tests in `-o:none` (3.36 s, seed `226546616127968`) and `-o:speed` (2.27 s, seed `226572947231964`) in full suite; 0 leaks | `.raven/provider-isolation-review-r3/mise-run-test.log` |
| `process` Stop formal gate | `mise run verify:stop-traces` | `0` | `Stop.lean` ok (`80` decls, `29` theorems, standard axioms); `stop.qnt`: 13/13 `_run` passed & replayed, 5 `--mutate-signals` rejected (`exit=1`), 100 sampled traces (`.raven/traces.8836747572`, `seed=12345`, `max-steps=60`) replayed, 1000-sample `safe` 0 violations (28.00 s) | `.raven/provider-isolation-review-r3/verify-stop-traces.log` |
| Extra Quint invariants (`stop` & `claude`) | `mise exec -- quint run ... --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `0` | `process/stop.qnt` `progress` & `no_signal_when_gone`: 0 violations; `claude/driver.qnt` `progress`: 0 violations | `.raven/provider-isolation-review-r3/quint-{stop-progress,stop-no_signal_when_gone,claude-progress}.log` |
| Claude formal gate + per-trace mutation | `mise run verify:claude` + individual `claude/replay --mutate-reaps` loop | `0` | `Claude.lean` ok (`108` decls, `47` theorems, standard axioms); `driver.qnt`: 14/14 `_run` passed & replayed, **14/14 individually rejected by `--mutate-reaps`** (`exit=1`, `^mismatch reaps expected `), 100 sampled traces (`.raven/traces.1933070399`) replayed, 1000-sample `safe` 0 violations (49.80 s) | `.raven/provider-isolation-review-r3/verify-claude.log`, `.raven/provider-isolation-review-r3/claude-diag/` |
| Codex formal gate + new-run mutation | `mise run verify:codex` + `codex/replay {--mutate-reaps,--mutate-correlation}` on `lost_before_decision_run` | `0` | `Codex.lean` ok (`215` decls, `65` theorems, standard axioms); `driver.qnt`: 28/28 `_run` passed & replayed, `lost_before_decision_run` rejected by `--mutate-reaps` (`exit=1`: `mismatch reaps expected 1 actual 0`) and `--mutate-correlation` (`exit=1`: `mismatch pending expected 1 actual 0`), 100 sampled traces (`.raven/traces.1378739466`) replayed, 1000-sample `safe` 0 violations (32.11 s) | `.raven/provider-isolation-review-r3/verify-codex-v2.log`, `.raven/provider-isolation-review-r3/codex-diag/` |
| Full repository test suite | `mise run test` | `0` | **All 12 tasks passed in `79.66s`**: `verify:stop-traces`, `verify:packages`, `test:isolated` (claude 76 + codex 64 in debug & speed), `test:neutral` (process 32 + wire 19), `test:consumer` (44 partitions, 0 mismatches), `verify:saturation` (`Saturation.lean` 10/9, `Agent.lean` 103/70), `test:agent` (63 debug & speed), `test:process` (claude 76 + consumer), `verify:turn` (6 `_run`, 100 replayed, 0 leaks, 1000-sample `safe`), `verify:claude` (14 `_run` + 14/14 mutations + 100 replayed + 1000-sample `safe`), `verify:codex` (28 `_run` + mutations + 100 replayed + 1000-sample `safe`), `test:codex` (64 none & speed) | `.raven/provider-isolation-review-r3/mise-run-test.log` |

---

## Independent Audit Conclusion

Functional parity, caller compatibility (`Options`, `driver`, error kinds/codes), strict provider isolation (`process/`, `wire/`, `claude/`, `codex/` with sibling physically absent), single-owner child/descriptor cleanup, literal physical shutdown correspondence across Odin/Quint/Lean, sensitive-byte wiping (including direct residual-byte verification on failed queue growth), mid-replay cancellation, held-pipe unterminated-tail handling, allocation-failure classification, and all 12 repository verification gates are independently verified green. **Verdict: APPROVED.**
