package httpturn

// Settlement decisions for one HTTP turn. The driver feeds every admission,
// frame and host signal through settle_step and obeys the returned verdict, so
// this is the production decision core. httpturn/settlement.qnt models it,
// httpturn/replay replays traces against it and httpturn/proofs/Settlement.lean
// proves the invariants over input traces.
//
// A turn is admitted once at most. The first failure is latched and every later
// input is absorbed without effect. Success needs one admitted send, one
// accepted head, exactly one valid vendor terminal, clean EOF and live control.

Phase :: enum u8 {
	Idle, // nothing sent
	Sent, // dispatched, no head yet
	Body, // accepted head, no terminal evidence
	Evidence, // one valid terminal seen, provisional until clean EOF
	Success,
	Failed,
}

Fault :: enum u8 {
	None,
	Admission, // rejected before any send
	Status, // non-2xx head
	Protocol, // malformed, partial, misordered or oversized input
	Late, // content after the terminal
	Duplicate, // a second terminal
	Missing, // EOF without terminal evidence
	Provider, // provider error envelope
	Transport, // transport failure
	Cancelled,
	Expired,
	Revoked,
	Sink, // the event sink refused an event
}

Input :: enum u8 {
	Admit, // send admitted and about to be dispatched
	Reject, // admission refused before any send
	Head, // 2xx head
	Bad_Status, // non-2xx head, status preserved
	Delta, // answer or thinking content
	Usage, // usage snapshot
	Terminal, // valid vendor terminal evidence
	Trailer, // documented framing after the terminal
	Bad_Frame, // malformed, partial, oversized or unknown input
	Provider_Error, // provider error envelope
	Eof, // clean end of response
	Fail, // transport failure
	Cancel,
	Expire,
	Revoke,
	Sink_Stop,
}

Settle :: struct {
	phase:     Phase,
	fault:     Fault,
	sends:     u8,
	head:      bool,
	evidence:  bool,
	trailer:   bool, // the one documented framing item after the terminal was seen
	emits:     u32, // content and usage events the driver may deliver
	stopped:   bool, // delivery must stop
	unknown:   bool, // the request may have taken effect
	retryable: bool, // never true, no driver error is retryable
	status:    u16, // numeric status of the head, 0 before one
}

// emit permits delivering this input's event. stop ends delivery.
Verdict :: struct {
	emit, stop: bool,
}

settled :: proc(s: Settle) -> bool {
	return s.phase == .Success || s.phase == .Failed
}

@(private = "file")
fail :: proc(s: ^Settle, fault: Fault, wrote: bool) {
	s.phase = .Failed
	s.fault = fault
	s.stopped = true
	s.unknown = s.sends > 0 && (wrote || s.head)
}

// wrote is the host's possible_write for inputs that carry one. status only
// matters for Head and Bad_Status.
settle_step :: proc(s: ^Settle, in_: Input, wrote: bool, status: u16 = 0) -> Verdict {
	if settled(s^) {
		return Verdict{stop = s.phase == .Failed}
	}
	emit := false
	switch in_ {
	case .Admit:
		if s.phase == .Idle {
			s.phase = .Sent
			s.sends = 1
		} else {
			fail(s, .Protocol, wrote)
		}
	case .Reject:
		if s.phase == .Idle {
			fail(s, .Admission, wrote)
		} else {
			fail(s, .Protocol, wrote)
		}
	case .Head:
		if s.phase == .Sent {
			s.phase = .Body
			s.head = true
			s.status = status
		} else {
			fail(s, .Protocol, wrote)
		}
	case .Bad_Status:
		if s.phase == .Sent {
			// A refusal the provider answered is known, not uncertain.
			s.head = true
			s.status = status
			fail(s, .Status, false)
			s.unknown = false
		} else {
			fail(s, .Protocol, wrote)
		}
	case .Delta:
		switch s.phase {
		case .Body:
			s.emits += 1
			emit = true
		case .Evidence:
			fail(s, .Late, wrote)
		case .Idle, .Sent, .Success, .Failed:
			fail(s, .Protocol, wrote)
		}
	case .Usage:
		switch {
		case s.phase == .Body, s.phase == .Evidence && !s.trailer:
			s.emits += 1
			emit = true
		case s.phase == .Evidence:
			fail(s, .Late, wrote)
		case:
			fail(s, .Protocol, wrote)
		}
	case .Terminal:
		switch s.phase {
		case .Body:
			s.phase = .Evidence
			s.evidence = true
		case .Evidence:
			fail(s, .Duplicate, wrote)
		case .Idle, .Sent, .Success, .Failed:
			fail(s, .Protocol, wrote)
		}
	case .Trailer:
		switch {
		case s.phase == .Evidence && !s.trailer:
			s.trailer = true
		case s.phase == .Evidence:
			fail(s, .Duplicate, wrote)
		case:
			fail(s, .Protocol, wrote)
		}
	case .Bad_Frame:
		fail(s, .Protocol, wrote)
	case .Provider_Error:
		fail(s, .Provider, wrote)
	case .Eof:
		switch s.phase {
		case .Evidence:
			s.phase = .Success
		case .Body, .Sent:
			fail(s, .Missing, wrote)
		case .Idle, .Success, .Failed:
			fail(s, .Protocol, wrote)
		}
	case .Fail:
		fail(s, .Transport, wrote)
	case .Cancel:
		fail(s, .Cancelled, wrote)
	case .Expire:
		fail(s, .Expired, wrote)
	case .Revoke:
		fail(s, .Revoked, wrote)
	case .Sink_Stop:
		fail(s, .Sink, wrote)
	}
	return Verdict{emit = emit && s.phase != .Failed, stop = s.phase == .Failed}
}

stop_input :: proc(stop: Stop) -> Input {
	switch stop {
	case .None, .Cancelled:
		return .Cancel
	case .Expired:
		return .Expire
	case .Revoked:
		return .Revoke
	}
	return .Cancel
}
