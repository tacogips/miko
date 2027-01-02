package claude

// Boundary tests: zero, cap - 1, cap, cap + 1 and u64 maximum for every limit
// the design names. Frames are fed straight into the interpreter, so none of
// these tests spawn a process.

import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"

@(private = "file")
KEEP :: `{"type":"keep_alive"}` // 21 bytes

@(private)
feed_string :: proc(d: ^DCase, s: string) {
	feed(d.run, transmute([]u8)s)
}

// --- frame and turn limits ---------------------------------------------------------

@(test)
boundary_frame_cap_counts_the_carriage_return :: proc(t: ^testing.T) {
	line_len := u64(len(KEEP))
	{
		d: DCase
		dcase_init(&d, line_len + 1, 1000)
		defer dcase_destroy(&d)
		feed_string(&d, KEEP + "\r\n") // payload + CR == cap
		testing.expect(t, !d.run.failed)
	}
	{
		d: DCase
		dcase_init(&d, line_len, 1000)
		defer dcase_destroy(&d)
		feed_string(&d, KEEP + "\r\n") // cap + 1 because of the CR
		testing.expect(t, d.run.failed)
		testing.expect_value(t, d.run.failure.code, i64(P_FRAME_LIMIT))
	}
	{
		d: DCase
		dcase_init(&d, line_len, 1000)
		defer dcase_destroy(&d)
		feed_string(&d, KEEP + "\n") // LF alone is never counted in the frame
		testing.expect(t, !d.run.failed)
	}
}

@(test)
boundary_turn_cap_counts_every_delimiter :: proc(t: ^testing.T) {
	two := KEEP + "\n" + KEEP + "\n"
	total := u64(len(two))
	{
		d: DCase
		dcase_init(&d, 32, total)
		defer dcase_destroy(&d)
		feed_string(&d, two)
		testing.expect(t, !d.run.failed)
		testing.expect_value(t, d.run.counters.total, total)
	}
	{
		d: DCase
		dcase_init(&d, 32, total - 1)
		defer dcase_destroy(&d)
		feed_string(&d, two)
		testing.expect(t, d.run.failed)
		testing.expect_value(t, d.run.failure.code, i64(P_TURN_LIMIT))
		// The first line fit, so exactly one frame was consumed.
		testing.expect_value(t, d.run.counters.total, u64(len(KEEP) + 1))
	}
	{
		// The turn cap can bite on the delimiter alone.
		d: DCase
		dcase_init(&d, 32, u64(len(KEEP)))
		defer dcase_destroy(&d)
		feed_string(&d, KEEP + "\n")
		testing.expect(t, d.run.failed)
		testing.expect_value(t, d.run.failure.code, i64(P_TURN_LIMIT))
	}
}

@(test)
boundary_unterminated_oversize_fails_on_the_first_excess_byte :: proc(t: ^testing.T) {
	cap :: 16
	d: DCase
	dcase_init(&d, cap, 1000)
	defer dcase_destroy(&d)
	prefix := `{"type":"system","pad":"0123456789abcdef`
	data := transmute([]u8)prefix
	for i in 0 ..< len(data) {
		feed(d.run, data[i:i + 1])
		if i + 1 <= cap {
			testing.expectf(t, !d.run.failed, "failed early at byte %d", i + 1)
		} else {
			testing.expectf(t, d.run.failed, "byte %d beyond the cap was accepted", i + 1)
			break
		}
	}
	testing.expect_value(t, d.run.failure.code, i64(P_FRAME_LIMIT))
	testing.expect(t, len(d.run.frame) <= cap) // no unbounded growth
	testing.expect_value(t, d.run.counters.frame, u64(cap))
	// A failed run ignores further input: nothing is appended afterwards.
	before := len(d.run.frame)
	feed_string(&d, "more bytes\n")
	testing.expect_value(t, len(d.run.frame), before)
}

@(test)
boundary_trailing_garbage_after_valid_json_is_rejected :: proc(t: ^testing.T) {
	for line in ([?]string{
		KEEP + "x",
		KEEP + KEEP,
		KEEP + " x",
		`{"type":"keep_alive"}}`,
		`{"type":"keep_alive"} {"type":"keep_alive"}`,
	}) {
		d: DCase
		dcase_init(&d, 4096, 65536)
		feed_string(&d, strings.concatenate({line, "\n"}, context.temp_allocator))
		testing.expectf(t, d.run.failed, "accepted %q", line)
		testing.expect_value(t, d.run.failure.code, i64(P_MALFORMED))
		dcase_destroy(&d)
	}
}

