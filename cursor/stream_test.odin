package cursor

import "core:mem"
import "core:strings"
import "core:testing"
import "../agent"
import "../wire"

// Framing, rejected shapes, ordered progress, terminal evidence, usage and ID
// staging. The stream runs without a process, so every fragmentation is
// reachable and every allocation is tracked by the test harness.

Seen :: struct {
	kinds:   [dynamic]agent.Event_Kind,
	texts:   [dynamic]string,
	usages:  [dynamic]agent.Usage,
	refuse:  int, // refuse the Nth event, 0 for never
	count:   int,
	cancel:  bool,
}

seen_emit :: proc(ctx: rawptr, e: agent.Event) -> bool {
	s := (^Seen)(ctx)
	s.count += 1
	append(&s.kinds, e.kind)
	append(&s.texts, e.text)
	append(&s.usages, e.usage)
	return s.refuse == 0 || s.count != s.refuse
}

seen_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Seen)(ctx).cancel
}

seen_free :: proc(s: ^Seen) {
	for text in s.texts {
		delete(text)
	}
	delete(s.kinds)
	delete(s.texts)
	delete(s.usages)
}

// Event text is a view into the record arena, so tests keep a copy.
seen_emit_copy :: proc(ctx: rawptr, e: agent.Event) -> bool {
	copy_event := e
	if e.text != "" {
		buf := make([]u8, len(e.text))
		copy(buf, e.text)
		copy_event.text = string(buf)
	}
	return seen_emit(ctx, copy_event)
}

// Initializes a caller-owned Stream in place. The arena allocators keep
// pointers into the Stream, so it must never be copied or returned by value.
test_stream_init :: proc(s: ^Stream, seen: ^Seen) {
	stream_init(s, context.allocator)
	s.line = make([]u8, FRAME_LIMIT)
	s.sink = {ctx = seen, emit = seen_emit_copy}
	s.cancel = {ctx = seen, requested = seen_cancelled}
	s.deadline = max(u64)
	_ = machine_admit(&s.m)
	_ = machine_spawn(&s.m)
}

test_stream_free :: proc(s: ^Stream) {
	delete(s.line)
	stream_destroy(s)
}

feed_all :: proc(s: ^Stream, data: string, step: int) -> agent.Agent_Error {
	bytes := transmute([]u8)data
	at := 0
	for at < len(bytes) {
		n := min(step, len(bytes) - at)
		if e := stream_feed(s, bytes[at:at + n]); e.kind != .None {
			return e
		}
		at += n
	}
	return {}
}

SUCCESS :: "{\"type\":\"system\",\"session_id\":\"sess-1\"}\n" +
	"{\"type\":\"assistant\",\"subtype\":\"delta\",\"text\":\"h\xc3\xa9llo \"}\n" +
	"{\"subtype\":\"delta\",\"text\":\"world\"}\n" +
	"{\"type\":\"text\",\"text\":\"partial\"}\n" +
	"{\"type\":\"result\",\"session_id\":\"sess-1\",\"result\":\"final answer\",\"usage\":{\"input_tokens\":0,\"output_tokens\":5,\"cost_usd\":0.25}}\n"

@(test)
every_fragmentation_gives_the_same_ordered_progress :: proc(t: ^testing.T) {
	steps := [?]int{1, 2, 3, 7, 64, 4096}
	for step in steps {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		e := feed_all(&s, SUCCESS, step)
		testing.expectf(t, e.kind == .None, "step %d: %v %s", step, e.kind, e.message)
		testing.expect_value(t, len(seen.kinds), 3)
		if len(seen.kinds) == 3 {
			testing.expect_value(t, seen.kinds[0], agent.Event_Kind.TextDelta)
			testing.expect_value(t, seen.texts[0], "héllo ")
			testing.expect_value(t, seen.kinds[1], agent.Event_Kind.TextDelta)
			testing.expect_value(t, seen.texts[1], "world")
			testing.expect_value(t, seen.kinds[2], agent.Event_Kind.ResponseSnapshot)
			testing.expect_value(t, seen.texts[2], "partial")
		}
		testing.expect_value(t, s.m.phase, Phase.Staged)
		testing.expect_value(t, s.staged_text, "final answer")
		testing.expect_value(t, s.staged_id, "sess-1")
		testing.expect(t, s.usage.present == {.Input, .Output, .Cost_USD}, "usage bits are exactly the supplied fields")
		testing.expect_value(t, s.usage.input_tokens, u64(0))
		testing.expect_value(t, s.usage.output_tokens, u64(5))
		testing.expect_value(t, s.usage.cost_usd, 0.25)
		for text in seen.texts {
			testing.expect(t, text != "SENTINEL", "provider payloads are never forwarded")
		}
		seen_free(&seen)
		test_stream_free(&s)
	}
}

