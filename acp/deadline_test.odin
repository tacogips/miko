package acp

import "core:testing"
import "../agent"
import "../process"

@(test)
launch_guard_deadline_and_cancel :: proc(t: ^testing.T) {
 guard := Launch_Guard{deadline = process.now_ms() + 10000}
 testing.expect(t, !launch_cancelled(&guard))
 guard.deadline = 0
 testing.expect(t, launch_cancelled(&guard))
 e := timeout_error()
 testing.expect(t, e.kind == .Transport && e.code == TIMEOUT_CODE && e.code != 0)
 guard.deadline = process.now_ms() + 10000
 guard.cancel = agent.Cancel{requested = deadline_test_cancel}
 testing.expect(t, launch_cancelled(&guard))
}

deadline_test_cancel :: proc(ctx: rawptr) -> bool { return true }
