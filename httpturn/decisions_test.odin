package httpturn

// Structural decisions through decide with a scripted synthetic transport.

import "core:strings"
import "core:testing"
import "../agent"

@(private = "file")
Fixture :: struct {
	choices: [2]Criterion,
	scores:  [2]string,
	qs:      [4]Question,
	assets:  [1]Asset,
}

// Questions are deliberately unsorted so the request must be sorted for them.
@(private = "file")
fixture_init :: proc(f: ^Fixture) {
	f.choices = {{"b", `"B"`}, {"a", `"A"`}}
	f.scores = {`"lo"`, `"hi"`}
	f.qs = {
		{key = "q3", kind = .Score, scores = f.scores[:]},
		{key = "q1", kind = .Noul, instructions = `"is it red?"`},
		{key = "q4", kind = .Box, instructions = `"find it"`},
		{key = "q2", kind = .Choice, choices = f.choices[:]},
	}
}

@(private = "file")
request_of :: proc(f: ^Fixture) -> Decisions_Request {
	return Decisions_Request{model = "typesafe/jev-v1", state = `"a text"`, questions = f.qs[:]}
}

@(private = "file")
RESP :: `{"id":"d1","model":"typesafe/jev-v1-2025-01-02","answers":{` +
	`"q1":{"type":"noul","noul":0.75,"confidence":0.5},` +
	`"q2":{"type":"choice","choice":"a","probabilities":{"a":0.6,"b":0.4}},` +
	`"q3":{"type":"score","score":1,"legend":{"0":"lo"}},` +
	`"q4":{"type":"box","box":{"top":0.1,"bottom":0.5,"left":0.2,"right":0.6}}` +
	`},"usage":{"input_tokens":5,"output_tokens":2,"cost":0.01,"is_byok":false},"provider":"p",` +
	`"annotations":[{"type":"url_citation","url_citation":{"url":"https://example.com/x","title":"T"}}]}`

@(private = "file")
dec_env :: proc(e: ^Env, status: u16, response: string) {
	env_init_halves(e, .OpenRouter, status, response)
	e.opts.operation = .Decisions
	e.opts.grant.base = "https://openrouter.ai/api"
}

@(private = "file")
decide_with :: proc(e: ^Env, req: Decisions_Request, response: string, status: u16 = 200) -> (Decision, Decisions_Error) {
	dec_env(e, status, response)
	return decide(&e.opts, req, agent.Cancel{ctx = e, requested = env_requested}, context.allocator)
}

@(private = "file")
mutate :: proc(old, new: string) -> string {
	out, _ := strings.replace(RESP, old, new, 1, context.temp_allocator)
	return out
}

@(test)
decisions_success_sorts_the_request_and_owns_the_decision :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	e: Env
	d, err := decide_with(&e, request_of(&f), RESP)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
	testing.expect_value(t, e.fake.sends, 1)
	testing.expect_value(t, e.fake.target, "https://openrouter.ai/api/alpha/decisions")
	testing.expect_value(t, e.fake.provider, "openrouter")
	want := `{"model":"typesafe/jev-v1","questions":{"q1":{"instructions":"is it red?","type":"noul"},"q2":{"criteria":{"a":"A","b":"B"},"type":"choice"},"q3":{"criteria":["lo","hi"],"type":"score"},"q4":{"instructions":"find it","type":"box"}},"state":"a text"}`
	testing.expect_value(t, e.fake.body, want)
	testing.expect_value(t, d.id, "d1")
	testing.expect_value(t, d.model, "typesafe/jev-v1-2025-01-02")
	testing.expect_value(t, len(d.answers), 4)
	if len(d.answers) == 4 {
		a := d.answers
		testing.expect_value(t, a[0].key, "q1")
		testing.expect_value(t, a[0].kind, Answer_Kind.Noul)
		testing.expect(t, a[0].value == 0.75 && a[0].has_confidence && a[0].confidence == 0.5)
		testing.expect_value(t, a[1].choice, "a")
		testing.expect(t, a[1].has_probabilities && len(a[1].probabilities) == 2 && !a[1].has_confidence)
		testing.expect(t, a[2].kind == .Score && a[2].value == 1 && a[2].has_legend && len(a[2].legend) == 1)
		testing.expect_value(t, a[2].legend[0].json, `"lo"`)
		testing.expect(t, a[3].kind == .Box && a[3].top == 0.1 && a[3].bottom == 0.5 && a[3].left == 0.2 && a[3].right == 0.6)
	}
	testing.expect(t, d.usage.input_tokens == 5 && d.usage.output_tokens == 2 && d.usage.has_cost && d.usage.cost == 0.01)
	testing.expect_value(t, d.usage.is_byok, Tri.False)
	testing.expect_value(t, d.provider, "p")
	testing.expect(t, len(d.annotations) == 1 && d.annotations[0].title == "T" && !d.annotations[0].has_content)
	free_decision(&d, context.allocator)
	env_free(&e)
}

