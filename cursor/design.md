# R4 Cursor CLI contract

Proposed for independent read-only review. Approval precedes implementation.
The reference is Noko a5e62e1aa6e2420f1a24de437dcba95ebf516340,
especially CursorDriver, CursorSpec, cliturn and cli_drivers. The model
listing fixtures exercise CursorApi. They establish no CLI behavior.

## Noko boundary

Publish only `cursor.Options` with `executable, working_dir, home, tmp_dir:
string` and `timeout_ms: u64`, and `cursor.driver :: proc(options: ^Options)
-> agent.Driver`. The host supplies the authorized paths and a positive
turn budget. Keep options and their storage immutable through synchronous
`agent.run_turn(cursor.driver(&options), config, input, sink, cancel, allocator)`.
Start with `agent.default_config(.Cursor)`, set executable and working_dir
to the same explicit values and supply a text prompt. Inspect err and
close_error separately. Call `agent.free_outcome(&out, allocator)` once.

Only the host imports cursor. The package imports agent for the frozen
contract, process for launch, time, descriptors and group release, and
wire for JSON, checked sizes and wiping. Keep implementation symbols
private. No provider imports in neutral code, sibling driver dependencies,
catalog change, ACP transport, model discovery or paid API.

## Admission before effects

Open validates configuration without spawning. Prompt admits exactly one
first attempt per handle and completes validation before launch. Fail closed
on nil options, wrong vendor or protocol (only 1.0), invalid enums, malformed
UTF-8, NUL, blank prompt, schema, arguments, env, extra_env,
endpoint, provider or key settings, web search, permissions beyond None or
policy beyond NoTools. The legacy `session_reuse` flag is refused. A nil
`Options.conversation` keeps the legacy opaque `vendor_session_id` argument.
Explicit Create and Resume use the shared conversation type. Both require a
reported chat ID, and Resume requires an exact match. The CLI stores chats in
`Options.home` and refuses an explicit Ephemeral mode. The image
query returns `.No` because the CLI has no documented attachment option.

Require exact path matches with host authorization, clean absolute paths,
a regular executable and distinct searchable private work, home and temp
directories. The host provisions and controls these directories and all
path ancestors against substitution, starts home and temp empty and keeps
credentials and project settings out of the workspace. Recheck before spawn.
Construct envp solely from HOME and TMPDIR. Never search PATH, inherit
environment or read credential files. No shell, stdin prompt, user flags,
permission grants or tool dispatch. The launcher must itself enforce the
authorized no-tools and spend limits. Directory checks cannot sandbox an
arbitrary executable. Prompt and resume data are visible in argv.

Use process path and aggregate argument limits (1024 bytes including
path terminator, 128 KiB and 256 entries across argv and envp, counting
terminators). A model follows `agent.valid_model` (1–256 visible ASCII bytes,
no leading `-`), including after resolution. A session ID is bounded to 256
bytes, ASCII alphanumeric first then alphanumeric or `._-`.
Check all additions before allocation. Reject oversize values without clipping.

## Exact request

After argv[0] send `--print --output-format stream-json`, the access switches, optional
`--resume ID`, optional `--model MODEL`, then `--` and one literal argument.
Preserve prompt bytes, prefixing a supplied system prompt and two LF bytes.
Close stdin immediately. Unlike the historical extra arguments and environment,
there is no passthrough.

Select nonempty model_override before config.model and non-Unset
effort_override before config.effort independently. Absent model omits
the pair even with effort. Unset preserves the model. For explicit effort
apply the pinned case-sensitive algorithm once.

The caller states `Options.effort_form`; no model name is recognized.

1. Preserve the model for `.Exact`, for a name outside the session ID syntax
   above (it is not suffix syntax) and for a name without a hyphen.
2. Lift one trailing `-fast`.
3. Spell None, Low, Medium, High, XHigh and Max in lowercase, using
   `extra-high` for XHigh under `.Long_Suffix`. Replace one trailing
   `-extra-high` first or one of `-none -low -medium -high -xhigh -max`.
