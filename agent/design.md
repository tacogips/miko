# Agent protocol 1.0

## Frozen public declarations

Odin source contract for package `agent`, dev-2026-12 on macOS Metal. Procedure bodies are omitted. All callbacks use Odin calling convention. The host calls `run_turn` synchronously and the injected driver owns its private session handle. No provider imports are required here.

```odin
package agent
import "core:mem"

AGENT_PROTOCOL_VERSION :: "1.0"
Vendor :: enum u8 {
    ClaudeCode, Codex, Cursor, CursorAcp, KiroAcp, OpenCodeAcp, MuseAcp,
    PiRpc, Antigravity, CursorApi, OpenAi, Anthropic, Gemini, OpenRouter,
}
Vendor_Info :: struct {
    id, default_executable, default_api_key_env: string,
    is_cli, supports_mcp, supports_models, supports_usage, supports_transcription: bool,
}
vendor_all :: proc() -> [14]Vendor
vendor_info :: proc(v: Vendor) -> Vendor_Info
parse_vendor :: proc(id: string) -> (v: Vendor, ok: bool)
pricing_lookup_keys :: proc(v: Vendor, model: string, a: mem.Allocator) -> (keys: []string, ok: bool)
free_pricing_keys :: proc(keys: []string, a: mem.Allocator)

Effort :: enum u8 { Unset, None, Low, Medium, High, XHigh, Max }
Tool_Policy :: enum u8 { NoTools, WebSearch, ShellReadonly }
Permission_Mode :: enum u8 { None, Ask }
Access_Level :: enum u8 { Locked, ReadOnly, WorkspaceWrite, DangerFullAccess }
access_level_id :: proc(level: Access_Level) -> string
parse_access_level :: proc(id: string) -> (level: Access_Level, ok: bool)
Tool_Counts :: struct { started, finished, failed, denied: u32 }
Env_Entry :: struct { name, value: string }
Retry_Policy :: struct { max_attempts: u32, initial_delay_ms, max_delay_ms: u64 }
clamp_retry :: proc(p: Retry_Policy) -> Retry_Policy
Session_Config :: struct {
    vendor: Vendor,
    protocol_version, model, system_prompt, working_dir, executable: string,
    arguments: []string,
    env, extra_env: []Env_Entry,
    base_url, provider_name, api_key_env: string,
    effort: Effort,
    tool_policy: Tool_Policy,
    permissions: Permission_Mode,
    web_search: bool,
    vendor_session_id: string,
    session_reuse: bool,
    retry: Retry_Policy,
    access: Access_Level,
    accept_unproven_limits: bool,
}
default_config :: proc(v: Vendor) -> Session_Config
Image_Input :: struct { mime_type, data_base64, local_path: string }
Turn_Input :: struct {
    prompt: string,
    images: []Image_Input,
    output_schema_json, model_override: string,
    effort_override: Effort,
}
Usage_Field :: enum u8 {
    Input, Output, Cached_Input, Total, Reasoning_Output, Context_Used, Context_Window, Cost_USD,
}
Usage :: struct {
    present: bit_set[Usage_Field],
    input_tokens, output_tokens, cached_input_tokens, total_tokens: u64,
    reasoning_output_tokens, context_used, context_window: u64,
    cost_usd: f64,
}
Turn_Result :: struct { result_text, vendor_session_id, stop_reason: string, usage: Usage, allow_empty_text: bool, tools: Tool_Counts, unproven: Limits }
Error_Kind :: enum u8 {
    None, UnsupportedProtocolVersion, EnvNotProvided, EnvConflict, InvalidParams,
    UnsupportedCapability, InterruptUnsupported, Cancelled, CloseTimeout, Process,
    Transport, Codex, Protocol, Internal, OutOfMemory, EmptyResponse,
}
Agent_Error :: struct {
    kind: Error_Kind,
    code: i64,
    message: string,
    unknown_outcome, retryable: bool,
    conversation_refused: bool,
}
Event_Kind :: enum u8 { TextDelta, ThinkingDelta, ResponseSnapshot, Warning, Usage, PermissionDenied }
Event :: struct { kind: Event_Kind, text: string, usage: Usage }
Emit_Proc :: #type proc(ctx: rawptr, event: Event) -> bool
Event_Sink :: struct { ctx: rawptr, emit: Emit_Proc }
Cancel :: struct { ctx: rawptr, requested: proc(ctx: rawptr) -> bool }
Wait_Proc :: #type proc(ctx: rawptr, ms: u64, cancel: Cancel) -> bool

Open_Proc :: #type proc(ctx: rawptr, config: Session_Config, cancel: Cancel,
                        scratch: mem.Allocator) -> (handle: rawptr, err: Agent_Error)
Prompt_Proc :: #type proc(handle: rawptr, input: Turn_Input, attempt: u32,
                          sink: Event_Sink, cancel: Cancel,
                          scratch: mem.Allocator) -> (result: Turn_Result, err: Agent_Error)
Close_Proc :: #type proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error
Driver :: struct {
    ctx: rawptr,
    open: Open_Proc,
    prompt: Prompt_Proc,
    close: Close_Proc,
    wait: Wait_Proc,
    image_request_check: Image_Request_Check_Proc,
    images: Images_Proc,
}
Outcome :: struct { result: Turn_Result, err, close_error: Agent_Error, attempts: u32 }
run_turn :: proc(driver: Driver, config: Session_Config, input: Turn_Input,
                 sink: Event_Sink, cancel: Cancel, a: mem.Allocator) -> Outcome
free_outcome :: proc(outcome: ^Outcome, a: mem.Allocator)

Script_Kind :: enum u8 { Emit, Delay, Fail, Finish }
Script_Step :: struct {
    kind: Script_Kind, event: Event, delay_ms: u64, err: Agent_Error, result: Turn_Result,
}
Script :: struct {
    steps: []Script_Step, open_error, close_error: Agent_Error,
    cursor, opens, prompts, closes: int, elapsed_ms: u64,
}
scripted_driver :: proc(script: ^Script) -> Driver
```

