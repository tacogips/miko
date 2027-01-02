package main

// Independent consumer of the public agent and httpturn APIs. It builds only
// against the exported declarations, supplies its own synthetic transport and
// checks literal targets, bodies and results for all five HTTP vendors through
// agent.run_turn, plus Decisions fixtures through httpturn.decide. It opens no
// socket, reads no environment and holds no credential.

import "core:fmt"
import "core:os"
import "core:strings"
import "../../../agent"
import ht "../../../httpturn"

failures := 0

check :: proc(ok: bool, format: string, args: ..any) {
	if !ok {
		failures += 1
		fmt.eprintf("FAIL ")
		fmt.eprintfln(format, ..args)
	}
}

// --- synthetic transport ----------------------------------------------------------------

Seen :: struct {
	sends:                                          int,
	target, body, media, version, provider, base:   string,
	destination:                                    ht.Destination,
	vendor:                                         agent.Vendor,
}

Script :: struct {
	status:   u16,
	response: string,
	step:     int, // bytes per chunk, 0 delivers the response whole
	seen:     Seen,
}

seen_clear :: proc(s: ^Seen) {
	delete(s.target)
	delete(s.body)
	s^ = {}
}

send :: proc(ctx: rawptr, req: ht.Request, control: ht.Control, rx: ht.Receiver) -> ht.Send_Result {
	s := (^Script)(ctx)
	s.seen.sends += 1
	delete(s.seen.target)
	delete(s.seen.body)
	s.seen.target = strings.clone(req.target)
	s.seen.body = strings.clone(string(req.body))
	s.seen.media = req.media_type
	s.seen.version = req.protocol_version
	s.seen.provider = req.provider
	s.seen.base = req.base
	s.seen.destination = req.destination
	s.seen.vendor = req.vendor
	if !rx.head(rx.ctx, s.status) {
		return {end = .Failure, possible_write = true}
	}
	data := transmute([]u8)s.response
	step := s.step
	if step <= 0 {
		step = max(len(data), 1)
	}
	for at := 0; at < len(data); at += step {
		stop := min(at + step, len(data))
		if !rx.bytes(rx.ctx, data[at:stop]) {
			return {end = .Failure, possible_write = true}
		}
	}
	return {end = .Eof, possible_write = true}
}

Recorder :: struct {
	order:   [dynamic]u8, // 'h' thinking, 't' text, 's' snapshot, 'u' usage
	text:    strings.Builder,
	think:   strings.Builder,
	usages:  int,
}

emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	r := (^Recorder)(ctx)
	#partial switch ev.kind {
	case .TextDelta:
		append(&r.order, 't')
		strings.write_string(&r.text, ev.text)
	case .ThinkingDelta:
		append(&r.order, 'h')
		strings.write_string(&r.think, ev.text)
	case .ResponseSnapshot:
		append(&r.order, 's')
		strings.write_string(&r.text, ev.text)
	case .Usage:
		r.usages += 1
	}
	return true
}

never_revoked :: proc(ctx: rawptr) -> bool {
	return false
}

fixed_now :: proc(ctx: rawptr) -> u64 {
	return 1000
}

never_cancelled :: proc(ctx: rawptr) -> bool {
	return false
}

options :: proc(vendor: agent.Vendor, base: string, s: ^Script) -> ht.Options {
	return ht.Options {
		vendor = vendor,
		operation = .Turn,
		grant = ht.Grant{vendor = vendor, provider = agent.vendor_info(vendor).id, base = base, class = .Public, revoked = never_revoked},
		transport = ht.Transport{ctx = s, send = send},
		clock = ht.Clock{now_ms = fixed_now},
		deadline_ms = 5000,
	}
}

// configured returns a default session config with an explicit model selection.
configured :: proc(vendor: agent.Vendor) -> agent.Session_Config {
	cfg := agent.default_config(vendor)
	cfg.accept_unproven_limits = cfg.vendor == .CursorApi
	cfg.model = "model-a"
	return cfg
}

// --- vendor cases -----------------------------------------------------------------------

Case :: struct {
	name:                                  string,
	vendor:                                agent.Vendor,
	base, model, system, prompt, override: string,
	resume:                                string,
	web:                                   bool,
	images:                                []agent.Image_Input,
	response:                              string,
	target, body, version:                 string,
	text, thinking, id, stop:              string,
	order:                                 string,
	usage:                                 agent.Usage,
}