4. Without a recognized suffix append a hyphen and the effort, except for
   Medium under `.Suffix`. Restore the lifted suffix.

Thus `.Suffix` Medium preserves `name-4-fast` and changes `name-4-high-fast`
to `name-4-medium-fast`. XHigh gives `name-extra-high` under `.Long_Suffix`
and `name-xhigh` under `.Suffix`.

## Stream and settlement

Frame stdout by LF across arbitrary reads, accepting CRLF and a complete
final object at EOF. Ignore empty lines. Limit raw stdout to 16 MiB,
each line to 1 MiB before LF and nonempty records to 4096 to bound retained
progress. Check cancellation and the deadline before each read of at most
64 KiB and after each nonempty record. Apply wire limits of depth 64,
65536 nodes and 1024 keys.
Reject malformed, duplicate-key, truncated, non-object, ill-typed,
conflicting or unsupported records. Validate the whole record before
emission. Ignore unrelated metadata on recognized shapes.

| Evidence | Action |
| --- | --- |
| subtype delta with string text, including absent type | Emit TextDelta immediately. Never complete from deltas. |
| type text | Emit ResponseSnapshot from string result or, if absent, text. Replace provisional text. |
| type tool_call with call_id or fallback id and optional string subtype | Stop at Locked. At a tool level count the activity and emit fixed warning text. |
| type result with absent or success subtype and nonblank result or fallback text | Stage the authoritative snapshot and optional usage. Require exactly one terminal and no later record. |
| type error, result with error subtype, is_error true or explicit non-null error | Failure takes precedence over success text. Never emit error contents. |

Accept a consistent valid session_id on any record. Stage it until success,
otherwise retain the caller's previous ID outside the turn. With legacy options and no new ID,
return the supplied ID if any. In an explicit kept mode a missing or different
ID fails before the final snapshot and leaves the turn's outcome uncertain. Noko copies a successful ID before freeing
the outcome and explicitly supplies it next time. A fresh call inherits
nothing. The pinned delta, tool and result sequence establishes progress
and final replacement. Requiring a terminal result is a stricter R4 rule.

CursorSpec supplied no usage. As an offline extension accept optional
result.usage with input_tokens, output_tokens, cached_input_tokens,
total_tokens, reasoning_output_tokens, context_used and context_window
as exact unsigned 64-bit integers and cost_usd as finite nonnegative f64.
Reject invalid recognized values. Set only supplied presence bits, including
explicit zero. Never derive totals or price. Emit one Usage if any field
is present and return the same value. Absence means unknown.

Success requires valid terminal evidence, EOF, observed normal zero exit,
clean joined shutdown, accepted final snapshot and usage, and no cancellation
or expiry at commit. Earlier progress cannot authorize success. Discard
staged results on any failure. Use static diagnostics and typed Agent_Error
only. Preserve signed exit or OS codes where applicable. Never include
argv, paths, IDs, raw frames, stderr or provider messages in diagnostics.

| First failure | Kind and certainty |
| --- | --- |
| Bad version, values or capabilities | UnsupportedProtocolVersion, InvalidParams or UnsupportedCapability, known |
| Setup or spawn fails without a child | Process, known |
| Cancellation or refused emit | Cancelled, unknown if spawned and unsettled |
| Deadline, broken read or lost transport | Transport, unknown after spawn |
| Malformed stream, missing terminal or blank result | Protocol or EmptyResponse, unknown after spawn |
| Structured CLI error after spawn | Protocol, unknown |
| Abnormal exit, lost ownership or shutdown overrun | Process or CloseTimeout, unknown |
| Allocation failure | OutOfMemory without message, unknown after spawn before settlement |

The pinned stream has no certificate of pre-execution rejection.
An error frame even with zero exit cannot establish absence of side effects.
Preserve uncertainty through cleanup and cancellation.
All driver errors have retryable false. Never relaunch, including when the
host retry budget exceeds one. Core owns final delivery and cancellation
after driver settlement. Suppression of a settled answer cannot undo execution.

## Time and ownership

