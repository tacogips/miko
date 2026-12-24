# Miko custom models: one rule for a model string, no model name in the code

Base: `2e7a5df` on `integration/miko-custom-models`. Status: implemented; section 15 records
what was run and what remains open. Sections 2 and 14 describe the base and the design draft.

* **[run]** checked offline while writing this design. A draft of every production edit was
  compiled in a scratch copy; it is `draft.diff` in the shared notes directory, applies cleanly
  to the base, and is a starting point, not a substitute for the list in section 11.
* **[remembered]** known about a vendor program but not checked here. The rule chosen is
  harmless if it is wrong.

`AGENTS.md` names odin-coding, raven-lean and raven-quint; only `odin-package-design` is in this
checkout. The Rust sources are not in this repository's history except for `tests/reference.rs`
(vendor table), so the current Odin code and its design files are the reference.

## 1. Decision and scope

The user decided on 2026-12-24 that every agent accepts any custom model string and that no
model name is hardcoded. The rule, owned by `agent.valid_model`:

> 1 to **256** bytes, each 0x21 to 0x7e, the first not `-`. Passed byte for byte.

An empty model still means "no model": the argument or JSON field is omitted.

**Why 256 and not 128.** Lengths measured **[run]**:

| Identifier | Bytes |
|---|---|
| `arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0` | 101 |
| the same in GovCloud (`aws-us-gov`, `us-gov-west-1`, `us-gov.`) with `[1m]` | 120 |
| GovCloud SageMaker endpoint ARN with a 63-byte endpoint name | 124 |
| Vertex resource path, 30-byte project, `northamerica-northeast1`, `@20250929[1m]` | **132** |

A real identifier can exceed 128. Cursor, Pi and HTTP already accept 256, so 128 would also be a
regression there. 256 is a fixed ceiling, not a provider's formal maximum.

## 2. Verified current gap

| Driver | Where | Today | Refused real identifiers |
|---|---|---|---|
| claude | `claude/options.odin:104`, `claude/request.odin:30` | alphanumeric first, `._:-`, 128 | `[1m]`, ARN (`/`), `@`, `vendor/name` |
| codex | `codex/options.odin:136` | the same, literal 128 | the same |
| cursor | `cursor/options.odin:38` `name_ok`, used at 108 and 137 | `._-`, 256; shared with session IDs | the same, and `:` |
| pi_rpc | `pi_rpc/options.odin:56` | exactly one slash, `-_.:`, 256 | `a/b/c`, `[1m]`, `@` |
| httpturn Gemini | `httpturn/requests.odin:81`, 187 | `._-`, 128, unencoded | everything with `:`, `/`, `@`, `[` |
| httpturn others | `httpturn/requests.odin:184` | any nonblank UTF-8, 256 | none; accepts spaces and controls |
| acp | `acp/options.odin:104`, 110 | any NUL-free UTF-8, 4096 | none; accepts spaces, controls, `-x` |

Model names recognised by production code:

* `cursor/options.odin:188` (`composer-`) and `:205` (`gpt-5.5`), inside `resolve_effort`.
* `httpturn/decisions.odin:20-29` `model_family` (`perplexity/`, `~perplexity/`,
  `typesafe/jev-`). **Not in the brief.** It decides whether a request is refused
  (`:145`, `:248`, `:379`), so it breaks the user's rule and is in scope.
* Sentinels, which are profile names: `acp/options.odin:84` (`opencode`, `muse`) and
  `pi_rpc/options.odin:95` (`pi`).

Corrections to the brief:

* **Codex receives no `-c` override.** Its argument vector is `[exe, "app-server"]`
  (`codex/options.odin`, `h.argv`); the model travels only as JSON in `thread/start` and
  `turn/start`. There is no TOML encoder to prove, and none is added. A test pins the vector.
* No Lean or Quint artifact models the restricted rule (section 7).
* The only two places where a model reaches a second syntax are Gemini's URL path and
  OpenCode's configuration text.

## 3. User journey

1. A person types `arn:aws:bedrock:...:inference-profile/...[1m]` in Noko and picks an agent.
2. Noko sets `Session_Config.model` or `Turn_Input.model_override`, plus the grant where the
   driver needs one (`acp.Options.model_grant`, `pi_rpc.Options.allowed_models`).
