# Miko strict limits: one rule for every provider
Base: `0dfe696` on `integration/miko-codex-strict`. Status: implemented. The independent gate follows this slice. The baseline table records gaps at the base commit.
Requests: `notes/miko-codex-strict/requests.md` items 1, 2, 3 and 5, and the owner order of 2027-01-02, which extends them to every provider. Item 4 (launch prefix) stays for later.

Evidence marks:
* **[schema]** Codex 0.180.0 `app-server generate-json-schema`, run offline with an empty home and no network.
* **[help]** help text of the installed program, run the same way.
* **[docs]** Pi 1.7.0 documents shipped with the program.
* **[static]** text of the installed program, read without starting it.
* **[remembered]** known, not checked offline. The rule chosen is safe if it is wrong.

## 1. User journey
1. A host opens a `.Locked` turn with an ordinary AI program and has accepted that the program cannot prove its limits. It says so once, in `Session_Config.accept_unproven_limits`.
2. The answer arrives. `Turn_Result.unproven` names what nobody confirmed, so the host can show it.
3. If the program uses any tool, even one added next year, the turn ends with `.UnsupportedCapability` and the program is gone.
4. If the program reports other limits than asked, the host gets `agent.LIMITS_REFUSED` or `agent.MODEL_REFUSED` and can show the right text.
5. If the provider itself refuses a saved conversation, `conversation_refused` is set. A check that failed inside Miko never sets it.

## 2. Gap at the base commit
### 2.1 Table
"Ends as success" names the ways a tool use or a wrong limit passes today.

| Provider, level | Miko asks for | Provider confirms | Miko checks | Unknown tool, item, event, request | Ends as success today |
|---|---|---|---|---|---|
| Codex Locked | `read-only`, policy `never`, config without tools (`codex/wire.odin:196`) | policy, cwd, model, sandbox [schema]; nothing says "no tools" | sandbox, policy, cwd only if present; network and model never for `.Start` (`codex/frames.odin:206-216`, `codex/conversation.odin:45`) | item ignored; request denied, turn goes on (`codex/frames.odin:608`) | `imageView`, `sleep`, `subAgentActivity`, `functionCallOutput`, any new item; any denied request; network on |
| Codex ReadOnly, WorkspaceWrite | the level's sandbox, config with tools (`wire.odin:203`) | the same | sandbox required | item ignored and not counted; request denied and counted | network on for `.Start`; an unknown item is missing from the counts |
| Codex Danger | full access, policy `never` | the same | sandbox required | the same | nothing is limited |
| Claude Locked | `--tools ""`, `dontAsk`, no MCP (`claude/request.odin:16`) | init record: `permissionMode`, `tools`, `mcp_servers` [remembered] | nothing (`claude/frames.odin:497`) | unknown record: `.Protocol`; unknown block ignored (`frames.odin:379`) | result blocks such as `web_search_tool_result`; init with tools or another mode |
| Claude ReadOnly, WorkspaceWrite, Danger | `plan`, `acceptEdits`, `bypassPermissions` | `permissionMode` | required and equal | unknown block ignored and not counted | an unknown block is missing from the counts |
| ACP Locked (Gemini/Antigravity, Cursor, Kiro, OpenCode, Muse) | OpenCode: `"*":"ask"`; the others nothing (`acp/launch.odin:80`) | nothing. No profile offers a no-tools switch [help] | nothing | update ignored; request cancelled, turn goes on (`acp/exchange.odin:154-166,209`) | **every** `tool_call`, and any `fs/*` or `terminal/*` call |
| ACP Danger | OpenCode: `"*":"allow"` | nothing | nothing | unknown update ignored | nothing is limited. ReadOnly and WorkspaceWrite are refused (`acp/options.odin:130`) |
| Cursor Locked | **nothing**; `--print` "has access to all tools" [help] (`cursor/options.odin:297`) | init `permissionMode` is the constant `"default"` [static], so nothing | nothing | unknown record: `.Protocol`; message blocks unseen | **every** `tool_call` is only a warning (`cursor/stream.odin:186`) |
| Cursor ReadOnly / Danger | `--mode ask --sandbox enabled` / `--force` | the same constant | nothing | unknown record: `.Protocol` | ReadOnly is never confirmed. WorkspaceWrite is refused |
| Pi Locked | `--no-tools` and no extensions, skills or MCP | nothing (`get_state` has no tool list [docs]) | model of `set_model` | unknown event: `.Protocol`; unknown message event ignored (`pi_rpc/frames.odin:281`) | `toolCall` blocks and `toolResult` messages inside `message_end` and `agent_end` |
| Pi ReadOnly / Danger | fixed `--tools` list | nothing | the model | the same | ReadOnly is never confirmed. WorkspaceWrite is refused |
| HTTP: OpenAI, Anthropic, Gemini, OpenRouter (Locked only) | a request without tools, or with web search if the host grants it (`httpturn/requests.odin:243,269,292`) | not needed: a provider cannot run a tool the request does not offer | nothing | ignored | stop `tool_use` and `tool_calls` are a success (`httpturn/codec.odin:208-252`); function calls are dropped |
| HTTP: CursorApi (Locked only) | nothing | nothing | nothing | ignored | the agent behind it may have used tools |