Start one monotonic budget at open. Compare elapsed time without overflow.
Poll cancellation and expiry on entry, in process.launch's pre-spawn check,
immediately after spawn, between bounded reads and frames, around each
emit and before success. Cap readiness waits at the lesser of 10 ms and
remaining time. Continuous output, EOF before exit and exit before EOF
must all respect the deadline. Callbacks must return promptly. No worker
or detached reader may survive prompt.

One successful spawn transfers one process.Child to prompt. Register cleanup
immediately. Use process.shutdown exactly once on every spawned path,
including success, preserving observed exit state. Allow 250 ms TERM grace
and 1000 ms after group KILL for reap. Latch overrun as failure and retain
ownership through join or confirmed loss per process's approved stop model.
These bound escalation and overrun detection. Kernel reap and synchronous
callbacks have no guaranteed wall-clock bound. Never signal after release.

Borrow config and input for the call and event data through emit only.
Use agent scratch for the private handle and returned strings through
outcome copying. Reclaim per-frame storage on every path, wipe transient
launch and stream buffers before release and unwind partial allocations.
Close clears the handle once after successful open. Reset counters, decoder,
usage, pending ID, error and timing state per turn. Only agent owns ordered
redaction, final copying, retry arbitration and public outcome cleanup.

## Acceptance after review

* In tests/cursor compile an importing Noko-style consumer against the
  public API. Run debug and speed with memory tracking, allocation failures,
  overwritten inputs, repeated turns, explicit resume and fresh reset.
  Check imports in both directions through verify:packages and retain
  neutral and existing consumer checks. Include test:cursor in mise run test.
* Use only a compiled local synthetic child with an explicit executable.
  Resolve the checkout build root via scripts/odin_paths.py before changing
  HOME. Use a private run.XXXXXXXX directory, isolated HOME and TMPDIR,
  TMP and TEMP for the harness, and remove only that run. Keep generated
  binaries and traces in Raven's output directory. Capture synthetic argv, cwd, envp,
  stdin EOF and launch counts. Assert exact order, literal metacharacters,
  all suffixes and overrides, boundary sizes and zero launches on rejection.
* Split records at every byte including UTF-8, coalesce lines and exercise
  each rejected shape, cap and terminal conflict. Compare ordered progress,
  usage absent versus zero, safe errors with sentinel payloads, result and
  ID rollback. Exercise sink refusal, pre-spawn and post-spawn cancellation,
  silent and flooding children, failed exit after result and TERM escalation.
  Assert no late event or retry, closed pipes, released leader and joined
  group cleanup. Separate simulated loss and overrun from native evidence.
* Prove by Lean induction over settlement transitions that publication
  implies a unique valid result, EOF, clean release and no latched failure,
  and that ambiguous failure forbids another launch until fresh initialization.
  No proof holes. Model admission, spawn, evidence, cancellation, release
  and reset in Quint. Replay deterministic positive and negative traces
  through the same production transitions, comparing each decision and
  state. Require mutations that remove join, admit duplicate results or
  retry unknown to fail, then replay pristine traces successfully. Neither
  model proves OS behavior or live CLI compatibility.

The coordinator owns verification and records exit status and complete log
path for each command. No execution evidence is claimed by this design.

```sh
git diff --check HEAD
mise run --jobs 1 test:cursor ::: verify:packages ::: test:neutral ::: test:consumer
```

## Access levels

Locked and ReadOnly pass `--mode ask --sandbox enabled`. ReadOnly adds
`--trust`. DangerFullAccess passes `--force --sandbox disabled --trust`.
WorkspaceWrite is unavailable. A Locked or ReadOnly turn requires host
acceptance because the CLI's init cannot attest confinement. If init names a
different canonical working directory or an incompatible permission mode,
the turn fails with `LIMITS_REFUSED`.

At Locked known tool calls, interaction requests and unfamiliar activity
stop the turn. At a tool level a tool record carries a call ID, a started or
completed subtype and a single tool object. The tool-level limits are 8 MiB
per line, 64 MiB of stdout and 65536 records.

At a tool level, an empty pipe after the leader exits ends output and the
residual group kill removes the child. At Locked the driver waits for EOF
on success and closes the group on failure.
