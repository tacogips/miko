package httpturn

// SSE framing, endpoint admission, usage merging and JSON writing vectors.

import "core:strings"
import "core:testing"
import "../agent"
import "../wire"

// --- SSE -----------------------------------------------------------------------------------

@(private = "file")
Collected :: struct {
	events:    [dynamic]string,
	refuse_at: int,
}

@(private = "file")
collect :: proc(ctx: rawptr, data: string) -> bool {
	c := (^Collected)(ctx)
	append(&c.events, strings.clone(data))
	return !(c.refuse_at > 0 && len(c.events) >= c.refuse_at)
}

@(private = "file")
collected_free :: proc(c: ^Collected) {
	for e in c.events {
		delete(e)
	}
	delete(c.events)
	// The collector is reused by later phases, so no freed slice may remain.
	c^ = {}
}

@(private = "file")
SSE_INPUT :: "data: {\"a\":\"é€𝄞\"}\r\n\r\n: keepalive\n\nevent: x\nid: 7\ndata: l1\ndata: l2\n\ndata:no-space\n\n"

@(private = "file")
check_events :: proc(t: ^testing.T, c: ^Collected, label: string) {
	testing.expectf(t, len(c.events) == 3, "%s: %d events", label, len(c.events))
	if len(c.events) == 3 {
		testing.expectf(t, c.events[0] == "{\"a\":\"é€𝄞\"}", "%s: first %q", label, c.events[0])
		testing.expectf(t, c.events[1] == "l1\nl2", "%s: second %q", label, c.events[1])
		testing.expectf(t, c.events[2] == "no-space", "%s: third %q", label, c.events[2])
	}
}

@(test)
sse_frames_are_independent_of_chunk_boundaries :: proc(t: ^testing.T) {
	text := SSE_INPUT
	input := transmute([]u8)text
	for cut in 0 ..= len(input) {
		p: Sse
		sse_init(&p, context.allocator, LINE_LIMIT, RESPONSE_LIMIT, EVENT_LIMIT)
		c: Collected
		a := sse_feed(&p, input[:cut], &c, collect)
		b := sse_feed(&p, input[cut:], &c, collect)
		testing.expect_value(t, a, Sse_Status.Ok)
		testing.expect_value(t, b, Sse_Status.Ok)
		testing.expect(t, sse_finish(&p))
		check_events(t, &c, "cut")
		collected_free(&c)
		delete(p.line)
		delete(p.data)
	}
	p: Sse
	sse_init(&p, context.allocator, LINE_LIMIT, RESPONSE_LIMIT, EVENT_LIMIT)
	c: Collected
	for i in 0 ..< len(input) {
		testing.expect_value(t, sse_feed(&p, input[i:i + 1], &c, collect), Sse_Status.Ok)
	}
	check_events(t, &c, "bytes")
	collected_free(&c)
	delete(p.line)
	delete(p.data)
}

@(private = "file")
feed_string :: proc(p: ^Sse, c: ^Collected, s: string) -> Sse_Status {
	return sse_feed(p, transmute([]u8)s, c, collect)
}

@(test)
sse_enforces_every_bound_at_and_beyond_the_limit :: proc(t: ^testing.T) {
	// A line of exactly the cap passes, one more byte fails.
	p: Sse
	c: Collected
	sse_init(&p, context.allocator, 8, 1024, 10)
	testing.expect_value(t, feed_string(&p, &c, "data: 12\n"), Sse_Status.Ok)
	testing.expect_value(t, feed_string(&p, &c, "data: 123\n"), Sse_Status.Overflow)
	delete(p.line)
	delete(p.data)
	collected_free(&c)

	// The joined frame is capped as well.
	sse_init(&p, context.allocator, 12, 1024, 10)
	testing.expect_value(t, feed_string(&p, &c, "data: aaaaa\ndata: bbbbb\n"), Sse_Status.Ok)
	testing.expect_value(t, feed_string(&p, &c, "data: ccc\n"), Sse_Status.Overflow)
	delete(p.line)
	delete(p.data)
	collected_free(&c)

	// The event count.
	sse_init(&p, context.allocator, 64, 1024, 2)
	testing.expect_value(t, feed_string(&p, &c, "data: 1\n\ndata: 2\n\n"), Sse_Status.Ok)
	testing.expect_value(t, feed_string(&p, &c, "data: 3\n\n"), Sse_Status.Overflow)
	delete(p.line)
	delete(p.data)
	collected_free(&c)

	// Cumulative bytes, delimiters included.
	sse_init(&p, context.allocator, 64, 9, 10)
	testing.expect_value(t, feed_string(&p, &c, "data: 1\n\n"), Sse_Status.Ok)
	testing.expect_value(t, feed_string(&p, &c, "x"), Sse_Status.Overflow)
	delete(p.line)
	delete(p.data)
	collected_free(&c)
}

