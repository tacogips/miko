# Codex app-server driver

Design review for Odin dev-2026-12 on macOS Metal. This is a contract for implementation and offline verification. No provider compatibility, proof or test result is claimed.

## Boundary and review decisions

Expose a constructor such as `codex.driver(options: ^Options) -> agent.Driver`. Use the exact callbacks in [agent/types.odin](../agent/types.odin) with nil wait. [agent/design.md](../agent/design.md), [session.odin](../agent/session.odin) and [machine.odin](../agent/machine.odin) govern validation, attempts, synchronous delivery, redaction, final answer choice, close and outcome ownership. One call to `agent.run_turn` owns one connection, one thread and at most one prompt. No global session registry, background reader, shell, network client, script fallback or changes to other packages.

Reviewed against the local snapshots in `reference/` in Raven's output directory:

| Source | Decision and reason |
|---|---|
| `codex/mod.rs`, `session.rs`, `translate.rs`, `appserver.rs`, `unsupported.rs` | Keep Darwin stdio negotiation, typed parameter translation and 32 MiB framing. Restrict input to typed fields. Drop CLI passthrough, discovery, rate probes and custom provider routing. |
| `codex/home.rs`, `homeauth.rs` | Exclude credential staging, probing, coordination and write-back entirely. Caller supplies private empty directories. |
| `codex/live.rs`, `mapper.rs`, `approvals.rs` | Fence every observable by identity before mapping. Handle early notices in order. No steering, interactive prompts, plan or tool channel. Keep only denial responses. |
| `AgentGatewayACPV2Turn.swift` | Acceptance can precede a failed turn. Require a separate matching terminal notification with explicit status. Use Codex wire methods throughout. |
| `GatewayTurnLifetime.swift` | The operation owner must join cleanup even after cancellation or transport loss. A closed connection alone proves nothing about child exit. |
| `claude/sys_darwin.odin`, `session.odin`, `options.odin`, `json.odin` | Reuse public low-level helpers via a small local adapter importing `../claude`. Keep Codex sequencing and deadlines local. Claude's one-shot stdin closure and post-overrun polling loop do not fit this protocol. |

## Admission and isolation

* Require `.Codex`, protocol 1.0, `.NoTools`, permissions `.None`, web search off. Reject arguments, provider_name, base_url, api_key_env, reuse and nonempty vendor_session_id as `.UnsupportedCapability` before spawn. Select the thread with `Options.conversation`. The zero value starts a fresh ephemeral thread. Create and Resume return the negotiated thread ID on success.
* Require a supplied absolute executable and absolute private working_dir. No PATH lookup, default binary, inherited cwd, parent chdir or implicit environment. Caller controls the executable and supplies a fresh isolated workspace without project configuration, hooks or untrusted symlinks. Reject blank, relative, NUL-containing or traversal paths. Pass the same cwd to spawn and either thread request.
* Treat env as a snapshot. Select only explicit HOME, CODEX_HOME, TMPDIR, LANG and LC_ALL. Allow extra_env to override these names only. Reject duplicate names within a layer, invalid names, NUL and invalid UTF-8. Require HOME and CODEX_HOME pointing to caller-provisioned isolated absolute directories under the workspace, likewise TMPDIR if provided. Missing required values give `.EnvNotProvided`, unsafe overrides `.EnvConflict`. Build a terminated envp even with minimal input. Never consult host login state, keychain, credential files or ambient variables. Never stage or remove caller files.
* Launch the supplied program with subcommand `app-server` and only fixed driver-authored restrictions. Require a trusted build/profile disabling shell and command execution, patching, network tools, web search, MCP, apps, subagents and dynamic tools. Send read-only sandbox and never-ask policy, disable web search, register no tools or servers and reject contradictory negotiated settings. Read-only and never-ask alone still permit unattended reads. The supplied Rust calls an external preset builder whose implementation is absent. Do not invent an RPC capability or assume a generic binary enforces NoTools. Require explicit assurance of this restricted profile from the embedding caller through driver options, fail closed with `.UnsupportedCapability` before launch without it, and test the fixed configuration against the fixture. This trust assumption cannot sandbox an arbitrary executable.

## Reviewed transition invariants

Keep a pure transition function shared by the production pump and replay. Its inputs are observed I/O facts, decoded envelopes, cancellation and elapsed budgets. Its outputs are state and ordered effects. Only the foreground owner performs effects and reports their results.

