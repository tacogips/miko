# Miko image input: pictures for every driver that can take them

Base `0eb088d` on `integration/miko-image-input`. The implementation and offline delivery
checks are in this slice. Live provider behavior remains open in section 13.

* **[run]** executed offline while writing this design.
* **[static]** read in an installed program's help, documentation or bundle, or in public
  vendor documentation. No program was started for a turn and no credential was read.
* **[unverified]** only a live turn can show it. Section 13 lists all of these.

Drafts are in the shared notes directory under `draft/`: `agent/images.odin`,
`wire/elide.odin` (both compile and were tested **[run]**), `claude.diff` and `acp-encode.diff`
(both compile, their output was compared and their allocations were failed one by one **[run]**). They are starting points; section 11 is the authority.

## 1. Verified current gap

| Driver | Where | Today |
|---|---|---|
| core | `agent/session.odin:437` | requires a MIME type and data or a path; judges nothing else; a blank prompt with an image passes |
| claude | `claude/request.odin:96` | refuses with `UnsupportedCapability`; also needs a nonblank prompt |
| acp | `acp/options.odin:122` | refuses; `acp/exchange.odin:240` reads only `loadSession` from the capabilities |
| pi_rpc | `pi_rpc/options.odin:292` | refuses |
| cursor | `cursor/options.odin:129` | refuses images and schema with one common message |
| codex | `codex/wire.odin:212`, `:236`, `:385`, `:453` | sends images, with its own MIME and base64 rules; a bad image is found only after `open` has launched the process |
| httpturn | `httpturn/requests.odin:118`, `:131`, `:208-224` | sends images, with a second, different pair of rules; no limit on the count |

The two private rules disagree: codex takes any `type/subtype` and upper case, httpturn only
lower-case `image/…`. There is no way to ask a driver before a turn. Two further faults matter
once requests are large:

* `compact_outbox` (`codex/frames.odin:1181`, called at `:1173`) moves the unsent rest after
  every 64 KiB, so writing a request costs quadratic time.
* Codex, Pi and (on session load) ACP agents send the user's message back. With pictures in it
  the line exceeds a 1 MiB (Pi, ACP) read limit, or is stored as further copies (codex).

## 2. User journey

1. A person attaches two pictures in Bukko and picks an agent.
2. Bukko calls `agent.image_support(driver, config)`. It gets `.Yes` with formats, count and
   sizes, `.No` with a reason to display, or `.Unknown`: only the running agent can tell. It
   names no vendor and starts nothing.
3. Bukko puts the pictures in `Turn_Input.images` and runs the turn. The agent receives the text
   first and then the pictures in the given order.
4. A picture that breaks a limit fails with a fixed message before a process, socket or private
   directory exists.
5. An ACP agent that does not announce images gets no prompt and no session; the caller gets
   `UnsupportedCapability` with a known outcome. If the caller supplied `image_seen`, its next
   query answers `.No` or `.Yes`.

## 3. Invariants

1. **One rule.** Only `agent.check_images` judges MIME type, base64, count, sizes and paths. The
   `Image_Support` value a caller sees contains the same limits that are enforced.
2. **Refusal first.** Through `agent.run_turn`, every image error known without the agent comes
   before `driver.open`. A driver's prompt repeats the check for direct callers, because its
   encoder copies MIME type and data unescaped.
3. **Unknown is not yes.** `Image_Answer` has the zero value `.Unknown`. A driver without the
   hook answers `.Unknown`.
4. **ACP.** No byte of `session/new`, `session/load` or `session/prompt` is written for a turn
   with images unless this connection's initialize reply announced them.
5. **Text-only requests are byte for byte unchanged**, and so are their limits.
6. **Budgets.** Text keeps its limits. Image data has its own budget, charged exactly. Reads keep
   their limits; only echoed picture bytes, which are dropped unstored, have a separate bound.
7. **Memory.** At most one encoded copy of the images per driver, in one allocation of known
   size. The caller's strings are borrowed and never changed.
8. **Time.** Linear in the request size.
9. **No replay.** Once a byte of the prompt may have been written, a failure has
   `unknown_outcome` and is not retried, as today.
10. **No input in diagnostics.** All new messages are constants.
11. Cancel, deadline and close keep their bounds while a large write is pending. Writes stay
    nonblocking; nothing new waits on a pipe.

## 4. Public API

### `agent/images.odin` (new)