## Scope and compatibility review

Reviewed against Noko `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7` under `crates/ai-agents/noko-ai-agents/src/` and Bukko `de61b845` under `src/ai/`. These are design obligations for later implementation and independent review. The declarations freeze the initial turn interface, not a binary ABI.

1. Start with the catalog and value types from `core/vendor.rs`, `core/mod.rs` and `core/types.rs`. Implement the session boundary from `executor.rs` next. Keep the transition logic independent of transport I/O. Use only Odin standard packages at runtime. Raven belongs to verification.
2. The provider package implements the callbacks, including executable resolution, credential lookup, wire decoding, interrupting blocked I/O and releasing backend resources. A catalog entry alone never selects or starts a driver. No implicit process environment, network, local file reads, background workers, Rust runtime or fallback to a script.
3. Bukko owns document selection, OCR, citations, attachment checks, storage and UI terminal events per `context.rs` and `mod.rs`. Its newest eight images and 15 MiB base64 budget are host limits. It strips images for CursorApi and warns for ClaudeCode, Cursor and Antigravity while retaining their inputs. The core receives only selected content. Readiness probes, model discovery, provider-specific Cursor and Codex settings, live follow-up, tool execution and interactive permission negotiation stay outside this interface.

### Catalog and configuration invariants

The enum order is the wire catalog order. Empty cells below mean absent and map to empty strings. Flags are exhaustive. C means CLI, M MCP, L model listing, U usage and T transcription.

| ID | Executable | Key variable | Flags |
|---|---|---|---|
| claude-code | claude | | C M U |
| codex | codex | | C M U |
| cursor | cursor-agent | | C |
| cursor-acp | agent | | C |
| kiro-acp | kiro-cli | | C U |
| opencode-acp | opencode | | C |
| muse-acp | muse | | C U |
| pi-rpc | pi | | C |
| antigravity | agy | | C U |
| cursor-api | | CURSOR_API_KEY | L |
| openai | | OPENAI_API_KEY | L T |
| anthropic | | ANTHROPIC_API_KEY | L |
| gemini | | GEMINI_API_KEY | L U T |
| openrouter | | OPENROUTER_API_KEY | L T |