3. The vendor program or server receives exactly those bytes.
4. A string outside the rule fails with a static error before any process, private directory or
   request exists.
5. For Cursor, whose effort is part of the model name, Noko states how the chosen model spells
   an effort, or that the name must not be touched.

## 4. Invariants

1. **One rule.** Every driver admits a nonempty model through `agent.valid_model`. Agent names,
   session IDs and tool names keep their present rules.
2. **Byte for byte.** What the peer decodes (argv entry, JSON string, percent-decoded path
   segment) equals the caller's string. The one exception is a Cursor effort (section 6).
3. **Refused early.** An invalid model starts no process and sends no request.
4. **Absent stays absent.** `""` produces no `--model`, no `"model"` key, no `set_model`.
5. **No name.** Production code compares no model with a literal, apart from the reviewed list
   in `check_names.py`.
6. **Exact accounting.** Every size check counts the bytes really written, and Claude's
   preflight reserves the longest permitted model.
7. **Grants unchanged.** The rule never widens a grant: ACP and Pi still need an exact match.

## 5. Public API and package boundaries

New file `agent/model.odin`. `agent` is the contract package every driver already imports, and
`httpturn` must not import `process`, so `process.restricted_arg` is not the place. No import
edge is added.

```odin
MODEL_LIMIT :: 256
valid_model :: proc(s: string) -> bool // false for ""
```

| Change | Compatibility |
|---|---|
| `cursor.Effort_Form :: enum u8 { Suffix, Long_Suffix, Exact }`; `cursor.Options.effort_form` as the **last** field | compiles; zero value is `.Suffix` |
| `acp.Options.literal_model: bool` as the **last** field | compiles; false keeps the sentinels |
| `acp.default_model(v, model, literal := false)` | compiles |
| `httpturn.Decisions_Request.family: Model_Family` as the **last** field | compiles; zero value is `.Other` |
| `pi_rpc.MODEL_LIMIT`, `httpturn.MODEL_LIMIT`, `claude.MODEL_MAX_BYTES` become aliases of `agent.MODEL_LIMIT` | compiles |
| `httpturn.model_family` and the unused `httpturn.SEGMENT_LIMIT` are removed | no use outside `httpturn` in this repository; an external caller of either would stop compiling |

**ACP default.** The explicit absent value already exists: `""`. Dropping the sentinels would
change callers that pass `"opencode"` (our own consumer does), so the caller opts out instead:
with `literal_model` only `""` is the default, and `opencode` or `muse` is an ordinary model that
needs its `model_grant`. Antigravity is unaffected: it has no default.

**Pi's `"pi"`** stays. It contains no slash, so it can never be a selectable model there.

**Ownership.** `valid_model` allocates nothing and borrows its argument. `gemini_target` and
`acp.config_string` each make one exactly sized allocation in the allocator the code they replace
used, with the same lifetime; a failure returns `OutOfMemory` and leaves nothing behind.

## 6. Per-driver behaviour

**claude.** `valid_model` keeps its name and calls `agent.valid_model`. Its preflight reserves
`MODEL_MAX_BYTES`, now 256. *Named break:* with no effort, a session whose argv and environment
came within 128 bytes of the 128 KiB budget is now refused at open. That keeps the promise that a
later override always fits.

**codex.** The same delegation. `wb_put_json` already escapes quotes and backslashes.

**cursor.** Models use `agent.valid_model`; `name_ok` stays for session IDs, including the one read
in `frames.odin:174`. `resolve_effort` loses both name tests and takes the form:

* `.Unset` effort, form `.Exact`, or a model outside `name_ok` (`[1m]`, ARN, `vendor/name:free`):
  unchanged. Such a name is not Cursor suffix syntax, so an effort is ignored, as it already is
  for a name without a hyphen.
* `.Suffix`: today's ordinary algorithm.
* `.Long_Suffix`: today's `gpt-5.5` algorithm (`extra-high`, and Medium always written).

A resolved name longer than 256 bytes is still refused, never clipped. An `effort_form` above
`.Exact` is `InvalidParams` in `validate_options`.

