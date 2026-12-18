# Claude Code driver: implementation notes

Package `claude` (Odin dev-2026-12, macOS). Contract: [design.md](design.md) and
[../agent/design.md](../agent/design.md). Entry point:

```odin
driver :: proc(options: ^Options) -> agent.Driver
```

## Verification status: nothing below has been executed

This session could not run `odin`, `mise`, `lean`, `quint` or any script (every
such command was refused for approval). All code, tests, the Lean file, the
Quint model and the replay were written with Read/Write/Edit only and checked by
reading. **No compile, test, proof, model-check or replay result exists.** The
coordinator must run the commands in the last section; expect to fix compile
errors, especially around the items listed under "Highest compile risk". The
`agent` package did not exist yet, so the code is written against the frozen
declarations in `agent/design.md` only.

## Files

| File | Role |
|---|---|
| `options.odin` | `Options`, `driver`, `open`/`close`, config validation, env and PATH resolution, `Handle` |
| `request.odin` | input validation, stdin JSON encoding, fixed argv, model syntax |
| `session.odin` | `prompt`: spawn, single foreground poll loop, stop/reap, outcome decision |
| `frames.odin` | line assembly under frame/turn limits, frame interpretation, usage accounting |
| `json.odin` | strict bounded JSON reader (depth 64, 65536 nodes, 1024 keys/object, duplicate keys rejected) |
| `life.odin` | pure lifecycle machine (`life_step`, `life_safe`); the loop and the Quint model share it |
| `bounds.odin` | checked arithmetic mirrored by `proofs/Claude.lean` |
| `sys_darwin.odin` | exact libc signatures (`posix_spawn`, `poll`, `waitid`, ...); no shell, no fork |
| `*_test.odin`, `tests/fixture/main.odin` | unit tests and the deterministic fake `claude` executable |
| `proofs/Claude.lean`, `driver.qnt`, `replay/main.odin` | proofs, model, ITF replay |

Nothing outside `claude/` was touched. `agent/`, `vendor/`, `mise.toml` are unchanged.

## Behaviour as built

* **Launch.** `posix_spawn` of the resolved absolute executable with file actions
  (`chdir`, dup2 of the two pipes, stderr to `/dev/null`) and attributes
  `SETPGROUP | SETSIGDEF | SETSIGMASK | CLOEXEC_DEFAULT`. envp contains only
  PATH, HOME, TMPDIR, LANG, LC_ALL from `env`, with `extra_env` allowed to
  replace/add only those names. Prompt, system text and documents are only on stdin.
* **Loop.** One foreground `poll` loop (slice <= 20 ms) multiplexes stdin writes,
  stdout reads (one 16 KiB read per iteration) and `waitid(WNOWAIT)` status.
  Cancellation, the monotonic deadline and the post-result grace are checked each
  iteration. The parent's stdin writer carries Darwin `F_SETNOSIGPIPE`, so a
  closed reader yields EPIPE instead of SIGPIPE; host signal policy and masks are
  unchanged. (This replaced my earlier sigmask-based `write_nosigpipe`, which was
  edited on disk during the session; the sigmask foreign bindings are now unused.)
* **Stop.** First failure is latched and seals emission. Then: close stdin, TERM
  the group, wait `grace_ms`, KILL the group, wait `reap_ms`; if the child is still
  not reported dead the overrun is latched (`.CloseTimeout`) and the driver keeps
  re-sending KILL and polling until the kernel reports the exit. This is
  deliberate: a live child is never released and no wait depends on a pipe closing.
  After the leader exits, already-buffered stdout is drained (bounded), both pipes
  are closed, the process group is KILLed (residual members, e.g. a descendant
  holding stdout), and only then `waitpid` reaps the leader.
* **Outcome precedence.** latched failure > lost status > abnormal exit
  (`.Process`, code = exit status or -signal) > incomplete request
  (`.Transport`, EPIPE) > missing result (`.Protocol` 11) > empty answer
  (`.EmptyResponse`) > cancellation/sink refusal at commit > reap overrun without a
  primary error (`.CloseTimeout`). With a primary error, an overrun is reported
  only through `close` (`close_error`).
* **Unknown outcome** is `written && no validated provider result`. A validated
  provider failure or a success frame makes the outcome known even if later
  cleanup fails.
* **Retry.** The driver never retries. `retryable` is set only for a transient
  pre-spawn setup fault (pipe/fcntl `EMFILE|ENFILE|EAGAIN|ENOMEM|EINTR`), as
  `.Transport`, with nothing written and no event. Spawn failures are `.Process`
  and not retryable, matching the design.
