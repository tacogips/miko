package claude

// Pure per-attempt lifecycle. The production event loop drives every child
// state change through life_step, and claude/driver.qnt models exactly this
// machine; claude/replay compares the two after every step. No I/O here.

LIFE_MAX_RETRIES :: 1 // mirrors the core default {2 attempts}

Phase :: enum u8 {
	Ready,
	Spawned,
	Submitted,
	Streaming,
	Result_Pending,
	Stopping,
	Killed,
	Reaped,
	Closed,
}

Life_Op :: enum u8 {
	Init,
	Spawn,
	Setup_Fail,
	Spawn_Fail,
	Write,
	Submit_Done,
	Emit,
	Result,
	Provider_Fail,
	Deny,
	Cancel,
	Deadline,
	Fault,
	Term,
	Kill,
	Overrun,
	Exit_Ok,
	Exit_Bad,
	Close_Pipes,
	Reap, // waitpid returned the status
	Release, // the leader was released without a status: waitpid failed or ownership was lost
	Finish,
	Retry,
	Close,
}

Life :: struct {
	phase:                                  Phase,
	spawns, reaps, releases, closes, retries: int,
	unconsumed:                             bool, // this attempt's leader was released without a status
	stdin_open, out_open:                   bool,
	exited, clean, group_killed, termed:    bool,
	written, complete, visible:             bool,
	sealed, vis_at_seal:                    bool,
	denied, cancelled, failed:              bool,
	result_ok, known, overrun:              bool,
	done, success, retryable, transient:    bool,
	granted, bad_retry:                     bool,
}

life_op_name :: proc(op: Life_Op) -> string {
	switch op {
	case .Init:          return "init"
	case .Spawn:         return "spawn"
	case .Setup_Fail:    return "setup_fail"
	case .Spawn_Fail:    return "spawn_fail"
	case .Write:         return "write"
	case .Submit_Done:   return "submit_done"
	case .Emit:          return "emit"
	case .Result:        return "result"
	case .Provider_Fail: return "provider_fail"
	case .Deny:          return "deny"
	case .Cancel:        return "cancel"
	case .Deadline:      return "deadline"
	case .Fault:         return "fault"
	case .Term:          return "term"
	case .Kill:          return "kill"
	case .Overrun:       return "overrun"
	case .Exit_Ok:       return "exit_ok"
	case .Exit_Bad:      return "exit_bad"
	case .Close_Pipes:   return "close_pipes"
	case .Reap:          return "reap"
	case .Release:       return "release"
	case .Finish:        return "finish"
	case .Retry:         return "retry"
	case .Close:         return "close"
	}
	return "?"
}

life_op_parse :: proc(name: string) -> (op: Life_Op, ok: bool) {
	for candidate in Life_Op {
		if life_op_name(candidate) == name {
			return candidate, true
		}
	}
	return .Init, false
}

phase_name :: proc(p: Phase) -> string {
	switch p {
	case .Ready:          return "Ready"
	case .Spawned:        return "Spawned"
	case .Submitted:      return "Submitted"
	case .Streaming:      return "Streaming"
	case .Result_Pending: return "Result_Pending"
	case .Stopping:       return "Stopping"
	case .Killed:         return "Killed"
	case .Reaped:         return "Reaped"
	case .Closed:         return "Closed"
	}
	return "?"
}

life_live :: proc(l: ^Life) -> int {
	return l.spawns - l.reaps - l.releases
}

// life_child_phase: a child exists and no stop has begun.
@(private = "file")
in_flight :: proc(l: ^Life) -> bool {
	#partial switch l.phase {
	case .Spawned, .Submitted, .Streaming, .Result_Pending:
		return true
	}
	return false
}

@(private = "file")
seal :: proc(l: ^Life) {
	l.sealed = true
	l.vis_at_seal = l.visible
}

@(private = "file")
begin_stop :: proc(l: ^Life) {
	seal(l)
	l.stdin_open = false
	l.phase = .Stopping
}

// life_may_emit is the only gate production code consults before delivering
// an event to the sink.
life_may_emit :: proc(l: ^Life) -> bool {
	#partial switch l.phase {
	case .Spawned, .Submitted, .Streaming:
		return !l.sealed
	}
	return false
}