```odin
Image_Format :: enum u8 {Png, Jpeg, Webp, Gif}
Image_Answer :: enum u8 {Unknown, No, Yes}

IMAGE_COUNT_LIMIT :: 20
IMAGE_EACH_LIMIT  :: 10_000_000        // base64 characters
IMAGE_TOTAL_LIMIT :: 56 * 1024 * 1024  // base64 characters

Image_Limits :: struct {
	formats:     bit_set[Image_Format],
	other_types: bool, // further image/... types are passed on, unjudged
	count:       int,
	each, total: u64,  // base64 characters
	path_ok:     proc(path, root: string) -> bool, // nil: local paths are refused
}
Image_Support :: struct {
	answer: Image_Answer,
	limits: Image_Limits, // for .Unknown: what applies if the agent accepts
	reason: string,       // static text for .No and .Unknown
}
Images_Proc :: #type proc(ctx: rawptr, config: Session_Config) -> Image_Support

default_image_limits :: proc() -> Image_Limits
image_support    :: proc(d: Driver, config: Session_Config) -> Image_Support
image_format     :: proc(mime: string) -> (f: Image_Format, known: bool)
valid_image_type :: proc(m: string) -> bool
valid_base64     :: proc(s: string) -> bool
check_images     :: proc(images: []Image_Input, l: Image_Limits, root: string) -> Agent_Error
```

`valid_image_type`: `image/` and 1 to 121 bytes of `a-z 0-9 + . -`. `valid_base64`: nonempty,
padded, standard alphabet, no white space; like both present rules it does not test the unused
bits before padding. `check_images` judges every count, type, path and length before it reads any
data. Its errors, all `InvalidParams`:

`too many images` · `image type is not supported` · `local image paths are not accepted` ·
`image path must be inside the workspace` · `image exceeds the size limit` ·
`images exceed the total size limit` · `invalid base64 image data`

`agent.Driver` gets a **last** field `images: Images_Proc`. Existing literals still compile.

`Driver.image_request_check` is an optional image-only preflight for a request budget shared
with text. Codex counts the entire known frame with its encoder in counting mode. The peer
assigns the thread ID during initialization, so the driver checks the complete frame again
before encoding. It reserves the measured frame size plus 4096 bytes for control traffic.

### `acp.Options`

A last field `image_seen: ^agent.Image_Answer`. The caller owns it and keeps it alive as long as
the options. It is written atomically after each valid initialize reply and read atomically by the
query. It belongs to one executable and account: a caller that changes either resets it to
`.Unknown`. Without it the answer is always `.Unknown`.

### `wire/elide.odin` (new, for drivers only)

```odin
Elide :: struct {key: string, dropped: u64, /* state */}
elide_byte :: proc(e: ^Elide, b: u8) -> (keep: bool)
elide      :: proc(e: ^Elide, chunk: []u8) -> []u8 // compacts in place
```

It empties each JSON string that is the value of the given object key. The quotes stay, so the
line is still the same JSON.

### Package boundaries

`agent` owns the types and the rule and imports no sibling. The workspace rule stays in
`process.path_confined`; codex passes it in as `path_ok`, so `agent` need not import `process`.
`wire` stays pure. No new dependency edge is needed.

## 5. What each driver answers and sends

| Driver | Answer | Formats | Count | Each | Total | Paths |
|---|---|---|---|---|---|---|
| claude | Yes | four | 20 | 10,000,000 | 58,720,256 | refused |
| acp, all profiles | Unknown, or `image_seen` | four | 20 | 10,000,000 | 58,720,256 | refused |
| pi_rpc | Yes | four | 20 | 10,000,000 | 58,720,256 | refused |
| cursor | No | | | | | |
| codex | Yes | four and other | 20 | frame limit | frame limit, shared with the text | inside the workspace |
| OpenAi | Yes | four and other | 20 | 20,971,520 | request limit, shared | refused |
| OpenRouter, Gemini | Yes | four and other | 20 | request limit | request limit, shared | refused |
| Anthropic | Yes | four | 20 | 10,000,000 | request limit, shared | refused |
| CursorApi | No | | | | | |

Why these numbers: 10,000,000 is the documented encoded limit per image of the Claude API;
58,720,256 admits eight pictures of 5 MiB (55,924,064 characters) and stays below the 64 MiB
record limit; 20 is a documented per-message figure and above Bukko's eight. Codex's frame limit is 32 MiB
by default and at most, so eight pictures of 5 MB are **refused** there; four fit.

