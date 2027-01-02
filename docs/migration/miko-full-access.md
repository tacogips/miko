# Miko full access: a caller-stated access level for every driver

Base: `feda833` on `integration/miko-full-access`. Status: implemented and checked
offline; see section 14 for deviations and section 13 for what stays open.

The strict-limits slice supersedes the Locked behavior and unconfirmed-limit
admission described below. An ACP permission request is cancelled and ends
the turn. An HTTP tool stop returns `.UnsupportedCapability`. At Locked,
Codex answers account refresh and attestation requests with an error and
continues the turn. See [Miko strict limits](miko-codex-strict.md).

Markers used below:

* **[run]** checked by running something offline while writing this design.
* **[static]** read from an installed vendor bundle's bytes or shipped documents. No
  vendor program was started.
* **[unverified]** inferred or remembered. The rule is chosen to fail closed if wrong.

`AGENTS.md` names the skills odin-coding, raven-lean and raven-quint. They are not in
this checkout; only `odin-package-design` is. This design follows the written rules in
`AGENTS.md` and the style of the existing packages.

## 1. Decision and scope

The user decided on 2026-12-24 that, when workflow execution moves from Riela to Noko, an
agent whose sandbox is unspecified runs with **full access**. That default belongs to
Noko. Miko is a library: it never picks a level, it only carries out the one it was given.

This slice adds one typed field, `Session_Config.access`, and makes each driver either
express that level with the vendor's real switches or refuse before launch.

| Driver | Locked (zero) | ReadOnly | WorkspaceWrite | DangerFullAccess |
|---|---|---|---|---|
| claude | today's argv | `plan` | `acceptEdits` | `bypassPermissions` |
| codex | today's wire | `read-only` | `workspace-write` | `danger-full-access` |
| cursor | today's argv | `--mode ask --sandbox enabled --trust` | **refused** | `--force --sandbox disabled --trust` |
| acp (all profiles) | today's wire | **refused** | **refused** | permission requests allowed once |
| pi_rpc | `--no-tools` | `--tools find,grep,ls,read` | **refused** | all seven built-in tools |
| httpturn | today's request | **refused** | **refused** | **refused** |

"Refused" is `.UnsupportedCapability` before any process, socket or private directory
exists.

## 2. Verified current gap

| Fact | Where |
|---|---|
| Public contract has no access level; `Tool_Policy` only has `NoTools`, `WebSearch`, `ShellReadonly` | `agent/types.odin:40`, `:64` |
| Core rejects every policy except `.NoTools` | `agent/session.odin:444` |
| Claude refuses at open; argv fixes `--tools ""` and `dontAsk` | `claude/options.odin:196`, `claude/request.odin` `FIXED_ARGS` |
| Claude treats any tool block, tool result, block start, `input_json_delta` or nonempty `permission_denials` as a denial that stops the turn | `claude/frames.odin:259`, `:356`, `:416`, `:459`, `:469`, `:612` |
| Codex refuses at admission; `thread/start` hard-codes `read-only` and disables all tool features | `codex/options.odin:174`, `codex/wire.odin:183`, `:318` |
| Codex accepts only a read-only sandbox echo, and only checks it if present | `codex/frames.odin:407`, `:410` |
| Codex fails the turn on any tool item or tool output | `codex/frames.odin:569`, `:621`, `codex/machine.odin:644` |
| Cursor refuses; argv carries no mode, sandbox or trust switch | `cursor/options.odin:87`, `build_request` |
| Cursor accepts `tool_call` records but only emits one fixed warning, with no accounting | `cursor/stream.odin:143` |
| ACP refuses; every `session/request_permission` is cancelled; tool updates are ignored | `acp/options.odin:110`, `acp/protocol.odin:125`, `acp/exchange.odin:98` |
| Pi refuses; `build_argv` can already carry `--tools`, but the driver always passes `""` | `pi_rpc/options.odin:253`, `:177`, `prompt_turn` call to `launch` |
| Pi fails the turn on any tool event | `pi_rpc/driver.odin:346`, `pi_rpc/frames.odin:269`, `:341` |
| httpturn does not check tool policy itself | `httpturn/requests.odin:30` |
| Cursor inspects the leader only after stdout EOF; Pi's `drain` does the same | `cursor/driver.odin:116` `run_stream`, `pi_rpc/driver.odin:527` `drain` |
| Core reports `.EmptyResponse`, `.OutOfMemory` or `.Cancelled` after a successful prompt with `unknown_outcome` false | `agent/session.odin:508` `turn_complete`, `:612` `turn_drive`, `:690` `turn_outcome` |

`process.shutdown` itself is sufficient: it signals the child's private group with TERM,
then KILL, and always sends a residual group KILL before the leader is reaped
(`process/child.odin:421`, `:426`, `:447`). It is not changed. What is missing is reaching it:
a tool child that holds stdout open hides EOF, so Cursor and Pi would wait for the deadline
although their leader exited cleanly. Section 6.7 fixes that at tool levels. Claude already
polls the exit (`claude/session.odin:301`); Codex and ACP succeed on a terminal frame and do
not need EOF.

`mise run test:agent` passes on the base (65 tests, debug and speed) **[run]**. No other
mise task was run for this design.

### Vendor evidence

* **Claude 2.1.354 [static]**: `--permission-mode`, `--tools`, `--setting-sources` exist.
  `tool_progress` and `tool_use_summary` are stream record types that its own client
  ignores. The init field `permissionMode` is **[unverified]**.
* **Codex 0.179.0 [static]**: the three sandbox strings, and the response types `readOnly`,
  `workspaceWrite`, `dangerFullAccess`, `externalSandbox`. It can fall back to read-only
  when managed requirements forbid full access, so the echo must be checked.
* **Cursor CLI 2026.12.04 [static]**:
  * `--sandbox` accepts only `enabled` or `disabled`. Riela passes its own raw values
    (`AgentGatewayNodeAdapter.swift:864`), which this CLI would reject. Do not copy that.
  * `--force` selects "unrestricted" approval, and that path returns the policy
    `insecure_none` **even when the sandbox is enabled**. So `--force --sandbox enabled`
    would silently be full access.
  * Without `--force`, a file edit needs an approval that print mode does not grant. No
    switch expresses "edit the workspace, but stay confined". Hence the refusal.
  * With the sandbox enabled and the ask mode set, the policy is `workspace_readonly`. That
    `--mode ask` selects that internal mode is **[unverified]**.
  * An untrusted workspace stops print mode unless `--trust`, `--yolo` or `-f` is given.
* **Pi [static]**: built-in tools are read, bash, powershell, edit, write, grep, find, ls;
  its own read-only set is read, grep, find, ls. There is no sandbox switch.
