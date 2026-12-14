package process

import "core:c"

// Monotonic time. Drivers keep their own deadlines; the arithmetic is pure so
// it is mirrored by claude/proofs/Claude.lean (remaining) and the vectors in
// clock_test.odin.

// POLL_SLICE_MS bounds one readiness wait so cancellation and deadlines are
// observed at least this often.
POLL_SLICE_MS :: 20

// IDLE_SLEEP_MS is the pause used when no descriptor is of interest.
IDLE_SLEEP_MS :: 5

// now_ms is the monotonic clock in milliseconds.
now_ms :: proc() -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC_RAW) / 1_000_000
}

// sleep_ms pauses for at most ms milliseconds (clamped to one poll slice).
sleep_ms :: proc(ms: u64) {
	c_poll(nil, 0, c.int(min(ms, u64(POLL_SLICE_MS))))
}

// remaining_ms is saturating: max(0, budget - elapsed).
remaining_ms :: proc(budget, elapsed: u64) -> u64 {
	if elapsed >= budget {
		return 0
	}
	return budget - elapsed
}
