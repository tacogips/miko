# Miko conversations: create, continue and end a conversation at the vendor

Base: `38d7e82` on `integration/miko-conversations`. Status: implemented in Odin. Live provider behavior remains open.

The strict-limits slice narrows `conversation_refused` to a provider error
reply. Local negotiation failures carry the public limit or model code.
See [Miko strict limits](miko-codex-strict.md).

* **[schema]** read in the schema of Codex 0.180.0 (`codexschema/` in the notes directory).
* **[run]** checked offline while writing this design.
* **[remembered]** known about a vendor program, not checked here. The chosen rule is safe if it is wrong.

No installed provider, login or key was used. The Rust tree holds only `tests/reference.rs` (the
vendor table), so the Odin code and its design files are the reference.

## 1. Decision

1. `agent` owns one `Conversation_Options` (Ephemeral, Create, Resume). `claude` keeps its names as
   aliases. No caller line changes.
2. `codex.Options.conversation` has the three modes. Ephemeral is the zero value and its bytes do not change.
3. Resume asks for the same limits as a start, and Create and Resume both require the answer to
   **confirm** them. Anything else ends the session before a prompt byte exists.
4. A refusal is typed by one new field, `Agent_Error.conversation_refused`. No `Error_Kind` is added,
   because hosts switch over that enum exhaustively.
5. `codex.end_conversation` archives or deletes, as its own call with its own process.
6. ACP gets the three modes, with a home directory the caller keeps. Cursor gets Create and Resume and
   **refuses** an explicit Ephemeral, because the CLI always stores the conversation.
7. Pi RPC and HTTP are unchanged.

## 2. Verified gaps at the base commit

| Fact | Where |
|---|---|
| Claude has the modes, private to its package | `claude/options.odin:16-41` |
| Codex refuses `vendor_session_id` and `session_reuse` | `codex/options.odin:188` |
| Codex always sends `"ephemeral":true` | `codex/wire.odin:293` |
| Codex returns no thread ID (`""` is asserted) | `codex/turn.odin:334`, `codex/integration_test.odin:163` |
| At `.Locked` a missing sandbox in the answer is accepted | `codex/frames.odin:372` |
| A refused `thread/start` is a plain `.Codex` error, like any RPC error | `codex/machine.odin:400` |
| A refused `turn/start` is *definitive* | `codex/machine.odin:573`, `Codex.lean` `definitive` |
| Codex reports `tokenUsage.total`, which counts the **whole thread** | `codex/frames.odin:685` |
| The child is sent TERM as soon as the turn ends | `codex/turn.odin:195`, `process/child.odin:420` |

Corrections to the brief:

* **At the base commit, ACP could not continue a local conversation.** It sends `session/load`, but the child's HOME is a
  new private directory that is deleted after the turn (`acp/driver.odin:96`). Whatever the
  agent stored under HOME is gone. The fixture hides this because it accepts a fixed ID.
* **Cursor's `session_reuse` is always refused** (`cursor/options.odin:102`). `vendor_session_id` alone resumes.
* **Usage would be wrong on Resume.** `total` is cumulative [schema], so the second turn would report the
  tokens of both.
* **The error code does not tell why a resume was refused.** The schema defines only `code` and
  `message`, no list. An older Codex answers an unknown method with the same code as an unknown
  thread [remembered]. Miko reports one typed refusal plus the vendor's code and never parses the message.

## 3. User journey

1. The host starts a chat with `{.Create, ""}`, gets `result.vendor_session_id` and stores it.
2. For the next message it sends only the new message, with `{.Resume, id}`, the same working directory and
   the same `CODEX_HOME`.
3. The host reads the outcome:

| `err` | Meaning | What the host may do |
|---|---|---|
| `.None` | continued | keep the ID |
| `conversation_refused` | the vendor did not continue it; no prompt byte was written | `{.Create, ""}` once, with its own history in the prompt |
| not refused, `unknown_outcome == false`, `attempts == 0` | the link or process failed while asking; no prompt byte was written | try the same Resume later |
| `unknown_outcome == true` | the prompt may have arrived | never send it again by itself; show it to the user |