* **ACP [static]**: the OpenCode bundle offers `once`/`allow_once`, `always`/`allow_always`
  and `reject`/`reject_once`. ACP has no field with which a client can confine an agent, and
  OpenCode merges project configuration with the injected one, so deny rules cannot be proved
  to win. Hence only full access is expressible.

## 3. User journey

1. A Noko workflow step names no sandbox. Noko resolves that to `danger-full-access` and
   sets `config.access = .DangerFullAccess`. For Codex it leaves `trusted_profile` false; for
   Pi it also grants the seven tools in `Options.allowed_tools`.
2. Miko validates the level, then the driver checks that it can express it. If not, the
   caller gets `.UnsupportedCapability` and nothing was started.
3. The agent runs tools. The caller sees `.Warning` events with fixed text such as
   `tool started: execute`, and `.PermissionDenied` for a denial that the turn survived.
4. On success `result.tools` holds the counts. On failure after a tool started, the error
   says `unknown_outcome = true` and is never retryable.
5. Cancellation, deadline or completion leaves no tool child in the process group.
6. A consumer that never sets `access` (Noko today, Bukko chat) sees no change at all.

## 4. Invariants

1. **Zero is locked.** `Access_Level(0) == .Locked`, with argv, environment, stdin and wire
   output byte-identical to `feda833`.
2. **Never substituted.** Every admitted level maps to exactly one switch set. A level
   without one is refused before launch. No driver warns and continues.
3. **Echo agrees.** Where a vendor reports the level it applied (Claude, Codex), a missing or
   different value fails the turn at a tool level, also when the whole record that carries it
   is missing. Codex checks this before the prompt.
4. **Counted once.** `started` is the number of distinct tool IDs. `finished` and `failed`
   are disjoint and `finished + failed <= started <= 4096`. Replays change nothing.
5. **Honest failure.** If a turn fails or is cancelled with `started > 0`, then
   `unknown_outcome` is true and `retryable` is false, whether the driver or core ended it.
6. **No payloads.** Tool names, arguments, output, titles and paths never reach an event, an
   error or a log. Only a closed vocabulary does.
7. **Denials do not grant.** Codex approval requests are still answered with a denial. ACP
   grants only at `.DangerFullAccess`, only for the bound session, only during the prompt.
8. **Group cleanup.** Every member of the child's process group has been sent KILL when
   `run_turn` returns, and a member that holds stdout does not delay a finished turn at a
   tool level. (An orphan is reaped by its new parent, slightly later.)
9. **Access is the only authority.** `tool_policy`, `permissions` and `web_search` keep their
   present rejections at every level.

## 5. Public API

`agent/types.odin`:

```odin
// What the caller allows the agent to do. The zero value is the locked mode with no
// tools. A driver that cannot express a level refuses it before launch.
Access_Level :: enum u8 {
	Locked,
	ReadOnly,
	WorkspaceWrite,
	DangerFullAccess,
}
```

* `Session_Config` gains `access: Access_Level` as its **last** field.
* `Turn_Result` gains `tools: Tool_Counts` as its **last** field.
* `Event_Kind` is **not** extended. Noko and Bukko switch over it exhaustively, so a new
  variant would break their builds. Tool activity uses `.Warning`, as Cursor already does.

`agent/catalog.odin`:

```odin
access_level_id :: proc(level: Access_Level) -> string // "" for an invalid value
parse_access_level :: proc(id: string) -> (level: Access_Level, ok: bool)
```

IDs, compared byte for byte: `no-tools`, `read-only`, `workspace-write`,
`danger-full-access`. An empty string does not parse, so "unspecified" stays the caller's
problem.

`agent/tools.odin` (new). This exact file compiled with `-vet` and passed the exhaustive
test in section 9 **[run]**:

```odin
package agent

// Bounded accounting of the tools a provider reports. Pure apart from the
// owned ID copies. A ledger is keyed by tool ID, so replays of a start or an
// end never count twice. Nothing here grants or runs a tool.

import "core:mem"

TOOL_ENTRY_LIMIT :: 4096 // distinct tool IDs in one turn
TOOL_DENIAL_LIMIT :: 4096 // denials in one turn
TOOL_ID_LIMIT :: 256 // bytes in one tool ID

Tool_Kind :: enum u8 {
	Other,
	Read,
	Search,
	Edit,
	Execute,
}

// started counts distinct tool IDs. finished and failed are disjoint, and their
// sum never exceeds started. denied is a separate count: a provider may report a
// denied tool as failed too.
Tool_Counts :: struct {
	started, finished, failed, denied: u32,
}

Tool_Entry :: struct {
	id:     string, // owned by the ledger allocator
	kind:   Tool_Kind,
	closed: bool,
}

Tool_Ledger :: struct {
	entries: [dynamic]Tool_Entry,
	counts:  Tool_Counts,
	a:       mem.Allocator,
}

Tool_Change :: enum u8 {
	None, // duplicate, or refused with a status other than .Ok
	Started,
	Finished,
	Failed,
}

Tool_Status :: enum u8 {
	Ok,
	Bad_Id, // empty or longer than TOOL_ID_LIMIT
	Limit, // an entry or denial limit would be exceeded
	Memory,
}

tool_ledger_init :: proc(l: ^Tool_Ledger, a: mem.Allocator) {
	l^ = {a = a}
	l.entries.allocator = a
}

// Wipes and frees every ID. The counts stay readable.
tool_ledger_destroy :: proc(l: ^Tool_Ledger) {
	for e in l.entries {
		mem.zero_explicit(raw_data(e.id), len(e.id))
		delete(e.id, l.a)
	}
	delete(l.entries)
	l.entries = {}
}

@(private = "file")
tool_find :: proc(l: ^Tool_Ledger, id: string) -> int {
	for e, i in l.entries {
		if e.id == id {
			return i
		}
	}
	return -1
}

@(private = "file")
tool_add :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind, closed: bool) -> Tool_Status {
	if len(l.entries) >= TOOL_ENTRY_LIMIT {
		return .Limit
	}
	owned, ok := dup_string(id, l.a)
	if !ok {
		return .Memory
	}
	if _, err := append(&l.entries, Tool_Entry{owned, kind, closed}); err != nil {
		mem.zero_explicit(raw_data(owned), len(owned))
		delete(owned, l.a)
		return .Memory
	}
	l.counts.started += 1
	return .Ok
}

tool_ledger_start :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind) -> (Tool_Change, Tool_Status) {
	if len(id) == 0 || len(id) > TOOL_ID_LIMIT {
		return .None, .Bad_Id
	}
	if tool_find(l, id) >= 0 {
		return .None, .Ok
	}
	if st := tool_add(l, id, kind, false); st != .Ok {
		return .None, st
	}
	return .Started, .Ok
}

// An end for an ID that never started counts as a start and an end. The kind of
// a known ID is the one its start reported.
tool_ledger_end :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind, success: bool) -> (Tool_Kind, Tool_Change, Tool_Status) {
	if len(id) == 0 || len(id) > TOOL_ID_LIMIT {
		return kind, .None, .Bad_Id
	}
	known := kind
	if at := tool_find(l, id); at >= 0 {
		known = l.entries[at].kind
		if l.entries[at].closed {
			return known, .None, .Ok
		}
		l.entries[at].closed = true
	} else if st := tool_add(l, id, kind, true); st != .Ok {
		return kind, .None, st
	}
	if success {
		l.counts.finished += 1
		return known, .Finished, .Ok
	}
	l.counts.failed += 1
	return known, .Failed, .Ok
}

tool_ledger_deny :: proc(l: ^Tool_Ledger) -> Tool_Status {
	if l.counts.denied >= TOOL_DENIAL_LIMIT {
		return .Limit
	}
	l.counts.denied += 1
	return .Ok
}

// A failed turn that started a tool may have changed the world.
tool_ledger_error :: proc(l: ^Tool_Ledger, e: Agent_Error) -> Agent_Error {
	out := e
	if e.kind != .None && l.counts.started > 0 {
		out.unknown_outcome = true
		out.retryable = false
	}
	return out
}

// Fixed display text. Tool names, arguments, paths and output are never shown.
tool_text :: proc(kind: Tool_Kind, change: Tool_Change) -> string {
	TEXT := [Tool_Change][Tool_Kind]string {
		.None = {},
		.Started = {
			.Other = "tool started: other", .Read = "tool started: read", .Search = "tool started: search",
			.Edit = "tool started: edit", .Execute = "tool started: execute",
		},
		.Finished = {
			.Other = "tool finished: other", .Read = "tool finished: read", .Search = "tool finished: search",
			.Edit = "tool finished: edit", .Execute = "tool finished: execute",
		},
		.Failed = {
			.Other = "tool failed: other", .Read = "tool failed: read", .Search = "tool failed: search",
			.Edit = "tool failed: edit", .Execute = "tool failed: execute",
		},
	}
	return TEXT[change][kind]
}
```

