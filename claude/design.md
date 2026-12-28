# Claude Code driver

## Options and invocation contract

Proposed package `claude`, Odin dev-2026-12 on macOS Metal. The declarations in
[agent/design.md](../agent/design.md) are the shared internal interface.

```odin
package claude
import "../agent"

Options :: struct {
    timeout_ms:      u64,
    grace_ms:        u64,
    reap_ms:         u64,
    max_frame_bytes: u64,
    max_turn_bytes:  u64,
}
driver :: proc(options: ^Options) -> agent.Driver
```

Nil options and individual zero fields select defaults of 120000, 500, 2000,
1048576 and 16777216 respectively. Times are milliseconds. Reject times over
86400000, frame > turn, or turn > 67108864 with .InvalidParams. The caller
keeps options immutable through synchronous `agent.run_turn`. Open snapshots
them. The monotonic timeout starts at prompt entry for each attempt. Grace and reap
are separate cleanup budgets. Core owns retry scheduling and outcome copying.

Use config.vendor = .ClaudeCode, the core protocol version, an absolute
executable or the catalog name claude, absolute working_dir and explicit
nonempty env. Resolve claude only against absolute components of env.PATH
in order. Reject empty or relative search components. Launch once per
eligible prompt attempt via Darwin posix_spawn with file actions for cwd and
stdio. No shell, PATH lookup, parent chdir or ambient environment. Required
argument vector after argv[0] (the executable path), in order:

```json
["-p","--input-format","stream-json","--output-format","stream-json","--verbose","--include-partial-messages","--tools","","--permission-mode","dontAsk","--disable-slash-commands","--strict-mcp-config","--mcp-config","{\"mcpServers\":{}}","--no-session-persistence"]
```

Append one pair `["--model", selected]` only when nonempty. Select
input.model_override before config.model, otherwise leave selection to the
CLI. Validate each supplied model with the shared `agent.valid_model` rule
(1–256 visible ASCII bytes, no leading `-`) and pass it byte for byte. Never
infer a provider or downgrade flags.
This vector defines the required executable profile for offline fixtures.
Real CLI compatibility is unverified. Require a trusted installation with
hooks and plugins disabled and isolated settings and cwd. Flags alone provide
no sandbox against arbitrary executable or project configuration.

Send exactly one UTF-8 JSON object followed by LF on stdin, then close stdin.

```json
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"selected document or prompt"}]}}
```

For nonempty system_prompt prepend a separate text block containing
`Instructions:\n` followed by its literal value. This is user-role context
and carries no elevated system authority. Use a JSON encoder for both strings.
No document lookup, shell expansion, command construction, auxiliary files,
or prompt data in argv, env, diagnostics or logs. Never inspect credentials,
read keychains or load authentication files. Pass caller-supplied env entries
as opaque values. No Rust runtime or dependency.

## Scope and review decisions

This phase specifies one fresh text turn. No implementation, provider probe,
release, or changes to the core, vendor tree or build tasks. Noko
`.raven/reference/claude.rs` informs event shapes and cache accounting.
Discard its arbitrary argument forwarding, tool translation and implicit
routing. Riela's `GatewayTurnLifetime.swift` and `AgentGatewayNodeAdapter.swift`
require cleanup on failure and success even when the consumer disappears.
`GatewayPermissionDelegate.swift` denies absent or cancelled grants. Here
there is no handler, pending reply task or permission grant path.
`AgentGatewayACPV2Turn.swift` distinguishes acceptance from completion.
Use a terminal Claude result and process status for that distinction.

* Open validates options, .ClaudeCode, version, paths and environment.
  Use .UnsupportedProtocolVersion for version mismatch, .EnvNotProvided
  for missing base env, .EnvConflict for duplicate names within a slice,
  .InvalidParams for malformed values, relative paths, invalid UTF-8,
  empty names, '=' in names or NUL in OS strings. No implicit cwd.
  Build envp only from PATH, HOME, TMPDIR, LANG and LC_ALL when supplied
  in env. Allow extra_env to replace or add only these names. Reject other
  overrides. Never forward the entire base snapshot. Require isolated
  caller-controlled directories. Cap total argv and envp storage including
  terminators at 128 KiB and entries at 256 before allocating OS copies.