* Capability limits for drivers (the catalog stays static and grants nothing). `.Antigravity` is served only by the ACP driver, conditionally: an exact `Options.model_grant` equal to `Session_Config.model`, `session/set_model` only when the session's own model list names that model once, and no prompt bytes before a correlated acknowledgement. No ACP profile implements reasoning effort; any non-`Unset` effort is `UnsupportedCapability`. The Claude Code driver accepts effort `.Unset` and `.Medium` (with a concrete configured model) only. Neither claim is validated against a live provider.
* Parse by exact byte equality, including case and length. Failure sets `ok=false` and conveys no usable vendor. Guard out-of-range enum values before indexing. Invalid metadata is zero and invalid pricing returns failure. Pricing preserves the model verbatim, even empty or prefixed. Antigravity alone prepends a separate `gemini/<model>` key before the original.
* `default_config(v)` sets protocol `1.0`, the requested vendor and retry `{2, 500, 4000}` per `noko_adapter.rs`. Other fields are zero. Empty optional strings mean absent. Empty executable and API variable select catalog defaults at the provider. Environment entries have unique case-sensitive names within each slice. Reject duplicates and empty names. Keep the base snapshot and child overrides separate. No automatic forwarding of the entire snapshot to children.
* Explicit `.NoTools`, `.None` permissions, no MCP registrations and web search off apply to every driver at every access level. Reject any other policy before open. A denial event carries display text only.
* `access` is the only authority to run tools. Its zero value `.Locked` (`no-tools`) is the earlier behaviour: identical argv and wire output, and every permission request denied. A level above `.Locked` is stated by the caller, never chosen by Miko. A driver expresses it with the vendor's own switches or returns `.UnsupportedCapability` before anything is launched; it never substitutes another level. A value above `.DangerFullAccess` is `.InvalidParams`.
* `agent/tools.odin` accounts tool activity in a bounded ledger keyed by tool ID (4096 IDs, 4096 denials, 256-byte IDs), proved in `agent/proofs/Tools.lean` and checked exhaustively by `agent/tools_test.odin`. Tools are reported as `.Warning` events with fixed text such as `tool started: execute`; no name, argument, output or path reaches an event or error. `describe_config` shows `access=` only above `.Locked`.
* A turn that fails or is cancelled after a tool started has `unknown_outcome` true and `retryable` false, whether the driver or the core ended it.
* A fresh call has empty vendor session ID and reuse off. Explicit resume or persistence must be honored or rejected by the provider. Core never silently resumes or replays history. Turn model and effort overrides win for that turn only. `.Unset` inherits, `.None` explicitly disables effort. Forward schema JSON unchanged. Require a nonblank prompt or at least one image. Each image needs a MIME type and at least one of base64 or local path. Preserve input order. When a driver supplies an image hook, `image_support`
returns its answer and limits without opening a session. `run_turn` refuses
`.No` and applies the shared `check_images` before open. `.Unknown` lets the
driver negotiate support. An optional request check covers framing shared
with text. Drivers check input again for direct prompt callers.

### Session and stream invariants

| Phase | Allowed transition and observable effect |
|---|---|
| Initial | Pre-cancel returns Cancelled with zero calls. Validate version, vendor, policy, input and required callbacks before opening. Reject missing open, prompt or close as InvalidParams. |
| Opening | Call open once with clamped config. Failure transfers no handle and requires driver rollback. Success transfers one non-nil handle and immediately arms cleanup. Nil success is a protocol error. |
| Ready | Check cancellation, increment attempts immediately before each prompt, pass a one-based index and the same input and live handle. Only one prompt may run at once. |
| Prompting | Deliver events through the core sink. On return choose success, eligible backoff or failure. A latched cancellation or sink failure prevents success and retry. |
| Backoff | Wait once for a positive delay, poll cancellation, then return to Ready. A false wait means cancellation. Zero delay still checks cancellation. |
| Closing | Close the acquired handle once on every path, even after cancellation, allocation failure or driver error. Preserve the primary outcome. Store a separate sanitized close error and send one warning if the sink is still accepting events and cancellation has not fired. |
| Terminal | Return exactly one outcome after cleanup. No callbacks, pending work or retained session references. Failure has a zero result. |

Cancellation is cooperative. A nil poll means never cancelled. A supplied poll must be safe for the caller's cancellation source and stay true once set. Poll before and after open, at each event, around waits and before committing prompt completion. Drivers poll during blocking work and stop on a false emit. The core rejects further emits after a stop even if a driver ignores it. A nil host sink discards notifications while preserving accumulation. A false host emit requests cancellation. A Bukko adapter whose viewer disappeared should return true. Close runs independently of the token and must release resources even if it reports failure. Cancellation after the completion decision cannot undo that decision.

Append TextDelta, replace the entire answer on ResponseSnapshot, and exclude thinking, warnings, usage and denials from answer text. A nonblank final result wins unchanged. Otherwise use accumulated text, returning EmptyResponse if that too is blank. Preserve whitespace around meaningful text. Keep usage presence bits, including reported zero. Input includes cached tokens and output includes reasoning. Never synthesize total or add subsets twice. Final usage wins when present, otherwise use the last usage event. Event delivery is ordered and synchronous. Completion and failure are conveyed by return only.

### Bounded retry contract