Core changes: `validate_request` returns `.InvalidParams`, "unknown access level" for a
value above `.DangerFullAccess`. `turn_complete` copies `result.tools`. `describe_config`
appends ` access=<id>` before ` retry=` only when the level is not `.Locked`, so existing
log text is unchanged.

A driver can return success and core can still end the turn otherwise: empty text, a failed
copy, or a cancellation seen before or during the final flush. The driver's
`tool_ledger_error` never sees those. So `turn_drive`, after the last `turn_sync_cancel` that
follows `d.prompt` and directly before `machine_prompt_done`, adds:

```odin
// The driver succeeded, but its tools may have changed the world.
if result.tools.started > 0 && (!report.ok || t.cancelled) {
	t.primary.unknown_outcome = true
	t.primary.retryable = false
	report.unknown_outcome = true
	report.retryable = false
}
```

`turn_outcome` already takes the flag from `t.primary`, also for `.Cancelled`. This covers the
allocation failure latched during the prompt as well. In a scratch copy the block passed with
empty text and with a late cancel, each with 0 and 1 started tools **[run]**. The core machine
and `agent.qnt` do not change: the flag only ever makes a retry less likely.

### Package boundaries

`agent` owns the level, the ledger and the fixed text. Each driver owns its vendor mapping
and its own refusal. No new package and no new import edge: the ledger uses only `core:mem`
and `agent.dup_string`. `process` and `wire` do not learn about access levels.

## 6. Driver behaviour

"Tool level" below means any level other than `.Locked`.

### 6.1 Shared rules

* The ledger lives in the turn state. It is initialized with the turn's scratch allocator
  and destroyed when the turn returns. At `.Locked` it stays empty.
* For each start or end, call the ledger. `.Bad_Id` and `.Limit` are `.Protocol` failures,
  `.Memory` is `.OutOfMemory`. If the change is not `.None`, emit
  `{kind = .Warning, text = tool_text(kind, change)}`.
* For each denial that the turn survives, call `tool_ledger_deny`, then emit
  `.PermissionDenied`.
* Every error leaving the prompt procedure passes through `tool_ledger_error`, after cleanup
  errors were merged. On success set `result.tools = ledger.counts`.
* The caller's timeouts and byte limits still apply. Full-access turns usually need larger
  ones than the defaults; the driver does not raise caller-set options.

### 6.2 Claude

Order: fixed part, `--model X`, `--effort medium`. `FIXED_ARGS` stays as it is for
`.Locked`. The tool-level fixed parts are:

```
common head: -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages
ReadOnly:         --permission-mode plan              --setting-sources ""
WorkspaceWrite:   --permission-mode acceptEdits       --setting-sources ""
DangerFullAccess: --permission-mode bypassPermissions
common tail: --disable-slash-commands --strict-mcp-config --mcp-config {"mcpServers":{}} --no-session-persistence
```

There is no `--tools` pair at a tool level. The empty `--setting-sources` stops ambient
allow rules from widening a confined level; it also stops settings-based project
instructions from loading, which is accepted for those two levels only.

Frames at a tool level:

| Record | Rule |
|---|---|
| `system`/`init` | `permissionMode` must equal the requested mode. Missing or different: `.Protocol`, `P_ACCESS_MODE = 17` |
| tool block or tool result before a valid init | `.Protocol`, `P_ACCESS_MODE` |
| `result` that reports success, without a valid init before it | `.Protocol`, `P_ACCESS_MODE` |
| `stream_event` with nonnull `parent_tool_use_id` | validate its type, then ignore: subagent text is not the answer |
| `content_block_start` with a tool type, `input_json_delta` | ignore; the complete message is counted |
| `assistant` with `tool_use`, `server_tool_use`, `mcp_tool_use` | start, by `id` and `name`, also when nested; then continue with text and usage |
| `user` with `tool_result` | end, by `tool_use_id`; `is_error: true` is a failure; a non-Boolean `is_error` is `P_BAD_FIELD` |
| `tool_progress`, `tool_use_summary` | ignore |
| `control_request` | unchanged: deny and stop, because stdin is closed |
| `result` with `permission_denials` | one denial per entry, then process the result normally |

Kinds: `Read` is Read; `Glob`, `Grep`, `WebSearch`, `WebFetch` are Search; `Edit`, `Write`,
`MultiEdit`, `NotebookEdit` are Edit; `Bash`, `BashOutput`, `KillShell` are Execute; all else
is Other. A denied tool may count as both failed and denied.