// REJECTED_ENV is static storage so a session config may keep a slice of it.
REJECTED_ENV := [1]agent.Env_Entry{{"A", "b"}}

PNG := []agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}

OPENAI_RESPONSE :: "data: " + `{"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}` + "\n\n" +
	"data: " + `{"type":"response.reasoning_text.delta","delta":"think"}` + "\n\n" +
	"data: " + `{"type":"response.output_text.delta","delta":"Hel"}` + "\n\n" +
	"data: " + `{"type":"response.output_text.delta","delta":"lo é €"}` + "\n\n" +
	"data: " + `{"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":11,"output_tokens":6,"input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":2},"total_tokens":17}}}` + "\n\n"

ANTHROPIC_RESPONSE :: "event: message_start\ndata: " + `{"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":10,"output_tokens":1}}}` + "\n\n" +
	": ping\n\n" +
	"data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi "}}` + "\n\n" +
	"data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"there"}}` + "\n\n" +
	"data: " + `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}` + "\n\n" +
	"data: " + `{"type":"message_stop"}` + "\n\n"

GEMINI_RESPONSE :: "data: " + `{"candidates":[{"content":{"parts":[{"text":"plan","thought":true},{"text":"Hel"}]}}]}` + "\n\n" +
	"data: " + `{"candidates":[{"content":{"parts":[{"text":"lo"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":30,"cachedContentTokenCount":8,"candidatesTokenCount":5,"thoughtsTokenCount":4,"totalTokenCount":39}}` + "\n\n"

OPENROUTER_RESPONSE :: "data: " + `{"choices":[{"delta":{"reasoning":"r"}}]}` + "\n\n" +
	"data: " + `{"choices":[{"delta":{"content":"A"}}]}` + "\n\n" +
	"data: " + `{"choices":[{"delta":{"content":"B"},"finish_reason":"stop"}]}` + "\n\n" +
	"data: " + `{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":9,"total_tokens":21,"cost":0.25,"prompt_tokens_details":{"cached_tokens":2},"completion_tokens_details":{"reasoning_tokens":4}}}` + "\n\n" +
	"data: [DONE]\n\n"

CURSOR_RESPONSE :: `{"id":"bc_1","status":"CREATING","latestRunId":"","url":"https://cursor.com/a/bc_1"}`

usage_equal :: proc(a, b: agent.Usage) -> bool {
	return a.present == b.present && a.input_tokens == b.input_tokens && a.output_tokens == b.output_tokens &&
		a.cached_input_tokens == b.cached_input_tokens && a.total_tokens == b.total_tokens &&
		a.reasoning_output_tokens == b.reasoning_output_tokens && a.cost_usd == b.cost_usd
}

run_case :: proc(c: Case, step: int, cursor: ht.Cursor_Settings = {}) {
	s := Script{status = 200, response = c.response, step = step}
	opts := options(c.vendor, c.base, &s)
	opts.web_search = c.web
	opts.cursor = cursor
	d := ht.driver(&opts)
	cfg := agent.default_config(c.vendor)
	cfg.accept_unproven_limits = cfg.vendor == .CursorApi
	cfg.model = c.model
	cfg.system_prompt = c.system
	cfg.vendor_session_id = c.resume
	rec: Recorder
	defer delete(rec.order)
	strings.builder_init(&rec.text)
	strings.builder_init(&rec.think)
	defer strings.builder_destroy(&rec.text)
	defer strings.builder_destroy(&rec.think)
	out := agent.run_turn(
		d,
		cfg,
		agent.Turn_Input{prompt = c.prompt, images = c.images, model_override = c.override},
		agent.Event_Sink{ctx = &rec, emit = emit},
		agent.Cancel{requested = never_cancelled},
		context.allocator,
	)
	defer agent.free_outcome(&out, context.allocator)
	label := fmt.tprintf("%s step %d", c.name, step)
	check(out.err.kind == .None, "%s: error %v %s", label, out.err.kind, out.err.message)
	check(s.seen.sends == 1, "%s: sends %d", label, s.seen.sends)
	check(s.seen.target == c.target, "%s: target %q", label, s.seen.target)
	check(s.seen.body == c.body, "%s: body %q", label, s.seen.body)
	check(s.seen.media == "application/json", "%s: media %q", label, s.seen.media)
	check(s.seen.version == c.version, "%s: version %q", label, s.seen.version)
	check(s.seen.provider == agent.vendor_info(c.vendor).id, "%s: provider %q", label, s.seen.provider)
	check(s.seen.base == c.base && s.seen.destination == .Public && s.seen.vendor == c.vendor, "%s: grant echo", label)
	check(out.result.result_text == c.text, "%s: text %q", label, out.result.result_text)
	check(out.result.vendor_session_id == c.id, "%s: id %q", label, out.result.vendor_session_id)
	check(out.result.stop_reason == c.stop, "%s: stop %q", label, out.result.stop_reason)
	check(usage_equal(out.result.usage, c.usage), "%s: usage %v", label, out.result.usage)
	check(strings.to_string(rec.text) == c.text, "%s: streamed text %q", label, strings.to_string(rec.text))
	check(strings.to_string(rec.think) == c.thinking, "%s: thinking %q", label, strings.to_string(rec.think))
	check(string(rec.order[:]) == c.order, "%s: order %q", label, string(rec.order[:]))
	check(c.usage.present == bit_set[agent.Usage_Field]{} || rec.usages > 0, "%s: usage events", label)
	seen_clear(&s.seen)
}