@(test)
decisions_reject_invalid_requests_before_any_send :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		edit: proc(r: ^Decisions_Request, f: ^Fixture),
		want: Request_Violation,
	}
	cases := [?]Case {
		{"box needs jev", proc(r: ^Decisions_Request, f: ^Fixture) {r.model = "openai/gpt-x"}, .UnsupportedQuestion},
		{"blank model", proc(r: ^Decisions_Request, f: ^Fixture) {r.model = "  "}, .MissingRequired},
		{"invalid utf8 model", proc(r: ^Decisions_Request, f: ^Fixture) {r.model = "m\xff"}, .InvalidConfig},
		{"no questions", proc(r: ^Decisions_Request, f: ^Fixture) {r.questions = nil}, .MissingRequired},
		{"blank state", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `"  "`}, .MissingRequired},
		{"empty object state", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `{}`}, .MissingRequired},
		{"number state", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `5`}, .InvalidState},
		{"malformed state", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `{`}, .InvalidState},
		{"duplicate question keys", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[0].key = "q1"}, .InvalidKey},
		{"bad key characters", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[0].key = "a b"}, .InvalidKey},
		{"empty key", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[0].key = ""}, .InvalidKey},
		{"bare noul", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[1].instructions = ""}, .InvalidQuestion},
		{"half noul criteria", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[1].yes = `"y"`}, .InvalidQuestion},
		{"one choice", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[3].choices = f.choices[:1]}, .InvalidQuestion},
		{"duplicate choices", proc(r: ^Decisions_Request, f: ^Fixture) {f.choices[0].key = "a"}, .InvalidQuestion},
		{"empty scores", proc(r: ^Decisions_Request, f: ^Fixture) {f.qs[0].scores = nil}, .InvalidQuestion},
		{"blank score", proc(r: ^Decisions_Request, f: ^Fixture) {f.scores[0] = `" "`}, .InvalidQuestion},
		{"unreferenced asset", proc(r: ^Decisions_Request, f: ^Fixture) {f.assets = {{"img", "png", "QUJD"}}; r.assets = f.assets[:]}, .InvalidAsset},
		{"bad asset format", proc(r: ^Decisions_Request, f: ^Fixture) {f.assets = {{"img", "gif", "QUJD"}}; r.state, r.assets = `"img"`, f.assets[:]}, .InvalidAsset},
		{"bad asset data", proc(r: ^Decisions_Request, f: ^Fixture) {f.assets = {{"img", "png", "QU"}}; r.state, r.assets = `"img"`, f.assets[:]}, .InvalidAsset},
		{"perplexity image", proc(r: ^Decisions_Request, f: ^Fixture) {r.model, f.qs[1].instructions = "perplexity/sonar", `{"type":"image_url"}`}, .InvalidReference},
		{"array image without url", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `[{"type":"image_url","image_url":{"other":1}}]`}, .InvalidState},
		{"array image null url", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `[{"type":"image_url","image_url":{"url":null}}]`}, .InvalidState},
		{"array image not an object", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `[{"type":"image_url","image_url":[1]}]`}, .InvalidState},
		{"array image missing", proc(r: ^Decisions_Request, f: ^Fixture) {r.state = `[{"type":"image_url","other":1}]`}, .InvalidState},
		{"perplexity array image", proc(r: ^Decisions_Request, f: ^Fixture) {r.model, r.state = "perplexity/sonar", `[{"type":"image_url","image_url":{"url":"https://example.com/a.png"}}]`}, .InvalidReference},
		{"bad provider json", proc(r: ^Decisions_Request, f: ^Fixture) {r.provider = `{`}, .InvalidConfig},
	}
	for c in cases {
		g: Fixture
		fixture_init(&g)
		r := request_of(&g)
		c.edit(&r, &g)
		e: Env
		d, err := decide_with(&e, r, RESP)
		testing.expectf(t, err.kind == .InvalidRequest && err.request == c.want, "%s: %v %v", c.name, err.kind, err.request)
		testing.expectf(t, e.fake.sends == 0, "%s: sends %d", c.name, e.fake.sends)
		free_decision(&d, context.allocator)
		env_free(&e)
	}
}