@(test)
sse_rejects_bad_utf8_unfinished_frames_and_refusals :: proc(t: ^testing.T) {
	p: Sse
	c: Collected
	sse_init(&p, context.allocator, 64, 1024, 10)
	testing.expect_value(t, feed_string(&p, &c, "data: \xff\n"), Sse_Status.Malformed)
	delete(p.line)
	delete(p.data)
	collected_free(&c)

	sse_init(&p, context.allocator, 64, 1024, 10)
	testing.expect_value(t, feed_string(&p, &c, "data: x\n"), Sse_Status.Ok)
	testing.expect(t, !sse_finish(&p)) // undispatched frame
	testing.expect_value(t, feed_string(&p, &c, "\n"), Sse_Status.Ok)
	testing.expect(t, sse_finish(&p))
	testing.expect_value(t, feed_string(&p, &c, "data: y"), Sse_Status.Ok)
	testing.expect(t, !sse_finish(&p)) // partial line
	delete(p.line)
	delete(p.data)
	collected_free(&c)

	sse_init(&p, context.allocator, 64, 1024, 10)
	c.refuse_at = 1
	testing.expect_value(t, feed_string(&p, &c, "data: x\n\n"), Sse_Status.Stop)
	delete(p.line)
	delete(p.data)
	collected_free(&c)
}

// --- endpoints -----------------------------------------------------------------------------

@(test)
endpoint_policy_admits_only_public_https_and_explicit_loopback :: proc(t: ^testing.T) {
	public := [?]string {
		"https://api.openai.com/v1",
		"https://api.anthropic.com/v1",
		"https://generativelanguage.googleapis.com/v1beta",
		"https://openrouter.ai/api/v1",
		"https://api.cursor.com/v0",
		"https://models.example.com:8443/v1",
		"https://8.8.8.8/v1",
	}
	loopback := [?]string{"http://localhost:11434/v1", "http://127.0.0.1:8080", "http://127.9.9.9", "http://[::1]:8080/v1", "https://localhost/v1", "http://svc.localhost/v1"}
	never := [?]string {
		"http://api.openai.com/v1",
		"http://example.com",
		"http://10.0.0.1/v1",
		"http://192.168.1.2/v1",
		"http://169.254.169.254/latest",
		"https://10.0.0.1/v1",
		"https://172.16.0.1/v1",
		"https://192.168.1.2/v1",
		"https://169.254.169.254/latest",
		"https://100.64.0.1/v1",
		"https://[fd00::1]/v1",
		"https://[::ffff:127.0.0.1]/v1",
		"https://user:secret@api.openai.com/v1",
		"https://@api.openai.com/v1",
		"http://user@127.0.0.1/v1",
		"ftp://api.openai.com",
		"https://api.openai.com/v1?key=secret",
		"https://api.openai.com/v1#frag",
		"not a url",
		"",
		"https://",
		"https://api.openai.com/../v1",
		"https://api.openai.com/./v1",
		"https://api.openai.com//v1",
		"https://api.openai.com/v1/",
		"https://api.openai.com/%2e%2e/v1",
		"https://api.openai.com\\v1",
		"HTTPS://api.openai.com/v1",
		"https://API.openai.com/v1",
		"https://api.openai.com:0/v1",
		"https://api.openai.com:99999/v1",
		"https://api.openai.com:08/v1",
		"https://127.1/v1",
		"https://01.2.3.4/v1",
		"https://-a.example.com/v1",
		"https://a..example.com/v1",
		"https://api.openai.com./v1",
	}
	for base in public {
		testing.expectf(t, classify_base(base) == .Public, "public %s", base)
	}
	for base in loopback {
		testing.expectf(t, classify_base(base) == .Loopback, "loopback %s", base)
	}
	for base in never {
		testing.expectf(t, classify_base(base) == .None, "never %q", base)
	}
}

