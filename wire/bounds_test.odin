package wire

import "core:testing"

// Boundary vectors shared with claude/proofs/Claude.lean (`example` statements).

@(test)
accept_count_boundaries :: proc(t: ^testing.T) {
	v, ok := accept_count(0, 0, 0)
	testing.expect(t, ok && v == 0)
	v, ok = accept_count(3, 2, 5)
	testing.expect(t, ok && v == 5)
	v, ok = accept_count(3, 3, 5)
	testing.expect(t, !ok && v == 3)
	v, ok = accept_count(0, max(u64), max(u64))
	testing.expect(t, ok && v == max(u64))
	v, ok = accept_count(1, max(u64), max(u64))
	testing.expect(t, !ok && v == 1)
	v, ok = accept_count(6, 0, 5) // used > cap is never accepted
	testing.expect(t, !ok)
}

@(test)
take_bytes_zero_cap_cap_plus_one :: proc(t: ^testing.T) {
	c := Stream_Counters{}
	testing.expect(t, take_bytes(&c, 0, false, 4, 10))
	testing.expect(t, take_bytes(&c, 3, false, 4, 10)) // cap - 1
	testing.expect(t, c.frame == 3 && c.total == 3)
	testing.expect(t, take_bytes(&c, 1, false, 4, 10)) // exactly cap
	testing.expect(t, !take_bytes(&c, 1, false, 4, 10)) // cap + 1 rejected
	testing.expect(t, c.frame == 4 && c.total == 4) // rejection preserves counters
	testing.expect(t, take_bytes(&c, 0, true, 4, 10)) // LF resets the frame counter
	testing.expect(t, c.frame == 0 && c.total == 5)
	testing.expect(t, !take_bytes(&c, max(u64), false, 4, 10))
}

@(test)
take_bytes_lf_counts_toward_total :: proc(t: ^testing.T) {
	c := Stream_Counters{0, 9}
	testing.expect(t, !take_bytes(&c, 1, true, 100, 10)) // 9 + 1 + LF > 10
	testing.expect(t, c.total == 9)
	testing.expect(t, take_bytes(&c, 0, true, 100, 10))
	testing.expect(t, c.total == 10)
}

@(test)
take_bytes_cr_is_payload :: proc(t: ^testing.T) {
	c := Stream_Counters{}
	testing.expect(t, take_bytes(&c, 2, true, 2, 3)) // "a\r" + LF fits exactly
	testing.expect(t, c.frame == 0 && c.total == 3)
	testing.expect(t, !take_bytes(&c, 1, false, 2, 3)) // total exhausted
}

@(test)
next_segment_shapes :: proc(t: ^testing.T) {
	seg, lf := next_segment(nil)
	testing.expect(t, len(seg) == 0 && !lf)
	seg, lf = next_segment([]u8{'\n'})
	testing.expect(t, len(seg) == 0 && lf)
	seg, lf = next_segment([]u8{'a', 'b'})
	testing.expect(t, string(seg) == "ab" && !lf)
	seg, lf = next_segment([]u8{'a', '\r', '\n', 'b'})
	testing.expect(t, string(seg) == "a\r" && lf)
}

// Any split of a stream into chunks yields the same lines and counters as the
// whole stream.
@(test)
next_segment_split_equivalence :: proc(t: ^testing.T) {
	stream := "ab\r\n\ncd\nef"
	whole_lines, whole_total := collect(stream, len(stream))
	for size in 1 ..= len(stream) {
		lines, total := collect(stream, size)
		testing.expectf(t, lines == whole_lines && total == whole_total, "chunk %d: %v/%d vs %v/%d", size, lines, total, whole_lines, whole_total)
	}
}

@(private = "file")
collect :: proc(stream: string, size: int) -> (lines: [8]u8, total: u64) {
	// lines packs the length of each completed line (and a pending marker) so two
	// runs can be compared by value.
	c := Stream_Counters{}
	n := 0
	cur := u8(0)
	data := transmute([]u8)stream
	for off := 0; off < len(data); off += size {
		chunk := data[off:min(off + size, len(data))]
		i := 0
		for i < len(chunk) {
			seg, lf := next_segment(chunk[i:])
			if !take_bytes(&c, u64(len(seg)), lf, 100, 100) {
				return
			}
			cur += u8(len(seg))
			if lf {
				lines[n] = cur
				n += 1
				cur = 0
				i += len(seg) + 1
			} else {
				i += len(seg)
			}
		}
	}
	lines[7] = cur // the unterminated tail
	return lines, c.total
}
