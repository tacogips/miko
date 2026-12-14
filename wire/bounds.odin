package wire

// LF segmentation and byte accounting shared by both line-oriented stdout
// readers. Every procedure is pure and mirrored by a definition in
// claude/proofs/Claude.lean (accept_count, take) and by the boundary vectors in
// bounds_test.odin. None of them can wrap. Protocol decisions (blank lines,
// banners, limits' error codes) stay with the drivers.

// accept_count accepts n more units iff n <= cap - used (requires used <= cap).
// Rejection leaves the counter unchanged.
accept_count :: proc(used, n, cap: u64) -> (new_used: u64, ok: bool) {
	if used > cap || n > cap - used {
		return used, false
	}
	return used + n, true
}

// Stream_Counters tracks the bytes of the current stdout line (frame) and the
// cumulative raw stdout, including delimiters, of the owner's accounting scope
// (one attempt for Claude, the whole session for Codex).
Stream_Counters :: struct {
	frame, total: u64,
}

// take_bytes accounts for n payload bytes optionally followed by the LF that
// ends the line. A CR is an ordinary payload byte charged to both counters.
// The LF counts toward the total only; it resets the frame counter. The whole
// step is validated before either counter changes, so a rejected step leaves
// both untouched.
take_bytes :: proc(c: ^Stream_Counters, n: u64, lf: bool, frame_cap, total_cap: u64) -> bool {
	frame, ok_frame := accept_count(c.frame, n, frame_cap)
	if !ok_frame {
		return false
	}
	total, ok_total := accept_count(c.total, n, total_cap)
	if !ok_total {
		return false
	}
	if lf {
		t2, ok_lf := accept_count(total, 1, total_cap)
		if !ok_lf {
			return false
		}
		total = t2
		frame = 0
	}
	c.frame = frame
	c.total = total
	return true
}

// next_segment splits the next line segment off the front of chunk: the bytes
// before the first LF (or all of chunk when it has none) and whether an LF
// ended the segment. The caller advances by len(seg) plus one when has_lf, and
// may stop between segments. The result borrows chunk.
next_segment :: proc(chunk: []u8) -> (seg: []u8, has_lf: bool) {
	for b, k in chunk {
		if b == '\n' {
			return chunk[:k], true
		}
	}
	return chunk, false
}