@(test)
crlf_blank_lines_and_final_object_without_lf :: proc(t: ^testing.T) {
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)
	data :="\r\n\n{\"subtype\":\"delta\",\"text\":\"a\"}\r\n\n{\"type\":\"result\",\"result\":\"ok\"}"
	testing.expect(t, feed_all(&s, data, 5).kind == .None, "framing")
	testing.expect_value(t, s.m.phase, Phase.Streaming)
	testing.expect(t, stream_finish(&s).kind == .None, "a complete final object is accepted at EOF")
	testing.expect_value(t, s.m.phase, Phase.Staged)
	testing.expect(t, s.usage.present == {}, "no usage means unknown, not zero")
	testing.expect_value(t, s.records, 2)
}

@(test)
truncated_tail_is_a_protocol_failure :: proc(t: ^testing.T) {
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)
	testing.expect(t, feed_all(&s, "{\"type\":\"result\",\"resu", 3).kind == .None, "no early failure")
	e := stream_finish(&s)
	testing.expect_value(t, e.kind, agent.Error_Kind.Protocol)
}

@(test)
rejected_shapes_fail_whole_records_before_emission :: proc(t: ^testing.T) {
	bad := [?]string{
		"not json",
		"[1]",
		"\"x\"",
		"{\"type\":\"result\",\"type\":\"result\",\"result\":\"x\"}",
		"{\"subtype\":\"delta\",\"text\":5}",
		"{\"subtype\":\"delta\"}",
		"{\"type\":7}",
		"{\"type\":\"text\"}",
		"{\"type\":\"text\",\"result\":3}",
		"{\"type\":\"unknown\"}",
		"{}",
		"{\"type\":\"result\",\"result\":4}",
		"{\"type\":\"system\",\"session_id\":7}",
		"{\"type\":\"system\",\"session_id\":\"has space\"}",
		"{\"type\":\"system\",\"session_id\":\"\"}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":5}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"input_tokens\":-1}}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"input_tokens\":1.5}}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"output_tokens\":\"3\"}}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"cost_usd\":-0.5}}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"cost_usd\":\"1\"}}",
		"{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"input_tokens\":18446744073709551616}}",
		"{\"type\":\"result\",\"result\":\"x\",\"is_error\":\"no\"}",
		"{\"type\":\"tool_call\",\"call_id\":5}",
		"{\"type\":\"system\"} trailing",
		"\xff",
	}
	for line in bad {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		data := line
		full := make([]u8, len(data) + 1)
		copy(full, data)
		full[len(data)] = '\n'
		e := stream_feed(&s, full)
		want := agent.Error_Kind.UnsupportedCapability if line == `{"type":"unknown"}` else .Protocol
		testing.expectf(t, e.kind == want, "%q gave %v", line, e.kind)
		testing.expect_value(t, len(seen.kinds), 0)
		testing.expect(t, s.staged_text == "", "nothing was staged")
		delete(full)
		seen_free(&seen)
		test_stream_free(&s)
	}
}

@(test)
failure_evidence_wins_and_hides_payloads :: proc(t: ^testing.T) {
	failures := [?]string{
		"{\"type\":\"error\",\"message\":\"SENTINEL\"}",
		"{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"result\":\"SENTINEL\"}",
		"{\"type\":\"result\",\"is_error\":true,\"result\":\"SENTINEL\"}",
		"{\"type\":\"result\",\"result\":\"SENTINEL\",\"error\":{\"x\":1}}",
		"{\"type\":\"assistant\",\"error\":\"SENTINEL\"}",
	}
	for line in failures {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		full := make([]u8, len(line) + 1)
		copy(full, line)
		full[len(line)] = '\n'
		e := stream_feed(&s, full)
		testing.expect_value(t, e.kind, agent.Error_Kind.Protocol)
		testing.expect(t, e.message != "" && !contains(e.message, "SENTINEL"), "diagnostics are static")
		testing.expect_value(t, s.m.phase, Phase.Done)
		testing.expect_value(t, s.m.fault, Fault.Protocol)
		testing.expect(t, !s.m.success, "failure is never success")
		delete(full)
		seen_free(&seen)
		test_stream_free(&s)
	}
	// An explicit null error or false is_error is not failure evidence.
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)
	line := "{\"type\":\"result\",\"result\":\"fine\",\"is_error\":false,\"error\":null}\n"
	testing.expect(t, stream_feed(&s, transmute([]u8)line).kind == .None, "benign fields")
	testing.expect_value(t, s.m.phase, Phase.Staged)
}

