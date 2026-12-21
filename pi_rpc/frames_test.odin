package pi_rpc

import "core:mem"
import "core:testing"
import "../agent"
import "../wire"

Arena :: struct {
	arena: wire.Wipe_Arena,
}

arena_begin :: proc(a: ^Arena) -> mem.Allocator {
	wire.wipe_arena_init(&a.arena, context.allocator)
	return wire.wipe_arena_allocator(&a.arena)
}

arena_end :: proc(a: ^Arena) {
	wire.wipe_arena_destroy(&a.arena)
}

@(test)
classifies_text_and_responses :: proc(t: ^testing.T) {
	a: Arena
	alloc := arena_begin(&a)
	defer arena_end(&a)
	f, st := classify(`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"hi "}}`, alloc)
	testing.expect_value(t, st, Parse_Status.None)
	testing.expect_value(t, f.kind, Frame_Kind.Delta)
	testing.expect_value(t, f.text, "hi ")
	f, st = classify(`{"type":"response","id":"noko-3","command":"prompt","success":true,"data":{"disposition":"started"}}`, alloc)
	testing.expect_value(t, st, Parse_Status.None)
	testing.expect(t, f.kind == .Response && f.has_id && f.id == "noko-3" && f.command == "prompt" && f.success && f.disposition == .Started)
	f, _ = classify(`{"type":"response","id":"x","command":"prompt","success":true,"data":{"disposition":"handled"}}`, alloc)
	testing.expect_value(t, f.disposition, Disposition.Handled)
	f, _ = classify(`{"type":"response","id":"x","command":"prompt","success":true,"data":{"disposition":"queued"}}`, alloc)
	testing.expect_value(t, f.disposition, Disposition.Other)
	f, _ = classify(`{"type":"response","command":"get_state","success":true}`, alloc)
	testing.expect(t, f.kind == .Response && !f.has_id)
	f, _ = classify(`{"type":"response","id":"n","command":"set_model","success":true,"data":{"provider":"openrouter","modelId":"v/m"}}`, alloc)
	testing.expect(t, f.has_provider && f.provider == "openrouter" && f.has_model && f.model_id == "v/m" && !f.has_alt)
}

@(test)
rejects_malformed_frames :: proc(t: ^testing.T) {
	a: Arena
	alloc := arena_begin(&a)
	defer arena_end(&a)
	bad := [?]string{
		``, `{bad`, `[]`, `"x"`, `{}`, `{"type":1}`, `{"type":"response"}`,
		`{"type":"response","id":3,"command":"x","success":true}`,
		`{"type":"response","id":"a","command":"x","success":"yes"}`,
		`{"type":"message_update"}`, `{"type":"message_update","assistantMessageEvent":{"type":"text_delta"}}`,
		`{"type":"message_end"}`, `{"type":"message_end","message":{"stopReason":"stop"}}`,
		`{"type":"auto_retry_end"}`, `{"type":"extension_ui_request","id":"d"}`,
		`{"type":"agent_end","messages":{}}`, `{"type":"agent_end","messages":[3]}`,
		`{"type":"agent_settled","type":"agent_settled"}`, "{\"type\":\"agent_settled\"}\xff",
		`{"type":"message_end","message":{"role":"assistant","usage":{"input":-1}}}`,
		`{"type":"message_end","message":{"role":"assistant","usage":{"input":1.5}}}`,
		`{"type":"message_end","message":{"role":"assistant","usage":{"cost":{"total":-0.5}}}}`,
		`{"type":"message_end","message":{"role":"assistant","usage":{"cost":{"total":"1"}}}}`,
		`{"type":"message_end","message":{"role":"assistant","usage":3}}`,
		`{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":5}}`,
	}
	for text in bad {
		_, st := classify(text, alloc)
		testing.expectf(t, st == .Invalid, "accepted %q", text)
	}
}