vendor_cases :: proc() {
	cases := [?]Case {
		{
			name = "openai",
			vendor = .OpenAi,
			base = "https://api.openai.com/v1",
			model = "model-a",
			override = "model-b",
			system = "sys",
			prompt = "hi \"q\"\n",
			resume = "resp_0",
			web = true,
			images = PNG,
			response = OPENAI_RESPONSE,
			target = "https://api.openai.com/v1/responses",
			body = `{"input":[{"content":[{"text":"hi \"q\"\n","type":"input_text"},{"image_url":"data:image/png;base64,QUJD","type":"input_image"}],"role":"user"}],"instructions":"sys","model":"model-b","previous_response_id":"resp_0","stream":true,"tools":[{"type":"web_search"}]}`,
			text = "Hello é €",
			thinking = "think",
			id = "resp_1",
			stop = "end_turn",
			order = "htt",
			usage = {
				present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output},
				input_tokens = 11,
				output_tokens = 6,
				total_tokens = 17,
				reasoning_output_tokens = 2,
			},
		},
		{
			name = "anthropic",
			vendor = .Anthropic,
			base = "https://api.anthropic.com/v1",
			model = "model-a",
			system = "sys",
			prompt = "hello",
			web = true,
			images = PNG,
			response = ANTHROPIC_RESPONSE,
			target = "https://api.anthropic.com/v1/messages",
			version = "2023-06-01",
			body = `{"max_tokens":4096,"messages":[{"content":[{"text":"hello","type":"text"},{"source":{"data":"QUJD","media_type":"image/png","type":"base64"},"type":"image"}],"role":"user"}],"model":"model-a","stream":true,"system":"sys","tools":[{"name":"web_search","type":"web_search_20250305"}]}`,
			text = "Hi there",
			id = "msg_1",
			stop = "end_turn",
			order = "tt",
			usage = {present = {.Input, .Output}, input_tokens = 10, output_tokens = 7},
		},
		{
			name = "gemini",
			vendor = .Gemini,
			base = "https://generativelanguage.googleapis.com/v1beta",
			model = "model-a",
			system = "sys",
			prompt = "hello",
			web = true,
			response = GEMINI_RESPONSE,
			target = "https://generativelanguage.googleapis.com/v1beta/models/model-a:streamGenerateContent?alt=sse",
			body = `{"contents":[{"parts":[{"text":"hello"}],"role":"user"}],"systemInstruction":{"parts":[{"text":"sys"}]},"tools":[{"google_search":{}}]}`,
			text = "Hello",
			thinking = "plan",
			stop = "end_turn",
			order = "htt",
			usage = {
				present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output},
				input_tokens = 30,
				output_tokens = 9,
				cached_input_tokens = 8,
				total_tokens = 39,
				reasoning_output_tokens = 4,
			},
		},
		{
			name = "openrouter",
			vendor = .OpenRouter,
			base = "https://openrouter.ai/api/v1",
			model = "model-a",
			system = "sys",
			prompt = "hello",
			web = true,
			images = PNG,
			response = OPENROUTER_RESPONSE,
			target = "https://openrouter.ai/api/v1/chat/completions",
			body = `{"messages":[{"content":"sys","role":"system"},{"content":[{"text":"hello","type":"text"},{"image_url":{"url":"data:image/png;base64,QUJD"},"type":"image_url"}],"role":"user"}],"model":"model-a","plugins":[{"id":"web"}],"stream":true,"stream_options":{"include_usage":true},"usage":{"include":true}}`,
			text = "AB",
			thinking = "r",
			stop = "end_turn",
			order = "htt",
			usage = {
				present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD},
				input_tokens = 12,
				output_tokens = 9,
				cached_input_tokens = 2,
				total_tokens = 21,
				reasoning_output_tokens = 4,
				cost_usd = 0.25,
			},
		},
		{
			name = "cursor",
			vendor = .CursorApi,
			base = "https://api.cursor.com/v0",
			model = "model-a",
			prompt = "hi",
			response = CURSOR_RESPONSE,
			target = "https://api.cursor.com/v0/agents",
			body = `{"autoCreatePr":true,"model":"model-a","prompt":{"text":"hi"},"repos":[{"startingRef":"main","url":"https://github.com/o/r"}],"workOnCurrentBranch":false}`,
			text = "id: bc_1, status: CREATING, url: https://cursor.com/a/bc_1",
			id = "bc_1",
			stop = "end_turn",
			order = "s",
		},
	}
	for c in cases {
		cursor := ht.Cursor_Settings{}
		if c.vendor == .CursorApi {
			cursor = {
				repository_url = "https://github.com/o/r",
				starting_ref = "main",
				work_on_current_branch = .False,
				auto_create_pr = .True,
			}
		}
		// Every segmentation yields the same request and the same result.
		for step in ([?]int{0, 1, 2, 3, 7, 64}) {
			run_case(c, step, cursor)
		}
	}
}