Exact bytes for the prompt `hi` and one `image/png` with data `QUJD`:

```
claude   {"type":"user","message":{"role":"user","content":[{"type":"text","text":"hi"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"QUJD"}}]}}
acp      {"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"hi"},{"type":"image","mimeType":"image/png","data":"QUJD"}]}}
pi_rpc   {"type":"prompt","id":"noko-2","message":"hi","images":[{"type":"image","data":"QUJD","mimeType":"image/png"}]}
codex    …"input":[{"type":"text","text":"hi"},{"type":"image","url":"data:image/png;base64,QUJD"}]…   (unchanged)
```

* **pi_rpc** command IDs are strings, `noko-` and a sequence number (`pi_rpc/encode.odin`,
  `ID_PREFIX`). The prompt is `noko-2`, or `noko-3` when a `set_model` command precedes it.
* **Blank text.** With images, claude and acp omit a blank prompt's text block: Claude Code
  rejects blank text blocks. A system block or handoff stays. Pi sends `"message":""` (or the
  blank text as given). Codex keeps its present form.
* **claude** resizes nothing and gets no echo (`--replay-user-messages` is not passed).
* **acp** capability: version 1 needs `agentCapabilities.promptCapabilities.image` to be the
  Boolean `true`. Version 2 needs `capabilities.session.prompt.image` to be an object. Anything
  else, including a wrong type, means no.
* **cursor** message: `the Cursor CLI has no documented way to attach an image`. Schema keeps
  `unsupported cursor prompt options`.

### Evidence per driver

| Driver | Evidence **[static]** |
|---|---|
| Claude Code 2.1.354 | help lists `--input-format stream-json`; the public Agent SDK documentation shows this content array, text before image; the bundle allows png, jpeg, gif, webp and contains the refusal of empty text blocks |
| ACP | public schema, versions 1 and 2. The Cursor (2026.12.04) and OpenCode (2.4.3) bundles announce `image: true`; Kiro 3.8.2 and Muse 1.4.25 have the field, value unknown; Antigravity's 1.5.31 changelog mentions media rejection |
| Pi 1.7.0 | its `rpc-commands` document shows this `images` array; the source accepts the four formats, shrinks large pictures itself and repeats the message in `message_start`, `message_end` and `agent_end` |
| Cursor CLI 2026.12.04 | help and public documentation have no image option. The bundle hides one marked "internal only"; it is not used |
| Codex 0.180.0 | app-server documentation has `image` with `url` and `localImage` with `path`; the `userMessage` item repeats the input at start and completion |

## 6. Ownership, budgets and failure paths

| Driver | Copy of the request | Budget change with images |
|---|---|---|
| claude | one exact buffer; if it came from the session's own scratch it is kept in `Handle.request` and reused by a retry (see below) | the record without images must fit `max_frame_bytes` (`request_bytes` is unchanged); the whole record at most `MAX_TURN_LIMIT` |
| acp | one exact buffer in the handle's wiping arena | frame and stream write limits grow by the exact bytes of the image blocks |
| pi_rpc | one exact buffer, as today | the command limit grows by the exact bytes of the `images` member |
| codex | the outbox, reserved once before encoding | none |
| httpturn | the body, reserved once before encoding | none |
| cursor | none | none |

**Claude's kept buffer.** Turn scratch cannot free, so without reuse each retry would add a copy.
`Handle.scratch` records the allocator given to `open_session`. `build_request` stores or reuses
`h.request` only if `h.scratch.procedure != nil && a == h.scratch`: then the buffer and the handle
live in the same arena. For any other allocator it allocates as today and stores nothing, so no
handle can hold memory of a shorter-lived arena. `prompt_turn` still wipes the bytes after each
attempt; `close_session` clears both fields. `agent.run_turn` passes one allocator to open, prompt
and close, so its retries always reuse.

**ACP encoding errors.** `fmt.aprintf` has no error result. At the base, with a failing allocator,
`encode_request` returns `ok = true` and an empty frame for every request kind **[run]**, which the
stream then reports as `.Protocol`; and its `false` also becomes `.Protocol`
(`acp/exchange.odin:121`). Two changes separate the causes. Every allocation in `encode_request` is
checked. And `exchange` tests `prompt_size` itself before it encodes a prompt. The other kinds
cannot be too large: validation limits path and model to 4096 bytes and the session ID to 1024, so
even at six bytes per byte they stay far below 1 MiB. After that test, `false` can only mean a
failed allocation.

