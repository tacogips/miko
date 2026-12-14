package process

import "core:testing"

@(test)
remaining_is_saturating :: proc(t: ^testing.T) {
	testing.expect_value(t, remaining_ms(10, 3), u64(7))
	testing.expect_value(t, remaining_ms(10, 10), u64(0))
	testing.expect_value(t, remaining_ms(10, max(u64)), u64(0))
	testing.expect_value(t, remaining_ms(0, 0), u64(0))
	testing.expect_value(t, remaining_ms(max(u64), 0), max(u64))
}

@(test)
clock_is_monotonic_and_sleep_is_bounded :: proc(t: ^testing.T) {
	a := now_ms()
	sleep_ms(1)
	b := now_ms()
	testing.expect(t, b >= a)
	// A huge request is clamped to one poll slice, never an unbounded wait.
	start := now_ms()
	sleep_ms(max(u64))
	testing.expect(t, now_ms() - start < 2_000)
}