Both "before a valid init" rules use one helper:

```odin
mode_missing :: proc(r: ^Run) -> bool {
	return r.h.access != .Locked && !r.mode_ok
}
```

In `on_result` the check comes right after the `is_error || subtype != "success"` branch. A
result that already reports failure, for example a login error before init, keeps its
`.Process` cause: it fails either way, so invariant 3 holds.

`plan` and `acceptEdits` are enforced by Claude's permission rules, not by an OS sandbox.

### 6.3 Codex

`.Locked` still requires `trusted_profile`. At a tool level that option must be false: it
asserts an executable that cannot run tools, so both together are a contradiction and are
refused with `.UnsupportedCapability`.

`thread/start` at a tool level, one line, `<level>` being the access ID:

```
{"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"<cwd>","sandbox":"<level>","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{},"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}}}
```

An optional `,"model":"X"` follows `config`, as today. Subagents stay off because their
threads would be outside the turn's identity scope (Riela also disables `multi_agent`).

* **Echo**: at a tool level `sandbox` is required in the reply, as a string or as an object
  with `type`. Accepted: `read-only`/`readOnly`, `workspace-write`/`workspaceWrite`,
  `danger-full-access`/`dangerFullAccess`, each only for its own level. `externalSandbox` is
  refused. Failure happens at open, before any prompt byte.
* **Items**: at a tool level `item/started` is a start and `item/completed` an end, by
  `item.id`. Status `completed` or absent is success; any other status is a failure. Output
  and progress notices become `.Other`.
* **Kinds**: `commandExecution` Execute, `fileChange` Edit, `webSearch` Search, else Other.
* **Machine**: map a counted item to `.Display`, not `.Tool`. `codex/machine.odin`,
  `driver.qnt`, `Codex.lean` and the replay do not change; `.Tool` remains the locked path.
* **Approvals**: replies unchanged; at a tool level each emitted denial is also counted.

### 6.4 Cursor

```
Locked:           --print --output-format stream-json
ReadOnly:         --print --output-format stream-json --mode ask --sandbox enabled --trust
DangerFullAccess: --print --output-format stream-json --force --sandbox disabled --trust
```

then the existing `--resume`, `--model`, `--` and prompt. `ARGV_MAX` becomes 15.

At a tool level `call_id` is required, `subtype` must be `started` or `completed`, and
`tool_call` must be an object with exactly one key ending in `ToolCall`. On completion,
`result.success` present means finished; anything else means failed, and `result.rejected`
present also counts a denial. Kinds: `readToolCall`, `lsToolCall` Read; `grepToolCall`,
`globToolCall` Search; `editToolCall`, `writeToolCall`, `deleteToolCall` Edit;
`shellToolCall` Execute; else Other. The fixed locked warning stays for `.Locked` only.

Limits at a tool level: line 8 MiB, stdout 64 MiB, 65536 records. Locked limits are unchanged.

Cursor reports `permissionMode: "default"` whatever was requested **[static]**, so there is
no echo to check.

### 6.5 ACP

Command line and private directories are unchanged. For OpenCode at full access the injected
`permission` value is `{"*":"allow"}`; the rest of that JSON is unchanged.

At full access, during the prompt, `session/request_permission` is answered by a new
`permission_reply`. It grants only if the call is not stale, `sessionId` equals the session,
and `options` has an `allow_once` entry (otherwise the first `allow_always`) whose
`optionId` is a string of 1 to 256 bytes:

```
{"jsonrpc":"2.0","id":<id>,"result":{"outcome":{"outcome":"selected","optionId":"<id>"}}}
```

Every other case is the present cancelled reply plus one counted denial. `peer_reply` itself
is unchanged and still serves `validate_read_ahead` and all other methods.

`tool_call` and `tool_call_update` require `toolCallId`. With status `completed` or `failed`
the record is an end only; with any other status, or none, it is a start (replays are
absorbed). Never call both for one record: `tool_ledger_end` already counts an unseen ID as
started, and a second call would emit a second warning. Kinds: `read` Read;
`search`, `fetch` Search; `edit`, `delete`, `move` Edit; `execute` Execute; else Other.

Limits at full access: 64 MiB read in total, 65536 frames. Frame size stays 1 MiB and the
input buffer 8 MiB.

### 6.6 Pi

`allowed_tools` becomes a live grant. ReadOnly needs `find`, `grep`, `ls`, `read`.
Full access needs `bash`, `edit`, `find`, `grep`, `ls`, `read`, `write`. If any is not granted
the session is refused; the list is never trimmed. The CSV comes from `admit_tools`.

At a tool level `toolcall*` updates and `tool_execution_update` are ignored.
`tool_execution_start` and `tool_execution_end` need `toolCallId` and `toolName`, and the end
needs a Boolean `isError`. They are accepted while the machine is `.Streaming`, `.Retrying` or
`.Fresh`, otherwise they are a protocol error. The machine does not change. Kinds: `read`,
`ls` Read; `grep`, `find` Search; `edit`, `write` Edit; `bash` Execute; else Other.
Limits at a tool level: 64 MiB stdout; the frame limits stay.

A provider 429 after a tool started is no longer retryable, through `tool_ledger_error`.

### 6.7 Leader exit while a tool child holds stdout (Cursor, Pi)

At a tool level the end of output is EOF, **or** an empty pipe after the leader has exited.
In each read step, only while `!t.eof`:

1. Before the read: `gone := t.h.config.access != .Locked && process.inspect_exit(child).state != .Running`
2. Read once, as today, and feed the bytes.
3. If the read says `.Would_Block` and `gone` is true, set `t.eof = true`. `.Interrupted` does
   not count.

The order matters. Everything the leader wrote was in the pipe before `gone` became true, so
an empty pipe afterwards proves that its output was read completely. Inspecting after the read
could lose a last record. No drain counter is needed: a child that keeps writing is stopped by
the record rules (nothing may follow a terminal result), the byte limits and the deadline.

All existing code after `t.eof` stays and decides as before: an unterminated tail, a missing
result, an unclean exit or a lost child still fails. In Pi the step is in `pump`, so a leader
that dies in the middle of a turn is also reported at once instead of at the deadline.
`inspect_exit` does not consume the status, so the later inspection and `shutdown` see the same
exit, and the residual KILL ends the tool child.

**Locked keeps waiting for EOF.** The review proposed the change for every level. That would
break tests which must stay: `held_pipe` in `tests/cursor/consumer/main.odin:473` and
`pi_rpc/tests/consumer/main.odin:545` require `.Transport` with the timeout code at the locked
level, where no descendant is expected. Hence the condition on the level.