### 2.2 Other verified gaps
| Fact | Where |
|---|---|
| A failed check inside Miko is reported as a refusal by the provider | `codex/machine.odin:403-405`, `acp/exchange.odin:112-302`, `acp/driver.odin:133` |
| A wrong limit is an ordinary `.Protocol` error without a code of its own | `codex/frames.odin:206-223`, `claude/frames.odin:509` |
| Only `trusted_profile` opens a Locked Codex turn, and its text promises a restricted build | `codex/options.odin:31-36,215` |
| A Cursor record of any type with `subtype:"delta"` is answer text, even `tool_call` | `cursor/frames.odin`, `classify`, before the type switch |
| ACP drops notices read together with the final reply, so a tool notice there is lost | `acp/exchange.odin:15-37` |

### 2.3 Names compared offline
* Codex items [schema]: `userMessage hookPrompt agentMessage functionCallOutput plan reasoning commandExecution fileChange mcpToolCall dynamicToolCall collabAgentToolCall subAgentActivity webSearch imageView sleep imageGeneration enteredReviewMode exitedReviewMode contextCompaction`. Miko's `collabToolCall` is an older name and stays.
* Codex picture setting: `tools.view_image` is **rejected** as an unknown field. `features.view_image=false` is accepted, and `codex features list` then shows it off.
* Codex also accepts `features.multi_agent`, `image_generation`, `sleep_tool` and `hooks`. On the command line it rejects `include_apply_patch_tool` and `features.dynamic_tools`, which Miko already sends in the thread request. Whether that request is checked as strictly is unknown, so both stay.
* Pi message events, tool events, roles and block types were read from [docs]; section 5.5 uses them.
* Cursor record types [static]: `system user assistant thinking tool_call result connection retry interaction_query`.

## 3. The rule
An **item** is something the model or the program did in the turn: a Codex item, a content block, an ACP update, a Cursor or Pi record, an HTTP output item, or a request from the program to Miko. Each driver owns one short list of harmless items and one list of known tools. Everything else is unknown.

| | Locked | ReadOnly and up |
|---|---|---|
| harmless | shown or ignored | shown or ignored |
| known tool | stop | counted in the ledger, as today |
| unknown, with an ID | stop | counted as a tool of kind `.Other` |
| unknown, without an ID | stop | as today: ignored where the protocol is open (Codex, ACP, Claude blocks), `.Protocol` where Miko knows every record type (Claude, Cursor and Pi records) |

**Stop** means `.UnsupportedCapability`, code 0, no result, `unknown_outcome` by the existing rule, and the program ended and reaped before the call returns. Malformed JSON and malformed known fields stay `.Protocol`.

**Limits.** For each limit the provider's answer is one of three:
* *confirmed*: go on.
* *contradicted*: `LIMITS_REFUSED`, or `MODEL_REFUSED` for the model. No option accepts this.
* *not confirmed*: `LIMITS_UNPROVEN`, unless the host accepted it. If accepted, the limit is named in `Turn_Result.unproven`.

Where a provider can state a limit and Miko already requires it, acceptance does not replace it: the Codex sandbox and the Claude mode above Locked, every saved Codex conversation, and everything under `require_limits`. A missing one there is always `LIMITS_UNPROVEN`. Danger has no limit to prove.

### Invariants
* **I1** No Locked turn succeeds after an item outside the harmless list.
* **I2** No turn succeeds after a contradicted limit, whatever the host accepted.
* **I3** A turn with unconfirmed limits succeeds only if the host accepted them or, for Codex, vouched for the program. In the accepted case `unproven` is not empty.
* **I4** `conversation_refused` implies that the provider answered with an error. It is never set together with a limit code.
* **I5** After every stop the program and its group are gone when the call returns.
* **I6** A caller that sets `trusted_profile` and none of the new fields sees no new refusal, except for a tool, for `networkAccess: true` and for a contradiction that was `.Protocol` before.

## 4. Public API
New file `agent/limits.odin`. It imports nothing outside `base` and names no provider.

