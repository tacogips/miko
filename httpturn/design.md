# R4 HTTP turns

Proposed for Neon review before implementation. The reference is Noko
`a5e62e1`, specifically the five vendor drivers, shared OpenAI session and
events, HTTP transport, Decisions validators and offline integration cases.
R4 requires positive completion evidence even where historical fixtures
accepted EOF. R4 also removes automatic replay and moves authorization to
the host. This contract covers one turn per public run.

## Public boundary

Noko supplies `httpturn.driver(options: ^Options) -> agent.Driver` to
`agent.run_turn`, the frozen protocol 1.0 entry point for the requested
agent run. Keep open, prompt and close behind that driver. Import only
`agent` and `wire` from Miko. Keep each vendor codec private in its own
file. Share framing, byte accounting, strict JSON and settlement. Keep
agent neutral and the existing proof contracts intact.

* `Options` binds one vendor, operation, endpoint grant, transport, monotonic
  clock, absolute deadline, limits and optional typed Cursor settings.
  A grant binds provider identity, exact base, destination class and a
  revocation probe. Missing or inconsistent bindings fail before send.
  `Options.web_search: bool` is the only search switch. It is rejected for
  CursorApi and Decisions. `agent.validate_request` rejects
  `Session_Config.web_search` and any `tool_policy` other than `.NoTools`
  with `.UnsupportedCapability` before open, and `agent/session_test.odin`
  pins that for CLI drivers. Agent stays frozen, so callers keep both at
  their defaults and enable search only through `Options.web_search`.
* `Transport.send(ctx, request, control, receiver) -> Send_Result` runs
  synchronously once at most. `Request` carries vendor, provider identity,
  destination, approved base, generated target, POST, JSON media type,
  optional protocol version header and borrowed body bytes. No arbitrary
  headers. `Control` exposes deadline and a stop probe covering caller
  cancellation, expiry and revocation. The host enforces them during waits
  and before writing, including the historical 60 second SSE idle limit.
* `Receiver.head(ctx, status: u16) -> bool` precedes every
  `Receiver.bytes(ctx, chunk: []u8) -> bool` and occurs exactly once on
  a response. False stops delivery immediately. `Send_Result` carries two
  independent fields. The termination kind is clean EOF, transport failure,
  cancellation, expiry or revocation. The write flag `possible_write` is
  true unless the host verifies that no request byte was written. It
  carries no provider text. Only clean EOF with a prior head seals EOF.
  Any non-clean termination with `possible_write` true, or occurring
  after `Receiver.head`, sets `unknown_outcome = true`, including on
  `.Cancelled`, matching agent's preservation of `unknown_outcome` on
  cancellation and transport errors. The termination cause is kept
  alongside that flag and never collapsed into it.
* Host options and contexts remain stable through close. Request and
  receiver expire on send return. Callbacks are serial, inline and
  nonreentrant. Each chunk and emitted event expires on callback return.
  Copy retained values into turn scratch, recycle bounded frame storage,
  release private resources on every exit and report allocation failure
  without partial success. Close once per successful open. The caller
  releases the copied outcome with `agent.free_outcome`.

The host explicitly grants a public HTTPS base or opts into a specific
HTTP or HTTPS loopback base. Match configuration to that grant exactly.
Reject ambiguous authorities, userinfo, query, fragment, traversal,
nonpublic literals outside loopback and any provider or class mismatch.
Only generated parameters may extend the target. The host must recheck
destination class at connect time and apply authorization out of band
only for this binding. Forbid redirects, fallback and credential fields.
No environment discovery, credential access, files, processes, shell,
sockets or service calls in this package. No raw payloads, URLs or host
errors in diagnostics. Real HTTP and loopback integration belong to Noko.

## Wire contract

Validate protocol, policy and supported inputs before dispatch. Select
nonempty turn override before session model. Require a nonblank model
except for Cursor. A nonblank model follows `agent.valid_model` and is sent
byte for byte. Validate UTF-8, escape every string, sort object keys
and validate embedded structures before serialization. Accept only inline
validated images where supported, up to 20 per turn. Encoded image data
shares the request byte budget. Reject local paths, unsupported schemas
and tools before transport.