* **Answer choice.** Nonblank `result` verbatim, else latest nonblank assistant
  snapshot, else accumulated text deltas, else `.EmptyResponse`. One replacing
  `ResponseSnapshot` is emitted after clean exit and reap; thinking, usage and
  denial text never join the answer.
* **Denial.** `control_request`, any `tool_use`/`tool_result` block (also block
  starts and `input_json_delta`) and non-empty `permission_denials` emit one fixed
  `PermissionDenied` (if still live), fail `.UnsupportedCapability` and stop the
  child. Nothing is ever granted, replied to or executed.
* **Diagnostics** are fixed phrases plus numeric codes. Protocol codes are the
  `P_*` constants in `frames.odin`; `0` is used for provider failure and denial.
  Request bytes, frames and provider text are never put in errors.
* **Memory.** Everything is allocated from the turn `scratch` arena; per-attempt
  frame/text/request buffers are wiped with `mem.zero_explicit` before return.
  Growth of `[dynamic]` buffers leaves superseded blocks in the arena until
  `close` (bounded by about 2x the configured caps).

## Deviations and decisions to review

1. `unknown` frame types fail `.Protocol`; only `rate_limit_event` and
   `keep_alive` are treated as ignorable progress records in addition to the
   documented system/init, stream and assistant/user shapes.
2. `output_tokens_details.reasoning_tokens` and `total_tokens` are accepted from
   the result `usage` object as the reasoning and explicit-total sources; the real
   CLI field names are unverified.
3. JSON limits (65536 nodes, 1024 keys per object) are my choice; the design only
   fixes depth 64 and the byte caps. "Depth" counts nested containers (64 allowed).
4. (Superseded in round 2) Executable resolution now `stat`s each candidate
   and accepts only regular executable files; see "Round 2" below.
5. `Handle` carries four test seams (`clock`, `clock_ctx`, `setup_hook`,
   `hook_ctx`), nil in production and only set from in-package tests.
6. System text is sent as a separate user content block prefixed `Instructions:\n`
   and has user-role authority only, as designed. Real Claude CLI compatibility
   of the argument vector is **unverified**.

## Highest compile risk (unverified API assumptions)

* `mem.dynamic_arena_init/allocator/destroy` signatures; `free_all(allocator)`.
* `make`/`new` two-value forms with an allocator; `append(&arr, ..slice)` error result.
* `#c_vararg` use for `fcntl`; `system:c` link; `clock_gettime_nsec_np` constant 4.
* The `agent` declarations (`Driver`, `Event_Sink`, `Outcome`, `run_turn`,
  `free_outcome`, `default_config`) exactly as written in `agent/design.md`.
* `testing.expectf`, `testing.expect_value` and `not_in` on bit sets.
* `import claude ".."` in `replay/main.odin`; `q.Model`/`q.replay` from
  `vendor/raven/quint-odin` (used the same way as `vendor/raven/replay`).
* Lean: `decide` on 2^64-sized `acceptCount`/`add3` examples and the `simp` calls
  in `add3_some`/`add3_none`; fall back to `by simp [acceptCount]`-style proofs if
  `decide` hits recursion limits. No `native_decide`, `sorry` or axioms are used.

## Known gaps

* No minimized regression trace is checked in: none could be generated. After
  `quint run --out-itf` any failing/shrunk trace belongs in `claude/tests/`.
* The reap-overrun process test races the kernel's SIGKILL delivery against the
  injected clock, so it only asserts the primary error and that any overrun is
  reported solely via `close_error`. The deterministic evidence is the lifecycle
  test and the Quint `reap_overrun_run`.
* `group_holder` proves only that return is prompt and the run succeeds; it does
  not assert that the grandchild died.
* Quint has no numeric time; grace/reap are the order `term -> kill -> overrun`.
  Progress is the `progress` (no-deadlock) invariant plus runs ending `Closed`.
* No test injects allocation failure or a mid-stream usage fault; unit tests
  cover the paths with sink refusal and frame/turn limits instead.

## Commands for the coordinator (repository root, foreground)

