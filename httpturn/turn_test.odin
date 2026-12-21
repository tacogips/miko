package httpturn

// Whole turns through agent.run_turn with a scripted synthetic transport.

import "core:mem"
import "core:strings"
import "core:testing"
import "../agent"

@(private = "file")
OPENAI_STREAM :: "data: " + `{"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}` + "\n\n" +
	"data: " + `{"type":"response.reasoning_text.delta","delta":"think"}` + "\n\n" +
	"data: " + `{"type":"response.output_text.delta","delta":"Hel"}` + "\n\n" +
	"data: " + `{"type":"response.output_text.delta","delta":"lo é €"}` + "\n\n" +
	"data: " + `{"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":11,"output_tokens":6,"input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":2},"total_tokens":17}}}` + "\n\n"

@(private = "file")
DELTA :: "data: " + `{"type":"response.output_text.delta","delta":"x"}` + "\n\n"

@(private = "file")
DONE :: "data: " + `{"type":"response.completed","response":{"status":"completed"}}` + "\n\n"

@(private = "file")
DONE_NO_BLANK :: "data: " + `{"type":"response.completed","response":{"status":"completed"}}` + "\n"

@(private = "file")
run_openai :: proc(e: ^Env, chunks: []string, status: u16 = 200) -> agent.Outcome {
	env_init(e, .OpenAi, status, chunks)
	return env_run(e, env_config(e), agent.Turn_Input{prompt = "hi"})
}

@(private = "file")
expect_openai_success :: proc(t: ^testing.T, e: ^Env, out: agent.Outcome, label: string) {
	testing.expectf(t, out.err.kind == .None, "%s: error %v %s", label, out.err.kind, out.err.message)
	testing.expectf(t, out.result.result_text == "Hello é €", "%s: text %q", label, out.result.result_text)
	testing.expect_value(t, out.result.vendor_session_id, "resp_1")
	testing.expect_value(t, out.result.stop_reason, "end_turn")
	u := out.result.usage
	testing.expect_value(t, u.present, bit_set[agent.Usage_Field]{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output})
	testing.expect_value(t, u.input_tokens, u64(11))
	testing.expect_value(t, u.cached_input_tokens, u64(0))
	testing.expect_value(t, u.total_tokens, u64(17))
	testing.expect_value(t, event_texts(e, .ThinkingDelta), "think")
	testing.expectf(t, event_texts(e, .TextDelta) == "Hello é €", "%s: deltas %q", label, event_texts(e, .TextDelta))
	testing.expect_value(t, e.fake.sends, 1)
}

@(test)
openai_success_delivers_before_eof_for_every_split :: proc(t: ^testing.T) {
	whole := OPENAI_STREAM
	for cut in 0 ..= len(whole) {
		e: Env
		out := run_openai(&e, []string{whole[:cut], whole[cut:]})
		expect_openai_success(t, &e, out, "cut")
		agent.free_outcome(&out, context.allocator)
		env_free(&e)
	}
	// Every byte alone, with chunk storage reused and overwritten after each call.
	chunks := make([]string, len(whole))
	defer delete(chunks)
	for i in 0 ..< len(whole) {
		chunks[i] = whole[i:i + 1]
	}
	e: Env
	out := run_openai(&e, chunks)
	expect_openai_success(t, &e, out, "bytes")
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	e2: Env
	env_init(&e2, .OpenAi, 200, chunks)
	e2.fake.copy_chunks = true
	out = env_run(&e2, env_config(&e2), agent.Turn_Input{prompt = "hi"})
	expect_openai_success(t, &e2, out, "copied")
	agent.free_outcome(&out, context.allocator)
	env_free(&e2)
}

