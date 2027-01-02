package claude

import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"
import "../wire"

Seen :: struct {
	kind:  agent.Event_Kind,
	text:  string,
	usage: agent.Usage,
}

Collector :: struct {
	events:      [dynamic]Seen,
	refuse_at:   int, // refuse the Nth event (1-based); 0 never
	cancel_flag: ^bool, // set on the first TextDelta
}

collect_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	c := (^Collector)(ctx)
	text, _ := strings.clone(ev.text)
	append(&c.events, Seen{ev.kind, text, ev.usage})
	if c.cancel_flag != nil && ev.kind == .TextDelta {
		c.cancel_flag^ = true
	}
	return !(c.refuse_at > 0 && len(c.events) >= c.refuse_at)
}

collector_sink :: proc(c: ^Collector) -> agent.Event_Sink {
	return agent.Event_Sink{ctx = c, emit = collect_emit}
}

collector_destroy :: proc(c: ^Collector) {
	for e in c.events {
		delete(e.text)
	}
	delete(c.events)
}

joined :: proc(c: ^Collector, kind: agent.Event_Kind) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for e in c.events {
		if e.kind == kind {
			strings.write_string(&sb, e.text)
		}
	}
	return strings.to_string(sb)
}

count_kind :: proc(c: ^Collector, kind: agent.Event_Kind) -> int {
	n := 0
	for e in c.events {
		if e.kind == kind {
			n += 1
		}
	}
	return n
}

// Harness: a Run in the Streaming phase with no child, fed directly.
@(private = "file")
Harness :: struct {
	arena: mem.Dynamic_Arena,
	run:   ^Run,
	h:     Handle,
}

@(private = "file")
harness_init :: proc(hn: ^Harness, c: ^Collector, frame_cap, turn_cap: u64) {
	mem.dynamic_arena_init(&hn.arena)
	a := mem.dynamic_arena_allocator(&hn.arena)
	hn.h.limits = Limits{1000, 100, 100, frame_cap, turn_cap}
	r := new(Run, a)
	hn.h.accept_unproven = true
	r.h = &hn.h
	r.scratch = a
	r.sink = collector_sink(c)
	r.selected_model = "claude-test-1"
	r.frame = make([dynamic]u8, 0, 64, a)
	r.text = make([dynamic]u8, 0, 0, a)
	r.snap = make([dynamic]u8, 0, 0, a)
	wire.wipe_arena_init(&r.arena, a)
	r.arena_alloc = wire.wipe_arena_allocator(&r.arena)
	life_apply(r, .Init)
	life_apply(r, .Spawn)
	life_apply(r, .Write)
	life_apply(r, .Submit_Done)
	hn.run = r
}

@(private = "file")
harness_destroy :: proc(hn: ^Harness) {
	mem.dynamic_arena_destroy(&hn.arena)
}

NORMAL :: `{"type":"system","subtype":"init","session_id":"s","model":"claude-test-1"}` + "\n" +
	`{"type":"stream_event","session_id":"s","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hm"}}}` + "\n" +
	`{"type":"stream_event","session_id":"s","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"aé"}}}` + "\n" +
	`{"type":"stream_event","session_id":"s","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"!"}}}` + "\n" +
	`{"type":"assistant","session_id":"s","message":{"content":[{"type":"text","text":"aé!"}],"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5}}}` + "\n" +
	`{"type":"result","subtype":"success","is_error":false,"session_id":"s","result":"","usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":0},"modelUsage":{"other":{"contextWindow":1},"claude-test-1":{"contextWindow":200000}}}` + "\n"

