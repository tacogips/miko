# Typed HTTP operations for host applications

Design for review against Miko `aba971423e23d4a69f88638491c5846391d8acf9`.
The wire references are the pinned a5e62e1 System One and extraction Rust
modules and their two wire suites. The host work in progress illustrates a
consumer. Its narrower text subset, credential handling and routing stay outside Miko.

## Failure reproduction

In the offline consumer, start with `decide_once` in
`tests/httpturn/consumer/main.odin`. Give its fake send the extraction
response below and keep the approved OpenRouter base. The only typed call
available, `decide`, takes questions, appends `/alpha/decisions` and cannot
express fields or return scalar spans. Even a matching key cannot turn a
text answer into a decision. Change the provider to `typesafe` and base to
`https://api.typesafe.ai/v1`. Admission rejects it as InvalidConfig before
send. There is no TypeSafe agent vendor or System One result with optional
usage. Confirm by typechecking an importing consumer calling the two proposed
procedures against the base revision. Both names are absent. These are
source-derived reproduction steps, with no live request or claimed test run.

A second problem with simply adding paths is visible in `grant_valid`.
Legacy Grant has no operation field. The consumer sets Options.operation
after constructing the grant. A new OpenRouter path selected by that flag
alone would implicitly authorize extraction on existing accounts.

### Implementation review regression

At `5009d44fc042f11381ca23406806574d63c1a82b` the reviewer ran
`python3 -B tests/custom_models/check_names.py .` and reported exit 1.
The production scanner flags both the header comment at typed_post.odin:32
and the proposed provider literal at line 69. It scans comments as well as
strings. Preserve the scanner, its mutation controls and the full test gate.

Use `systemone` as the exact host grant identifier for the direct service.
This local identifier is independent of the vendor's DNS name, HTTP header
and model. Replace the provisional grant spelling in typed_post.odin,
typed_http_test.odin, tests/typed/main.odin (all under httpturn) and the
README grant table. Describe image_header in production comments as the
System One image opt-in and keep the exact header spelling in the README
and this document. No changes to the host's wire contract, existing model
fixtures, legacy identifiers, validation, settlement or ownership rules.

## Boundary and authority invariant

Keep one httpturn package with only agent and wire as project dependencies.
Use public operation-specific entry points and private codecs in separate
Odin files. Leave the frozen agent protocol, existing Options, Grant, Request,
Transport, driver, decide, free_decision and all existing diagnostics intact.

Use a separate Typed_Grant with a required closed operation tag (zero invalid),
provider, exact base, Destination, context and revocation probe. Typed_Options
holds that grant, Typed_Transport, Clock, absolute deadline_ms and Limits.
The entry point fixes the expected operation independently of the grant.
Require the complete matching row before constructing a target.

| Entry | Grant operation | Provider | Entire base path | Appended path |
| --- | --- | --- | --- | --- |
| system_one | SystemOne | systemone | /v1 | /systemone |
| extract | Extractions | openrouter | /api | /alpha/extractions |

Require classify_base to match the explicit nonzero class and compare the
entire parsed path, including case. Preserve public HTTPS and explicitly
granted loopback rules. Reject extra prefixes, suffixes, trailing slash,
userinfo, query, fragment and traversal. Never derive authority from a model,
request field or URL suffix. No arbitrary paths, codecs, headers or callbacks
for choosing a route. Neither new operation takes a legacy grant. Neither
legacy entry takes a typed grant. Swapping typed grants fails before send.
The existing Turn and Decisions callers still supply their original operation
in Options. Their historical untagged grant cannot prove a distinction between
those two legacy uses. Do not extend that authority to either new operation.
The host owns grant issuance and must keep the binding immutable through return.

Typed_Transport keeps the synchronous send(ctx, request, control, receiver)
-> Send_Result shape. Typed_Request carries operation, provider, destination,
base, generated target, application/json media type, borrowed body and a
boolean for the System One image header. POST is fixed. This avoids assigning
an unrelated agent.Vendor to TypeSafe. The host sets
`typesafe-danger-zone-images: true` exactly when indicated, verifies the
destination again at connect, binds authorization out of band and forbids
redirects and fallback. No network, credentials, environment, process,
filesystem, Noko dependency or implicit route in the library.

