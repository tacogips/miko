# Codex turn delivery review

**Decision approved.** The host regression and its controls satisfy the outstanding acceptance requirement. The diff contains the targeted cancellation change, local fixture tests, and audit evidence.

The previous review required host-only coverage for cancellation from the final buffered callback. The new scripted test covers held text alone and held text followed by queued usage. Each sequence exercises acceptance, sink refusal, a token set by the final callback, and a token first set during close. It verifies callback order and payloads, the public result, one prompt attempt, and one close.

The production change in `agent/session.odin:617` polls after the flush and before `machine_prompt_done`. The machine still gives fatal allocation failures precedence. When cancellation wins, teardown releases the staged result. A token set during close leaves the committed verdict intact. The agent returns a single outcome after cleanup. The production diff is confined to the host poll and introduces no imports.

The fake Codex child tests cover first-terminal precedence, terminal notification before binding, duplicate replies and interrupt acknowledgements, and late text and usage. They distinguish repeated admitted usage notices from late reports and check that an explicit zero snapshot replaces all previous fields and presence bits. The settlement cases verify exactly one interrupt, an actual denial receipt, and the difference between ACK-only timeout and matching completion. Tests check one spawn, attempt, close and reap, closed pipes, an empty early queue, safe driver state and child disappearance.

Lean verifies whole-snapshot replacement, duplicate snapshot state idempotence, absorption of late notices, and stability of the abstract committed verdict. The task-specific Quint runs and Odin replays cover seven host and 31 provider traces using decoded transition inputs. The focused native tests exercise callback timing, wire delivery and the OS cleanup that the models abstract away.

## Verification evidence

- The Riela verifier reported exit **0**. The full `mise run test` log ends after successful repository tests, package boundaries, proof audits and model replays in 1520.46 seconds. Complete log at `$TMPDIR/verify.log`.
- The task-specific Quint and Odin replay checks exited **0**. Complete log at `$TMPDIR/review-models.mebOkj0b`.
- The task-specific Lean axiom audit exited **0** with standard axioms. The review's combined attempt subsequently exited **1** on an unsupported Odin compiler flag before running the settlement controls. Complete log at `$TMPDIR/review-settle.m4NTL8P6`.
- The corrected settlement review wrapper exited **0**. Expecting a wrong denial produced exit **1** with receipt and deadline failures. Exiting the child after the receipt produced exit **1** with the deadline failure and a valid receipt. The unmodified and restored fixtures both exited **0**. Complete log at `$TMPDIR/review-settle-controls.32JxEkg7`.
- The focused host and Codex tests exited **0** in both optimization modes. With the old `agent/session.odin` in an isolated copy, the host test exited **1** because both final-token cases returned success with a result. The wrapper also exited **1** because its diagnostic matcher expected different wording. The corrected log check confirmed exactly those two cancellation and two empty-result assertion failures and exited **0**. Complete test log at `$TMPDIR/review-cancel.NPFoytul`. Complete log check at `$TMPDIR/review-cancel-verdict.01hIQ5Qh`.

Historical sections of the design and test notes reuse the current `verify.log` path for earlier runs. The current full-suite log belongs to the latest Riela verification. The earlier independent run covering the final host controls is archived as `independent-verify.log` with exit **0**, and the earlier full-suite run is archived as `host-implementation-verify.log` with exit **0**, in the same directory.