```odin
// Agent_Error.code of a limit failure. The kind is always .UnsupportedCapability.
LIMITS_REFUSED  :: i64(7001) // the provider reports another limit than asked
MODEL_REFUSED   :: i64(7002) // the provider reports another model than asked
LIMITS_UNPROVEN :: i64(7003) // not confirmed, and the host did not accept that

Limit :: enum u8 {Tools, Sandbox, Network, Approval, Folder}
Limits :: distinct bit_set[Limit; u8]

Activity :: enum u8 {Harmless, Tool, Unknown}
Activity_Rule :: enum u8 {Ignore, Count, Stop}

activity_rule :: proc(access: Access_Level, what: Activity, has_id: bool) -> Activity_Rule {
	if what == .Harmless do return .Ignore
	if access == .Locked do return .Stop
	if what == .Unknown && !has_id do return .Ignore
	return .Count
}

// A contradiction always wins over acceptance.
limits_error :: proc(refused, unproven: Limits, accepted: bool) -> Agent_Error {
	if refused != {} do return {kind = .UnsupportedCapability, code = LIMITS_REFUSED, message = "the provider did not apply the requested limits"}
	if unproven != {} && !accepted do return {kind = .UnsupportedCapability, code = LIMITS_UNPROVEN, message = "the provider does not confirm the requested limits"}
	return {}
}

model_error :: proc() -> Agent_Error {
	return {kind = .UnsupportedCapability, code = MODEL_REFUSED, message = "the provider did not apply the requested model"}
}
```

Each new field is the last of its struct:
* `Session_Config.accept_unproven_limits: bool`. Comment: "The host knows that the provider cannot confirm every limit of `access` and accepts that. It says nothing about the program itself. Contradicted limits are still refused."
* `Turn_Result.unproven: Limits`. Comment: "Limits nobody confirmed. The host accepted them."

`codex`:
* `codex.LIMITS_REFUSED`, `codex.MODEL_REFUSED` and `codex.LIMITS_UNPROVEN` are aliases of the `agent` constants.
* `Options.require_limits: bool` (default false), last field.
* `trusted_profile` keeps its meaning. Its comment gains: "An ordinary program is not one: use `Session_Config.accept_unproven_limits`."

No `Error_Kind` is added, because callers switch over it exhaustively. Values 7001-7003 do not meet the `P_` codes (1-33) or the HTTP codes.

Package edges do not change. Every driver already imports `agent`; `agent` imports no driver; drivers do not import each other.

Ownership: `Limits` and the codes are values. No new memory, thread or descriptor exists. Texts are constants. The Cursor folder comparison uses a stack buffer.

## 5. Behaviour per provider
### 5.1 Codex
Admission, for Locked only. At other levels `trusted_profile` stays refused as today.

| `trusted_profile` | `accept_unproven_limits` | Result |
|---|---|---|
| yes | no | opens as before; the host vouches, so `unproven` is empty |
| no | yes | opens; `unproven` has `.Tools` and whatever the reply left out |
| no | no | refused before launch: today's kind and text, code `LIMITS_UNPROVEN` |
| yes | yes | `.InvalidParams`, "choose either a restricted profile or accepted limits" |

Thread reply:

| Check | `.Start` | `.Start` with `require_limits` | Create, Resume |
|---|---|---|---|
| policy, cwd, sandbox present but different | LIMITS_REFUSED | same | same |
| `networkAccess: true` below Danger | LIMITS_REFUSED | same | same |
| `networkAccess` missing | fine: the schema default is false | same | same |
| policy or cwd missing below Danger; sandbox missing at Locked | unproven | LIMITS_UNPROVEN | LIMITS_UNPROVEN |
| sandbox missing above Locked | LIMITS_UNPROVEN | same | same |
| sandbox not an object (no network value) | as today | LIMITS_UNPROVEN | LIMITS_UNPROVEN |
| `writableRoots` outside the folder (WorkspaceWrite), `thread.cwd` different | not checked | LIMITS_REFUSED | LIMITS_REFUSED |
| model different from a requested one | not checked | MODEL_REFUSED | MODEL_REFUSED |
| model missing | not checked | LIMITS_UNPROVEN | LIMITS_UNPROVEN |
| `thread.ephemeral` | not checked | must be `true`; `false` is LIMITS_REFUSED, missing is LIMITS_UNPROVEN | must be `false`, else `.Protocol` |
| thread ID, `thread.status` | ID as today | both as for a saved one, `.Protocol` | `.Protocol` |

A malformed field (wrong JSON type) stays `.Protocol`. The first failing check in this order decides: malformed, refused limit, model, missing.