4. When the user deletes the chat, the host calls `codex.end_conversation(..., .Delete, ...)`.

## 4. Invariants

1. Ephemeral is the zero value. Its request bytes, results and errors are byte for byte those of the base.
2. Start and Resume write their limits with one shared procedure, so they cannot drift apart.
3. A kept conversation (Create or Resume) becomes usable only after an answer that confirms the rights
   in section 6. A missing field is not a confirmation.
4. Resume: the ID in the answer equals the requested ID byte for byte.
5. `conversation_refused` implies that no prompt byte was written, no session was handed out and no event was delivered.
6. An error reply to `turn/start` in a kept conversation is uncertain: the vendor may have stored the
   prompt. Ephemeral keeps the present rule, since nothing is stored.
7. Nothing is retried. There is never a second resume, prompt or deletion.
8. Interruption, receipts, steering and deadlines run through the same code in all modes.
9. Usage of a resumed turn is that turn's usage, or absent. Never a cumulative number.
10. A driver that cannot be ephemeral does not accept an explicit request to be.

## 5. What each driver does

The README gets this table.

| Driver | Ephemeral | Create | Resume | Stays on the vendor's disk | Delete |
|---|---|---|---|---|---|
| claude | `--no-session-persistence` | flag left out; ID from the result | `--resume ID`; a refusal comes **after** the prompt was written, so it is uncertain | the session under the child's `HOME` | not offered by the CLI: remove the file |
| codex | `ephemeral: true` | `ephemeral: false`; ID from the answer | `thread/resume`, refused before the prompt | the thread under `CODEX_HOME` | `codex.end_conversation`: archive or delete |
| acp (Antigravity, Cursor, Kiro, OpenCode, Muse) | the protocol has no such switch. Miko gives the agent a private home and deletes it after the turn; a failed deletion is reported in `close_error` | `session/new` in `Options.conversation_home` | `session/load` in the same home, only if the agent states `loadSession`; refused before the prompt | everything the agent writes into `conversation_home` | not in the protocol: remove `conversation_home` |
| cursor | **not possible**: an explicit Ephemeral is refused | normal run that must report an ID | `--resume ID`; a refusal is uncertain | the chat under `Options.home`, in every mode | not documented by the CLI: remove the home |
| pi_rpc | private scratch home, deleted | refused | refused | nothing in that home | none |
| httpturn | vendor policy; Miko does not set a storage switch | none | OpenAI only, `vendor_session_id` as `previous_response_id` (unchanged) | on the vendor's servers | not offered |

`agy conversations` has `list`, `clean` and `compact` (`agy-help.txt`). The help does not say that `clean`
can remove one conversation, so Miko does not use it. Files outside the given home, a shared vendor server
and the provider's own logs are outside what any driver can promise. The README says so once.

## 6. Codex on the wire

Create equals the present request with one word changed:

```json
{"id":2,"method":"thread/start","params":{"ephemeral":false,"cwd":…,"sandbox":…,"approvalPolicy":"never","config":…[,"model":…]}}
```

Resume [schema: `ThreadResumeParams`]:

```json
{"id":2,"method":"thread/resume","params":{"threadId":"ID","excludeTurns":true,"cwd":…,"sandbox":…,"approvalPolicy":"never","config":…[,"model":…]}}
```

End: `{"id":2,"method":"thread/delete","params":{"threadId":"ID"}}`, or `thread/archive`.

**The answer to Create and Resume must satisfy all of these.** `approvalPolicy`, `sandbox`, `cwd`, `model`
and `thread` are required by the schema for both methods.