*Named break, only when an effort is set:* `composer-*` callers must state `.Exact`, and
`gpt-5.5*` callers must state `.Long_Suffix` to get `extra-high` and an explicit `medium`. All
other callers see no change. **[run]** With those forms stated, all 29 existing vectors pass
on the draft; with none stated, only the composer and gpt-5.5 rows differ.
Under `.Suffix` a custom name that happens to end in `-low`, `-max` and so on is still rewritten
when the caller also sets an effort. A host that offers free-text models should state `.Exact`.

**pi_rpc.** `model_syntax`: the shared rule, then split at the **first** slash; both sides nonempty.
`v/m/x` and `v//m` become valid. The grant stays exact, and an ungranted or malformed model stays
`UnsupportedCapability`; one over 256 bytes stays `InvalidParams`. The provider stays OpenRouter, whose identifiers are `vendor/name`.

**httpturn turns.** All five vendors use the shared rule for a nonblank model; a blank one keeps
today's behaviour (required, except CursorApi, which omits it). *Named break:* OpenAi, Anthropic,
OpenRouter and CursorApi no longer accept spaces, controls or non-ASCII. Gemini refuses `.` and
`..`, then writes the model as one path segment: RFC 3986 unreserved bytes stay, every other byte
becomes `%XX` in upper case. A caller's `%2f` therefore becomes `%252f` and cannot add a segment.

**httpturn decisions.** `req.family` replaces `model_family(req.model)`. `.Perplexity` refuses image
references and box questions. `.TypeSafeJev` and `.Other` refuse neither. *Named break:* a caller
who states nothing loses the local refusal, and the provider judges the request. Every request
accepted today is still accepted, except one whose model breaks the shared rule
(`InvalidConfig`); a blank model stays `MissingRequired`.

**acp.** The shared rule applies after the grant checks, so an ungranted or blank model keeps its
present `UnsupportedCapability`. `launch` and `exchange` pass `literal_model` to `default_model`.
For OpenCode the model is written into `OPENCODE_CONFIG_CONTENT`. OpenCode replaces `{env:NAME}`
and `{file:PATH}` in raw configuration text before parsing it **[remembered]**, so a model
containing `{file:...}` could read a file. `config_string` writes `{` as `\u007b`: the same JSON
value, with nothing to substitute.

**Failure paths.** Invalid model: `InvalidParams`, except Pi and an ungranted ACP model, as above.
All messages stay static and never contain the model.

## 7. Lean and Quint

Nothing new. The rule is a finite check per byte and is tested over all 256 byte values in first
and later position; the encoders are tested over every accepted byte. No state machine changes.
`Claude.lean` proves its argument layout for every model length, so raising the constant needs no
edit. The `128` at `Claude.lean:473` is an unrelated frame cap. All existing proofs, models and
replays must pass unmodified; if one needs a change, stop, because state behaviour has changed.

## 8. Files

**Add:** `agent/model.odin`, `agent/model_test.odin`, `tests/custom_models/check_names.py`,
`tests/custom_models/mutations.py`, `tests/custom_models/fixture/main.odin`,
`tests/custom_models/consumer/main.odin`.

**Change, production:** `claude/options.odin`, `claude/request.odin`, `codex/options.odin`,
`cursor/public.odin`, `cursor/options.odin`, `cursor/driver.odin`, `pi_rpc/options.odin`,
`httpturn/requests.odin`, `httpturn/decisions.odin`, `httpturn/decisions_types.odin`,
`acp/options.odin`, `acp/launch.odin`, `acp/exchange.odin`.

**Change, tests whose expectation the decision changes** (no others):

| File | Change |
|---|---|
| `claude/options_test.odin:41` | `.a` and `a/b` move to accepted; limit 256 accepted, 257 refused; `-a`, space, NUL, `é` stay refused |
| `cursor/options_test.odin:29` | a `form` column: `.Exact` for `composer-*`, `.Long_Suffix` for `gpt-5.5` and `gpt-5.5-*`; the wanted strings do not change |
| `cursor/options_test.odin` "model colon" | becomes "model DEL" (`a\x7fb`) |
| `tests/cursor/consumer/main.odin:360` | that case states `.Long_Suffix` in its options |
| `pi_rpc/boundary_test.odin:59` | `v/m/x`, `v/m;rm`, `v//m` move to accepted |
| `httpturn/vendors_test.odin:322` | refused: `.`, `..`, `a b`, `-x`, `é`; `a/b`, `a?b`, `m:x`, `a%2fb` move to exact targets |
| `httpturn/decisions_test.odin:105,125,130,415` | rows set `family = .Perplexity`; the four `model_family` lines go |
| `tests/httpturn/consumer/main.odin:554` | `decide_once` takes a `family`; this case states `.Perplexity` |