@(test)
grant_must_match_vendor_provider_and_class :: proc(t: ^testing.T) {
	revoked := proc(ctx: rawptr) -> bool {return false}
	g := Grant {
		vendor   = .OpenAi,
		provider = "openai",
		base     = "https://api.openai.com/v1",
		class    = .Public,
		revoked  = revoked,
	}
	testing.expect(t, grant_valid(g, .OpenAi, .Turn))
	testing.expect(t, !grant_valid(g, .Anthropic, .Turn))
	bad := g
	bad.provider = "anthropic"
	testing.expect(t, !grant_valid(bad, .OpenAi, .Turn))
	bad = g
	bad.class = .Loopback
	testing.expect(t, !grant_valid(bad, .OpenAi, .Turn))
	bad.class = .None
	testing.expect(t, !grant_valid(bad, .OpenAi, .Turn))
	bad = g
	bad.revoked = nil
	testing.expect(t, !grant_valid(bad, .OpenAi, .Turn))
	bad = g
	bad.base = "https://user@api.openai.com/v1"
	testing.expect(t, !grant_valid(bad, .OpenAi, .Turn))
	testing.expect(t, !grant_valid(g, .OpenAi, .Decisions)) // decisions are OpenRouter only
	for cli in ([?]agent.Vendor{.ClaudeCode, .Codex, .PiRpc}) {
		cg := g
		cg.vendor, cg.provider = cli, agent.vendor_info(cli).id
		testing.expect(t, !grant_valid(cg, cli, .Turn))
	}
	testing.expect(t, base_matches("", g.base))
	testing.expect(t, base_matches(g.base, g.base))
	testing.expect(t, !base_matches("https://api.openai.com/v1/", g.base))
	testing.expect(t, !base_matches("https://other.example.com/v1", g.base))
}

// --- usage ---------------------------------------------------------------------------------

@(private = "file")
merge_all :: proc(t: ^testing.T, vendor: agent.Vendor, frames: ..string) -> (u: agent.Usage, ok: bool) {
	ok = true
	for f in frames {
		v, fail := wire.json_parse(f, context.temp_allocator)
		testing.expectf(t, fail == .None, "fixture parses: %s", f)
		if !merge_usage(vendor, v, &u) {
			ok = false
		}
	}
	return
}

@(private = "file")
expect_usage :: proc(t: ^testing.T, u: agent.Usage, input, cached, output, reasoning: u64) {
	testing.expect_value(t, u.present - {.Cost_USD}, bit_set[agent.Usage_Field]{.Input, .Cached_Input, .Output, .Reasoning_Output})
	testing.expect_value(t, u.input_tokens, input)
	testing.expect_value(t, u.cached_input_tokens, cached)
	testing.expect_value(t, u.output_tokens, output)
	testing.expect_value(t, u.reasoning_output_tokens, reasoning)
}

