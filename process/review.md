# Provider Isolation Independent Review

**Verdict: CHANGES REQUESTED**

Scope: Independent verification of `process/`, `wire/`, `claude/`, `codex/`, and `tests/isolated/` against `AGENTS.md`, `ODIN-PACKAGES.md`, `.agents/skills/odin-package-design/SKILL.md`, `process/design.md`, `process/implementation.md`, `process/tests.md`, `codex/review.md`, `claude/design.md`, `codex/design.md`, and `agent/session.odin` on Odin `dev-2026-12` (macOS arm64). No source code, tests, `mise.toml`, or existing driver design/review documents were modified; only `process/review.md` was written.

## Executive Summary

The package split and provider isolation work cleanly and pass every existing and newly added automated gate:

* **Strict package isolation:** Direct import inspection, `mise run verify:packages`, `mise run test:isolated`, a disposable negative-gate test (`codex/forbidden_edge_test.odin` importing `../claude` rejected with exit `1`, `forbidden claude`), and full isolated-tree builds/tests with the sibling physically absent all confirm zero `codex -> claude`, `claude -> codex`, `agent -> driver`, `process -> driver`, `process -> wire`, or `wire -> project` edges. Standalone `claude` and `codex` consumers link only `/usr/lib/libSystem.B.dylib`.
* **Build, test, and formal suite status:** All files previously marked uncompiled/unrun in `process/implementation.md` and `process/tests.md` (`wire/segment_test.odin`, `process/boundary_test.odin`, `process/proofs/Stop.lean`, `process/stop.qnt`, `process/replay/main.odin`) compile cleanly under `-vet` and pass. All 28 `process`, 19 `wire`, 74 `claude`, 47 `codex`, and 63 `agent` tests pass under both `-debug -o:none` and `-o:speed` with `ODIN_TEST_THREADS=1` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (zero leaks, zero bad frees). All five Lean 4 proof suites pass axiom audits (`propext`, `Classical.choice`, `Quot.sound` only), all Quint fixed runs, 100-trace ITF replays, 1000-sample safety runs, and negative mutation controls pass, and full `mise run test` exits `0` in `81.57s`.
* **Caller compatibility & test preservation:** Both `driver(options: ^Options) -> agent.Driver` constructors, option defaults, nil `wait`, error kinds/codes, and `agent.run_turn` / `agent.free_outcome` compatibility (Bukko/Noko) are preserved. Every test removed from `claude/` was rehomed to `process/` or `wire/` without loss.
* **Concrete `codex/review.md` remediation:** High-severity Findings 1–4 (`join_strings`/`map_note`/`drain_early`/`validate_turn` OOM & `Wipe_Arena`, lost-PID guard + `reap_fault` at close, `Wipe_Arena` + sensitive buffer wiping + zeroed stack buffers, `enqueue_frame` seal guard + cancel polling + `wb_truncate`), Medium Findings 5, 7 (file-type admission), and 8.1 (`Spawn_Fail` after cancel) were implemented.

However, independent source, proof, and test inspection identified **two high-severity defects** (an unmodeled `SIGKILL` loop during shutdown overrun that breaks `process/proofs/Stop.lean` / `process/stop.qnt` correspondence, and phantom `.Kill`/`.Reap` observer events on lost/failed reap plus `claude/session.odin` silently dropping failed-reap cleanup faults on primary failure) and **three medium-severity defects** (allocator/leak/wiping gaps, deferred `codex/review.md` protocol/bounds items, and missing regression tests for newly fixed Codex paths and stale workflow status docs) that should be resolved before approval.

---

## Actionable Findings

### 1. [High] `process.shutdown` sends unbounded `SIGKILL`s in the `.Overrun` loop outside `stop_step`, breaking `Stop.lean` and `stop.qnt` correspondence

* **Where:** `process/child.odin:418-429` (`shutdown`), `process/stop.odin:3-6, 90-93`, `process/stop.qnt:101-102`, `process/proofs/Stop.lean:113-118` (`signals_le_three`).
* **Violated invariants:**
  * `process/stop.odin:3-5`: *"shutdown() in child.odin performs no signal, close or wait without first applying the matching operation here, and process/stop.qnt plus process/proofs/Stop.lean describe exactly this machine."*
  * `process/proofs/Stop.lean:113-118` and `process/stop.qnt:101-102`: prove/assert `s.signals <= 3` and `s.signals == bn(termed) + bn(escalated) + bn(residual)`.
  * Workflow requirement: *"Existing proofs and models must continue corresponding to actual operations, add direct Lean/Quint coverage for any new stateful logic."*