@(test)
frames_split_at_every_byte_match_whole_feed :: proc(t: ^testing.T) {
	whole: Collector
	defer collector_destroy(&whole)
	hw: Harness
	harness_init(&hw, &whole, 4096, 65536)
	defer harness_destroy(&hw)
	feed(hw.run, transmute([]u8)string(NORMAL))
	testing.expect(t, !hw.run.failed)
	testing.expect(t, hw.run.result_seen)

	split: Collector
	defer collector_destroy(&split)
	hs: Harness
	harness_init(&hs, &split, 4096, 65536)
	defer harness_destroy(&hs)
	data := transmute([]u8)string(NORMAL)
	for i in 0 ..< len(data) {
		feed(hs.run, data[i:i + 1])
	}
	testing.expect(t, !hs.run.failed)

	testing.expect_value(t, len(split.events), len(whole.events))
	for i in 0 ..< min(len(split.events), len(whole.events)) {
		testing.expect_value(t, split.events[i].kind, whole.events[i].kind)
		testing.expect_value(t, split.events[i].text, whole.events[i].text)
	}
	testing.expect_value(t, joined(&whole, .TextDelta), "aé!")
	testing.expect_value(t, joined(&whole, .ThinkingDelta), "hm")
	// Blank result text: the assistant snapshot is the answer, thinking never is.
	testing.expect_value(t, hw.run.answer_src, Answer_Src.Snapshot)
	testing.expect_value(t, string(hw.run.snap[:]), "aé!")

	// Usage: reported zero output survives, cache accounting counted once,
	// window picked by the init model, no invented total.
	u := hw.run.final_usage
	testing.expect(t, hw.run.have_final)
	testing.expect_value(t, u.input_tokens, u64(12))
	testing.expect_value(t, u.output_tokens, u64(0))
	testing.expect_value(t, u.cached_input_tokens, u64(5))
	testing.expect_value(t, u.context_window, u64(200000))
	testing.expect_value(t, u.context_used, u64(12))
	testing.expect(t, .Output in u.present && .Cached_Input in u.present)
	testing.expect(t, .Total not_in u.present && .Cost_USD not_in u.present)
	testing.expect_value(t, hw.run.session_id, "s")
}

@(test)
frames_crlf_and_coalesced :: proc(t: ^testing.T) {
	c: Collector
	defer collector_destroy(&c)
	hn: Harness
	harness_init(&hn, &c, 4096, 65536)
	defer harness_destroy(&hn)
	crlf, _ := strings.replace_all(NORMAL, "\n", "\r\n", context.temp_allocator)
	feed(hn.run, transmute([]u8)crlf)
	testing.expect(t, !hn.run.failed && hn.run.result_seen)
	testing.expect_value(t, joined(&c, .TextDelta), "aé!")
}

@(private = "file")
expect_protocol :: proc(t: ^testing.T, input: string, code: i64, frame_cap: u64 = 4096, turn_cap: u64 = 65536) {
	c: Collector
	defer collector_destroy(&c)
	hn: Harness
	harness_init(&hn, &c, frame_cap, turn_cap)
	defer harness_destroy(&hn)
	feed(hn.run, transmute([]u8)input)
	testing.expectf(t, hn.run.failed, "%q accepted", input)
	testing.expect_value(t, hn.run.failure.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, hn.run.failure.code, code)
}

@(test)
frames_protocol_failures :: proc(t: ^testing.T) {
	expect_protocol(t, "\n", P_BLANK)
	expect_protocol(t, "\r\n", P_BLANK)
	expect_protocol(t, "{oops}\n", P_MALFORMED)
	expect_protocol(t, "\xff\xfe\n", P_UTF8)
	expect_denied(t, `{"type":"mystery"}` + "\n")
	expect_protocol(t, `{"a":1}` + "\n", P_BAD_FIELD)
	expect_protocol(t, `{"type":"system","session_id":"a"}` + "\n" + `{"type":"system","session_id":"b"}` + "\n", P_SESSION_CONFLICT)
	res :: `{"type":"result","subtype":"success","is_error":false,"result":"x"}` + "\n"
	expect_protocol(t, res + res, P_DUPLICATE_RESULT)
	expect_protocol(t, res + `{"type":"system"}` + "\n", P_AFTER_RESULT)
	// Oversized data is rejected as it arrives, before any newline.
	expect_protocol(t, `{"type":"system","pad":"0123456789"`, P_FRAME_LIMIT, 16, 64)
	keep :: `{"type":"keep_alive"}` + "\n"
	expect_protocol(t, keep + keep + keep, P_TURN_LIMIT, 32, 50)
	// Usage validation.
	expect_protocol(t, `{"type":"assistant","message":{"usage":{"input_tokens":-1}}}` + "\n", P_USAGE)
	expect_protocol(t, `{"type":"assistant","message":{"usage":{"input_tokens":18446744073709551615,"cache_read_input_tokens":1}}}` + "\n", P_USAGE)
}

