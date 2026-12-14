package wire

// Differential tests for the shared byte accounting and the JSON reader. Each
// compares production code against an independent reference: a naive
// byte-at-a-time model, a u128 oracle, or core:encoding/json.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

// naive_stream_ok replays the stream one byte at a time: every payload byte
// charges frame and total, the LF charges the total only and resets the frame.
@(private = "file")
naive_stream_ok :: proc(data: []u8, fcap, tcap: u64) -> (ok: bool, frame, total: u64) {
	for b in data {
		if b == '\n' {
			if total + 1 > tcap { return false, frame, total }
			total += 1
			frame = 0
		} else {
			if frame + 1 > fcap || total + 1 > tcap { return false, frame, total }
			frame += 1
			total += 1
		}
	}
	return true, frame, total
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
		want_ok, want_frame, want_total := naive_stream_ok(data, fcap, tcap)

		// Segment exactly like the readers: payload up to the next LF, LF included.
		c := Stream_Counters{}
		got_ok := true
		i := 0
		for i < len(data) && got_ok {
			seg, lf := next_segment(data[i:])
			got_ok = take_bytes(&c, u64(len(seg)), lf, fcap, tcap)
			i += len(seg) + (lf ? 1 : 0)
		}
		testing.expectf(t, got_ok == want_ok, "fcap %d tcap %d data %q: got %v want %v", fcap, tcap, string(data), got_ok, want_ok)
		if want_ok && got_ok {
			testing.expectf(t, c.frame == want_frame && c.total == want_total, "counters %d/%d want %d/%d", c.frame, c.total, want_frame, want_total)
		}
	}
}

@(private = "file")
EDGE_VALUES :: [?]u64{0, 1, 2, 3, max(u64) / 2, max(u64) - 2, max(u64) - 1, max(u64)}

@(test)
differential_accept_count_matches_u128 :: proc(t: ^testing.T) {
	for used in EDGE_VALUES {
		for cap in EDGE_VALUES {
			if used > cap { continue }
			for n in EDGE_VALUES {
				nu, nok := accept_count(used, n, cap)
				fits := u128(used) + u128(n) <= u128(cap)
				testing.expectf(t, nok == fits, "accept %d %d %d", used, n, cap)
				if fits { testing.expect(t, u128(nu) == u128(used) + u128(n)) } else { testing.expect(t, nu == used) }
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
							total_need := u128(t0) + u128(n) + lf_cost
							want := u128(f0) + u128(n) <= u128(fcap) && total_need <= u128(tcap)
							testing.expectf(t, ok == want, "f0 %d t0 %d n %d lf %v fcap %d tcap %d", f0, t0, n, lf, fcap, tcap)
							if ok {
								testing.expect(t, u128(c.total) == total_need)
								testing.expect(t, lf ? c.frame == 0 : u128(c.frame) == u128(f0) + u128(n))
							} else {
								testing.expect(t, c.frame == f0 && c.total == t0) // rejection preserves counters
							}
						}
					}
				}
			}
		}
	}
}

@(private = "file")
TRICKY_TEXT := [?]string{
	"plain",
	"with space and 'quotes' and \"double\"",
	"back\\slash \\n literal",
	"line\nfeed\r\ncrlf\ttab",
	"ctrl \x01\x02\x1f end",
	"é 日本語 😀   ",
	"$(touch pwned) `id` ; | & > < * ?",
	"</script> {\"type\":\"result\"}",
	" leading and trailing ",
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

// Parser limits and split behavior that both drivers rely on.
@(test)
json_trailing_input_and_key_limits :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	for doc in ([?]string{`{"a":1} `, `{"a":1}	`}) {
		_, fail := json_parse(doc, a)
		testing.expectf(t, fail == .None, "trailing whitespace rejected: %q", doc)
	}
	for doc in ([?]string{`{"a":1} x`, `{"a":1}{`, `[] []`}) {
		_, fail := json_parse(doc, a)
		testing.expectf(t, fail != .None, "trailing input accepted: %q", doc)
	}
	// Escaped duplicates are detected after decoding.
	_, dup := json_parse(`{"a":1,"a":2}`, a)
	testing.expect_value(t, dup, Json_Fail.Duplicate)
}
