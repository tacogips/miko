package httpturn

// Vendor codecs and request shapes through agent.run_turn.

import "core:strings"
import "core:testing"
import "../agent"

@(private = "file")
run_vendor :: proc(e: ^Env, vendor: agent.Vendor, chunks: []string, status: u16 = 200) -> agent.Outcome {
	env_init(e, vendor, status, chunks)
	return env_run(e, env_config(e), agent.Turn_Input{prompt = "hi"})
}

@(private = "file")
finish :: proc(out: ^agent.Outcome, e: ^Env) {
	agent.free_outcome(out, context.allocator)
	env_free(e)
}

@(private = "file")
expect_fail :: proc(t: ^testing.T, vendor: agent.Vendor, label: string, chunks: []string, kind: agent.Error_Kind = .Protocol) {
	e: Env
	out := run_vendor(&e, vendor, chunks)
	testing.expectf(t, out.err.kind == kind, "%s: kind %v (%s)", label, out.err.kind, out.err.message)
	testing.expectf(t, e.fake.sends == 1, "%s: sends %d", label, e.fake.sends)
	testing.expectf(t, out.result.result_text == "", "%s: result", label)
	finish(&out, &e)
}

@(private = "file")
expect_stop :: proc(t: ^testing.T, vendor: agent.Vendor, label: string, chunks: []string, stop: string) {
	e: Env
	out := run_vendor(&e, vendor, chunks)
	testing.expectf(t, out.err.kind == .None, "%s: %v (%s)", label, out.err.kind, out.err.message)
	testing.expect_value(t, out.result.stop_reason, stop)
	finish(&out, &e)
}

// --- Anthropic -------------------------------------------------------------------------

@(private = "file")
A_START :: "event: message_start\ndata: " + `{"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":5,"output_tokens":1}}}` + "\n\n"

@(private = "file")
A_THINK :: "data: " + `{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hm"}}` + "\n\n"

@(private = "file")
A_TEXT1 :: "data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi "}}` + "\n\n"

@(private = "file")
A_TEXT2 :: "data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":"there"}}` + "\n\n"

@(private = "file")
A_STOP :: "data: " + `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}` + "\n\n"

@(private = "file")
A_END :: "data: " + `{"type":"message_stop"}` + "\n\n"

@(test)
anthropic_requires_message_delta_and_allows_one_message_stop :: proc(t: ^testing.T) {
	e: Env
	out := run_vendor(&e, .Anthropic, []string{A_START, ": ping\n\n", A_THINK, A_TEXT1, A_TEXT2, A_STOP, A_END})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "Hi there")
	testing.expect_value(t, out.result.vendor_session_id, "msg_1")
	testing.expect_value(t, out.result.stop_reason, "end_turn")
	u := out.result.usage
	testing.expect(t, .Total not_in u.present)
	testing.expect_value(t, u.input_tokens, u64(35))
	testing.expect_value(t, u.cached_input_tokens, u64(20))
	testing.expect_value(t, u.output_tokens, u64(7))
	testing.expect_value(t, event_texts(&e, .ThinkingDelta), "hm")
	testing.expect_value(t, e.fake.version, ANTHROPIC_VERSION)
	finish(&out, &e)

	expect_fail(t, .Anthropic, "no message_delta", {A_START, A_TEXT1, A_END})
	expect_fail(t, .Anthropic, "message_stop first", {A_START, A_TEXT1, A_END, A_STOP})
	expect_fail(t, .Anthropic, "two terminals", {A_TEXT1, A_STOP, A_STOP})
	expect_fail(t, .Anthropic, "content after terminal", {A_TEXT1, A_STOP, A_TEXT2})
	expect_fail(t, .Anthropic, "two message_stop", {A_TEXT1, A_STOP, A_END, A_END})
	expect_fail(t, .Anthropic, "unknown stop", {A_TEXT1, "data: " + `{"type":"message_delta","delta":{"stop_reason":"weird"}}` + "\n\n"})
	expect_fail(t, .Anthropic, "provider error", {A_TEXT1, "event: error\ndata: " + `{"type":"error","error":{"message":"SECRET"}}` + "\n\n"}, .Transport)
	expect_fail(t, .Anthropic, "text of wrong type", {"data: " + `{"type":"content_block_delta","delta":{"type":"text_delta","text":5}}` + "\n\n"})
	expect_fail(t, .Anthropic, "tool stop", {A_TEXT1, "data: " + `{"type":"message_delta","delta":{"stop_reason":"tool_use"}}` + "\n\n"}, .UnsupportedCapability)
	for pair in ([?][2]string{{"max_tokens", "max_tokens"}, {"stop_sequence", "end_turn"}, {"refusal", "refusal"}}) {
		frame := strings.concatenate({"data: ", `{"type":"message_delta","delta":{"stop_reason":"`, pair[0], `"}}`, "\n\n"}, context.temp_allocator)
		expect_stop(t, .Anthropic, pair[0], {A_TEXT1, frame}, pair[1])
	}
}

