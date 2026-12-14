# Package `codex` Independent Review

**Verdict: CHANGES REQUESTED**

Scope: `codex/` only, independently verified against `agent/design.md` (protocol 1.0), `agent/session.odin`, `codex/design.md`, `ODIN-PACKAGES.md`, `.raven/reference/codex/*.rs` (Noko), `.raven/reference/{GatewayTurnLifetime,AgentGatewayACPV2Turn}.swift` (Riela), and `claude/` cleanup/memory-ownership patterns (`claude/wipe.odin`, `claude/options.odin`, `claude/session.odin`, `claude/sys_darwin.odin`). No source code or `mise.toml` was edited during this review.

The core driver design is well structured: direct macOS `posix_spawn` launch with `app-server`, explicit 5-variable environment allowlist (`HOME`, `CODEX_HOME`, `TMPDIR`, `LANG`, `LC_ALL`) with workspace isolation and no host credential discovery, fixed typed request IDs (`1..4`) armed only after full line writes, strict dual-identity (`threadId` + `turnId`) turn scoping with bounded early-notice queueing, explicit matching `turn/completed` (`status == "completed"`) terminal evidence, deterministic non-granting server-request denial, pure `core_step` shared with Quint replay, and a green suite across all 46 native/integration tests (`-debug`, `-o:none`, `-o:speed`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`), Lean 4 axiom-audited proofs, Quint `safe` checks, 24 fixed + 100 sampled ITF replays, both negative mutation checks, and full `mise run test`.

However, independent source and test inspection uncovered **four high-severity defects** (an unchecked allocator error that can panic on OOM plus `validate_turn` allocating outside turn `scratch`; signaling/reaping lost PIDs while silently discarding `reap_ok == false`; incomplete wiping of `h.arena` and `h.system_prompt`; and post-seal `PermissionDenied` emission on `enqueue_frame` failure plus missing cancellation polling inside coalesced-frame/early-drain/callback loops and outbox-mark corruption in `prompt_turn`), **four medium-severity defects**, and several lower-severity proof-scope and acceptance-matrix gaps that violate `codex/design.md` invariants.

---

## Actionable Findings

### 1. [High] Unchecked allocator error in `join_strings` (OOM crash / misclassified fault) and `validate_turn` allocating on global `context.allocator`

* **Where:** `codex/frames.odin:494-510` (`join_strings`), `569-585` (`map_note`), `761-767` (`handle_note`), `818-822` (`drain_early`); `codex/wire.odin:386-422` (`validate_turn`).
* **Violated invariants:**
  * `codex/design.md:79, 84-85`: *"Use ... message-free .OutOfMemory ... Check every allocation. Cleanup must work after allocation failure."*
  * `agent/design.md:169-170`: Caller owns the allocator; turn scratch allocations must come from `scratch`, never silently from global `context.allocator`.
* **Root cause:**
  1. `codex/frames.odin:498` calls `parts := make([]string, len(arr.items), a)`, discarding `#optional_allocator_error`. If `h.arena_alloc` returns `.Out_Of_Memory` for a nonempty `summary` or `content` reasoning array, `parts` is `nil` (`len == 0`) while `len(arr.items) > 0`, causing an out-of-bounds panic at line `503` (`parts[i] = it.text`).
  2. When `strings.join` fails on OOM (`frames.odin:505-508`), `join_strings` returns `("", false)`, which `map_note` returns as `ok = false` and `handle_note` (`frames.odin:763-765`) misclassifies as `.Protocol` (`P_BAD_FIELD`) instead of `.OutOfMemory`. Similarly, `drain_early` (`frames.odin:818-822`) misclassifies `claude.json_parse` returning `.Memory` as `.Protocol` (`P_MALFORMED`) rather than `.Memory` (compare `process_line` at `frames.odin:867-869`).
  3. In `codex/wire.odin:415-418`, `validate_turn` initializes a local `mem.Dynamic_Arena` with `mem.dynamic_arena_init(&arena)` (defaulting to global `context.allocator` instead of `scratch`), bypassing caller allocator ownership and failing-allocator sweeps on `a`, leaving escaped schema strings unwiped, contradicting its doc comment (*"without allocating"*), and misclassifying `fail == .Memory` as `.InvalidParams` (`wire.odin:419-420`).
* **Fix:**
  1. Capture and check the allocator error from `make([]string, ...)` in `join_strings`, and propagate OOM distinctly from malformed JSON types through `join_strings`, `map_note`, `handle_note`, and `drain_early` (latching `fault(h, .Memory, 0)` on OOM).
  2. Pass `scratch` into `validate_turn` and back the throwaway schema parse with `claude.Wipe_Arena` over `scratch` (or validate in a zero-allocation pass), returning `agent.Agent_Error{kind = .OutOfMemory}` when `fail == .Memory`.
  3. Extend `test_allocation_failure_sweep_never_leaks_or_orphans` (or add a dedicated sweep) to cover `output_schema_json` and completed `reasoning` arrays with `summary`/`content`.

---

### 2. [High] Lost PID is still signaled and reaped, and `reap_ok == false` is silently ignored as a clean close

* **Where:** `codex/turn.odin:58-79` (`check_exit`), `176-223` (`teardown`); `codex/options.odin:420-441` (`close_session`).
* **Violated invariants:**
  * `codex/design.md:82`: *"Never signal a released or lost PID. Preserve the primary outcome, report cleanup overrun separately via close_error .CloseTimeout."*
  * `codex/design.md:103`: *"Cleanup | TERM ignored, descendant holds pipe, stderr flood, lost status, injected timeout paired with success and failure | ... Distinct close diagnostic, no primary replacement."*
* **Root cause:**
  1. When `poll_exit_info(h.pid)` returns `.Lost` (non-`EINTR` `waitid` failure such as `ECHILD`), `check_exit` (`turn.odin:74-76`) transitions `h.core.exited = true` via `step(h, .Exit_Bad)` without recording that the PID is lost.
  2. `teardown` (`turn.odin:214`) unconditionally executes `claude.signal_group(h.pid, claude.SIGKILL)` even after `.Lost` (whether `.Lost` occurred in `pump` at `turn.odin:113`, in `teardown` at `turn.odin:187`, or during the overrun loop at `turn.odin:203-204`), risking signaling a recycled PID/process group.
  3. At `turn.odin:218-221`, `status, ok := claude.reap_child(h.pid); h.reap_ok = ok; step(h, .Reap)` advances `core.reaps` even when `ok == false`, and `h.reap_ok` is never checked in `close_session` (`options.odin:437-440`). A lost child status therefore returns a clean `Agent_Error{}` from `close_session` instead of a distinct close diagnostic.
* **Fix:**
  1. Record `pid_lost: bool` on `Handle` whenever `poll_exit_info` returns `.Lost`; once `h.pid_lost` is set, do not call `claude.signal_group` or `claude.reap_child` on `h.pid`.
  2. In `close_session` (`options.odin:437-440`), if `h.overrun` is false and `(h.pid_lost || (h.core.spawns > 0 && !h.reap_ok))`, return a distinct close error (e.g., `.Transport` with `claude.ECHILD`) without altering the primary turn outcome.
  3. Add unit/integration tests for lost child status and injected `CloseTimeout` paired with both a successful turn and a failed turn.

---

### 3. [High] Owned sensitive buffers are not wiped consistently (`h.arena`, `h.system_prompt`, `h.reasoned`, stack read buffers)

* **Where:** `codex/options.odin:72, 269-277, 333-334, 356-365`; `codex/frames.odin:684-694, 817, 857`; `codex/turn.odin:44, 84`; `codex/boundary_test.odin:1062-1083`.
* **Violated invariants:**
  * `codex/design.md:85`: *"wipe mutable environment, request, frame and decoded sensitive storage before reuse or release, including superseded allocations."*
  * Prompt requirement: *"Review existing claude driver cleanup and memory ownership techniques."* (`claude/wipe.odin`, `claude/options.odin:424`).
* **Root cause:**
  1. `Handle.arena` (`options.odin:72, 333`) uses `mem.Dynamic_Arena` instead of `claude.Wipe_Arena` (already exported by `../claude`). Every `free_all(h.arena_alloc)` (`frames.odin:817, 857`) and `mem.dynamic_arena_destroy(&h.arena)` (`options.odin:363`) therefore releases decoded JSON strings (assistant deltas, reasoning text, joined summaries, tool/request payloads) without zeroing them.
  2. `h.system_prompt` (`options.odin:270`) is cloned into `scratch` and never wiped in `release_handle` (`options.odin:356-365`) or on partial-allocation rollback at `options.odin:274-277` (unlike `claude/options.odin:424`). `h.reasoned` entries (`frames.odin:685`), `h.model`, `h.codex_home`, `h.thread_id`, and `h.turn_id` are likewise unwiped on release.
  3. Stack read buffers `buf: [READ_CHUNK]u8` in `drain_available` (`turn.odin:44`) and `pump` (`turn.odin:84`) hold raw stdout bytes without `defer mem.zero_explicit`.
  4. `test_wbuf_wipes_superseded_storage` (`boundary_test.odin:1062-1083`) never observes the freed/superseded allocation to verify it was zeroed before release—it checks only final buffer contents and `wb_clear`.
* **Fix:**
  1. Switch `Handle.arena` from `mem.Dynamic_Arena` to `claude.Wipe_Arena` (`claude.wipe_arena_init`, `claude.wipe_arena_allocator`, `claude.wipe_arena_destroy`).
  2. Wipe `h.system_prompt` (and `h.reasoned`, `h.thread_id`, `h.turn_id`, `h.codex_home`, `h.model`) in `release_handle` via `claude.wipe_string`, and wipe any already-cloned strings on `open_session` OOM rollback (`options.odin:269-277`).
  3. Add `defer mem.zero_explicit(raw_data(buf[:]), len(buf))` to `drain_available` and `pump`.
  4. Add explicit wiping tests (following `claude/regression_test.odin:249-340`) that retain a pointer/recording allocator to verify superseded `Wbuf` blocks, reset frame-arena blocks, and `h.system_prompt` are zeroed.

---

### 4. [High] Unchecked `enqueue_frame` failure emits `PermissionDenied` after seal; missing cancellation polling in `feed`/`emit_event`/`drain_early`/`drain_available`; `prompt_turn` error path can corrupt `h.marks`

* **Where:** `codex/frames.odin:676-681` (`emit_event`), `741-756` (`handle_request`), `811-831` (`drain_early`), `888-921` (`feed`); `codex/turn.odin:43-54` (`drain_available`), `90-92` (`pump`), `289-304` (`prompt_turn`).
* **Violated invariants:**
  * `codex/design.md:37`: *"Poll before launch, around bounded work and callbacks, on every pump iteration and before success. False emit seals the stream immediately. Once stopped, no more driver events or success."*
  * `codex/design.md:66`: *"Serialize whole frames without interleaving writes."*
* **Root cause:**
  1. In `handle_request` (`frames.odin:751-755`), `enqueue_frame(h, start, .Init, false)` returns `false` on outbox overflow (`P_OUTBOX`) or OOM after calling `fault(...)` (which stops and seals `h.core`). Because its return value is ignored, line `753` still runs `if .Emit_Denied in eff { emit_event(...) }`, delivering a `PermissionDenied` event **after the core is stopped and sealed**.
  2. `cancel_requested(h.cancel)` is polled only at the top of `pump` (`turn.odin:94`) and at `open_session`/`prompt_turn` entry/exit—never inside `emit_event`, `feed`, `drain_early`, or `drain_available`. If a single 16 KiB `read` contains coalesced frames (or `drain_early` replays up to 256 queued notices) and host cancellation trips during an earlier callback while the sink returns `true` (e.g., direct `codex.driver` use), subsequent events in that chunk or early queue are still emitted after cancellation.
  3. Because `pump(..., open_mode = true)` returns immediately upon reaching `.Ready` (`turn.odin:90-92`), an inbound server request arriving during negotiation (for example coalesced with reply `2`) can leave an unsent denial response in `h.outbox` with a live entry in `h.marks`. In `prompt_turn` (`turn.odin:289-303`), if `build_turn_start` fails on OOM or exceeds `frame_bytes`, lines `291-292` / `296-297` execute `wb_clear(&h.outbox); h.out_off = 0` without clearing `h.marks` or preserving the pre-existing frame, leaving stale `Mark` offsets pointing beyond `h.outbox.n`.
* **Fix:**
  1. In `handle_request` (`frames.odin:751`), check `if !enqueue_frame(h, start, .Init, false) { return }` before `emit_event`.
  2. Poll `cancel_requested(h.cancel)` (invoking `request_cancel(h)`) before and after `h.sink.emit` in `emit_event`, per line in `feed`, per notice in `drain_early` (keeping `early_pending` drained down to `0` while `.Settling` suppresses emission, or matching any clear in `machine.odin` and `driver.qnt`), and per read in `drain_available`.
  3. On `build_turn_start` failure/oversize in `prompt_turn`, zero only `h.outbox.data[start:h.outbox.n]` and restore `h.outbox.n = start` instead of wiping earlier frames and desynchronizing `h.marks` (and consider draining queued open-phase denial replies before returning from `open_session`).

---

### 5. [Medium] Post-exit drain aborts on `EINTR` and ignores unterminated stdout tails behind held pipes

* **Where:** `codex/frames.odin:924-949` (`read_once`); `codex/turn.odin:43-54` (`drain_available`), `58-79` (`check_exit`); `codex/options.odin:77`.
* **Violated invariant:**
  * `codex/design.md:81`: *"Retry EINTR within deadline, repoll EAGAIN... Drain already available complete frames within budget on HUP before classifying exit."*
* **Root cause:**
  1. `read_once` (`frames.odin:928, 944-946`) returns `false` on `EINTR` instead of retrying `c_read`, causing `drain_available` (`turn.odin:50`) to exit early and potentially drop buffered frames (such as `turn/completed`).
  2. `P_UNTERMINATED` (`if h.line.n > 0`) is checked only at EOF (`n == 0` at `frames.odin:935-937`). If a descendant holds stdout open (`group_holder`) after the leader exits mid-line, `drain_available` stops on `EAGAIN` (never seeing `n == 0`) and fails to classify the partial frame as `.Protocol` (`P_UNTERMINATED`).
  3. `h.exiting` (`options.odin:77`, `turn.odin:45`) is set and never read.
* **Fix:**
  1. Retry `c_read` on `EINTR` inside `read_once` (as in `claude/session.odin:205-214`).
  2. At the end of `drain_available`, if `h.core.phase != .Stopped && h.line.n > 0`, call `fault(h, .Protocol, P_UNTERMINATED)`. Remove unused `h.exiting`.
  3. Add a fixture test combining a held stdout pipe with an unterminated partial line on leader exit.

---

### 6. [Medium] Unbounded `h.reasoned` item-ID list (O(N²) scan) and uncompacted `h.outbox` growth under backpressure

* **Where:** `codex/frames.odin:96-108` (`enqueue_frame`), `483-490` (`reasoned_has`), `683-694` (`deliver`), `985-988` (`write_once`).
* **Violated invariant:**
  * `codex/design.md:85`: *"Bound queued replies, item counts and parser storage independently."*
* **Root cause:**
  1. `h.reasoned` has no item-count limit and uses linear lookup (`reasoned_has`). A stream of small reasoning deltas with unique `itemId`s well within the 64 MiB session budget grows `h.reasoned` arbitrarily and degrades to quadratic scan time.
  2. `h.outbox` resets only when `h.out_off >= h.outbox.n` (`frames.odin:985`). Under slow pipe draining with continuous inbound server requests, `h.outbox.n` grows monotonically even though `enqueue_frame` (`frames.odin:98`) bounds only `end - h.out_off`, causing unnecessary buffer growth and full-buffer copies.
* **Fix:**
  1. Bound `len(h.reasoned)` with an explicit constant (failing closed with `.Protocol` on overflow, or rejecting excess distinct items) and wipe entries in `release_handle`.
  2. Compact `h.outbox` when `h.out_off` advances past a threshold (shift remaining bytes to offset `0`, zero the vacated tail with `mem.zero_explicit`, and adjust `h.marks` offsets).

---

### 7. [Medium] Admission checks `c_access(..., X_OK)` without `file_type` (`S_IFREG` / `S_IFDIR`)

* **Where:** `codex/options.odin:225-230` (`open_session`).
* **Violated invariant:**
  * `codex/design.md:23, 79`: Invalid executable or working directory paths must be rejected before spawn as `.InvalidParams`.
* **Root cause:**
  `c_access(exe, X_OK) == 0` succeeds for a directory (e.g., `/tmp`), and `c_access(cwd, X_OK) == 0` succeeds for an executable regular file (e.g., `/usr/bin/true`). Both pass admission, allocate the handle and pipes, call `posix_spawn`, and fail as `.Process` (`EACCES` / `ENOTDIR`) instead of `.InvalidParams`. `claude.file_type` (`S_IFREG`, `S_IFDIR`) is already public in `../claude` (`claude/sys_darwin.odin:72`) and used by `claude/options.odin:255, 376`.
* **Fix:**
  Check `kind, ok := claude.file_type(exe); !ok || kind != claude.S_IFREG || claude.c_access(exe, claude.X_OK) != 0` and `kind, ok := claude.file_type(cwd); !ok || kind != claude.S_IFDIR || claude.c_access(cwd, claude.X_OK) != 0` (and preflight `len(config.working_dir) < claude.PATH_MAX_BYTES` and `len(config.system_prompt) < limits.frame_bytes` before allocating copies). Add tests rejecting a directory executable and a regular-file `working_dir` with `.InvalidParams` and `spawns == 0`.

---

### 8. [Medium] Minor protocol and state-machine edge cases (`spawn_session` disabled step, banner whitespace check, post-init blank lines, request `params`/conflict handling)

* **Where:** `codex/options.odin:392-400` (`spawn_session`); `codex/frames.odin:296-297` (`decode_envelope`), `741-756` (`handle_request`), `838-852` (`process_line`).
* **Details:**
  1. **Disabled core step on pre-spawn cancel (`options.odin:397-398`):** `request_cancel(h)` transitions `Fresh -> Stopped`, and line `398` immediately calls `step(h, .Spawn_Fail)`, which is disabled in `.Stopped` (`h.rejects += 1`). Remove `step(h, .Spawn_Fail)` on the cancel branch.
  2. **Leading-whitespace JSON misclassified as startup banner (`frames.odin:842-852`):** Before initialization, `line[0] != '{' && line[0] != '['` does not skip leading ASCII whitespace, so `  {"id":1,"result":{}}` or `  {malformed}` is silently dropped as a banner instead of parsed/rejected.
  3. **Blank lines accepted after initialization (`frames.odin:838-840`):** Empty lines are ignored in every phase, whereas `codex/design.md:41` specifies *"Ignore blank lines and bounded plain startup banners only before initialization."*
  4. **Server request `params` & alias conflict (`frames.odin:296, 742-744`):** `decode_envelope` accepts non-object/non-null `params` (e.g., `"params": 123`), and `handle_request` ignores `scope == .Conflict` instead of failing `.Protocol` per `codex/design.md:33` (*"Conflicting aliases are malformed"*). Also note that requests arriving during `.Starting` are answered immediately without queuing a `PermissionDenied` display record for post-binding delivery (`codex/design.md:34`).
* **Fix:**
  Remove the disabled `step(h, .Spawn_Fail)` after `request_cancel(h)`; trim leading ASCII spaces before checking `'{'`/`'['` in banner detection; restrict empty-line skipping to pre-initialization if enforcing `design.md:41` strictly; reject non-object/non-null `params` and conflicting aliases on server requests with `.Protocol`.

---

### 9. [Low] Formal proof correspondence, model-scope, and diagnostic-code gaps

* **Where:** `codex/proofs/Codex.lean:18-261`; `codex/driver.qnt:89, 214-221, 276-292`; `codex/frames.odin:21-22`; `codex/wire.odin:452-490`.
* **Details:**
  1. **Lean proof scope (`Codex.lean` vs `codex/design.md:108`):**
     * `admit` (`Codex.lean:25-28`) proves typed-ID matching over `Nat`, but does not model **pending phase** (`Init`/`Thread`/`Starting`/`Settling`), **direction** (reply vs server request), or **well-formedness** (`Shape.Result`/`Error` vs `Both`/`Neither`), which `design.md:108` requested.
     * `matchScope` (`Codex.lean:86-88`) proves `Option Nat` equality, omitting `Conflict` and `Candidate`.
     * `S` / `Step` (`Codex.lean:123-171`) models only `pending ∈ {0, 3}` (omitting handshake IDs `1`, `2`, interrupt `4`, `Settling`, and `early` queue); `unknown_after_failure` (`Codex.lean:225`) states `ht : s.terminal = 0` rather than `s.terminal = 0 ∨ s.terminal = 4` (even though `definitive` excludes `4`); and `O` / `release_once` (`Codex.lean:244-261`) is decoupled from `S`.
  2. **Quint model (`driver.qnt`):**
     * No `progress` invariant (unlike `claude/driver.qnt`) and no `do_reply_neither` action (even though `reply_step` handles `"neither"` at line `89`).
     * `mise.toml:120-125` runs `codex/replay --mutate-reaps "$@"` over all 24 traces in one invocation (stopping on the first mismatch). Per-trace verification confirms `--mutate-reaps` catches 22/24 traces (the two non-decided traces `collision_pending_run` and `foreign_only_run` do not set `c.done`, as noted in `implementation.md:40`) while `--mutate-correlation` catches 24/24.
  3. **Unused/unpopulated diagnostic codes & pre-sizing:**
     * `P_RESULT :: 19` (`frames.odin:21`) is unused, and protocol faults triggered inside `core_step` (`Both`/`Neither`, invalid `check_result`, alias `Conflict`, early-count overflow) leave `h.fail_code == 0`.
     * `build_turn_start` (`wire.odin:452`) grows `h.outbox` dynamically rather than pre-sizing encoded input (`design.md:85`), and deadline calculations (`options.odin:298`, `turn.odin:310`, `frames.odin:54`) use raw `+` instead of `claude.add_checked`.
     * `claude.valid_model` (`options.odin:161`, `wire.odin:403`) rejects `/` in model IDs (stricter than `design.md:51` *"Reject blank-only models and invalid UTF-8"*).

---

### 10. [Low] Offline acceptance-matrix test gaps and stale status docs

* **Where:** `codex/integration_test.odin`, `codex/boundary_test.odin`, `codex/tests/fixture/main.odin`, `codex/implementation.md`, `codex/tests.md`.
* **Acceptance-matrix gaps (`codex/design.md:91-104`):**
  1. **No synthetic parent sentinel in `cfg.env`:** `config_for` (`integration_test.odin:66-75`) supplies only `HOME` and `CODEX_HOME`, so no test proves the driver actually strips ambient entries (e.g., `OPENAI_API_KEY`, `PATH`, synthetic sentinel) from `cfg.env` before `posix_spawn`.
  2. **No FD-baseline / CLOEXEC check:** Neither `integration_test.odin` (parent FD count before/after) nor `fixture/main.odin` (child inherited FD check) verifies descriptor hygiene.
  3. **Missing lifecycle & error scenarios:** No tests for cancellation **during open** (post-spawn), cancellation while **awaiting reply 3** in integration, **blocked write / short write / `EPIPE`**, **interrupt reply alone** (reply `4` without terminal -> settle timeout -> `unknown_outcome = true`), server request arriving **during `.Settling`**, `cfg.retry.max_attempts = 10` (verifying zero retries), `effort_override = .None` overriding `config.effort = .High`, **split synthetic secrets** across `item/agentMessage/delta` through `agent.run_turn`, or **JSON depth ±1 (64/65)**.
  4. **Dead fixture scenario & partial assertions:** `fixture/main.odin:477-482` defines `early_overflow` (emitting only 5 lines vs `EARLY_MAX_DEFAULT = 256`), which is never called by `integration_test.odin`. `test_stream_shapes_all_complete_with_expected_text` (`integration_test.odin:228-252`) does not assert the `ThinkingDelta` events in the `reasoning` scenario.
  5. **Stale docs:** `codex/implementation.md:3` still states *"Status: written, NOT compiled, NOT run"*, and `codex/tests.md:18, 40` still marks mutation runs as unconfirmed.

---

## Independent Verification Evidence

All commands were executed in the foreground from `.` with complete logs preserved under `.raven/codex-review/` (and `.raven/review-*.log`). No live provider calls, network access, or credential files were touched.

| Check | Command | Exit | Bounds / Seed / Backend / Details | Log Path |
|---|---|---:|---|---|
| `odin check -vet` | `mise exec -- odin check codex -no-entry-point -vet` | `0` | Odin `dev-2026-12`, `-vet`, 0 warnings | `.raven/codex-review/odin-check-vet.log` |
| Fixture build | `mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-review/codex-fixture` | `0` | Odin `dev-2026-12`, `-vet`, 0 warnings | `.raven/codex-review/fixture-build.log` |
| `mise run test:codex` (`-o:none` & `-o:speed`) | `mise run test:codex` | `0` | 46/46 passed in `-o:none` (2.54s, seed `222018183831498`) and `-o:speed` (1.89s, seed `222105993794789`), 1 thread, `FAIL_ON_BAD_MEMORY=true`, 0 leaks | `.raven/review-test-codex.log` |
| `odin test` (`-debug`) | `mise exec -- odin test codex -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/codex-review/codex-debug` | `0` | 46/46 passed (1.99s, seed `222288165025003`), 1 thread, 0 warnings, 0 mem issues | `.raven/codex-review/odin-test-debug.log` |
| `mise run verify:codex` (Lean, Quint, replay, mutations) | `mise run verify:codex` | `0` | Lean: 164 decls, 49 theorems, axioms `propext`/`Classical.choice`/`Quot.sound`; Quint: 24/24 `_run` passed, 24 replayed, 100 sampled traces (`seed=12345`, `max-steps=60`, `typescript`, `.raven/traces.3885814986`), `quint run --invariant=safe` 1000 samples × 60 steps (`seed=0x3039`) 0 violations; both mutation runs exited 1 with `mismatch` | `.raven/codex-review/verify-codex.log` |
| Replay build | `mise exec -- odin build codex/replay -vet -vet-packages:main -out:.raven/codex-review/codex-replay` | `0` | Odin `dev-2026-12`, `-vet -vet-packages:main`, 0 warnings | `.raven/codex-review/replay-build.log` |
| Fixed ITF replay & per-trace mutations | `codex-replay` on all 24 `*_run.itf.json` (plain, `--mutate-reaps`, `--mutate-correlation`) | `0` / `1` | Plain: 24/24 passed; `--mutate-reaps`: 22/24 rejected (2 non-decided traces unaffected); `--mutate-correlation`: 24/24 rejected | `.raven/codex-review/replay-fixed.log`, `.raven/codex-review/replay-mutations.log` |
| Package boundary check (`agent`) | `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py agent --forbid claude --forbid codex` | `0` | `agent` pulls in neither `claude` nor `codex` | `.raven/codex-review/deps-agent.log` |
| Package boundary check (`codex`, extraction target) | `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py codex --require agent --forbid claude` | `1` | Expected per `ODIN-PACKAGES.md`: `codex` currently imports `../claude` under the no-edits-to-other-packages constraint | `.raven/codex-review/deps-codex.log` |
| Full repository suite | `mise run test` | `0` | All tasks passed in 128.72s (`test:consumer`, `verify:saturation`, `test:agent`, `test:process`, `verify:turn`, `verify:claude`, `verify:codex`, `test:codex`) | `.raven/codex-review/mise-test.log` |

---

## Independent Audit Summary

* **Functional parity & isolation:** `codex.driver(options)` conforms to `agent.Driver` (`nil` `wait`) and rejects unsupported capabilities (`arguments`, `provider_name`, `base_url`, `api_key_env`, `session_reuse`, `vendor_session_id`, tools, ask permissions, web search, missing `trusted_profile`) before spawn. No host login state, credential files, shell, PATH lookup, or live network calls exist. Handshake (`initialize` -> `initialized` -> `thread/start` -> `turn/start`), typed IDs (`1..4`), dual-identity scoping, explicit `turn/completed` completion, usage replacement without synthesis, and deterministic server-request denials match `codex/design.md` and `.raven/reference/codex/*.rs` / `AgentGatewayACPV2Turn.swift` / `GatewayTurnLifetime.swift`, subject to Findings 1–8 above.
* **Proof & model correspondence:**
  * `codex/proofs/Codex.lean` compiles cleanly with standard axioms only (164 decls, 49 theorems) and matches `boundary_test.odin`'s reply/scope vectors, while covering a smaller abstract slice than `machine.odin` (omitting phase/direction/shape in `admit`, handshake/interrupt phases, and `Conflict`/`Candidate`; see Finding 9).
  * `codex/driver.qnt` matches `codex/machine.odin` across all 41 state fields and 27 core operations (replayed cleanly across 24 fixed and 100 sampled traces with verified negative mutations), proving the pure transition invariants separately from codecs, FFI, allocator handling, and OS teardown (where Findings 1–8 live).
* **Ownership, cleanup & tests:** Native and integration suites pass cleanly with zero leaks under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and child process-group termination + reaping is verified for `term_ignored`, `group_holder`, `stderr_flood`, and `cancel_ignored`. Resolving Findings 1–4 (OOM safety + scratch ownership, lost-PID hygiene + `reap_ok` reporting, `Wipe_Arena` + sensitive-buffer wiping, and sealed-emit / cancel-polling / outbox-mark fixes) and Findings 5–8 is required before approval.