* **Root cause:** After `stop_step(&st.s, .Escalate)` has already sent `SIGKILL` to the process group and `stop_step(&st.s, .Overrun)` transitions to overrun, `process/child.odin:421-428` loops `for !stopper_gone(&st)` and calls `signal_group(pid, SIGKILL)` on every 10 ms iteration without gating on `stop_step`. Thus `shutdown` can send arbitrarily many group signals while `st.s.signals` remains `2` (or `3` after `.Residual_Kill`), directly contradicting the `signals_le_three` theorem and the comment claiming every signal is gated by `stop_step`.
* **Fix:** Choose one and align code, Quint, and Lean:
  1. **(Preferred)** Remove `signal_group(pid, SIGKILL)` from the `.Overrun` polling loop in `process/child.odin:422` (the process group already received `SIGKILL` at `.Escalate`, and `SIGKILL` cannot be caught or ignored; `.Residual_Kill` sends one final `SIGKILL` once exit is observed and pipes are closed). Wait only with `stopper_poll(&st)` and `sleep_ms(10)`.
  2. Or, if re-signaling during overrun is intentionally desired, add an explicit `Overrun_Kill` operation to `process/stop.odin`, `process/stop.qnt`, `process/proofs/Stop.lean`, and `process/replay/main.odin`, replace `signals_le_three` with the actual signal guard invariant, and gate the loop call on `stop_step(&st.s, .Overrun_Kill)`.

---

### 2. [High] `process.shutdown` emits phantom `.Kill`/`.Reap` events on lost/failed reap, sets `st.s.reaped` before `waitpid`, and `claude/session.odin` drops reap faults on primary failure

* **Where:** `process/child.odin:256-274` (`inspect_exit`), `435-450` (`shutdown`); `claude/session.odin:383-398` (`decide`); `claude/options.odin:325-328` (`close_session`).
* **Violated invariants:**
  * `process/design.md:109-111`: *"Distinguish lost ownership from transient inspection errors. Never report failed wait as successful reap. Preserve primary errors and surface cleanup faults separately through close where a handle exists."*
  * `process/design.md:114-120`: *"Use a synchronous, nonallocating observer of actual cleanup operations with borrowed context valid only for shutdown... A new loss or release state requires explicit model coverage before use."*
* **Root cause:**
  1. **Phantom `.Kill` and `.Reap` observer events on lost ownership (`process/child.odin:438-450`):** When `st.s.lost == true`, `stop_step(&st.s, .Residual_Kill)` correctly refuses to signal and `reap_child` is correctly skipped, yet `if !st.s.escalated` unconditionally emits `Stop_Event.Kill` and the `.Reap` block unconditionally emits `Stop_Event.Reap`. Both drivers' observers then apply `.Kill` (`group_killed = true`) and `.Reap` (`reaps += 1`, `phase = .Reaped` in Claude) even though neither a kill nor a `waitpid` happened.
  2. **Failed `waitpid` marked reaped in `Stop` (`process/child.odin:441-449`):** When `!st.s.lost`, `stop_step(&st.s, .Reap)` sets `st.s.reaped = true` *before* calling `reap_child(pid)`. If `reap_child` returns `ok == false` (e.g., `ECHILD` race between `waitid(WNOWAIT)` and `waitpid`), `st.s.reaped` is `true`, `res.lost` is `false`, `res.reaped` is `false`, and `Stop_Event.Reap` is still emitted.
  3. **Claude silently swallows reap failure after a primary error (`claude/session.odin:385-398`, `claude/options.odin:325-328`):** In `claude/session.odin`, `fail()` sets `r.h.cleanup_fault = true` only when `r.overrun` is true. If `r.failed == true` (e.g., cancelled, deadline, or protocol error in `pump`) and `cleanup_child` ends with `!r.reaped_ok` (`res.lost` or failed `waitpid`), `decide` returns the primary error at line 394 without recording the reap fault on `r.h`, and `close_session` returns a clean `Agent_Error{}`. (By contrast, `codex/turn.odin:195-197` + `codex/options.odin:426-429` records `h.reap_fault = true` and returns `.Transport`/`ECHILD` from `close_session`.)
  4. **Coarse `inspect_exit` error classification (`process/child.odin:261-266`):** Every non-`EINTR` `waitid` error is returned as `.Lost` rather than treating `ECHILD` specifically as confirmed ownership loss.