// --- tool stops -----------------------------------------------------------------------------

// Emit two text deltas followed by one or two stop reasons. A tool stop
// returns UnsupportedCapability and leaves the preceding text in the stream.
tool_stop_response :: proc(vendor: agent.Vendor, raw, second: string) -> string {
	#partial switch vendor {
	case .Anthropic:
		frame :: proc(stop: string) -> string {
			if stop == "" {return ""}
			return strings.concatenate({"data: " + `{"type":"message_delta","delta":{"stop_reason":"`, stop, `"}}` + "\n\n"}, context.temp_allocator)
		}
		return strings.concatenate({
			"data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"Let me "}}` + "\n\n",
			"data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"look"}}` + "\n\n",
			frame(raw),
			frame(second),
		})
	case .OpenRouter:
		frame :: proc(stop: string) -> string {
			if stop == "" {return ""}
			return strings.concatenate({"data: " + `{"choices":[{"delta":{},"finish_reason":"`, stop, `"}]}` + "\n\n"}, context.temp_allocator)
		}
		return strings.concatenate({
			"data: " + `{"choices":[{"delta":{"content":"Let me "}}]}` + "\n\n",
			"data: " + `{"choices":[{"delta":{"content":"look"}}]}` + "\n\n",
			frame(raw),
			frame(second),
		})
	}
	return ""
}