@(test)
decisions_enforce_key_depth_and_text_limits_at_the_boundary :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Keys of 64 characters pass, 65 fail.
	for n in ([?]int{64, 65}) {
		f: Fixture
		fixture_init(&f)
		f.qs[0].key = strings.repeat("k", n, context.temp_allocator)
		e: Env
		d, err := decide_with(&e, request_of(&f), RESP)
		if n == 64 {
			// The request is valid, so it is sent and the answer set differs.
			testing.expect_value(t, e.fake.sends, 1)
		} else {
			testing.expect_value(t, err.request, Request_Violation.InvalidKey)
			testing.expect_value(t, e.fake.sends, 0)
		}
		free_decision(&d, context.allocator)
		env_free(&e)
	}
	// Session and user identifiers of 256 characters pass, 257 fail.
	for n in ([?]int{256, 257}) {
		f: Fixture
		fixture_init(&f)
		req := request_of(&f)
		req.session_id = strings.repeat("s", n, context.temp_allocator)
		e: Env
		d, err := decide_with(&e, req, RESP)
		if n == 256 {
			testing.expect_value(t, e.fake.sends, 1)
		} else {
			testing.expect_value(t, err.request, Request_Violation.InvalidConfig)
			testing.expect_value(t, e.fake.sends, 0)
		}
		free_decision(&d, context.allocator)
		env_free(&e)
	}
	// Nested JSON of depth 64 passes, 65 fails.
	for n in ([?]int{63, 64, 65}) {
		f: Fixture
		fixture_init(&f)
		f.qs[1].instructions = strings.concatenate(
			{strings.repeat("[", n, context.temp_allocator), "1", strings.repeat("]", n, context.temp_allocator)},
			context.temp_allocator,
		)
		e: Env
		d, err := decide_with(&e, request_of(&f), RESP)
		if n < 65 {
			testing.expect_value(t, e.fake.sends, 1)
		} else {
			testing.expect_value(t, err.request, Request_Violation.Depth)
			testing.expect_value(t, e.fake.sends, 0)
		}
		free_decision(&d, context.allocator)
		env_free(&e)
	}
	// The provider object is bounded at 1 MiB.
	for n in ([?]int{DECISION_PROVIDER_LIMIT, DECISION_PROVIDER_LIMIT + 1}) {
		f: Fixture
		fixture_init(&f)
		req := request_of(&f)
		req.provider = strings.concatenate({`{"a":"`, strings.repeat("p", n - len(`{"a":""}`), context.temp_allocator), `"}`}, context.temp_allocator)
		e: Env
		d, err := decide_with(&e, req, RESP)
		if n == DECISION_PROVIDER_LIMIT {
			testing.expect_value(t, e.fake.sends, 1)
		} else {
			testing.expect_value(t, err.request, Request_Violation.TooLarge)
			testing.expect_value(t, e.fake.sends, 0)
		}
		free_decision(&d, context.allocator)
		env_free(&e)
	}
}