// --- Gemini ----------------------------------------------------------------------------

@(private = "file")
G_ONE :: "data: " + `{"candidates":[{"content":{"parts":[{"text":"plan","thought":true},{"text":"Hel"}]}}]}` + "\n\n"

@(private = "file")
G_TWO :: "data: " + `{"candidates":[{"content":{"parts":[{"text":"lo"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":30,"cachedContentTokenCount":8,"candidatesTokenCount":5,"thoughtsTokenCount":4,"totalTokenCount":39}}` + "\n\n"

@(test)
gemini_reads_candidate_zero_in_part_order_and_requires_finish_reason :: proc(t: ^testing.T) {
	e: Env
	out := run_vendor(&e, .Gemini, []string{G_ONE, G_TWO, "data: " + `{"usageMetadata":{"candidatesTokenCount":6}}` + "\n\n"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "Hello")
	testing.expect_value(t, out.result.vendor_session_id, "")
	testing.expect_value(t, event_texts(&e, .ThinkingDelta), "plan")
	u := out.result.usage
	testing.expect_value(t, u.input_tokens, u64(30))
	testing.expect_value(t, u.output_tokens, u64(10)) // later update keeps thoughts
	testing.expect_value(t, u.reasoning_output_tokens, u64(4))
	testing.expect_value(t, u.total_tokens, u64(39))
	testing.expect_value(t, e.fake.target, "https://generativelanguage.googleapis.com/v1beta/models/model-a:streamGenerateContent?alt=sse")
	finish(&out, &e)

	expect_fail(t, .Gemini, "no finishReason", {G_ONE})
	expect_fail(t, .Gemini, "two finishReasons", {G_TWO, G_TWO})
	expect_fail(t, .Gemini, "content after finish", {G_TWO, G_ONE})
	expect_fail(t, .Gemini, "unknown finishReason", {"data: " + `{"candidates":[{"finishReason":"OTHER_THING"}]}` + "\n\n"})
	expect_fail(t, .Gemini, "error envelope", {G_ONE, "data: " + `{"error":{"message":"SECRET"}}` + "\n\n"}, .Transport)
	expect_fail(t, .Gemini, "bad parts", {"data: " + `{"candidates":[{"content":{"parts":{"text":"x"}}}]}` + "\n\n"})
	for pair in ([?][2]string{{"MAX_TOKENS", "max_tokens"}, {"SAFETY", "refusal"}, {"RECITATION", "refusal"}, {"PROHIBITED_CONTENT", "refusal"}, {"BLOCKLIST", "refusal"}, {"SPII", "refusal"}}) {
		frame := strings.concatenate({"data: ", `{"candidates":[{"finishReason":"`, pair[0], `"}]}`, "\n\n"}, context.temp_allocator)
		expect_stop(t, .Gemini, pair[0], {G_ONE, frame}, pair[1])
	}
}

// --- OpenRouter ------------------------------------------------------------------------

@(private = "file")
R_REASON :: "data: " + `{"choices":[{"delta":{"reasoning":"r"}}]}` + "\n\n"

@(private = "file")
R_A :: "data: " + `{"choices":[{"delta":{"content":"A"}}]}` + "\n\n"

@(private = "file")
R_B :: "data: " + `{"choices":[{"delta":{"content":"B"},"finish_reason":"stop"}]}` + "\n\n"

@(private = "file")
R_USAGE :: "data: " + `{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":9,"total_tokens":21,"cost":0.25,"prompt_tokens_details":{"cached_tokens":2},"completion_tokens_details":{"reasoning_tokens":4}}}` + "\n\n"

@(test)
openrouter_permits_a_final_usage_frame_and_optional_done :: proc(t: ^testing.T) {
	for with_done in 0 ..= 1 {
		e: Env
		chunks := []string{R_REASON, R_A, R_B, R_USAGE, "data: [DONE]\n\n"}
		if with_done == 0 {
			chunks = chunks[:4]
		}
		out := run_vendor(&e, .OpenRouter, chunks)
		testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
		testing.expect_value(t, out.result.result_text, "AB")
		testing.expect_value(t, event_texts(&e, .ThinkingDelta), "r")
		u := out.result.usage
		testing.expect_value(t, u.input_tokens, u64(12))
		testing.expect_value(t, u.cached_input_tokens, u64(2))
		testing.expect_value(t, u.output_tokens, u64(9))
		testing.expect_value(t, u.reasoning_output_tokens, u64(4))
		testing.expect_value(t, u.total_tokens, u64(21))
		testing.expect_value(t, u.cost_usd, 0.25)
		finish(&out, &e)
	}
	expect_fail(t, .OpenRouter, "no finish", {R_REASON, R_A})
	expect_fail(t, .OpenRouter, "done first", {R_A, "data: [DONE]\n\n", R_B})
	expect_fail(t, .OpenRouter, "two finishes", {R_B, R_B})
	expect_fail(t, .OpenRouter, "content after finish", {R_B, R_A})
	expect_fail(t, .OpenRouter, "two done markers", {R_B, "data: [DONE]\n\n", "data: [DONE]\n\n"})
	expect_fail(t, .OpenRouter, "error finish", {R_A, "data: " + `{"choices":[{"finish_reason":"error"}]}` + "\n\n"}, .Transport)
	expect_fail(t, .OpenRouter, "error envelope", {R_A, "data: " + `{"error":{"message":"SECRET"}}` + "\n\n"}, .Transport)
	expect_fail(t, .OpenRouter, "negative cost", {R_B, "data: " + `{"choices":[],"usage":{"cost":-1}}` + "\n\n"})
	expect_fail(t, .OpenRouter, "usage after done", {R_B, "data: [DONE]\n\n", R_USAGE})
	expect_fail(t, .OpenRouter, "tool stop", {"data: " + `{"choices":[{"finish_reason":"tool_calls"}]}` + "\n\n"}, .UnsupportedCapability)
	for pair in ([?][2]string{{"length", "max_tokens"}, {"content_filter", "refusal"}}) {
		frame := strings.concatenate({"data: ", `{"choices":[{"delta":{"content":"x"},"finish_reason":"`, pair[0], `"}]}`, "\n\n"}, context.temp_allocator)
		expect_stop(t, .OpenRouter, pair[0], {frame}, pair[1])
	}
}

@(test)
openrouter_distinguishes_empty_fields_and_citations_from_tools :: proc(t: ^testing.T) {
	for delta in ([?]string{
		`{"content":"ok","function_call":null,"tool_calls":null,"audio":null,"annotations":[]}`,
		`{"content":"ok","annotations":[{"type":"url_citation","url_citation":{"url":"https://example.test","title":"Reference"}}]}`,
		`{"content":"ok","future_field":[]}`,
	}) {
		e: Env
		frame := strings.concatenate({"data: ", `{"choices":[{"delta":`, delta, `,"finish_reason":"stop"}]}`, "\n\n"}, context.temp_allocator)
		out := run_vendor(&e, .OpenRouter, {frame})
		testing.expectf(t, out.err.kind == .None && out.result.result_text == "ok", "%s: %v (%s)", delta, out.err.kind, out.err.message)
		finish(&out, &e)
	}
	for delta in ([?]string{
		`{"function_call":{"name":"read"}}`,
		`{"future_field":{"x":1}}`,
		`{"tool_calls":[{"id":"call-1"}]}`,
	}) {
		frame := strings.concatenate({"data: ", `{"choices":[{"delta":`, delta, `}]}`, "\n\n"}, context.temp_allocator)
		expect_fail(t, .OpenRouter, delta, {frame}, .UnsupportedCapability)
	}
}

// --- OpenAI ----------------------------------------------------------------------------

@(test)
openai_terminals_map_and_conflicts_fail :: proc(t: ^testing.T) {
	text := "data: " + `{"type":"response.output_text.delta","delta":"x"}` + "\n\n"
	incomplete := "data: " + `{"type":"response.incomplete","response":{"status":"incomplete"}}` + "\n\n"
	expect_stop(t, .OpenAi, "incomplete", {text, incomplete}, "max_tokens")
	expect_fail(t, .OpenAi, "incomplete with completed status", {text, "data: " + `{"type":"response.incomplete","response":{"status":"completed"}}` + "\n\n"})
	expect_fail(t, .OpenAi, "completed then incomplete", {text, "data: " + `{"type":"response.completed","response":{"status":"completed"}}` + "\n\n", incomplete})
	expect_fail(t, .OpenAi, "non string delta", {"data: " + `{"type":"response.output_text.delta","delta":7}` + "\n\n"})
}

// --- Cursor API ------------------------------------------------------------------------

@(test)
cursor_api_emits_one_snapshot_from_one_complete_object :: proc(t: ^testing.T) {
	e: Env
	body := `{"id":"bc_1","status":"CREATING","latestRunId":"","url":"https://cursor.com/a/bc_1"}`
	out := run_vendor(&e, .CursorApi, {body[:20], body[20:]})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "id: bc_1, status: CREATING, url: https://cursor.com/a/bc_1")
	testing.expect_value(t, out.result.vendor_session_id, "bc_1")
	testing.expect_value(t, out.result.stop_reason, "end_turn")
	testing.expect_value(t, out.result.usage.present, bit_set[agent.Usage_Field]{})
	testing.expect_value(t, len(e.events), 1)
	testing.expect_value(t, e.events[0].kind, agent.Event_Kind.ResponseSnapshot)
	testing.expect_value(t, e.fake.target, "https://api.cursor.com/v0/agents")
	finish(&out, &e)

	out = run_vendor(&e, .CursorApi, {`{"id":"bc_2","result":"done"}`})
	testing.expect_value(t, out.result.result_text, "done")
	finish(&out, &e)

	expect_fail(t, .CursorApi, "array", {`[1]`})
	expect_fail(t, .CursorApi, "trailing data", {`{"id":"a","result":"x"} {}`})
	expect_fail(t, .CursorApi, "duplicate keys", {`{"id":"a","id":"b","result":"x"}`})
	expect_fail(t, .CursorApi, "partial object", {`{"id":"a","result":"x"`})
	expect_fail(t, .CursorApi, "result not a string", {`{"result":5}`})
	expect_fail(t, .CursorApi, "empty body", {})
	expect_fail(t, .CursorApi, "empty object", {`{}`}, .EmptyResponse)

	// One byte over 65,536 fails, exactly 65,536 is accepted.
	pad := strings.repeat("a", CURSOR_RESPONSE_LIMIT - len(`{"result":""}`), context.temp_allocator)
	exact := strings.concatenate({`{"result":"`, pad, `"}`}, context.temp_allocator)
	testing.expect_value(t, len(exact), CURSOR_RESPONSE_LIMIT)
	out = run_vendor(&e, .CursorApi, {exact})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
	finish(&out, &e)
	over := strings.concatenate({exact, " "}, context.temp_allocator)
	expect_fail(t, .CursorApi, "over limit", {over})

	// HTTP statuses keep their number.
	out = run_vendor(&e, .CursorApi, {}, 429)
	testing.expect_value(t, out.err.code, i64(429))
	testing.expect(t, !out.err.unknown_outcome)
	finish(&out, &e)
	free_all(context.temp_allocator)
}