**Change, docs:** `README.md:196`, `claude/design.md:43,97,232`, `cursor/design.md:48,60-75`,
`httpturn/design.md:70,81,113-122`, `process/design.md:67`, `ODIN-PACKAGES.md` (the rule lives in
`agent`), `mise.toml`.

## 9. Acceptance tests

Expected values are literals in the tests, never production constants or encoders.

### 9.1 The rule (`agent/model_test.odin`)

* Every byte 0 to 255 as `b` and as `a` + `b`: accepted exactly for 0x21 to 0x7e, except a leading
  `-`. Literal counts: **93** accepted in first position and **94** in second.
* Lengths 0, 1, 256 and 257: refused, accepted, accepted, refused.
* The four identifiers of section 1, `x[1m]`, `name@20250929` and `vendor/name:free`: accepted.

### 9.2 The consumer

Public API only, against one offline fixture named `claude`, `codex`, `cursor`, `acp` and `pi`. The
fixture records length-prefixed argv, its environment and stdin in its working directory, as
`tests/full_access/fixture` does, and also answers `set_model` for ACP (reply 2 carries
`"models":{}`; ids 3 and 4) and for Pi. HTTP uses a fake `transport.send` that captures the target
and body. The first failure prints `FAIL <label>` and exits 1.

`ALL` is the 94 bytes 0x21 to 0x7e in order. It starts with `!` and contains a slash, so every
driver accepts it. Its JSON string, computed with Python **[run]**:

```
"!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
```

and its path segment, from `urllib.parse.quote(ALL, safe='')` **[run]**:

```
%21%22%23%24%25%26%27%28%29%2A%2B%2C-.%2F0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~
```

| Label | Check |
|---|---|
| `<driver> model` | for `ALL`, the 101-byte ARN, `vendor/name-9:free`, `vendor/name@20250929[1m]`: the exact argv entry and/or JSON field. claude: `--model` pair. codex: `"model":` in `thread/start` and, for an override, in `turn/start`; argv is exactly `app-server`. cursor: `--model` pair. acp: `set_model` for CursorAcp, `acp --model X` for Muse. pi: `--model` and `modelId` |
| `opencode config` | exact `OPENCODE_CONFIG_CONTENT` for `v/a"b\c{file:/x}[1m]`: both fields hold `"v/a\"b\\c\u007bfile:/x}[1m]"` |
| `<driver> limit` | 256 bytes arrive whole; 257 are refused |
| `<driver> refused` | `-x/y`, `a/b c`, `a/b` + DEL, `a/é`, `a/b` + TAB, configured and granted: an error of the kind in section 6, and the fixture never started |
| `<driver> absent` | `""`: no `--model`, no `"model"`, no `set_model` |
| `claude override`, `codex override`, `cursor override` | the override wins, byte for byte |
| `cursor effort` | `.High` with `.Exact`: `team-low` unchanged; with `.Suffix`: `team-x` gives `team-x-high`, and `v/team-x[1m]` is unchanged; `.XHigh` with `.Long_Suffix`: `team-x-extra-high` |
| `cursor session` | session ID `a/b` is still refused |
| `acp literal` | OpenCode, model `opencode`: default without the flag; with it and no grant refused; with it and the grant, present in the configuration. The same for `muse` in argv |
| `kiro agent` | `--agent a/b` is still refused |
| `gemini target` | the literal segment above; `a%2fb` gives `a%252fb`; `.` and `..` send nothing |
| `<http vendor> body` | exact `"model":` field for `ALL` |
| `decisions family` | a box question with an arbitrary model and no family is sent once; with `.Perplexity` it is refused with zero sends |

In `claude/options_test.odin` and `cursor/options_test.odin` also check that a 256-byte model adds
exactly **281** bytes over no model: 7+1 for `--model`, 256+1 for the value, 2x8 for pointers. For
Claude, also that open accepts the largest environment that leaves room for that model and refuses
one byte more.

### 9.3 Mutation controls

