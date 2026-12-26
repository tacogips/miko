# Package `claude` Independent Review

**Verdict: CHANGES REQUESTED**

Scope: `claude/` only, reviewed against `agent/design.md` (protocol 1.0), `claude/design.md`, `.raven/reference/claude.rs` (Noko), and `.raven/reference/{GatewayTurnLifetime,GatewayPermissionDelegate,AgentGatewayACPV2Turn,AgentGatewayNodeAdapter}.swift` (Riela). No source code was edited during this review.

The core driver architecture—direct Darwin `posix_spawn` launch without a shell, explicit five-variable environment allowlist, stdin-only prompt/system delivery, fixed tool-less argument profile, bounded incremental framing, strict JSON parser, Darwin `F_SETNOSIGPIPE` writer, Lean arithmetic proofs, and all 73 Odin unit/differential/boundary/allocation/integration tests plus 100-trace ITF replay—is solid. (Note: an initial compile error in `integration_test.odin:96` referencing `testing.log` was fixed concurrently by the coordinator before the final test and replay runs.) However, independent verification and source inspection uncovered **three high-severity defects** (including a live Quint `progress` invariant violation in `driver.qnt` / `life.odin`), **three medium-severity defects**, and several lower-severity gaps that violate `claude/design.md` invariants.

---

## Actionable Findings

### 1. [High] Closed session is not terminal in `driver.qnt` and `life.odin` (`progress` invariant violation and retry-after-close)

* **Where:** `claude/driver.qnt:86-87` (`g_retry`), `136` (`e_close`), `175-188` (`safe`), `198` (`progress`); `claude/life.odin:293-308` (`life_step` `.Retry`/`.Close`), `314-327` (`life_safe`).
* **Evidence:** Running `quint run claude/driver.qnt --invariant=progress --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript` **failed with exit code `1`** (`❌ progress`, reproducible with `--seed=0x3207`, full trace in `.raven/claude-review/quint-progress-trace.log`).
* **Violated invariants:**
  * `claude/design.md:98`: *"Close invalidates the handle."*
  * `claude/design.md:198-199`: *"no terminal ownership. Check progress separately."*
  * `agent/design.md:155`: *"Terminal: Return exactly one outcome after cleanup. No callbacks, pending work or retained session references."*
* **Root cause:**
  `e_close` (`driver.qnt:136`) and `life_step(.Close)` (`life.odin:303-308`) set `closes = 1` and `phase = .Closed` without clearing `retryable` (or `done`), while `g_retry` (`driver.qnt:86-87`) and `life_step(.Retry)` (`life.odin:293-294`) check only `done && retryable && retries < MAX_RETRIES && !cancelled`.
  1. Starting from `init`, take `setup_fail -> finish` (`done = true, retryable = true`) -> `close` (`closes = 1, phase = "Closed"`).
  2. `retry` is still enabled in `"Closed"`. Taking `retry` transitions `"Closed" -> "Ready"` while preserving `closes = 1` and incrementing `retries = 1`.
  3. The session then executes `spawn` on an already-closed handle, finishes in `phase = "Reaped"` with `closes = 1`, and **deadlocks** because `g_close` requires `closes == 0`.
* **Fix:**
  1. Require `phase != "Closed"` and `closes == 0` in `g_retry` (`driver.qnt:86-87`) and `l.phase != .Closed && l.closes == 0` in `life_step(.Retry)` (`life.odin:293-294`), and clear `retryable = false` on `.Close`.
  2. Strengthen `safe` (`driver.qnt:175-188`) and `life_safe` (`life.odin:314-327`) with `closes == 0 || phase == .Closed` so a closed session can never re-enter an active phase.
  3. Re-run `quint run claude/driver.qnt --invariant=progress` and `safe`, and add a regression test in `claude/life_test.odin` asserting `run_ops({.Init, .Setup_Fail, .Finish, .Close, .Retry})` returns `false`.

---

### 2. [High] 128 KiB `argv`/`envp` storage limit is not enforced before allocating OS copies in `open_session`