1. **Exclusive ownership.** Open validates, spawns and negotiates. Until success it owns rollback on every exit. After transfer the core closes exactly once, including cancellation between open and prompt. Reject concurrent, repeated or post-close prompts. Only attempt 1 can send input. Every acquired descriptor has one closer. Every spawned leader has one owner until reaped.
2. **Request correlation.** Use distinct integer IDs 1, 2, 3 and 4 for initialize, the thread request, turn/start and optional turn/interrupt. At most one client request awaits a reply. Arm it only after its complete line is written. Accept a reply exactly when it has no method, exactly one of result or error, and the same typed ID as the pending request in the proper phase. Consume once. A well-formed stale, duplicate, future or string lookalike ID cannot change state or supply a later reply. Never coerce through floats. Server requests occupy an independent direction even when IDs collide.
3. **Turn correlation.** Bind thread only from reply 2 and turn only from reply 3. Require nonblank string identities, exact decoded byte equality and agreement of all supplied aliases. Match params.threadId and params.turnId (or params.turn.id) together. Missing scope never matches. Drop foreign or unscoped notices before touching text, reasoning IDs, usage, denials or verdict. Conflicting aliases are malformed. No wildcard matches.
4. **Early delivery.** Discard turn notices before a fully written turn/start. While waiting for reply 3, retain at most 256 candidate notices for the bound thread with explicit turn identity, including completion, within the byte budget. Answer server requests immediately, queuing only eligible display records. On binding, filter by the pair and process in arrival order before newer input. Overflow fails closed. A failed start discards the queue. No early observation may bind identity.
5. **Terminal evidence.** Only a matching `turn/completed` with `turn.status == "completed"`, no error and a live token permits success. A turn/start result, even with terminal-looking fields, turn/started, snapshot, interrupt reply, EOF, clean exit and silence never suffice. Matching failed or interrupted status seals failure or cancellation. Missing, conflicting or unknown status fails protocol. First terminal decision seals emission and clears pending work. No late frame changes the decision. Core still checks cancellation and nonblank output before committing.
6. **Delivery uncertainty.** Latch sent on the first positive write of turn/start, including a partial write. For a driver failure, unknown_outcome equals sent and no validated matching terminal status or definitive Ephemeral start rejection. Acknowledgement leaves uncertainty intact. Never clear it for timeout, interrupt acknowledgement, shutdown or successful reap. Set retryable false on every path, including pre-write faults. Never reconnect or resend a request. Partial writes advance by the accepted byte count only.
7. **Cancellation.** Poll before launch, around bounded work and callbacks, on every pump iteration and before success. False emit seals the stream immediately. Once stopped, no more driver events or success. If bound and writable, issue at most one interrupt carrying both IDs. During settlement consume the matching reply and terminal in either order without delivering events. A terminal can establish outcome even if the reply is lost. Cancellation remains primary. Without identity, or with a broken or partially written frame that cannot be finished safely, proceed straight to teardown.

## Wire contract

Use LF-delimited UTF-8 JSON objects on stdin/stdout, accepting CRLF. Emit Codex envelopes without a required jsonrpc member, accepting only "2.0" if present. A method with ID is a server request, a method without ID a notification. Reject mixed shapes, null request IDs, batches, duplicate keys, invalid Unicode, trailing JSON and invalid numeric forms. Ignore blank lines and bounded plain startup banners only before initialization. Fail malformed RPC objects. Ignore unknown notifications. All ignored traffic consumes budget and time.

| Phase | Outgoing and required evidence |
|---|---|
| Opening | `initialize` with clientInfo name miko and version 1.0. Require object result. If codexHome is reported require the supplied CODEX_HOME. Then send exactly one idless `initialized` with empty params. |
| Thread | Ephemeral sends the original `thread/start`. Create sets `ephemeral: false`. Resume sends `thread/resume` with the requested ID and `excludeTurns: true`. Kept modes require confirmed cwd, model, sandbox, approval policy and a usable non-ephemeral thread before returning a handle. |
| Prompt | `turn/start` with threadId, input, effective model and effort when set, and optional outputSchema. Read result.turn.id or result.turnId. Check any echoed thread. Keep stdin open for replies and interrupt. |
| Active | Route events until terminal evidence, cancellation, failure or deadline. Successful return has stop_reason "end_turn", the kept thread ID (empty for Ephemeral) and turn usage when available. Let core use the emitted answer as fallback by leaving result_text empty. |
| Settling | `turn/interrupt` with threadId and turnId if eligible. Neither settlement nor close starts a second turn. |