@(test)
decisions_accept_referenced_assets_and_embedded_values :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	f.qs[1].instructions = `{"z":1,"a":["img"]}`
	req := request_of(&f)
	req.state = `[{"type":"image_url","image_url":{"url":"img"}},"words"]`
	req.assets = []Asset{{"img", "jpeg", "QUJD"}}
	req.provider = `{"order":["x"],"allow_fallbacks":false}`
	req.trace = `{"b":1,"a":2}`
	req.session_id, req.user = "s1", "u1"
	e: Env
	d, err := decide_with(&e, req, RESP)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
	want := `{"assets":{"img":{"data_base64":"QUJD","format":"jpeg"}},"model":"typesafe/jev-v1","provider":{"allow_fallbacks":false,"order":["x"]},"questions":{"q1":{"instructions":{"a":["img"],"z":1},"type":"noul"},"q2":{"criteria":{"a":"A","b":"B"},"type":"choice"},"q3":{"criteria":["lo","hi"],"type":"score"},"q4":{"instructions":"find it","type":"box"}},"session_id":"s1","state":[{"image_url":{"url":"img"},"type":"image_url"},"words"],"trace":{"a":2,"b":1},"user":"u1"}`
	testing.expect_value(t, e.fake.body, want)
	free_decision(&d, context.allocator)
	env_free(&e)
}

@(test)
decisions_reject_invalid_responses_and_keep_status :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	resp := RESP
	Case :: struct {
		name:   string,
		body:   string,
		answer: Answer_Violation,
	}
	cases := [?]Case {
		{"model mismatch", mutate(`"typesafe/jev-v1-2025-01-02"`, `"other/model"`), .Model},
		{"missing answer", mutate(`,"q4":{"type":"box","box":{"top":0.1,"bottom":0.5,"left":0.2,"right":0.6}}`, ``), .Keys},
		{"renamed answer", mutate(`"q4":`, `"q9":`), .Keys},
		{"noul out of range", mutate(`"noul":0.75`, `"noul":1.5`), .InvalidAnswer},
		{"confidence out of range", mutate(`"confidence":0.5`, `"confidence":2`), .InvalidAnswer},
		{"choice not offered", mutate(`"choice":"a"`, `"choice":"z"`), .InvalidAnswer},
		{"distribution off", mutate(`"a":0.6,"b":0.4`, `"a":0.3,"b":0.2`), .InvalidAnswer},
		{"probability outside", mutate(`"a":0.6,"b":0.4`, `"a":1.5,"b":-0.5`), .InvalidAnswer},
		{"score beyond criteria", mutate(`"score":1`, `"score":2`), .InvalidAnswer},
		{"legend index", mutate(`"legend":{"0":"lo"}`, `"legend":{"9":"lo"}`), .InvalidAnswer},
		{"unordered box", mutate(`"top":0.1,"bottom":0.5`, `"top":0.6,"bottom":0.5`), .InvalidAnswer},
		{"wrong answer type", mutate(`"q1":{"type":"noul","noul":0.75,"confidence":0.5}`, `"q1":{"type":"choice","choice":"a"}`), .InvalidAnswer},
		{"duplicate answer key", mutate(`},"usage"`, `,"q1":{"type":"refusal"}},"usage"`), .Decode},
		{"trailing data", strings.concatenate({RESP, " {}"}, context.temp_allocator), .Decode},
		{"truncated", resp[:len(resp) - 5], .Decode},
		{"missing usage", mutate(`"usage":{"input_tokens":5,"output_tokens":2,"cost":0.01,"is_byok":false}`, `"x":1`), .Decode},
		{"negative cost", mutate(`"cost":0.01`, `"cost":-1`), .Metadata},
		{"bad citation type", mutate(`"type":"url_citation"`, `"type":"other"`), .Metadata},
		{"bad citation url", mutate(`https://example.com/x`, `not a url`), .Metadata},
	}
	for c in cases {
		f: Fixture
		fixture_init(&f)
		e: Env
		d, err := decide_with(&e, request_of(&f), c.body)
		testing.expectf(t, err.kind == .Protocol && err.answer == c.answer, "%s: %v %v", c.name, err.kind, err.answer)
		testing.expectf(t, !err.retryable && e.fake.sends == 1, "%s: sends %d", c.name, e.fake.sends)
		testing.expectf(t, len(d.answers) == 0 && d.id == "", "%s: decision not empty", c.name)
		free_decision(&d, context.allocator)
		env_free(&e)
	}

	// A non-200 status keeps its number and is not an uncertain delivery.
	for status in ([?]u16{400, 401, 402, 403, 404, 413, 429, 500, 502, 503, 524, 529, 302, 204}) {
		f: Fixture
		fixture_init(&f)
		e: Env
		d, err := decide_with(&e, request_of(&f), RESP, status)
		if status == 204 {
			// Only HTTP 200 carries a decision.
			testing.expect_value(t, err.kind, Decisions_Error_Kind.Protocol)
		} else {
			testing.expectf(t, err.kind == .Status && err.status == status && !err.unknown_outcome, "status %d: %v", status, err.kind)
		}
		testing.expect_value(t, e.fake.sends, 1)
		free_decision(&d, context.allocator)
		env_free(&e)
	}
}

