package claude

import "core:testing"

// Boundary vectors shared with proofs/Claude.lean (`example` statements).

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
	testing.expect(t, c.frame == 3 && c.turn == 3)
	testing.expect(t, take_bytes(&c, 1, false, 4, 10)) // exactly cap
	testing.expect(t, !take_bytes(&c, 1, false, 4, 10)) // cap + 1 rejected
	testing.expect(t, c.frame == 4 && c.turn == 4) // rejection preserves counters
	testing.expect(t, take_bytes(&c, 0, true, 4, 10)) // LF resets the frame counter
	testing.expect(t, c.frame == 0 && c.turn == 5)
	testing.expect(t, !take_bytes(&c, max(u64), false, 4, 10))
}

@(test)
take_bytes_lf_counts_toward_turn :: proc(t: ^testing.T) {
	c := Stream_Counters{0, 9}
	testing.expect(t, !take_bytes(&c, 1, true, 100, 10)) // 9 + 1 + LF > 10
	testing.expect(t, c.turn == 9)
	testing.expect(t, take_bytes(&c, 0, true, 100, 10))
	testing.expect(t, c.turn == 10)
}

@(test)
remaining_and_sums :: proc(t: ^testing.T) {
	testing.expect_value(t, remaining_ms(10, 3), u64(7))
	testing.expect_value(t, remaining_ms(10, 10), u64(0))
	testing.expect_value(t, remaining_ms(10, max(u64)), u64(0))
	s, ok := add3_checked(1, 2, 3)
	testing.expect(t, ok && s == 6)
	_, ok = add3_checked(max(u64), 1, 0)
	testing.expect(t, !ok)
	_, ok = add3_checked(max(u64) - 1, 1, 1)
	testing.expect(t, !ok)
	s, ok = add3_checked(max(u64) - 2, 1, 1)
	testing.expect(t, ok && s == max(u64))
}