A correlated thread refusal or contradictory kept-thread reply sets
`conversation_refused` before any prompt. Loss during setup leaves the prompt
outcome known. A rejected `turn/start` in a kept conversation is uncertain.

`codex.end_conversation` uses a separate child with the same admission,
isolation and startup limits. A valid reply settles archive or delete. Loss
after the first operation byte leaves it uncertain. Cleanup is reported
independently. See the [conversation migration](../docs/migration/miko-conversations.md)
for the confirmation rules.

Validate all turn fields before sending any turn bytes. Reject blank-only models and invalid UTF-8. A nonempty model_override wins verbatim over config.model. Effort override inherits only at Unset. Omit effective Unset, send None, Low, Medium, High, XHigh and Max as "none", "low", "medium", "high", "xhigh" and "max" per `core/types.rs`. Never downgrade rejected values. Validate output_schema_json as one object and embed it as JSON with its original bytes, never a quoted string or file path. Reject literal line breaks incompatible with single-line framing.

Start input with a text block containing the prompt verbatim, prefixed by system_prompt and two newlines when supplied, with user-role authority. Allow image-only turns. Append one block per image in order. Follow session.rs path precedence when both representations exist. Use `localImage` with path for caller-staged absolute paths confined to the trusted workspace, without opening them. Otherwise use `image` with url `data:<mime>;base64,<data>`. Apply the shared lowercase MIME, base64, count and size rules before launch.
Count the serialized frame again when the peer has supplied its thread ID,
then reserve it once. Discard echoed image URLs before buffering a frame. Do not mutate or retain caller images.

### Mapping after scope checks

| Notification | Effect |
|---|---|
| item/agentMessage/delta | Emit TextDelta from delta, preserving whitespace. |
| item/completed agentMessage | Emit ResponseSnapshot from item.text, replacing the full answer, including earlier deltas. |
| item/reasoning/summaryTextDelta or item/reasoning/textDelta | Emit ThinkingDelta and mark itemId. For completed reasoning without prior deltas for item.id, join summary strings with newline, falling back to content when absent. Emit nonempty fallback once per item. |
| thread/tokenUsage/updated | Emit Usage from tokenUsage.total fields inputTokens, outputTokens, cachedInputTokens, totalTokens and reasoningOutputTokens plus tokenUsage.modelContextWindow. Use exact u64 integers and independent presence bits. Zero is present, absent or nullable window stays absent. Reject invalid counts. Replace with the last report. Never sum snapshots, add subsets, infer totals, cost or context used. |
| error | A scoped retry notice with willRetry true yields a fixed Warning only. A definitive scoped error fails .Codex. It cannot establish successful completion. |
| Tool execution, output, file change, web search or MCP activity | Fail closed with .UnsupportedCapability on evidence of execution. Never relay tool payloads or execute actions. Ignore plan and unrelated metadata. |

For every valid inbound request while servicing the connection, echo its original string or signed integer ID in one response. Serialize whole frames without interleaving writes. Never forward reasons, choices or arguments. Emit a fixed PermissionDenied only for a matched live known request. Deny even when unscoped, during negotiation or while settling. A denial does not complete a turn. No pending interactive task exists for serverRequest/resolved.

| Method | Result |
|---|---|
| item/commandExecution/requestApproval, item/fileChange/requestApproval, execCommandApproval, applyPatchApproval | `{"decision":"denied"}` |
| item/permissions/requestApproval | `{"permissions":{},"strictAutoReview":true}` |
| item/tool/requestUserInput | `{"answers":{}}` |
| item/tool/call | `{"success":false,"contentItems":[]}` |
| mcpServer/elicitation/request | `{"action":"decline"}` |
| Other request | JSON-RPC error -32601 with fixed message |

## Failure, lifetime and memory

