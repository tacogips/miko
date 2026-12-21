package cursor

import "core:testing"

// The settlement invariants hold on every state reachable within a bounded
// number of operations, and the operations refuse out-of-order evidence.

Op :: enum u8 {
	Admit,
	Reject,
	Launch_Failed,
	Spawn,
	Progress,
	Session_A,
	Session_B,
	Result,
	Result_Blank,
	Failure,
	Eof,
	Exit_Clean,
	Exit_Bad,
	Cancel,
	Release_Clean,
	Release_Bad,
	Commit,
}

apply :: proc(m: ^Machine, op: Op) -> bool {
	switch op {
	case .Admit:
		return machine_admit(m)
	case .Reject:
		return machine_reject(m, .Invalid)
	case .Launch_Failed:
		return machine_launch_failed(m)
	case .Spawn:
		return machine_spawn(m)
	case .Progress:
		return machine_progress(m)
	case .Session_A:
		return machine_session(m, 1)
	case .Session_B:
		return machine_session(m, 2)
	case .Result:
		return machine_result(m, false, false)
	case .Result_Blank:
		return machine_result(m, true, false)
	case .Failure:
		return machine_failure(m)
	case .Eof:
		return machine_eof(m)
	case .Exit_Clean:
		return machine_exit(m, true)
	case .Exit_Bad:
		return machine_exit(m, false)
	case .Cancel:
		return machine_fail(m, .Cancelled)
	case .Release_Clean:
		return machine_release(m, true)
	case .Release_Bad:
		return machine_release(m, false)
	case .Commit:
		return machine_commit(m)
	}
	return false
}

safe :: proc(m: Machine) -> bool {
	if m.launches > 1 || m.terminals > 1 || m.spawned != (m.launches == 1) {
		return false
	}
	if m.released && !m.spawned {
		return false
	}
	if m.success {
		if m.phase != .Done || m.fault != .None || m.terminals != 1 || !m.spawned || !m.eof {
			return false
		}
		if !m.exited || !m.exit_clean || !m.released || !m.release_clean {
			return false
		}
	}
	if m.fault != .None && m.success {
		return false
	}
	if m.phase == .Done && !m.success && m.fault == .None {
		return false
	}
	if m.phase == .Drained && !(m.terminals == 1 && m.exited && m.exit_clean && m.fault == .None) {
		return false
	}
	return true
}

key :: proc(m: Machine) -> u64 {
	packed: u64
	push :: proc(into: ^u64, bits: uint, v: u64) {
		into^ = into^ << bits | v
	}
	push(&packed, 3, u64(m.phase))
	push(&packed, 2, u64(m.launches))
	push(&packed, 2, u64(m.terminals))
	push(&packed, 2, u64(m.session))
	push(&packed, 4, u64(m.fault))
	for flag in ([?]bool{m.spawned, m.eof, m.exited, m.exit_clean, m.released, m.release_clean, m.usage, m.success}) {
		push(&packed, 1, u64(flag))
	}
	return packed
}

@(test)
exhaustive_exploration_preserves_the_invariants :: proc(t: ^testing.T) {
	// Every state reachable from the fresh machine, to a fixed point.
	seen := make(map[u64]bool)
	defer delete(seen)
	frontier := make([dynamic]Machine)
	defer delete(frontier)
	append(&frontier, Machine{})
	seen[key(Machine{})] = true
	reached_success := false
	for len(frontier) > 0 {
		m := pop(&frontier)
		for op in Op {
			next := m
			accepted := apply(&next, op)
			if !accepted && next != m {
				testing.expectf(t, false, "a refused %v changed the state", op)
				return
			}
			if !safe(next) {
				testing.expectf(t, false, "%v broke the invariant: %v", op, next)
				return
			}
			// A second launch is never enabled once a child existed.
			if next.spawned {
				again := next
				testing.expect(t, !machine_spawn(&again), "a second launch was enabled")
			}
			if next.success {
				reached_success = true
			}
			if accepted && !seen[key(next)] {
				seen[key(next)] = true
				append(&frontier, next)
			}
		}
	}
	testing.expect(t, reached_success, "the exploration reaches a committed success")
	testing.expect(t, len(seen) > 20, "the exploration is not vacuous")
}

@(test)
success_needs_every_piece_of_evidence :: proc(t: ^testing.T) {
	order := [?]Op{.Admit, .Spawn, .Progress, .Session_A, .Result, .Eof, .Exit_Clean, .Release_Clean, .Commit}
	for skip in 0 ..< len(order) {
		m: Machine
		for op, i in order {
			if i != skip {
				_ = apply(&m, op)
			}
		}
		// Progress and a session ID are optional and change no evidence.
		optional := order[skip] == .Progress || order[skip] == .Session_A
		testing.expectf(t, m.success == optional, "skipping %v gave success %v", order[skip], m.success)
	}
	m: Machine
	for op in order {
		testing.expectf(t, apply(&m, op), "%v refused in the full order", op)
	}
	testing.expect(t, m.success && !machine_unknown(m), "the full order commits and is known")
	testing.expect(t, !machine_commit(&m), "success is never granted twice")
	testing.expect(t, !machine_release(&m, true), "a second release is refused")
}

@(test)
ambiguous_failure_forbids_a_second_launch :: proc(t: ^testing.T) {
	for fault_op in ([?]Op{.Cancel, .Failure, .Exit_Bad, .Release_Bad, .Result_Blank}) {
		m: Machine
		_ = apply(&m, .Admit)
		_ = apply(&m, .Spawn)
		_ = apply(&m, .Progress)
		if fault_op == .Exit_Bad {
			_ = apply(&m, .Result)
			_ = apply(&m, .Eof)
		}
		_ = apply(&m, fault_op)
		_ = machine_fail(&m, .Cancelled)
		testing.expectf(t, machine_unknown(m), "%v must stay unknown after spawn", fault_op)
		testing.expectf(t, !machine_spawn(&m) && !machine_admit(&m), "%v allowed another launch", fault_op)
		testing.expect(t, !machine_commit(&m), "a failed turn never commits")
	}
	pre: Machine
	_ = apply(&pre, .Admit)
	_ = apply(&pre, .Launch_Failed)
	testing.expect(t, !machine_unknown(pre), "a spawn failure without a child is known")
	testing.expect(t, !machine_spawn(&pre), "no launch after a decided turn")
	testing.expect(t, !machine_release(&pre, true), "nothing was spawned, nothing to release")
}

@(test)
duplicate_results_and_late_records_are_refused :: proc(t: ^testing.T) {
	m: Machine
	_ = apply(&m, .Admit)
	_ = apply(&m, .Spawn)
	testing.expect(t, apply(&m, .Result), "first result")
	testing.expect(t, !apply(&m, .Result), "duplicate result")
	testing.expect(t, !apply(&m, .Progress), "record after the terminal")
	testing.expect_value(t, m.terminals, u8(1))
}

@(test)
conflicting_session_ids_are_refused_and_keep_state :: proc(t: ^testing.T) {
	m: Machine
	_ = apply(&m, .Admit)
	_ = apply(&m, .Spawn)
	testing.expect(t, apply(&m, .Session_A), "first ID")
	testing.expect(t, apply(&m, .Session_A), "same ID again")
	testing.expect(t, !apply(&m, .Session_B), "conflicting ID")
	testing.expect_value(t, m.session, u8(1))
}