Checked in a scratch copy of the base, one unoptimized build per run **[run]**: with this step
and the level locked, both existing consumers pass unchanged. With the level set to full
access, the `held_pipe` turn succeeds in both drivers instead of timing out (so that old
expectation then fails, as intended).

The machines and models do not change. Their `eof` and `drained` steps mean "the leader's
output is complete", which both forms of evidence establish.

## 7. Ownership and failure paths

| Event | Owner and result |
|---|---|
| Unknown level | core, `.InvalidParams`, 0 opens |
| Level the driver cannot express, missing Pi grant, `trusted_profile` with tools | driver, `.UnsupportedCapability`, no child and no private directory |
| Codex echo missing or different | open fails `.Protocol`; prompt never written; child reaped |
| Claude mode missing or different, or no init before a successful result | `.Protocol`; the prompt was already on stdin, so the outcome is unknown |
| Empty or oversized tool ID, 4097th ID, 4097th denial | `.Protocol`, stop the group |
| ID copy fails | `.OutOfMemory`, stop the group |
| Cancel or deadline while a tool runs | existing path: vendor interrupt where one exists, then TERM, KILL, residual KILL, reap |
| Success with a tool child still in the group, also one that holds stdout | leader exit observed (6.7), residual KILL before reap; the result stands |
| Leader dies in the middle of a turn, tool child holds stdout | Cursor, Pi: the present missing-result or process error, without waiting for the deadline. ACP: deadline, see section 13 |
| Core rejects or cancels after the driver succeeded with `started > 0` | core sets `unknown_outcome`, clears `retryable` (section 5) |
| Sink refuses a tool event | same as any refused event: `.Cancelled` |

Ledger IDs are owned copies, wiped by `tool_ledger_destroy`. The ledger must judge the
error after cleanup errors were merged. A `defer` cannot do that (section 14), so it is
applied after the prompt procedure has returned.

## 8. What Lean and Quint must establish

**Lean, new `agent/proofs/Tools.lean`.** The ledger has arithmetic and per-ID state. Prove
that both operations keep the invariant, that `finished + failed <= started <= 4096` (so
`u32` cannot overflow), and that a repeated start or end changes nothing. The file below
passes `raven lean prove`, including its axiom audit **[run]**:

```lean
namespace MikoTools

/-- One reported tool: its ID and whether its end was accounted. -/
structure Entry where
  id : Nat
  closed : Bool

structure Ledger where
  entries : List Entry := []
  started : Nat := 0
  finished : Nat := 0
  failed : Nat := 0

def limit : Nat := 4096

def known (l : Ledger) (id : Nat) : Bool := l.entries.any (fun e => e.id == id)

def openId (l : Ledger) (id : Nat) : Bool := l.entries.any (fun e => e.id == id && !e.closed)

def close (id : Nat) (es : List Entry) : List Entry :=
  es.map (fun e => if e.id == id then { e with closed := true } else e)

def start (l : Ledger) (id : Nat) : Ledger :=
  if known l id then l
  else if l.entries.length ≥ limit then l
  else { l with entries := ⟨id, false⟩ :: l.entries, started := l.started + 1 }

def count (l : Ledger) (ok : Bool) : Ledger :=
  if ok then { l with finished := l.finished + 1 } else { l with failed := l.failed + 1 }

def finish (l : Ledger) (id : Nat) (ok : Bool) : Ledger :=
  if known l id then
    if openId l id then count { l with entries := close id l.entries } ok else l
  else if l.entries.length ≥ limit then l
  else count { l with entries := ⟨id, true⟩ :: l.entries, started := l.started + 1 } ok

def closedCount (es : List Entry) : Nat := es.countP (fun e => e.closed)

/-- Counters are exactly the ledger contents, within the entry limit. -/
def Inv (l : Ledger) : Prop :=
  l.started = l.entries.length ∧ l.entries.length ≤ limit ∧
  l.finished + l.failed ≤ closedCount l.entries

theorem close_length (id : Nat) (es : List Entry) : (close id es).length = es.length := by
  simp [close]

theorem closedCount_cons (e : Entry) (es : List Entry) :
    closedCount (e :: es) = closedCount es + (if e.closed then 1 else 0) := by
  simp [closedCount, List.countP_cons]

theorem close_cons (id : Nat) (e : Entry) (es : List Entry) :
    close id (e :: es) =
      (if e.id == id then { e with closed := true } else e) :: close id es := rfl

theorem close_mono (id : Nat) (es : List Entry) :
    closedCount es ≤ closedCount (close id es) := by
  induction es with
  | nil => simp [close, closedCount]
  | cons e es ih =>
    rw [close_cons, closedCount_cons, closedCount_cons]
    cases hi : (e.id == id) <;> cases hc : e.closed <;> simp [hc] <;> omega

theorem close_strict (id : Nat) (es : List Entry)
    (h : es.any (fun e => e.id == id && !e.closed) = true) :
    closedCount es + 1 ≤ closedCount (close id es) := by
  induction es with
  | nil => simp at h
  | cons e es ih =>
    have m := close_mono id es
    rw [close_cons, closedCount_cons, closedCount_cons]
    rw [List.any_cons] at h
    cases hi : (e.id == id) <;> cases hc : e.closed <;> simp only [hi, hc] at h ⊢ <;>
      first
        | (have r := ih (by simpa using h); simp [hc]; omega)
        | (simp; omega)

theorem init_inv : Inv {} := by simp [Inv, closedCount]

theorem start_inv (l : Ledger) (id : Nat) (h : Inv l) : Inv (start l id) := by
  obtain ⟨a, b, c⟩ := h
  unfold start
  split
  · exact ⟨a, b, c⟩
  · split
    · exact ⟨a, b, c⟩
    · refine ⟨by simp [a], by simp; omega, ?_⟩
      simpa [closedCount, List.countP_cons] using c

theorem finish_inv (l : Ledger) (id : Nat) (ok : Bool) (h : Inv l) : Inv (finish l id ok) := by
  obtain ⟨a, b, c⟩ := h
  unfold finish
  split
  · split
    · rename_i ho
      have s := close_strict id l.entries ho
      have n := close_length id l.entries
      cases ok <;> simp only [count, Inv] <;>
        refine ⟨by simp [n, a], by simp [n, b], by simp; omega⟩
    · exact ⟨a, b, c⟩
  · split
    · exact ⟨a, b, c⟩
    · cases ok <;> simp only [count, Inv, closedCount] at * <;>
        refine ⟨by simp [a], by simp; omega, by simp; omega⟩

/-- finished and failed never exceed started, and no counter exceeds the limit. -/
theorem counts_bounded (l : Ledger) (h : Inv l) :
    l.finished + l.failed ≤ l.started ∧ l.started ≤ limit := by
  obtain ⟨a, b, c⟩ := h
  have : closedCount l.entries ≤ l.entries.length := List.countP_le_length
  omega

/-- A repeated start changes nothing. -/
theorem start_known (l : Ledger) (id : Nat) (h : known l id = true) : start l id = l := by
  simp [start, h]

/-- A repeated end changes nothing. -/
theorem finish_closed (l : Ledger) (id : Nat) (ok : Bool)
    (h : known l id = true) (c : openId l id = false) : finish l id ok = l := by
  simp [finish, h, c]

end MikoTools
```