tool_stops :: proc() {
	Stop :: struct {
		vendor:     agent.Vendor,
		base, raw:  string,
		second:     string,
		want:       string,
		kind:       agent.Error_Kind,
	}
	anthropic :: "https://api.anthropic.com/v1"
	openrouter :: "https://openrouter.ai/api/v1"
	stops := [?]Stop {
		{.Anthropic, anthropic, "tool_use", "", "", .UnsupportedCapability},
		{.OpenRouter, openrouter, "tool_calls", "", "", .UnsupportedCapability},
		{.Anthropic, anthropic, "end_turn", "", "end_turn", .None},
		{.OpenRouter, openrouter, "stop", "", "end_turn", .None},
		{.Anthropic, anthropic, "pause_turn", "", "", .Protocol},
		{.OpenRouter, openrouter, "function_call", "", "", .Protocol},
		{.Anthropic, anthropic, "tool_use", "end_turn", "", .UnsupportedCapability},
		{.Anthropic, anthropic, "end_turn", "tool_use", "", .UnsupportedCapability},
		{.OpenRouter, openrouter, "tool_calls", "stop", "", .UnsupportedCapability},
		{.OpenRouter, openrouter, "stop", "tool_calls", "", .UnsupportedCapability},
	}
	for st in stops {
		response := tool_stop_response(st.vendor, st.raw, st.second)
		defer delete(response)
		for step in ([?]int{0, 1, 5}) {
			s := Script{status = 200, response = response, step = step}
			opts := options(st.vendor, st.base, &s)
			rec: Recorder
			defer delete(rec.order)
			strings.builder_init(&rec.text)
			strings.builder_init(&rec.think)
			defer strings.builder_destroy(&rec.text)
			defer strings.builder_destroy(&rec.think)
			out := agent.run_turn(
				ht.driver(&opts),
				configured(st.vendor),
				agent.Turn_Input{prompt = "hi"},
				agent.Event_Sink{ctx = &rec, emit = emit},
				agent.Cancel{requested = never_cancelled},
				context.allocator,
			)
			label := fmt.tprintf("%v %q %q step %d", st.vendor, st.raw, st.second, step)
			check(out.err.kind == st.kind, "%s: got %v, expected %v", label, out.err.kind, st.kind)
			if st.kind != .None {
				check(out.result.result_text == "", "%s: result text %q", label, out.result.result_text)
			} else {
				check(out.result.stop_reason == st.want, "%s: stop %q", label, out.result.stop_reason)
				check(out.result.result_text == "Let me look", "%s: text %q", label, out.result.result_text)
			}
			if st.kind == .UnsupportedCapability {
				check(out.err.code == 0 && out.err.unknown_outcome, "%s: code %d unknown %v", label, out.err.code, out.err.unknown_outcome)
			}
			if st.kind != .Protocol {
				check(strings.to_string(rec.text) == "Let me look", "%s: streamed %q", label, strings.to_string(rec.text))
				check(string(rec.order[:]) == "tt", "%s: order %q", label, string(rec.order[:]))
			}
			check(s.seen.sends == 1, "%s: sends %d", label, s.seen.sends)
			seen_clear(&s.seen)
			agent.free_outcome(&out, context.allocator)
		}
	}
}

// --- refusals and rejections --------------------------------------------------------------

refusals :: proc() {
	// A refused status keeps its number, is known, and is never followed.
	for status in ([?]u16{302, 429, 500}) {
		s := Script{status = status, response = "{}"}
		opts := options(.OpenAi, "https://api.openai.com/v1", &s)
		rec: Recorder
		out := agent.run_turn(
			ht.driver(&opts),
			configured(.OpenAi),
			agent.Turn_Input{prompt = "hi"},
			agent.Event_Sink{emit = emit, ctx = &rec},
			agent.Cancel{requested = never_cancelled},
			context.allocator,
		)
		check(out.err.kind != .None && out.err.code == i64(status), "status %d: %v %d", status, out.err.kind, out.err.code)
		check(!out.err.unknown_outcome && !out.err.retryable, "status %d: known and not retryable", status)
		check(s.seen.sends == 1, "status %d: sends %d", status, s.seen.sends)
		seen_clear(&s.seen)
		agent.free_outcome(&out, context.allocator)
	}

	// Credentials, launch fields and mismatched grants are rejected before any send.
	Mutator :: #type proc(c: ^agent.Session_Config)
	mutations := [?]Mutator{
		proc(c: ^agent.Session_Config) {c.api_key_env = "KEY"},
		proc(c: ^agent.Session_Config) {c.env = REJECTED_ENV[:]},
		proc(c: ^agent.Session_Config) {c.executable = "x"},
		proc(c: ^agent.Session_Config) {c.working_dir = "/tmp"},
		proc(c: ^agent.Session_Config) {c.base_url = "https://example.com/v1"},
		proc(c: ^agent.Session_Config) {c.effort = .High},
	}
	for mutate, i in mutations {
		s := Script{status = 200, response = "{}"}
		opts := options(.OpenAi, "https://api.openai.com/v1", &s)
		cfg := configured(.OpenAi)
		mutate(&cfg)
		rec: Recorder
		out := agent.run_turn(
			ht.driver(&opts),
			cfg,
			agent.Turn_Input{prompt = "hi"},
			agent.Event_Sink{emit = emit, ctx = &rec},
			agent.Cancel{requested = never_cancelled},
			context.allocator,
		)
		check(out.err.kind != .None && s.seen.sends == 0, "mutation %d was not rejected before sending (%v)", i, out.err.kind)
		agent.free_outcome(&out, context.allocator)
	}
}