## Public values and use

Both procedures take a pointer to Typed_Options, a borrowed request by value,
agent.Cancel and mem.Allocator. Return the operation's owned result plus
Decisions_Error. A System_One_Request contains model, state JSON text,
[]Question and []Asset. Use the existing typed question and base64 asset
representations. System_One_Result contains the returned model, []Answer,
has_usage and token counts. An Extraction_Request contains model, plain UTF-8
state, explicit Model_Family and []Extraction_Field. Each field has a key,
Text or List kind, optional instructions JSON and an items enum (Unset, Text,
Number, Date). Extraction_Result holds optional id, returned model,
Decision_Usage and []Extraction_Answer. Each keyed answer distinguishes Text,
List and Refusal. Preserve presence of values, empty lists, empty strings and
optional spans per item. Expose unsigned start and exclusive end. Return
answers in request order even when wire maps are sorted.

Example inside an importing host with separately granted options, cancel and
allocator a. Each result has one owner. Check the error before using answers.

```odin
qs := []ht.Question{{key = "ok", kind = .Noul, instructions = `"Ready?"`}}
d, de := ht.system_one(&system_options, ht.System_One_Request{
    model = "m", state = `"ready"`, questions = qs,
}, cancel, a)
defer ht.free_system_one(&d, a)
if de.kind == .None {
    consume_probability(d.answers[0].value)
}

fields := []ht.Extraction_Field{{key = "place", kind = .Text}}
x, xe := ht.extract(&extraction_options, ht.Extraction_Request{
    model = "other/model", family = .Other, state = "a東京", fields = fields,
}, cancel, a)
defer ht.free_extraction(&x, a)
if xe.kind == .None && x.answers[0].has_value {
    consume_text(x.answers[0].value)
}
```

## Shared settlement and ownership

Factor the private bounded POST preparation, admission, control, receiver,
conclude and error mapping from decide and Run. Keep typed transport dispatch
separate from legacy Request construction. Share the checked JSON writer,
key ordering, distribution checks, Router model matching, counts and output
cleanup where semantics agree. No change to the settlement transition,
Lean theorem, Quint model, replay or gates. They cover settlement under
supplied events. Native tests must establish routing, parsing and ownership.

* Require send, clock, nonzero deadline and revocation probe. Validate model
  via agent.valid_model and nonblank check. Validate UTF-8, strict unique JSON
  keys including escaped equivalents, complete input and nesting at most 64
  including envelopes. Check sums, products, conversions and remaining space
  before allocation or growth. Cap encoded body at 32 MiB and cumulative
  response at 8 MiB. Apply smaller host limits, zero selects the maximum.
* Poll before dispatch, at head and chunks, on clean EOF and after validation
  before publishing. The host polls Control before writes and during waits.
  Equality expires. One admitted send at most, serial inline callbacks,
  exactly one accepted head before bytes, one complete object at clean EOF,
  live authority through settlement. System One accepts 2xx with valid body
  per mod.rs. Extraction requires 200 as for decide. No SSE, retries or
  replay. Latch first failure and stop delivery on false.
* Preserve numeric status, fault and unknown_outcome independently, including
  cancellation. Verified prewrite failure is known. Nonclean loss after a
  possible write or head is uncertain. Keep retryable false. Use existing
  InvalidRequest, Status, Protocol, Transport, Cancelled and OutOfMemory
  distinctions. Never expose payloads, URLs or host error strings.
* Caller owns inputs and callback contexts until return. Request, Control
  and Receiver expire on send return, chunks on callback return. Use private
  wipe arenas for validation, encoded bytes, buffered parsing and indices.
  Check every allocation. Build a local result using the supplied allocator,
  deep-copy all retained strings, nested slices and JSON, release partial
  construction on every failure including late stop. Move once after success.
  Extraction Refused returns the complete validated owned result as in decide,
  with refusal keys identifiable by kind. Every other error returns zero.
  Pointer-based free procedures release exact storage with the same allocator
  and clear the value. No borrowed scratch, lost capacity or double ownership.

## System One codec and fixed tests

