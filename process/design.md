# Provider isolation on Darwin

Design stage for Odin dev-2026-12 on macOS Metal. This review applies
[the repository package rules](../ODIN-PACKAGES.md) to the
[Claude contract](../claude/design.md) including round 2 and the
[Codex contract](../codex/design.md). It supersedes the Codex decision to
import Claude helpers. The existing driver designs and reviews stay intact.
There was no `codex/review.md` at inspection. Check again before implementation.

## Scope and callers

Keep both `driver(options: ^Options) -> agent.Driver` constructors, option
fields, defaults, context pointer identity, callback signatures, nil wait,
error kinds, numeric codes and outcome lifetimes. Bukko's
`odin/ai_runtime/runtime.odin` passes the address of runtime-owned Claude
limits. Noko's vendored `tests/process/main.odin` and the local consumer
construct Claude options and use `agent.run_turn` and `agent.free_outcome`.
Keep the Codex trusted profile requirement and spawn hook. Options are
immutable through the synchronous call and snapshotted at open. The host
selects the driver. Agent retains validation, event ordering, redaction,
retry scheduling, final copying and close. No host or agent edits.

Only process, wire, claude and codex participate in implementation and
test changes. Workflow documents live in process only. The coordinator owns
mise, the structural gate and independent suite execution. No new provider,
dependency, credential handling, live service, network or GUI is needed.

| Package | Allowed project imports and responsibility |
|---|---|
| agent | No driver dependency, direct or transitive. Leave the contract unchanged. |
| process | No driver or wire dependency. Own Darwin resources, clocks, launch data and validation. Prefer no agent dependency by accepting slices with name/value fields and returning neutral errors. |
| wire | No project imports. Own shared LF segmentation, byte accounting, strict JSON parsing and parse storage. |
| claude, codex | Each imports agent, process and wire directly. Neither needs the other, including tests, fixture builds and replay. Replay may import its own driver and existing Raven support. |

Remove the Claude edge from Codex options, turn, frames, wire,
integration_test and boundary_test. Delete the unused-import shim
`_use_claude`. Move definitions once and qualify uses through their owner.
No provider aliases, forwarding exports, copied FFI or parallel fallback
implementations. Keep representation, syscalls and parser internals private
with Odin visibility attributes. Test the boundary from an importing package.

## Reviewed ownership invariants

### Launch data and child

1. Move Darwin bindings from Claude sys_darwin and Codex waitid decoding
   into process. Expose operations on one caller-owned, address-stable child
   record, passed by pointer. Keep PID, descriptor mutation, file actions,
   signal masks, errno capture and status decoding inside process. Expose
   an observational PID for the existing hook. No second owning copy in the
   driver. Lifecycle flags describe observations and desired I/O interest.
2. Move NUL, UTF-8, absolute/clean path, component containment, directory,
   regular executable, access, PATH traversal, environment validation,
   lookup and terminated OS copies into process. Borrow config slices only
   while validating and copying. Reject duplicate names within each layer,
   empty or '=' names and invalid strings. Overrides win only for keys
   allowed by the driver. Count pointers, separators and terminators with
   checked arithmetic before allocation. Preserve the 256-entry check and
   Claude's 128 KiB preflight with the longest model, PATH_MAX and validation
   of every search component before the first hit. Never inherit env or cwd.
3. Drivers choose the executable policy, argv, selected names and required
   isolation. Claude alone may resolve its catalog name through explicit
   PATH. Codex requires an absolute executable and confined HOME, CODEX_HOME,
   optional TMPDIR and staged image paths. Lexical checks assume trusted
   directories. Keep the shared restricted argument syntax as a pure
   process argument check parameterized by length and allowed punctuation.
   Both drivers select the existing 1–128 ASCII alphanumeric-first rule
   with `._:-` allowed thereafter and own model selection. Use existing
   `agent.dup_string` for fallible copies and construct agent errors in the
   driver. No model, error policy or request encoder in wire.
