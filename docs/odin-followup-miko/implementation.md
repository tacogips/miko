# Implementation

The host now polls the cancellation token after flushing the final text and usage callbacks and before committing the prompt outcome. This preserves fatal error precedence and allows teardown to release a staged result when cancellation wins.

The local Codex fixture and integration tests exercise duplicate and late replies, usage snapshots and terminal events, cancellation settlement, denial receipt, cleanup, and cancellation from the last text or usage callback. Host-only scripted controls in agent/stream_order_test.odin exercise final text and queued usage with acceptance, refusal, callback-triggered cancellation, and close-time cancellation, checking callback order, outcome, attempt, and close.

Earlier implementation verification is archived at $TMPDIR/implementation-verify.log (wrapper exit 1). Current verification is recorded in $TMPDIR/verify.log. The Raven dependency was populated from the existing local audit copy because the checkout's submodule was empty.

The focused tests passed in both optimization modes. `mise run test` completed successfully in 671.13 seconds; the enclosing verification script exited 1 afterward because zsh rejected assignment to its read-only `status` variable. The log records that wrapper failure; it is not a passing wrapper exit.

Current focused host tests passed in both optimization modes with bad-memory checks; `mise run test` and the foreground verification wrapper exited 0. Complete log: $TMPDIR/verify.log.