Use nonblank unique question and asset IDs. State and every instruction must
be a nonblank string, nonempty array or nonempty object. Reject mixed
question members. Noul permits absent criteria or both true and false with
content. Choice requires 2–255 unique nonblank labels with content or JSON
null. Score requires 2–10 ordered criteria with content. Box requires an
asset. Accept only nonempty canonical standard base64 with png, jpg or jpeg.
Require each asset to be referenced by exact ID in structured input, including
the pinned state photo value. Validate explicit image_url parts recursively
as exactly {"type":"image_url","image_url":{"url":"ID"}} resolving locally.
Reject dangling or malformed image parts even when another reference resolves.
Free prose containing an ID as a substring cannot establish a reference.
Always emit assets, empty as {}, and sort all object keys recursively.

Capture exactly one POST to `https://api.typesafe.ai/v1/systemone` with
image flag true for reversed input question and choice key order. Compare
the following literal bytes without a final newline. Reply with the second
object at 200.

```json
{"assets":{"pic":{"data_base64":"AQID","format":"png","type":"image"}},"model":"jev-latest","questions":{"b":{"instructions":"Find","type":"box"},"c":{"criteria":{"a":"A","b":null},"instructions":"Pick","type":"choice"},"n":{"criteria":{"false":"No","true":"Yes"},"instructions":"OK?","type":"noul"},"s":{"criteria":["low","high"],"instructions":"Rate","type":"score"}},"state":{"photo":"pic","text":"fixture"}}
```

```json
{"model":"jev-test","answers":{"c":{"type":"choice","choice":"a","confidence":0.6,"probabilities":{"a":0.7,"b":0.3}},"s":{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","1":"high"},"probabilities":{"0":0.6,"1":0.4}},"n":{"type":"noul","noul":0.8},"b":{"type":"box","box":{"top":0.1,"bottom":0.8,"left":0.2,"right":0.9},"confidence":0.9}},"usage":{"input_tokens":10,"output_tokens":5}}
```

Assert every decoded member, including returned nonblank resolved model,
legend, maps and usage. Repeat with 201 and absent or null usage, then
explicit zero counts. For the text-only example require flag false and
`{"assets":{},"model":"m","questions":{"ok":{"instructions":"Ready?","type":"noul"}},"state":"ready"}`.
Test jpg, jpeg and exact nested image references.

* Zero sends for blank IDs, duplicate IDs or labels, empty content, boolean
  state, absent instructions, one-sided noul, box without asset, invalid
  format, empty or bad padding, unused asset, remote URL, missing ID or
  malformed nested reference. Exercise choice counts 1/2/255/256 and score
  1/2/10/11, admitting only the middle two in each set.
* Reject blank model, missing or extra answer, swapped type, refusal,
  missing required confidence, choice outside criteria, missing or additional
  probability keys, nonfinite or out-of-unit values, and distributions with
  absolute sum error above 0.005*n + 0.000001. For two entries accept
  0.5+0.49 and reject 0.5+0.48. Score must be finite in [0,n-1].
  Reject -0.1 and 1.1 for two criteria, absent legend, index "01" replacing
  "1", wrong criterion at a canonical index, duplicate legend or probability
  keys. Require finite unit box coordinates with top < bottom and left < right.
  Test equality, reversal and 1.01. Validate optional usage as a pair of u64s.

## Extraction codec and fixed tests

Require nonblank plain state and 1–128 unique keys matching
`[A-Za-z0-9_-]{1,64}`. Only List has required items. Explicit Perplexity
permits text items only. Never inspect model prefixes to select a family.
Use the Rust struct order below, sorted field keys and recursively sorted
instruction objects. Supply place first and reverse nested instruction keys.
Capture exactly one POST to `https://openrouter.ai/api/alpha/extractions`
with no image header and these exact bytes. Reply at 200.

```json
{"model":"other/model","state":"a東京😀!abcdef","fields":{"items":{"type":"list","items":"text","instructions":{"a":[{"b":3,"y":2}],"z":1}},"place":{"type":"text"}}}
```