`tests/custom_models/mutations.py FIXTURE_DIR WORK` follows `tests/full_access/mutations.py`: an
unmutated copy must pass; each anchor must occur exactly once; the build must succeed, the run end
within 60 seconds with exit 1, and the first `FAIL` line must be the label. A build failure or a
timeout is not a detected mutation.

| Mutation | Required label |
|---|---|
| `agent/model.odin`: `> 0x7e` to `>= 0x7e` | `claude model` |
| `agent/model.odin`: `MODEL_LIMIT :: 256` to `128` | `claude limit` |
| `agent/model.odin`: drop the leading-`-` test | `claude refused` |
| `codex/wire.odin`: `"` written unescaped | `codex model` |
| `acp/launch.odin`: `{` written literally (size changed too) | `opencode config` |
| `httpturn/requests.odin`: `/` counted as unreserved | `gemini target` |
| `cursor/options.odin`: `form == .Exact` replaced by `false` | `cursor effort` |

The consumer must run its cases in the order claude, codex, cursor, acp, pi, http and, within a
driver, in the order of the table above, so that these labels are the first to fail.

Three more controls run `check_names.py` on a mutated copy, and each must exit 1 with the finding:

* insert `has_prefix(model, "composer-")` in `cursor/options.odin`: `MATCH cursor/options.odin`;
* insert a comparison of `model` with the invented literal `"zzz-1"`: `MATCH`. This shows that the
  check does not depend on a list of known names;
* insert a string constant `"gpt-x"` in `agent/model.odin`: `NAME agent/model.odin`.

### 9.4 The name check

`tests/custom_models/check_names.py ROOT` is written and tried; copy it from the notes directory.
**[run]** It scans 61 production files and reports 10 findings at the base, exactly the lines in
section 2, and 62 files with 0 findings on the draft. It reports:

* `NAME`: a comment or literal containing a known model family;
* `MATCH`: a value whose name contains `model` compared with, searched for, or switched over a
  nonempty literal, whatever that literal says;
* exit 2 if fewer than 55 production files were found, so an empty scan cannot pass.

Its reviewed exceptions are exact (file, literal) pairs: the three sentinels, Cursor's `-fast`
suffix, and `.` and `..` in `httpturn/requests.odin`. It is a lexical check: a name hidden behind a
differently named variable **and** missing from the family list is not found.

## 10. The mise task

Add `"verify:custom-models"` to the end of `[tasks.test] depends`, and:

```toml
[tasks."verify:custom-models"]
description = "Custom models: no model name in production code, the shared rule, exact delivery by every driver and mutation controls"
depends = ["build:raven"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
work="$RAVEN_RUN_DIR"
python3 -B tests/custom_models/check_names.py .
odin test agent -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/agent-tests"
mkdir "$work/bin"
odin build tests/custom_models/fixture -vet -out:"$work/fixture"
for name in claude codex cursor acp pi; do
  cp "$work/fixture" "$work/bin/$name"
done
for mode in none speed; do
  odin build tests/custom_models/consumer -vet -o:"$mode" -out:"$work/consumer-$mode"
  mkdir "$work/run-$mode"
  python3 -I -c 'import subprocess,sys; subprocess.run(sys.argv[1:],timeout=120,check=True)' "$work/consumer-$mode" "$work/bin" "$work/run-$mode"
done
python3 -B tests/custom_models/mutations.py "$work/bin" "$work"
'''
```

## 11. Implementation instructions

1. Add `agent/model.odin` (section 5) and `agent/model_test.odin` (9.1).
2. Claude: `valid_model` returns `agent.valid_model(s)`; `MODEL_MAX_BYTES :: agent.MODEL_LIMIT`.
   Update `model_syntax` and add the 281-byte and exact-budget checks.
3. Codex: `valid_model` returns `agent.valid_model(s)`. Change nothing in `wire.odin`.
4. Cursor: add `Effort_Form` and `effort_form` to `public.odin`. In `options.odin` use
   `agent.valid_model` in `validate_config`, `validate_input` and `keep`; add `form := .Suffix` to
   `resolve_effort` and `select_model`; first test
   `effort == .Unset || form == .Exact || !name_ok(model)`; replace `special` by
   `form == .Long_Suffix`; bound the total by `agent.MODEL_LIMIT`; refuse an unknown form in
   `validate_options`. Pass `h.options.effort_form` in `compose`. Correct the comment above
   `name_ok`, which now covers session IDs and suffix syntax only.