@(test)
cursor_api_settings_keep_false_distinct_from_absent :: proc(t: ^testing.T) {
	e: Env
	env_init(&e, .CursorApi, 200, []string{`{"result":"ok"}`})
	e.opts.cursor = Cursor_Settings {
		repository_url         = "https://github.com/o/r",
		starting_ref           = "main",
		work_on_current_branch = .False,
		auto_create_pr         = .True,
	}
	out := env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, e.fake.body, `{"autoCreatePr":true,"model":"model-a","prompt":{"text":"hi"},"repos":[{"startingRef":"main","url":"https://github.com/o/r"}],"workOnCurrentBranch":false}`)
	finish(&out, &e)

	env_init(&e, .CursorApi, 200, []string{`{"result":"ok"}`})
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, e.fake.body, `{"model":"model-a","prompt":{"text":"hi"}}`)
	finish(&out, &e)

	// Cursor does not require a model, and refuses images, search and reuse.
	env_init(&e, .CursorApi, 200, []string{`{"result":"ok"}`})
	cfg := env_config(&e)
	cfg.model = ""
	out = env_run(&e, cfg, agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, e.fake.body, `{"prompt":{"text":"hi"}}`)
	finish(&out, &e)

	env_init(&e, .CursorApi, 200, []string{`{"result":"ok"}`})
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi", images = []agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, e.fake.sends, 0)
	finish(&out, &e)

	env_init(&e, .CursorApi, 200, []string{`{"result":"ok"}`})
	e.opts.web_search = true
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "hi"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, e.fake.sends, 0)
	finish(&out, &e)
}