4. Launch is transactional. Start with all ends invalid. Create two
   close-on-exec pipes, raise low descriptors above stdio, set parent ends
   nonblocking and suppress SIGPIPE locally. Recheck cancellation immediately
   before spawn. Spawn directly in a private group with explicit cwd, only
   intended stdio and discarded stderr. Destroy initialized actions and
   attributes on all paths. Close child ends immediately in the parent.
   Failure before spawn closes every acquired end once. Success arms cleanup
   before any hook, allocation or negotiation. Invalidate on close so repeated
   cleanup cannot close a reused descriptor.
5. Claude open owns copied configuration, each prompt owns one child until
   cleanup before return. Codex open owns the child through handshake and
   rolls back on failure. A successful open transfers responsibility to
   the handle through close, even if prompt never runs. Reject busy, closed
   and repeated Codex prompts. Closed is absorbing. No detached owner.

### Foreground I/O and release

Process supplies monotonic time, saturating remaining time, bounded readiness
wait, single nonblocking read/write, half-close, non-consuming exit inspection
and one shared shutdown path. Return explicit progress counts, would-block,
interruption, EOF, broken pipe or captured OS failure. Keep test clocks
injectable. Drivers choose deadlines, pending bytes, read interest and
protocol actions. Multiplex in slices at most 20 ms, bound work per iteration,
read while writes are blocked and recheck state before using stale readiness.
Only positive writes advance offsets. Never infer child status from EOF.

Observe the leader with WNOWAIT. While delivery remains eligible, drain
already available bytes with finite read and byte bounds, retry interrupted
reads within the budget and stop at would-block. Check a pending line even
when a descendant prevents EOF. Reject a truncated line or excess output
at cutoff before accepting an otherwise undecided clean exit. Preserve an
already sealed Codex decision. Never wait for another writer to close.

On stop close stdin, inspect exit, send group TERM to a live leader, wait
through grace, then group KILL if necessary. If reap time expires latch
overrun once and retain foreground ownership until exit. Close remaining
ends, kill residual group members while leader identity is pinned, then
consume waitpid exactly once, retrying EINTR. No signal after release or
confirmed loss of identity. Distinguish lost ownership from transient
inspection errors. Never report failed wait as successful reap. Preserve
primary errors and surface cleanup faults separately through close where
a handle exists. No retry after uncertain cleanup.

Use a synchronous, nonallocating observer of actual cleanup operations
with borrowed context valid only for shutdown. Each driver maps observations
to its existing Term, Kill, Overrun, exit, Close_Pipes and Reap transitions
in execution order. Report escalation and residual kill as one logical Kill
when already recorded. Avoid disabled transitions for already closed ends.
Keep protocol decisions out of the observer. A new loss or release state
requires explicit model coverage before use.

### Bytes, storage and cancellation

* Move Claude `accept_count`, `Stream_Counters`, `take_bytes` and one
  next-segment operation into wire. Return a borrowed segment and LF flag
  so the caller can stop between records. Accept n only when used ≤ cap and
  n ≤ cap − used. Charge CR to both counters and LF only to the cumulative
  counter. Reset frame on accepted LF. Validate the entire step before
  append, leaving both counts and buffer unchanged on limit rejection.
  Preserve Claude per-attempt and Codex whole-session accounting, including
  ignored traffic. Charge retained early bytes separately without charging
  stdout twice. Keep Claude token addition local and move remaining_ms to process.
* Move the strict parser, JSON values, shared accessors and wiping parse
  arena into wire. Retain depth 64, node 65536 and key 1024 limits, exact
  numbers, decoded duplicate detection, UTF-8 and surrogate checks and
  rejection of trailing input. Keep driver-only field conversion and
  missing/null policy local. Claude rejects blank lines. Codex applies its
  own blank and startup banner rules. Neither policy belongs in the splitter.
