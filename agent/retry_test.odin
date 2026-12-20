package agent

import "core:testing"

// Boundary vectors shared with proofs/Agent.lean (`example` statements there use
// the same numbers). The theorems cover the Lean definitions only.

Clamp_Vector :: struct {
	in_attempts: u32,
	in_initial:  u64,
	in_max:      u64,
	want:        Retry_Policy,
}

CLAMP_VECTORS :: [?]Clamp_Vector {
	{0, 0, 0, {1, 0, 0}},
	{1, 500, 4000, {1, 500, 4000}},
	{2, 500, 4000, {2, 500, 4000}},
	{10, 1, 2, {10, 1, 2}},
	{11, 1, 2, {10, 1, 2}},
	{max(u32), max(u64), max(u64), {10, 60000, 60000}},
	{3, 5000, 100, {3, 5000, 5000}},
	{3, 60000, 0, {3, 60000, 60000}},
	{3, 60001, 60001, {3, 60000, 60000}},
	{3, 0, max(u64), {3, 0, 60000}},
}

@(test)
test_clamp_vectors :: proc(t: ^testing.T) {
	for v, i in CLAMP_VECTORS {
		got := clamp_retry(Retry_Policy{v.in_attempts, v.in_initial, v.in_max})
		testing.expectf(t, got == v.want, "vector %d: %v != %v", i, got, v.want)
		// Idempotence and ordered bounds.
		testing.expect_value(t, clamp_retry(got), got)
		testing.expect(t, got.max_attempts >= 1 && got.max_attempts <= 10)
		testing.expect(t, got.initial_delay_ms <= got.max_delay_ms && got.max_delay_ms <= 60000)
	}
}

@(test)
test_delay_schedule_caps_before_doubling :: proc(t: ^testing.T) {
	testing.expect_value(t, next_delay(0, 0), u64(0))
	testing.expect_value(t, next_delay(500, 4000), u64(1000))
	testing.expect_value(t, next_delay(3000, 4000), u64(4000))
	testing.expect_value(t, next_delay(60000, 60000), u64(60000))
	// Even an unclamped caller cannot overflow.
	testing.expect_value(t, next_delay(max(u64), max(u64)), max(u64))
	testing.expect_value(t, next_delay(max(u64), 10), u64(10))
	testing.expect_value(t, retry_delay(Retry_Policy{4, 500, 4000}, 0), u64(0))
	want := []u64{500, 1000, 2000, 4000, 4000, 4000}
	for w, i in want {
		testing.expect_value(t, retry_delay(Retry_Policy{10, 500, 4000}, u32(i + 1)), w)
	}
}

@(test)
test_remaining_attempt_budget_decreases :: proc(t: ^testing.T) {
	p := clamp_retry(Retry_Policy{3, 1, 2})
	testing.expect_value(t, remaining_attempts(p, 0), u32(3))
	testing.expect_value(t, remaining_attempts(p, 1), u32(2))
	testing.expect_value(t, remaining_attempts(p, 3), u32(0))
	testing.expect_value(t, remaining_attempts(p, 4), u32(0)) // exhausted: no advancement
	testing.expect_value(t, remaining_attempts(p, max(u32)), u32(0))
}

// --- machine ---------------------------------------------------------------------------

@(test)
test_machine_happy_path_and_safety :: proc(t: ^testing.T) {
	m := machine_init(Retry_Policy{2, 500, 4000})
	testing.expect(t, machine_safe(&m) || m.phase == .Initial)
	testing.expect(t, machine_start_open(&m))
	machine_open_done(&m, true)
	testing.expect(t, machine_start_prompt(&m))
	machine_event(&m)
	testing.expect_value(t, machine_prompt_done(&m, Prompt_Report{ok = true}), Decision.Succeeded)
	testing.expect(t, machine_start_close(&m))
	machine_close_done(&m, true)
	testing.expect_value(t, m.phase, Phase.Terminal)
	testing.expect_value(t, m.verdict, Verdict.Success)
	testing.expect_value(t, m.closes, u32(1))
	testing.expect(t, machine_safe(&m))
}