During a turn at Locked:
* Harmless items: `userMessage agentMessage reasoning plan contextCompaction`. Every other `item/started` or `item/completed` stops.
* Other notices starting with `item/` stop, except `item/agentMessage/delta`, `item/plan/delta` and `item/reasoning/*`. So do `hook/*`, `autoApprovalReview/*`, and `turn/diff/updated` with a nonempty `diff`. All other turn notices are progress.
* After the first byte of `turn/start`, every request stops the turn without an answer or event, except an account refresh (`account/` … `/refresh`, today only `account/chatgptAuthTokens/refresh`) and `attestation/generate`, which are answered as today. The code tests the prefix and the suffix, because `tests/custom_models/check_names.py` allows no model family name in production code. The answer to a refresh is an error and grants nothing. This holds for any thread ID, because a request from a subagent is a tool too. Before that byte requests are answered as today.
* `model/rerouted` stops with `MODEL_REFUSED` if `require_limits` is set. Otherwise it is progress, as today.

Above Locked, `imageView` counts as `.Read`; other unknown items with an ID count as `.Other`.

`THREAD_CONFIG` becomes exactly this. `THREAD_CONFIG_TOOLS` does not change.
```text
{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false,"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}
```

### 5.2 Claude
* Harmless blocks at Locked: `text thinking redacted_thinking` in assistant messages and stream events; `text image` in user messages. Harmless deltas: `text_delta thinking_delta signature_delta citations_delta`. Any other block or delta goes through the existing `deny`.
* Unknown record types, `tool_progress` and `tool_use_summary` at Locked go through `deny` too. Above Locked nothing changes.
* System records at Locked: subtypes starting with `task_` or `hook_`, and `permission_denied`, go through `deny`. Other subtypes are status, because Miko has no verified full list.
* Init at Locked: `permissionMode` must be `dontAsk` (`.Approval`), `tools` an empty array and `mcp_servers` absent or empty (`.Tools`). Different is `LIMITS_REFUSED`, missing is unproven. No init before the result means both are unproven.
* Above Locked, the three `P_ACCESS_MODE` failures become `LIMITS_REFUSED` (different mode) or `LIMITS_UNPROVEN` (no mode). The constant stays, so callers compile.
* Above Locked, an unknown block with `id` is counted as started, one with `tool_use_id` as ended.
* The init model is not compared: an alias such as a family name resolves to another text.

### 5.3 ACP
* Harmless updates at Locked: `agent_message agent_message_chunk agent_thought_chunk user_message_chunk plan plan_update plan_removed available_commands_update current_mode_update config_option_update session_info_update usage_update usageUpdate`, and `state_update` in version 2.
* While the prompt runs, any other update and any call from the program stops the turn. A permission request is first answered with `cancelled` and reported as `PermissionDenied`, as today. The same test applies to notices read together with the final reply.
* Notices before the prompt (loaded history) and stale ones stay ignored.
* Notices other than `session/update` are vendor extensions and stay ignored.
* `.Tools` at Locked is always unproven. Refused in `validate`, before launch, unless accepted.
* A model acknowledgement with another `modelId` is `MODEL_REFUSED`. Another `sessionId` stays `.Protocol`.
* `conversation_refused` is set only for `env.is_error` on New, Load or Set_Model.

### 5.4 Cursor
* Locked now sends `--mode ask --sandbox enabled`, without `--trust`. This asks for confinement; it proves nothing.
* `.Tools` and `.Sandbox` at Locked and `.Sandbox` at ReadOnly are always unproven. Refused in `validate_config` unless accepted.
* Harmless records at Locked: `text result user thinking`, `assistant` with only `text` and `thinking` blocks, `system` with `init` or no subtype, and `connection` and `retry`. `tool_call`, `interaction_query`, other system subtypes and unknown types stop.
* `connection` and `retry` are status records of the installed program [static] and become inert at every level. Today they break the turn as `.Protocol`.
* `subtype:"delta"` makes answer text only for a record with no type or type `text`, `assistant` or `thinking`. Any other type is judged by its type.
* Init below Danger: a `cwd` naming another folder, compared with `process.real_path` on both sides, and a `permissionMode` outside `default ask plan` are `LIMITS_REFUSED`. Missing fields add nothing, because the level is unproven anyway.

### 5.5 Pi
* `.Tools` at Locked and ReadOnly is always unproven. Refused in `validate_config` unless accepted.
* Harmless message events: `start text_start text_delta text_end thinking_start thinking_delta thinking_end done`; `error` stays a failure.
* Harmless roles: `system user assistant branchSummary compactionSummary`. Harmless blocks: `text image thinking`. A `toolResult`, `bashExecution` or `custom` role, a `toolCall` block, or anything unknown stops a Locked turn, in `message_end` and in every message of `agent_end`. Blocks are judged when `content` is an array. A `user` message repeats the host's own input: its `content` in another shape carries no block and stays ignored, as at the base commit. For every other role such a shape is `.Protocol`.
* Unknown top-level events at Locked stop instead of `.Protocol`. Add to `inert_event` these documented names, which break turns today at every level: `compaction_start compaction_end session_info_changed thinking_level_changed entry_appended summarization_retry_scheduled summarization_retry_attempt_start summarization_retry_finished`.
* A `set_model` reply with another model or provider is `MODEL_REFUSED`.

