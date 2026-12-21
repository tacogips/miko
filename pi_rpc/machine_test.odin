package pi_rpc

import "core:testing"
import "../agent"

started :: proc() -> Machine {
	m: Machine
	assert(machine_setup_done(&m) && machine_write(&m) && machine_started(&m))
	return m
}

@(test)
success_needs_text_settle_and_drain :: proc(t: ^testing.T) {
	m := started()
	testing.expect(t, machine_unknown(m))
	testing.expect(t, machine_delta(&m, 5))
	testing.expect(t, machine_settled(&m))
	testing.expect(t, !m.terminal)
	testing.expect(t, machine_unknown(m))
	testing.expect(t, machine_drained(&m))
	testing.expect(t, m.terminal && m.success && !machine_unknown(m))
	testing.expect(t, machine_release(&m) && !machine_release(&m))
	testing.expect(t, !machine_drained(&m) && !machine_fail(&m, .Protocol))
}

@(test)
one_prompt_issuance :: proc(t: ^testing.T) {
	m: Machine
	testing.expect(t, !machine_write(&m))
	testing.expect(t, machine_setup_done(&m) && !machine_setup_done(&m))
	testing.expect(t, machine_write(&m) && !machine_write(&m))
	testing.expect_value(t, m.issued, u8(1))
	s := started()
	testing.expect(t, !machine_handled(&s))
}

@(test)
handled_is_the_only_empty_success :: proc(t: ^testing.T) {
	m: Machine
	_ = machine_setup_done(&m)
	_ = machine_write(&m)
	testing.expect(t, machine_handled(&m))
	testing.expect(t, !machine_delta(&m, 1) && !machine_settled(&m))
	testing.expect(t, machine_drained(&m) && m.success)
	empty := started()
	testing.expect(t, machine_settled(&empty))
	testing.expect(t, empty.terminal && empty.fault == .Empty && !empty.success && !machine_unknown(empty))
}

@(test)
failure_latches_and_a_later_stop_cannot_clear_it :: proc(t: ^testing.T) {
	m := started()
	testing.expect(t, machine_failure(&m, {status = 429, code = .Tpm}))
	testing.expect(t, machine_failure(&m, {}))
	testing.expect(t, machine_snapshot(&m, agent.Usage{present = {.Input}, input_tokens = 9}))
	testing.expect(t, machine_agent_end(&m, true, agent.Usage{}))
	testing.expect_value(t, m.usage.present, bit_set[agent.Usage_Field]{})
	testing.expect(t, machine_settled(&m))
	testing.expect(t, m.terminal && m.fault == .Provider && !machine_unknown(m))
	testing.expect_value(t, m.summary.status, u16(429))
	testing.expect_value(t, m.summary.code, Provider_Code.Tpm)
}

@(test)
inconsistent_summaries_are_rejected_without_change :: proc(t: ^testing.T) {
	m := started()
	_ = machine_failure(&m, {status = 429})
	before := m
	testing.expect(t, !machine_failure(&m, {status = 500}))
	testing.expect_value(t, m, before)
	testing.expect(t, machine_failure(&m, {code = .Tpm}))
	testing.expect(t, !machine_failure(&m, {code = .Rate}))
	testing.expect_value(t, m.summary.status, u16(429))
}

recovered :: proc(m: ^Machine, usage: agent.Usage) -> bool {
	return machine_failure(m, {status = 429, code = .Tpm}) && machine_retry_start(m) && machine_delta(m, 4) && machine_snapshot(m, {}) && machine_retry_end(m, true) && machine_agent_end(m, true, usage) && machine_settled(m)
}

@(test)
recovery_requires_the_exact_order_and_replaces_usage :: proc(t: ^testing.T) {
	m := started()
	usage := agent.Usage{present = {.Input, .Output, .Cost_USD}, input_tokens = 456, output_tokens = 4, cost_usd = 0.125}
	testing.expect(t, recovered(&m, usage))
	testing.expect_value(t, m.phase, Phase.Settled)
	testing.expect_value(t, m.usage.input_tokens, u64(456))
	testing.expect_value(t, m.usage.output_tokens, u64(4))
	testing.expect_value(t, m.usage.cost_usd, 0.125)
	testing.expect(t, machine_drained(&m) && m.success)
}

