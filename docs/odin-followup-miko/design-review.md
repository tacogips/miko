# Codex turn delivery design review

**Decision: approved for implementation.** Call `turn_sync_cancel(t)` after `turn_complete` and before `machine_prompt_done` in `agent/session.odin`. The existing poll after provider return happens before the host flush. The final buffered text or usage callback can set the cancellation token and return true, leaving the cached flag unset at commit. The proposed poll passes the token state to the host machine while it can still return cancellation. The machine already gives fatal allocation errors precedence, and teardown releases a staged result when cancellation wins.

The revised fixtures address the previous review findings. The sink compares each event in order, including its complete usage payload and presence bits. Duplicate and conflicting terminals preserve the first outcome, including during early replay. Both settlement paths send one scoped interrupt, receive an ACK and prove that the child read the denial. The ACK-only path must also reach the deadline. The wrong-denial and early-exit controls recorded in the log each exit 1, with the corresponding missing-receipt or deadline assertion. The public outcome, close count, reap count, pipe state and child disappearance are checked together.

The Lean obligations cover snapshot replacement, absorption of late notices and the abstract commit. Quint replay covers the transition machines with an explicit cancellation input. The native probes cover token observation during the last callback and child cleanup. The existing native agent tests exercise explicit result usage with a reported zero, usage fallback and fatal precedence.

Promote the two final-token cases and their acceptance, refusal and close-time controls into the host tests. Retain the fake-child checks for wire delivery and cleanup. After implementation, require the token cases to return Cancelled with an empty result and the original controls to pass in both optimization modes, then run `mise run test`.

## Verification

- The independent native replay passed all 11 delivery and cleanup controls in both `-o:none` and `-o:speed` with one test thread and bad-memory failures enabled. Both final-token cases returned success on the baseline in each mode, reproducing the defect.
- Lean exited 0, and all 38 Quint traces replayed with exit 0 against the Odin transition implementations. The replay source and prior full-suite baseline were checked against the checkout. The prior `mise run test` exited 0 in the matching local Raven copy. This review reran the focused checks.
- Complete log at `$TMPDIR/verify.log`. Native reproduction exit 1. Obligation checks exit 0.