### 5.6 HTTP
* New `Item_Kind.Tool`. A run that meets one ends as in section 3. `STOP_TOOL_USE` stays as a constant, but a terminal with it is a stop, not a success.
* OpenAI: `response.output_item.added|done` and `response.output[]`: harmless `message reasoning`, and `web_search_call` if the host granted web search. A nonempty `response.tools` without that grant is `LIMITS_REFUSED`.
* Anthropic: harmless blocks `text thinking redacted_thinking`; with the grant also `server_tool_use`, `web_search_tool_result` and `input_json_delta`.
* Gemini: a part may hold only `text thought thoughtSignature`.
* OpenRouter: a nonempty `delta.tool_calls` is a tool. Harmless delta fields: `role content reasoning reasoning_details refusal annotations` (`annotations` holds the citations of a web search). Any other field stops, but a `null` or an empty array is the absence of an item and never stops.
* CursorApi: `.Tools` is always unproven. Refused in `validate_config` unless accepted.

## 6. State machines and proofs
| Model | Change |
|---|---|
| `codex/driver.qnt`, `codex/machine.odin` | Needed: who refused, and a request that stops, are state. See below |
| `agent/proofs/Limits.lean` (new) | The rule itself. See below |
| `codex/proofs/Codex.lean` | None: a limit failure is its `fault` step, a stopping request its `tool` step |
| Claude, Cursor, Pi, ACP, HTTP models | None: each stop uses an existing failure transition (`latch .Deny`, `machine_fail`, returned error, `Bad_Frame`) |

Codex model:
* State gains `limited: bool`. `refuse` splits: an error reply sets `refused` for a kept conversation; an invalid reply does not.
* New actions: `reply_limits` (guard `pending == 2`; sets `limited`, fails), `request_tool` (guard `g_request` and `sent`; denials + 1, `tool_seen`, fails), `note_limit` (on `Match` it sets `limited` and fails, otherwise like every notice).
* `safe` gains `limited implies (failed and verdict != "success" and not(refused))`.
* Runs: `resume_mismatch_run` now expects `not(s.refused)`. New: `limits_refused_run`, `request_tool_run`, `reroute_run`. `denial_run` stays and describes the tool levels.
* `driver_kept.qnt` adds `do_reply_limits` to its list.

Lean, `namespace MikoLimits`, over the same enums as section 4:
* `locked_stops`: at Locked, `what != harmless` gives `stop`.
* `harmless_ignored`, and `known_tool_counted`: above Locked a known tool is never ignored.
* `refused_never_accepted`: a nonempty `refused` gives an error for both values of `accepted`.
* `success_iff`: no error exactly when `refused` is empty and `unproven` is empty or accepted.

`agent/limits_test.odin` checks the Odin side over the whole domain (4 x 3 x 2 and 32 x 32 x 2) against predicates written out from section 3, not by calling the procedure twice.

## 7. Acceptance tests
New `tests/strict_limits/`: `fixture/main.odin` (one program, dialect by its file name, scenario from a file, writes its process ID to `leader.pid`), `consumer/main.odin`, `verify.py`, `mutations.py`. Model them on `tests/full_access` and `tests/conversations`. Everything is scripted; HTTP uses a scripted transport inside the consumer.

Every expected value below comes from section 3 or 5. A label is printed as `FAIL <label>` and the consumer exits 1 at the first failure. After each turn with a program the consumer reads `leader.pid` and requires `kill(pid, 0)` to fail with `ESRCH` without waiting.

All five scenarios for one provider, then the next provider, in the order `codex claude acp cursor pi`, at Locked with `accept_unproven_limits`:

| Label | The program sends | Expected |
|---|---|---|
| `<p> clean` | a text answer with harmless items only | success; `unproven`: codex `{Tools}`, claude `{}`, acp `{Tools}`, cursor `{Tools, Sandbox}`, pi `{Tools}` |
| `<p> known tool` | codex `item/started` `imageView`; claude `tool_use`; acp `tool_call`; cursor `tool_call`; pi a `toolCall` block in `message_end`; then a normal end | `.UnsupportedCapability`, code 0, empty text, program gone |
| `<p> unknown item` | codex type `futureThing`; claude block `future_block`; acp update `future_update`; cursor record `future_record`; pi event `future_event`; then a normal end | the same |
| `<p> contradicted limit` | codex `networkAccess: true`; claude init with `tools:["Bash"]`; cursor init with `cwd` `/`; pi, and acp with a saved conversation, answer a model request with another model | code `LIMITS_REFUSED`; pi and acp `MODEL_REFUSED`; `conversation_refused` false |
| `<p> unproven refused` | `accept_unproven_limits` false; claude sends init without the fields | code `LIMITS_UNPROVEN`. Except for claude, no `leader.pid` exists |