| Vendor and reference target | JSON request | Evidence and output |
| --- | --- | --- |
| CursorApi `api.cursor.com/v0/agents` | `prompt.text`, optional model, repos with URL and optional startingRef, presence-aware workOnCurrentBranch and autoCreatePr. No images, search or reuse | One complete JSON object within 65,536 bytes. Emit one snapshot from result or nonempty id, status, latestRunId and url fields in that order. Return id when present and end_turn. No usage |
| OpenAi `api.openai.com/v1/responses` | Stream user input_text and input_image data URLs, instructions, previous_response_id and optional web_search. Cap each encoded image at 20 MiB | Match response.output_text.delta and reasoning deltas separately. Capture response.id. Require response.completed or response.incomplete with consistent status when supplied. Fail on response.failed or error |
| Anthropic `api.anthropic.com/v1/messages` | Stream user text and PNG, JPEG, WebP or GIF base64 blocks of up to 10,000,000 characters each, system, max_tokens 4096, version 2023-06-01 and optional web_search_20250305 | Capture message.id, text_delta and thinking_delta. Require message_delta stop_reason. Allow one following message_stop as framing |
| Gemini `generativelanguage.googleapis.com/v1beta/models/{model}:streamGenerateContent?alt=sse` | The model percent-encoded as one path segment (`.` and `..` refused), user contents with text and inlineData parts, systemInstruction and optional google_search | Read candidate zero in part order, separating thought from text. Require its finishReason |
| OpenRouter `openrouter.ai/api/v1/chat/completions` | Stream system then user messages with text and image_url, stream_options.include_usage and usage.include true, optional web plugin | Read choice zero delta.content and delta.reasoning. Require finish_reason. Permit a final usage-only frame before optional `[DONE]` |

Map completed, end_turn, stop_sequence, STOP and stop to `end_turn` within
their respective codecs. Map Anthropic tool_use and OpenRouter tool_calls to
the static stop reason `tool_use`, never `end_turn`. This is a non-completion
stop: the driver executes no tool, carries no tool call, argument or right,
and keeps any preceding text as ordinary result text. The public boundary
documents that `tool_use` means the model stopped to request a tool that this
driver did not run, so consumers must not classify the turn as a completed
answer. Agent interfaces are unchanged; the stop string is the only signal.
The tool-stop invariant (a tool stop is never normalized to `end_turn`) needs
review before implementation. Contradictory or unknown stops stay errors.
Map incomplete, max_tokens,
MAX_TOKENS and length to `max_tokens`. Map refusal, Gemini SAFETY,
RECITATION, PROHIBITED_CONTENT, BLOCKLIST and SPII, and content_filter to
`refusal`. Reject unknown or conflicting stops and provider error envelopes.
Thinking stays out of result text. Preserve the agent empty-response rule.

Merge usage by presence, retaining explicit zero, reported totals and
unknowns. Never infer total or cost. Read OpenAI response.usage or usage,
Anthropic message.usage or usage, Gemini usageMetadata and Router usage.
Preserve cached and reasoning details. Anthropic input includes cache reads
and creation and cannot shrink on partial updates. Gemini output includes
thoughts retained across updates. Use saturating count addition. Router
cost must be finite and nonnegative. Emit merged snapshots in wire order.

### Structural decisions

Expose a separate typed `decide(options, request, cancel, allocator)` and
`free_decision` for OpenRouter POST `/api/alpha/decisions` with its own
explicit grant and the same single-send controls. Require HTTP 200 and
one complete bounded JSON result. The caller states the model family in
`Decisions_Request.family`; it is never inferred from the model. Never infer a decision from chat prose or treat a schema as a prompt.

Validate model, nonempty state, unique question keys of 1–64 ASCII letters,
digits, underscores or hyphens, referenced PNG/JPEG assets, Perplexity
reference restrictions and nested JSON depth 64. Bound provider data at
1 MiB, request at 32 MiB and response at 8 MiB. Require noul instructions
or paired criteria, at least two choice criteria, nonempty score criteria
and box instructions. The Perplexity family refuses box questions and image
references. Preserve structural JSON.
Match exact model or pinned dated and latest-version aliases, exact answer
keys and variants. Check finite probabilities and confidence in [0,1],
distribution sum tolerance `0.005*n + 0.000001`, choice membership, score
range and indices, ordered unit box bounds, usage and URL citations.
Return refusals distinctly. Reject duplicate keys, mismatches and trailing
data. Own successful copies on the supplied allocator and unwind on failure.