@(test)
text_arrives_before_the_stream_ends :: proc(t: ^testing.T) {
	e: Env
	// No terminal: the delta was still delivered, then the turn fails.
	out := run_openai(&e, []string{"data: " + `{"type":"response.output_text.delta","delta":"early"}` + "\n\n"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, event_texts(&e, .TextDelta), "early")
	agent.free_outcome(&out, context.allocator)
	env_free(&e)
}

@(private = "file")
Failure :: struct {
	name:    string,
	chunks:  []string,
	status:  u16,
	heads:   int,
	end:     Termination,
	wrote:   bool,
	kind:    agent.Error_Kind,
	unknown: bool,
	code:    i64,
}

@(test)
failure_matrix_preserves_status_uncertainty_and_never_retries :: proc(t: ^testing.T) {
	cases := [?]Failure {
		{"429", {}, 429, 1, .Eof, true, .Transport, false, 429},
		{"302", {}, 302, 1, .Eof, true, .Transport, false, 302},
		{"500", {}, 500, 1, .Eof, true, .Transport, false, 500},
		{"201 without evidence", {}, 201, 1, .Eof, true, .Protocol, true, -32012},
		{"duplicate terminal", {DONE, DONE}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"late content", {DONE, DELTA}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"missing terminal", {DELTA}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"empty body", {}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"partial frame", {DELTA, "data: {\"type\""}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"unterminated frame", {DONE_NO_BLANK}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"malformed json", {"data: {nope}\n\n"}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"empty data", {"data:\n\n"}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"bad utf8", {"data: {\"type\":\"response.output_text.delta\",\"delta\":\"\xff\"}\n\n"}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"conflicting status", {"data: " + `{"type":"response.completed","response":{"status":"incomplete"}}` + "\n\n"}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"done marker is not openai", {DELTA, "data: [DONE]\n\n"}, 200, 1, .Eof, true, .Protocol, true, -32012},
		{"provider failure", {"data: " + `{"type":"response.failed","response":{"error":{"message":"SECRET-DETAIL"}}}` + "\n\n"}, 200, 1, .Eof, true, .Transport, true, -32010},
		{"provider error event", {"data: " + `{"type":"error","message":"SECRET-DETAIL"}` + "\n\n"}, 200, 1, .Eof, true, .Transport, true, -32010},
		{"head twice", {DONE}, 200, 2, .Eof, true, .Protocol, true, -32012},
		{"bytes before head", {DONE}, 200, 0, .Eof, true, .Protocol, true, -32012},
		{"transport failure after write", {DELTA}, 200, 1, .Failure, true, .Transport, true, -32010},
		{"transport failure before write", {}, 200, 0, .Failure, false, .Transport, false, -32010},
		{"transport failure after head", {}, 200, 1, .Failure, false, .Transport, true, -32010},
		{"eof without head", {}, 200, 0, .Eof, true, .Protocol, true, -32012},
		{"host reported cancel", {}, 200, 0, .Cancelled, false, .Cancelled, false, 0},
		{"host reported deadline", {DELTA}, 200, 1, .Expired, true, .Transport, true, -32010},
		{"host reported revocation", {}, 200, 0, .Revoked, true, .Transport, true, -32010},
	}
	for c in cases {
		e: Env
		env_init(&e, .OpenAi, c.status, c.chunks)
		e.fake.heads, e.fake.end, e.fake.wrote = c.heads, c.end, c.wrote
		cfg := env_config(&e)
		cfg.retry = agent.Retry_Policy {
			max_attempts     = 5,
			initial_delay_ms = 1,
			max_delay_ms     = 2,
		}
		out := env_run(&e, cfg, agent.Turn_Input{prompt = "hi"})
		testing.expectf(t, out.err.kind == c.kind, "%s: kind %v", c.name, out.err.kind)
		testing.expectf(t, out.err.unknown_outcome == c.unknown, "%s: unknown %v", c.name, out.err.unknown_outcome)
		testing.expectf(t, out.err.code == c.code, "%s: code %d", c.name, out.err.code)
		testing.expectf(t, !out.err.retryable, "%s: retryable", c.name)
		testing.expectf(t, e.fake.sends == 1, "%s: sends %d", c.name, e.fake.sends)
		testing.expectf(t, out.attempts == 1, "%s: attempts %d", c.name, out.attempts)
		testing.expectf(t, !strings.contains(out.err.message, "SECRET-DETAIL"), "%s: leaked provider text", c.name)
		testing.expectf(t, out.result.result_text == "", "%s: no result on failure", c.name)
		agent.free_outcome(&out, context.allocator)
		env_free(&e)
	}
}

@(test)
host_signals_stop_delivery_and_report_uncertainty :: proc(t: ^testing.T) {
	// Sink refusal after the first event.
	e: Env
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.stop_after = 1
	out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect(t, out.err.unknown_outcome)
	testing.expect_value(t, len(e.events), 1)
	testing.expect_value(t, e.fake.sends, 1)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	// Caller cancellation requested after the first event.
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.cancel_at = 1
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect(t, out.err.unknown_outcome)
	testing.expect(t, len(e.events) <= 2)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	// Deadline reached mid-stream, equality included.
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.expire_at = 1
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, out.err.message, "deadline expired")
	testing.expect(t, out.err.unknown_outcome)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	// Revoked mid-stream.
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.revoke_at = 1
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.message, "endpoint authorization revoked")
	testing.expect(t, out.err.unknown_outcome)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	// A stop reported at EOF, after the terminal evidence, never succeeds.
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.fake.end = .Revoked
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect(t, out.err.kind != .None)
	testing.expect_value(t, out.result.result_text, "")
	agent.free_outcome(&out, context.allocator)
	env_free(&e)
}