| Field | Rule |
|---|---|
| thread ID | passes `agent.valid_conversation_id`; for Resume equal to the request |
| `approvalPolicy` | present and exactly `"never"` |
| `sandbox` | present, an object, `type` is the requested level |
| `sandbox.networkAccess` | absent or `false` (not judged at `.DangerFullAccess`) |
| `sandbox.writableRoots` | absent, or every root clean and under `cwd` (`.WorkspaceWrite`) |
| `cwd` | present and equal |
| `model` | present and nonblank; equal to `config.model` if that is set |
| `thread.ephemeral` | present and `false` |
| `thread.cwd` | absent or equal to the requested directory; otherwise the thread belongs to another workspace |
| `thread.status.type` | present and either `idle` or `notLoaded`. Active, error and unrecognized states are refused |

Consequences to document:

* An empty `config.model` on Resume means the model the thread used last. `model_override` also changes the
  thread for later turns [schema: `TurnStartParams.model`].
* `system_prompt` is sent with every turn, as today. Leave it empty on Resume if it is already in the conversation.
* A Create that lost its link before the answer can leave an empty thread whose ID nobody knows.
* A failed turn with an explicit `turn/completed` status stays definitive, as today.

**Usage.** After a resume Codex repeats the stored usage under an older turn ID [remembered]. Miko takes the last
`total` of the bound thread under *another* turn as the base and subtracts it. Without a base the token fields
are absent; the context window is kept. It does not use `total - last`: the first report of a turn can
still carry the previous figures [remembered].

**Stopping.** In a kept mode the driver closes stdin and gives the child up to `grace_ms` to exit before
TERM, so that it can finish writing. Ephemeral is stopped as today.

## 7. Public API

`agent/conversation.odin` (new):

```odin
Conversation_Mode :: enum u8 {Ephemeral, Create, Resume}
Conversation_Options :: struct {
	mode:      Conversation_Mode,
	resume_id: string, // Resume only
}
MAX_CONVERSATION_ID :: 256
valid_conversation_id :: proc(id: string) -> bool // body moved from claude
// id_ok is the vendor's own ID rule.
valid_conversation :: proc(o: Conversation_Options, id_ok: proc(id: string) -> bool = valid_conversation_id) -> bool
```

`agent.Agent_Error` gets one field at the end:

```odin
	// The vendor refused to create, continue or end the conversation asked for.
	// No prompt byte was written.
	conversation_refused: bool,
```

`claude`:

```odin
Conversation_Mode     :: agent.Conversation_Mode
Conversation_Options  :: agent.Conversation_Options
MAX_CONVERSATION_ID   :: agent.MAX_CONVERSATION_ID
valid_conversation_id :: agent.valid_conversation_id
```

`codex`:

```odin
// Options, new fields at the end
	conversation:        agent.Conversation_Options,
	// Create only: called once when the thread exists, before the prompt. id is
	// borrowed for the call. A failed or stopped first turn returns no result,
	// so this is the only way to learn its ID.
	conversation_opened: proc(ctx: rawptr, id: string),
	conversation_ctx:    rawptr, // lifetime: owned by the caller until close

Conversation_End :: enum u8 {Archive, Delete}
// Runs one process that archives or deletes one conversation. Admission, isolation
// and time limits are those of a turn; options.conversation is not read. Nothing
// is owned by the caller afterwards.
end_conversation :: proc(options: ^Options, config: agent.Session_Config, id: string, how: Conversation_End,
	cancel: agent.Cancel, a: mem.Allocator) -> (err, close_error: agent.Agent_Error)
```

`result.vendor_session_id` holds the ID for Create and Resume and stays `""` for Ephemeral.
`config.vendor_session_id` and `session_reuse` stay refused by Codex: there is one way to ask.

`acp`:

```odin
	conversation:      agent.Conversation_Options,
	// Create and Resume: the HOME given to the agent. An existing clean absolute
	// directory, unrelated to working_dir, owned and removed by the caller.
	conversation_home: string,
```

`cursor`:

