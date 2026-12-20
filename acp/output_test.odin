package acp

import "core:testing"
import "../agent"
import "../wire"

@(test)
output_replacement_and_terminal :: proc(t: ^testing.T) {
 s := Output_State{allocator = context.temp_allocator}
 defer delete(s.messages)
 testing.expect_value(t, output_text(&s, "a", "one", false, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, output_text(&s, "b", "two", false, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, output_agent_message(&s, "a", "new", {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, s.text, "newtwo")
 testing.expect_value(t, s.event_bytes, u64(12))
 testing.expect_value(t, output_finish(&s, "end_turn").kind, agent.Error_Kind.None)
 output_text(&s, "b", "late", false, {})
 testing.expect_value(t, s.text, "newtwo")
}

@(test)
output_usage_reconciliation :: proc(t: ^testing.T) {
 s := Output_State{allocator = context.temp_allocator}
 first, _ := wire.json_parse(`{"inputTokens":3,"outputTokens":4}`, context.temp_allocator)
 final, _ := wire.json_parse(`{"inputTokens":3,"outputTokens":4,"totalTokens":7}`, context.temp_allocator)
 bad, _ := wire.json_parse(`{"inputTokens":2}`, context.temp_allocator)
 testing.expect_value(t, output_decode_usage(&s, first, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, output_decode_usage(&s, final, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, output_decode_usage(&s, final, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, s.usage.total_tokens, u64(7))
 testing.expect_value(t, output_decode_usage(&s, bad, {}).kind, agent.Error_Kind.Protocol)
}

@(test)
output_large_prefix_tiny_appends :: proc(t: ^testing.T) {
 s := Output_State{allocator = context.temp_allocator}
 defer delete(s.messages)
 prefix := make([]byte, 900 * 1024, context.temp_allocator)
 for &b in prefix { b = 'x' }
 testing.expect_value(t, output_text(&s, "a", string(prefix), false, {}).kind, agent.Error_Kind.None)
 for _ in 0..<1000 {
  testing.expect_value(t, output_text(&s, "a", "y", false, {}).kind, agent.Error_Kind.None)
 }
 testing.expect_value(t, len(s.text), len(prefix) + 1000)
 testing.expect_value(t, s.event_bytes, u64(len(prefix) + 1000))
 testing.expect(t, s.allocation_bytes <= u64(2 * OUTPUT_LIMIT))
 for s.event_bytes + u64(len(s.text)) <= EVENT_LIMIT {
  testing.expect_value(t, output_agent_message(&s, "a", s.text, {}).kind, agent.Error_Kind.None)
 }
 err := output_agent_message(&s, "a", s.text, {})
 testing.expect_value(t, err.kind, agent.Error_Kind.Transport)
 testing.expect_value(t, err.code, 1)
}
