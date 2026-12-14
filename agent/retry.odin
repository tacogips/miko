package agent

// Bounded retry arithmetic (RetryPolicy::clamped plus Miko's doubling schedule).
// Proved over naturals in proofs/Agent.lean.

RETRY_MAX_ATTEMPTS :: u32(10)
RETRY_MAX_DELAY_MS :: u64(60000)

// A = min(10, max(1, attempts)); I = min(60000, initial); M = max(I, min(60000, maximum)).
clamp_retry :: proc(p: Retry_Policy) -> Retry_Policy {
	attempts := min(RETRY_MAX_ATTEMPTS, max(u32(1), p.max_attempts))
	initial := min(RETRY_MAX_DELAY_MS, p.initial_delay_ms)
	maximum := max(initial, min(RETRY_MAX_DELAY_MS, p.max_delay_ms))
	return Retry_Policy{max_attempts = attempts, initial_delay_ms = initial, max_delay_ms = maximum}
}

// Saturate before doubling, including for callers with an unclamped maximum.
next_delay :: proc(previous, maximum: u64) -> u64 {
	if previous >= maximum - min(previous, maximum) {return maximum}
	return previous * 2
}

// Delay before retry number `retry` (1-based) under a clamped policy.
retry_delay :: proc(p: Retry_Policy, retry: u32) -> u64 {
	if retry == 0 {
		return 0
	}
	d := min(p.initial_delay_ms, p.max_delay_ms)
	for _ in 1 ..< retry {
		if d == 0 || d == p.max_delay_ms {break}
		d = next_delay(d, p.max_delay_ms)
	}
	return d
}

// Prompts remaining after `attempts` have started under a clamped policy. Never underflows.
remaining_attempts :: proc(p: Retry_Policy, attempts: u32) -> u32 {
	if attempts >= p.max_attempts {
		return 0
	}
	return p.max_attempts - attempts
}