@(test)
decisions_return_refusals_distinctly :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	e: Env
	body := mutate(`"q1":{"type":"noul","noul":0.75,"confidence":0.5}`, `"q1":{"type":"refusal"}`)
	d, err := decide_with(&e, request_of(&f), body)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.Refused)
	testing.expect_value(t, len(d.answers), 4)
	if len(d.answers) == 4 {
		testing.expect_value(t, d.answers[0].kind, Answer_Kind.Refusal)
		testing.expect_value(t, d.answers[1].kind, Answer_Kind.Choice)
	}
	free_decision(&d, context.allocator)
	env_free(&e)
	free_all(context.temp_allocator)
}

@(test)
decisions_fail_without_retry_on_transport_loss_and_signals :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	Case :: struct {
		end:     Termination,
		wrote:   bool,
		heads:   int,
		kind:    Decisions_Error_Kind,
		unknown: bool,
	}
	cases := [?]Case {
		{.Failure, true, 1, .Transport, true},
		{.Failure, false, 0, .Transport, false},
		{.Cancelled, true, 1, .Cancelled, true},
		{.Expired, true, 1, .Transport, true},
		{.Revoked, false, 0, .Transport, false},
	}
	for c in cases {
		e: Env
		dec_env(&e, 200, RESP)
		e.fake.end, e.fake.wrote, e.fake.heads = c.end, c.wrote, c.heads
		e.fake.chunks = {}
		d, err := decide(&e.opts, request_of(&f), agent.Cancel{ctx = &e, requested = env_requested}, context.allocator)
		testing.expectf(t, err.kind == c.kind && err.unknown_outcome == c.unknown && !err.retryable, "%v: %v %v", c.end, err.kind, err.unknown_outcome)
		testing.expect_value(t, e.fake.sends, 1)
		free_decision(&d, context.allocator)
		env_free(&e)
	}
	// A pending stop sends nothing.
	e: Env
	dec_env(&e, 200, RESP)
	e.revoked = true
	d, err := decide(&e.opts, request_of(&f), agent.Cancel{ctx = &e, requested = env_requested}, context.allocator)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.Transport)
	testing.expect_value(t, err.fault, Fault.Revoked)
	testing.expect(t, !err.unknown_outcome)
	testing.expect_value(t, e.fake.sends, 0)
	free_decision(&d, context.allocator)
	env_free(&e)

	// The response limit at and beyond its bound.
	for cap_delta in 0 ..= 1 {
		dec_env(&e, 200, RESP)
		e.opts.limits.response_bytes = u64(len(RESP) - cap_delta)
		d, err = decide(&e.opts, request_of(&f), agent.Cancel{}, context.allocator)
		want := Decisions_Error_Kind.None
		if cap_delta == 1 {
			want = .Protocol
		}
		testing.expectf(t, err.kind == want, "response cap minus %d: %v", cap_delta, err.kind)
		free_decision(&d, context.allocator)
		env_free(&e)
	}

	// Only an OpenRouter decisions grant is accepted.
	dec_env(&e, 200, RESP)
	e.opts.operation = .Turn
	d, err = decide(&e.opts, request_of(&f), agent.Cancel{}, context.allocator)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.InvalidRequest)
	testing.expect_value(t, e.fake.sends, 0)
	free_decision(&d, context.allocator)
	env_free(&e)
}