```odin
	// nil: not stated. The CLI stores the chat in home either way.
	conversation: Maybe(agent.Conversation_Options),
```

**Hosts.** Aliases are the same types, so `options.conversation = {.Create, ""}`, `claude.Conversation_Options{...}`
and `claude.Options{conversation = ...}` still compile [run: a probe with these forms passes `odin check -vet`].
In the Bukko and Noko checkouts that were searched, nobody sets these fields yet and nobody builds an
`Agent_Error` by position.

**Boundaries.** No new package and no new import edge. `codex/machine.odin` starts to import `agent`, which its
package already does.

## 8. Ownership and failure paths

| Object | Owner and lifetime |
|---|---|
| requested ID in `codex.Handle.ask_id` | turn scratch; wiped by `release_handle` |
| returned ID | its own copy in the turn scratch, made **before** the prompt is queued, so a failed allocation sends nothing |
| ID passed to `conversation_opened` | borrowed for the call |
| memory of `end_conversation` | a private arena over `a`, destroyed before return; messages are static |
| `conversation_home` | the caller; Miko never creates or removes it |

| Failure (Create or Resume) | kind | refused | unknown |
|---|---|---|---|
| bad mode or ID | `.InvalidParams`, no process | no | no |
| error reply: unknown, archived, damaged or foreign thread, old Codex, refused model | `.Codex` with the vendor's code | **yes** | no |
| the answer does not confirm section 6 | `.Protocol` | **yes** | no |
| end of stream, exit or deadline while asking | as today | no | no |
| link lost after the answer, before the first prompt byte | as today | no | no |
| link lost after the first prompt byte | as today | no | yes |
| `turn/start` refused | `.Codex` | no | **yes** |
| cancelled while asking | `.Cancelled` | no | no |

`end_conversation`: a confirmed answer is success, even if cancellation arrives afterwards. An error reply is
`conversation_refused` and known. Anything else is unknown from the first written byte of the request and
known before it. A cleanup problem goes to `close_error` and never hides a completed deletion.

ACP sets `conversation_refused` in Create and Resume for: missing `loadSession`, an error reply to new, load or
set_model, an invalid or different ID, a model that is not offered or not acknowledged, and a history whose
replay exceeds the stream limits (it would never load). Lost links, timeouts and cancellation are not refusals.
In a kept conversation `allow_always` is never chosen: a lasting permission could survive into a later
`.Locked` turn. Without `allow_once` the request is cancelled.

## 9. Files

| File | Change |
|---|---|
| `agent/conversation.odin`, `agent/conversation_test.odin` | new: shared type and its tests |
| `agent/types.odin`, `agent/design.md` | the new error field |
| `claude/options.odin` | aliases instead of definitions |
| `codex/conversation.odin` | new: asks, confirmation, usage base, `end_conversation` |
| `codex/envelope.odin` | new: pure move of `codex/frames.odin:169-365`, because that file has 1221 lines and the limit is 1000 |
| `codex/{options,wire,frames,machine,turn}.odin` | section 12 |
| `codex/conversation_test.odin` | new unit tests |
| `codex/driver.qnt`, `codex/driver_kept.qnt`, `codex/replay/main.odin`, `codex/proofs/Codex.lean`, `raven.json` | section 10 |
| `acp/{options,driver,exchange,protocol,stream}.odin` and tests | modes, home, refusal, lasting permission |
| `cursor/{public,options,driver}.odin` and tests | modes |
| `tests/conversations/{fixture,consumer}/main.odin`, `verify.py`, `mutations.py` | new acceptance suite |
| `mise.toml`, `README.md`, `ODIN-PACKAGES.md`, `codex/{design,implementation,tests}.md`, `cursor/design.md` | tasks and documents |

## 10. What the models establish

**Quint.** `codex/driver.qnt` gets `mode` and `refused`. A complete draft is `draft/driver.qnt` in the notes directory
[run: all 41 runs pass; 2,000 random traces of 60 steps over all three modes keep `safe`]. New parts of `safe`:

