package process

// Pure model of the child shutdown sequence. shutdown() in child.odin performs
// no signal, close or wait without first applying the matching operation here,
// and process/stop.qnt plus process/proofs/Stop.lean describe exactly this
// machine. No I/O in this file.
//
// Every operation here is one physical action or one physical observation, and
// shutdown() applies it only when it is enabled:
//   Term, Escalate, Residual_Kill  one kill(2) to the group (the only signals)
//   Close_Pipes                    both parent ends closed
//   Reap_Ok / Reap_Fail            one waitpid(2) that did / did not return the
//                                  status (never both, never retried after failure)
//   Release_Lost                   ownership released with no syscall at all
//   Exit_Seen / Exit_Lost / Overrun observations and a latched budget expiry
// There is no signal inside the overrun wait: the group already received KILL
// at Escalate, KILL cannot be caught, and re-sending cannot help a leader the
// kernel has not yet reported.
//
// Release is the point where the leader identity is gone: waitpid consumed it,
// waitpid failed, or ownership had been lost. Nothing may signal the group
// after release, and nothing may signal after the leader's identity was
// confirmed lost, because the process id may then belong to another group.

Stop_Op :: enum u8 {
	Init,
	Exit_Seen, // the leader exit was observed without consuming it
	Exit_Lost, // the kernel no longer knows the leader (ownership lost)
	Term, // group TERM to a live leader
	Escalate, // group KILL after the grace budget
	Overrun, // the reap budget expired; foreground ownership continues
	Close_Pipes, // both parent ends are closed
	Residual_Kill, // group KILL for descendants while the identity is pinned
	Reap_Ok, // release: waitpid returned the status (consumed exactly once)
	Reap_Fail, // release: waitpid on a confirmed exit failed; nothing consumed
	Release_Lost, // release: ownership was lost, no wait attempted
}

Stop :: struct {
	exited, lost:  bool,
	termed:        bool,
	escalated:     bool,
	overrun:       bool,
	pipes_closed:  bool,
	residual:      bool,
	released:      bool,
	reaped:        bool, // released with a consumed status (never lost, never failed)
	reap_failed:   bool, // released after a failed waitpid; the status is unconsumed
	signals:       int, // group signals sent; every one is enabled only before gone
}

stop_op_name :: proc(op: Stop_Op) -> string {
	switch op {
	case .Init:          return "init"
	case .Exit_Seen:     return "exit_seen"
	case .Exit_Lost:     return "exit_lost"
	case .Term:          return "term"
	case .Escalate:      return "escalate"
	case .Overrun:       return "overrun"
	case .Close_Pipes:   return "close_pipes"
	case .Residual_Kill: return "residual_kill"
	case .Reap_Ok:       return "reap_ok"
	case .Reap_Fail:     return "reap_fail"
	case .Release_Lost:  return "release_lost"
	}
	return "?"
}

stop_op_parse :: proc(name: string) -> (op: Stop_Op, ok: bool) {
	for candidate in Stop_Op {
		if stop_op_name(candidate) == name {
			return candidate, true
		}
	}
	return .Init, false
}

// stop_step applies one operation and reports whether it was enabled. A
// disabled operation leaves the state untouched.
stop_step :: proc(s: ^Stop, op: Stop_Op) -> bool {
	if s.released && op != .Init {
		return false
	}
	gone := s.exited || s.lost
	switch op {
	case .Init:
		s^ = Stop{}
		return true
	case .Exit_Seen:
		if gone { return false }
		s.exited = true
		return true
	case .Exit_Lost:
		if gone { return false }
		s.lost = true
		return true
	case .Term:
		if gone || s.termed { return false }
		s.termed = true
		s.signals += 1
		return true
	case .Escalate:
		if gone || !s.termed || s.escalated { return false }
		s.escalated = true
		s.signals += 1
		return true
	case .Overrun:
		if gone || !s.escalated || s.overrun { return false }
		s.overrun = true
		return true
	case .Close_Pipes:
		if !gone || s.pipes_closed { return false }
		s.pipes_closed = true
		return true
	case .Residual_Kill:
		if !s.exited || s.lost || !s.pipes_closed || s.residual { return false }
		s.residual = true
		s.signals += 1
		return true
	case .Reap_Ok:
		if !s.exited || s.lost || !s.pipes_closed { return false }
		s.released = true
		s.reaped = true
		return true
	case .Reap_Fail:
		if !s.exited || s.lost || !s.pipes_closed { return false }
		s.released = true
		s.reap_failed = true
		return true
	case .Release_Lost:
		if !s.lost || !s.pipes_closed { return false }
		s.released = true
		return true
	}
	return false
}

// stop_enabled reports whether op would be enabled without applying it. The
// reap attempt asks this before it calls waitpid.
stop_enabled :: proc(s: Stop, op: Stop_Op) -> bool {
	probe := s
	return stop_step(&probe, op)
}

// stop_safe is the Odin counterpart of the Quint `safe` invariant.
stop_safe :: proc(s: ^Stop) -> bool {
	if s.exited && s.lost { return false }
	if s.released && !(s.pipes_closed && (s.exited || s.lost)) { return false }
	if s.reaped && (!s.released || s.lost || s.reap_failed) { return false }
	if s.reap_failed && (!s.released || s.lost || !s.exited) { return false }
	if s.released && s.reaped == (s.lost || s.reap_failed) { return false }
	if s.residual && (s.lost || !s.exited || !s.pipes_closed) { return false }
	if s.escalated && !s.termed { return false }
	if s.overrun && !s.escalated { return false }
	return true
}