// --- decisions ----------------------------------------------------------------------------

DECISION_RESPONSE :: `{"id":"d1","model":"typesafe/jev-v1-2025-01-02","answers":{` +
	`"q1":{"type":"noul","noul":0.75,"confidence":0.5},` +
	`"q2":{"type":"choice","choice":"a","probabilities":{"a":0.6,"b":0.4}},` +
	`"q3":{"type":"score","score":1,"legend":{"0":"lo"}},` +
	`"q4":{"type":"box","box":{"top":0.1,"bottom":0.5,"left":0.2,"right":0.6}}` +
	`},"usage":{"input_tokens":5,"output_tokens":2,"cost":0.01,"is_byok":false},"provider":"p"}`

decision_request :: proc(choices: []ht.Criterion, scores: []string, model: string) -> ht.Decisions_Request {
	// The questions are deliberately unsorted.
	qs := make([]ht.Question, 4)
	qs[0] = {key = "q3", kind = .Score, scores = scores}
	qs[1] = {key = "q1", kind = .Noul, instructions = `"is it red?"`}
	qs[2] = {key = "q4", kind = .Box, instructions = `"find it"`}
	qs[3] = {key = "q2", kind = .Choice, choices = choices}
	return ht.Decisions_Request{model = model, state = `"a text"`, questions = qs}
}

decide_once :: proc(model, response: string, status: u16, step: int, family := ht.Model_Family.Other) -> (Script, ht.Decision, ht.Decisions_Error) {
	s := Script{status = status, response = response, step = step}
	opts := options(.OpenRouter, "https://openrouter.ai/api", &s)
	opts.operation = .Decisions
	choices := []ht.Criterion{{"b", `"B"`}, {"a", `"A"`}}
	scores := []string{`"lo"`, `"hi"`}
	req := decision_request(choices, scores, model)
	req.family = family
	defer delete(req.questions)
	d, err := ht.decide(&opts, req, agent.Cancel{requested = never_cancelled}, context.allocator)
	return s, d, err
}