```json
{"id":"r","model":"other/model","answers":{"place":{"type":"text","value":"東京","span":[1,3]},"items":{"type":"list","value":["😀","x"],"spans":[[3,4],null]}},"usage":{"input_tokens":10,"output_tokens":0,"cost":0,"is_byok":false}}
```

Assert exact returned values, spans, null location, id and presence of zero
and false. Use one checked scalar-to-byte boundary table including terminal
offset. Require two unsigned integers with start <= end <= scalar count.
Compare each located value byte-for-byte with that original UTF-8 slice.
Never normalize text. Explicit null item locations permit unlocated strings.

* Accept list alias values alone, empty list with [], empty text at [0,0],
  explicit null value with absent/null location, absent id, dated and latest
  aliases per model_matches. Test Number and Date lists as strings for Other,
  text for Perplexity, and a mixed valid refusal as Refused. Reject a malformed
  sibling even with refusal. Exercise 1/64-byte keys and 1/128 fields.
* Zero sends for 0/129 fields, empty, spaced, duplicate or 65-byte keys,
  invalid UTF-8, blank state, unknown family/kind/items, items on Text,
  missing items on List, Number or Date under Perplexity, duplicate or
  incomplete instructions. Hold model constant while changing family.
* Reject 201, unrelated model, invalid id type, missing usage, negative,
  fractional or overflowing counts, nonboolean is_byok, negative or overflowing
  cost. Require exact answer keys and corresponding kinds or refusal. Reject
  missing value, both aliases, nonstring items, absent or unequal spans,
  orphan spans, null span for present text, [1,7] for 東京, [3,5] for 😀,
  [3,1], [0,12], [-1,1], [1.5,3], [1], [1,3,4], and 大阪 at [1,3].
  Repeat source mismatch on a list item and composed é against decomposed
  e plus U+0301.

## Cross-operation acceptance

Run both fixtures through public APIs with a deterministic synthetic host.
Keep package tests in httpturn/*_test.odin and an importing example under
httpturn/tests. Use independent literal expectations. Preserve the existing
isolated consumer and all chat, image, Decisions, proof and replay checks.

1. Assert zero sends for swapped grants, zero/unknown tags, provider mismatch,
   /api versus /v1, /x/api, /v1/, query, fragment, class mismatch, public
   HTTP, missing callback, zero deadline, cancellation, revocation and
   now == deadline. Typecheck negative consumers passing legacy grants to
   typed options and vice versa. Require a grant type mismatch. Accept
   explicitly granted http://127.0.0.1:8080 with each exact base path.
2. Deliver whole, one byte at a time and every two-chunk split with overwritten
   chunk storage. Test escaping quote, backslash, LF and multibyte input.
   Reject missing/repeated head, bytes first, empty body, truncated object,
   invalid UTF-8, trailing object, duplicate escaped keys at every map level,
   error envelope and 302/429/500. Assert numeric status and no redirect.
3. Test encoded request and cumulative response at cap and cap+1 using
   ASCII state padding and trailing JSON whitespace respectively. Repeat
   with host limits equal to fixture length and one less. Test depth 64/65.
   Count zero sends for invalid requests and one for invalid responses.
4. Trigger cancellation, expiry and revocation at head, mid-body, after
   complete bytes before EOF and after decode. Inject failure before write,
   after possible write and after head. Assert first fault, uncertainty,
   no published partial result and no second send. Verify retained results
   after overwriting input and resetting scratch. Fail each allocation in
   turn through success and refusal, check cleanup and free cleared results
   again with bad-memory failures enabled.
5. With the System One fixture, assert provider `systemone` on the captured
   request, operation SystemOne, unchanged target, bytes and image flag.
   Change only the grant provider to each of `typesafe`, `SystemOne`,
   `openrouter` and the empty string. Require InvalidRequest/InvalidConfig
   and zero sends for each. Reject `systemone` on Extractions the same way.
   Keep the positive extraction provider `openrouter`. Require
   `python3 -B tests/custom_models/check_names.py .` to exit 0 with zero
   findings on the revised implementation.
6. Verification on the sealed SHA runs `mise run verify:packages test:httpturn`.
   Record final exit status and complete log path under .raven for each run.
   The coordinator owns full `mise run test`. No optimized builds or workflow
   changes in this slice. This design records expectations only.
