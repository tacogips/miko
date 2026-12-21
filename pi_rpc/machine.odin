package pi_rpc

// Pure decision core for one Pi turn: one prompt issuance, bounded display,
// recovery gating, one terminal decision and one release. No I/O, no clock, no
// allocation. recovery.qnt models the same operations and replay/ drives this
// code with the model's traces. A rejected operation returns false and leaves
// the state unchanged; the driver then fails the turn with a protocol error.

import "../agent"
import "../wire"

Phase :: enum u8 {
	Setup, // get_state (and set_model) not yet acknowledged
	Ready, // setup acknowledged, prompt not yet issued
	Written, // first prompt byte written, response pending
	Streaming, // prompt started
	Failed, // assistant error evidence latched
	Retrying, // auto_retry_start after a failed attempt
	Fresh, // fresh successful assistant message_end during retry
	Ended, // auto_retry_end success after fresh evidence
	Final, // matching final agent_end after recovery
	Handled, // prompt disposition handled
	Settled, // agent_settled: provisional success, drain pending
	Done, // terminal decision taken
}

Fault :: enum u8 {
	None,
	Protocol,
	Provider,
	Process,
	Dialog,
	Tool,
	Cancelled,
	Timeout,
	Memory,
	Empty,
}

Machine :: struct {
	phase:                                         Phase,
	issued:                                        u8,
	exposed, definitive, tainted, conflict, ended: bool,
	texts:                                         u32,
	bytes:                                         u64,
	usage:                                         agent.Usage,
	summary:                                       Summary,
	fault:                                         Fault,
	terminal, success, released:                   bool,
}

// Delivery is uncertain from the first prompt byte until definitive evidence.
machine_unknown :: proc(m: Machine) -> bool {
	return m.exposed && !m.definitive
}

machine_fail :: proc(m: ^Machine, fault: Fault, definitive := false) -> bool {
	if m.terminal || fault == .None {
		return false
	}
	m.fault = fault
	m.terminal = true
	m.success = false
	m.phase = .Done
	if definitive {
		m.definitive = true
	}
	return true
}

machine_setup_done :: proc(m: ^Machine) -> bool {
	if m.phase != .Setup {
		return false
	}
	m.phase = .Ready
	return true
}

// The first positive prompt write: single issuance, exposure latched.
machine_write :: proc(m: ^Machine) -> bool {
	if m.phase != .Ready || m.issued != 0 {
		return false
	}
	m.issued = 1
	m.exposed = true
	m.phase = .Written
	return true
}

machine_started :: proc(m: ^Machine) -> bool {
	if m.phase != .Written {
		return false
	}
	m.phase = .Streaming
	return true
}

machine_handled :: proc(m: ^Machine) -> bool {
	if m.phase != .Written {
		return false
	}
	m.phase = .Handled
	return true
}

// Display text of n bytes. n == 0 only checks the phase.
machine_delta :: proc(m: ^Machine, n: u64) -> bool {
	if m.phase != .Streaming && m.phase != .Retrying {
		return false
	}
	if n == 0 {
		return true
	}
	total, ok := wire.accept_count(m.bytes, n, TEXT_LIMIT)
	if !ok {
		return false
	}
	m.bytes = total
	m.texts += 1
	return true
}

// Summaries of one attempt must agree where both are known.
merge_summary :: proc(into: ^Summary, next: Summary) -> bool {
	if into.status != 0 && next.status != 0 && into.status != next.status {
		return false
	}
	if into.code != .None && next.code != .None && into.code != next.code {
		return false
	}
	if next.status != 0 {
		into.status = next.status
	}
	if next.code != .None {
		into.code = next.code
	}
	return true
}

// Assistant error evidence from an update, a message_end or an agent_end.
machine_failure :: proc(m: ^Machine, s: Summary) -> bool {
	switch m.phase {
	case .Streaming:
		m.tainted = m.texts > 0
		m.phase = .Failed
		m.usage = {}
		m.summary = s
	case .Failed:
		merged := m.summary
		if !merge_summary(&merged, s) {
			return false
		}
		m.summary = merged
	case .Retrying:
		// A second failed attempt makes recovery impossible.
		m.conflict = true
		m.usage = {}
	case .Setup, .Ready, .Written, .Fresh, .Ended, .Final, .Handled, .Settled, .Done:
		return false
	}
	return true
}

// A successful assistant message_end. Failure is never cleared by a later stop.
machine_snapshot :: proc(m: ^Machine, u: agent.Usage) -> bool {
	switch m.phase {
	case .Streaming:
		m.usage = u
	case .Failed:
	case .Retrying:
		if m.conflict || m.tainted {
			return false
		}
		m.usage = u
		m.phase = .Fresh
	case .Setup, .Ready, .Written, .Fresh, .Ended, .Final, .Handled, .Settled, .Done:
		return false
	}
	return true
}

machine_retry_start :: proc(m: ^Machine) -> bool {
	if m.phase != .Failed || m.tainted {
		return false
	}
	m.phase = .Retrying
	return true
}

// auto_retry_end. A failed retry is a definitive provider failure.
machine_retry_end :: proc(m: ^Machine, ok: bool) -> bool {
	if ok {
		if m.phase != .Fresh {
			return false
		}
		m.phase = .Ended
		return true
	}
	if m.phase == .Failed || m.phase == .Retrying || m.phase == .Fresh {
		return machine_fail(m, .Provider, true)
	}
	return false
}

// The last assistant of agent_end, or none. Replaces the final snapshot; it is
// never merged with an earlier one.
machine_agent_end :: proc(m: ^Machine, has_assistant: bool, u: agent.Usage) -> bool {
	switch m.phase {
	case .Streaming:
		if m.ended {
			return false
		}
		m.ended = true
		if has_assistant {
			m.usage = u
		}
	case .Failed:
	case .Ended:
		if !has_assistant {
			return false
		}
		m.usage = u
		m.phase = .Final
	case .Setup, .Ready, .Written, .Retrying, .Fresh, .Final, .Handled, .Settled, .Done:
		return false
	}
	return true
}

// agent_settled. A latched failure ends as a definitive provider failure, an
// empty answer as an empty response; otherwise success is provisional.
machine_settled :: proc(m: ^Machine) -> bool {
	switch m.phase {
	case .Streaming, .Final:
		if m.texts == 0 {
			return machine_fail(m, .Empty, true)
		}
		m.phase = .Settled
		return true
	case .Failed:
		return machine_fail(m, .Provider, true)
	case .Setup, .Ready, .Written, .Retrying, .Fresh, .Ended, .Handled, .Settled, .Done:
		return false
	}
	return false
}

// Clean EOF and exit zero after a provisional success.
machine_drained :: proc(m: ^Machine) -> bool {
	if m.phase != .Settled && m.phase != .Handled {
		return false
	}
	m.phase = .Done
	m.terminal = true
	m.success = true
	m.definitive = true
	return true
}

machine_release :: proc(m: ^Machine) -> bool {
	if !m.terminal || m.released {
		return false
	}
	m.released = true
	return true
}