decisions :: proc() {
	for step in ([?]int{0, 1, 5, 31}) {
		s, d, err := decide_once("typesafe/jev-v1", DECISION_RESPONSE, 200, step)
		check(err.kind == .None, "decisions step %d: %v", step, err.kind)
		check(s.seen.sends == 1, "decisions step %d: sends", step)
		check(s.seen.target == "https://openrouter.ai/api/alpha/decisions", "decisions target %q", s.seen.target)
		want := `{"model":"typesafe/jev-v1","questions":{"q1":{"instructions":"is it red?","type":"noul"},"q2":{"criteria":{"a":"A","b":"B"},"type":"choice"},"q3":{"criteria":["lo","hi"],"type":"score"},"q4":{"instructions":"find it","type":"box"}},"state":"a text"}`
		check(s.seen.body == want, "decisions body %q", s.seen.body)
		check(d.id == "d1" && d.model == "typesafe/jev-v1-2025-01-02" && len(d.answers) == 4, "decision header")
		if len(d.answers) == 4 {
			check(d.answers[0].key == "q1" && d.answers[0].value == 0.75 && d.answers[0].confidence == 0.5, "noul answer")
			check(d.answers[1].choice == "a" && len(d.answers[1].probabilities) == 2, "choice answer")
			check(d.answers[2].value == 1 && len(d.answers[2].legend) == 1, "score answer")
			check(d.answers[3].top == 0.1 && d.answers[3].right == 0.6, "box answer")
		}
		check(d.usage.input_tokens == 5 && d.usage.output_tokens == 2 && d.provider == "p", "decision usage")
		delete(s.seen.target)
		delete(s.seen.body)
		ht.free_decision(&d, context.allocator)
	}

	// A caller that states the Perplexity family has no box questions.
	{
		s, d, err := decide_once("openai/gpt-x", DECISION_RESPONSE, 200, 0, .Perplexity)
		check(err.kind == .InvalidRequest && err.request == .UnsupportedQuestion, "family: %v %v", err.kind, err.request)
		check(s.seen.sends == 0, "family: sends %d", s.seen.sends)
		ht.free_decision(&d, context.allocator)
	}

	// A response from another model family is a protocol failure.
	{
		other, _ := strings.replace(DECISION_RESPONSE, "typesafe/jev-v1-2025-01-02", "other/model-1", 1)
		defer delete(other)
		s, d, err := decide_once("typesafe/jev-v1", other, 200, 0)
		check(err.kind == .Protocol, "alias mismatch: %v", err.kind)
		check(s.seen.sends == 1, "alias mismatch: sends")
		delete(s.seen.target)
		delete(s.seen.body)
		ht.free_decision(&d, context.allocator)
	}

	// A refusal is returned as a valid decision with a distinct error kind.
	{
		refused, _ := strings.replace(DECISION_RESPONSE, `"q1":{"type":"noul","noul":0.75,"confidence":0.5}`, `"q1":{"type":"refusal"}`, 1)
		defer delete(refused)
		s, d, err := decide_once("typesafe/jev-v1", refused, 200, 3)
		check(err.kind == .Refused, "refusal: %v", err.kind)
		check(len(d.answers) == 4 && d.answers[0].kind == .Refusal, "refusal answer")
		delete(s.seen.target)
		delete(s.seen.body)
		ht.free_decision(&d, context.allocator)
	}

	// A refused status keeps its number and a truncated body is a protocol failure.
	{
		s, d, err := decide_once("typesafe/jev-v1", "{}", 429, 0)
		check(err.kind == .Status && err.status == 429 && !err.unknown_outcome && !err.retryable, "status: %v %d", err.kind, err.status)
		delete(s.seen.target)
		delete(s.seen.body)
		ht.free_decision(&d, context.allocator)

		s, d, err = decide_once("typesafe/jev-v1", DECISION_RESPONSE[:40], 200, 0)
		check(err.kind == .Protocol, "truncated: %v", err.kind)
		delete(s.seen.target)
		delete(s.seen.body)
		ht.free_decision(&d, context.allocator)
	}
}

// --- failure paths -------------------------------------------------------------------------

Fault :: enum u8 {
	None,
	Fail_Before_Head, // transport fails with a verified unwritten request
	Fail_After_Head, // transport fails after the head and some bytes
	Expire_After_Head,
	Revoke_After_Head,
	Cancel_After_Head,
}

Faulty :: struct {
	sends:  int,
	fault:  Fault,
	status: u16,
	body:   string,
}

faulty_send :: proc(ctx: rawptr, req: ht.Request, control: ht.Control, rx: ht.Receiver) -> ht.Send_Result {
	f := (^Faulty)(ctx)
	f.sends += 1
	if f.fault == .Fail_Before_Head {
		return {end = .Failure, possible_write = false}
	}
	if !rx.head(rx.ctx, f.status) {
		return {end = .Failure, possible_write = true}
	}
	if len(f.body) > 0 && !rx.bytes(rx.ctx, transmute([]u8)f.body) {
		return {end = .Failure, possible_write = true}
	}
	#partial switch f.fault {
	case .Fail_After_Head:
		return {end = .Failure, possible_write = true}
	case .Expire_After_Head:
		return {end = .Expired, possible_write = true}
	case .Revoke_After_Head:
		return {end = .Revoked, possible_write = true}
	case .Cancel_After_Head:
		return {end = .Cancelled, possible_write = true}
	}
	return {end = .Eof, possible_write = true}
}

stopping_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	return false
}

always_revoked :: proc(ctx: rawptr) -> bool {
	return true
}

run_faulty :: proc(vendor: agent.Vendor, base: string, f: ^Faulty, tweak: proc(o: ^ht.Options) = nil, sink_stops := false) -> agent.Outcome {
	opts := options(vendor, base, nil)
	opts.transport = ht.Transport{ctx = f, send = faulty_send}
	if tweak != nil {
		tweak(&opts)
	}
	rec: Recorder
	return agent.run_turn(
		ht.driver(&opts),
		configured(vendor),
		agent.Turn_Input{prompt = "hi"},
		agent.Event_Sink{emit = sink_stops ? stopping_emit : emit, ctx = &rec},
		agent.Cancel{requested = never_cancelled},
		context.allocator,
	)
}