From `RetryPolicy::clamped`, let A = min(10, max(1, attempts requested)), I = min(60000, initial delay) and M = max(I, min(60000, maximum delay)). For the first retry wait I milliseconds. Each subsequent delay is min(M, 2 × previous). Clamp before doubling so even maximum unsigned inputs give an intermediate at most 120000. At most A prompts and A − 1 waits occur.

The scheduling and eligibility rules are Miko decisions. Retry only a prompt Transport error explicitly marked retryable with known outcome, zero events received in that attempt, a live token and attempts below A. The flag certifies that repeating on this handle is safe. Any event, including buffered text or a warning, blocks replay. Never retry open, close, protocol errors or unknown outcomes. Return the last failure on exhaustion. A nil wait uses a cancellable local sleep in short slices. A supplied wait gets driver.ctx and the delay. Drivers must avoid hidden retries.

### Ownership and disclosure

* Caller owns the allocator, driver context, immutable config and input including nested strings, images and environment, script storage, sink and cancel contexts through return. Borrow the image payloads without copying. Do not retain or mutate them. The host serializes use of a script. Separate turns have separate state.
* Core owns a turn scratch arena backed by `a` through close. Driver return strings must live through close and outcome copying, using scratch or longer-lived caller storage. Never return stack views or handle-owned data freed by close. Only the driver releases its handle. Event text may expire when emit returns. Copy retained data before returning from the callback. Host sinks copy anything they keep. Use checked sizes and amortized growth for text. Release superseded buffers and unwind partial allocations on failure.
* Catalog literals are static. Pricing owns the slice and every nonempty key. Deep-copy all nonempty outcome strings into `a`, including both errors, independent of scratch and input. Pair successful pricing with free_pricing_keys and every outcome with free_outcome using the same allocator. Clear the outcome on free. Allocation failure returns zero pricing with false or a message-free OutOfMemory error. Failure copying a close diagnostic affects only close_error. Defer cleanup as soon as ownership transfers.
* Following `core/secret.rs`, never format raw config, environment, handles, arguments or driver payloads into logs or traces. Display secret fields only as `[REDACTED]`. Expose values only to the trusted driver and scrubber. Wipe mutable owned secret buffers before release. Caller storage remains caller responsibility. Generic Odin struct formatting provides no automatic protection.
* For public diagnostics use Bukko's `[redacted]` marker. Match nonempty values for the effective API variable and all extra_env entries regardless of length, plus env values of at least eight bytes whose ASCII-uppercased names contain KEY, TOKEN, SECRET or PASSWORD. Ignore empty values. Prefer longest matches and cover overlapping occurrences. Sanitize open, prompt and close messages, warnings, denials, stop reason and reply text before exposure. Keep machine-readable error kind, signed code and unknown_outcome from `core/error.rs`. Opaque vendor session IDs are for resumption only and must never enter diagnostics.
* Protect split secrets in consecutive text and thinking chunks, separately per channel. Hold possible matching suffixes until resolved, emit safe prefixes promptly, and preserve delivery order across channels. Snapshots replace pending answer text and must protect their suffix against subsequent deltas. Flush safe residual text on success and discard unresolved tails on failure. Each channel guard is fed in arrival order the moment an event arrives, never after other events, so a secret split across interleaved warnings, usage, denials or the other channel is always found. Only delivery waits: a single ordered queue holds anchors, released fragments and non-stream events, each carrying the raw byte counts fed per channel when it arrived, and an entry is delivered once every guard has released that many bytes. Released text is split at the marks of queued entries, but a cut inside a secret moves past it, so one marker is delivered before the interleaved entry. The answer and last usage are recorded on arrival. A pending cancellation is polled before every emission and before completion is committed, so no held tail or queued event reaches the sink after the token trips, and a late cancel skips the flush entirely. Scrub the chosen final answer as a whole. This covers literal values, not encoded variants or arbitrary secrets unknown to the caller.

### Offline acceptance matrix

The scripted driver uses the same public callbacks as a provider. Consume a Script once in order, counting calls. Emit passes through the supplied sink, Delay advances virtual time, Fail ends the attempt and Finish returns its result. A retry resumes at the next step. Exhaustion or a second open fails deterministically. Include backoff in virtual time with checked arithmetic. No sleeping or live credentials in tests.

