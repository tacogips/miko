package agent

// Transport-independent session transition logic. run_turn drives this machine
// and agent.qnt models it; replay exercises these exact procedures.
//
// Every transition validates its phase. An illegal call changes nothing except
// `faults`, which tests and the Quint model require to stay zero.

Phase :: enum u8 {
	Initial,
	Opening,
	Ready,
	Prompting,
	Backoff,
	Closing,
	Terminal,
}

Verdict :: enum u8 {
	Pending,
	Success,
	Failure,
	Cancelled,
}

Decision :: enum u8 {
	Rejected,
	Succeeded,
	Failed,
	Cancelled,
	Retry,
}

Machine :: struct {
	policy:                                                       Retry_Policy, // clamped
	phase:                                                        Phase,
	verdict:                                                      Verdict,
	acquired, ever_acquired, cancelled, close_failed:             bool,
	opens, prompts, waits, closes, attempts:                      u32,
	attempt_events, total_events, faults:                         u32,
	next_wait_ms:                                                 u64, // delay scheduled by the last Retry
}

// What the core learned when a prompt returned.
Prompt_Report :: struct {
	ok:              bool, // completed with a usable result
	fatal:           bool, // local failure (for example allocation) that must not retry
	kind:            Error_Kind,
	retryable:       bool,
	unknown_outcome: bool,
}

phase_name :: proc(p: Phase) -> string {
	switch p {
	case .Initial:
		return "initial"
	case .Opening:
		return "opening"
	case .Ready:
		return "ready"
	case .Prompting:
		return "prompting"
	case .Backoff:
		return "backoff"
	case .Closing:
		return "closing"
	case .Terminal:
		return "terminal"
	}
	return "?"
}

verdict_name :: proc(v: Verdict) -> string {
	switch v {
	case .Pending:
		return "pending"
	case .Success:
		return "success"
	case .Failure:
		return "failure"
	case .Cancelled:
		return "cancelled"
	}
	return "?"
}

machine_init :: proc(policy: Retry_Policy) -> Machine {
	return Machine{policy = clamp_retry(policy)}
}

// Cancellation latches. After Terminal it has no effect.
machine_cancel :: proc(m: ^Machine) {
	if m.phase != .Terminal {
		m.cancelled = true
	}
}

// Validation failed before any callback ran.
machine_reject :: proc(m: ^Machine) {
	if m.phase != .Initial {
		m.faults += 1
		return
	}
	m.verdict = .Failure
	m.phase = .Terminal
}

// True when the caller must now invoke open. A pre-cancel ends the turn with no calls.
machine_start_open :: proc(m: ^Machine) -> bool {
	if m.phase != .Initial {
		m.faults += 1
		return false
	}
	if m.cancelled {
		m.verdict = .Cancelled
		m.phase = .Terminal
		return false
	}
	m.phase = .Opening
	m.opens += 1
	return true
}

machine_open_done :: proc(m: ^Machine, ok: bool) {
	if m.phase != .Opening {
		m.faults += 1
		return
	}
	if ok {
		m.acquired = true
		m.ever_acquired = true
		m.phase = .Ready
		return
	}
	m.verdict = .Cancelled if m.cancelled else .Failure
	m.phase = .Terminal
}

// True when the caller must now invoke prompt. Increments the attempt counter.
machine_start_prompt :: proc(m: ^Machine) -> bool {
	if m.phase != .Ready || !m.acquired {
		m.faults += 1
		return false
	}
	if m.cancelled {
		m.verdict = .Cancelled
		m.phase = .Closing
		return false
	}
	m.attempts += 1
	m.prompts += 1
	m.attempt_events = 0
	m.phase = .Prompting
	return true
}

machine_event :: proc(m: ^Machine) {
	if m.phase != .Prompting || m.cancelled {
		m.faults += 1
		return
	}
	m.attempt_events += 1
	m.total_events += 1
}

retry_eligible :: proc(m: ^Machine, r: Prompt_Report) -> bool {
	if r.kind != .Transport || !r.retryable || r.unknown_outcome {
		return false
	}
	return m.attempt_events == 0 && !m.cancelled && m.attempts < m.policy.max_attempts
}

machine_prompt_done :: proc(m: ^Machine, r: Prompt_Report) -> Decision {
	if m.phase != .Prompting {
		m.faults += 1
		return .Rejected
	}
	if r.fatal {
		m.verdict = .Failure
		m.phase = .Closing
		return .Failed
	}
	if m.cancelled {
		m.verdict = .Cancelled
		m.phase = .Closing
		return .Cancelled
	}
	if r.ok {
		m.verdict = .Success
		m.phase = .Closing
		return .Succeeded
	}
	if retry_eligible(m, r) {
		m.next_wait_ms = retry_delay(m.policy, m.attempts)
		m.phase = .Backoff
		return .Retry
	}
	m.verdict = .Failure
	m.phase = .Closing
	return .Failed
}

// The backoff wait finished (or was interrupted; cancellation is latched separately).
machine_wait_done :: proc(m: ^Machine) {
	if m.phase != .Backoff {
		m.faults += 1
		return
	}
	if m.cancelled {
		m.verdict = .Cancelled
		m.phase = .Closing
		return
	}
	m.waits += 1
	m.phase = .Ready
}

// True when the caller must invoke close exactly once.
machine_start_close :: proc(m: ^Machine) -> bool {
	if m.phase != .Closing || !m.acquired {
		m.faults += 1
		return false
	}
	return true
}

machine_close_done :: proc(m: ^Machine, ok: bool) {
	if m.phase != .Closing || !m.acquired {
		m.faults += 1
		return
	}
	m.closes += 1
	m.acquired = false
	m.close_failed = !ok
	m.phase = .Terminal
}

// The safety predicate shared with agent.qnt.
machine_safe :: proc(m: ^Machine) -> bool {
	if m.faults != 0 {
		return false
	}
	if m.prompts > 0 && !m.ever_acquired {
		return false
	}
	if m.attempts != m.prompts || m.prompts > m.policy.max_attempts {
		return false
	}
	if m.closes > 1 || (m.acquired && m.closes != 0) {
		return false
	}
	if m.waits > m.attempts || m.waits >= m.policy.max_attempts {
		return false
	}
	if m.phase == .Terminal {
		want := u32(1) if m.ever_acquired else u32(0)
		if m.closes != want || m.acquired || m.verdict == .Pending {
			return false
		}
	}
	return true
}
