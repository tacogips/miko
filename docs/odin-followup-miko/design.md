# Codex turn delivery audit

## Decision

Fix one missed cancellation poll in the shared host. A local Codex child sent reply 3, text `Hel`, usage 42 and a matching completed turn. The synthetic secret `HelloWorld` holds the text prefix and queues usage behind it. The last host callback sets the sticky cancellation token and returns true. The public result was success with total 42 despite the token being true. With the same frames and an unchanged token, success is correct. Both runs closed and reaped once. This is reproducible without a timing race.

## Invariant for review

For each acquired Codex turn, bind both IDs before replaying matching early notifications in arrival order. Consume a typed reply only for its pending request. The first admissible terminal seals provider delivery, including early replay. No later reply, text, usage or terminal can reopen the stream, change the answer or replace that evidence. Only explicit matching completed status without error permits success. EOF, start and interrupt acknowledgements cannot establish it.

Each admitted nonempty usage notice is one ordered event. Equal snapshots can be separate notices with no unique event ID. Replace the entire Usage value, including all presence bits, together, including explicit zero. Never sum, merge or infer totals. Ignore empty and foreign reports. On success prefer explicit result usage, otherwise the last accepted report. A queued event may reach the caller during completion only if admitted before sealing and delivery is still allowed.

The host commits at `machine_prompt_done` after a final cancellation check. A refusing sink or sticky token observed through the last flush callback precludes nonfatal success and retry. Stop further output, preserve fatal allocation precedence, and return an empty result on cancellation or failure. A subsequent cancellation cannot revoke a committed verdict. Publish exactly one Outcome by return after cleanup. There is no Miko terminal sink event. Bukko owns UI notifications. A separate close error may generate the existing warning if the sink remains open.

Before binding, cancel without interrupt. When active, bound and writable, send at most one scoped interrupt. Settlement may answer server requests but emits nothing, even for late usage. After submission, an ACK alone leaves outcome unknown at timeout. A matching terminal resolves uncertainty while cancellation stays primary. No interrupt is needed after provider completion. Open owns rollback until transfer. Close each acquired handle once, clear queued storage and pipes, and reap each owned child once. Lost wait status requires one release with an error and zero claimed reaps. Never signal a released PID.

## Affected paths and minimal fix

* The Miko row in Emaki's ODIN-MIGRATION.md, ODIN-PACKAGES.md, README.md and agent/design.md require a provider-independent host. Keep the current imports. Codex owns protocol, process owns child cleanup, wire owns shared byte handling.
* codex/frames.odin checks cancellation around immediate delivery. codex/turn.odin checks again before Decide. Neither sees callbacks deferred by agent/session.odin. The host polls before emit and after prompt return (lines 126–140 and 591–594), then turn_complete flushes (line 508). Lines 616–619 inspect only the cached flag. A true callback can change the external token without changing that flag. No next callback remains to poll.
* In agent/session.odin replace the cached-flag block after turn_complete with `turn_sync_cancel(t)` before machine_prompt_done. Retain the pre-flush poll and the fatal branch in agent/machine.odin. Existing turn_outcome transfers only successful results and turn_teardown frees any staged final strings. Keep close independent of cancellation. No new event type, usage filtering, retry policy or provider transition is needed.
* codex/review.md findings 2, 4, 9 and 10 prompted checks of lost status, sealed delivery, model scope and ACK-only settlement. Current codex/options.odin, codex/turn.odin, codex/frames.odin and integration tests already distinguish release from reap, guard failed enqueue and poll around provider callbacks. Existing agent/stream_order_test.odin trips the token at prompt return, earlier than this failure. Existing codex/boundary_test.odin covers scope, invalid counts and both settlement orders. Keep these tests.

## Offline acceptance

The [integration tests](../../codex/integration_test.odin) and [synthetic child](../../codex/tests/fixture/main.odin) include the original regression fixtures. Reproduce from the checkout root in a disposable copy under .raven with the supplied private TMPDIR.

```sh
set -eu
work=$(mktemp -d .raven/repro.XXXXXXXX)
cp -R agent process wire codex "$work/"
cd "$work"
mkdir .raven
mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-fixture
status=0
for opt in none speed; do
  for name in audit_delivery audit_last_callback; do
    mise exec -- odin test codex -vet -o:$opt -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=codex.$name -out:.raven/probe || status=1
  done
done
exit "$status"
```

The per-turn sink copies borrowed text and records whole events. Compare length and every element in order. Let T be TextDelta("Hel"), U be Usage with Input 7, Output 3, Cached_Input 0, Total 42, Reasoning_Output 1 and Context_Window 200000, and Z be Usage with only Total present and zero. All unlisted fields are zero or empty and their bits absent. Usage events have empty text and T has empty usage.