* `refused` implies a kept mode, and nothing sent, prompted, handed out, bound, unknown or delivered.
* A kept conversation whose prompt was rejected ends as unknown.

The thirteen new runs cover: create, resume, each refused, a contradictory answer, an Ephemeral refusal (not typed), a
failed initialize (not typed), the link lost while asking, between answer and prompt, and after the first byte, a
rejected prompt, and both cancellations. Removing the new rule for rejected prompts makes `resume_rejected_run` fail [run].

**Exhaustive check.** `driver_bounded.qnt` keeps the Ephemeral initializer.
`driver_kept.qnt` checks Create and Resume with mode-independent stream
notices omitted. Both exhaustive `safe` checks passed in `raven verify codex`.
They took 155.3 s and 118.4 s respectively.

**Replay.** Every run drives `core_step`, comparing `mode` and `refused` too. `--mutate-refused` must be rejected.

**Lean.** `Codex.lean` says that a rejected prompt is always definitive, which is no longer true. The state gets `kept`,
and a new theorem `kept_rejection_unknown` states the new rule. The draft `draft/Codex.lean` compiles without `sorry`
or axioms [run]. Nothing else needs Lean.

`end_conversation` adds no state: it reads `thread_bound` and `refused` of the same machine plus one "first byte written" bit.

## 11. Acceptance

`tests/conversations` has one scripted fixture, started under the names `codex`, `acp` and `cursor`. It parses stdin on its
own, writes it to `stdin` and its arguments to `argv`, and keeps conversations as files in the home it was given. So
a Resume works only if an earlier process really stored the ID there. The consumer uses only public packages. Expected
values are literals and come from the schema or arithmetic. A failure prints `FAIL <label>` and exits 1.

| Label | Scenario and expected result |
|---|---|
| `codex ephemeral wire` | the exact base request at all four access levels; ID `""`; no thread file |
| `codex create wire` | the exact bytes of section 6; the ID from the answer is returned; the thread file exists |
| `codex resume wire` | a second process gets the exact bytes; same ID; the fixture counted two turns |
| `codex create hook` | first turn cancelled: no result, but `conversation_opened` gave the ID once, and that ID resumes |
| `codex resume refused` | unknown, archived, damaged, foreign, old Codex, model: `.Codex`, the exact code, refused, known, `attempts == 0`, no `turn/start` in `stdin` |
| `codex resume other id` | the answer names another ID: `.Protocol`, refused, no prompt |
| `codex resume wider` | each alone: wider sandbox, sandbox missing, network on, a root outside, approval `on-request`, other cwd, other model, other `thread.cwd`, `ephemeral: true`, status `active`. All refused, no prompt. A root **inside** the workspace is accepted |
| `codex resume lost asking` | the stream ends instead of the answer: not refused, known |
| `codex resume lost between` | `open` succeeds, the child's exit is observed, then `prompt`: not refused, known, not repeated |
| `codex resume rejected` | error to `turn/start`: unknown, one `turn/start` in `stdin`, also with `max_attempts = 10` |
| `codex resume usage` | base 100/40/10/140/5, final 107/43/10/150/6 (input, output, cached, total, reasoning) gives **7/3/0/10/1**; without a base no token field is present |
| `codex resume interrupt` | `.Cancelled`, known, receipt `.Interrupted_No_Tools` |
| `codex resume steer` | delivered once |
| `codex resume deadline` | the peer stalls while asking: ends within `startup_ms` plus the stop budgets, known |
| `codex delete`, `codex archive` | exact bytes, success; the file is gone or marked; a Resume is then refused |
| `codex delete refused` | error reply: refused, known |
| `codex delete lost` | the peer reads the request and exits: unknown, not refused, one request |
| `acp create home` | the session file is in `conversation_home`; the private directory is gone |
| `acp resume` | a second process loads it; the replayed history produces no event |
| `acp resume refused` | no `loadSession`, error reply, other ID: refused, no `session/prompt` |
| `acp lasting` | DangerFullAccess with only `allow_always` offered: cancelled in Create, allowed in Ephemeral |
| `acp ephemeral` | no file left, `close_error` is `.None` |
| `cursor ephemeral` | `.UnsupportedCapability`, nothing launched |
| `cursor create`, `cursor resume` | exact `argv`; the ID must be reported; on Resume another ID fails as unknown |
| `claude source` | compiles the old `claude.Conversation_*` forms and assigns an `agent` value |

