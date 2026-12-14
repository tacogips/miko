package claude

import "core:testing"

@(private = "file")
run_ops :: proc(ops: []Life_Op) -> (l: Life, ok: bool) {
	for op in ops {
		if !life_step(&l, op) {
			return l, false
		}
		if !life_safe(&l) {
			return l, false
		}
	}
	return l, true
}

@(test)
life_success_run :: proc(t: ^testing.T) {
	l, ok := run_ops({.Init, .Spawn, .Write, .Submit_Done, .Emit, .Result, .Exit_Ok, .Close_Pipes, .Kill, .Reap, .Finish, .Close})
	testing.expect(t, ok)
	testing.expect(t, l.success && l.phase == .Closed && l.reaps == 1 && l.closes == 1)
}

@(test)
life_deny_and_cancel_runs :: proc(t: ^testing.T) {
	l, ok := run_ops({.Init, .Spawn, .Write, .Deny, .Term, .Kill, .Exit_Bad, .Close_Pipes, .Reap, .Finish, .Close})
	testing.expect(t, ok)
	testing.expect(t, !l.success && l.denied && !l.granted)

	l, ok = run_ops({.Init, .Spawn, .Write, .Cancel, .Term, .Kill, .Exit_Bad, .Close_Pipes, .Reap, .Finish})
	testing.expect(t, ok)
	testing.expect(t, !l.success && l.cancelled && !l.retryable)

	// Emission after the stop is never enabled.
	_, ok = run_ops({.Init, .Spawn, .Write, .Cancel, .Emit})
	testing.expect(t, !ok)
}

@(test)
life_retry_only_for_unwritten_silent_transient_faults :: proc(t: ^testing.T) {
	l, ok := run_ops({.Init, .Setup_Fail, .Finish, .Retry, .Spawn, .Write, .Submit_Done, .Result, .Exit_Ok, .Close_Pipes, .Kill, .Reap, .Finish, .Close})
	testing.expect(t, ok)
	testing.expect(t, l.success && l.retries == 1 && !l.bad_retry)

	// A spawn failure is not transient.
	_, ok = run_ops({.Init, .Spawn_Fail, .Finish, .Retry})
	testing.expect(t, !ok)
	// Output or writes block retries.
	_, ok = run_ops({.Init, .Spawn, .Write, .Fault, .Term, .Kill, .Exit_Bad, .Close_Pipes, .Reap, .Finish, .Retry})
	testing.expect(t, !ok)
}

@(test)
life_reap_requires_pipe_closure_and_group_kill :: proc(t: ^testing.T) {
	_, ok := run_ops({.Init, .Spawn, .Write, .Fault, .Term, .Exit_Bad, .Reap})
	testing.expect(t, !ok)
	_, ok = run_ops({.Init, .Spawn, .Write, .Fault, .Term, .Exit_Bad, .Close_Pipes, .Reap})
	testing.expect(t, !ok) // group not yet killed
	l: Life
	_, ok = run_ops({.Init, .Spawn, .Write, .Fault, .Term, .Kill, .Overrun, .Exit_Bad, .Close_Pipes, .Reap, .Finish, .Close})
	testing.expect(t, ok)
	l, ok = run_ops({.Init, .Spawn, .Result, .Exit_Ok, .Close_Pipes, .Kill, .Reap, .Finish})
	testing.expect(t, ok)
	testing.expect(t, !l.success) // request never completed
}

// Exhaustive bounded exploration: every enabled sequence up to depth 9 keeps
// the safety predicate.
@(private = "file")
explore :: proc(t: ^testing.T, l: Life, depth: int, count: ^int) {
	count^ += 1
	if depth == 0 {
		return
	}
	for op in Life_Op {
		if op == .Init {
			continue
		}
		next := l
		if !life_step(&next, op) {
			continue
		}
		if !life_safe(&next) {
			testing.expectf(t, false, "unsafe state after %v", op)
			return
		}
		explore(t, next, depth - 1, count)
	}
}

@(test)
life_bounded_exploration_is_safe :: proc(t: ^testing.T) {
	l: Life
	count := 0
	explore(t, l, 9, &count)
	testing.expect(t, count > 1000)
}