@(test)
test_machine_retry_rules :: proc(t: ^testing.T) {
	transient := Prompt_Report {
		kind      = .Transport,
		retryable = true,
	}
	m := machine_init(Retry_Policy{2, 500, 4000})
	machine_start_open(&m)
	machine_open_done(&m, true)
	machine_start_prompt(&m)
	testing.expect_value(t, machine_prompt_done(&m, transient), Decision.Retry)
	testing.expect_value(t, m.next_wait_ms, u64(500))
	machine_wait_done(&m)
	testing.expect_value(t, m.phase, Phase.Ready)
	machine_start_prompt(&m)
	// Budget exhausted on the second attempt.
	testing.expect_value(t, machine_prompt_done(&m, transient), Decision.Failed)
	machine_start_close(&m)
	machine_close_done(&m, true)
	testing.expect(t, machine_safe(&m))
	testing.expect_value(t, m.attempts, u32(2))
	testing.expect_value(t, m.waits, u32(1))

	// Events block replay.
	m2 := machine_init(Retry_Policy{5, 1, 1})
	machine_start_open(&m2)
	machine_open_done(&m2, true)
	machine_start_prompt(&m2)
	machine_event(&m2)
	testing.expect_value(t, machine_prompt_done(&m2, transient), Decision.Failed)

	// Unknown outcome, non-transport and non-retryable never retry.
	reports := []Prompt_Report {
		{kind = .Transport, retryable = true, unknown_outcome = true},
		{kind = .Transport, retryable = false},
		{kind = .Process, retryable = true},
		{kind = .Protocol, retryable = true},
	}
	for r in reports {
		m3 := machine_init(Retry_Policy{5, 1, 1})
		machine_start_open(&m3)
		machine_open_done(&m3, true)
		machine_start_prompt(&m3)
		testing.expect_value(t, machine_prompt_done(&m3, r), Decision.Failed)
	}
}

@(test)
test_machine_rejects_illegal_transitions :: proc(t: ^testing.T) {
	m := machine_init({})
	testing.expect(t, !machine_start_prompt(&m))
	testing.expect(t, !machine_start_close(&m))
	machine_event(&m)
	machine_close_done(&m, true)
	testing.expect_value(t, machine_prompt_done(&m, Prompt_Report{ok = true}), Decision.Rejected)
	testing.expect(t, m.faults >= 4)
	testing.expect(t, !machine_safe(&m))
	testing.expect_value(t, m.closes, u32(0))
}

@(test)
test_machine_pre_cancel_and_cancel_after_terminal :: proc(t: ^testing.T) {
	m := machine_init({})
	machine_cancel(&m)
	testing.expect(t, !machine_start_open(&m))
	testing.expect_value(t, m.verdict, Verdict.Cancelled)
	testing.expect_value(t, m.opens, u32(0))
	testing.expect(t, machine_safe(&m))

	m2 := machine_init({})
	machine_start_open(&m2)
	machine_open_done(&m2, false)
	machine_cancel(&m2) // no effect after Terminal
	testing.expect(t, !m2.cancelled)
	testing.expect_value(t, m2.verdict, Verdict.Failure)
	testing.expect(t, machine_safe(&m2))
}

@(test)
test_machine_event_after_cancel :: proc(t: ^testing.T) {
	m := machine_init({})
	machine_start_open(&m)
	machine_open_done(&m, true)
	machine_start_prompt(&m)
	machine_event(&m)
	machine_cancel(&m)
	before := m
	machine_event(&m)
	testing.expect_value(t, m.faults, before.faults + 1)
	testing.expect_value(t, m.attempt_events, before.attempt_events)
	testing.expect_value(t, m.total_events, before.total_events)
	testing.expect_value(t, m.acquired, before.acquired)
}