Each case also checks that the child is reaped and the descriptor count is unchanged.

**Mutation controls** (`tests/conversations/mutations.py`). An unchanged copy must pass and each fault must fail first at its label:

| Fault | Label |
|---|---|
| network and root check removed | `codex resume wider` |
| ID comparison removed | `codex resume other id` |
| `conversation_refused` never set | `codex resume refused` |
| Create sends `ephemeral: true` | `codex create wire` |
| the base is not subtracted | `codex resume usage` |
| a rejected prompt is always definitive | `codex resume rejected` |
| a lost deletion is reported as known | `codex delete lost` |
| ACP Create uses the private home | `acp create home` |
| ACP still chooses `allow_always` | `acp lasting` |
| Cursor accepts Ephemeral | `cursor ephemeral` |

### mise tasks

Append `"test:conversations"` to `[tasks.test] depends`. `AGENTS.md` keeps injected faults out of the complete test, so they
have their own task; the release check also runs them.

```toml
[tasks."test:conversations"]
description = "Conversations kept at the vendor: create, resume, refusal, lost link and deletion for every CLI driver that offers them"
depends = ["build:raven"]
shell = "bin/raven builds run -- sh -e -c"
run = 'python3 -B tests/conversations/verify.py "$RAVEN_RUN_DIR"'

[tasks."verify:conversation-controls"]
description = "Injected faults that test:conversations must reject; run it when that check changes"
depends = ["build:raven"]
shell = "bin/raven builds run -- sh -e -c"
run = 'python3 -B tests/conversations/verify.py "$RAVEN_RUN_DIR" --controls'
```

[The acceptance runner](../../tests/conversations/verify.py) checks each
program before building it, reuses one fixture across all three CLI names, and
takes compile modes from `scripts/check_modes.py`. It allows up to 1,800 seconds
per check, build or consumer run. [The mutation runner](../../tests/conversations/mutations.py)
checks an unchanged baseline and runs up to three independent mutants at a time.

## 12. Instructions for the implementer

After every edit run the `typecheck.py … prebuild` command of the brief. Build only in steps 9, 12 and 13. Read the safety guide first.

1. **Shared type.** Create `agent/conversation.odin` (section 7); move the two bodies from `claude/options.odin:25-41`.
   `valid_conversation` calls `id_ok(o.resume_id)` for Resume and requires an empty ID otherwise; an invalid enum value is
   false. Replace the Claude definitions by the four aliases, call `agent.valid_conversation`, and change nothing else
   there. Test: modes, 256 and 257 bytes, a leading `-`, a space, NUL, enum value 3, and a custom `id_ok`.
2. **Error field.** Add `conversation_refused` to `Agent_Error` and to `agent/design.md`. `sanitize_error` and
   `tool_ledger_error` copy the struct already. Add a session test that the flag of a failed `open` reaches `Outcome.err`.
3. **Pure move.** Move `codex/frames.odin:169-365` unchanged into `codex/envelope.odin`. Leave `check_result` in
   `frames.odin`: `tests/full_access/mutations.py` needs its anchor there.