contains :: proc(s, needle: string) -> bool {
	for i in 0 ..= len(s) - len(needle) {
		if s[i:i + len(needle)] == needle {
			return true
		}
	}
	return false
}

@(test)
terminal_conflicts_are_rejected :: proc(t: ^testing.T) {
	Row :: struct {
		data: string,
		kind: agent.Error_Kind,
	}
	rows := [?]Row{
		{"{\"type\":\"result\",\"result\":\"a\"}\n{\"type\":\"result\",\"result\":\"b\"}\n", .Protocol},
		{"{\"type\":\"result\",\"result\":\"a\"}\n{\"subtype\":\"delta\",\"text\":\"late\"}\n", .Protocol},
		{"{\"type\":\"result\",\"result\":\"a\"}\n{\"type\":\"system\"}\n", .Protocol},
		{"{\"type\":\"result\",\"result\":\"a\"}\n{\"type\":\"error\"}\n", .Protocol},
		{"{\"type\":\"system\",\"session_id\":\"a\"}\n{\"type\":\"result\",\"session_id\":\"b\",\"result\":\"x\"}\n", .Protocol},
		{"{\"type\":\"result\",\"result\":\"  \"}\n", .EmptyResponse},
		{"{\"type\":\"result\"}\n", .EmptyResponse},
		{"{\"type\":\"result\",\"result\":null,\"text\":\"fallback\"}\n", .None},
	}
	for row in rows {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		e := feed_all(&s, row.data, 4)
		testing.expectf(t, e.kind == row.kind, "%q gave %v", row.data, e.kind)
		if row.kind != .None {
			// The driver settles every returned error through this function.
			settled := settle_failure(&s.m, e)
			testing.expect(t, settled.unknown_outcome && !settled.retryable, "a spawned failure is unknown and final")
			testing.expect(t, !s.m.success && s.m.phase == .Done, "the turn is decided")
		} else {
			testing.expect_value(t, s.staged_text, "fallback")
		}
		seen_free(&seen)
		test_stream_free(&s)
	}
}

@(test)
limits_are_exact :: proc(t: ^testing.T) {
	// A line of exactly FRAME_LIMIT payload bytes is parsed (and rejected as
	// invalid JSON), one more byte is refused by the cap itself.
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)
	filler := make([]u8, FRAME_LIMIT)
	defer delete(filler)
	for &b in filler {
		b = 'x'
	}
	e := stream_feed(&s, filler)
	testing.expect(t, e.kind == .None, "a full line without LF is still pending")
	e = stream_feed(&s, filler[:1])
	testing.expect_value(t, e.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, s.counters.frame, u64(FRAME_LIMIT))

	// Many empty-looking records exhaust the record bound exactly.
	seen2: Seen
	s2: Stream
	test_stream_init(&s2, &seen2)
	defer seen_free(&seen2)
	defer test_stream_free(&s2)
	line := "{\"type\":\"system\"}\n"
	for _ in 0 ..< RECORD_LIMIT {
		testing.expect(t, stream_feed(&s2, transmute([]u8)line).kind == .None, "within the record bound")
	}
	testing.expect_value(t, stream_feed(&s2, transmute([]u8)line).kind, agent.Error_Kind.Protocol)
}