* **Fix:**
  1. In `claude/options.odin` and `claude/session.odin`, record `!r.reaped_ok` separately on `Handle` (e.g., `reap_fault: bool`) in `fail()` / `cleanup_child`, and have `claude.close_session` return `.Transport` / `process.ECHILD` when `h.reap_fault` is set (after checking `h.cleanup_fault` for `.CloseTimeout`), preserving the primary error.
  2. In `process/child.odin` (`shutdown`), call `reap_child(pid)` *before* concluding whether reap succeeded vs failed (`Reap_Ok` vs `Reap_Lost` / `Exit_Lost` in `Stop`), so `st.s.reaped` never becomes `true` when `waitpid` fails and `res.lost` reflects a failed `waitpid` (`ECHILD`).
  3. Only emit `Stop_Event.Kill` when a kill signal was actually sent (escalation or residual kill), and distinguish lost/unreaped release in the observer and driver lifecycle models (`claude/life.odin` + `driver.qnt`, `codex/machine.odin` + `driver.qnt`) rather than fabricating `.Kill`/`.Reap` transitions after loss.
  4. In `process/child.odin:261-266`, check `sys_errno() == ECHILD` for `.Lost` (handling other unexpected errnos explicitly rather than conflating them with `ECHILD`).

---

### 3. [Medium] Allocator boundary mismatch (`codex/turn.odin`), non-arena leak in `process.find_executable`, and residual wiping/preflight omissions

* **Where:** `codex/turn.odin:252`; `process/path.odin:170-184`; `claude/session.odin:258, 280`; `codex/options.odin:190-256, 274-296, 335-337`; `codex/frames.odin:712-720, 816-824`.
* **Violated invariants:**
  * `process/design.md:139, 145-150`: *"Use supplied turn scratch for all fallible driver storage, including schema validation... Arm rollback as each allocation succeeds. Wipe owned sensitive bytes before reset, replacement, free or scratch abandonment."*
  * `codex/review.md` Findings 3 & 7.
* **Root cause:**
  1. `codex/turn.odin:252` passes `h.scratch` (the `open_session` allocator) to `validate_turn` instead of `prompt_turn`'s `scratch` parameter. Under `agent.run_turn` both alias `t.scratch`, but direct `codex.driver` callers supplying a per-turn `scratch` (or testing OOM on `prompt`'s allocator) are bypassed.
  2. `process/path.odin:170-184` (`find_executable`) allocates each PATH candidate `buf` from `a` and never calls `delete(buf, a)` when `!is_regular_executable(cs)`. Passing a non-arena allocator (such as a tracking allocator) leaks every non-matching candidate, and the doc comment does not require an arena.
  3. **Wiping omissions:**
     * `claude/session.odin:258, 280`: Stack read buffers `buf: [READ_CHUNK]u8` in `drain_available` and `pump` hold raw stdout bytes without `defer mem.zero_explicit(raw_data(buf[:]), len(buf))` (unlike `codex/turn.odin:24, 88`).
     * `codex/options.odin:274-296, 335-337`: Partial-allocation rollback in `open_session` and `init_handle` wipes `sys` and `envp`, but does not wipe `model`, `wd`, or `ch` (`codex_home`) that `release_handle` otherwise wipes.
     * `codex/frames.odin:712-720` (`deliver`) and `816-824` (`queue_line`): If `agent.dup_string` succeeds and the following `append(&h.reasoned, copy_id)` or `append(&h.early, copy_line)` fails with OOM, `copy_id` / `copy_line` is left unwiped.
  4. **Preflight omission (`codex/options.odin:190-256`):** `open_session` does not preflight `len(config.working_dir) < process.PATH_MAX_BYTES`, `len(config.executable) < process.PATH_MAX_BYTES`, or `u64(len(config.system_prompt)) < limits.frame_bytes` before allocating `to_cstr`/`dup_string` (unlike `claude/options.odin:223-228` and `codex/review.md` Finding 7).