* Reject with .UnsupportedCapability any arguments, provider_name,
  base_url, api_key_env, resume ID, reuse, web search, tool policy other
  than .NoTools, permission mode other than .None, or effort outside the
  whitelist {.Unset, .Medium}, including .None and invalid enum bytes.
  .Medium requires a concrete validated configured model, rejects a
  differing model_override and appends exactly one "--effort medium" pair
  after the optional model pair; .Unset argv is unchanged. effort_override
  must be .Unset. One shared layout calculation (argv_layout) serves open,
  PATH and absolute-executable preflight and build_argv: Medium adds two
  entries, 16 string bytes with NULs and two pointers. Unset budgets the
  256-byte maximum model at open, Medium the exact configured model. A CLI
  rejection is never retried without the switch; real CLI acceptance of
  --effort is unverified. Prompt checks model, UTF-8 text, validated images
  and encoded size before spawn. A prompt can consist of images alone.
  Encode text and image blocks in order in one stream-json record. Reuse the
  session scratch request buffer across retries. Reject schema and effort
  overrides explicitly, including in mixed input.
* Core validates common fields, serializes attempts, owns backoff (nil
  driver.wait), filters secrets across chunks, copies outcomes and calls
  close once per successful open. Config, inputs and contexts are borrowed.
  Open rolls back on failure. The private scratch-backed handle owns one
  attempt at a time. No global mutable state. Prompt releases all per-child
  resources before returning. Close invalidates the handle and reports any
  saved cleanup fault separately. Return strings survive close in turn
  scratch. Frame views expire after synchronous emit. Reuse bounded frame
  storage and wipe owned sensitive buffers before release. Allocation failure
  yields .OutOfMemory and must leave cleanup possible without allocation.

## Reviewed invariants for implementation

### Child ownership and stop

1. A successful spawn immediately arms one cleanup path. Use a private
   process group, close-on-exec by default, only the three intended child
   descriptors, stderr redirected to /dev/null and parent pipe ends
   nonblocking. Close redundant ends immediately. Prevent SIGPIPE locally
   on the writer without changing host signal policy. Handle short writes,
   EAGAIN, EINTR and EPIPE. A partial write counts as submitted.
2. A single foreground loop multiplexes writes and reads, checking
   cancellation, monotonic elapsed time and child status at most 20 ms
   apart even under continuous traffic. Bound work per poll. Use nonblocking
   status inspection without consuming the exit before group cleanup.
   Never wait for stdin completion before draining stdout. Require prompt
   synchronous callbacks. Time budgets assume OS scheduling and returning
   callbacks. No detached drain, waiter or watchdog.
3. On cancel, false emit, deadline, denial, malformed output or I/O failure,
   latch the first failure, seal emission and close stdin. Signal the owned
   group with TERM, then KILL after grace if still present. After a terminal
   frame allow at most grace for normal exit within the attempt deadline.
   On leader exit drain only already available bounded bytes, close pipes
   even if another writer holds them and terminate residual group members
   before releasing the leader identity. Never signal a reused PID.
   Reap the direct child exactly once with waitpid, retry EINTR and check
   status independently of EOF. After KILL poll through reap_ms. On overrun
   latch .CloseTimeout, forbid success and retain foreground ownership until
   reaped. Kernel delays cannot justify claiming a hard return bound or
   releasing a live child. No wait depends on a pipe closing.
4. Only a complete request, one validated success result, clean exit zero,
   successful cleanup and live sink/token permit success. Check cancellation
   before spawn, around callbacks and before commit. Cancellation or sink
   refusal gives .Cancelled. Deadline gives .Transport with ETIMEDOUT.
   Spawn and abnormal exit give .Process with errno, exit status or negative
   signal. Pipe failures give .Transport. Invalid frames give .Protocol.
   Preserve primary errors across cleanup. Return zero result on failure.
5. Mark unknown_outcome when any request byte was written and no definitive
   provider result is known, including cancellation or lost transport.
   A validated provider failure is known. Never retry after submission,
   emission (including buffered or rejected events), cancellation, timeout
   or uncertain cleanup. Only a transient pre-write transport fault with
   no event, known outcome and fully released resources may set retryable.
   No internal retry. Diagnostics use fixed phrases and numeric codes only.

### Framing and interpretation

Count encoded stdin including LF against max_frame_bytes. Independently
limit each stdout line before LF (including optional CR) to max_frame_bytes
and cumulative raw stdout including delimiters to max_turn_bytes. Use a
fixed 16 KiB read buffer, split before appending, and validate UTF-8 at
frame completion. Reject unterminated tails, blank lines, malformed JSON,
duplicate keys, depth over 64, invalid field types and oversize frames.
Use bounded token storage or a streaming parser with a capped frame arena.
Never allocate from a declared wire length. Discard parsed state between
frames. Overflow or output limit failure is .Protocol, oversized input
.InvalidParams. Bound retained answer and metadata by the turn budget.