**Quint: nothing new.** The ledger is sequential, with no ownership or interleaving to
explore; the exhaustive Odin test ties the code to the specification. Claude's `.Emit`,
Codex's `.Display`, Cursor's progress step and Pi's streaming phase already model what tool
events do to each lifecycle, and section 6.7 only changes what evidence raises `eof`.
The existing models must stay unchanged and keep passing. If an implementer finds a driver machine must change, its `.qnt`, proof and replay change with it.

## 9. Acceptance tests

Expected values are literals written from this document, never built from production
constants or procedures.

### 9.1 Unit tests

* `agent/tools_test.odin`: every sequence of up to 6 operations over 2 IDs and
  {start, end ok, end failed}: 55,987 sequences. The oracle reads only the sequence:
  `started` is the number of distinct IDs mentioned, and the first end of each ID decides
  finished or failed. Also: ID lengths 0, 256, 257; entry 4096 and 4097; denial 4096 and
  4097; allocation failure; `tool_ledger_error` with 0 and 1 started, and with no error.
* `agent/session_test.odin`: levels 0 to 3 reach the scripted driver, level 4 is
  `.InvalidParams` with 0 opens; `result.tools` survives `run_turn`; IDs round-trip and `""`,
  `Read-Only` and `full` do not parse. The `.Locked` `describe_config` text is unchanged.
* `agent/session_test.odin`, invariant 5 in core: a scripted `.Finish` with
  `tools.started = 1` and (a) blank text gives `.EmptyResponse`, (b) a cancel token that trips
  after the driver's last poll gives `.Cancelled`, (c) a sink that refuses the final flush
  gives `.Cancelled`, (d) a failing copy of the result gives `.OutOfMemory`. Each has
  `unknown_outcome` true, `retryable` false and 1 attempt. (a) and (b) with `started = 0` keep
  `unknown_outcome` false.
* Each driver: one admission test per level, a frame test per row of section 6, and existing
  locked tests left as they are.
* `httpturn`: each tool level is `.UnsupportedCapability` with 0 transport calls.

### 9.2 Offline consumer `tests/full_access`

One fixture program, copied under the names `claude`, `codex`, `cursor`, `acp` and `pi`,
chooses its dialect from the last component of `argv[0]` and its scenario from the file
`scenario` in its working directory. It records argv (with lengths), environment names and
stdin lines in files. It must import no Miko package.

`tool_child` scenarios fork a child that ignores TERM, keeps stdout open, writes its PID to
`tool.pid` and exits by itself after 20 seconds, so a broken build leaves nothing behind. In
`success child` the turn deadline is 30 seconds and `run_turn` must return within 5 seconds.
Without that time limit the check would prove nothing: a driver that waits for EOF would
succeed once the child exits by itself, and the PID would be gone.

| Label | Check |
|---|---|
| `<driver> <level> argv` or `wire` | exact equality with the literals of section 6, for every supported cell of section 1 |
| `<driver> locked golden` | exact equality with the goldens below |
| `<driver> <level> refused` | every refused cell: `.UnsupportedCapability`, no launch record |
| `pi grant` | full access with `write` not granted is refused, no launch record |
| `codex profile` | `trusted_profile` with a tool level is refused, no launch record |
| `<driver> counts` | script: A starts twice, B starts, A ends ok twice, B ends failed, C ends ok without a start. Result: started 3, finished 2, failed 1; exactly 5 tool warnings, in this order: A started, B started, A finished, B failed, C finished. The same for all five drivers |
| `<driver> denial` | claude, codex, cursor, acp: one denial, turn succeeds, denied 1, one `.PermissionDenied` |
| `acp grant` | `allow_once` chosen although `allow_always` is listed first; foreign session, missing options and OpenCode ReadOnly are not granted |
| `codex echo` | absent, `readOnly` for full access, and `externalSandbox` each fail open; fixture saw no `turn/start` |
| `claude mode` | field absent, `default`, and no `system`/`init` record at all before text and a successful `result`: each fails `.Protocol` with code 17 |
| `codex empty` | a tool runs, no text, turn completed: `.EmptyResponse` from core, unknown outcome, not retryable, 1 attempt |
| `<driver> outcome` | failure after a tool start: unknown outcome, not retryable, 1 attempt. claude uses an error `result`, pi a 429 |
| `<driver> cancel`, `deadline`, `success child` | outcome as expected and `tool.pid` gone within 2 seconds of return; for `success child` also the 5 second limit above |
| `<driver> secrecy` | tool name, argument, output and path canaries appear in no event, error or result |

Level words in labels are `locked`, `read`, `workspace` and `danger`. Refusal checks grant everything
else the driver needs (for Pi, all seven tools), so only the level can cause the refusal. Argv and
wire records are compared before the turn's outcome. In `cancel` the leader exits on TERM and only
the tool child ignores it, so the residual KILL is what must end the child.

On the first failure the consumer kills any recorded tool PID, prints `FAIL <label>` to
stderr and exits 1. Success prints `full access ok`.

Locked goldens, copied from the base source:

```
claude: -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --tools "" --permission-mode dontAsk --disable-slash-commands --strict-mcp-config --mcp-config {"mcpServers":{}} --no-session-persistence
codex:  {"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"<cwd>","sandbox":"read-only","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,"web_search_request":false,"apps":false,"collab":false,"dynamic_tools":false}}}}
cursor: --print --output-format stream-json -- <prompt>
acp:    acp
        OPENCODE_CONFIG_CONTENT={"share":"disabled","autoupdate":false,"permission":{"*":"ask","edit":"ask","bash":"ask","webfetch":"ask"}}
        permission reply: {"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"cancelled"}}}
pi:     --mode rpc --no-session --no-extensions --no-skills --no-prompt-templates --no-themes --no-context-files --no-mcp --no-approve --no-tools
```

Here `""` is one empty argument, and `<cwd>` and `<prompt>` are the test's own values.

### 9.3 Mutation controls