@(test)
empty_lines_count_bytes_without_polling :: proc(t: ^testing.T) {
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)

	polls := 0
	// lifetime: polls belongs to this test and stream_feed calls it synchronously.
	s.cancel = {ctx = &polls, requested = proc(ctx: rawptr) -> bool {
		(^int)(ctx)^ += 1
		return false
	}}
	chunk: [65_536]u8
	for &b in chunk {
		b = '\n'
	}
	testing.expect_value(t, stream_feed(&s, chunk[:]).kind, agent.Error_Kind.None)
	testing.expect_value(t, polls, 0)
	testing.expect_value(t, s.counters.total, u64(len(chunk)))
	testing.expect_value(t, s.counters.frame, u64(0))
	testing.expect_value(t, s.records, 0)

	polls = 0
	for i := 0; i < len(chunk); i += 2 {
		chunk[i] = '\r'
	}
	testing.expect_value(t, stream_feed(&s, chunk[:]).kind, agent.Error_Kind.None)
	testing.expect_value(t, polls, 0)
	testing.expect_value(t, s.counters.total, u64(2 * len(chunk)))
	testing.expect_value(t, s.counters.frame, u64(0))
	testing.expect_value(t, s.records, 0)

	polls = 0
	record := "{\"type\":\"system\"}\n"
	testing.expect_value(t, stream_feed(&s, transmute([]u8)record).kind, agent.Error_Kind.None)
	testing.expect(t, polls > 0, "nonempty records check liveness")
	testing.expect_value(t, s.records, 1)
}

@(test)
total_stdout_bound_counts_delimiters :: proc(t: ^testing.T) {
	c := wire.Stream_Counters{total = STDOUT_LIMIT - 1}
	testing.expect(t, wire.take_bytes(&c, 0, true, FRAME_LIMIT, STDOUT_LIMIT), "the last byte may be an LF")
	testing.expect(t, !wire.take_bytes(&c, 0, true, FRAME_LIMIT, STDOUT_LIMIT), "one more delimiter is refused")
	testing.expect_value(t, c.total, u64(STDOUT_LIMIT))
}

@(test)
sink_refusal_and_cancellation_stop_the_stream :: proc(t: ^testing.T) {
	seen: Seen
	seen.refuse = 1
	s: Stream
	test_stream_init(&s, &seen)
	line := "{\"subtype\":\"delta\",\"text\":\"a\"}\n{\"subtype\":\"delta\",\"text\":\"b\"}\n"
	e := stream_feed(&s, transmute([]u8)line)
	testing.expect_value(t, e.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, seen.count, 1)
	seen_free(&seen)
	test_stream_free(&s)

	seen3: Seen
	s3: Stream
	test_stream_init(&s3, &seen3)
	seen3.cancel = true
	e = stream_feed(&s3, transmute([]u8)line)
	testing.expect_value(t, e.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, seen3.count, 1)
	seen_free(&seen3)
	test_stream_free(&s3)
}

@(test)
expired_budget_is_a_transport_timeout :: proc(t: ^testing.T) {
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer seen_free(&seen)
	defer test_stream_free(&s)
	s.deadline = 0
	line := "{\"type\":\"system\"}\n"
	e := stream_feed(&s, transmute([]u8)line)
	testing.expect_value(t, e.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, e.code, TIMEOUT_CODE)
}

@(test)
usage_zero_is_distinct_from_absent :: proc(t: ^testing.T) {
	for with_usage in 0 ..< 2 {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		line := "{\"type\":\"result\",\"result\":\"x\"}\n"
		zero := "{\"type\":\"result\",\"result\":\"x\",\"usage\":{\"total_tokens\":0,\"context_window\":0}}\n"
		data := zero if with_usage == 1 else line
		testing.expect(t, stream_feed(&s, transmute([]u8)data).kind == .None, "valid result")
		if with_usage == 1 {
			testing.expect(t, s.usage.present == {.Total, .Context_Window}, "explicit zeros are present")
			testing.expect_value(t, s.usage.total_tokens, u64(0))
		} else {
			testing.expect(t, s.usage.present == {}, "absence is unknown")
		}
		seen_free(&seen)
		test_stream_free(&s)
	}
}

@(test)
allocation_failure_is_out_of_memory_and_leaves_no_leak :: proc(t: ^testing.T) {
	for fail_at in 1 ..= 12 {
		fa := Failing{backing = context.allocator, fail_at = fail_at}
		alloc := mem.Allocator{procedure = failing_proc, data = &fa}
		seen: Seen
		s: Stream
		stream_init(&s, alloc)
		s.line = make([]u8, FRAME_LIMIT)
		s.sink = {ctx = &seen, emit = seen_emit_copy}
		s.deadline = max(u64)
		_ = machine_admit(&s.m)
		_ = machine_spawn(&s.m)
		e := feed_all(&s, SUCCESS, 4096)
		if fa.fired {
			testing.expect_value(t, e.kind, agent.Error_Kind.OutOfMemory)
		}
		seen_free(&seen)
		test_stream_free(&s)
	}
}