@(test)
recovery_gating_rejects_reordered_partial_repeated_and_mixed :: proc(t: ^testing.T) {
	// No failure yet: retry, fresh success or retry end are out of order.
	m := started()
	testing.expect(t, !machine_retry_start(&m) && !machine_retry_end(&m, true) && !machine_retry_end(&m, false))
	// Retry without fresh success: partial.
	_ = machine_failure(&m, {})
	testing.expect(t, machine_retry_start(&m) && !machine_retry_start(&m))
	testing.expect(t, !machine_retry_end(&m, true) && !machine_settled(&m) && !machine_agent_end(&m, true, {}))
	// A second failure inside the retry removes any chance of recovery.
	testing.expect(t, machine_failure(&m, {}) && !machine_snapshot(&m, {}))
	// Settlement before the matching agent_end is out of order.
	n := started()
	_ = machine_failure(&n, {})
	_ = machine_retry_start(&n)
	testing.expect(t, machine_snapshot(&n, {}) && !machine_snapshot(&n, {}))
	testing.expect(t, machine_retry_end(&n, true) && !machine_retry_end(&n, true))
	testing.expect(t, !machine_settled(&n) && !machine_agent_end(&n, false, {}))
	testing.expect(t, machine_agent_end(&n, true, {}) && !machine_agent_end(&n, true, {}))
	testing.expect(t, !machine_failure(&n, {}) && !machine_delta(&n, 1))
	// Visible text before the failure would mix answers.
	mixed := started()
	_ = machine_delta(&mixed, 3)
	_ = machine_failure(&mixed, {})
	testing.expect(t, !machine_retry_start(&mixed) && mixed.tainted)
}

@(test)
failed_retry_is_a_definitive_provider_failure :: proc(t: ^testing.T) {
	m := started()
	_ = machine_failure(&m, {status = 429})
	_ = machine_retry_start(&m)
	testing.expect(t, machine_retry_end(&m, false))
	testing.expect(t, m.terminal && m.fault == .Provider && !machine_unknown(m))
	testing.expect(t, !machine_settled(&m) && !machine_drained(&m))
}

@(test)
display_is_bounded_and_a_refused_delta_changes_nothing :: proc(t: ^testing.T) {
	m := started()
	testing.expect(t, machine_delta(&m, TEXT_LIMIT - 1))
	before := m
	testing.expect(t, !machine_delta(&m, 2))
	testing.expect_value(t, m, before)
	testing.expect(t, machine_delta(&m, 1) && !machine_delta(&m, 1))
	testing.expect_value(t, m.bytes, u64(TEXT_LIMIT))
	testing.expect(t, machine_delta(&m, 0))
}

@(test)
ordinary_agent_end_is_optional_but_not_repeatable :: proc(t: ^testing.T) {
	m := started()
	_ = machine_delta(&m, 1)
	testing.expect(t, machine_agent_end(&m, true, agent.Usage{present = {.Input, .Output, .Total}, input_tokens = 7, output_tokens = 3, total_tokens = 42}))
	testing.expect(t, !machine_agent_end(&m, true, {}))
	testing.expect_value(t, m.usage.total_tokens, u64(42))
	testing.expect(t, machine_settled(&m))
}

@(test)
failure_before_any_response_is_unknown_until_definitive :: proc(t: ^testing.T) {
	m: Machine
	_ = machine_setup_done(&m)
	testing.expect(t, !machine_unknown(m))
	_ = machine_write(&m)
	testing.expect(t, machine_unknown(m))
	testing.expect(t, machine_fail(&m, .Timeout))
	testing.expect(t, machine_unknown(m) && m.terminal && !machine_fail(&m, .Protocol))
	testing.expect_value(t, m.fault, Fault.Timeout)
}