@(test)
classifies_events_dialogs_tools_and_unknowns :: proc(t: ^testing.T) {
	a: Arena
	alloc := arena_begin(&a)
	defer arena_end(&a)
	Case :: struct {
		text: string,
		kind: Frame_Kind,
	}
	cases := [?]Case{
		{`{"type":"agent_start"}`, .Inert},
		{`{"type":"turn_end","extra":[1,2]}`, .Inert},
		{`{"type":"agent_settled"}`, .Settled},
		{`{"type":"auto_retry_start"}`, .Retry_Start},
		{`{"type":"error"}`, .Failure},
		{`{"type":"tool_execution_start"}`, .Tool},
		{`{"type":"message_update","assistantMessageEvent":{"type":"toolcall_start"}}`, .Tool},
		{`{"type":"message_update","assistantMessageEvent":{"type":"text_start"}}`, .Inert},
		{`{"type":"message_update","assistantMessageEvent":{"type":"error"}}`, .Failure},
		{`{"type":"extension_ui_request","id":"d1","method":"confirm"}`, .Dialog},
		{`{"type":"extension_ui_request","id":"d1","method":"unrecognized_method"}`, .Dialog},
		{`{"type":"extension_ui_request","id":"d1","method":"notify"}`, .Inert},
		{`{"type":"message_end","message":{"role":"user","content":"x"}}`, .Inert},
		{`{"type":"mystery"}`, .Unknown},
	}
	for c in cases {
		f, st := classify(c.text, alloc)
		testing.expectf(t, st == .None && f.kind == c.kind, "%q -> %v", c.text, f.kind)
	}
	f, _ := classify(`{"type":"extension_ui_request","id":"dialog-1","method":"confirm"}`, alloc)
	testing.expect_value(t, f.id, "dialog-1")
}

@(test)
usage_fields_are_independent_and_zero_is_present :: proc(t: ^testing.T) {
	a: Arena
	alloc := arena_begin(&a)
	defer arena_end(&a)
	f, st := classify(`{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"input":7,"output":3,"totalTokens":42}}}`, alloc)
	testing.expect(t, st == .None && f.kind == .Snapshot)
	testing.expect_value(t, f.usage.present, bit_set[agent.Usage_Field]{.Input, .Output, .Total})
	testing.expect(t, f.usage.input_tokens == 7 && f.usage.output_tokens == 3 && f.usage.total_tokens == 42)
	f, _ = classify(`{"type":"message_end","message":{"role":"assistant","usage":{"input":0,"cost":{"total":0}}}}`, alloc)
	testing.expect_value(t, f.usage.present, bit_set[agent.Usage_Field]{.Input, .Cost_USD})
	f, _ = classify(`{"type":"message_end","message":{"role":"assistant","usage":{"totalTokens":9}}}`, alloc)
	testing.expect_value(t, f.usage.present, bit_set[agent.Usage_Field]{.Total})
	f, _ = classify(`{"type":"message_end","message":{"role":"assistant"}}`, alloc)
	testing.expect(t, f.kind == .Snapshot && f.usage.present == {})
	f, _ = classify(`{"type":"agent_end","messages":[{"role":"user"},{"role":"assistant","usage":{"input":456,"output":4,"cost":{"total":0.125,"totalFromProvider":true}}},{"role":"toolResult"}]}`, alloc)
	testing.expect(t, f.kind == .Agent_End && f.has_assistant && f.usage.input_tokens == 456 && f.usage.cost_usd == 0.125)
	f, _ = classify(`{"type":"agent_end"}`, alloc)
	testing.expect(t, f.kind == .Agent_End && !f.has_assistant)
}

@(test)
errors_keep_only_a_status_and_a_fixed_code :: proc(t: ^testing.T) {
	a: Arena
	alloc := arena_begin(&a)
	defer arena_end(&a)
	f, _ := classify(`{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"429: raw secret-token provider_error_code tpm_rate_limit_exceeded"}}`, alloc)
	testing.expect(t, f.kind == .Failure && f.summary.status == 429 && f.summary.code == .Tpm)
	f, _ = classify(`{"type":"agent_end","messages":[{"role":"assistant","stopReason":"error","errorMessage":"503 rate_limit_exceeded"}]}`, alloc)
	testing.expect(t, f.kind == .Failure && f.summary.status == 503 && f.summary.code == .Rate)
	f, _ = classify(`{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"399 other"}}`, alloc)
	testing.expect(t, f.kind == .Failure && f.summary.status == 0 && f.summary.code == .None)
	buf: [ERROR_MESSAGE_BUF_BYTES]u8
	text := provider_message(buf[:], {status = 429, code = .Tpm})
	testing.expect_value(t, text, "pi RPC provider error status=429 provider_error_code=tpm_rate_limit_exceeded rate-limited; retryable")
	testing.expect_value(t, provider_message(buf[:], {}), "pi RPC provider error")
}

@(test)
frame_allocation_failure_is_reported_not_swallowed :: proc(t: ^testing.T) {
	failing := mem.Allocator{procedure = refuse_all}
	_, st := classify(`{"type":"agent_settled"}`, failing)
	testing.expect_value(t, st, Parse_Status.Memory)
}

refuse_all :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}
