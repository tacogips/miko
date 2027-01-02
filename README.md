# Miko

A native Odin AI agent library for Bukko. Design references include
[Noko AI Agents](https://github.com/tacogips/noko/tree/3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7/crates/ai-agents/noko-ai-agents),
and the Riela AgentGateway adapter. Miko may break legacy interfaces. The initial catalog fixture covers all 14 vendors. Catalog
membership does not imply an implemented live provider.

## Development

Run these commands from the repository root.

```sh
git submodule update --init --checkout vendor/raven
mise trust && mise install
mise run build:raven
bin/raven veil install --check
mise run test
```

If Veil is missing, run `bin/raven veil install` once per machine before running the tests.
Generated binaries and traces go to the directory printed by `bin/raven home`.
In an old checkout, run `bin/raven builds unlink` once to remove the `.raven` link, or
`mise run builds:migrate` first if that entry is a real directory.

Run `mise run verify:formal` for all formal checks, `bin/raven verify --list` to list them,
or `mise exec -- bin/raven verify codex` for one package.

Run `mise run test:reference` with a sibling Noko checkout to compare
`tests/vendors.tsv` byte for byte with the original Rust implementation.
The reference generator is test-only. No provider credentials are needed.

Bukko owns OCR, document access and the user's decision to request AI.
Miko must receive only the content selected for a turn. Automatic OCR and
deterministic knowledge extraction must work offline.


## Turn ownership

Use a typed driver for each backend. Keep model discovery separate from
availability. The caller owns cancellation and the output sink. The driver
must stop and join local work before close returns. Do not replay an
uncertain request or a turn that has already emitted user-visible output.
Treat a prompt acknowledgement and terminal completion as separate events
when a provider uses that distinction. See Riela's `GatewayTurnLifetime`
and `AgentGatewayACPV2Turn` for the two lifecycle cases.

The Rust fixture is a historical comparison. Adding a backend or changing
a policy does not require retaining an obsolete alias or legacy behavior.

## Offline verification

Run `mise run test` on macOS after checking out the Raven submodule. Tests
exercise a scripted agent and a local child executable with a temporary
working directory. The process tests use the Claude Code driver with synthetic
stream frames and a deadline. They never launch an installed provider.
A live provider session has not yet been validated.

## Local AI program connections

Hosts can import `connect` to find an installed program and prepare its isolated
home. Discovery returns the resolved executable path and a file identity the host
can check after an update. It resolves mise shims directly from installed files.
After preparation, `fill_session` and `fill_options` supply the paths and
environment to the selected driver. ACP requires a kept conversation to use the
prepared login. Use Create for the first conversation.

The host makes each call after the person requests it. Login is synchronous and
cancellable, and the vendor command can open the browser. A typed notice can
supply a sign-in link or, for Codex device login, a code. Login becomes connected
only after the vendor's status command confirms it. Hosts decide which programs
to offer, including Antigravity for local Gemini use.

| Catalog vendor | Find | Prepare | Status | Login | Logout |
| --- | --- | --- | --- | --- | --- |
| Claude Code | `claude` | Yes | `auth status --json` | `auth login` | `auth logout` |
| Codex | `codex` | Yes | `login status` | `login`, `login --device-auth` | `logout` |
| Cursor CLI | `cursor-agent` | Yes | Unsupported | Unsupported | Unsupported |
| Cursor ACP | `agent` | Yes | Unsupported | Unsupported | Unsupported |
| Kiro ACP | `kiro-cli` | Yes | Unsupported | Unsupported | Unsupported |
| OpenCode ACP | `opencode` | Yes | Unsupported | Unsupported | Unsupported |
| Muse ACP | `muse` | Yes | Unsupported | Unsupported | Unsupported |
| Pi RPC | `pi` | Work and scratch | Unsupported | Unsupported | Unsupported |
| Antigravity | `agy` | Yes | `login --status` | `login` | Unsupported |
| Cursor API | No local program | — | — | — | — |
| OpenAI API | No local program | — | — | — | — |
| Anthropic API | No local program | — | — | — | — |
| Gemini API | No local program | — | — | — | — |
| OpenRouter API | No local program | — | — | — | — |

Unsupported actions have no documented command in this migration. The process
backend runs on macOS. Linux has default search paths ready for a future process
backend. A program script needs an interpreter on the system paths.

Miko supplies the isolated home and leaves credential storage to the program.
The expected storage and logout behavior below are based on command help and
static evidence. Live login, keychain prompts, and isolation from the person's
existing login are still to be checked with consent.

| Program | Expected isolated storage | Logout |
| --- | --- | --- |
| Codex | `CODEX_HOME/auth.json` by default | Removes the login for that `CODEX_HOME`. |
| Claude Code | Tries the macOS keychain, with a file fallback expected at `HOME/.claude/.credentials.json`. An isolated HOME had no default keychain in the earlier macOS search-list check. | Removes the login Claude finds for that home. |
| Antigravity | Tries the keyring, with a file fallback under the isolated HOME. The fallback path and keychain behavior are unverified. | Unsupported. |

The prepared folders are private to the OS user. Deleting a prepared home removes
a login stored there as a file. The server may still retain that session. Codex
requires the prepared login directories under the working directory, where Codex
tools can read them if the host grants tool access. Miko leaves prepared folders
on disk when a connection is destroyed.

Run `mise run --jobs 2 test:connect` for the scripted programs, state-machine
replay and driver admission checks. The
[connection migration](docs/migration/miko-connect.md) records the design and
remaining live checks.

## Access levels

`Session_Config.access` states what the agent may do. Miko never picks a level.
The zero value `.Locked` permits only the driver's documented harmless activity.
Reported tool activity or an unknown item stops the turn and the child is
reaped before `agent.run_turn` returns.

| Driver | Locked (zero) | ReadOnly | WorkspaceWrite | DangerFullAccess |
|---|---|---|---|---|
| Claude | `--tools "" --permission-mode dontAsk` | `plan` | `acceptEdits` | `bypassPermissions` |
| Codex | Read-only sandbox, disabled tool features | `read-only` | `workspace-write` | `danger-full-access` |
| Cursor | `--mode ask --sandbox enabled` | `--mode ask --sandbox enabled --trust` | refused | `--force --sandbox disabled --trust` |
| ACP (all profiles) | Cancel permission requests, then stop and reap | refused | refused | bound-session requests may be allowed |
| Pi RPC | `--no-tools` | `--tools find,grep,ls,read` | refused | all seven built-in tools |
| HTTP | Request omits tools unless the host grants supported web search | refused | refused | refused |

"Refused" is `.UnsupportedCapability` before any process, socket or private
directory exists.

**Warning:** `.DangerFullAccess` runs the agent's tools **unsandboxed, as the
calling user**, with that user's files and credentials in reach. Use it only for
work you would run yourself.

* Set `Session_Config.accept_unproven_limits` when the host accepts limits the
  provider cannot confirm. Cursor, ACP, Pi RPC and Cursor API need this at
  Locked. Cursor and Pi RPC also need it at ReadOnly. Claude needs it at
  Locked when the init record omits the requested fields.
* `Turn_Result.unproven` names the accepted limits. Negotiated limit and model
  failures use `.UnsupportedCapability` with `agent.LIMITS_REFUSED` (7001),
  `agent.MODEL_REFUSED` (7002) or `agent.LIMITS_UNPROVEN` (7003).
* For ordinary Codex programs at Locked, use the acceptance option. A host
  that can vouch for a restricted executable may use `Options.trusted_profile`.
  On ephemeral turns, `Options.require_limits` requires the same thread
  reply checks as a kept conversation and expects an ephemeral thread.
* For Codex leave `trusted_profile` false at a tool level. For Pi grant the
  tools in `Options.allowed_tools`.
* At tool levels, tool activity arrives as `.Warning` events with fixed text.
  Unknown items that carry tool IDs count as `.Other` in `result.tools`. A turn that failed after a tool started is reported as
  unknown-outcome and is not retryable.
* HTTP can use web search when the host grants it and the driver supports it.
  OpenRouter can return web search citations in `annotations`. Tool stop
  reasons end the turn with `.UnsupportedCapability`.
  CLI restrictions cover tool switches and interactive permissions. Codex and
  Cursor children get no `PATH`.
* The Claude permission-mode echo, the Cursor switches and ACP permission
  behaviour are verified only against offline fixtures. A tool that leaves the
  process group (`setsid`) escapes the group kill.

## Model strings

Every driver accepts any custom model that passes `agent.valid_model`: 1 to
256 bytes of visible ASCII (0x21 to 0x7e) with no leading `-`. The bytes reach
the vendor program or server unchanged; no model name has a meaning in Miko.
An empty model omits the argument or field. ACP and Pi still need an exact
grant, and Pi needs a `vendor/name` form, split at the first slash. Gemini
sends the model as one percent-encoded path segment and refuses `.` and `..`.
`mise run verify:custom-models` checks this offline; no live provider or CLI
has been tried.

Behavior changes a host should know about:

- Claude budgets a 256-byte model at open, so a session within 128 bytes of the
  128 KiB argument and environment limit is now refused.
- Cursor spells an effort inside the model name. State `Options.effort_form`:
  `.Exact` never changes the model (needed for `composer-*`, and advised for
  free-text models), `.Long_Suffix` writes `extra-high` and always writes
  `medium` (needed for `gpt-5.5*`), and the default `.Suffix` is the ordinary
  rewrite. This matters only when an effort is set.
- The OpenAi, Anthropic, OpenRouter and CursorApi turn drivers now refuse
  spaces, controls and non-ASCII in a model.
- Decisions no longer infer a family from the model. State
  `Decisions_Request.family`; only `.Perplexity` refuses image references and
  box questions locally. The default leaves the judgement to the provider.
- `httpturn.model_family` and `httpturn.SEGMENT_LIMIT` are removed.
- ACP still reads `opencode` and `muse` as the profile default. Set
  `acp.Options.literal_model` to treat them as ordinary granted models.

## Images

Ask `agent.image_support(driver, config)` before accepting attachments. The answer
is `.Yes`, `.No` with a reason, or `.Unknown` when the driver cannot yet say. ACP
can write its negotiated answer to a caller-owned `Options.image_seen` slot.
Reset that slot if the executable or account changes.

| Driver | Answer | MIME types | Count | Each | Total |
| --- | --- | --- | ---: | ---: | ---: |
| Claude Code and Pi RPC | Yes | PNG, JPEG, WebP, GIF | 20 | 10,000,000 | 58,720,256 |
| ACP | Negotiated | PNG, JPEG, WebP, GIF | 20 | 10,000,000 | 58,720,256 |
| Codex | Yes | Lowercase `image/…` | 20 | Frame limit | Shared frame limit |
| OpenAI HTTP | Yes | Lowercase `image/…` | 20 | 20 MiB | Shared request limit |
| Anthropic HTTP | Yes | PNG, JPEG, WebP, GIF | 20 | 10,000,000 | Shared request limit |
| Gemini and OpenRouter HTTP | Yes | Lowercase `image/…` | 20 | Request limit | Shared request limit |
| Cursor CLI and Cursor API | No | | | | |

Sizes count base64 characters. A shared limit also covers JSON framing and
text. Only Codex accepts paths, confined by its workspace path rule. Codex
accepts lowercase image MIME types only, and the common 20-image limit also
applies to Codex and HTTP. Anthropic HTTP enforces its per-image limit.

```odin
support := agent.image_support(driver, config)
if support.answer == .Yes {
    pictures := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = encoded_png}}
    input := agent.Turn_Input{prompt = question, images = pictures[:]}
    out := agent.run_turn(driver, config, input, sink, cancel, allocator)
    defer agent.free_outcome(&out, allocator)
}
```

## Vendor conversations

Set `Options.conversation` to `{.Create, ""}` and save `result.vendor_session_id`.
On the next turn pass `{.Resume, id}` with the new message. Keep one turn in
flight per conversation. Claude and Codex share `agent.Conversation_Options`.
Claude's existing type names still work.

| Driver | Ephemeral | Create | Resume | What the vendor stores | End a conversation |
|---|---|---|---|---|---|
| Claude | `--no-session-persistence` | Omit that flag and return the session ID | `--resume ID`. A refusal can arrive after the prompt was written | Kept sessions under the child's `HOME` | CLI has no per-session operation. The host can remove its own session file |
| Codex | Default `thread/start` with `ephemeral: true` | `thread/start` with `ephemeral: false`, returning the ID | `thread/resume` with turns excluded. The same limits as Create must be confirmed before the prompt | Kept threads under `CODEX_HOME` | `codex.end_conversation` with `.Archive` or `.Delete` |
| ACP (Antigravity, Cursor, Kiro, OpenCode, Muse) | Private scratch home. Miko removes it and reports failures in `close_error` | `session/new` in the caller's `conversation_home` | `session/load` in the same home when the peer advertises `loadSession`. Historical output is discarded | Files written to the caller's `conversation_home` | ACP has no per-session operation. The host can remove its conversation home |
| Cursor CLI | Stores a chat in every mode. An explicit Ephemeral request is refused | Run normally and require a reported chat ID | `--resume ID` and require the same reported ID. Refusal after launch is uncertain | Chats in `Options.home` | CLI has no documented per-chat deletion. The host can remove its own home |
| Pi RPC | Private scratch home, removed after the turn | Refused | Refused | Scratch home is removed | No conversation to end |
| HTTP (including Gemini) | Vendor storage policy applies | No conversation API | OpenAI only via `vendor_session_id` as `previous_response_id` | Vendor servers | No driver operation |

Storage outside the supplied home, vendor servers and vendor logs are governed
by the provider. The legacy ACP `vendor_session_id` and `session_reuse` pair
requests `session/load` from a new empty private home. Kept ACP sessions can
use `allow_once` and decline `allow_always`.

With Codex, preserve `working_dir` and `CODEX_HOME` across calls. An empty
`config.model` on Resume uses the thread's model. A `model_override` can
change it for later turns. `system_prompt` is sent each turn when provided.
Leave it empty on Resume if the conversation already contains it. Use
`conversation_opened` to save the ID if the first turn fails after Create.
A connection loss before the reply can leave an empty thread with an unknown
ID. Resumed token counts require a baseline from that thread. The context
window is available separately.

A typed `conversation_refused` error means the provider answered the
conversation request with an error before the prompt was written. A host can create a new conversation and
supply its own history at that point. An `unknown_outcome` means the prompt
may have arrived. Never automatically send it again. For Codex end operations,
a lost reply after any request byte also yields `unknown_outcome`.

Run `mise run --jobs 2 test:conversations` for the offline fixture suite.
See the [conversation migration](docs/migration/miko-conversations.md) for wire
confirmation, replay and the remaining live-provider questions.

## ACP driver

The ACP driver supports the Cursor, Kiro, OpenCode and Muse ACP profiles, and
conditionally Antigravity (see below), through
`agent.run_turn`. It implements newline-delimited JSON-RPC, session creation or
authorized loading, prompt updates, and ACP v1 and v2 completion. At `.Locked`
permission requests are cancelled, reported and stop the turn. Peer calls and
unknown session updates also stop it, including when read with the final reply.
At `.DangerFullAccess` a request of the bound session may be allowed once. `.ReadOnly` and `.WorkspaceWrite` are refused. Images
require the capability in the initialize reply, before creating or loading a
session. Schemas and interactive permissions are unsupported. Model selection
requires the configured grant where applicable. The caller owns the driver options and their referenced
storage until close.

### Antigravity (conditional)

The `.Antigravity` vendor uses the same ACP path with `<absolute agy> acp` over
stdio and no other argument; it never receives `--model`, `--effort` or other
CLI syntax. Support is conditional on what the peer negotiates in the session
itself, and nothing is claimed beyond the offline fixtures:

* The caller supplies `Options.model_grant`, and `Session_Config.model` must be
  byte-for-byte equal to it (nonblank; no sentinel, normalization or default).
  A turn `model_override` must be absent or identical. There is no implicit or
  default route to any other model.
* After `session/new` or an authorized `session/load`, the peer must advertise a
  `models.availableModels` list that contains the exact model ID once. The
  driver then always sends `session/set_model` for that session and grant, even
  when the model is already current, and sends prompt bytes only after a
  correlated successful acknowledgement. A missing, unlisted, or merely
  "current" model fails with `UnsupportedCapability`; malformed, ambiguous,
  or stale evidence fails with `Protocol`. An acknowledged different model
  yields `MODEL_REFUSED`. Failure of selection sends zero prompt bytes.
* Reasoning effort is **not implemented** for ACP profiles. Any non-`Unset`
  `effort` or `effort_override` is rejected with `UnsupportedCapability`
  (`ACP does not implement reasoning effort`); it is never faked, mapped or
  forwarded.
* Permissions must be `.None` with `.NoTools`. At `.Locked` a permission request
  is cancelled and ends the turn. At `.DangerFullAccess` the driver may allow
  the request once, as for the other ACP profiles.

Model discovery through `agy` is not guaranteed by this repository's contracts
or documentation. Whether an installed `agy` offers `session/set_model` is
unverified here; if it does not, turns fail closed rather than falling back.

## Claude Code fixed effort

`Session_Config.effort` accepts `.Unset` (unchanged behavior) and `.Medium`.
Medium appends exactly one `--effort medium` pair after the optional model pair
and requires a concrete validated configured model; a turn `model_override`
must be absent or equal to it, and `effort_override` stays `.Unset`. All other
efforts, including `.None` and invalid enum bytes, are rejected before any
process starts. A CLI rejection is never retried without the switch. The
`--effort` flag is verified only against a synthetic executable; live CLI
acceptance has not been validated.

ACP verification uses synthetic local fixtures; live provider compatibility has
not yet been validated. Run `mise run test:acp` for the offline consumer fixture
and `mise run verify:packages` for package dependency checks. These fixtures do
not establish interoperability with installed provider executables.

## Pi RPC driver

Import `pi_rpc` next to `agent` and select it on the host side:

```odin
opts := pi_rpc.Options{
    executable      = host_pinned_pi_launcher, // absolute, chosen by the host
    working_dir     = host_pinned_directory,   // absolute
    allowed_models  = {"vendor/model"},         // exact grants; none means no model switch
    turn_ms         = 120_000,
}
driver := pi_rpc.driver(&opts)
result, err := agent.run_turn(driver, config, input, sink, cancel, allocator)
```

- Protocol: LF-framed JSON commands to the Pi RPC child (`get_state`, optional
  `set_model`, one `prompt`, `abort`). At Locked a tool or unknown event
  stops the turn. Message snapshots and terminal transcripts are checked for
  tool roles and blocks.
- The prompt is sent once and never replayed. After its first byte is written the
  outcome is unknown until definitive evidence, so a failed or cancelled turn is
  reported as unknown-outcome and the caller must not resubmit it blindly.
- Success is provisional until stdin close, stdout EOF and a clean exit.
  Recovery from a provider error is accepted only through the full retry
  sequence with no visible failed text.
- Bounds: 16 MiB of retained stdout, 65536 frames, 1 MiB per frame, 4 MiB prompt
  and 4 MiB display text. Echoed image data is discarded before framing and
  has a separate byte budget.
- The child gets only a private HOME/TMP scratch directory, plus
  `OPENROUTER_API_KEY` when `live_credential` is granted. Caller `env` is rejected.
- Live Pi compatibility has not been validated; the offline suite uses a
  synthetic child. Run `mise run test:pi-rpc` and `mise run verify:packages`.

## Cursor CLI driver

Import `cursor` next to `agent` and select it on the host side. This is the
local Cursor CLI in stream-json mode. It is separate from Cursor ACP and from
the paid Cursor API. The host provisions and authorizes every path.

```odin
opts := cursor.Options{
    executable  = host_authorized_launcher, // clean absolute path, regular executable
    working_dir = host_private_work,        // private, searchable
    home        = host_private_home,        // private, distinct from the others
    tmp_dir     = host_private_tmp,         // private, distinct from the others
    timeout_ms  = 120_000,                  // positive, at most 86 400 000
}
cfg := agent.default_config(.Cursor)
cfg.executable  = opts.executable           // must equal the Options value
cfg.working_dir = opts.working_dir
out := agent.run_turn(cursor.driver(&opts), cfg, input, sink, cancel, allocator)
// Inspect out.err and out.close_error separately, then agent.free_outcome(&out, allocator).
```

- Public API: `cursor.Options` and `cursor.driver` only. Keep `opts` and its
  strings unchanged through the synchronous call. The package imports `agent`,
  `process` and `wire`. Neutral packages and sibling drivers never import it.
- Request: `argv[0]` is the executable, then `--print --output-format
  stream-json`, an optional `--resume ID`, an optional `--model MODEL` and
  `--` followed by one literal prompt argument. A system prompt is prefixed
  with two LF bytes. Stdin is closed at once. The environment holds `HOME` and
  `TMPDIR` only. There is no shell, PATH search, passthrough or inherited
  descriptor. The prompt is visible in argv. The launcher itself must enforce
  no tools and no spend, because directory checks cannot sandbox it.
- A model follows the shared rule under "Model strings", also after an effort
  is applied. With an effort set, `Options.effort_form` says how to write it:
  hyphen free names are kept, `-fast` and a recognized effort suffix are
  replaced once, and `.Exact` changes nothing. A model holding anything beyond
  letters, digits, `.`, `_` and `-` is never rewritten. Other effort or tool
  settings are rejected up front.
- Stream: LF framed records of at most 1 MiB, 16 MiB of stdout, 4096 records,
  JSON depth 64, 65536 nodes and 1024 keys. Deltas and snapshots are emitted as
  they arrive. Exactly one terminal `result` is required and it is staged
  until EOF, a clean exit and a clean joined release. Unknown record types,
  malformed, duplicate-key or ill-typed records fail the turn. Usage on the
  result is an offline extension (eight optional fields). Absent means unknown,
  an explicit zero is kept.
- Failures carry static messages only. After spawn every failure is an
  unknown outcome and nothing is retryable, so the driver never relaunches
  even when the host retry budget allows it.
- Teardown: 250 ms TERM grace and 1000 ms after KILL for reaping, through
  `process.shutdown`. Argv and envp are limited to 128 KiB and 256 entries,
  paths to 1023 bytes.
- Not verified: behavior of an installed Cursor CLI. The offline suite
  (`mise run test:cursor`) uses a compiled synthetic launcher with an isolated
  HOME and TMPDIR, a Lean theorem over the settlement transitions and Quint
  traces replayed through the production transitions with negative controls.
  The models do not prove operating system behavior.

## HTTP turn driver

Import `httpturn` next to `agent` to serve CursorApi, OpenAi, OpenRouter,
Anthropic and Gemini turns, and OpenRouter structural decisions, through a
transport the host owns:

```odin
opts := httpturn.Options{
    vendor      = .OpenAi,
    grant       = {vendor = .OpenAi, provider = "openai", base = "https://api.openai.com/v1", class = .Public, revoked = host_revoked},
    transport   = host_transport, // synchronous, streaming, applies authorization itself
    clock       = host_clock,
    deadline_ms = host_now + 120_000,
}
driver := httpturn.driver(&opts)
outcome := agent.run_turn(driver, config, input, sink, cancel, allocator)
```

- The package opens no socket and reads no environment, file or credential. The
  host transport owns connections and adds authorization out of band, so no
  secret appears in a request, error or event.
- The endpoint grant is exact. Redirects and provider fallback never happen, and
  a non-2xx status is reported with its number as a known, non-retryable refusal.
- A request is sent at most once. After a possible write a failure, stop or
  deadline is reported as unknown-outcome, and success needs one valid vendor
  terminal plus a clean end of response. A stop after the terminal is a failure.
- Bounds: 64 MiB request and response, 16 MiB per SSE line and answer, 65,536
  events, 64 KiB for the CursorApi body and 8 MiB for Decisions. Limits can only
  be lowered.
- `session_reuse`, credential, launch, `effort` and `output_schema` fields are
  rejected, and `vendor_session_id` resumes OpenAi only. Search is enabled with
  `Options.web_search`.
- Live provider compatibility has not been validated. The offline suite uses a
  synthetic transport. Run `mise run test:httpturn` and `mise run verify:packages`.

### Typed HTTP operations

Hosts can call `httpturn.system_one` for TypeSafe System One decisions and
`httpturn.extract` for OpenRouter text and list extraction. Each call takes
`Typed_Options` with a separately issued `Typed_Grant`, a synchronous
`Typed_Transport`, a monotonic clock and an absolute deadline.

| Grant operation | Provider | Exact base path | Appended path |
| --- | --- | --- | --- |
| `SystemOne` | `systemone` | `/v1` | `/systemone` |
| `Extractions` | `openrouter` | `/api` | `/alpha/extractions` |

Both operations accept one complete bounded JSON response. Extraction spans
use Unicode scalar offsets with an exclusive end, and every located value is
checked against the original input. Release successful results with
`free_system_one` or `free_extraction` using the supplied allocator. Extraction
also returns an owned result on `.Refused` so the caller can inspect the
validated answers and refusal keys.

The [offline Odin example](httpturn/tests/typed/main.odin) issues both grants,
uses both APIs and frees their results. The host transport owns authorization
and must set `typesafe-danger-zone-images: true` when
`Typed_Request.image_header` is true.
