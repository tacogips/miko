package claude

// Differential tests. Each one compares the production code against an
// independent reference: a different chunking of the same bytes, a naive
// byte-at-a-time model, a u128 oracle, or core:encoding/json.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"
import "../wire"

// --- harness (same shape as the one in frames_test.odin, owned by this file) ---

DCase :: struct {
	arena: mem.Dynamic_Arena,
	run:   ^Run,
	h:     Handle,
	col:   Collector,
}

dcase_init :: proc(d: ^DCase, frame_cap, turn_cap: u64) {
	mem.dynamic_arena_init(&d.arena)
	a := mem.dynamic_arena_allocator(&d.arena)
	d.h.limits = Limits{1000, 100, 100, frame_cap, turn_cap}
	r := new(Run, a)
	d.h.accept_unproven = true
	r.h = &d.h
	r.scratch = a
	r.sink = collector_sink(&d.col)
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
	d.run = r
}

dcase_destroy :: proc(d: ^DCase) {
	collector_destroy(&d.col)
	mem.dynamic_arena_destroy(&d.arena)
}

// Chunk plans: 0 = whole buffer, k > 0 = fixed size k, k < 0 = seeded random
// sizes 1..17.
@(private = "file")
feed_plan :: proc(r: ^Run, data: []u8, plan: int, seed: u64) {
	state := seed * 2654435761 + 88172645463325252
	i := 0
	for i < len(data) {
		n := len(data) - i
		switch {
		case plan > 0:
			n = min(n, plan)
		case plan < 0:
			state ~= state << 13
			state ~= state >> 7
			state ~= state << 17
			n = min(n, int(state % 17) + 1)
		}
		feed(r, data[i:i + n])
		i += n
	}
}

@(private = "file")
expect_same :: proc(t: ^testing.T, label: string, a, b: ^DCase) {
	ra, rb := a.run, b.run
	testing.expectf(t, ra.failed == rb.failed, "%s: failed %v vs %v", label, ra.failed, rb.failed)
	testing.expectf(t, ra.failure.kind == rb.failure.kind && ra.failure.code == rb.failure.code, "%s: failure %v/%d vs %v/%d", label, ra.failure.kind, ra.failure.code, rb.failure.kind, rb.failure.code)
	testing.expectf(t, ra.result_seen == rb.result_seen, "%s: result_seen", label)
	testing.expectf(t, ra.answer_src == rb.answer_src, "%s: answer_src %v vs %v", label, ra.answer_src, rb.answer_src)
	testing.expectf(t, string(ra.snap[:]) == string(rb.snap[:]), "%s: snapshot", label)
	testing.expectf(t, string(ra.text[:]) == string(rb.text[:]), "%s: accumulated text", label)
	testing.expectf(t, ra.session_id == rb.session_id, "%s: session id", label)
	testing.expectf(t, ra.result_text == rb.result_text, "%s: result text", label)
	testing.expectf(t, ra.stop_reason == rb.stop_reason, "%s: stop reason", label)
	testing.expectf(t, ra.have_final == rb.have_final && ra.final_usage == rb.final_usage, "%s: final usage", label)
	testing.expectf(t, ra.retained == rb.retained, "%s: retained %d vs %d", label, ra.retained, rb.retained)
	testing.expectf(t, ra.life == rb.life, "%s: lifecycle diverged", label)
	testing.expectf(t, len(a.col.events) == len(b.col.events), "%s: %d events vs %d", label, len(a.col.events), len(b.col.events))
	for i in 0 ..< min(len(a.col.events), len(b.col.events)) {
		ea, eb := a.col.events[i], b.col.events[i]
		testing.expectf(t, ea.kind == eb.kind && ea.text == eb.text && ea.usage == eb.usage, "%s: event %d differs", label, i)
	}
}

@(private = "file")
UNICODE_STREAM :: `{"type":"system","subtype":"init","session_id":"u","model":"m"}` + "\n" +
	`{"type":"stream_event","session_id":"u","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"é😀 😀 a\"b\\c\n\t"}}}` + "\n" +
	`{"type":"stream_event","session_id":"u","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"日本語"}}}` + "\n" +
	`{"type":"result","subtype":"success","is_error":false,"session_id":"u","result":"é😀 \"q\"","stop_reason":"end_turn"}` + "\n"

@(private = "file")
FAILING_STREAMS := [?]string{
	`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"x"}}}` + "\n" + `{oops}` + "\n",
	`{"type":"system","session_id":"a"}` + "\n" + `{"type":"system","session_id":"b"}` + "\n",
	`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}` + "\n" + `{"type":"keep_alive"}` + "\n",
	`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"p"}}}` + "\n" + `{"type":"result","subtype":"error_max_turns","is_error":true,"result":"x"}` + "\n",
	`{"type":"result","subtype":"success","is_error":false,"result":"x"}` + "\n" + `{"type":"result","subtype":"success","is_error":false,"result":"x"}` + "\n",
	`{"type":"assistant","message":{"usage":{"input_tokens":18446744073709551615,"cache_creation_input_tokens":1}}}` + "\n",
	`{"type":"keep_alive"}` + "\n" + `{"type":"keep_alive"`, // unterminated tail: nothing processed
}