**Echo.** Pi (key `data`) and codex (key `url`) use `Elide` when the turn has images. ACP (key
`data`) uses it when the turn has images or loads a session, because Cursor replays old pictures
on load. No driver reads the key it elides. Kept bytes are charged to the existing counters.
Dropped bytes may total at most `ECHO_LIMIT = 4 * agent.IMAGE_TOTAL_LIMIT` (234,881,024); beyond
that the turn fails with the driver's present output-limit error. Pi's three copies fit.

| Failure | Result |
|---|---|
| bad image, `.No` driver | error from `run_turn`; `open` not called; attempts 0 |
| ACP agent without images | `UnsupportedCapability`, `ACP agent does not accept images`, after initialize and before `session/new`; outcome known; not retried; shutdown as today |
| allocation for a request fails | `OutOfMemory`; no byte of that request is sent. For ACP this holds for every request kind; an earlier request of the exchange may already have been sent, the prompt has not, so the outcome is known. Codex truncates the outbox to its earlier length |
| cancel or deadline during the write | present path: unknown outcome after the first byte, terminate, reap within the budget |
| agent closes stdin | present transport error, unknown outcome, no retry |
| request over its budget | `InvalidParams` before launch (codex: `request exceeds the frame limit`) |
| ACP text part over 1 MiB | as today: `.Protocol`, `cannot encode ACP request`, before the prompt is written. It depends on the session ID, so it is known only after the session exists |

## 7. Named changes in behaviour

* Codex and httpturn refuse more than 20 images. Codex refuses types that are not lower-case
  `image/…`.
* Anthropic over HTTP accepts only the four formats and 10,000,000 characters each.
* Bad images are refused before `open`; codex therefore launches nothing.
* ACP reports a failed allocation while encoding a request as `OutOfMemory`, no longer as
  `.Protocol`.
* Message texts for bad images change to those in section 4; the error kinds do not.

## 8. Lean and Quint

Nothing new.

* The ACP refusal is a branch in a straight sequence of requests. It leaves through the present
  failure path (abort, close) before `exposed` can latch, so no state or transition is added.
* The only new arithmetic is `n > limit - total` with `total <= limit` kept by the loop, and sums
  whose terms are bounded by 64 MiB. A `#assert` covers the 32-bit case.
* `Elide` is a small automaton without interleaving. A comparison with an independent
  implementation over every split says more here than a model of the same table.

The present `Saturation.lean` and `Agent.lean` proofs and the stop traces must still pass.

## 9. Measurements

All **[run]**, unoptimized builds, on a busy machine; times are only orders of magnitude.

| What | Result |
|---|---|
| 8 pictures of 5,000,000 bytes, encoded | 53,333,344 characters |
| Claude record for them, prompt `hi` | 53,334,058 bytes, equal to an independently assembled string. By hand: 82 + 8 × 79 + 53,333,344 |
| peak allocation for building it, with a second build as a retry makes | 53,334,122 bytes: one copy |
| validating / encoding it | 388 ms / 9 ms in this run; validation took 463 to 1375 ms in six earlier runs |
| `valid_base64` against a reference | 113,159 cases, 0 differences |
| `elide` against a JSON parser | 20,000 random documents, 0 differences |
| `elide`, one document in every split into three chunks | 4,950 splits, 0 differences |
| `elide` of 6,666,701 bytes | 20 to 65 ms |
| base `acp.encode_request`, allocations failing from the nth on | wrong frame with `ok = true` at 5 or more positions for each of the five kinds |
| the same with `acp-encode.diff` | `false` at every failing position, no wrong frame |
| text-only ACP frames, base encoder against the draft | equal for 5 kinds × 6 text sets × 4 IDs × 2 versions |
| `alloc_request_encoding_fails_closed` unchanged, with the first claude draft | passed without one injected failure; with the present draft failures are injected and the test passes |

Admission validates the images before open, and each prompt callback validates again for
direct callers. The offline consumer measured elapsed turn time and peak bytes requested of
the turn allocator. This excludes fixture and assertion storage, the caller's base64
strings and operating-system memory. Every successful frame matched the independently
assembled byte count and SHA-256 digest.