* **Where:** `claude/options.odin:306-364` (`open_session`); `claude/request.odin:140-142` (`build_argv`).
* **Violated invariant (`claude/design.md:85-86`):**
  *"Cap total argv and envp storage including terminators at 128 KiB and entries at 256 **before allocating OS copies**."*
* **Root cause:**
  * `open_session` sums `bytes` for allowed environment entries (`options.odin:324-332`), but never compares `bytes + size_of(cstring)` against `ARG_ENV_BYTES_LIMIT` (128 KiB) before allocating `envp_buf`, `strings.concatenate({names[i], "=", values[i]}, scratch)`, and `to_cstr(entry, scratch)` (`options.odin:334-348`).
  * Likewise, `options.odin:306` allocates `to_cstr(config.executable, scratch)` without checking `len(config.executable)` against `ARG_ENV_BYTES_LIMIT`.
  * Passing a multi-megabyte `PATH`/`HOME`/`TMPDIR`/`LANG`/`LC_ALL` value or `executable` allocates megabytes of OS copies (and double-allocates every env entry via `strings.concatenate` + `to_cstr`), succeeds `open_session`, and only fails later in `prompt_turn -> build_argv` (`request.odin:140`).
* **Fix:**
  Compute the executable + fixed-argv floor + `envp` byte total (including both NULL terminators) in `open_session` and return `.InvalidParams` before calling `to_cstr`, `make`, or `strings.concatenate`. Allocate each `name=value\0` buffer directly in one allocation instead of two. Add a boundary test in `claude/options_test.odin` or `claude/boundary_test.odin` verifying oversized env values fail at `open_session` without large scratch allocations.

---

### 3. [High] Unterminated stdout tail is ignored on held pipes (no EOF), allowing trailing garbage after `result` to succeed

* **Where:** `claude/session.odin:200-210` (`read_once`), `248-258` (`drain_available`), `404-430` (`decide`).
* **Violated invariants (`claude/design.md:154, 169`):**
  *"Reject unterminated tails, blank lines, malformed JSON..."* and *"unexpected record after result -> Fail .Protocol."*
* **Root cause:**
  * `P_UNTERMINATED` (`if len(r.frame) > 0 && !r.failed`) is checked **only** inside `read_once` when `c_read` returns `0` (EOF) (`session.odin:200-205`).
  * When a residual process-group member keeps stdout open after the leader exits (such as `group_holder`), `drain_available` terminates on `EAGAIN` (never `n == 0`), `cleanup_child` closes `r.out_rd` and kills the group, and `decide` runs without ever checking `len(r.frame) > 0`.
  * Consequently, if the leader emits a valid `result` line followed by unterminated trailing bytes (for example `{"type":"result",...}\n{"type":"result"` without a newline) while a descendant holds stdout open, `decide` returns **success**.
  * Additionally, in `read_once` (`session.odin:208-210`), `EINTR` returns `false`, causing `drain_available` (`session.odin:254`) to abort immediately instead of retrying `EINTR` and potentially dropping buffered frames still in the pipe.
* **Fix:**
  1. Check `if len(r.frame) > 0` in `decide` (after `r.failed`, `!r.reaped_ok`, and `!clean`, or at the end of `drain_available` when `r.exited && !r.failed`) and fail with `.Protocol` / `P_UNTERMINATED`.
  2. Retry `EINTR` in `read_once` (or loop around `c_read` while `e == EINTR`) so signals cannot truncate post-exit draining.
  3. Add a fixture/process test combining a held stdout pipe with an unterminated tail after `result` and assert `.Protocol` (`P_UNTERMINATED`).

---

### 4. [Medium] Cancellation is not polled during `feed` / `emit` / `drain_available`, and post-snapshot cancellation desynchronizes `Life`

* **Where:** `claude/frames.odin:150-168` (`emit`, `deny`), `174-211` (`feed`); `claude/session.odin:248-258` (`drain_available`), `450-456` (`decide`).
* **Violated invariants (`claude/design.md:134-135, 166`; `agent/design.md:157`):**
  *"Check cancellation before spawn, around callbacks and before commit."* / *"Emit one fixed PermissionDenied if still live, fail .UnsupportedCapability and stop."*