Use .InvalidParams for invalid inputs, .Process for spawn or observed abnormal exit, .Transport for pipe faults, premature EOF and deadlines, .Protocol for malformed or oversized frames and invalid correlated results, .Codex for correlated RPC errors and failed turns, .Cancelled for interrupted turns or cancellation. Preserve signed i64 RPC codes, errno or exit status (negative signal) when available. Require a valid integer error code for RPC errors. Use fixed messages, message-free .OutOfMemory and zero failure results. Core handles .EmptyResponse, sink allocation failures and final sanitization. No raw diagnostics, stderr, IDs, environment, payloads or secrets in logs or traces.

* Reuse Claude's make_pipe, set_nonblock, spawn_child, write_nosigpipe, poll_exit, signal_group, reap_child, decode_status and close_fd. Set F_SETNOSIGPIPE on the parent writer before spawn. Use child-only chdir, private process group, close-on-exec defaults and stderr to /dev/null. Close child ends in parent immediately. Multiplex bounded reads and writes fairly with poll slices at most 20 ms. Retry EINTR within deadline, repoll EAGAIN, handle EPIPE without changing host signal policy. Drain already available complete frames within budget on HUP before classifying exit. Never wait for descendant EOF.
* Use monotonic elapsed time with checked arithmetic. Proposed defaults are 10 s for all startup, 120 s per prompt, 500 ms total interrupt settlement, 500 ms TERM grace and 2 s KILL observation. Traffic never resets a deadline. Seal callbacks and close stdin. Kept turns allow one grace interval for persistence after stdin closes. Then TERM a live group, escalate to KILL, close pipes and kill residual group before consuming leader status. Observe with WNOWAIT and reap once after exit. Never signal a released or lost PID. Preserve the primary outcome, report cleanup overrun separately via close_error .CloseTimeout. Rollback must finish locally on open failure because core never calls close then.
* Bound every cooperative wait. A hard return deadline and unconditional reap cannot both be guaranteed if the kernel withholds exit indefinitely. Require normal Darwin child ownership, no competing reaper and eventual status delivery. On overrun latch the timeout and retain foreground ownership through mandatory reap. No detached cleanup or unbounded protocol wait. Test escalation and elapsed bounds separately from this OS assumption.
* Borrow immutable options, config and input through the synchronous call. Snapshot limits in the scratch-owned handle. Arm rollback immediately on each acquisition. Reuse Claude's strict json_parse with UTF-8 precheck and a resettable per-frame allocator. Copy retained IDs, early frames and reasoning keys before recycling storage. Sink text expires on return. Return only scratch-lived or static strings valid through close and outcome copying. Caller frees Outcome via agent.free_outcome with its original allocator.
* Cap each line and encoded request at 32 MiB and cumulative session traffic at 64 MiB including ignored data. Bound queued replies, item counts and parser storage independently. Check remaining capacity before addition or narrowing. Avoid arena growth per notice, pre-size encoded input and wipe mutable environment, request, frame and decoded sensitive storage before reuse or release, including superseded allocations. Check every allocation. Cleanup must work after allocation failure.

## Offline acceptance matrix

All subprocess rows use the real driver through agent.run_turn and a compiled synthetic local app-server in a private run directory under Raven's output directory. The fixture independently parses stdin and asserts exact ordering, IDs, params, environment and cwd. It must fail on unexpected requests. Never invoke installed Codex or create credentials.