| Driver | Pictures of 5,000,000 decoded bytes | Frame bytes | Peak turn allocation, bytes | Elapsed, ms |
|---|---:|---:|---:|---:|
| Claude Code | 8 | 53,334,063 | 53,416,244 | 878 |
| ACP v1 | 8 | 53,333,866 | 62,968,500 | 1,117 |
| Pi RPC | 8 | 53,333,807 | 54,563,117 | 547 |
| Codex | 4 | 26,666,965 | 26,753,249 | 684 |
| OpenAI HTTP | 8 | 53,333,934 | 53,425,785 | 931 |
| Anthropic HTTP | 8 | 53,334,101 | 53,425,785 | 1,097 |
| Gemini HTTP | 8 | 53,333,803 | 53,425,784 | 1,071 |
| OpenRouter HTTP | 8 | 53,334,044 | 53,425,784 | 771 |

There were 53,333,344 encoded characters in the eight-picture inputs and 26,666,672
in the four-picture input. The ACP peak includes its existing fixed input and frame
buffers. Codex refused eight pictures without launching. Claude's earlier draft used
eight PNG images for its size calculation. The acceptance fixture alternates three
MIME types, which accounts for the five extra bytes in its Claude frame.

## 10. Acceptance tests

Expected bytes are literals written by hand from section 5, never made by an encoder under test.
Large expectations are assembled in the test from the literal frame and the data.

**Unit tests**

* `agent/images_test.odin`: each message in section 4; limits at the exact value and one above,
  for count, each and total; that an over-long image is refused although its data is also invalid;
  all 256 bytes in each position of a quartet against a separately written rule; padding cases
  `=`, `==`, `===`, `A===`, `AA=A`; `image/PNG`, `image/`, `text/png`, 127 and 128 bytes; nil hook is
  `.Unknown`; `run_turn` with a `.No` hook and with a bad image never calls `open`; an `.Unknown`
  hook does call it. Move the cases of `codex/boundary_test.odin:1208-1286` and
  `httpturn/framing_test.odin:374-381` here; keep every case whose verdict section 7 does not change.
* `wire/elide_test.odin`: every split in three; escaped quotes and backslashes; the key as a value,
  as a prefix, inside an array and with an object value; LF inside a dropped string; `dropped`.
* claude: one image; three in order; none; blank prompt; system prompt with blank prompt; schema
  with image still unsupported; text over `max_frame_bytes` with a small image refused; retry
  reuses the buffer. In `claude/options_test.odin`, the valid-image row leaves
  `prompt_rejects_unsupported_input_before_spawn`: a valid image is now admitted and would launch
  the executable, which that test forbids. Rows for a wrong type, bad base64, a local path and a
  schema beside a valid image take its place, and `validate_input` alone shows that a valid image
  is accepted. Delivery to a process belongs to `tests/image_input`.
  Buffer rules, with `h.scratch` set: a failed first allocation leaves `h.request` nil; a second
  build allocates nothing and returns the same address; a build with another allocator allocates
  from it and leaves `h.request` alone, also after that allocator is destroyed; `close_session`
  clears the field; a zero `h.scratch` never stores.
  Change `alloc_request_encoding_fails_closed` (`claude/alloc_test.odin:159-197`): a fresh `Handle`
  for the reference and for every iteration, each once with `h.scratch` unset and once set to the
  failing allocator, without and with an image, and `testing.expect(t, saw_failure)` at the end.
* acp: exact frame; capability table (v1 true, false, absent, string, object; v2 object, null,
  true, absent); handoff with image; permission reply and `session/cancel` still written after a
  large prompt; text-only frame equal to a literal for each request kind. `encode_request` for each
  kind and a prompt with images, failing from every allocation index on: `false`, never a frame.
  `exchange` with an allocator that fails only while the prompt is encoded: `OutOfMemory`, known
  outcome, no prompt byte written. Text over 1 MiB, with and without an image: still `.Protocol`
  with the present message.
* pi_rpc: exact frame and `command_size` equality. Change `pi_rpc/boundary_test.odin:192`.
* cursor: both messages. codex: path inside and outside the workspace; exact frame.
* httpturn: Anthropic with `image/avif` and with 10,000,001 characters refused; 21 images refused;
  0 sends in each.
* Each driver that sends images: a failing allocator at every allocation index of the encoding path;
  result is `OutOfMemory` and nothing leaks. Every such sweep also asserts that at least one failure
  was injected and that it reached a run without one.

**Process tests**, `tests/image_input`, with the fixture as `claude`, `codex`, `acp`, `pi` and
`cursor`. The fixture reads in 64 KiB chunks, writes its stdin to a file, and has the modes
`normal`, `stall` (reads 64 KiB, ignores TERM, reads no more), `close_stdin`, `no_images`,
`v2_images`, `echo` (returns the user message as that vendor does).