@(test)
usage_merges_by_presence_and_never_infers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	u, ok := merge_all(
		t,
		.Anthropic,
		`{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":5,"output_tokens":1}`,
		`{"input_tokens":10,"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}}`,
	)
	testing.expect(t, ok)
	expect_usage(t, u, 35, 20, 7, 3)
	testing.expect(t, .Total not_in u.present && .Cost_USD not_in u.present)

	u, ok = merge_all(
		t,
		.Gemini,
		`{"promptTokenCount":30,"cachedContentTokenCount":8,"candidatesTokenCount":5,"thoughtsTokenCount":4}`,
		`{"candidatesTokenCount":6}`,
	)
	testing.expect(t, ok)
	expect_usage(t, u, 30, 8, 10, 4)

	u, ok = merge_all(
		t,
		.OpenRouter,
		`{"prompt_tokens":12,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":2},"completion_tokens_details":{"reasoning_tokens":4},"cost":0.25}`,
	)
	testing.expect(t, ok)
	expect_usage(t, u, 12, 2, 9, 4)
	testing.expect(t, .Cost_USD in u.present && u.cost_usd == 0.25 && .Total not_in u.present)

	u, ok = merge_all(
		t,
		.OpenAi,
		`{"input_tokens":11,"output_tokens":6,"input_tokens_details":{"cached_tokens":3},"output_tokens_details":{"reasoning_tokens":2}}`,
	)
	testing.expect(t, ok)
	expect_usage(t, u, 11, 3, 6, 2)

	// Explicit zero stays present, absent stays unknown, reported totals are kept.
	u, ok = merge_all(t, .OpenAi, `{"input_tokens":0,"output_tokens":0}`)
	testing.expect(t, ok)
	testing.expect_value(t, u.present, bit_set[agent.Usage_Field]{.Input, .Output})
	u, ok = merge_all(t, .OpenAi, `{"input_tokens":7,"output_tokens":3,"total_tokens":42}`)
	testing.expect(t, ok && .Total in u.present && u.total_tokens == 42)
	u, ok = merge_all(t, .Gemini, `{"promptTokenCount":7,"candidatesTokenCount":3,"totalTokenCount":42}`)
	testing.expect(t, ok && u.total_tokens == 42)
	u, ok = merge_all(t, .OpenRouter, `{"prompt_tokens":1,"completion_tokens":2,"cost":0}`)
	testing.expect(t, ok && .Cost_USD in u.present && u.cost_usd == 0)

	// A later frame never erases an earlier value, and counts saturate.
	u, ok = merge_all(t, .OpenAi, `{"input_tokens":9,"output_tokens":4}`, `{"output_tokens":5}`)
	testing.expect(t, ok && u.input_tokens == 9 && u.output_tokens == 5)
	u, ok = merge_all(t, .Anthropic, `{"input_tokens":18446744073709551615,"cache_read_input_tokens":5}`)
	testing.expect(t, ok && u.input_tokens == max(u64))

	// Unusable present values are rejected.
	for bad in ([?]string{`{"input_tokens":-1}`, `{"input_tokens":1.5}`, `{"output_tokens":"3"}`}) {
		_, ok = merge_all(t, .OpenAi, bad)
		testing.expectf(t, !ok, "rejects %s", bad)
	}
	for bad in ([?]string{`{"cost":-0.5}`, `{"prompt_tokens":"x"}`, `{"cost":"1"}`}) {
		_, ok = merge_all(t, .OpenRouter, bad)
		testing.expectf(t, !ok, "rejects %s", bad)
	}
}

// --- JSON writer ---------------------------------------------------------------------------

@(test)
json_writer_escapes_and_sorts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	o: Out
	out_init(&o, context.temp_allocator, 1024)
	out_str(&o, "q\" b\\ n\n r\r t\t \x01 \x1f é€𝄞  ")
	testing.expect(t, out_ok(&o))
	testing.expect_value(t, string(out_bytes(&o)), "\"q\\\" b\\\\ n\\n r\\r t\\t \\u0001 \\u001f é€𝄞  \"")

	o2: Out
	out_init(&o2, context.temp_allocator, 1024)
	ok := out_json_text(&o2, `{"z":1,"a":{"y":[true,null,{"b":2,"a":1}],"b":"x"},"m":1.50}`, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, string(out_bytes(&o2)), `{"a":{"b":"x","y":[true,null,{"a":1,"b":2}]},"m":1.50,"z":1}`)

	// Invalid UTF-8, an over-cap value and duplicate keys are rejected.
	o3: Out
	out_init(&o3, context.temp_allocator, 1024)
	out_str(&o3, "bad \xff")
	testing.expect(t, o3.bad && !out_ok(&o3))
	o4: Out
	out_init(&o4, context.temp_allocator, 4)
	out_str(&o4, "abc")
	testing.expect(t, o4.big)
	o5: Out
	out_init(&o5, context.temp_allocator, 1024)
	testing.expect(t, !out_json_text(&o5, `{"a":1,"a":2}`, context.temp_allocator))
}

@(test)
base64_check_accepts_only_padded_standard_alphabet :: proc(t: ^testing.T) {
	for good in ([?]string{"QUJD", "QUI=", "QQ==", "AAAA////"}) {
		testing.expectf(t, base64_valid(good), "valid %s", good)
	}
	for bad in ([?]string{"", "QUJ", "QU=D", "Q===", "QUJD=", "QU-D", "QU D", "=QUJ"}) {
		testing.expectf(t, !base64_valid(bad), "invalid %q", bad)
	}
}