* Use supplied turn scratch for all fallible driver storage, including
  schema validation. Parsed views may borrow both line and arena until
  the earlier of line reuse or arena reset. Emit borrows only through the
  synchronous callback. Copy retained IDs, early lines, snapshots and text
  before invalidation. Returned strings survive close until agent copies
  them. Never wipe caller input or live result storage.
* Arm rollback as each allocation succeeds. Wipe owned sensitive bytes
  before reset, replacement, free or scratch abandonment, including partial
  env construction, instructions, encoded requests, frame and parse blocks,
  early queues, joined text and failed results. Keep exact request sizing
  for Claude and wipe superseded growing buffers. Failed growth preserves
  the old owner for cleanup. Allocation failure returns OutOfMemory without
  partial success, further delivery or allocating cleanup. Distinguish it
  from malformed input in schema checks, early reparse and reasoning joins.
* Poll cancellation before launch, between reads, between lines in one
  chunk, between retained notices, around every callback and before commit.
  Token change even on a true callback return and false emit both apply
  Cancel immediately. Seal delivery before another event or success.
  During Codex settlement consume only permitted protocol evidence without
  emitting. Keep the current borrowed early line valid through decoding,
  then wipe the queue exactly once even on nested stop or failure.

## Driver decisions that must survive extraction

| Claude | Codex |
|---|---|
| One stream-json request and stdin EOF. First byte marks submission. | Keep app-server stdin open. Arm integer requests 1–4 only after complete writes. First positive turn/start byte marks uncertainty. |
| Deny tool/control activity, preserve thinking, cache sums, usage presence and result, assistant, then delta fallback. | Preserve typed matching, independent denial responses, exact thread and turn binding, ordered early filtering (256 notices, 8 MiB), reasoning deduplication and replacement usage. |
| Require complete write, validated success result, clean zero exit, cleanup and live final snapshot. | Only matching explicit completed status without error permits success. Ack, EOF and clean exit cannot substitute. Core uses emitted answer. Interrupt at most once when eligible. |
| Unknown if written without known result. Only clean transient pre-write failure without visibility or cancellation may permit core retry. | Unknown after turn bytes without definitive rejection or terminal evidence. Never retry, including pre-write failure. |

Source review found Codex `feed`, `drain_early` and `emit_event` rely on
outer polling, `read_once` checks tails only at EOF, and `drain_early`
maps all parse failures to malformed output. Also inspect dynamic arena
reset, partial open rollback and teardown's unconditional Reap on failed
wait. Exercise these paths directly before claiming parity.

## Acceptance matrix

Run success and fault cases under both `-o:none -debug` and `-o:speed`
with pinned Odin, vet, one test thread and bad-memory failures enabled.
Use only local deterministic fixtures with synthetic env and private cwd
under `.raven`. Missing fixtures, skipped cases and incomplete logs do not pass.

