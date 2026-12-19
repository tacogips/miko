# Independent verification

Read the final host controls below for the post-fix result. Scratch log names are historical and expire when the runner exits.

## Before the fix

The approved fixture patch was applied to an isolated copy of agent, process, wire and codex under .raven. No production code was changed. The fake child was built with `mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-fixture` (exit 0). Private MISE_STATE_DIR and MISE_CACHE_DIR were used after the default state directory was inaccessible.

For each optimization mode `none` and `speed`, ran `mise exec -- odin test codex -vet -o:MODE -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=codex.NAME -out:.raven/probe`:

| NAME | none | speed |
| --- | --- | --- |
| audit_delivery | 0 | 0 |
| audit_last_callback | 1 | 1 |

The delivery checks cover duplicate and late events, failure-first and cancellation settlement, including child cleanup. Both final-callback token cases returned success and a nonempty result where cancellation was required. The combined foreground command exited 1. Complete log: `$TMPDIR/verify.log`.

## Independent post-implementation run

Built the local child with `mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-fixture`, then ran `mise exec -- odin test codex -vet -o:MODE -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=codex.NAME -out:.raven/independent-probe` for each MODE in `none`, `speed` and NAME in `audit_delivery`, `audit_last_callback`. All four tests exited 0; the foreground wrapper exited 0. Complete log: `$TMPDIR/verify.log`. The previous implementation log was preserved as `implementation-verify.log` in the same directory; its full suite completed successfully but its wrapper exited 1, so it is not an independent passing full-suite run.

## Independent verification of final host controls

Built the fixture with `mise exec -- odin build codex/tests/fixture -vet -out:.raven/codex-fixture`. For each optimization mode `none` and `speed`, ran `mise exec -- odin test codex -vet -o:MODE -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=codex.NAME -out:.raven/independent-probe`, for NAME `audit_delivery` and `audit_last_callback`, and `mise exec -- odin test agent -vet -o:MODE -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=agent.test_final_flush_cancellation_and_close_controls -out:.raven/independent-host`. All six focused tests passed; the foreground wrapper exited 0. Complete log: `$TMPDIR/verify.log`. The implementer's full-suite log is preserved as `host-implementation-verify.log` in the same directory; the full suite was not independently rerun here.