| Label | Check |
|---|---|
| `FAIL <driver> bytes` | recorded stdin line equals the literal, three images of three types |
| `FAIL <driver> image only` | the same without text |
| `FAIL <driver> text only` | the line equals a literal taken from the base |
| `FAIL <driver> refused` | wrong MIME, bad base64, 21 images, too large, local path outside: right kind, no launch record |
| `FAIL cursor message` | the message of section 5, no launch record |
| `FAIL acp capability` | without the capability: only initialize was received; known outcome; one attempt; `image_seen` is `.No` and a second turn launches nothing |
| `FAIL acp unknown` | the query answers `.Unknown` before and `.Yes` after a good turn |
| `FAIL <driver> echo` | the turn succeeds although the picture comes back |
| `FAIL <driver> replay` | `close_stdin` after a partial write with a retry policy of 3 (pi: its one attempt): one launch, `unknown_outcome` |
| `FAIL <driver> cancel` | `stall`, cancel after 200 ms: returns within grace + reap + 2 s, child gone |
| `FAIL claude linger` | sends a result, ignores TERM and stays alive: post-result exit timeout, one attempt, one launch, child gone |
| `FAIL <driver> secret` | no error or event text contains the prompt or 16 consecutive bytes of the data |
| `FAIL <driver> large` | 8 × 5 MB (codex 4 × 5 MB, and 8 refused without a launch): length and SHA-256 of the line; peak at most encoded + 16 MiB; prints peak and time |

**Time budgets in process tests.** A budget is short only in a case that measures it. The driver's
grace covers both the exit after a result and the step from TERM to KILL. `stall`,
`cancel_after` and `linger` use 150 ms, and the cancel bound of 3,650 ms rests on it.
Every other case gives the peer 5,000 ms, because a busy machine can need more than 150 ms
to end a healthy process.

**Empty output lines in the Cursor driver.** `flood_empty` sends 16 MiB of line feeds. The driver
read the clock and polled cancellation after each one, so in an unoptimized build it took 7.1 s of
the case's 8 s deadline **[run]**. An empty line does no work, so the check before each read of at
most 64 KiB is enough. Checks after nonempty records stay.

**Mutation controls**, `tests/image_input/mutations.py`. Each must be rejected by the stated first
failure, and an unmutated copy must pass:

| Name | Change | First failure |
|---|---|---|
| `capability` | ACP refusal condition replaced by `false` | `FAIL acp capability` |
| `unknown_yes` | ACP query answers `.Yes` when the slot is absent | `FAIL acp unknown` |
| `order` | claude writes images last to first | `FAIL claude bytes` |
| `base64` | `check_images` skips `valid_base64` | `FAIL claude refused` |
| `count` | `IMAGE_COUNT_LIMIT :: 21` | `FAIL claude refused` |
| `cursor_no` | cursor answers `.Yes` and drops its own refusal | `FAIL cursor message` |
| `echo` | pi passes the chunk without `elide` | `FAIL pi echo` |
| `reserve` | codex does not reserve the outbox | `FAIL codex large` |

### `mise.toml`

Add `"verify:image-input"` to the end of `[tasks.test] depends`, and after `verify:custom-models`:

```toml
[tasks."verify:image-input"]
description = "Image input: the shared rule, exact delivery by every driver, refusals, echoes, large requests and mutation controls"
depends = ["build:raven"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
work="$RAVEN_RUN_DIR"
odin test agent -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/agent-tests"
odin test wire -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/wire-tests"
mkdir "$work/bin"
odin build tests/image_input/fixture -vet -out:"$work/fixture"
for name in claude codex cursor acp pi; do
  cp "$work/fixture" "$work/bin/$name"
done
modes=$(python3 -B scripts/check_modes.py modes)
for mode in $modes; do
  odin build tests/image_input/consumer -vet -o:"$mode" -out:"$work/consumer-$mode"
  mkdir "$work/run-$mode"
  python3 -I -c 'import subprocess,sys; subprocess.run(sys.argv[1:],timeout=300,check=True)' "$work/consumer-$mode" "$work/bin" "$work/run-$mode" all
done
python3 -B tests/image_input/mutations.py "$work/bin" "$work"
'''
```