* **Fix:**
  1. Pass `scratch` instead of `h.scratch` at `codex/turn.odin:252`.
  2. Free rejected candidate buffers (`delete(buf, a)`) in `process/path.odin:180` (or document arena-only ownership and test with a tracking allocator).
  3. Add `defer mem.zero_explicit(raw_data(buf[:]), len(buf))` to `claude/session.odin:258, 280`; wipe `model`/`ch` on `open_session`/`init_handle` OOM rollback in `codex/options.odin`; call `wire.wipe_string(copy_id)` / `wire.wipe_string(copy_line)` on `append` failure in `codex/frames.odin:718, 822`.
  4. Add the `PATH_MAX_BYTES` and `system_prompt < limits.frame_bytes` preflight checks before allocations in `codex/options.odin`.

---

### 4. [Medium] Deferred `codex/review.md` protocol and bounding defects remain open

* **Where:** `codex/frames.odin:298, 485-492, 717, 768-785, 906-920, 1041-1044`; `process/implementation.md:78, 81`.
* **Violated requirement:** Workflow prompt (*"Address concrete codex/review.md issues if available as part of the change"*) and `codex/design.md:33, 41, 85`.
* **Root cause:** `process/implementation.md` explicitly deferred `codex/review.md` Findings 6 and 8.2–8.4:
  1. `h.reasoned` (`codex/frames.odin:485, 717`) has no item-count bound and uses O(N^2) linear scan.
  2. `h.outbox` (`codex/frames.odin:1041`) resets only when completely drained (`h.out_off >= h.outbox.n`), allowing unbounded growth under slow pipe drain with sustained server requests.
  3. `process_line` (`codex/frames.odin:906-919`) silently ignores blank lines *after* initialization and treats leading-whitespace JSON before initialization as a startup banner instead of parsing/rejecting it.
  4. `decode_envelope` / `handle_request` (`codex/frames.odin:298, 768-785`) accepts non-object/non-null `params` on requests and ignores `scope == .Conflict` instead of failing `.Protocol`.
* **Fix:** Address Findings 6 and 8.2–8.4 in `codex/frames.odin` with corresponding unit tests (bound `len(h.reasoned)`, compact `h.outbox` + adjust `h.marks` when `h.out_off` passes a threshold, trim ASCII whitespace before banner classification, reject post-init blank lines if required by `codex/design.md:41`, and reject invalid request `params` / `scope == .Conflict`).

---

### 5. [Medium] Missing regression tests for fixed Codex/Claude paths, narrow `tests/isolated/check.py`, and stale `process/*.md` status notes

* **Where:** `codex/boundary_test.odin:1064-1085`, `codex/integration_test.odin:647-699`, `claude/process_test.odin`, `tests/isolated/check.py`, `process/implementation.md:3-7, 96-124`, `process/tests.md:3-4, 42-77`.
* **Violated invariants:** `process/design.md:170-174, 183-193` (*"Exercise these paths directly before claiming parity"*, Acceptance Matrix).
* **Details:**
  1. **Unverified Codex fixes:**
     * `codex/boundary_test.odin:1064` (`test_wbuf_wipes_superseded_storage`) still never observes the superseded block before release (compare `wire/wipe_test.odin:40`).
     * No tests directly exercise: `codex` `release_handle` wiping (`system_prompt`, `arena`, `envp`, `reasoned`), `handle_request` suppressing `PermissionDenied` on `enqueue_frame` failure, cancellation flipping mid-chunk in `codex` `feed` or mid-replay in `drain_early`, `prompt_turn` `wb_truncate` preserving an earlier queued denial frame + `h.marks`, `codex` `output_schema_json` and `reasoning` arrays inside an OOM sweep (only a single fail-all unit test exists at `codex/boundary_test.odin:1020`), `codex` lost child status / `reap_fault` / `CloseTimeout` via `close_session`, `codex` rejecting directory executable / regular-file `working_dir`, or `codex` unterminated tail behind a held pipe (`group_holder` + partial line).
  2. **Missing Claude lost-reap-on-primary-error test:** No Claude test verifies `close_session` surfacing a lost/failed reap after a primary turn error (paired with Finding 2).
  3. **Isolated-tree gate scope (`tests/isolated/check.py`):** Currently builds/runs only a minimal consumer calling `driver(&options)` without building each driver's fixture/replay or running `odin test` inside the isolated tree (`process/design.md:185`). (Independent review verified full isolated fixture + replay + `odin test` builds and passes for both drivers; extending `tests/isolated/check.py` prevents regressions.)
  4. **Minor cleanup & stale workflow docs:**
     * `codex/integration_test.odin:696-699`: unused `_unused_c` shim can be removed (`c.int` is used at lines 79, 84).
     * `process/implementation.md:3-7, 96-124` and `process/tests.md:3-4, 42-77` still state that nothing was compiled or run and propose `mise.toml` tasks already integrated by the coordinator.