4. **Core.** In `codex/machine.odin` import `../agent`. `Core` gets `mode: agent.Conversation_Mode` and `refused: bool`.
   `core_init(early_max := EARLY_MAX_DEFAULT, mode := agent.Conversation_Mode.Ephemeral)`; `.Init` keeps `mode`. In `.Reply`, for
   pending ID 2 and a mode other than Ephemeral, set `refused = true` before both the `.Rpc` and the `!valid` `.Protocol` failure. In
   `.Decide` use `(c.rejected && c.mode == .Ephemeral)`. Extend `core_safe` with the two new conjuncts and add `mode_name`
   (`ephemeral`, `create`, `resume`).
5. **Requests.** In `codex/wire.odin` extract `put_thread_limits(b, cwd, model, access)`, which writes from `"cwd":` through the optional
   model. `build_thread_start(b, cwd, model, access := .Locked, ephemeral := true)` and the new
   `build_thread_resume(b, id, cwd, model, access)` both call it. Add `build_thread_end(b, id, how)`.
6. **`codex/conversation.odin`.**
   * `Thread_Ask :: enum u8 {Start, Create, Resume, Archive, Delete}`; `Handle` gets `ask`, `ask_id`, `thread_written`, `usage_base`,
     `have_usage_base` and the hook. Archive and Delete use core mode `.Resume`. `init_handle` calls
     `core_init(EARLY_MAX_DEFAULT, ask_mode(h.ask))`, so set `ask` first. `release_handle` wipes `ask_id`.
   * `advance` chooses the builder by `ask`.
   * Move `sandbox_echo_ok` here. Add `kept_reply_ok(h, result, identity)` with every row of the table in section 6. Use
     `process.abs_clean` and `process.under` for the roots.
   * `check_result` case 2: for Archive and Delete return `h.ask_id, result.kind == .Object`. Otherwise compute the identity as today, then for
     Create and Resume also require `kept_reply_ok`.
   * Move the body of the `thread/tokenUsage/updated` case into `usage_of(params) -> (agent.Usage, bool)`. Add
     `usage_since(base, known, now)`: for each of the five token fields subtract if both sides have it and `now >= base`; otherwise clear the
     field and its bit. Keep the context window. Apply it in `map_note` for Resume only.
   * `note_usage_base(h, method, params)`, called first in `handle_note`. Resume only. It needs the bound thread, no alias conflict and a turn ID
     other than `h.turn_id`. Skip it in phase `.Starting`: those notices are queued and come back when the turn is known. Ignore a malformed one.
   * `write_once`: next to the `latch_sent` test set `h.thread_written` when `mk.op == .Sent_Thread && h.out_off > mk.start`.
7. **Open and end.** Split `open_session` into `negotiate(...) -> (^Handle, agent.Agent_Error)`, everything through `pump`, and the rest. Check
   the options in this order: cancelled, limits, `agent.valid_conversation` (`.InvalidParams`, "invalid driver options"), `admit_config`.
   After `.Open_Done`, for Create, call the hook. On failure set `oerr.conversation_refused = h.core.refused && h.core.verdict == .Failed`.
   Write `end_conversation` as in section 8: read `thread_bound` **before** the closing `fault`, and do not poll cancellation after it is set. Take
   the last two checks of `close_session` into a shared `cleanup_error(h)`.
8. **Turn.** In `prompt_turn`, for Create and Resume, duplicate `thread_id` into `scratch` before encoding the request; on failure return
   `.OutOfMemory` with nothing queued. Return that copy. In `teardown`, when the mode is kept, `core.prompted` is set and the
   leader still runs, poll `process.inspect_exit` every `IDLE_SLEEP_MS` for at most `grace_ms`, pass the result to `observe_exit`, and then
   derive `known` for `process.shutdown`.