| Gate | Exercise and required evidence |
|---|---|
| Independence | Inspect direct imports including tests and transitive compiler source lists. Reject cycles, aliases, hidden provider imports and duplicated Darwin bindings. In two fresh trees under .raven physically omit the sibling, build an external consumer, fixture and replay and run the remaining driver's tests. Verify absence before and after. Do not rename the checkout. A deliberately forbidden test-only edge in a disposable tree must fail the gate. |
| Caller compatibility | Build the existing Claude consumer and a Codex-only caller. Exercise driver context, zero defaults, trusted profile rejection, success, timeout, cancellation between open and prompt, close and outcome free. Check linked dependencies. |
| Admission and rollback | Exercise bad PATH after a hit, nonregular executable, non-directory cwd, traversal and prefix collisions, duplicate and overridden env, exact budget edges, failed allocations, pipe setup and spawn faults. Assert exact argv, env, cwd and stdin on success and no leaked descriptors or child on failure. |
| Lifetime | Repeat success, failed handshake, partial write, EPIPE, interrupted waits, simultaneous flood, stalled reader, ignored TERM, held pipe, truncated tail without EOF, abnormal exit, injected overrun and lost status. Check ordered observations, actual reap, no orphan group, stable fd count, no stale signals and correct primary and close errors. |
| Framing and JSON | Compare every split, bytewise UTF-8, CRLF and coalesced streams against whole input. Check zero, cap ± 1, exact cap and u64 extremes against independent wide arithmetic. Test rollback, parser limits, duplicate escapes, malformed Unicode, numbers and trailing garbage. |
| Delivery | Flip token before, inside and after callbacks including final snapshot, early queue, denial and exit drain. Refuse sink independently. Assert exact event prefix, cancellation transition, no later delivery, success or retry, bounded interrupt settlement and correct unknown flag. |
| Protocol | Run both fixture suites for all success and failure branches above, including Claude fallback, duplicate result and usage, Codex stale IDs, foreign scope, early completion, rejection, ack alone, reversed settlement order and permission denial. |
| Memory | Fail every allocation through first success in open, launch preparation, parsing, queue growth, schema, mapping, request and result paths. Inspect retired storage before reuse for zeros. Check bounded repeated-frame storage, allocator provenance and allocation-free cleanup. |
| Formal correspondence | Replay fixed and generated ITF through production transitions, compare initial and every post-state, reject mutated reaps for both and correlation for Codex. Compare fixture operation logs to model order. No proof substitutes for ABI or kernel tests. |

Move `json_test` and parser differential checks with the parser. Split
`bounds_test` and differential oracles among wire counters, process time
and Claude token sums. Move wipe arena regressions and private path, env,
descriptor and status tests with their helpers. Split mixed tests by
assertion, retaining driver-level regressions, allocation sweeps, fixtures,
lifecycle tests and replay. Use neutral probes for integration assertions.
Record old-to-new test coverage in process/tests.md.

Retain Claude.lean acceptCount, take, remaining and add3 correspondence
at their new call sites and Codex.lean typed admission, scope, terminal,
uncertainty and release correspondence. Keep both driver.qnt models tied
to production life/core steps. For any new stateful logic add direct Lean
initialization and preservation proofs and Quint actions, independent safety
invariants, fixed success and failure runs and replay of the actual Odin
transition beside its owner. Include release at most once, no signal after
release and no delivery after cancellation where applicable. Check progress
under explicit exit and clock assumptions. No proof holes. Keep generated
ITF and binaries under .raven and check in only minimized failing regression
traces under the owning tests directory.

### Verification handoff

Design only. No executable checks were run. The new packages and gate
are pending implementation. The coordinator runs the following from root
after integration, including both native modes above. Existing test:process
covers the Claude fixture and consumer and needs separate neutral tests.

```sh
deps=.agents/skills/odin-package-design/scripts/deps.py
mise exec -- python "$deps" agent --forbid claude --forbid codex
mise exec -- python "$deps" process --forbid claude --forbid codex
mise exec -- python "$deps" wire --forbid claude --forbid codex
mise exec -- python "$deps" claude --require agent --require process --require wire --forbid codex
mise exec -- python "$deps" codex --require agent --require process --require wire --forbid claude
mise run test:process
mise run test:codex
for pkg in process wire claude codex
do
  mise exec -- odin test "$pkg" -vet -debug -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:".raven/$pkg-debug-tests"
  mise exec -- odin test "$pkg" -vet -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:".raven/$pkg-speed-tests"
done
mise run verify:saturation
mise run verify:turn
mise run verify:claude
mise run verify:codex
mise run test
```

Preserve existing Lean gates, Quint checks, TypeScript fixed runs, Raven
safe replay (100 samples, 60 steps), safe simulation (1000 samples, 60
steps), seed 12345 and negative controls. Include new proof, replay and
structural gates in the full run. Run foreground commands through exit.
Record exact invocation, mode, backend, seed, bounds, trace paths, final
exit status and complete log path under .raven for each check, including
expected failures and their specific diagnostics.