---

## Independent Verification Evidence

All commands were run in the foreground from `.` on Odin `dev-2026-12` (`dev-2026-12-nightly:709b1cf`, macOS arm64) with complete logs saved under `.raven/provider-isolation-review/`. No live providers, credentials, network calls, or git writes occurred.

| Check | Command | Exit | Bounds / Seed / Backend / Details | Log Path |
|---|---|---:|---|---|
| Direct imports & FFI audit | `grep -rn 'import \|foreign ' agent process wire claude codex --include='*.odin'` | `0` | Zero `codex -> claude` or `agent/process/wire -> driver` imports; production Darwin FFI lives solely in `process/sys_darwin.odin` (test-only `dup`/`close`/`symlink` in `claude/integration_test.odin` and fixtures) | `.raven/provider-isolation-review/imports-and-ffi.log` |
| Structural package gate | `mise run verify:packages` | `0` | `agent`, `process`, `wire` each pull only themselves; `claude` pulls `{agent, claude, process, wire}`; `codex` pulls `{agent, codex, process, wire}` | `.raven/provider-isolation-review/verify-packages.log` |
| Isolated consumer gate | `mise run test:isolated` | `0` | `claude standalone consumer OK`; `codex standalone consumer OK` | `.raven/provider-isolation-review/test-isolated.log` |
| Vet checks (`process`, `wire`, `claude`, `codex`) | `mise exec -- odin check <pkg> -no-entry-point -vet` | `0` | All 4 packages exited `0` with 0 warnings | `.raven/provider-isolation-review/check-{process,wire,claude,codex}.log` |
| Neutral suites (`-o:none` & `-o:speed`) | `mise run test:neutral` | `0` | `process`: 28/28 passed in `-o:none` (345 ms, seed `223884200667243`) and `-o:speed` (398 ms, seed `223906935725087`); `wire`: 19/19 passed in `-o:none` (587 ms, seed `223909064126640`) and `-o:speed` (27 ms, seed `223937377385496`); 1 thread, `FAIL_ON_BAD_MEMORY=true`, 0 leaks | `.raven/provider-isolation-review/test-neutral.log` |
| Neutral debug suites | `mise exec -- odin test <pkg> -vet -debug -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | `process`: 28/28 passed (476 ms, seed `223940202765998`); `wire`: 19/19 passed (459 ms, seed `223942705295082`); 0 leaks | `.raven/provider-isolation-review/test-process-debug.log`, `.raven/provider-isolation-review/test-wire-debug.log` |
| `process` Stop formal gate | `mise run verify:stop-traces` | `0` | Lean: `process/proofs/Stop.lean` axiom audit ok (73 decls, 25 theorems, standard axioms only); Quint: 9/9 `_run` passed, 9 fixed replayed, 5 mutation checks (`--mutate-signals` exited `1` with `mismatch signals expected`), 100 sampled traces (`seed=12345`, `max-steps=60`, `typescript`, `.raven/traces.9405365645`) replayed, 1000-sample `safe` run (`seed=12345`, `max-steps=60`, `typescript`) 0 violations | `.raven/provider-isolation-review/verify-stop-traces.log` |
| `process/stop.qnt` extra invariants | `mise exec -- quint run process/stop.qnt --invariant={progress,no_signal_when_gone} --max-samples=1000 --max-steps=40 --seed=12345 --backend typescript --verbosity=1` | `0` | `progress`: 0 violations (387 ms); `no_signal_when_gone`: 0 violations (390 ms) | `.raven/provider-isolation-review/extra-gates/quint-stop-progress.log`, `.raven/provider-isolation-review/extra-gates/quint-stop-nosig.log` |
| Claude fixture + consumer suite | `mise run test:process` | `0` | 74/74 `claude` tests passed (3.32 s, seed `224019902471529`), consumer passed in `-o:none` and `-o:speed` | `.raven/provider-isolation-review/test-process.log` |
| Claude debug & speed suites | `mise exec -- odin test claude -vet {-debug -o:none,-o:speed} -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | Debug: 74/74 passed (2.04 s, seed `224086051116384`); Speed: 74/74 passed (1.93 s, seed `224099670619553`); 0 leaks | `.raven/provider-isolation-review/test-claude-debug.log`, `.raven/provider-isolation-review/test-claude-speed.log` |
| Codex fixture + tests (`-o:none` & `-o:speed`) | `mise run test:codex` | `0` | 47/47 passed in `-o:none` (2.09 s, seed `224071961998847`) and `-o:speed` (1.73 s, seed `224082616042999`); 0 leaks | `.raven/provider-isolation-review/test-codex.log` |
| Codex debug suite | `mise exec -- odin test codex -vet -debug -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | 47/47 passed (1.74 s, seed `224103320878816`); 0 leaks | `.raven/provider-isolation-review/test-codex-debug.log` |
| Negative dependency gate (disposable tree) | `deps.py codex --require agent --require process --require wire --forbid claude` with injected `codex/forbidden_edge_test.odin` importing `../claude` | `1` | Expected failure (`exit=1`): printed `forbidden claude` | `.raven/provider-isolation-review/extra-gates/neg-gate.log` |
| Full isolated driver trees (sibling physically absent) | In fresh `.raven/provider-isolation-review/extra-gates/iso-{claude,codex}` trees without sibling: build fixture, build replay, run `odin test <drv>`, build & run consumer, `otool -L` | `0` | `iso-claude`: fixture, replay, 74/74 tests (2.71 s, seed `224195361397619`), consumer ok, links only `/usr/lib/libSystem.B.dylib`; `iso-codex`: fixture, replay, 47/47 tests (2.45 s, seed `224200747145431`), consumer ok, links only `/usr/lib/libSystem.B.dylib` | `.raven/provider-isolation-review/extra-gates/iso-claude.log`, `.raven/provider-isolation-review/extra-gates/iso-codex.log` |
| Full repository suite | `mise run test` | `0` | All 12 tasks passed in `81.57s`: `verify:stop-traces` (`.raven/traces.0580847719`), `verify:packages`, `test:isolated`, `test:neutral`, `test:consumer` (44 partitions, 0 mismatches), `verify:saturation` (`Saturation.lean` 10/9, `Agent.lean` 103/70), `test:agent` (63/63 debug & speed), `test:process` (74/74 + consumer), `verify:turn` (6 `_run`, 100 replayed `.raven/traces.0514095774`, 1000-sample `safe`), `verify:claude` (`Claude.lean` 56/33, 11 `_run` + mutations, 100 replayed `.raven/traces.2036396214`, 1000-sample `safe`), `verify:codex` (`Codex.lean` 164/49, 24 `_run` + mutations, 100 replayed `.raven/traces.9349849031`, 1000-sample `safe`), `test:codex` (47/47 none & speed) | `.raven/provider-isolation-review/mise-test.log` |

---

## Independent Audit Summary

* **Package boundaries & ownership:** `process/` and `wire/` have zero project imports, `agent/` remains untouched, `claude/` and `codex/` import only `agent`, `process`, and `wire`, and `process.Child` is the sole owner of PID and parent pipe descriptors with private Darwin FFI in `process/sys_darwin.odin`.
* **Functional parity:** Claude and Codex preserve their distinct protocol semantics, request encoding, permission denials, fallback/completion rules, retry policies, and caller APIs. All previously removed `claude/` unit/differential/wipe tests are accounted for in `process/` and `wire/`.
* **Proof & model correspondence:** `claude/proofs/Claude.lean` (`acceptCount`, `take`, `remaining`, `add3`), `claude/driver.qnt`, `codex/proofs/Codex.lean`, and `codex/driver.qnt` continue to match their refactored call sites. `process/proofs/Stop.lean` and `process/stop.qnt` match `process/stop.odin` cleanly via `process/replay`, **except** where `process/child.odin` diverges from `stop_step` in the `.Overrun` `SIGKILL` loop (Finding 1) and in pre-`waitpid` `.Reap` / phantom `.Kill`+`.Reap` observer emissions on lost or failed reap (Finding 2).
* **Next step:** Resolve Findings 1 and 2 (and address or explicitly track Findings 3–5), update `process/implementation.md` and `process/tests.md` to reflect executed status, and re-run `mise run test` before approval.