9. **Models.** Take the three drafts from `draft/` in the notes directory. In `raven.json` add
   `"codex/driver_kept.qnt": {"init": "init_kept", "step": "step_kept", "verify": ["safe"]}` and `"codex/driver.qnt": {"init": "init_any"}`; check
   both with `bin/raven verify --list`. The replay reads `s.mode` in `init`, compares `mode` and `refused`, and gets `--mutate-refused`; add that
   flag to the loop in `verify:codex` and raise its count from 24 to 41. Run `bin/raven verify codex`. If `driver_kept` alone needs more than
   180 s on an idle machine, remove `do_reply_dup`, `do_reply_both` and `do_deadline` from `step_kept`, measure again, and report the state count.
10. **ACP.** In `validate`:
    * Ephemeral requires an empty `conversation_home`. Create and Resume require a clean absolute one, unrelated to `working_dir` in both
      directions, and no `vendor_session_id` or `session_reuse`. Share the existing ID rule as `session_id_ok` and use it as `id_ok`.
    * `prompt_once` uses the given home instead of the private one and protects it in the sink the same way; `launch` checks that it is a searchable directory.
    * Record a failed `remove_all` in `h.cleanup_error` if that is still empty.
    * `exchange` takes the ID from the options on Resume and needs `loadSession`. Mark the refusals of section 8 with one helper that
      sets the flag only for Create and Resume. Add `stream_over_limit(s)` for the history that is too long.
    * `permission_reply(..., lasting := true)`; pass `false` in kept modes.
    * The old pair `vendor_session_id` with `session_reuse` keeps its exact behaviour. Document that it starts from an empty home.
11. **Cursor.** Resolve the field once: nil behaves as today; Ephemeral is `.UnsupportedCapability`; Create and Resume refuse a
    `vendor_session_id`, and Resume uses `name_ok`. Before publishing, Create needs a reported ID and Resume an equal one; otherwise
    `settle_failure` with `.Protocol`. Extend the row tests.
12. **Acceptance suite.** Write section 11 exactly. For `codex resume lost between` call `driver.open` directly, take the PID from `spawn_hook` and wait
    for the exit with `waitid(P_PID, …, WEXITED | WNOWAIT)`, never with a sleep. Model `mutations.py` on
    `tests/image_input/mutations.py`: anchors occur once, three workers. Unit tests in `codex/conversation_test.odin`: every row of the
    confirmation table, `usage_since` (equal, smaller, missing field, no base), and the exact bytes of all builders.
13. **Finish.** Update the documents; replace the rows in `codex/design.md` that say there is no resume. Run the safety check, then
    `mise run verify:packages`, `verify:codex`, `test:codex`, `verify:claude`, `test:acp`, `test:cursor`, `test:agent`,
    `test:conversations` and `verify:conversation-controls`. Run independent tasks two at a time. Report anything not run.

## 13. Deliberately left open

* No live Codex, agy or Cursor was tried. Open are: whether Codex has stored the last turn when it reports completion, whether it repeats
  the stored usage, and whether agy keeps its sessions below HOME. In each case the result is a refusal, an absent
  number or a missing conversation, not wider rights.
* No fork, list, rename, unarchive or history reading.
* No creation hook for Claude, ACP and Cursor: after a failed first turn their new ID is not reported.
* An agent mode stored inside an ACP conversation is not visible to Miko. Hosts should resume only IDs that Miko created.
* Two processes resuming the same conversation at once are not prevented. The host keeps one turn per conversation.
* A deletion covers the vendor's local files only, not the provider's servers.

## 14. Gekko gaps

None. This slice has no window, GPU, text or input code. No code duplicated between Emaki and Bukko was found in the parts that were read.


## 15. Implementation verification

The unoptimized `test:conversations` task passed with separate fixture processes
for Codex, ACP and Cursor. All ten acceptance mutations failed at their
designated labels, and the unchanged baseline passed. Seven focused Odin unit
tests passed. The Codex Raven run passed the Lean proof, the bounded Veil checks,
simulation and replay. On the final sources the replay matched all 41 named
`_run` traces, and each of the three replay mutations caused its expected
mismatch. The workflow gate runs the remaining package checks.