The implemented task delegates to `tests/image_input/verify.py`. Independent unit tests and
fixture preparation run with up to three workers. Every child run has a 1,800-second process
limit. The consumer's third argument is `all`, `small` or `large`. Mutants run `small`; the
reserve mutation runs `large`; the unmutated control runs `all`.

## 11. Implementation instructions

After every edit run the provided type check. Never build optimized. Do not touch `vendor/`.

1. **agent.** Add `agent/images.odin` from the draft; replace the `Not_Base64` alias by a plain
   `[256]u8`. Add `images: Images_Proc` last in `Driver` (`agent/types.odin:185`).
2. **Preflight.** At the end of `validate_request` (`agent/session.odin:437`), after the nil test
   of the driver: if there are images and `d.images != nil`, call it. `.No` returns
   `{kind = .UnsupportedCapability, message = support.reason}`; otherwise return
   `check_images(input.images, support.limits, config.working_dir)`. Keep the present checks.
   A nil hook changes nothing.
3. Write `agent/images_test.odin`; run the agent tests.
4. **wire.** Add `wire/elide.odin` from the draft and its test.
5. **claude.** Apply `claude.diff` by hand: `validate_input` keeps refusing schema and effort,
   accepts a blank prompt with images and ends in `check_images`; `out_record` gets a last
   defaulted `images`; `build_request` first applies the present text check, then counts the whole
   record against `MAX_TURN_LIMIT`, then gets the buffer by the rule in section 6: reuse or store
   `h.request` only when `a` is the session's scratch. Add `scratch: mem.Allocator` and `request:
   []u8` to `Handle`, the latter with a `// lifetime:` comment naming the turn scratch arena as
   owner; set `scratch` in `open_session`; clear both in `close_session`. Change
   `claude/alloc_test.odin` as in section 10 in the same step.
   Add to `REQ_FIXED_BOUND` the total limit and `IMAGE_COUNT_LIMIT` times the longest image frame
   (127-byte type, comma included). `request_bytes` keeps signature and result. Check that the
   caller still wipes the returned slice after each attempt. Hook: `.Yes`, default limits.
6. **acp protocol.** Start from `acp-encode.diff`. Give `encode_request` a last parameter
   `images: []agent.Image_Input = nil`; it still returns `(string, bool)`. Replace `fmt.aprintf` by
   `strings.concatenate`, whose error is checked, for **every** kind. For `.Prompt`: marshal session
   and text blocks as now, list the parts, and join them in one exact allocation. Text blocks first
   (skip a blank one when there are images), then images. Keep the `prompt_size` limit for the text
   part. Add `image_block_bytes(images) -> int`, the exact bytes of the image blocks and their
   commas.
7. **acp stream.** Add to `Stream`: `image_bytes: int`, `elide: wire.Elide`, `eliding: bool`,
   `kept_bytes: int`. In `stream_write_request` the frame limit grows by `image_bytes` only for
   `prompt`; the stream limit always does, or replies and `session/cancel` after a large prompt
   would be refused. When eliding, both read checks (`acp/stream.odin:55` and `:118`) add
   `ECHO_LIMIT`, and `stream_read_frame` calls `elide_byte` for each byte, skips the ones not kept,
   counts the others, and fails with the present limit error if `kept_bytes` passes
   `stream_read_limit(s)` or `elide.dropped` passes `ECHO_LIMIT`.
8. **acp exchange.** Before `encode_request`, for `.Prompt` only and after `fit_handoff`: if
   `prompt_size(id, session, prompt_blocks) > FRAME_LIMIT`, return the present `.Protocol` error
   `cannot encode ACP request`. After it, `!ok` returns `{kind = .OutOfMemory}` for every kind. In
   the `.New` branch replace the `fmt.aprintf` copy of the session ID by `agent.dup_string` and
   return `OutOfMemory` if it fails; otherwise a prompt could go out with an empty session ID.
   Last defaulted parameter `images`. Set `image_bytes`; set `eliding` if there
   are images or `session != ""`. In the `.Initialize` branch compute
   `image_prompts(env.body, version)` (section 5) using the negotiated version, store the answer
   through `options.image_seen` if set, and return the refusal if there are images and it is false.
   Use `core:sync` atomics; if they reject the enum, go through `^u8`.
9. **acp driver.** In `validate` drop images from the common refusal and call `check_images` with
   the default limits. Pass `input.images` to `exchange`. Hook: `.No` with
   `ACP agent does not accept images` if the slot says so, `.Yes` if it says so, else `.Unknown`
   with `the ACP agent states image support when it starts`; always the default limits; nil options
   and nil slot give `.Unknown`.
