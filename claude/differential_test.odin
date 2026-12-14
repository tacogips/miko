package claude

// Differential tests. Each one compares the production code against an
// independent reference: a different chunking of the same bytes, a naive
// byte-at-a-time model, a u128 oracle, or core:encoding/json.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"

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
	r.h = &d.h
	r.scratch = a
	r.sink = collector_sink(&d.col)
	r.selected_model = "claude-test-1"
	r.frame = make([dynamic]u8, 0, 64, a)
	r.text = make([dynamic]u8, 0, 0, a)
	r.snap = make([dynamic]u8, 0, 0, a)
	mem.dynamic_arena_init(&r.arena, a, a)
	r.arena_alloc = mem.dynamic_arena_allocator(&r.arena)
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

// --- byte accounting vs a naive byte-at-a-time model ------------------------------

// naive_stream_ok replays the stream one byte at a time: every payload byte
// charges frame and turn, the LF charges the turn only and resets the frame.
@(private = "file")
naive_stream_ok :: proc(data: []u8, fcap, tcap: u64) -> (ok: bool, frame, turn: u64) {
	for b in data {
		if b == '\n' {
			if turn + 1 > tcap { return false, frame, turn }
			turn += 1
			frame = 0
		} else {
			if frame + 1 > fcap || turn + 1 > tcap { return false, frame, turn }
			frame += 1
			turn += 1
		}
	}
	return true, frame, turn
}

@(test)
differential_take_bytes_matches_naive_model :: proc(t: ^testing.T) {
	state: u64 = 0x9E3779B97F4A7C15
	for _ in 0 ..< 4000 {
		state ~= state << 13
		state ~= state >> 7
		state ~= state << 17
		fcap := state % 8 + 1
		tcap := fcap + (state >> 8) % 40
		n := int((state >> 20) % 41)
		data := make([]u8, n, context.temp_allocator)
		bits := state >> 24
		for i in 0 ..< n {
			// Weighted toward newlines so frames reset often.
			data[i] = (bits >> u64(i % 40)) & 3 == 0 ? '\n' : 'a'
		}
		want_ok, want_frame, want_turn := naive_stream_ok(data, fcap, tcap)

		// Segment exactly like feed: payload up to the next LF, LF included.
		c := Stream_Counters{}
		got_ok := true
		i := 0
		for i < len(data) && got_ok {
			seg := len(data) - i
			lf := false
			for k in i ..< len(data) {
				if data[k] == '\n' {
					seg = k - i
					lf = true
					break
				}
			}
			got_ok = take_bytes(&c, u64(seg), lf, fcap, tcap)
			i += seg + (lf ? 1 : 0)
		}
		testing.expectf(t, got_ok == want_ok, "fcap %d tcap %d data %q: got %v want %v", fcap, tcap, string(data), got_ok, want_ok)
		if want_ok && got_ok {
			testing.expectf(t, c.frame == want_frame && c.turn == want_turn, "counters %d/%d want %d/%d", c.frame, c.turn, want_frame, want_turn)
		}
	}
}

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
			// remaining_ms is saturating subtraction.
			r := remaining_ms(a, b)
			testing.expectf(t, u128(r) == (u128(a) > u128(b) ? u128(a) - u128(b) : 0), "remaining %d %d", a, b)
			// accept_count on every (used <= cap) pair.
			if a <= b {
				for n in EDGE_VALUES {
					nu, nok := accept_count(a, n, b)
					fits := u128(a) + u128(n) <= u128(b)
					testing.expectf(t, nok == fits, "accept %d %d %d", a, n, b)
					if fits { testing.expect(t, u128(nu) == u128(a) + u128(n)) } else { testing.expect(t, nu == a) }
				}
			}
		}
	}
}

@(test)
differential_take_bytes_matches_u128_oracle_at_extremes :: proc(t: ^testing.T) {
	for fcap in EDGE_VALUES {
		for tcap in EDGE_VALUES {
			for f0 in ([?]u64{0, 1}) {
				for t0 in ([?]u64{0, 1}) {
					if f0 > fcap || t0 > tcap { continue }
					for n in EDGE_VALUES {
						for lf in ([?]bool{false, true}) {
							c := Stream_Counters{f0, t0}
							ok := take_bytes(&c, n, lf, fcap, tcap)
							lf_cost: u128 = 0
							if lf { lf_cost = 1 }
							turn_need := u128(t0) + u128(n) + lf_cost
							want := u128(f0) + u128(n) <= u128(fcap) && turn_need <= u128(tcap)
							testing.expectf(t, ok == want, "f0 %d t0 %d n %d lf %v fcap %d tcap %d", f0, t0, n, lf, fcap, tcap)
							if ok {
								testing.expect(t, u128(c.turn) == turn_need)
								testing.expect(t, lf ? c.frame == 0 : u128(c.frame) == u128(f0) + u128(n))
							} else {
								testing.expect(t, c.frame == f0 && c.turn == t0) // rejection preserves counters
							}
						}
					}
				}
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

@(test)
differential_json_parser_matches_core_marshal :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	for s in TRICKY_TEXT {
		enc, merr := json.marshal(s, {}, a)
		testing.expect(t, merr == nil)
		doc := strings.concatenate({`{"k":`, string(enc), `}`}, a)
		v, fail := json_parse(doc, a)
		testing.expectf(t, fail == .None, "rejected %q", doc)
		got, present, ok := json_string(v, "k")
		testing.expect(t, present && ok)
		testing.expect_value(t, got, s)
	}
}