Failing :: struct {
	backing:         mem.Allocator,
	calls, fail_at:  int,
	fired:           bool,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
test_tool_level_accounts_tool_records :: proc(t: ^testing.T) {
	seen: Seen
	s: Stream
	test_stream_init(&s, &seen)
	defer test_stream_free(&s)
	defer seen_free(&seen)
	s.access = .DangerFullAccess
	lines := [?]string {
		`{"type":"tool_call","subtype":"started","call_id":"A","tool_call":{"shellToolCall":{"args":{"command":"secret"}}}}`,
		`{"type":"tool_call","subtype":"started","call_id":"A","tool_call":{"shellToolCall":{}}}`,
		`{"type":"tool_call","subtype":"started","call_id":"B","tool_call":{"readToolCall":{}}}`,
		`{"type":"tool_call","subtype":"completed","call_id":"A","tool_call":{"shellToolCall":{"result":{"success":{}}}}}`,
		`{"type":"tool_call","subtype":"completed","call_id":"B","tool_call":{"readToolCall":{"result":{"rejected":{}}}}}`,
		`{"type":"tool_call","subtype":"completed","call_id":"C","tool_call":{"newToolCall":{"result":{"success":{}}}}}`,
	}
	for line in lines {
		testing.expect_value(t, stream_record(&s, line).kind, agent.Error_Kind.None)
	}
	testing.expect_value(t, s.tools.counts, agent.Tool_Counts{started = 3, finished = 2, failed = 1, denied = 1})
	for bad in ([?]string {
		`{"type":"tool_call","subtype":"started","tool_call":{"readToolCall":{}}}`,
		`{"type":"tool_call","subtype":"updated","call_id":"D","tool_call":{"readToolCall":{}}}`,
		`{"type":"tool_call","subtype":"started","call_id":"D","tool_call":{}}`,
		`{"type":"tool_call","subtype":"started","call_id":"D","tool_call":{"readToolCall":{},"lsToolCall":{}}}`,
		`{"type":"tool_call","subtype":"started","call_id":"","tool_call":{"readToolCall":{}}}`,
	}) {
		testing.expect_value(t, stream_record(&s, bad).kind, agent.Error_Kind.Protocol)
	}
}

@(test)
test_access_argv_is_exact :: proc(t: ^testing.T) {
	levels := [?]agent.Access_Level{.Locked, .ReadOnly, .DangerFullAccess}
	wants := [?]string {
		"e|--print|--output-format|stream-json|--mode|ask|--sandbox|enabled|--resume|r|--model|m|--|p",
		"e|--print|--output-format|stream-json|--mode|ask|--sandbox|enabled|--trust|--resume|r|--model|m|--|p",
		"e|--print|--output-format|stream-json|--force|--sandbox|disabled|--trust|--resume|r|--model|m|--|p",
	}
	for level, i in levels {
		r: Request
		build_request(&r, "e", "r", "m", "p", level)
		testing.expect_value(t, strings.join(r.words[:r.count], "|", context.temp_allocator), wants[i])
	}
}

@(test)
locked_tool_does_not_emit_and_readonly_counts_it :: proc(t: ^testing.T) {
	for access in ([?]agent.Access_Level{.Locked, .ReadOnly}) {
		seen: Seen
		s: Stream
		test_stream_init(&s, &seen)
		defer test_stream_free(&s)
		defer seen_free(&seen)
		s.access = access
		e := stream_record(&s, `{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"shellToolCall":{"args":{"text":"SENTINEL"}}}}`)
		if access == .Locked {
			testing.expect(t, e.kind == .UnsupportedCapability && len(seen.kinds) == 0)
		} else {
			testing.expect(t, e.kind == .None && len(seen.kinds) == 1 && s.tools.counts.started == 1)
			if len(seen.kinds) == 1 {
				testing.expect_value(t, seen.kinds[0], agent.Event_Kind.Warning)
				testing.expect(t, !strings.contains(seen.texts[0], "SENTINEL"))
			}
		}
	}
}