@(test)
boundary_nesting_depth_inside_a_frame :: proc(t: ^testing.T) {
	// The frame object is depth 1, so 63 nested arrays reach the limit of 64.
	for depth in ([?]int{0, 1, 62, 63, 64, 65, 500}) {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"type":"keep_alive","x":`)
		if depth == 0 { strings.write_byte(&sb, '0') }
		for _ in 0 ..< depth { strings.write_byte(&sb, '[') }
		for _ in 0 ..< depth { strings.write_byte(&sb, ']') }
		strings.write_string(&sb, "}\n")
		d: DCase
		dcase_init(&d, 65536, 1 << 20)
		feed_string(&d, strings.to_string(sb))
		if depth <= 63 {
			testing.expectf(t, !d.run.failed, "depth %d rejected", depth)
		} else {
			testing.expectf(t, d.run.failed && d.run.failure.code == P_JSON_LIMIT, "depth %d: failed=%v code=%d", depth, d.run.failed, d.run.failure.code)
		}
		dcase_destroy(&d)
	}
}

// --- request size --------------------------------------------------------------------

@(test)
boundary_request_size_is_checked_against_the_frame_cap :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	for system in ([?]string{"", "sys"}) {
		input := agent.Turn_Input{prompt = "hello \"world\"\n"}
		big := Handle{limits = Limits{1000, 100, 100, 1 << 20, 1 << 22}, system_prompt = system}
		req, err := build_request(&big, input, a)
		testing.expect_value(t, err.kind, agent.Error_Kind.None)
		exact := u64(len(req)) // includes the LF

		at_cap := Handle{limits = Limits{1000, 100, 100, exact, exact}, system_prompt = system}
		req2, err2 := build_request(&at_cap, input, a)
		testing.expectf(t, err2.kind == .None, "request of exactly cap bytes rejected (system %q)", system)
		testing.expect_value(t, string(req2), string(req))

		below := Handle{limits = Limits{1000, 100, 100, exact - 1, exact - 1}, system_prompt = system}
		req3, err3 := build_request(&below, input, a)
		testing.expect_value(t, err3.kind, agent.Error_Kind.InvalidParams)
		testing.expect(t, req3 == nil)
		testing.expect(t, !err3.unknown_outcome && !err3.retryable) // nothing was sent
	}
}

@(test)
boundary_request_size_through_the_driver_creates_no_child :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	opts := Options{max_frame_bytes = 1024, max_turn_bytes = 2048}
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/false" // would exit 1 if it were ever spawned
	cfg.working_dir = "/tmp"
	cfg.env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	drv := driver(&opts)
	h, oerr := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)

	for n in ([?]int{1024, 1025, 100_000, 10_000_000}) {
		prompt := strings.repeat("a", n, context.temp_allocator)
		_, err := drv.prompt(h, agent.Turn_Input{prompt = prompt}, 1, agent.Event_Sink{}, agent.Cancel{}, a)
		testing.expectf(t, err.kind == .InvalidParams, "n=%d: %v", n, err.kind)
		testing.expect(t, !err.unknown_outcome && !err.retryable)
	}
	testing.expect_value(t, drv.close(h, a).kind, agent.Error_Kind.None)
}

// --- options ----------------------------------------------------------------------------

@(test)
boundary_options_edges_per_field :: proc(t: ^testing.T) {
	ok_cases := [?]Options{
		{timeout_ms = 1},
		{timeout_ms = 86_400_000},
		{grace_ms = 86_400_000},
		{reap_ms = 86_400_000},
		{max_frame_bytes = 1, max_turn_bytes = 1},
		{max_frame_bytes = 1_048_576, max_turn_bytes = 1_048_576},
		{max_turn_bytes = 67_108_864},
		{max_frame_bytes = 16_777_216}, // equals the default turn cap
	}
	bad_cases := [?]Options{
		{timeout_ms = 86_400_001},
		{timeout_ms = max(u64)},
		{grace_ms = 86_400_001},
		{reap_ms = 86_400_001},
		{max_frame_bytes = 2, max_turn_bytes = 1},
		{max_frame_bytes = 16_777_217}, // frame > default turn
		{max_turn_bytes = 67_108_865},
		{max_turn_bytes = max(u64)},
		{max_frame_bytes = max(u64)},
		{max_frame_bytes = 67_108_865, max_turn_bytes = 67_108_864},
	}
	for c in ok_cases {
		cc := c
		_, ok := resolve_options(&cc)
		testing.expectf(t, ok, "rejected %v", c)
	}
	for c in bad_cases {
		cc := c
		_, ok := resolve_options(&cc)
		testing.expectf(t, !ok, "accepted %v", c)
	}
	// Individual zero fields select their own defaults.
	partial := Options{timeout_ms = 7}
	l, ok := resolve_options(&partial)
	testing.expect(t, ok)
	testing.expect_value(t, l.timeout_ms, u64(7))
	testing.expect_value(t, l.grace_ms, u64(DEFAULT_GRACE_MS))
	testing.expect_value(t, l.max_turn_bytes, u64(DEFAULT_TURN_BYTES))
	// Resolving never writes back to the caller's options.
	testing.expect_value(t, partial.grace_ms, u64(0))
}

// --- usage arithmetic through the interpreter --------------------------------------------

@(private = "file")
assistant_usage :: proc(fresh, creation, read: string) -> string {
	return strings.concatenate({
		`{"type":"assistant","message":{"content":[],"usage":{"input_tokens":`, fresh,
		`,"cache_creation_input_tokens":`, creation,
		`,"cache_read_input_tokens":`, read, `}}}` + "\n",
	}, context.temp_allocator)
}

@(test)
boundary_usage_sum_at_u64_edges :: proc(t: ^testing.T) {
	MAXS :: "18446744073709551615"
	NEARS :: "18446744073709551614"
	OVER :: "18446744073709551616"
	Case :: struct {
		fresh, creation, read: string,
		ok:                    bool,
		sum:                   u64,
	}
	cases := [?]Case{
		{"0", "0", "0", true, 0},
		{MAXS, "0", "0", true, max(u64)},
		{NEARS, "1", "0", true, max(u64)},
		{NEARS, "0", "1", true, max(u64)},
		{"0", MAXS, "0", true, max(u64)},
		{"0", "0", MAXS, true, max(u64)},
		{NEARS, "1", "1", false, 0},
		{MAXS, "1", "0", false, 0},
		{"0", MAXS, "1", false, 0},
		{OVER, "0", "0", false, 0}, // does not fit u64 at all
		{"-1", "0", "0", false, 0},
		{"1.5", "0", "0", false, 0},
		{`"3"`, "0", "0", false, 0},
	}
	for c in cases {
		d: DCase
		dcase_init(&d, 4096, 65536)
		feed_string(&d, assistant_usage(c.fresh, c.creation, c.read))
		if c.ok {
			testing.expectf(t, !d.run.failed, "%s+%s+%s rejected", c.fresh, c.creation, c.read)
			testing.expect_value(t, d.run.context_used, c.sum)
			testing.expect_value(t, count_kind(&d.col, .Usage), 1)
		} else {
			testing.expectf(t, d.run.failed, "%s+%s+%s accepted", c.fresh, c.creation, c.read)
			testing.expect_value(t, d.run.failure.code, i64(P_USAGE))
			testing.expect_value(t, count_kind(&d.col, .Usage), 0) // nothing emitted for a bad count
		}
		dcase_destroy(&d)
	}
}

@(test)
boundary_usage_is_reported_only_for_present_fields :: proc(t: ^testing.T) {
	{
		// Cache counts without fresh input never invent a context size.
		d: DCase
		dcase_init(&d, 4096, 65536)
		defer dcase_destroy(&d)
		feed_string(&d, `{"type":"assistant","message":{"content":[],"usage":{"cache_read_input_tokens":9}}}` + "\n")
		testing.expect(t, !d.run.failed)
		testing.expect_value(t, count_kind(&d.col, .Usage), 0)
		testing.expect(t, !d.run.have_context)
	}
	{
		// A reported zero is a value, not an absence.
		d: DCase
		dcase_init(&d, 4096, 65536)
		defer dcase_destroy(&d)
		feed_string(&d, assistant_usage("0", "0", "0"))
		testing.expect_value(t, count_kind(&d.col, .Usage), 1)
		testing.expect(t, .Context_Used in d.col.events[0].usage.present)
		testing.expect_value(t, d.col.events[0].usage.context_used, u64(0))
	}
	{
		// Cost: zero and positive values are kept; null is absent; a negative,
		// non-number or non-finite value is malformed and fails the turn.
		Cost_Case :: struct {
			json: string,
			bad:  bool,
			want: bool,
			val:  f64,
		}
		cost_cases := [?]Cost_Case{
			{"0", false, true, 0}, {"0.25", false, true, 0.25}, {"null", false, false, 0},
			{"-0.5", true, false, 0}, {`"1"`, true, false, 0}, {"true", true, false, 0}, {"1e999", true, false, 0},
		}
		for tc in cost_cases {
			d: DCase
			dcase_init(&d, 4096, 65536)
			feed_string(&d, strings.concatenate({
				`{"type":"result","subtype":"success","is_error":false,"result":"x","usage":{"output_tokens":1},"total_cost_usd":`,
				tc.json, "}\n",
			}, context.temp_allocator))
			if tc.bad {
				testing.expectf(t, d.run.failed && d.run.failure.kind == .Protocol && d.run.failure.code == P_USAGE, "cost %s: not rejected", tc.json)
			} else {
				testing.expectf(t, !d.run.failed, "cost %s: run failed", tc.json)
				u := d.run.final_usage
				testing.expectf(t, (.Cost_USD in u.present) == tc.want, "cost %s: present=%v", tc.json, .Cost_USD in u.present)
				if tc.want { testing.expect_value(t, u.cost_usd, tc.val) }
				testing.expect(t, .Total not_in u.present) // never inferred
			}
			dcase_destroy(&d)
		}
	}
}

@(test)
boundary_context_window_selection :: proc(t: ^testing.T) {
	Case :: struct {
		name, init, model_usage: string,
		want:                    u64, // 0 means omitted
	}
	cases := [?]Case{
		{"exact init model beats selected", "m1", `{"m1":{"contextWindow":10},"claude-test-1":{"contextWindow":20}}`, 10},
		{"selected model when init is unknown", "", `{"other":{"contextWindow":5},"claude-test-1":{"contextWindow":20}}`, 20},
		{"selected model when init is not listed", "m9", `{"other":{"contextWindow":5},"claude-test-1":{"contextWindow":20}}`, 20},
		{"sole entry", "", `{"zzz":{"contextWindow":7}}`, 7},
		{"ambiguous entries are omitted", "", `{"a":{"contextWindow":1},"b":{"contextWindow":2}}`, 0},
		{"matched entry without a window is omitted", "m1", `{"m1":{},"claude-test-1":{"contextWindow":20}}`, 0},
		{"no entries", "", `{}`, 0},
		{"null modelUsage is absent", "", `null`, 0},
	}
	for c in cases {
		d: DCase
		dcase_init(&d, 4096, 65536)
		if c.init != "" {
			feed_string(&d, strings.concatenate({`{"type":"system","subtype":"init","model":"`, c.init, `"}` + "\n"}, context.temp_allocator))
		}
		feed_string(&d, strings.concatenate({
			`{"type":"result","subtype":"success","is_error":false,"result":"x","modelUsage":`, c.model_usage, "}\n",
		}, context.temp_allocator))
		testing.expectf(t, !d.run.failed, "%s: failed", c.name)
		has := .Context_Window in d.run.final_usage.present
		testing.expectf(t, has == (c.want != 0), "%s: present=%v", c.name, has)
		if c.want != 0 { testing.expectf(t, d.run.final_usage.context_window == c.want, "%s: got %d", c.name, d.run.final_usage.context_window) }
		dcase_destroy(&d)
	}
}

@(test)
boundary_snapshot_replacement_and_retained_accounting :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	feed_string(&d, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"ab"}}}` + "\n")
	feed_string(&d, `{"type":"assistant","message":{"content":[{"type":"text","text":"xy"},{"type":"text","text":"z"}]}}` + "\n")
	testing.expect_value(t, string(d.run.snap[:]), "xyz")
	testing.expect_value(t, d.run.retained, u64(5)) // 2 delta bytes + 3 snapshot bytes
	feed_string(&d, `{"type":"assistant","message":{"content":[{"type":"text","text":"q"}]}}` + "\n")
	testing.expect_value(t, string(d.run.snap[:]), "q") // latest snapshot replaces, never appends
	testing.expect_value(t, d.run.retained, u64(3))
	feed_string(&d, `{"type":"assistant","message":{"content":[{"type":"text","text":"   "}]}}` + "\n")
	testing.expect_value(t, string(d.run.snap[:]), "q") // blank snapshot never replaces a real one
	testing.expect_value(t, count_kind(&d.col, .ResponseSnapshot), 0) // snapshots are never re-emitted as deltas
	testing.expect_value(t, count_kind(&d.col, .TextDelta), 1)
}

@(test)
boundary_nested_assistant_output_is_ignored :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	feed_string(&d, `{"type":"assistant","parent_tool_use_id":"p","message":{"content":[{"type":"text","text":"sub"}]}}` + "\n")
	testing.expect(t, !d.run.failed)
	testing.expect_value(t, len(d.run.snap), 0)
}