`tests/full_access/mutations.py FIXTURE_DIR WORK` copies the needed packages and the consumer
into `WORK/mutant-<name>`. It first builds and runs an **unmutated** copy, which must pass.
Then, for each row, it replaces one anchor that must occur exactly once, builds, runs with a
60 second timeout and requires exit 1 and the named label. A build failure, a timeout or a
different label fails the control. It never edits the checkout.

| Name | File and change | Required label |
|---|---|---|
| `downgrade` | `claude/request.odin`: `"bypassPermissions"` to `"acceptEdits"` | `FAIL claude danger argv` |
| `double_count` | `agent/tools.odin`: `if tool_find(l, id) >= 0 {` to `if false {` | `FAIL claude counts` |
| `retryable` | `agent/tools.odin`: `out.unknown_outcome = true` to `out.unknown_outcome = e.unknown_outcome` and `out.retryable = false` to `out.retryable = e.retryable` | `FAIL claude outcome` |
| `echo` | `codex/frames.odin`: `if !sandbox_echo_ok(h.access, result) {` to `if false {` | `FAIL codex echo` |
| `orphan` | `process/child.odin`: remove `signal_group(pid, SIGKILL)` directly after `if stop_step(&st.s, .Residual_Kill) {` | `FAIL claude cancel` |
| `init` | `claude/frames.odin`: `return r.h.access != .Locked && !r.mode_ok` to `return r.h.access != .Locked && false` | `FAIL claude mode` |
| `core` | `agent/session.odin`: `if result.tools.started > 0 && (!report.ok \|\| t.cancelled) {` to `if false {` | `FAIL codex empty` |
| `cursor_wait` | `cursor/driver.odin`: `gone := t.h.config.access != .Locked && process.inspect_exit(child).state != .Running` to `gone := false` | `FAIL cursor success child` |
| `pi_wait` | `pi_rpc/driver.odin`: the same line and replacement | `FAIL pi success child` |
| `refusal` | `pi_rpc/options.odin`: `case .WorkspaceWrite: return nil, false` to `case .WorkspaceWrite: return PI_DANGER_TOOLS[:], true` | `FAIL pi workspace refused` |

So that labels are deterministic, the consumer runs drivers in the order claude, codex,
cursor, acp, pi and, within each, the checks in the order of the table in 9.2. The
`\|` in the table is Markdown escaping for `|`. The
`double_count` mutation was tried on the draft ledger and the exhaustive test rejected it
**[run]**; the others have not been run.

## 10. The mise task

Append to `mise.toml` exactly:

```toml
[tasks."verify:full-access"]
description = "Access levels: ledger proof and tests, exact driver switches, refusals, tool accounting, group cleanup and mutation controls"
depends = ["build:raven"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
work="$RAVEN_RUN_DIR"
.raven/raven lean prove agent/proofs/Tools.lean
if grep -nE '\b(sorry|admit)\b' agent/proofs/Tools.lean; then exit 1; fi
odin test agent -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/agent-tests"
mkdir "$work/bin"
odin build tests/full_access/fixture -vet -out:"$work/fixture"
for name in claude codex cursor acp pi; do
  cp "$work/fixture" "$work/bin/$name"
done
for mode in none speed; do
  odin build tests/full_access/consumer -vet -o:"$mode" -out:"$work/consumer-$mode"
  mkdir "$work/run-$mode"
  python3 -I -c 'import subprocess,sys; subprocess.run(sys.argv[1:],timeout=120,check=True)' "$work/consumer-$mode" "$work/bin" "$work/run-$mode"
done
python3 -B tests/full_access/mutations.py "$work/bin" "$work"
'''
```

and add `"verify:full-access"` to the end of the `depends` list of `[tasks.test]`. No task is
removed or weakened.

## 11. Files

**Add:** `agent/tools.odin`, `agent/tools_test.odin`, `agent/proofs/Tools.lean`,
`tests/full_access/fixture/main.odin`, `tests/full_access/consumer/main.odin`,
`tests/full_access/mutations.py`.

**Change:**

* `agent/`: `types.odin`, `catalog.odin`, `session.odin`, `redact.odin`, `session_test.odin`,
  `redact_test.odin`, `design.md`
* `claude/`: `request.odin`, `options.odin`, `frames.odin`, `session.odin`, tests, `design.md`
* `codex/`: `wire.odin`, `options.odin`, `frames.odin`, `turn.odin`, tests, `design.md`
* `cursor/`: `options.odin`, `frames.odin`, `stream.odin`, `driver.odin`, tests, `design.md`
* `acp/`: `options.odin`, `launch.odin`, `protocol.odin`, `stream.odin`, `exchange.odin`,
  `driver.odin`, tests
* `pi_rpc/`: `options.odin`, `frames.odin`, `driver.odin`, tests
* `httpturn/`: `requests.odin`, tests, `design.md`
* `mise.toml`, `README.md`, `ODIN-PACKAGES.md`

**Do not touch:** `vendor/`, `process/`, `wire/`, any `.qnt`, existing `.lean` files, existing
fixtures. Delete no tracked file.

## 12. Implementation instructions

1. Add `Access_Level`, `Session_Config.access` and `Turn_Result.tools` as in section 5. Add
   the two ID procedures to `agent/catalog.odin`.
2. Create `agent/tools.odin` and `agent/proofs/Tools.lean` from sections 5 and 8, and
   `agent/tools_test.odin` from 9.1.
3. In `validate_request`, reject an unknown level right after the vendor check. Copy `tools`
   in `turn_complete`. Add the block of section 5 to `turn_drive`, with its `if` line exactly as
   written. Extend `describe_config`. Add the tests. Run `mise run test:agent`.
4. httpturn: in `validate_config`, after the vendor checks, return `unsupported(...)` if
   `config.access != .Locked`. Run `mise run test:httpturn`.
5. Claude `request.odin`: keep `FIXED_ARGS`. Add
   `fixed_args(access, out: ^[ARGS_MAX]string) -> int` as the only source of the fixed part,
   and use it in `argv_layout` and `build_argv`. Append a parameter
   `access: agent.Access_Level = .Locked` to `argv_layout`, `argv_entries`,
   `argv_storage_bytes` and `resolve_claude`, so existing callers compile. Write the string
   `"bypassPermissions"` exactly once.
6. Claude `options.odin`: store `access` in `Handle`; pass it at all sizing calls in
   `open_session`; reject a level above `.DangerFullAccess`.
7. Claude `frames.odin`, `session.odin`: add `tools: agent.Tool_Ledger` and `mode_ok: bool`
   to `Run`. Branch on `r.h.access` at each `deny` site listed in section 2, following the
   table in 6.2; `.Locked` takes the old path. `scan_tools` returns at the first tool, so add
   a separate walk for tool levels. Add `mode_missing` and use it in that walk and in
   `on_result`, as in 6.2. In the prompt procedure pass the result of `decide`
   through `tool_ledger_error`, or set `result.tools`.