@(test)
rejected_admission_never_reaches_the_transport :: proc(t: ^testing.T) {
	// Each variant breaks exactly one admission rule.
	for variant in 0 ..< 18 {
		e: Env
		env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
		cfg := env_config(&e)
		input := agent.Turn_Input {
			prompt = "hi",
		}
		want := agent.Error_Kind.InvalidParams
		switch variant {
		case 0:
			e.opts.vendor = .Anthropic // differs from the configured vendor
		case 1:
			e.opts.grant.base = "http://api.openai.com/v1"
		case 2:
			e.opts.grant.base = "https://user:pw@api.openai.com/v1"
		case 3:
			e.opts.grant.base = "https://10.0.0.1/v1"
		case 4:
			e.opts.grant.provider = "anthropic"
		case 5:
			e.opts.grant.class = .Loopback
		case 6:
			e.opts.transport.send = nil
		case 7:
			e.opts.deadline_ms = 0
		case 8:
			cfg.base_url = "https://other.example.com/v1"
		case 9:
			cfg.api_key_env = "OPENAI_API_KEY"
		case 10:
			cfg.env = []agent.Env_Entry{{"OPENAI_API_KEY", "sk-secret"}}
		case 11:
			cfg.model = "  "
		case 12:
			input.output_schema_json = "{}"
			want = .UnsupportedCapability
		case 13:
			input.images = []agent.Image_Input{{mime_type = "image/png", local_path = "/tmp/x.png"}}
		case 14:
			input.images = []agent.Image_Input{{mime_type = "text/html", data_base64 = "QUJD"}}
		case 15:
			cfg.effort = .High
			want = .UnsupportedCapability
		case 16:
			cfg.provider_name = "someone-else"
		case 17:
			cfg.session_reuse = true
			want = .UnsupportedCapability
		}
		out := env_run(&e, cfg, input)
		testing.expectf(t, out.err.kind == want, "variant %d: kind %v", variant, out.err.kind)
		testing.expectf(t, e.fake.sends == 0, "variant %d: sends %d", variant, e.fake.sends)
		testing.expectf(t, !strings.contains(out.err.message, "sk-secret"), "variant %d: leaked", variant)
		agent.free_outcome(&out, context.allocator)
		env_free(&e)
	}
	// A pending stop at dispatch time: revoked, expired (equality) and cancelled.
	e: Env
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.revoked = true
	out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.message, "endpoint authorization revoked")
	testing.expect(t, !out.err.unknown_outcome)
	testing.expect_value(t, e.fake.sends, 0)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.now = e.opts.deadline_ms
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.message, "deadline expired")
	testing.expect(t, !out.err.unknown_outcome)
	testing.expect_value(t, e.fake.sends, 0)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)

	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	e.cancelled = true
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, e.fake.sends, 0)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)
}