* **Root cause:**
  1. `pump` checks `cancel_requested(r.cancel)` only at the top of its `poll` loop (`session.odin:271`). Neither `emit`, `feed`, nor `drain_available` polls `cancel_requested(r.cancel)`. If a single 16 KiB `read` (or up to 512 KiB in `drain_available`) contains coalesced frames and the cancel token becomes true during an earlier callback (while the sink returns `true`, or when invoking `claude.driver` directly without `agent.run_turn`'s `core_emit` wrapper), the driver continues emitting subsequent frames—including `PermissionDenied` inside `deny`—until the chunk or drain finishes.
  2. In `decide` (`session.odin:454-456`), if `r.sink.emit(..., .ResponseSnapshot)` returns `true` and `cancel_requested(r.cancel)` then trips at line `454`, `decide` calls `fail(r, .Cancelled, 0, "cancelled", false)` **without** calling `latch(r, .Cancelled, 0, "cancelled", .Cancel)`. `life_apply(r, .Finish)` therefore executes with `r.life.cancelled == false && r.life.failed == false` and sets `r.life.success = true` while `decide` returns `.Cancelled`.
* **Fix:**
  1. Poll `cancel_requested(r.cancel)` inside `emit` (before and after invoking `r.sink.emit`) and in the `feed` and `drain_available` loops, latching `.Cancelled` / `.Cancel` immediately when set.
  2. Call `latch(r, .Cancelled, 0, "cancelled", .Cancel)` before `fail(...)` at `session.odin:454-456`.
  3. Add a unit test exercising `feed`/`emit` directly with coalesced frames where the sink sets `cancel = true` while returning `true`, verifying no subsequent event is delivered.

---

### 5. [Medium] Owned sensitive buffers are not consistently wiped before release

* **Where:** `claude/options.odin:355, 370-380` (`h.system_prompt`, `close_session`); `claude/request.odin:104-118` (`instructions`, failed `buf`); `claude/frames.odin:227, 601` (`r.arena`, `r.result_text`); `claude/session.odin:87-88, 462` (`r.arena`, `out_text`).
* **Violated invariant (`claude/design.md:101`; `agent/design.md:172`):**
  *"Reuse bounded frame storage and wipe owned sensitive buffers before release."*
* **Root cause:**
  While `req` (`session.odin:38`) and the current backing buffers of `r.frame`, `r.text`, and `r.snap` (`session.odin:99-101`) are wiped via `mem.zero_explicit`, several other scratch-owned buffers holding prompt, system, or model text are never wiped:
  * `h.system_prompt` (`options.odin:355`) is never wiped in `close_session`.
  * `instructions` (`request.odin:104`, `"Instructions:\n" + h.system_prompt`) is never wiped after JSON encoding.
  * In `build_request` (`request.odin:113-118`), if encoding fails on OOM or exceeds `frame_cap`, `buf` already contains encoded `system_prompt` and `prompt` bytes and is abandoned without wiping (the `defer mem.zero_explicit` in `session.odin:38` is only registered on success).
  * `r.result_text` (`frames.odin:601`) is cloned into `scratch` and then cloned a second time into `out_text` (`session.odin:462`) without wiping the superseded `r.result_text`, and per-frame decoded JSON strings in `r.arena` are released by `free_all` / `dynamic_arena_destroy` without wiping.
* **Fix:**
  Wipe `h.system_prompt` in `close_session`, stream `"Instructions:\n"` and `h.system_prompt` directly into `put_json_string` (or wipe `instructions` via `defer`), wipe `buf` on every error exit of `build_request`, avoid or wipe the duplicate `r.result_text` copy (keeping only `out_text` intact through `close` per `agent/design.md:170`), and wipe or zero frame arena blocks before `free_all`/`destroy`.

---

### 6. [Medium] Malformed field types on recognized fields and one `make` allocator error are silently ignored in `frames.odin`

* **Where:**
  * `claude/frames.odin:419` (`on_assistant`): `joined := make([dynamic]u8, 0, 64, r.arena_alloc)` discards `#optional_allocator_error`. Under an empty `content: []` array or a non-sticky failing allocator, OOM is silently swallowed rather than latching `.OutOfMemory`.
  * `claude/frames.odin:323` (`on_system`: `subtype`), `346` (`on_stream_event`: `ev.type`), `362` (`on_stream_event`: `delta.type`), `418` (`on_assistant`: `content`), `452` (`on_assistant`: `usage`), `508` (`on_result`: `permission_denials`), `543` (`on_result`: `usage`), `550` (`on_result`: `output_tokens_details`): non-null values of the wrong JSON type are silently ignored instead of rejected with `.Protocol`, contrary to `claude/design.md:155` (*"Reject ... invalid field types"*).
  * Notably, a malformed `"permission_denials": {"tool": "Bash"}` or `"permission_denials": true` on a `result` frame is silently treated as having no denials.
* **Fix:**
  Check the allocator error on `make([dynamic]u8, 0, 64, r.arena_alloc)` at `frames.odin:419` and latch `.OutOfMemory`. For each recognized field above, permit absent or `.Null` (where optional) and fail with `protocol(r, P_BAD_FIELD, ...)` (or `P_USAGE` for `usage`/`output_tokens_details`) on any other unexpected JSON kind.

---

### 7. [Low] Path/process edge cases, proof/model fidelity notes, test coverage gaps, and stale command docs

* **`PATH` and `working_dir` file-type checks (`claude/options.odin:222-235, 316`):**
  * `resolve_claude` checks only `c_access(cs, X_OK) == 0`; a directory named `claude` in an earlier `PATH` component satisfies `X_OK` and stops the search instead of skipping non-regular files (noted in `implementation.md:99`). It also stops on the first hit without validating later `PATH` components (`integration_test.odin:368`); validate all `PATH` components if `design.md:31-32` requires rejecting any malformed `PATH` up front.
  * `open_session` checks `working_dir` with `c_access(cwd, X_OK) != 0` (`options.odin:316`), which accepts an executable regular file (e.g., `/usr/bin/true`) and defers failure to `posix_spawn` (`ENOTDIR` as `.Process`) instead of `.InvalidParams`. Use `stat` to verify `!S_ISDIR` (for `claude`) and `S_ISDIR` (for `working_dir`).
* **Post-result grace timeout checked before `check_exit` (`claude/session.odin:279-289`):**
  `pump` checks `now >= r.grace_end_ms && !r.exited` (line `282`) before calling `check_exit(r)` (line `286`), so a child that already exited cleanly right as `grace_end_ms` expires can be falsely timed out. Poll `check_exit(r)` before checking grace/deadline expiration.
* **`Run.life_rejects` unasserted & proof/model scope notes (`claude/frames.odin:51, 96-100`; `claude/proofs/Claude.lean:12-13`):**
  * `r.life_rejects` is incremented on rejected `life_step` calls but never asserted anywhere.
  * Because `session.odin` creates a fresh `Run` (and fresh `Life`) per `prompt_turn`, `life_step(.Retry)` and `life_step(.Close)` are only exercised by `driver.qnt`, `replay`, and `life_test.odin` (not by `session.odin`/`options.odin`, which rely on `agent` core and `Handle.closed`).
  * In `Claude.lean:12-13`, `acceptCount` omits the `used > cap` guard from its `def` (so `acceptCount 6 0 5 = some 6` in Lean vs `false` in `bounds.odin:10`), relying on the `hu : used ≤ cap` hypothesis on `accept_le`/`accept_exact`. Encoding `if used ≤ cap ∧ n ≤ cap - used` would match `bounds.odin` unconditionally.
* **Acceptance-matrix coverage gaps (`claude/design.md:228-231`):**
  * No test exercises `Handle.setup_hook` to verify transient pre-spawn `.Transport` retry through `agent.run_turn` (and verify retry stops after 1 byte written or 1 usage event).
  * No test covers `prompt` after `close` (should return `.Internal`), `resolve_claude` under allocation failure, or a full-stdin-pipe (> 64 KiB) concurrent stdout/stdin exchange without deadlock.
  * `integration_driver_allocates_only_from_the_turn_scratch` (`integration_test.odin:243-263`) wraps the `Dynamic_Arena` backing allocator in a `Tracking_Allocator` rather than replacing `context.allocator`; leak hygiene on `context.allocator` is instead proven by `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
* **Stale docs and broken default `quint test` command:**
  * `claude/design.md:241`, `claude/implementation.md:144`, and `claude/driver.qnt:12` list `quint test claude/driver.qnt` without `--match '_run$'`, which exits `1` (`error: no tests matched`) under Quint 0.35.0. Update them to `--match '_run$'` (matching `mise.toml:91`).
  * `claude/implementation.md` and `claude/tests.md` still claim nothing was compiled or run; update once fixes are verified.
  * Internal symbols (`Handle`, `Run`, `Json`, `Stream_Counters`, `open_session`, `c_poll`, etc.) are package-exported rather than `@(private = "package")` / `@(private = "file")`; only `Options`, `driver`, and the `Life` symbols needed by `claude/replay` need package visibility.

---

## Independent Verification Evidence

All commands were executed in the foreground from the repository root with complete logs saved under `.raven/claude-review/`.

> **Concurrent-edit note:** On the initial run (`06:54–06:56`), `odin check`, `odin test`, `tests/process`, and `claude/replay` all exited `1` at `claude/integration_test.odin(96:3)` (`'log' is not declared by 'testing'`). At `06:58`, the coordinator updated `claude/integration_test.odin:97` to `fmt.eprintln(...)`, and all Odin checks were re-run to completion. Both initial and post-fix logs are preserved below.

| Check | Command | Exit | Bounds / Seed / Backend | Log Path |
|---|---|---:|---|---|
| `odin check -vet` (initial) | `mise exec -- odin check claude -vet -no-entry-point` | `1` | Failed at `integration_test.odin:96:3` (`testing.log`) | `.raven/claude-review/odin-check-vet.log` |
| `odin check -vet` (post-fix) | `mise exec -- odin check claude -vet -no-entry-point` | `0` | Odin dev-2026-12, `-vet` | `.raven/claude-review/odin-check-vet-2.log` |
| Fixture build | `mise exec -- odin build claude/tests/fixture -vet -out:.raven/claude-fixture` | `0` | Odin dev-2026-12, `-vet` | `.raven/claude-review/fixture-build-2.log` |
| `odin test` (debug) | `mise exec -- odin test claude -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-review/claude-tests-debug` | `0` | 73/73 passed (2.12s), 10 threads, 0 mem issues, seed `220453998621983` | `.raven/claude-review/odin-test-debug-2.log` |
| `odin test` (speed) | `mise exec -- odin test claude -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/claude-review/claude-tests-speed` | `0` | 73/73 passed (1.08s), 10 threads, 0 mem issues, seed `220495010636534` | `.raven/claude-review/odin-test-speed-2.log` |
| `odin test` (single-thread FD checks) | `mise exec -- odin test claude -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=claude.integration_many_turns_of_every_outcome_leak_nothing,claude.integration_one_session_serves_repeated_attempts -out:.raven/claude-review/claude-tests-fd` | `0` | 2/2 passed (1.48s), 1 thread, 0 FD leaks, 0 mem issues, seed `220497818578123` | `.raven/claude-review/odin-test-fd-2.log` |
| Consumer `tests/process` (`-o:none`) | `mise exec -- odin build tests/process -vet -o:none -out:.raven/claude-review/consumer-none` + run against fixture `ok` and `ignore_term` | `0` / `0` | Both scenarios passed within 15s timeout | `.raven/claude-review/consumer-build-none-2.log`, `.raven/claude-review/consumer-run-none.log` |
| Consumer `tests/process` (`-o:speed`) | `mise exec -- odin build tests/process -vet -o:speed -out:.raven/claude-review/consumer-speed` + run against fixture `ok` and `ignore_term` | `0` / `0` | Both scenarios passed within 15s timeout | `.raven/claude-review/consumer-build-speed-2.log`, `.raven/claude-review/consumer-run-speed.log` |
| Lean `Claude.lean` | `mise exec -- .raven/raven lean prove claude/proofs/Claude.lean` | `0` | 54 declarations, 31 theorems; axioms: `propext`, `Classical.choice`, `Quot.sound` (no `sorry`/`admit`/`native_decide`) | `.raven/claude-review/lean-claude.log` |
| Quint check | `mise exec -- .raven/raven quint check claude/driver.qnt` | `0` | Quint 0.35.0 | `.raven/claude-review/quint-check.log` |
| Quint fixed runs (`_run$`) | `mise exec -- quint test claude/driver.qnt --match '_run$' --backend typescript --seed=12345 --out-itf '.raven/claude-review/{test}.itf.json'` | `0` | 10/10 passed, backend `typescript`, seed `12345` | `.raven/claude-review/quint-test-runs.log` |
| Quint default tests (no `--match`) | `mise exec -- quint test claude/driver.qnt --backend typescript --seed=12345` | `1` | `error: no tests matched` (expects `*Test`; see Finding 7) | `.raven/claude-review/quint-test-default.log` |
| Quint invariant `safe` | `mise exec -- quint run claude/driver.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `0` | 1000 samples, max 60 steps, 1 initial state, backend `typescript`, `--seed=12345` (reported `0xa2e7`) | `.raven/claude-review/quint-run-safe.log` |
| Quint invariant `progress` | `mise exec -- quint run claude/driver.qnt --invariant=progress --max-samples=1000 --max-steps=60 --seed=12345 --backend typescript --verbosity=1` | `1` | **VIOLATED** (`❌ progress`, repro `--seed=0x3207`, see Finding 1) | `.raven/claude-review/quint-run-progress.log`, `.raven/claude-review/quint-progress-trace.log` |
| Replay build | `mise exec -- odin build claude/replay -vet -vet-packages:main -out:.raven/claude-review/claude-replay` | `0` | Odin dev-2026-12, `-vet -vet-packages:main` | `.raven/claude-review/replay-build-2.log` |
| Replay 10 fixed runs | `.raven/claude-review/claude-replay .raven/claude-review/*_run.itf.json` | `0` | 10/10 ITF traces replayed cleanly | `.raven/claude-review/replay-fixed.log` |
| Replay negative mutation | `.raven/claude-review/claude-replay --mutate-reaps <trace>` over all 10 `*_run.itf.json` | `1` (10/10) | Every trace failed with `mismatch reaps expected ... actual ...` | `.raven/claude-review/replay-mutated.log` |
| Raven Quint replay (100 traces) | `RAVEN_RUNNER=claude/replay mise exec -- .raven/raven quint test claude/driver.qnt safe 100 60 12345` | `0` | 100/100 traces, max 60 steps, seed `12345`, ITF dir `.raven/traces.2930315639` | `.raven/claude-review/raven-quint-replay.log` |

---

## Independent Audit Summary

### Functional Parity (`agent/design.md`, `claude/design.md`, Noko `claude.rs`, Riela Swift)
* **Public contract (`options.odin`):** `Options` fields, defaults (`120000, 500, 2000, 1048576, 16777216`), validation limits (`86400000`, `frame <= turn <= 67108864`), and `driver :: proc(options: ^Options) -> agent.Driver` match `claude/design.md:12-27` verbatim.
* **Invocation & redesign from Noko `claude.rs`:** Arbitrary argument forwarding, tool translation, and implicit provider/credential routing from `claude.rs` are intentionally removed. Fixed 16-element `FIXED_ARGS` plus optional validated `--model` (`input.model_override` before `config.model`) match `claude/design.md:38-44`. Prompt and `Instructions:\n` + `system_prompt` travel solely as single-line UTF-8 JSON on stdin (`request.odin`). Environment forwarding is strictly restricted to `PATH`, `HOME`, `TMPDIR`, `LANG`, `LC_ALL` with `extra_env` override and explicit rejection of any other override (`options.odin`). No shell, no Rust dependency, no credential reads, no prompt content in error messages.
* **Process ownership & Riela Swift alignment (`sys_darwin.odin`, `session.odin`):** Direct Darwin `posix_spawn` with `SETPGROUP | SETSIGDEF | SETSIGMASK | CLOEXEC_DEFAULT`, `addchdir_np`, stdio dup2, stderr redirected to `/dev/null`, and `F_SETNOSIGPIPE` on the parent stdin writer. Single foreground `poll` loop (<= 20 ms slice), `waitid(WNOWAIT)` status polling, TERM -> `grace_ms` -> KILL -> `reap_ms` -> overrun latch while retaining foreground ownership until `waitpid` reaps the leader after killing residual process-group members. No detached waiters or permission grants. Exceptions are Findings 1–4 and 7.
* **Framing, usage & outcomes (`frames.odin`, `json.odin`, `session.odin`):** Bounded 16 KiB reads, incremental frame/turn byte accounting (`take_bytes`), strict bounded JSON parser (depth 64, 65536 nodes, 1024 keys, duplicate key rejection, UTF-16 surrogate validation), cache-inclusive `context_used` / `input_tokens` without double-counting, explicit zero preservation, no synthesized `total_tokens`, deterministic `contextWindow` precedence, answer fallback (`result` > `assistant` snapshot > text deltas > `.EmptyResponse`), tool/control/denial hard-stop, and `unknown_outcome = written && !known`. Exceptions are Findings 3, 4, and 6.

### Proof & Model Correspondence
* **Lean (`claude/proofs/Claude.lean` vs `claude/bounds.odin` & `bounds_test.odin`):** Covers natural-number arithmetic for `acceptCount`, two-counter `takeOk`/`nextFrame`/`nextTurn`, saturating `remaining`, and checked 64-bit `addChecked`/`add3` (no `sorry`/`admit`/`native_decide`, standard axioms only). All 12 `example` boundary vectors match `bounds_test.odin`. Proof scope is arithmetic only and does not verify Odin compilation, memory safety, JSON parsing, or OS process delivery. Note `acceptCount`'s missing `used ≤ cap` guard in the `def` (Finding 7).
* **Quint & Replay (`claude/driver.qnt` vs `claude/life.odin` vs `claude/replay/main.odin`):** `driver.qnt` and `life.odin` match transition-for-transition across all 23 operations and 28 state fields; `replay/main.odin` decodes only `op` as input, drives the real `claude.life_step`, checks all 28 expected fields plus `life_safe`, passes all 10 fixed runs and 100 sampled traces (`seed 12345`, 60 steps), and fails deterministically on `--mutate-reaps`. However, both `driver.qnt` and `life.odin` share the retry-after-close defect caught by `--invariant=progress` (Finding 1), and `session.odin` only exercises single-attempt transitions (`Init..Finish`) while leaving retry/close to `agent` core and `Handle.closed`.

### Ownership, Memory Safety & Tests
* **Memory & descriptors:** All 73 tests pass in both `-debug` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (zero leaks or bad frees), and the single-threaded FD leak suite confirms zero descriptor drift across 30 mixed-outcome real-process turns and repeated attempts. Return strings (`out_text`, `out_sid`, `out_stop`) are cloned into turn `scratch` so they survive `close` and `agent.run_turn` outcome copying.
* **Gaps:** Unbounded OS env/exe allocation prior to the 128 KiB cap in `open_session` (Finding 2), unwiped sensitive scratch buffers (Finding 5), unchecked `make` allocator error at `frames.odin:419` (Finding 6), and missing `setup_hook` retry / post-close prompt / held-pipe trailing-garbage tests (Findings 3 and 7).