## Settlement invariant

1. Only a validated, live grant admits dispatch. Poll control before send,
   on head, between frames and emissions and before settlement. Expiry
   includes equality. Latch the first failure or sink stop. No more output
   or dispatch follows it.
2. Accept body only after a single successful head. Reject redirects and
   other non-2xx statuses before body processing. Preserve numeric status
   including 429. Distinguish known refusal and verified prewrite failure
   from uncertain delivery. Mark possible writes with lost outcome
   `unknown_outcome`. No driver error is retryable, even with spare attempts.
3. Consume slices incrementally across UTF-8 and CRLF boundaries. Join SSE
   data lines with LF, ignore comments and dispatch on blank lines. Enforce
   finite request, cumulative response, frame, event count and output caps
   before growth, with a 16 MiB maximum SSE line and wire JSON limits.
   Reject overflow, bad UTF-8, malformed or unfinished frames. Deliver
   deltas before EOF. A transport marker alone never completes a turn.
4. Evidence is provisional until clean EOF. Permit only documented trailers
   after evidence. Duplicate evidence, late content, transport failure or
   revoked authority invalidate pending success. Settle once. Success
   requires one admitted send, accepted head, exactly one valid vendor
   terminal, complete framing and live control. Settled states absorb all
   later inputs without effects. Only success publishes the final result.

## Acceptance after approval

* Prove the settlement implications, single dispatch, failure preservation,
  terminal absorption and absence of replay in Lean by induction over input
  traces from initialization. Include reachable success and failure cases.
  No admits or new axioms. State the mapping to production decisions and
  the assumptions about parsed events and host signals. Parsing, memory
  safety and actual transport behavior remain outside this theorem.
* Check an independent Quint model with reachable witnesses for each
  settlement branch, including stop after evidence and uncertain writes.
  Replay initialization and every action through the production transition
  from a separate package. Compare phase, send count, evidence, emit and
  stop decisions, outcome, uncertainty and retry flags. Mutate expected
  observables individually and require mismatch at the intended step.
  Keep generated traces and binaries in Raven's output directory and minimized regressions
  under `tests/httpturn`.
* Compile and run an independent importing consumer through
  `agent.run_turn` for all five vendors. Compare captured requests against
  independent literal targets and decoded expected bodies. Check model
  precedence, escaping, optional false versus absent, images, search
  enabled through `Options.web_search` with agent config unchanged,
  resume, segmented responses, early delivery, event order, result, ID,
  usage presence and stop. Drive each tool stop through the consumer with
  nonempty preceding text, split delivery and ordinary `end_turn` controls,
  and check contradictory tool and completion stops fail with a protocol
  error and empty result text. Exercise Decisions separately with valid and
  invalid family, alias, refusal and answer fixtures.
* Run leak-checked debug and speed suites with synthetic callbacks only.
  Split multibyte text and delimiters at every position, reuse chunk storage,
  coalesce many events and test each bound at and beyond its limit. Cover
  allocation failure, wrong vendor, invalid endpoint, missing or repeated
  head, malformed and partial input, wrong or duplicate terminal, late data,
  sink stop, cancellation, deadline, revocation, redirects, 429, provider
  errors and failures before and after write. Assert zero sends on rejected
  admission, one otherwise, no retries or leaked diagnostics and cleanup.
* Add `test:httpturn` to `mise run test`. Extend package checks in both
  directions and compile the isolated consumer with only agent, wire and
  httpturn. Update README and ODIN-PACKAGES with ownership and offline scope.
  Verification owns the following checks and records final exit status
  and complete log path for each. No execution or live claims at design time.

```sh
git diff --check HEAD
mise run --jobs 1 test:httpturn ::: verify:packages ::: test:neutral ::: test:consumer
```

## Access levels

This driver executes no tool, so any `Session_Config.access` above `.Locked`
is `.UnsupportedCapability` before the transport is called.


Streaming answers stop on output tool activity and on a tool-use terminal.
The permitted tool-shaped items are the supported web search responses
when the host grants web search. OpenAI responses that report offered tools
without such a grant fail with `LIMITS_REFUSED`. Cursor API cannot confirm
its tool limits and needs `Session_Config.accept_unproven_limits`.