OPENAI_GOOD :: "data: " + `{"choices":[{"delta":{"content":"A"}}]}` + "\n\n"

failure_paths :: proc() {
	// A failure with a verified unwritten request is known, every other end is
	// unknown. Nothing is retried and nothing is marked retryable.
	Target :: struct {
		vendor: agent.Vendor,
		base:   string,
	}
	targets := [?]Target {
		{.OpenAi, "https://api.openai.com/v1"},
		{.Anthropic, "https://api.anthropic.com/v1"},
		{.Gemini, "https://generativelanguage.googleapis.com/v1beta"},
		{.OpenRouter, "https://openrouter.ai/api/v1"},
		{.CursorApi, "https://api.cursor.com/v0"},
	}
	Ends :: struct {
		fault:   Fault,
		unknown: bool,
	}
	ends := [?]Ends{{.Fail_Before_Head, false}, {.Fail_After_Head, true}, {.Expire_After_Head, true}, {.Revoke_After_Head, true}, {.Cancel_After_Head, true}}
	for t in targets {
		for e in ends {
			f := Faulty{fault = e.fault, status = 200, body = OPENAI_GOOD}
			out := run_faulty(t.vendor, t.base, &f)
			check(out.err.kind != .None, "%v %v: no error", t.vendor, e.fault)
			check(out.err.unknown_outcome == e.unknown, "%v %v: unknown %v", t.vendor, e.fault, out.err.unknown_outcome)
			check(!out.err.retryable, "%v %v: retryable", t.vendor, e.fault)
			check(f.sends == 1, "%v %v: sends %d", t.vendor, e.fault, f.sends)
			agent.free_outcome(&out, context.allocator)
		}
	}

	// Malformed and truncated frames, and a clean end without terminal evidence.
	bodies := [?]string{"data: {not json}\n\n", "data: " + `{"choices":[{"delta":{"content":"A"}` + "\n\n", OPENAI_GOOD}
	for body, i in bodies {
		f := Faulty{status = 200, body = body}
		out := run_faulty(.OpenAi, "https://api.openai.com/v1", &f)
		check(out.err.kind != .None, "frame %d: accepted", i)
		check(f.sends == 1, "frame %d: sends %d", i, f.sends)
		agent.free_outcome(&out, context.allocator)
	}

	// A sink that declines delivery stops the turn after one send.
	{
		f := Faulty{status = 200, body = OPENAI_RESPONSE}
		out := run_faulty(.OpenAi, "https://api.openai.com/v1", &f, nil, true)
		check(out.err.kind == .Cancelled && out.err.unknown_outcome && f.sends == 1, "sink stop: %v unknown %v sends %d", out.err.kind, out.err.unknown_outcome, f.sends)
		agent.free_outcome(&out, context.allocator)
	}

	// A revoked grant and an expired deadline send nothing and stay known.
	{
		f := Faulty{status = 200, body = OPENAI_GOOD}
		out := run_faulty(.OpenAi, "https://api.openai.com/v1", &f, proc(o: ^ht.Options) {o.grant.revoked = always_revoked})
		check(out.err.kind != .None && f.sends == 0 && !out.err.unknown_outcome, "revoked: %v sends %d", out.err.kind, f.sends)
		agent.free_outcome(&out, context.allocator)
	}
	{
		f := Faulty{status = 200, body = OPENAI_GOOD}
		out := run_faulty(.OpenAi, "https://api.openai.com/v1", &f, proc(o: ^ht.Options) {o.deadline_ms = 1000})
		check(out.err.kind != .None && f.sends == 0 && !out.err.unknown_outcome, "expired: %v sends %d", out.err.kind, f.sends)
		agent.free_outcome(&out, context.allocator)
	}
}

main :: proc() {
	vendor_cases()
	tool_stops()
	refusals()
	failure_paths()
	decisions()
	if failures > 0 {
		fmt.eprintfln("%d checks failed", failures)
		os.exit(1)
	}
	fmt.println("httpturn consumer ok")
}