Further cases:
* `codex request`: an approval request after `turn/start`: stop, program gone.
* `codex strict <case>` with `require_limits`: a full reply succeeds with `unproven == {Tools}`. Missing sandbox, policy, cwd and model give `LIMITS_UNPROVEN`. Another model gives `MODEL_REFUSED`. `ephemeral: false` gives `LIMITS_REFUSED`. No `turn/start` in the recorded input.
* `codex profile`: `trusted_profile` alone with a bare `{"thread":{"id":"t"}}` reply succeeds with `unproven == {}`; together with acceptance it is `.InvalidParams`.
* `codex refused`, `acp refused`: a saved conversation with an error reply sets `conversation_refused`; with a contradicted limit it does not.
* `acp late tool`: the tool notice and the final reply arrive in one write: stop.
* `<p> counted`, for codex and claude at ReadOnly: one unknown item with an ID: success, `tools.started == 1`.
* `http <vendor>` for the four streaming vendors: a tool call, an unknown item and a tool stop: stop. OpenAI with `tools` in the reply: `LIMITS_REFUSED`. OpenAI and Anthropic web search with the grant: success. CursorApi without acceptance: `LIMITS_UNPROVEN` and zero sends.

Codex unit tests repeat both tests asked for in request 1 (`imageView` and an unknown type at Locked).

### Mutation controls
`mutations.py` copies the packages as `tests/conversations/mutations.py` does. Each anchor must occur once, and the first failure must be the label.

| Name | File | Change | First failure |
|---|---|---|---|
| unknown | `agent/limits.odin` | `if access == .Locked do return .Stop` to `if access == .Locked && what == .Tool do return .Stop` | `codex unknown item` |
| picture | `codex/frames.odin` | add `"imageView"` to the harmless list | `codex known tool` |
| accepted | `agent/limits.odin` | `if refused != {} do` to `if refused != {} && !accepted do` | `codex contradicted limit` |
| gate | `agent/limits.odin` | `if unproven != {} && !accepted do` to `if false do` | `codex unproven refused` |
| late | `acp/exchange.odin` | skip the check in `validate_read_ahead` | `acp late tool` |

Codex must call `agent.limits_error` at admission and for the reply, or the last two `agent` mutants miss their label.

## 8. New mise tasks
Insert after `verify:conversation-controls`, and append `"verify:strict-limits"` to `[tasks.test] depends`:
```toml
[tasks."verify:strict-limits"]
description = "One limit rule for every provider: known tools, unknown items, contradicted and unproven limits, with scripted programs only"
depends = ["build:raven"]
shell = "bin/raven builds run -- sh -e -c"
run = 'python3 -B tests/strict_limits/verify.py "$RAVEN_RUN_DIR"'

[tasks."verify:strict-limits-controls"]
description = "Injected faults that the strict limit check must reject"
depends = ["build:raven"]
shell = "bin/raven builds run -- sh -e -c"
run = 'python3 -B tests/strict_limits/verify.py "$RAVEN_RUN_DIR" --controls'
```
`verify.py` follows `tests/conversations/verify.py`: private temporary folder, `odin check -vet`, the fixture built once, the consumer once per `check_modes.modes()`, controls only with `--controls` or in the release check, a timeout on every child. The five program names `codex claude acp cursor pi` are hard links to the one fixture file, not copies.

macOS scans a new program file at its first launch. Under load that took up to 9.2 s here, and Codex allows 10 s to start. `verify.py` therefore launches the fixture once before the links are made and the consumer starts, in an empty folder, with its own timeout, and requires exit 95 (no `scenario` file). Hard links share the scanned file; each copy would be scanned again. The limits of the turns stay as they are.

## 9. Implementation steps
Run the type check of the task after every edit (`typecheck.py "$PWD" 0dfe69603586e915bf0c6803d12c6e68e10e4943 prebuild`). Do not build to find compile errors.