| Independent check | Stimulus | Required observation |
|---|---|---|
| Catalog differential | Read coordinator-owned `tests/vendors.tsv` in tests only, preserving empty tab cells | Exactly 14 unique rows in vendor_all order, nine columns per row. Compare IDs, both defaults, five booleans and ordered keys for example. Round-trip every ID. |
| Parser and prices | Case changes, aliases, whitespace, NUL, empty ID, invalid enum, empty and prefixed models | Reject every non-ID. Preserve original model bytes and exact Antigravity ordering. |
| Recording driver | Invalid version, tool grants, missing hooks, valid default config, mixed images, overrides and schema | No open on validation failure. Independent callbacks see the exact selected inputs, clamped policy, handle and sink. No ambient I/O. |
| Stream | Deltas a, snapshot full, thinking hm, delta !, usage, blank final, explicit final, empty reply | Ordered events, fallback full!, no thinking in result, explicit result wins, absent total stays absent, empty reply fails. |
| Cancellation | Before open, during successful open, after partial output, false sink, during delay, just before success | No later output or retries. Zero closes without acquisition, one otherwise. No successful partial reply. |
| Retry boundaries | Zero, one, ten, eleven, unsigned maxima, inverted delays, transient failure then success, permanent and unknown failures, failure after event | Exact attempts and virtual delays, no final wait, no duplicated output. Verify default waits once for 500 ms. |
| Errors and cleanup | Open rollback, exhausted script, close timeout paired with success and failure, reused script | Correct primary error and code, separate close warning, exact counters, no double release. |
| Redaction | Synthetic overlapping values, short custom API key, unrelated HOME, mixed-case names, split at every byte, snapshot plus delta, close error | Inspect received events, joined channels and returned text and errors. No exposed matched value. Preserve unrelated content. |
| Allocation | Tracking and failing allocators, long streams, repeated turns, overwrite borrowed inputs after return | Stable owned outputs, no leaks or stale callbacks, bounded image copying, cleanup on each failure. |

### Verification handoff

* In `agent/proofs/Agent.lean` prove the clamp equations, idempotence, ordered bounds, capped doubling and decreasing remaining attempt budget over natural numbers for the unsigned input domain. Include the exhausted case with no advancement. No admits, sorry or added axioms. Compare production arithmetic to theorem boundary vectors. This proof alone says nothing about Odin compilation, memory safety or transport behavior.
* In `agent/agent.qnt` define independent `safe` over acquisition, prompt count, event visibility, cancellation, retry budget, primary outcome and close count. Record `op = "init"` initially and each operation and all inputs in its post-state. Include fixed `success_run`, `open_failure_run`, `retry_exhausted_run`, `cancel_wait_run`, `partial_failure_run` and `close_failure_run`. Check no prompt without ownership, no retry after emission or cancellation, no double close and exactly one close for every terminal acquired session.
* In `agent/replay` import `../../vendor/raven/quint-odin`. Use typed Driver callbacks to decode inputs separately from expected observables. Exercise the actual production transition routines used by run_turn, then cross-check complete scenarios through run_turn with the scripted driver. Compare every modeled observable at initialization and after every step. Never derive actual state from expected fields. Copy retained trace values before step arena release. A changed expected counter must fail replay. Preserve failure seed and path, shrink, reproduce and retain only minimized regression traces under `agent/tests`.
* Run these checks from the repository root.

  ```sh
  mise exec -- odin check agent -vet -no-entry-point
  mise run test:agent
  mise run verify:turn
  mise exec -- bin/raven verify agent
  ```

  Keep generated outputs in Raven's output directory. Record foreground exit status and complete log path per command, plus model backend, bounds, seed and initial states. Report proof scope separately from sampled coverage. No executable checks are claimed by this design.

### Design check log

The foreground Python document check exited 0. It compared the ordered table to fixture columns 1–8, checked the declaration fence and read all nine pinned files via git show. Pricing behavior remains an implementation test. The complete output is embedded at `agent/design.md#design-check-log` to keep this stage to one file.

```text
core/vendor 136
core/types 238
core/mod 16
core/secret 80
core/error 90
executor 462
noko_adapter 523
context 846
mod 852
14 rows match IDs, defaults and flags. Files: [PosixPath('agent/design.md')]
```


## Provider limits

Each driver classifies its wire activity, then calls `agent.activity_rule`.
Locked stops on a tool or unknown activity. Tool levels count known tools and
unknown items with an ID. The driver applies its protocol's handling for
unknown items without IDs. `limits_error` rejects contradictions as
`LIMITS_REFUSED` and requires explicit host acceptance for unconfirmed limits.
A successful turn carries the accepted limits in `Turn_Result.unproven`.
`MODEL_REFUSED` identifies a contradictory model acknowledgement separately.
These checks use values and add no package dependencies.