| Observation | Required effect |
|---|---|
| system/init, user echo, recognized progress or stream boundaries | No answer. Retain consistent top-level session_id as opaque metadata. Record init model for usage selection. Ignore nested assistant output. |
| stream_event content_block_delta | Match text_delta.text to TextDelta and thinking_delta.thinking to ThinkingDelta. Ignore signatures. Never append thinking to the reply. |
| assistant message | Retain latest top-level text blocks concatenated in order as fallback. Never re-emit full blocks as deltas. Report context usage when present. |
| control_request, tool_use including block starts, tool_result or nonempty permission_denials | Check before ignoring nested records. Emit one fixed PermissionDenied if still live, fail .UnsupportedCapability and stop. Never grant, echo payload, dispatch or await interaction. |
| result with subtype success and is_error false | Stage the nonblank result verbatim, else latest nonblank assistant snapshot, else accumulated text deltas. Blank throughout gives .EmptyResponse. Emit one replacing ResponseSnapshot for the chosen answer after clean exit, return identical text, session ID and reported stop_reason. |
| Error subtype, is_error true or assistant error | Known provider failure, .Process with sanitized diagnostic. Never promote partials or error text to a reply. |
| Missing terminal on clean exit, conflicting IDs, duplicate result, unexpected record after result or unknown substantive type | Fail .Protocol. Distinguish abnormal exit from clean missing terminal. Ignore extra fields on recognized records. |

For assistant context_used and final input_tokens add fresh input, cache
creation and cache reads once when fresh input is present. cached_input_tokens
is reads alone. Preserve output, explicit total, reasoning subset and finite
nonnegative total_cost_usd independently. Never infer total. Choose
modelUsage.contextWindow by exact reported model, then selected model, then
sole entry. Omit ambiguous values. Reject invalid counts or checked sum
overflow. Emit .Usage only for present fields, preserving zero. Carry latest
context_used into final usage unless replaced. Return final usage if present,
otherwise latest usage. Stop immediately on any refused event.

## Verification obligations

In `claude/proofs/Claude.lean` prove for natural numbers bounded by u64,
used ≤ cap, that accepting n iff n ≤ cap − used gives exact used + n ≤ cap
without wrap. Rejection preserves counters and buffer length. Prove the
two-counter frame/turn step including LF reset, checked three-term token
addition and saturating remaining time max(0, budget − elapsed). Compare
Odin boundary vectors with the equations. No sorry, admits or new axioms.
These statements cover arithmetic only. Parser behavior, ABI, allocator,
compiler, process delivery and scheduling require separate checks.

In `claude/driver.qnt` record op = "init" then every action and input in
post-state. Model ready, spawned, submitted, streaming, result pending,
stopping, killed, reaped and closed with independent flags for exit,
pipe ownership, visibility, denial, cancellation, result, unknown outcome
and retry eligibility. Independent `safe` requires at most one live child,
reaps ≤ spawns, no grant, no emission after stop, no unsafe retry, no
success without validated result and clean exit, and no terminal ownership.
Check progress separately with deterministic time advances and exit delivery.
Fixed cases include `success_run`, `spawn_failure_run`, `retry_run`,
`partial_failure_run`, `deny_run`, `cancel_write_run`, `deadline_kill_run`,
`held_pipe_run`, `duplicate_result_run` and `reap_overrun_run`.

Replay ITF through typed Raven callbacks in `claude/replay` invoking the
same pure Odin transitions used by production. Decode inputs alone, copy
retained borrowed values and compare every observable initially and after
each step. A mutated expected reap count must fail. Record backend, bounds,
initial states, seed and complete trace path. Shrink and replay failures
before and after correction. Only a minimized regression belongs in
`claude/tests`. Generated traces, executables and logs stay under `.raven`.

### Round 2 contract (supersedes anything above that disagrees)

No backwards compatibility is owed to any earlier Odin port.

1. Closed is absorbing. Once Close succeeds no operation but Init is enabled:
   no retry, cancel, spawn or finish. Close clears retryable. `safe` requires
   `closes == 1` exactly when the phase is Closed, and `closed_absorbing`
   (no raw guard enabled in Closed) holds independently of the step wrapper.
2. Open preflights from lengths alone before any OS copy is allocated:
   working_dir below PATH_MAX (1024), instructions below the frame limit,
   environment storage (entries, NUL, pointers, terminator) and the argument
   vector budgeted with the longest permitted model (256 bytes) so a later
   per-turn model override cannot overflow it, total at most 128 KiB.
   Resolving `claude` validates every PATH component first (empty, relative or
   oversized components reject the whole PATH, even behind an earlier hit),
   then accepts only regular, executable files. working_dir must be a
   directory. Each OS string is one exact allocation.
3. Stdout ending inside a line is a .Protocol failure (P_UNTERMINATED) whether
   or not EOF arrives: a descendant holding the pipe open does not hide it.
   The post-exit drain retries EINTR, and a pipe still producing after the
   bounded drain is P_OUTPUT_AFTER_EXIT. Exit status is polled before the
   deadline and grace budgets are judged.