1. **agent.** Add `limits.odin`, the two fields in `types.odin`, and `unproven = result.unproven` beside `tools` at `session.odin:563`. Add `limits_test.odin` and `proofs/Limits.lean`. Add one paragraph to `agent/design.md`.
2. **Codex machine.** Add `Reason.Limits`, `Note_Kind.Limit`, `Input.limits`, `Input.tool` and `Core.limited`. In `.Reply`, set `c.refused = true` only when `id == 2 && c.mode != .Ephemeral && in_.shape == .Error`; keep that text once, `tests/conversations/mutations.py` needs it. When invalid: with `id == 2 && in_.limits` set `limited` and `fail(c, .Limits)`, else `.Protocol`. In `.Request`, with `in_.tool && c.sent`: denials + 1, `tool_seen`, `fail(c, .Unsupported)`, no effect. In `step_note`, `.Limit` sets `limited` and fails with `.Limits`. Extend `core_safe`.
3. **Codex model and replay.** Make the changes of section 6. In `codex/replay/main.odin` add the three names to `NAMES` and `input_for`, and compare `limited`.
4. **Codex reply.** In `check_result` case 2, set `h.fail_code` and `h.limit_reply = true` for limit failures; `handle_reply` passes it as `Input.limits`. Keep the line `if !sandbox_echo_ok(h.access, result) {` once in `frames.odin`; its body returns REFUSED or, if the sandbox is missing, UNPROVEN. Collect `h.unproven`, then call `agent.limits_error`.
   * Move the network test of `kept_reply_ok` into its own procedure used for every thread ask; keep the anchor texts `found && h.access != .DangerFullAccess` and `found && h.access == .WorkspaceWrite` once each in `conversation.odin`.
   * Turn the rest of `kept_reply_ok` into `strict_reply`, called when `h.ask != .Start || h.require_limits`. Keep the text ` || (h.ask == .Resume && identity != h.ask_id)`.
   * `trusted_profile` clears `h.unproven` for a non-strict `.Start`.
5. **Codex turn.** Add `item_activity(type) -> agent.Activity` and use `agent.activity_rule` in `map_note`. Add the notice families, the request rule and the new `THREAD_CONFIG`. `outcome_error` maps `.Limits` to `.UnsupportedCapability` with `h.fail_code` and the text of section 4. Set `result.unproven`. Set `receipt_tool_activity` for every item that is not harmless.
6. **Codex options.** Add `require_limits`, the aliases, the admission table and the comments.
7. **Claude.** Section 5.2. Keep `return r.h.access != .Locked && !r.mode_ok` once. `latch` already takes kind and code; use it for the limit errors. Set `result.unproven` beside `session.odin:141`.
8. **ACP.** Section 5.3. Put the update test in one procedure used by `exchange` and `validate_read_ahead`. Delete every `conversation_refusal` call except the one under `env.is_error`, also in `driver.odin:133-135`. Put the gate at the end of `validate`, before the picture check. Set `unproven` beside `driver.odin:62`.
9. **Cursor.** Section 5.4. `Record` gains `activity` and the init fields; `stream_record` applies the rule. Put the gate last in `validate_config`. Update `build_request` and its comment. Set `unproven` beside `driver.odin:250`.
10. **Pi.** Section 5.5. `Frame` gains `activity`; `handle_frame` stops at Locked through the existing `.Tool` fault before it applies the frame. Put the gate last in `validate_config`; keep the `.WorkspaceWrite` line. Set `unproven` beside `driver.odin:764`.
11. **HTTP.** Section 5.6. `Parse_State` gains `web_search`. On `.Tool`, or a terminal with `STOP_TOOL_USE`, store the error in the run and step `.Bad_Frame`; `fault_error` returns the stored kind, code and text with the machine's `unknown_outcome`. Set `unproven` for CursorApi.
12. **Existing tests.** Change an expectation only where section 3 or 5 changes it.
    * Set `accept_unproven_limits = true` in the shared config helpers of Claude, Cursor, Pi, ACP and CursorApi tests and consumers, including `tests/{full_access,custom_models,image_input,conversations,connect,cursor}`. For Codex set it only where `trusted_profile` is false.
    * `codex/boundary_test.odin:616` and `observe_test.odin:57-108`: run the denial cases at ReadOnly and add a Locked case that stops.
    * `codex/tests/fixture/main.odin`: the `peer_*` scenarios with a request during the turn run at ReadOnly. The fixture then expects the tool config and answers with policy, cwd and sandbox. `peer_startup` stays Locked.
    * Update the copies of the Locked config: `tests/full_access/consumer/main.odin:243`, `tests/conversations/consumer/main.odin:153`, `codex/conversation_test.odin:67`, `codex/boundary_test.odin:1278`, `codex/tests/fixture/main.odin:178`.
    * `tests/full_access/consumer/main.odin:418,426`: the new kind and codes.
    * `tests/conversations/consumer/main.odin:235`: `conversation_refused` is false. Codes: `wider network root-out approval cwd thread-cwd` LIMITS_REFUSED; `sandbox-missing` LIMITS_UNPROVEN; `model-echo` MODEL_REFUSED; `other-id ephemeral-echo active system-error` stay `.Protocol`. At 443 only `load-error` keeps `conversation_refused`.
    * `cursor/stream_test.odin:88,108` and `tests/cursor` scenarios `tool` and the one at fixture line 237: a stop at Locked; the warning case moves to ReadOnly. Argument tests get the new Locked switches.
    * Unknown record types at Locked in Claude, Cursor and Pi tests: `.UnsupportedCapability` instead of `.Protocol`. Pi boundary tests also check that echoed user objects are inert in both `message_end` and `agent_end`, assistant objects fail as `.Protocol`, and a user array with a tool call stops.
    * ACP permission cases at Locked (fixture lines 190, 390, 398, 406): a stop after the cancelled answer.
    * `httpturn/vendors_test.odin:85,171`: the tool stop is an error.
    * OpenRouter codec tests accept absent delta fields and citations and reject populated tool calls and unknown fields.
    * `tests/httpturn/consumer/main.odin`, `tool_stops`: a turn that contains `tool_use` or `tool_calls`, alone or beside an ordinary stop in either order, is `.UnsupportedCapability`, code 0, unknown outcome, empty result; the text before it was still streamed. `pause_turn` and `function_call` stay `.Protocol`.
    * `tests/image_input`, `large_checks`: the ACP size measurement uses an ordinary turn. The permission request is a second large turn that stops after the cancelled answer, with the program gone.
    * Codex boundary tests check the two harmless peer requests and the stop without a reply for other requests after `turn/start`.