@(test)
decision_model_aliases_match_exact_dated_and_latest_versions :: proc(t: ^testing.T) {
	yes := [?][2]string {
		{"a/b", "a/b"},
		{"a/b", "a/b-2025-01-02"},
		{"a/b", "a/b-20250102"},
		{"a/b:free", "a/b-2025-01-02"},
		{"~a/b-latest", "a/b-v2.1"},
		{"~a/b-latest", "a/b-v2.1-20250102"},
		{"~a/b-latest", "a/b-v3-2025-01-02"},
		{"~typesafe/jev-latest", "typesafe/jev-v2.1-2025-01-02"},
	}
	no := [?][2]string {
		{"a/b", "a/c"},
		{"a/b", "a/b-2025-1-02"},
		{"a/b", "a/b-v1"},
		{"a/b", "a/b-"},
		{"~a/b-latest", "a/b-v"},
		{"~a/b-latest", "a/b-vx"},
		{"~a/b-latest", "a/b-v-2025-01-02"},
		{"a/b-latest", "a/b-v1"},
		{"~a/b-latest", "a/c-v1"},
		{"", "a/b"},
	}
	for p in yes {
		testing.expectf(t, model_matches(p[0], p[1]), "%s ~ %s", p[0], p[1])
	}
	for p in no {
		testing.expectf(t, !model_matches(p[0], p[1]), "%s !~ %s", p[0], p[1])
	}
	testing.expect_value(t, model_family("perplexity/sonar"), Model_Family.Perplexity)
	testing.expect_value(t, model_family("~perplexity/sonar"), Model_Family.Perplexity)
	testing.expect_value(t, model_family("typesafe/jev-v1"), Model_Family.TypeSafeJev)
	testing.expect_value(t, model_family("openai/x"), Model_Family.Other)
}

@(test)
decision_allocation_failure_unwinds_without_leaks :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(&f)
	succeeded := false
	for limit in 0 ..< 6000 {
		fa := Fail_Alloc {
			backing   = context.allocator,
			fail_from = limit,
		}
		a := fail_allocator(&fa)
		e: Env
		dec_env(&e, 200, RESP)
		d, err := decide(&e.opts, request_of(&f), agent.Cancel{}, a)
		if err.kind == .None {
			succeeded = true
			testing.expect_value(t, len(d.answers), 4)
		} else {
			testing.expect_value(t, len(d.answers), 0)
			testing.expect(t, e.fake.sends <= 1)
		}
		free_decision(&d, a)
		env_free(&e)
		if succeeded && fa.count <= limit {
			break
		}
	}
	testing.expect(t, succeeded)
}