// life_step applies one operation and reports whether it was enabled. A
// disabled operation leaves the state untouched.
life_step :: proc(l: ^Life, op: Life_Op) -> bool {
	// Closed is absorbing: only Init (a fresh model instance) leaves it.
	if l.phase == .Closed && op != .Init {
		return false
	}
	switch op {
	case .Init:
		l^ = Life{}
		return true

	case .Spawn:
		if l.phase != .Ready || l.cancelled || life_live(l) != 0 { return false }
		l.spawns += 1
		l.phase = .Spawned
		l.stdin_open = true
		l.out_open = true
		l.exited = false
		l.clean = false
		l.group_killed = false
		return true

	case .Setup_Fail:
		if l.phase != .Ready || l.cancelled { return false }
		l.failed = true
		l.transient = true
		l.phase = .Reaped
		return true

	case .Spawn_Fail:
		if l.phase != .Ready || l.cancelled { return false }
		l.failed = true
		l.phase = .Reaped
		return true

	case .Write:
		if (l.phase != .Spawned && l.phase != .Submitted) || !l.stdin_open || l.sealed { return false }
		l.written = true
		l.phase = .Submitted
		return true

	case .Submit_Done:
		if l.phase != .Submitted || !l.stdin_open || l.sealed { return false }
		l.stdin_open = false
		l.complete = true
		l.phase = .Streaming
		return true

	case .Emit:
		if !life_may_emit(l) { return false }
		l.visible = true
		return true

	case .Result:
		if !life_may_emit(l) || l.result_ok { return false }
		l.result_ok = true
		l.known = true
		l.stdin_open = false
		l.phase = .Result_Pending
		return true

	case .Provider_Fail:
		if !life_may_emit(l) || l.result_ok { return false }
		l.known = true
		l.failed = true
		begin_stop(l)
		return true

	case .Deny:
		if !in_flight(l) || l.sealed { return false }
		l.denied = true
		l.visible = true
		l.failed = true
		begin_stop(l)
		return true

	case .Cancel:
		if l.done || l.phase == .Closed || l.cancelled { return false }
		l.cancelled = true
		l.failed = true
		if l.phase == .Ready {
			seal(l)
			l.phase = .Reaped
		} else if in_flight(l) {
			begin_stop(l)
		} else {
			seal(l)
		}
		return true

	case .Deadline, .Fault:
		if !in_flight(l) || l.sealed { return false }
		l.failed = true
		begin_stop(l)
		return true

	case .Term:
		if l.phase != .Stopping || l.exited { return false }
		l.termed = true
		return true

	case .Kill:
		if l.phase == .Stopping && l.termed && !l.exited {
			l.phase = .Killed
			l.group_killed = true
			return true
		}
		if life_live(l) == 1 && l.exited && !l.group_killed {
			l.group_killed = true
			return true
		}
		return false

	case .Overrun:
		if l.phase != .Killed || l.exited || l.overrun { return false }
		l.overrun = true
		return true

	case .Exit_Ok, .Exit_Bad:
		if life_live(l) != 1 || l.exited { return false }
		l.exited = true
		l.clean = op == .Exit_Ok
		return true

	case .Close_Pipes:
		if !l.exited || (!l.stdin_open && !l.out_open) { return false }
		l.stdin_open = false
		l.out_open = false
		return true

	case .Reap:
		if life_live(l) != 1 || !l.exited || l.stdin_open || l.out_open || !l.group_killed { return false }
		l.reaps += 1
		l.phase = .Reaped
		return true

	case .Release:
		// No kill is required: a lost leader is never signaled. Never both a
		// reap and a release for one child (life_live is 1 only once).
		if life_live(l) != 1 || !l.exited || l.stdin_open || l.out_open { return false }
		l.releases += 1
		l.unconsumed = true
		l.phase = .Reaped
		return true

	case .Finish:
		if l.phase != .Reaped || l.done { return false }
		ok := l.result_ok && l.complete && l.clean && l.exited && !l.failed &&
		      !l.overrun && !l.cancelled && !l.denied && !l.unconsumed
		l.done = true
		l.success = ok
		l.failed = !ok
		l.retryable = !ok && l.transient && !l.written && !l.visible && !l.cancelled && !l.known
		return true

	case .Retry:
		if l.phase == .Closed || l.closes != 0 { return false }
		if !l.done || !l.retryable || l.retries >= LIFE_MAX_RETRIES || l.cancelled { return false }
		unsafe := l.written || l.visible || l.cancelled || l.known
		spawns, reaps, releases, closes, retries := l.spawns, l.reaps, l.releases, l.closes, l.retries
		bad := l.bad_retry || unsafe
		l^ = Life{}
		l.spawns, l.reaps, l.releases, l.closes, l.retries = spawns, reaps, releases, closes, retries + 1
		l.bad_retry = bad
		return true

	case .Close:
		if l.closes != 0 || life_live(l) != 0 { return false }
		if !(l.done || (l.phase == .Ready && l.spawns == 0)) { return false }
		l.closes = 1
		l.retryable = false
		l.phase = .Closed
		return true
	}
	return false
}

// life_safe is the Odin counterpart of the Quint `safe` invariant.
life_safe :: proc(l: ^Life) -> bool {
	if life_live(l) > 1 || life_live(l) < 0 || l.reaps + l.releases > l.spawns { return false }
	if l.granted || l.bad_retry || l.closes > 1 { return false }
	if l.sealed && l.visible != l.vis_at_seal { return false }
	if l.unconsumed && (l.releases == 0 || l.success) { return false }
	if l.success {
		if !(l.result_ok && l.complete && l.clean && l.exited && !l.overrun && !l.unconsumed &&
		     !l.cancelled && !l.denied && (l.phase == .Reaped || l.phase == .Closed)) {
			return false
		}
	}
	if l.retryable && (l.written || l.visible || l.cancelled || l.known) { return false }
	if l.phase == .Closed && (life_live(l) != 0 || l.stdin_open || l.out_open || l.retryable) { return false }
	// Exactly one close, and it is what puts the session in Closed.
	if (l.closes == 1) != (l.phase == .Closed) { return false }
	return true
}