// --- request shapes --------------------------------------------------------------------

@(test)
openai_request_is_sorted_escaped_and_model_override_wins :: proc(t: ^testing.T) {
	e: Env
	env_init(&e, .OpenAi, 200, []string{"data: " + `{"type":"response.completed","response":{"status":"completed"}}` + "\n\n"})
	e.opts.web_search = true
	cfg := env_config(&e)
	cfg.system_prompt = "sys \"q\""
	cfg.vendor_session_id = "resp_0"
	input := agent.Turn_Input {
		prompt         = "a\"b\n é\x01",
		model_override = "model-b",
		images         = []agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}},
	}
	out := env_run(&e, cfg, input)
	// The completed event carries no text, so the agent reports an empty response.
	testing.expect_value(t, out.err.kind, agent.Error_Kind.EmptyResponse)
	want := `{"input":[{"content":[{"text":"a\"b\n é\u0001","type":"input_text"},{"image_url":"data:image/png;base64,QUJD","type":"input_image"}],"role":"user"}],"instructions":"sys \"q\"","model":"model-b","previous_response_id":"resp_0","stream":true,"tools":[{"type":"web_search"}]}`
	testing.expect_value(t, e.fake.body, want)
	testing.expect_value(t, e.fake.target, "https://api.openai.com/v1/responses")
	testing.expect_value(t, e.fake.media_type, JSON_MEDIA_TYPE)
	testing.expect_value(t, e.fake.version, "")
	testing.expect_value(t, e.fake.provider, "openai")
	testing.expect_value(t, e.fake.destination, Destination.Public)
	testing.expect_value(t, e.fake.base, "https://api.openai.com/v1")
	finish(&out, &e)

	// An empty override falls back to the session model, and tools are absent.
	env_init(&e, .OpenAi, 200, []string{})
	out = env_run(&e, env_config(&e), agent.Turn_Input{prompt = "x", model_override = ""})
	testing.expect_value(t, e.fake.body, `{"input":[{"content":[{"text":"x","type":"input_text"}],"role":"user"}],"model":"model-a","stream":true}`)
	finish(&out, &e)

	// Resume is an OpenAI feature only.
	env_init(&e, .Anthropic, 200, []string{})
	cfg = env_config(&e)
	cfg.vendor_session_id = "x"
	out = env_run(&e, cfg, agent.Turn_Input{prompt = "x"})
	testing.expect_value(t, out.err.kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, e.fake.sends, 0)
	finish(&out, &e)

	// A model that is a dot segment or breaks the shared rule is refused before sending.
	for model in ([?]string{".", "..", "a b", "-x", "é"}) {
		env_init(&e, .Gemini, 200, []string{})
		cfg = env_config(&e)
		cfg.model = model
		out = env_run(&e, cfg, agent.Turn_Input{prompt = "x"})
		testing.expectf(t, out.err.kind == .InvalidParams && e.fake.sends == 0, "gemini model %q", model)
		finish(&out, &e)
	}

	// Every other model is one percent-encoded path segment.
	for row in ([?][2]string{
		{"a/b", "a%2Fb"},
		{"a?b", "a%3Fb"},
		{"m:x", "m%3Ax"},
		{"a%2fb", "a%252fb"},
	}) {
		env_init(&e, .Gemini, 200, []string{})
		cfg = env_config(&e)
		cfg.model = row[0]
		out = env_run(&e, cfg, agent.Turn_Input{prompt = "x"})
		target := strings.concatenate({"https://generativelanguage.googleapis.com/v1beta/models/", row[1], ":streamGenerateContent?alt=sse"}, context.temp_allocator)
		testing.expectf(t, e.fake.sends == 1 && e.fake.target == target, "gemini model %q: %q", row[0], e.fake.target)
		finish(&out, &e)
	}
}

@(test)
access_levels_above_locked_are_refused_before_sending :: proc(t: ^testing.T) {
	for level in ([?]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}) {
		e: Env
		env_init(&e, .OpenAi, 200, []string{})
		cfg := env_config(&e)
		cfg.access = level
		out := env_run(&e, cfg, agent.Turn_Input{prompt = "x"})
		testing.expect_value(t, out.err.kind, agent.Error_Kind.UnsupportedCapability)
		testing.expect_value(t, e.fake.sends, 0)
		finish(&out, &e)
	}
}