4. Cancellation is polled before and after every sink callback, between lines
   of one chunk and between drain reads. A set token latches .Cancelled via
   the lifecycle Cancel operation, including after the final snapshot, so the
   lifecycle and the returned error never disagree.
5. Prompt, instructions, decoded strings, frame, delta and snapshot storage
   are wiped before release: the request is sized exactly and written once,
   growing buffers wipe the superseded copy, decoded strings live in a wiping
   arena, the result text is returned without a second copy and wiped on
   failure, and close wipes the instructions.
6. Every recognized field is strict: absent or null is "not present", any
   other kind than the documented one is .Protocol (P_BAD_FIELD, or P_USAGE
   for usage, details, modelUsage, contextWindow and cost). Invalid cost or
   window values fail instead of being omitted. Allocation failure while
   joining assistant text is .OutOfMemory.

## Offline acceptance matrix

Use an absolute, directly launched deterministic local Odin fixture under
`.raven` with isolated cwd, synthetic env, no credentials, network or real
provider. Select behavior via fixture cwd. Assert received bytes internally
and return fixed diagnostic codes. Never record input content.

| Case | Acceptance criterion |
|---|---|
| Options, invalid config, unsupported features, cancellation before launch | Table-test every rejection above, no child or callback on preflight failure. |
| Direct launch, spaces and metacharacters, Unicode, embedded quotes and LF | Exact argv including empty argument, model precedence and omission, cwd, explicit env, one parsed stdin record and EOF. Synthetic markers absent from logs and argv. |
| Fragment every byte, split multibyte text, CRLF, coalesced records | Identical ordered events. Thinking stays separate, partial plus corrected snapshot replaces once, blank fallback and empty response distinguished. |
| Frame, turn, depth, token sums and time arithmetic | Zero, cap − 1, cap, cap + 1 and u64 maximum. Reject oversized unterminated data during arrival. No overflow, unbounded growth or trailing garbage accepted. |
| Cached usage, reported zeros, multiple models, missing fields | Exact bits, no duplicate accounting, deterministic window, no invented total. |
| Permission and control frames, nested tools, cancellation racing denial | No reply, command, grant or payload exposure. At most one fixed denial, no later event. |
| Error result after deltas, invalid JSON, truncated record, exit 7, signal, success then abnormal exit | Assert kind, code, unknown flag, zero result and single invocation after visible output. |
| Fault injection before write, after one byte, after first usage, false sink | Only eligible first case retries through core. Assert attempt and reap counts, no late callbacks. |
| Full stdin pipe, concurrent stdout flood, stderr flood, early stdin close | Progress or bounded failure without deadlock, host survives EPIPE. |
| Ignored TERM, stalled child, group member holding stdout, cancellation during read/write | Observe graceful stop then escalation where needed, finite pipe cutoff, direct child already reaped and no owned workers or descriptor leaks. |
| Repeated turns, allocator failures, cleanup overrun via injected clock | No stale handle or borrowed output, primary failure preserved alongside close_error. Verify no return before simulated reap. |

Later foreground checks from repository root after implementation:

```sh
mise exec -- odin check claude -no-entry-point
mise exec -- odin build claude/tests/fixture -out:.raven/claude-fixture
mise exec -- odin test claude -out:.raven/claude-tests
mise exec -- lean claude/proofs/Claude.lean
mise exec -- .raven/raven-quint check claude/driver.qnt
mise exec -- quint test claude/driver.qnt --match '_run$' --backend typescript --seed=12345
mise exec -- quint run claude/driver.qnt --invariant=safe
mise exec -- quint run claude/driver.qnt --invariant=progress
mise exec -- odin build claude/replay -out:.raven/claude-replay
```

Coordinator integrates trace generation, executable replay and `mise run test`.
Record final exit status and complete log path for each check. Incomplete
logs cannot establish a pass. This design makes no executable verification claim.

## Access levels

`Options` is unchanged; `Session_Config.access` selects the level and is fixed
at open. `.Locked` keeps the vector above. A tool level drops the `--tools`
pair and sends `--permission-mode plan`, `acceptEdits` or `bypassPermissions`;
the two confined levels also send `--setting-sources ""`. `request.odin`
`fixed_args` is the only source of the fixed part.

At a tool level the `system`/`init` record must report the requested
`permissionMode`, else `.Protocol` code 17 (`P_ACCESS_MODE`); the same applies
to a tool block or a successful result without a valid init. Complete
`assistant` tool blocks start a tool, `user` tool results end it, subagent
stream text is ignored, and `permission_denials` are counted without stopping
the turn. A `control_request` still denies and stops, because stdin is closed.
`plan` and `acceptEdits` are Claude permission rules, not an OS sandbox.
The `permissionMode` init field has not been verified against a live CLI.