@(test)
frames_exact_cap_is_accepted :: proc(t: ^testing.T) {
	c: Collector
	defer collector_destroy(&c)
	hn: Harness
	line := `{"type":"keep_alive"}`
	harness_init(&hn, &c, u64(len(line)), 1000)
	defer harness_destroy(&hn)
	feed(hn.run, transmute([]u8)strings.concatenate({line, "\n"}, context.temp_allocator))
	testing.expect(t, !hn.run.failed)
	feed(hn.run, transmute([]u8)strings.concatenate({line, "x\n"}, context.temp_allocator))
	testing.expect(t, hn.run.failed) // cap + 1
}

@(private = "file")
expect_denied :: proc(t: ^testing.T, input: string) {
	c: Collector
	defer collector_destroy(&c)
	hn: Harness
	harness_init(&hn, &c, 4096, 65536)
	defer harness_destroy(&hn)
	feed(hn.run, transmute([]u8)input)
	testing.expectf(t, hn.run.failed, "%q not denied", input)
	testing.expect_value(t, hn.run.failure.kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, count_kind(&c, .PermissionDenied), 1)
	testing.expect_value(t, count_kind(&c, .TextDelta), 0)
	testing.expect(t, !hn.run.life.granted)
}

@(test)
frames_deny_tools_and_controls :: proc(t: ^testing.T) {
	expect_denied(t, `{"type":"control_request","request_id":"1"}` + "\n")
	expect_denied(t, `{"type":"assistant","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}` + "\n")
	expect_denied(t, `{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"x"}]}}` + "\n")
	expect_denied(t, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"t","name":"Bash"}}}` + "\n")
	expect_denied(t, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{"}}}` + "\n")
	expect_denied(t, `{"type":"result","subtype":"success","is_error":false,"result":"x","permission_denials":[{"tool_name":"Bash"}]}` + "\n")
}

@(test)
frames_provider_failure_never_promotes_partials :: proc(t: ^testing.T) {
	c: Collector
	defer collector_destroy(&c)
	hn: Harness
	harness_init(&hn, &c, 4096, 65536)
	defer harness_destroy(&hn)
	feed(hn.run, transmute([]u8)string(
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"partial"}}}` + "\n" +
		`{"type":"result","subtype":"error_during_execution","is_error":true,"result":"boom"}` + "\n"))
	testing.expect(t, hn.run.failed)
	testing.expect_value(t, hn.run.failure.kind, agent.Error_Kind.Process)
	testing.expect(t, hn.run.life.known) // a validated provider failure is a known outcome
	testing.expect_value(t, hn.run.answer_src, Answer_Src.None)
}

@(test)
frames_sink_refusal_stops_everything :: proc(t: ^testing.T) {
	c := Collector{refuse_at = 1}
	defer collector_destroy(&c)
	hn: Harness
	harness_init(&hn, &c, 4096, 65536)
	defer harness_destroy(&hn)
	feed(hn.run, transmute([]u8)string(NORMAL))
	testing.expect(t, hn.run.failed)
	testing.expect_value(t, hn.run.failure.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, len(c.events), 1) // nothing after the refused event
}
