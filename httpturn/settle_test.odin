package httpturn

// Settlement invariants checked over every input trace up to a fixed depth, the
// finite counterpart of httpturn/proofs/Settlement.lean.

import "core:testing"

@(private = "file")
INPUTS :: len(Input) * 2

@(private = "file")
check_invariants :: proc(t: ^testing.T, s: Settle, prev: Settle, in_: Input) -> bool {
	good := true
	expect :: proc(t: ^testing.T, ok: bool, what: string, good: ^bool) {
		if !ok {
			good^ = false
			testing.expectf(t, false, "invariant violated: %s", what)
		}
	}
	expect(t, s.sends <= 1, "at most one send", &good)
	expect(t, !s.retryable, "never retryable", &good)
	expect(t, s.stopped == (s.phase == .Failed), "stop iff failed", &good)
	expect(t, (s.phase == .Failed) == (s.fault != .None), "fault iff failed", &good)
	if s.phase == .Success {
		expect(t, s.sends == 1 && s.head && s.evidence && !s.unknown && s.fault == .None, "success needs send, head, evidence", &good)
	}
	if s.phase == .Failed && s.head && s.fault != .Status {
		expect(t, s.unknown, "failure after an accepted head is uncertain", &good)
	}
	if s.unknown {
		expect(t, s.sends == 1, "uncertainty needs a send", &good)
	}
	if s.phase == .Evidence {
		expect(t, s.evidence && s.head, "evidence implies head", &good)
	}
	if s.trailer {
		expect(t, s.evidence, "a trailer follows evidence", &good)
	}
	if s.sends == 0 {
		expect(t, !s.unknown && !s.head, "no send, no effect", &good)
	}
	if settled(prev) {
		expect(t, s == prev, "settled states absorb every input", &good)
	}
	if prev.fault != .None {
		expect(t, s.fault == prev.fault, "first failure preserved", &good)
	}
	if s.phase == .Failed || prev.phase == .Failed {
		expect(t, s.emits == prev.emits, "no emission after failure", &good)
	}
	expect(t, s.emits <= prev.emits + 1, "at most one emission per input", &good)
	return good
}

@(test)
settle_invariants_hold_over_every_short_trace :: proc(t: ^testing.T) {
	DEPTH :: 4
	total := 1
	for _ in 0 ..< DEPTH {
		total *= INPUTS
	}
	for n in 0 ..< total {
		s: Settle
		rest := n
		for _ in 0 ..< DEPTH {
			code := rest % INPUTS
			rest /= INPUTS
			in_ := Input(code / 2)
			wrote := code % 2 == 1
			prev := s
			status: u16 = 0
			if in_ == .Head {
				status = 200
			} else if in_ == .Bad_Status {
				status = 429
			}
			v := settle_step(&s, in_, wrote, status)
			if !check_invariants(t, s, prev, in_) {
				return
			}
			testing.expect(t, v.stop == (s.phase == .Failed))
			if v.emit {
				testing.expect(t, s.phase == .Body || s.phase == .Evidence)
			}
		}
	}
}

@(private = "file")
drive :: proc(s: ^Settle, steps: ..Input) {
	for in_ in steps {
		status: u16 = 0
		if in_ == .Head {
			status = 200
		}
		settle_step(s, in_, true, status)
	}
}

@(test)
settle_reaches_success_only_through_the_full_path :: proc(t: ^testing.T) {
	s: Settle
	drive(&s, .Admit, .Head, .Delta, .Usage, .Terminal, .Trailer, .Eof)
	testing.expect_value(t, s.phase, Phase.Success)
	testing.expect_value(t, s.emits, u32(2))
	testing.expect(t, !s.unknown)

	// Every strict prefix and every deviation fails or stays unsettled.
	skip := [?]Input{.Admit, .Head, .Terminal, .Eof}
	for omit in skip {
		z: Settle
		for in_ in ([?]Input{.Admit, .Head, .Terminal, .Eof}) {
			if in_ != omit {
				drive(&z, in_)
			}
		}
		testing.expect(t, z.phase != .Success)
	}
}

@(test)
settle_stop_after_evidence_invalidates_success :: proc(t: ^testing.T) {
	for stop in ([?]Input{.Cancel, .Expire, .Revoke, .Fail, .Sink_Stop}) {
		s: Settle
		drive(&s, .Admit, .Head, .Terminal, stop)
		testing.expect_value(t, s.phase, Phase.Failed)
		testing.expect(t, s.unknown)
		testing.expect(t, s.evidence)
		drive(&s, .Eof)
		testing.expect_value(t, s.phase, Phase.Failed)
	}
}

@(test)
settle_distinguishes_known_refusal_from_uncertain_delivery :: proc(t: ^testing.T) {
	s: Settle
	settle_step(&s, .Admit, false)
	settle_step(&s, .Bad_Status, true, 429)
	testing.expect_value(t, s.fault, Fault.Status)
	testing.expect_value(t, s.status, u16(429))
	testing.expect(t, !s.unknown)

	pre: Settle
	settle_step(&pre, .Admit, false)
	settle_step(&pre, .Fail, false) // verified before the first byte
	testing.expect(t, !pre.unknown)
	post: Settle
	settle_step(&post, .Admit, false)
	settle_step(&post, .Fail, true)
	testing.expect(t, post.unknown)
	cancelled: Settle
	settle_step(&cancelled, .Admit, false)
	settle_step(&cancelled, .Cancel, true)
	testing.expect(t, cancelled.unknown)
	testing.expect_value(t, cancelled.fault, Fault.Cancelled)
	rejected: Settle
	settle_step(&rejected, .Reject, false)
	testing.expect_value(t, rejected.sends, u8(0))
	testing.expect(t, !rejected.unknown)
	late: Settle
	settle_step(&late, .Cancel, false)
	settle_step(&late, .Admit, false)
	testing.expect_value(t, late.sends, u8(0))
}