| Local scenario | Exact callbacks | Required public outcome |
|---|---|---|
| dup with duplicate reply, equal reports, zero, repeated completion, failure and late text and usage | T U U Z | Success Hel with Z |
| early_dup with completion before binding followed by zero and failure | T U | Success Hel with U |
| failure_first followed by completion and zero | T U | Codex failure, empty result |
| settle_ack with first callback refused, duplicate ACK, late text and usage, foreign completion and approval request | U | Cancelled, empty, unknown, deadline reached |
| settle_done adds matching completion then interruption and usage | U | Cancelled, empty, known, no deadline |
| flush with usage behind held text | T U | Apply final callback controls below |
| tail with held text only | T | Apply final callback controls below |

For both flush and tail, accept all events with no token change, then repeat with the token first set in close. Both must succeed with Hel and respectively U or empty usage. In two separate runs refuse the final callback or set the sticky token there and return true. Both must cancel with known outcome and an empty result. All four variants require zero interrupts. Promote these controls into agent/stream_order_test.odin with a scripted prompt returning after emitting the same held prefix and optional usage. Keep the real child checks in codex/integration_test.odin and codex/tests/fixture/main.odin.

Each settlement requires exactly one scoped interrupt and a recorded ACK. Clear the scenario receipt before launch. Only after reading the exact denial for request 7 does the child create denied.ok in its private cwd. Require successful removal after cleanup. Capture Handle.fail_code on entry to close, before teardown. Only settle_ack must have process.ETIMEDOUT from the pump deadline (350 ms settlement, 3000 ms turn). For negative controls rebuild the child twice, changing only settle_ack. Expecting decision wrong must fail the receipt check. Exiting immediately after creating the receipt must pass receipt and fail deadline. Restore the child before rerunning the reproduction.

Every case requires one spawn, one attempt despite a ten-attempt budget, no retryable error, one successful close and reap, closed pipes, empty early queue, no rejected transitions, safe core and child disappearance. Only settle_ack permits unknown outcome. Require both optimization modes with bad-memory failures and the full suite green after implementation.

## Executable obligations

* [Delivery.lean](Delivery.lean) proves whole-snapshot replacement, duplicate state idempotence, arbitrary late suffix absorption, final-poll cancellation, stability of an already populated verdict and latest usage on success without an explicit override. It abstracts decoded, scoped notices and nonfatal nonblank completion.
* [host.qnt](host.qnt) supplies cancel between the second event and prompt completion. [provider.qnt](provider.qnt) exercises duplicate and conflicting terminals, early sealing and ACK-only cancellation through cleanup. Run each with `mise exec -- quint test FILE --match '_run$' --backend rust --seed=12345` and export ITF under .raven for agent/replay or codex/replay respectively. Run `mise exec -- lean docs/odin-followup-miko/Delivery.lean` from the root.
* Lean duplicate idempotence concerns stored state only. Lean has no callback sequence, cleanup or explicit result input. Native agent/session_test.odin checks both branches in test_explicit_final_wins_and_keeps_zero_usage (Output 9 replaced by Total-only zero) and test_stream_snapshot_thinking_usage_and_fallback (Input 3 retained with no Total).
* Quint counts generic events and models cleanup actions. The machines verify transitions given decoded inputs. In particular host replay supplies Cancel explicitly. It cannot prove the adapter polls, that JSON maps correctly, or that the OS reaped a child. Native tests above own callback order, complete payloads, actual token timing, denial bytes, deadline cause and OS cleanup. Preserve agent/stream_order_test.odin test_fatal_failure_takes_precedence_over_cancellation for fatal precedence.

## Verification evidence

Complete foreground log at `$TMPDIR/verify.log`. Final audit status **1** for the reproduced cancellation failure. All processes exited.

| Check | Exit | Evidence |
|---|---|---|
| Prior mise run test | 0 | 256.27 s in .raven/audit.RG8qok0R with local Raven. Compared agent, codex, claude, process, wire, tests, scripts and mise.toml against the checkout with diff. Root vendor/raven is empty. Initial mise state write failed (1), then reran with private state and cache. |
| Prior Lean and Raven axiom audit | 0 | Direct Lean succeeded. Root Raven audit lacked the submodule audit script (2). Byte-identical Delivery.lean passed in the local copy with only standard axioms. |
| Prior Quint fixed runs and Odin replays | 0 | Rust backend, seed 12345, 7 host and 31 provider including imported cases. Traces in .raven/design.6GykyteY. |
| Revised audit_delivery | 0 | All 11 cases passed in both -o:none and -o:speed under .raven/revised.MQi7ntMl, single thread with bad-memory failures enabled. |
| Revised audit_last_callback | 1 | Both modes returned success for both final token flips. Cleanup passed. |
| Wrong denial control, -o:none | 1 | Missing receipt and deadline mismatch. The earlier fixture incorrectly exited 0. |
| Exit after receipt control, -o:none | 1 | Receipt present, deadline mismatch only. |
| Restored fixture, -o:none | 1 | Final reproduction failed both cancellation assertions. |

The revision reran native probes only. The unchanged models and full-suite baseline above come from the initial audit. No production edits were made.