13. **New check.** Section 7 and 8. Run `verify:strict-limits-controls` once, because the check is new.
14. **Fault controls.** Before the gate run, confirm that every anchor in `tests/*/mutations.py` still occurs once.
15. **Documents.** `README.md` (level table, lines 119-130, 254, 285), `ODIN-PACKAGES.md`, and the access section of each `design.md`.
16. **Handover.** Write `notes/miko-codex-strict/handover.md` with section 10, short.
17. **Gate**, each once, repeating only what failed: `verify:codex verify:claude test:codex test:acp test:cursor test:pi-rpc test:httpturn verify:turn verify:packages test:isolated test:conversations verify:full-access verify:custom-models verify:image-input test:connect test:agent`, then `verify:strict-limits`. Run the memory and thread safety check of the shared rule as well. Do not start the whole `mise run test`.

## 10. What callers must know
* Locked turns through Cursor, Pi, ACP and CursorApi, and ReadOnly turns through Cursor and Pi, are now refused with `LIMITS_UNPROVEN` until the host sets `accept_unproven_limits`. 
* Claude at Locked needs the option only if its init record lacks `tools` or `permissionMode`. Whether it ever does could not be checked offline.
* Codex callers with `trusted_profile` need no change. Bukko should drop it and set `accept_unproven_limits` and `require_limits`.
* Codex at ReadOnly and WorkspaceWrite needs the option only for a program that leaves out the policy or folder. Codex 0.180 must send both by its schema.
* A denied request no longer lets a Locked turn succeed.
* `conversation_refused` now means the provider said no. Code that used `.Protocol` with it as "wrong limits" must read `Agent_Error.code`.
* ACP "load is not supported" no longer sets it either, because the provider never saw the request.
* HTTP answers that stop for a tool are errors, no longer results with `stop_reason == "tool_use"`.
* Two structs gained a last field. A positional literal of `Session_Config` or `Turn_Result` must name its fields.

## 11. Left open
* The launch prefix (request 4).
* Codex items of a foreign thread stay ignored. The item that starts a subagent stops the turn first, and `multi_agent` is off.
* Codex `hook/*` notices without a turn ID are ignored. `hooks` is off.
* Whether `thread/start` rejects unknown config fields, and whether `features.view_image` reaches the thread. A real turn would show it; none was allowed. The item rule holds either way.
* The full list of Claude system subtypes, and the real content of its init record at Locked.
* ACP vendor notices outside `session/update` may describe tools. No schema was available offline.
* How Cursor behaves with `--sandbox enabled` in a folder it does not trust. ReadOnly passes `--trust`; Locked does not, as before.
* Cursor `thinking` deltas are shown as answer text today. That is another defect and is not changed here.
* The older checks `tests/{conversations,image_input,connect}` still copy their fixture, so each copy is scanned at its first launch inside a turn limit. `tests/conversations` allows 4 s. They can fail under load in the same way; this change does not touch them.
* A provider can use a tool and never report it. Miko cannot see that; this is what `unproven` tells the host.

## 12. Gekko gaps
None. This work has no window, drawing or Metal part, and no new system binding.