```sh
mise exec -- odin check claude -no-entry-point
mise exec -- odin build claude/tests/fixture -out:.raven/claude-fixture
mise exec -- odin test claude -out:.raven/claude-tests        # needs the fixture first
mise exec -- lean claude/proofs/Claude.lean
mise exec -- quint typecheck claude/driver.qnt
mise exec -- quint test claude/driver.qnt --match '_run$' --backend typescript --seed=12345
mise exec -- quint run claude/driver.qnt --invariant=safe
mise exec -- quint run claude/driver.qnt --invariant=progress
mise exec -- quint run claude/driver.qnt --max-samples=200 --max-steps=40 --out-itf=.raven/claude-trace-{seq}.itf.json
mise exec -- odin build claude/replay -out:.raven/claude-replay
.raven/claude-replay .raven/claude-trace-*.itf.json            # must pass
.raven/claude-replay --mutate-reaps .raven/claude-trace-*.itf.json   # must FAIL
```

`odin test` runs with the repository root as cwd and creates scenario directories
under `.raven/claude-fixture-cwd/`. Record the exit status and complete log path
of each command; an incomplete log is not a pass.

## Round 2 (fixes for the seven findings in `review.md`)

No backwards compatibility was kept; behavior was redesigned where it was wrong.
Nothing in this round was compiled or run by the implementer: `odin`, `mise`,
`quint`, `lean` and shell writes all required approval that was not available.
All edits were made with Read/Edit/Write and are **unverified** until the
coordinator runs the commands above.

| # | Finding | Change |
|---|---|---|
| 1 | Closed not terminal | `life_step` rejects every op but `Init` in `Closed`; `Retry` needs `phase != Closed && closes == 0`; `Close` clears `retryable`. `life_safe` and Quint `safe` add `(closes == 1) == (phase == Closed)` and `not retryable` when closed. Quint gains `closed_absorbing` (raw guards, independent of the `step` wrapper, which also gets `phase != "Closed"`) and fixed run `closed_not_retryable_run`. |
| 2 | 128 KiB cap after allocation | `open_session` computes env storage from lengths first, budgets argv with the longest model (`argv_storage_bytes`, shared with `build_argv`), rejects oversized executable, working_dir (PATH_MAX) and instructions (frame limit) before any copy; each env entry and PATH candidate is one exact allocation. |
| 3 | Held-pipe tail | `read_once` returns a `Read_Status`, retries `EINTR`; `drain_available` rejects a partial line at `EAGAIN` (`P_UNTERMINATED`) and a still-producing pipe (`P_OUTPUT_AFTER_EXIT`); `pump` polls exit status before deadline/grace. Fixture scenario `holder_tail`. |
| 4 | Cancellation | `poll_cancel` before and after each sink callback (`emit`), per line in `feed`, per read in the drain, in `deny`; `decide` latches `.Cancel` after a late cancellation so `Life` and the error agree. |
| 5 | Wiping | New `wipe.odin`: `Wipe_Arena` (replaces `Dynamic_Arena` for decoded frame strings), `append_wiped` (growth wipes the old buffer), `wipe_string`. `build_request` sizes exactly and writes once (no `instructions` copy, no growth). `close_session` wipes `system_prompt`. Result text/session id/stop reason are returned without a second copy; the result text is wiped on failure. |
| 6 | Strict fields | `opt_kind`/`scan_tools` helpers; all recognized fields reject wrong kinds with `P_BAD_FIELD`/`P_USAGE`; invalid cost and `contextWindow` now fail instead of being omitted; `joined` allocation error is latched. |
| 7 | Low items | `stat`-based file type checks (`claude` must be a regular executable, `working_dir` a directory); every PATH component validated before searching; Lean `acceptCount` now has the `used ≤ cap` guard exactly as `bounds.odin` (+ `accept_over_cap`, `accept_le`/`accept_exact` no longer need the hypothesis); stale `quint test` commands fixed; exit polled before grace. |

Not changed (documented choices): internal symbols are still package-visible
(`claude/replay` and tests need several); `Run.life_rejects` is now asserted in
`r2_cancel_after_the_final_snapshot_is_recorded_in_the_lifecycle` only; the
`setup_hook` retry path, `prompt` after `close`, `resolve_claude` under allocation
failure and a >64 KiB stdin exchange still lack dedicated tests.

New highest compile risk: the custom allocator procedure in `wipe.odin`
(`runtime.Allocator_Mode` cases, `mem.alloc_bytes`, `mem.free_bytes`,
`mem.align_forward_uintptr`), the `Stat_Buf` layout (144 bytes, `st_mode` at
offset 4) and `stat` link name, and the Lean `if_pos`/`if_neg` proofs.