@(test)
one_session_serves_one_turn_and_closes_once :: proc(t: ^testing.T) {
	e: Env
	env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	d := driver(&e.opts)
	sink := agent.Event_Sink {
		ctx  = &e,
		emit = env_emit,
	}
	h, oerr := d.open(d.ctx, env_config(&e), agent.Cancel{}, scratch)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	_, perr := d.prompt(h, agent.Turn_Input{prompt = "hi"}, 1, sink, agent.Cancel{}, scratch)
	testing.expect_value(t, perr.kind, agent.Error_Kind.None)
	_, again := d.prompt(h, agent.Turn_Input{prompt = "hi"}, 2, sink, agent.Cancel{}, scratch)
	testing.expect_value(t, again.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, e.fake.sends, 1)
	testing.expect_value(t, d.close(h, scratch).kind, agent.Error_Kind.None)
	testing.expect_value(t, d.close(h, scratch).kind, agent.Error_Kind.Internal)
	env_free(&e)
}

@(test)
bounds_are_enforced_at_and_beyond_the_limit :: proc(t: ^testing.T) {
	// The longest line is the terminal, so its length is the tight line limit.
	done_line := len(DONE) - 2
	for cap_delta in 0 ..= 1 {
		e: Env
		env_init(&e, .OpenAi, 200, []string{DELTA, DONE})
		e.opts.limits.line_bytes = u64(done_line - cap_delta)
		out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
		want := agent.Error_Kind.None if cap_delta == 0 else agent.Error_Kind.Protocol
		testing.expectf(t, out.err.kind == want, "line limit minus %d: %v", cap_delta, out.err.kind)
		agent.free_outcome(&out, context.allocator)
		env_free(&e)
	}
	Bound :: struct {
		name:   string,
		chunks: []string,
		set:    proc(l: ^Limits, n: u64),
		fits:   u64,
		kind:   agent.Error_Kind,
	}
	// Output text, dispatched events and cumulative response bytes. The first row
	// fits its limit exactly, the second exceeds it by one.
	total := u64(len(DELTA) + len(DONE))
	rows := [?]Bound {
		{"output at limit", {DELTA, DONE}, proc(l: ^Limits, n: u64) {l.output_bytes = n}, 1, .None},
		{"output beyond limit", {DELTA, DELTA, DONE}, proc(l: ^Limits, n: u64) {l.output_bytes = n}, 1, .Protocol},
		{"events at limit", {DELTA, DONE}, proc(l: ^Limits, n: u64) {l.events = n}, 2, .None},
		{"events beyond limit", {DELTA, DELTA, DONE}, proc(l: ^Limits, n: u64) {l.events = n}, 2, .Protocol},
		{"response at limit", {DELTA, DONE}, proc(l: ^Limits, n: u64) {l.response_bytes = n}, total, .None},
		{"response beyond limit", {DELTA, DONE}, proc(l: ^Limits, n: u64) {l.response_bytes = n}, total - 1, .Protocol},
	}
	for row in rows {
		e: Env
		env_init(&e, .OpenAi, 200, row.chunks)
		row.set(&e.opts.limits, row.fits)
		out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
		testing.expectf(t, out.err.kind == row.kind, "%s: %v", row.name, out.err.kind)
		agent.free_outcome(&out, context.allocator)
		env_free(&e)
	}
	// An encoded request over its limit is refused before any send.
	e: Env
	env_init(&e, .OpenAi, 200, []string{DELTA, DONE})
	e.opts.limits.request_bytes = 16
	out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.InvalidParams)
	testing.expect_value(t, e.fake.sends, 0)
	agent.free_outcome(&out, context.allocator)
	env_free(&e)
}

@(test)
allocation_failure_is_reported_without_partial_success_or_leaks :: proc(t: ^testing.T) {
	succeeded := false
	for limit in 0 ..< 4000 {
		fa := Fail_Alloc {
			backing   = context.allocator,
			fail_from = limit,
		}
		a := mem.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		e: Env
		env_init(&e, .OpenAi, 200, []string{OPENAI_STREAM})
		out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"}, a)
		if out.err.kind == .None {
			testing.expect_value(t, out.result.result_text, "Hello é €")
			succeeded = true
		} else {
			testing.expect_value(t, out.result.result_text, "")
			testing.expect(t, e.fake.sends <= 1)
		}
		agent.free_outcome(&out, a)
		env_free(&e)
		if succeeded && fa.count <= limit {
			break
		}
	}
	testing.expect(t, succeeded)
}