@(test)
differential_every_chunking_matches_whole_buffer :: proc(t: ^testing.T) {
	crlf, _ := strings.replace_all(NORMAL, "\n", "\r\n", context.temp_allocator)
	streams := make([dynamic]string, context.temp_allocator)
	append(&streams, NORMAL, crlf, UNICODE_STREAM)
	for s in FAILING_STREAMS {
		append(&streams, s)
	}
	plans := [?]int{1, 2, 3, 5, 7, 16, 64, 1000}
	for stream, si in streams {
		data := transmute([]u8)stream
		ref: DCase
		dcase_init(&ref, 4096, 65536)
		defer dcase_destroy(&ref)
		feed_plan(ref.run, data, 0, 0)
		for plan in plans {
			d: DCase
			dcase_init(&d, 4096, 65536)
			feed_plan(d.run, data, plan, 0)
			expect_same(t, strings.concatenate({"stream ", itoa(si), " chunk ", itoa(plan)}, context.temp_allocator), &ref, &d)
			dcase_destroy(&d)
		}
		for seed in 1 ..= u64(120) {
			d: DCase
			dcase_init(&d, 4096, 65536)
			feed_plan(d.run, data, -1, seed)
			expect_same(t, strings.concatenate({"stream ", itoa(si), " seed ", itoa(int(seed))}, context.temp_allocator), &ref, &d)
			dcase_destroy(&d)
		}
	}
}

@(private = "file")
itoa :: proc(n: int) -> string {
	buf: [24]u8
	i := len(buf)
	neg := n < 0
	v := n
	if neg { v = -v }
	if v == 0 {
		i -= 1
		buf[i] = '0'
	}
	for v > 0 {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
	}
	if neg {
		i -= 1
		buf[i] = '-'
	}
	s, _ := strings.clone(string(buf[i:]), context.temp_allocator)
	return s
}

@(test)
differential_unicode_text_survives_every_split :: proc(t: ^testing.T) {
	ref: DCase
	dcase_init(&ref, 4096, 65536)
	defer dcase_destroy(&ref)
	feed_plan(ref.run, transmute([]u8)string(UNICODE_STREAM), 0, 0)
	testing.expect(t, !ref.run.failed)
	// Surrogate pair escape and literal emoji decode to the same bytes.
	testing.expect_value(t, joined(&ref.col, .TextDelta), "é😀 😀 a\"b\\c\n\t")
	testing.expect_value(t, joined(&ref.col, .ThinkingDelta), "日本語")
	testing.expect_value(t, ref.run.result_text, "é😀 \"q\"")
	testing.expect_value(t, ref.run.answer_src, Answer_Src.Result)
}

// The byte-accounting and parser differentials moved to wire/differential_test.odin
// and the clock oracle to process/clock_test.odin.

// --- arithmetic vs a u128 oracle ---------------------------------------------------

@(private = "file")
EDGE_VALUES :: [?]u64{0, 1, 2, 3, max(u64) / 2, max(u64) - 2, max(u64) - 1, max(u64)}

@(test)
differential_checked_arithmetic_matches_u128 :: proc(t: ^testing.T) {
	for a in EDGE_VALUES {
		for b in EDGE_VALUES {
			s, ok := add_checked(a, b)
			want := u128(a) + u128(b)
			testing.expectf(t, ok == (want <= u128(max(u64))), "add %d %d", a, b)
			if ok { testing.expectf(t, u128(s) == want, "sum %d %d", a, b) } else { testing.expect(t, s == 0) }
			for c in EDGE_VALUES {
				s3, ok3 := add3_checked(a, b, c)
				want3 := u128(a) + u128(b) + u128(c)
				testing.expectf(t, ok3 == (want3 <= u128(max(u64))), "add3 %d %d %d", a, b, c)
				if ok3 { testing.expectf(t, u128(s3) == want3, "sum3 %d %d %d", a, b, c) }
			}
		}
	}
}

// --- request encoder vs core:encoding/json -------------------------------------------

@(private = "file")
Wire_Block :: struct {
	type: string,
	text: string,
}

@(private = "file")
Wire_Message :: struct {
	role:    string,
	content: []Wire_Block,
}

@(private = "file")
Wire_Request :: struct {
	type:    string,
	message: Wire_Message,
}

@(private = "file")
TRICKY_TEXT := [?]string{
	"plain",
	"with space and 'quotes' and \"double\"",
	"back\\slash \\n literal",
	"line\nfeed\r\ncrlf\ttab",
	"ctrl \x01\x02\x1f end",
	"é 日本語 😀   ",
	"$(touch pwned) `id` ; | & > < * ?",
	"</script> {\"type\":\"result\"}",
	" leading and trailing ",
}

@(test)
differential_request_encoding_matches_core_json_decoder :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	for system in ([?]string{"", "be brief", "sys \"q\"\n\\ é"}) {
		for prompt in TRICKY_TEXT {
			h := Handle{}
			h.limits = Limits{1000, 100, 100, 1 << 20, 1 << 22}
			h.system_prompt = system
			req, err := build_request(&h, agent.Turn_Input{prompt = prompt}, a)
			testing.expect_value(t, err.kind, agent.Error_Kind.None)
			if err.kind != .None { continue }
			testing.expect(t, len(req) > 1 && req[len(req) - 1] == '\n')
			testing.expectf(t, strings.count(string(req), "\n") == 1, "request must be one line: %q", prompt)

			decoded: Wire_Request
			uerr := json.unmarshal(req[:len(req) - 1], &decoded, .JSON, a)
			testing.expectf(t, uerr == nil, "core json rejected the request for %q: %v", prompt, uerr)
			testing.expect_value(t, decoded.type, "user")
			testing.expect_value(t, decoded.message.role, "user")
			want_blocks := system == "" ? 1 : 2
			testing.expect_value(t, len(decoded.message.content), want_blocks)
			if len(decoded.message.content) != want_blocks { continue }
			if system != "" {
				testing.expect_value(t, decoded.message.content[0].type, "text")
				testing.expect_value(t, decoded.message.content[0].text, strings.concatenate({"Instructions:\n", system}, a))
			}
			last := decoded.message.content[want_blocks - 1]
			testing.expect_value(t, last.type, "text")
			testing.expect_value(t, last.text, prompt)
		}
	}
}