8. Run `mise run test:process` and `mise run verify:claude`.
9. Codex `wire.odin`: add `THREAD_CONFIG_TOOLS` and a trailing `access := .Locked` parameter
   on `build_thread_start`. `options.odin`: apply the `trusted_profile` rule, store `access`
   on the handle **before** `spawn_session`, init the ledger in `init_handle` and destroy it
   in `release_handle`.
10. Codex `frames.odin`: add
    `sandbox_echo_ok(access: agent.Access_Level, result: wire.Json) -> bool`, holding the
    present rule for `.Locked`, and call it as `if !sandbox_echo_ok(h.access, result) {`. Pass
    `h.access` in `advance`. Add `tool_id`, `tool_kind`, `tool_change` to `Mapped`. In
    `map_note` fill them and return `.Display`; in `deliver` call the ledger first and return
    without an event if the change is `.None`. Add `P_TOOL_LIMIT :: 29`. In `handle_request`
    count the denial when `.Emit_Denied` is set and the level is not `.Locked`.
11. Codex `turn.odin`: pass the final error through `tool_ledger_error` and set
    `result.tools`. Run `mise run test:codex` and `mise run verify:codex`.
12. Cursor: refuse `.WorkspaceWrite` in `validate_config`. Append `access := .Locked` to
    `build_request`; set `ARGV_MAX :: 15`. Add tool fields to `Record`, filled by `classify`
    without rejecting anything new; reject missing fields in `stream_record` only at a tool
    level. Add `access`, the ledger and the three limits to `Stream`, with zero limits meaning
    today's constants, because tests build `Stream` directly. Size `s.line` from the chosen
    limit. Apply 6.7 in the read loop of `run_stream`, with the `gone` line exactly as written.
    The `held_pipe` test must pass unchanged. Run `mise run test:cursor`.
13. ACP: split the combined refusal so `.ReadOnly` and `.WorkspaceWrite` have their own
    message. Switch the OpenCode permission value. Add `permission_reply` and call it at the
    prompt-phase call site only. Handle tool updates before the usage branch, one ledger call
    per record (6.5). Add
    `read_limit` and `frame_limit` to `Stream`, zero meaning today's constants, and check
    them wherever `read_bytes` or `frames` is compared. Give `exchange` a trailing
    `ledger: ^agent.Tool_Ledger = nil`. Run `mise run test:acp`.
14. Pi: add `level_tools(access) -> (names: []string, ok: bool)` with package-level arrays
    `PI_READ_TOOLS` and `PI_DANGER_TOOLS`, and the exact line
    `case .WorkspaceWrite: return nil, false`. In `validate_config` require every name to be
    granted. In `prompt_turn` build the CSV with `admit_tools` and pass it to `launch`. Add
    tool fields to `Frame`; branch in `handle_frame`. Apply 6.7 in the read block of `pump`, with
    the `gone` line exactly as written; `drain` does not change. Setting `t.eof` there also sets
    `progressed`. The `held_pipe` test must pass unchanged. Update the comments that say the list
    never launches. Run `mise run test:pi-rpc`.
15. Write the fixture, then the consumer, then `mutations.py`, from section 9. Add the task
    from section 10.
16. Update `agent/design.md` (declarations and the "Explicit `.NoTools`" bullet), the driver
    designs, `ODIN-PACKAGES.md`, and `README.md`: the table of section 1, a warning that full
    access runs unsandboxed as the calling user, and the ACP and Antigravity permission
    bullets.
17. Run each separately, in the foreground, and record exit status and log path:
    `test:agent`, `verify:claude`, `verify:codex`, `test:codex`, `test:cursor`, `test:acp`,
    `test:pi-rpc`, `test:httpturn`, `test:consumer`, `test:isolated`, `verify:packages`,
    `verify:full-access`, then `mise run test`. Check that `git diff --stat` shows nothing
    under `vendor/`, `process/` or `wire/`, and no deletion.

If an existing locked test needs a changed expectation, stop: invariant 1 is broken.

## 13. Deliberately left open

* **Live vendors.** Nothing here has run against a real provider. Most at risk: Claude's
  `permissionMode` field, Cursor's `--mode ask` mapping and its result shape, and whether
  every ACP agent asks permission in the documented form.
* **Detached tool processes.** A tool that calls `setsid` or makes its own group escapes the
  group signal. The vendor's own interrupt is the only remedy today. Fixing this needs
  descendant tracking in `process`.
* **ACP leader crash.** If an ACP agent dies in the middle of a turn while a tool child holds
  stdout, the turn fails at its deadline instead of at once. The group is still killed and the
  outcome is still unknown. A finished ACP turn is not affected.
* **Environment.** Codex and Cursor children get no `PATH`; Codex, Cursor, ACP and Pi use a
  private home. Full access does not widen that. Tools installed outside the system
  directories may not be found, which Noko must know before it switches over.
* **Refused cells.** Cursor, ACP and Pi workspace-write, and ACP read-only, wait for a
  vendor switch that can be shown to confine. Muse's `--disable-write` and `--disable-shell`
  are candidates, if `muse acp` accepts them.
* **Still off at every level:** web search, MCP servers, slash commands, subagents in Codex,
  images beyond today's support, and interactive permission prompts. Full access therefore
  means unrestricted local tools, not every vendor feature.
* **Codex home** lies inside the workspace, so a workspace-write agent can modify it.
* **Failed turns** report counts only through events; `Agent_Error` has no counts.
* **Existing behaviour not changed here:** Pi usage reflects the last assistant message, not
  the sum over a tool turn; locked Cursor and Pi turns still wait for EOF until the deadline; Pi auto-retry followed by further output may fail as a protocol
  error; Cursor `thinking` deltas with text are shown as answer text while streaming.

## 14. Implementation notes

* **Deferred statements cannot change a returned value** in Odin dev-2026-12 (checked
  with a small program). `cursor`, `acp` and `pi_rpc` therefore wrap their prompt
  procedure and apply the ledger to what it returned.
* **Found, not fixed:** for the same reason the existing
  `defer { ... record_cleanup_error(h, &err, close_err) }` in `acp/driver.odin` and
  `pi_rpc/driver.odin` cannot change the returned error, so a shutdown failure after an
  otherwise successful turn is not reported there. This predates the slice and applies
  at every level.
* `agent/redact.odin` `sanitize_error` keeps `unknown_outcome` when copying the message
  fails.
* Section 9.2 labels for tool levels are `<driver> <level> argv`, and `codex <level>
  wire`; ACP has `acp danger argv` and `acp danger wire`.
