package process

import "core:testing"

// Exhaustive and fixed-run checks of the pure shutdown machine. The same
// transitions are described by process/stop.qnt and process/proofs/Stop.lean and
// replayed by process/replay; shutdown() applies exactly these operations
// before it touches a signal, descriptor or wait.

@(private = "file")
run :: proc(ops: []Stop_Op) -> (s: Stop, ok: bool) {
	for op in ops {
		if !stop_step(&s, op) || !stop_safe(&s) {
			return s, false
		}
	}
	return s, true
}

@(test)
test_stop_fixed_success_failure_and_loss_runs :: proc(t: ^testing.T) {
	// Clean exit before any signal.
	s, ok := run({.Exit_Seen, .Close_Pipes, .Residual_Kill, .Reap_Ok})
	testing.expect(t, ok && s.released && s.reaped && s.signals == 1 && !s.termed)

	// TERM works.
	s, ok = run({.Term, .Exit_Seen, .Close_Pipes, .Residual_Kill, .Reap_Ok})
	testing.expect(t, ok && s.reaped && s.signals == 2 && !s.escalated)

	// TERM ignored, KILL works.
	s, ok = run({.Term, .Escalate, .Exit_Seen, .Close_Pipes, .Residual_Kill, .Reap_Ok})
	testing.expect(t, ok && s.reaped && s.signals == 3 && s.escalated && !s.overrun)

	// Reap budget expires once, ownership continues until the exit.
	s, ok = run({.Term, .Escalate, .Overrun, .Exit_Seen, .Close_Pipes, .Residual_Kill, .Reap_Ok})
	testing.expect(t, ok && s.reaped && s.overrun && s.signals == 3)
	_, ok = run({.Term, .Escalate, .Overrun, .Overrun}) // latched exactly once
	testing.expect(t, !ok)

	// Loss: no signal after it, no residual kill, release without consumption.
	s, ok = run({.Term, .Exit_Lost, .Close_Pipes, .Release_Lost})
	testing.expect(t, ok && s.released && !s.reaped && s.lost && s.signals == 1)
	_, ok = run({.Exit_Lost, .Term})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Lost, .Close_Pipes, .Residual_Kill})
	testing.expect(t, !ok)

	// Order constraints.
	_, ok = run({.Reap_Ok})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Reap_Ok}) // pipes must be closed first
	testing.expect(t, !ok)
	_, ok = run({.Escalate})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Close_Pipes, .Reap_Ok, .Reap_Ok}) // released once
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Close_Pipes, .Reap_Ok, .Residual_Kill}) // no signal after release
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Exit_Lost})
	testing.expect(t, !ok)

	// A failed waitpid releases without consuming, and is final.
	s, ok = run({.Exit_Seen, .Close_Pipes, .Residual_Kill, .Reap_Fail})
	testing.expect(t, ok && s.released && s.reap_failed && !s.reaped && !s.lost && s.signals == 1)
	_, ok = run({.Exit_Seen, .Close_Pipes, .Reap_Fail, .Reap_Ok})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Close_Pipes, .Reap_Fail, .Reap_Fail})
	testing.expect(t, !ok)

	// A lost leader has no waitpid of either outcome; only its own release.
	_, ok = run({.Exit_Lost, .Close_Pipes, .Reap_Ok})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Lost, .Close_Pipes, .Reap_Fail})
	testing.expect(t, !ok)
	_, ok = run({.Exit_Seen, .Close_Pipes, .Release_Lost}) // a confirmed exit is waited for
	testing.expect(t, !ok)
	_, ok = run({.Exit_Lost, .Release_Lost}) // pipes first
	testing.expect(t, !ok)

	// Overrun enables no further signal: only the observation can follow.
	s, ok = run({.Term, .Escalate, .Overrun})
	testing.expect(t, ok && s.signals == 2)
	testing.expect(t, !stop_enabled(s, .Term) && !stop_enabled(s, .Escalate) && !stop_enabled(s, .Residual_Kill))
}

@(test)
test_stop_enabled_does_not_change_state :: proc(t: ^testing.T) {
	s := Stop{exited = true, pipes_closed = true}
	before := s
	testing.expect(t, stop_enabled(s, .Reap_Ok))
	testing.expect(t, stop_enabled(s, .Reap_Fail))
	testing.expect(t, !stop_enabled(s, .Release_Lost))
	testing.expect(t, s == before)
}

@(private = "file")
walk :: proc(t: ^testing.T, s: Stop, depth: int, visited: ^int) {
	visited^ += 1
	if depth == 8 {
		return
	}
	for op in Stop_Op {
		if op == .Init {
			continue
		}
		next := s
		enabled := stop_step(&next, op)
		if !enabled {
			if next != s {
				testing.expectf(t, false, "disabled %v changed the state", op)
				return
			}
			continue
		}
		if !stop_safe(&next) {
			testing.expectf(t, false, "unsafe after %v from %v", op, s)
			return
		}
		// Nothing is enabled after release, and no signal after loss or release.
		if s.released {
			testing.expectf(t, false, "%v enabled after release", op)
			return
		}
		if (s.exited || s.lost) && next.signals != s.signals && !(op == .Residual_Kill && s.exited) {
			testing.expectf(t, false, "%v signaled after the leader was gone", op)
			return
		}
		if s.lost && next.signals != s.signals {
			testing.expectf(t, false, "%v signaled after loss", op)
			return
		}
		walk(t, next, depth + 1, visited)
	}
}

@(test)
test_stop_exhaustive_to_depth_eight :: proc(t: ^testing.T) {
	visited := 0
	walk(t, Stop{}, 0, &visited)
	// Four live prefixes (initial, TERM, escalation, overrun), each counted
	// once. Each then branches to loss: lost, closed, release_lost (3 nodes),
	// or exit: seen, closed, then reap_ok, reap_fail, or the residual signal
	// followed by reap_ok or reap_fail (7 nodes). No path exceeds seven steps.
	testing.expect_value(t, visited, 4 * (1 + 3 + 7))
}

@(test)
test_stop_op_names_roundtrip :: proc(t: ^testing.T) {
	for op in Stop_Op {
		parsed, ok := stop_op_parse(stop_op_name(op))
		testing.expect(t, ok && parsed == op)
	}
	_, ok := stop_op_parse("nope")
	testing.expect(t, !ok)
}