10. **pi_rpc.** Last defaulted `images` on `command_size` and `encode_command`, used by `.Prompt`.
    Replace images in the refusal of `validate_input` by `check_images`. Add `command_limit: u64`
    to `Turn`, set in `prepare_turn_frames` to `COMMAND_LIMIT` plus the bytes of the `images`
    member, and use it at `pi_rpc/driver.odin:206`, `:258`, `:275` and `:671`. With images, pass
    each read chunk through `elide` before `feed` and test `dropped`. Hook: `.Yes`, defaults.
11. **cursor.** Split the refusal as in section 5. Hook: `.No` with the same constant.
12. **codex.** Delete `valid_mime` and `valid_base64`; `validate_turn` calls `check_images` with
    the driver's limits and keeps its frame rule. Before `build_turn_start` with images, reserve
    once: exact data lengths, six times the text, schema, 256 per image plus six times each path,
    and 8192, capped at `frame_bytes` plus 4096. Compact only if `out_off >= OUTBOX_COMPACT` **and**
    `out_off >= outbox.n - out_off`: every move is then paid for by at least as many written
    bytes; correct the comment on the buffer bound (at most twice the unsent rest plus 64 KiB).
    Elide `url` before `feed` for a turn with images. Hook: resolved `frame_bytes` for each and
    total, `path_ok = process.path_confined`; if the options are nil or invalid use the default
    frame limit and let `open` report them.
13. **httpturn.** Delete `mime_valid` and `base64_valid`; `decisions.odin:402` uses
    `agent.valid_base64`. One proc gives the limits per vendor (section 5) and serves both the
    hook and `requests.odin`. With images, reserve the body once: data, 256 per image, six times
    prompt and system prompt, and 8192, capped at the request limit; a failure sets `oom`. For nil
    options answer `.Unknown`.
14. Update the existing tests named in section 10. Delete no tracked file.
15. Add `tests/image_input/{fixture,consumer}/main.odin` and `mutations.py`, modeled on
    `tests/custom_models`, with the labels of section 10; then the task.
16. **Documents.** README: correct the ACP paragraph and add "Images" (the query, the table of
    section 5, a six-line example, the breaks of section 7). ODIN-PACKAGES.md: the new files.
    `agent/design.md` (hook and preflight), `claude/design.md:101`, `cursor/design.md:30`,
    `codex/design.md:53`, `httpturn/design.md:74-83`. The access-level table does not change.
17. Run the memory and thread safety check against the base; repair or explain each finding.
18. Run `verify:image-input` and every task the gate runs (`verify:claude`, `test:acp`,
    `test:pi-rpc`, `test:codex`, `verify:codex`, `test:cursor`, `test:httpturn`, `test:agent`,
    `verify:turn`, `verify:full-access`, `verify:custom-models`, `test:consumer`,
    `verify:packages`), then `mise run test`. Add the measured figures to section 9 and report
    every check that did not run or failed.

If time runs short, steps 1 to 11 with their tests come first; 12 and 13 may not be left half done:
removing a private rule and using the shared one belong together.

## 12. Deliberately left open

* No probe of an ACP agent before the first turn; that would start a process.
* The content is not compared with the MIME type, and pictures are not resized.
* Cursor's hidden option and the ACP client file system are not used.
* Codex's 32 MiB frame limit stays, so eight pictures of 5 MB do not fit.
* Lower limits of some providers behind an agent (for example 5 MB per image) and limits on
  dimensions are the provider's to report.
* An ACP agent that echoes more than the 8 MiB input buffer while the prompt is still being written
  fails with the present limit error.
* Bukko's own changes (it strips images per vendor today) are a later slice.

**Gekko gaps:** none; this slice has no drawing or platform code. Emaki and Bukko should drop their
own MIME, base64 and per-vendor image rules in favour of `image_support` once this lands; those
repositories were not examined here.

## 13. Unverified, live turns only

* That each vendor's model really sees the pictures, and in this order.
* Whether Claude Code's documented 10 MB limit on piped input also applies to `stream-json`. If it
  does, larger requests fail at the vendor although they are inside our limits.
* What an agent does when the chosen model has no vision: refuse, or silently drop the picture.
* What Kiro, Muse and Antigravity announce, and each ACP agent's own size limit.
* Whether an ACP agent echoes pictures during a prompt, and whether Codex and Pi echo exactly as
  their sources and documents suggest.