| Check | Stimulus | Required observation |
|---|---|---|
| Admission | Relative paths, absent homes, injected flags, tools, invalid conversation options, unsafe profile, synthetic parent sentinel | Invalid config spawns nothing. Valid child sees only selected env, fixed argv, isolated cwd and intended descriptors. |
| Negotiation | Split and coalesced lines, banner, wrong home, malformed reply, failed thread, cancellation during open | Exact handshake or rollback with zero prompts and zero core closes. Every spawned leader reaped. |
| Correlation | Stale/future replies, "3" versus 3, colliding inbound ID, nested/flat disagreement, early completion before reply 3 | No false advancement. Early data delivered once only after matching reply. Conflict or overflow fails. |
| Scope | Wrong thread with right turn and converse, missing IDs, foreign reasoning with same item ID, foreign usage and terminal | No contamination of events, deduplication, totals or verdict. |
| Completion | ACK then EOF, silence, exit 0, failed, interrupted, absent status, duplicate terminal and late delta | Only explicit matching completed can succeed. No successful partial result or later event. |
| Encoding | Every effort, inherited and overridden model, escaped system text, raw schema, image-only, mixed paths and data, invalid base64 | Inspect exact JSON values, order and omission. Invalid input writes no turn bytes. |
| Stream | Delta, snapshot, delta, two reasoning IDs, blank answer, zero and maximum counts, total 42 with input 7 and output 3, overflow | Replaced answer, separate thinking, exact presence and final usage, .EmptyResponse or .Protocol as applicable. |
| Denial | Each listed method, unknown method, requests before binding and during cancellation | Exact typed negative responses, no grants or tool work, only scoped fixed events. |
| Uncertainty | No write, short write, EPIPE, lost ACK, signed rejection, disconnect after ACK, max_attempts 10 | Exact error code and uncertainty bit. At most one start, no wait or respawn. |
| Cancellation | Pre-open, blocked write, awaiting ID, sink refusal, interrupt reply alone, terminal before reply, ignored interrupt | No callback after stop. At most one correctly scoped interrupt. Bounded escalation and cancellation preserved. |
| Cleanup | TERM ignored, descendant holds pipe, stderr flood, lost status, injected timeout paired with success and failure | Check elapsed time, descriptor baseline, leader reaped and group gone. Distinct close diagnostic, no primary replacement. |
| Memory and framing | Tracking and failing allocators, repeated turns, overwritten frame storage, split synthetic secrets, malformed UTF-8, duplicate keys, depth and byte limits ±1 | No leaks, dangling output, disclosure or unbounded accumulation. Exact bounds and rollback checked. |

## Verification handoff

Lean in `codex/proofs/Codex.lean` should define typed IDs, optional scope pairs and transition facts independently. Prove reply admission iff pending phase, direction and typed ID match for well-formed replies. Prove mismatches preserve pending state, consumption prevents a second acceptance, and event admission requires two present equal identities. By induction over reachable steps prove success implies matching explicit completion, acknowledgement alone preserves non-success, sent without definitive evidence implies uncertainty on failure, and release occurs at most once after acquisition. Include failure cases and compare Odin against boundary vectors. No sorry, admits or new axioms. These theorems do not verify codecs, FFI, scheduling or the Odin compiler.

Quint in `codex/driver.qnt` should independently model phases, pending method and ID, direction, both identities, bounded early queue, sent, evidence, event counts, cancellation, interrupt, verdict, uncertainty, group ownership, pipe closure, escalation and reap count. Start with op "init" and record every operation and input in its post-state. Check the invariants above over matching, foreign, missing and mistyped IDs, abstract deadline ticks and both settlement orders. Include deterministic _run cases for every lifecycle branch, including rollback, early terminal, ACK-only loss, collision, rejection, cancellation and overrun.

In `codex/replay` use typed vendor/raven/quint-odin callbacks to feed only decoded inputs to the production transition function. Compare every observable initially and after each step. Copy borrowed rows before expiry. Replay fixed and sampled ITF traces. Mutating an expected correlation or reap count must produce a specific mismatch and nonzero exit. Retain seed, bounds, backend and failing path, shrink and reproduce before and after a fix. Only a minimized regression belongs under codex/tests. Keep generated artifacts and complete foreground logs in Raven's output directory.

Proposed coordinator commands from repository root after implementation, using existing tools and a fresh output directory for traces. Record each exit status and complete log path. Missing traces, skipped fixture runs and incomplete logs are not passes.

```sh
mise exec -- odin check codex -vet -no-entry-point
mise run test:codex
mise run verify:codex
mise exec -- bin/raven verify codex
```

The mutation invocations inside `mise run verify:codex` must fail with their expected mismatch diagnostics. The coordinator owns task integration and the full suite. This design step creates no executable, fixture, model, proof or verification log.

## Access levels

`.Locked` requires `Options.trusted_profile`; a tool level requires it to be
false, since it asserts an executable that cannot run tools. At a tool level
`thread/start` sends the level as `sandbox` with `approvalPolicy` `never`,
keeps web search, MCP, apps and subagents off, and the reply must echo exactly
that sandbox (`externalSandbox` or a missing value fails open before any prompt
byte). Tool items are accounted in the agent ledger and mapped to `.Display`,
so `machine.odin`, `driver.qnt`, `Codex.lean` and the replay are unchanged; the
"fail closed on tool activity" row applies to `.Locked` only. Approval requests
are still answered with a denial, and counted at a tool level.
