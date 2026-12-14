package claude

// Pure arithmetic used by the stdout reader and the clock logic. Every
// procedure here is mirrored by a definition in proofs/Claude.lean and by the
// boundary vectors in bounds_test.odin. None of them can wrap.

// accept_count accepts n more units iff n <= cap - used (requires used <= cap).
// Rejection leaves the counter unchanged.
accept_count :: proc(used, n, cap: u64) -> (new_used: u64, ok: bool) {
	if used > cap || n > cap - used {
		return used, false
	}
	return used + n, true
}

// Stream_Counters tracks the bytes of the current stdout line (frame) and the
// cumulative raw stdout of the turn including delimiters.
Stream_Counters :: struct {
	frame, turn: u64,
}

// take_bytes accounts for n payload bytes optionally followed by the LF that
// ends the line. The LF counts toward the turn only; it resets the frame
// counter. A rejected step leaves both counters untouched.
take_bytes :: proc(c: ^Stream_Counters, n: u64, lf: bool, frame_cap, turn_cap: u64) -> bool {
	frame, ok_frame := accept_count(c.frame, n, frame_cap)
	if !ok_frame {
		return false
	}
	turn, ok_turn := accept_count(c.turn, n, turn_cap)
	if !ok_turn {
		return false
	}
	if lf {
		t2, ok_lf := accept_count(turn, 1, turn_cap)
		if !ok_lf {
			return false
		}
		turn = t2
		frame = 0
	}
	c.frame = frame
	c.turn = turn
	return true
}

// remaining_ms is saturating: max(0, budget - elapsed).
remaining_ms :: proc(budget, elapsed: u64) -> u64 {
	if elapsed >= budget {
		return 0
	}
	return budget - elapsed
}

// add_checked adds two counts and fails instead of wrapping.
add_checked :: proc(a, b: u64) -> (sum: u64, ok: bool) {
	if b > max(u64) - a {
		return 0, false
	}
	return a + b, true
}

// add3_checked is the three-term token sum (fresh + cache creation + cache read).
add3_checked :: proc(a, b, c: u64) -> (sum: u64, ok: bool) {
	s1, ok1 := add_checked(a, b)
	if !ok1 {
		return 0, false
	}
	return add_checked(s1, c)
}