5. Pi: rewrite `model_syntax` (section 6) and alias `MODEL_LIMIT`. Keep the order of checks in
   `validate_config` and `model_choice`.
6. httpturn turns: alias `MODEL_LIMIT`, delete `SEGMENT_LIMIT` and `model_segment_safe`, and refuse
   a nonblank model that fails the rule. For Gemini refuse `.` and `..`, and build the target with
   `gemini_target`, sized first and then written once.
7. httpturn decisions: add `family`, delete `model_family`, set `c.family = req.family`, refuse a box
   only for `.Perplexity`, and refuse an invalid model or a family above `.TypeSafeJev` with
   `InvalidConfig`, after the blank-model test.
8. ACP: add `literal_model`; give `default_model` its third parameter and pass the option at all
   three call sites (`options.odin`, `launch.odin`, `exchange.odin`); add the rule as the **last**
   check of `validate`; replace `json.marshal` in `launch.odin` by `config_string`.
9. Change exactly the tests in section 8. If any other existing expectation fails, stop: the change
   has altered something this design does not allow.
10. Copy `check_names.py`. Write the fixture, the consumer, then `mutations.py`. Its package list is
    the one in `tests/full_access/mutations.py` plus `httpturn`; the name controls also need every
    other production `.odin` file, or the scan stops at its minimum count.
11. Add the mise task and the dependency from section 10.
12. Update the documents in section 8, including the named breaks of section 6 in `README.md`.
13. Run each in the foreground and record exit status and log path: `test:agent`, `test:process`,
    `verify:claude`, `verify:codex`, `test:codex`, `test:cursor`, `test:pi-rpc`, `test:acp`,
    `test:httpturn`, `test:isolated`, `verify:full-access`, `verify:packages`,
    `verify:custom-models`, then `mise run test`. Check that nothing under `vendor/`, `process/*.odin`
    or `wire/` changed and that no tracked file was deleted.

## 12. Deliberately left open

* **Live vendors.** Nothing here has run against a real provider or CLI. Pi may read a trailing
  `:high` in a model as a thinking level **[remembered]**; Miko passes it unchanged.
* **Pi's provider** stays OpenRouter, so a Pi model needs a `vendor/` part.
* **Gemini tuned models** use another path (`tunedModels/...`). A model with a slash is encoded
  into the `models/` segment, so such a resource is not reachable.
* **Decision reply matching.** `model_matches` accepts dated and `:free` aliases only. A request for
  another variant, such as `:nitro`, may fail as `Protocol` if the provider answers with the base
  name.
* **The sentinels** remain the default until Noko sets `literal_model`.
* **Noko's side:** stating `effort_form`, `family` and `literal_model`, and its own model checks.
* **Identifiers longer than 256 bytes** are refused.

## 13. Gekko gaps

None. This slice has no window, input, text, image or GPU code, and touches neither Emaki nor
Bukko, so there is no duplication between them to report.

## 14. What was checked for this design

**[run]**, all in a scratch copy under `$TMPDIR`; the checkout gained only this file:

* `odin check -vet` of all seven packages with the draft: exit 0.
* Unit tests with the draft: `acp` 26 of 26; `cursor` 27 of 27 after the edits of section 8. The
  failures in `pi_rpc` and `httpturn`, and in the built `tests/httpturn/consumer`, were the cases
  named in section 8, plus a leak in a throwaway probe test that did not free its environment.
* The Gemini encoder's output for all 94 bytes equals Python's `quote`.

**Not run:** the Claude and Codex suites with the draft (they need built fixtures), the new
consumer, fixture and mutation controls (not written), and every mise task.

## 15. Implementation record (2026-12-24)

Sections 1 to 11 are implemented. `mise run --jobs 2 test` exited 0 and includes
`verify:custom-models` (offline fixtures and fake transport, debug and speed consumers, seven
consumer mutations and three name-check mutations). `test:cursor` failed once in an earlier solo
task run under load average about 25 (`flood_empty` reached its turn deadline before its output
limit), then passed on rerun and inside the full run.

Open: everything in section 12 (no live provider or CLI, Noko's side, decision reply matching,
Gemini resource paths, identifiers over 256 bytes). The `flood_empty` timing sensitivity is not
fixed here.
