package agent

import "core:mem"
import "core:strings"
import "core:testing"

// --- recording driver (independent of the scripted driver) ----------------------------

Probe :: struct {
	opens, prompts, closes: int,
	cfg:                    Session_Config,
	input:                  Turn_Input,
	attempt:                u32,
	handle_seen:            rawptr,
	emit_result:            bool,
}

probe_open :: proc(ctx: rawptr, config: Session_Config, cancel: Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: Agent_Error) {
	p := (^Probe)(ctx)
	p.opens += 1
	p.cfg = config
	return p, {}
}

probe_prompt :: proc(
	handle: rawptr,
	input: Turn_Input,
	attempt: u32,
	sink: Event_Sink,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	result: Turn_Result,
	err: Agent_Error,
) {
	p := (^Probe)(handle)
	p.prompts += 1
	p.input = input
	p.attempt = attempt
	p.handle_seen = handle
	if p.emit_result {
		sink.emit(sink.ctx, Event{kind = .TextDelta, text = "hi"})
	}
	return {}, {}
}

probe_close :: proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error {
	p := (^Probe)(handle)
	p.closes += 1
	return {}
}

probe_driver :: proc(p: ^Probe) -> Driver {
	return Driver{ctx = p, open = probe_open, prompt = probe_prompt, close = probe_close}
}

// --- validation ------------------------------------------------------------------------

@(private = "file")
expect_rejected :: proc(t: ^testing.T, cfg: Session_Config, input: Turn_Input, want: Error_Kind, what: string) {
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator, input)
	testing.expectf(t, out.err.kind == want, "%s: kind %v, want %v", what, out.err.kind, want)
	testing.expectf(t, script.opens == 0 && script.prompts == 0 && script.closes == 0, "%s: callbacks ran", what)
	testing.expectf(t, out.attempts == 0, "%s: attempts %d", what, out.attempts)
	testing.expectf(t, len(r.kinds) == 0, "%s: events delivered", what)
	free_outcome(&out, context.allocator)
	rec_free(&r)
}

@(test)
test_validation_rejects_before_open :: proc(t: ^testing.T) {
	good := default_config(.Codex)
	in_ := simple_input()

	c := good
	c.protocol_version = "2.0"
	expect_rejected(t, c, in_, .UnsupportedProtocolVersion, "version")
	c.protocol_version = ""
	expect_rejected(t, c, in_, .UnsupportedProtocolVersion, "empty version")

	c = good
	c.vendor = Vendor(99)
	expect_rejected(t, c, in_, .InvalidParams, "vendor")

	c = good
	c.tool_policy = .WebSearch
	expect_rejected(t, c, in_, .UnsupportedCapability, "web search policy")
	c.tool_policy = .ShellReadonly
	expect_rejected(t, c, in_, .UnsupportedCapability, "shell policy")
	c.tool_policy = Tool_Policy(77)
	expect_rejected(t, c, in_, .UnsupportedCapability, "unknown policy")

	c = good
	c.permissions = .Ask
	expect_rejected(t, c, in_, .UnsupportedCapability, "permissions")
	c = good
	c.web_search = true
	expect_rejected(t, c, in_, .UnsupportedCapability, "web_search flag")

	c = good
	c.env = []Env_Entry{{"A", "1"}, {"A", "2"}}
	expect_rejected(t, c, in_, .InvalidParams, "duplicate env")
	c = good
	c.extra_env = []Env_Entry{{"", "1"}}
	expect_rejected(t, c, in_, .InvalidParams, "empty env name")
	c = good
	c.extra_env = []Env_Entry{{"a", "1"}, {"A", "2"}} // names are case sensitive: valid
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	ok_out := run_scripted(&script, c, &r, Cancel{}, context.allocator)
	testing.expect_value(t, ok_out.err.kind, Error_Kind.None)
	free_outcome(&ok_out, context.allocator)
	rec_free(&r)

	expect_rejected(t, good, Turn_Input{prompt = "  \t\n"}, .InvalidParams, "blank prompt")
	expect_rejected(t, good, Turn_Input{prompt = ""}, .InvalidParams, "empty prompt")
	bad_images := []Image_Input{{mime_type = "", data_base64 = "AAAA"}}
	expect_rejected(t, good, Turn_Input{prompt = "x", images = bad_images}, .InvalidParams, "no mime")
	bad_images2 := []Image_Input{{mime_type = "image/png"}}
	expect_rejected(t, good, Turn_Input{prompt = "x", images = bad_images2}, .InvalidParams, "no data")
	expect_rejected(t, good, Turn_Input{prompt = "x", effort_override = Effort(50)}, .InvalidParams, "effort")
}

@(test)
test_missing_callbacks_are_invalid_params :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	for which in 0 ..< 3 {
		p: Probe
		d := probe_driver(&p)
		switch which {
		case 0:
			d.open = nil
		case 1:
			d.prompt = nil
		case 2:
			d.close = nil
		}
		r: Recorder
		rec_init(&r)
		out := run_turn(d, cfg, simple_input(), rec_sink(&r), Cancel{}, context.allocator)
		testing.expect_value(t, out.err.kind, Error_Kind.InvalidParams)
		testing.expect_value(t, p.opens + p.prompts + p.closes, 0)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_probe_sees_exact_inputs_and_clamped_policy :: proc(t: ^testing.T) {
	cfg := default_config(.Anthropic)
	cfg.retry = Retry_Policy{max(u32), max(u64), 5}
	cfg.model = "claude-x"
	cfg.system_prompt = "be brief"
	cfg.effort = .High
	images := []Image_Input{{mime_type = "image/png", data_base64 = "AAAA", local_path = "/tmp/a.png"}, {mime_type = "image/jpeg", local_path = "/tmp/b.jpg"}}
	schema := `{"type":"object"}`
	input := Turn_Input {
		prompt             = "",
		images             = images,
		output_schema_json = schema,
		model_override     = "other",
		effort_override    = .None,
	}
	p: Probe
	p.emit_result = true
	r: Recorder
	rec_init(&r)
	out := run_turn(probe_driver(&p), cfg, input, rec_sink(&r), Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)

	testing.expect_value(t, out.err.kind, Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "hi")
	testing.expect_value(t, p.opens, 1)
	testing.expect_value(t, p.prompts, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.attempt, u32(1))
	testing.expect(t, p.handle_seen == rawptr(&p))
	// Clamped policy at open; everything else untouched.
	testing.expect_value(t, p.cfg.retry, Retry_Policy{10, 60000, 60000})
	testing.expect_value(t, p.cfg.model, "claude-x")
	testing.expect_value(t, p.cfg.effort, Effort.High)
	testing.expect_value(t, p.cfg.tool_policy, Tool_Policy.NoTools)
	// Inputs are borrowed, not copied, and keep their order.
	testing.expect(t, raw_data(p.input.images) == raw_data(images))
	testing.expect(t, raw_data(p.input.output_schema_json) == raw_data(schema))
	testing.expect_value(t, p.input.model_override, "other")
	testing.expect_value(t, p.input.effort_override, Effort.None)
	testing.expect_value(t, len(p.input.images), 2)
	testing.expect_value(t, p.input.images[0].local_path, "/tmp/a.png")
	testing.expect_value(t, p.input.images[1].mime_type, "image/jpeg")
	testing.expect_value(t, len(r.kinds), 1)
}

// --- stream ----------------------------------------------------------------------------

@(test)
test_stream_snapshot_thinking_usage_and_fallback :: proc(t: ^testing.T) {
	cfg := default_config(.Gemini)
	steps := [?]Script_Step {
		st_emit(.TextDelta, "a"),
		st_emit(.ResponseSnapshot, "full"),
		st_emit(.ThinkingDelta, "hm"),
		st_emit(.TextDelta, "!"),
		st_usage(Usage{present = {.Input}, input_tokens = 3}),
		st_finish(Turn_Result{result_text = "  \n"}),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)

	testing.expect_value(t, out.err.kind, Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "full!")
	testing.expect_value(t, len(r.kinds), 5)
	want_kinds := [5]Event_Kind{.TextDelta, .ResponseSnapshot, .ThinkingDelta, .TextDelta, .Usage}
	for k, i in want_kinds {
		if i < len(r.kinds) {
			testing.expect_value(t, r.kinds[i], k)
		}
	}
	testing.expect_value(t, rec_join(&r, {.ThinkingDelta}), "hm")
	testing.expect(t, !strings.contains(out.result.result_text, "hm"))
	testing.expect_value(t, out.result.usage.present, bit_set[Usage_Field]{.Input})
	testing.expect_value(t, out.result.usage.input_tokens, u64(3))
	testing.expect(t, .Total not_in out.result.usage.present)
	testing.expect_value(t, out.attempts, u32(1))
	testing.expect_value(t, script.closes, 1)
	free_all(context.temp_allocator)
}

@(test)
test_explicit_final_wins_and_keeps_zero_usage :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	steps := [?]Script_Step {
		st_emit(.TextDelta, "streamed"),
		st_usage(Usage{present = {.Output}, output_tokens = 9}),
		st_finish(
			Turn_Result {
				result_text = " final \n",
				vendor_session_id = "sess-1",
				stop_reason = "end_turn",
				usage = Usage{present = {.Total}, total_tokens = 0},
			},
		),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.result.result_text, " final \n")
	testing.expect_value(t, out.result.vendor_session_id, "sess-1")
	testing.expect_value(t, out.result.stop_reason, "end_turn")
	// Final usage wins over the last event, including a reported zero.
	testing.expect_value(t, out.result.usage.present, bit_set[Usage_Field]{.Total})
	testing.expect_value(t, out.result.usage.total_tokens, u64(0))
}

@(test)
test_empty_reply_fails_and_closes :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	steps := [?]Script_Step {
		st_emit(.ThinkingDelta, "only thinking"),
		st_emit(.Warning, "w"),
		st_finish({}),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.EmptyResponse)
	testing.expect_value(t, out.result, Turn_Result{})
	testing.expect_value(t, script.closes, 1)
	testing.expect_value(t, out.attempts, u32(1))
}

@(test)
test_nil_sink_discards_but_accumulates :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	steps := [?]Script_Step{st_emit(.TextDelta, "kept"), st_finish({})}
	script := Script {
		steps = steps[:],
	}
	out := run_turn(scripted_driver(&script), cfg, simple_input(), Event_Sink{}, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	testing.expect_value(t, out.result.result_text, "kept")
}

// --- open / close ------------------------------------------------------------------------

@(test)
test_open_failure_has_no_handle_and_no_close :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	script := Script {
		open_error = Agent_Error{kind = .Process, code = 2, message = "spawn failed"},
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.Process)
	testing.expect_value(t, out.err.message, "spawn failed")
	testing.expect_value(t, out.err.code, i64(2))
	testing.expect_value(t, script.opens, 1)
	testing.expect_value(t, script.prompts, 0)
	testing.expect_value(t, script.closes, 0)
	testing.expect_value(t, out.attempts, u32(0))
}

@(test)
test_open_conversation_refusal_reaches_outcome :: proc(t: ^testing.T) {
	script := Script{open_error = {kind = .Codex, code = -32601, conversation_refused = true}}
	out := run_turn(scripted_driver(&script), default_config(.Codex), simple_input(), {}, {}, context.allocator)
	defer free_outcome(&out, context.allocator)
	testing.expect(t, out.err.conversation_refused)
	testing.expect(t, !out.err.unknown_outcome)
	testing.expect_value(t, out.attempts, u32(0))
}

NilHandle :: struct {
	closes: int,
}

nil_open :: proc(ctx: rawptr, config: Session_Config, cancel: Cancel, scratch: mem.Allocator) -> (rawptr, Agent_Error) {
	(^NilHandle)(ctx).closes += 0
	return nil, {}
}

nil_close :: proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error {
	return {}
}

@(test)
test_nil_handle_is_a_protocol_error :: proc(t: ^testing.T) {
	h: NilHandle
	d := Driver {
		ctx    = &h,
		open   = nil_open,
		prompt = probe_prompt,
		close  = nil_close,
	}
	out := run_turn(d, default_config(.Codex), simple_input(), Event_Sink{}, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	testing.expect_value(t, out.err.kind, Error_Kind.Protocol)
	testing.expect_value(t, out.attempts, u32(0))
}

@(test)
test_close_failure_is_separate_from_primary_outcome :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	{
		steps := [?]Script_Step{st_emit(.TextDelta, "ok"), st_finish({})}
		script := Script {
			steps       = steps[:],
			close_error = Agent_Error{kind = .CloseTimeout, message = "slow close"},
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, out.err.kind, Error_Kind.None)
		testing.expect_value(t, out.result.result_text, "ok")
		testing.expect_value(t, out.close_error.kind, Error_Kind.CloseTimeout)
		testing.expect_value(t, out.close_error.message, "slow close")
		testing.expect_value(t, rec_count(&r, .Warning), 1)
		testing.expect_value(t, script.closes, 1)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
	{
		steps := [?]Script_Step{st_fail(Agent_Error{kind = .Process, code = 9, message = "crashed"})}
		script := Script {
			steps       = steps[:],
			close_error = Agent_Error{kind = .CloseTimeout},
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, out.err.kind, Error_Kind.Process)
		testing.expect_value(t, out.err.code, i64(9))
		testing.expect_value(t, out.close_error.kind, Error_Kind.CloseTimeout)
		testing.expect_value(t, rec_count(&r, .Warning), 1)
		testing.expect_value(t, script.closes, 1)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_exhausted_and_reused_scripts_fail_deterministically :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	script := Script{}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	testing.expect_value(t, out.err.kind, Error_Kind.Internal)
	testing.expect_value(t, script.closes, 1)
	free_outcome(&out, context.allocator)

	out2 := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	testing.expect_value(t, out2.err.kind, Error_Kind.Internal)
	testing.expect_value(t, out2.err.message, "script already opened")
	testing.expect_value(t, script.opens, 2)
	testing.expect_value(t, script.closes, 1) // the failed second open acquired nothing
	free_outcome(&out2, context.allocator)
	rec_free(&r)
}

// --- retry -----------------------------------------------------------------------------

@(test)
test_retry_boundaries_and_virtual_time :: proc(t: ^testing.T) {
	policies := [?]Retry_Policy {
		{0, 100, 250},
		{1, 100, 250},
		{2, 500, 4000},
		{10, 100, 250},
		{11, 100, 250},
		{max(u32), max(u64), max(u64)},
		{5, 5000, 100},
		{4, 0, 0},
	}
	for p in policies {
		steps: [12]Script_Step
		for i in 0 ..< len(steps) {
			steps[i] = st_fail(TRANSIENT)
		}
		script := Script {
			steps = steps[:],
		}
		cfg := default_config(.Codex)
		cfg.retry = p
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		a := clamp_retry(p).max_attempts
		testing.expectf(t, out.err.kind == .Transport, "%v: kind %v", p, out.err.kind)
		testing.expectf(t, out.attempts == a, "%v: attempts %d want %d", p, out.attempts, a)
		testing.expectf(t, script.prompts == int(a), "%v: prompts %d", p, script.prompts)
		want_wait := expected_wait_total(p, int(a) - 1)
		testing.expectf(t, script.elapsed_ms == want_wait, "%v: waited %d want %d", p, script.elapsed_ms, want_wait)
		testing.expectf(t, script.closes == 1 && script.opens == 1, "%v: open/close", p)
		testing.expect_value(t, out.err.code, i64(503))
		testing.expect_value(t, out.err.message, "busy")
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_default_policy_waits_once_for_500ms :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	steps := [?]Script_Step{st_fail(TRANSIENT), st_emit(.TextDelta, "ok"), st_finish({})}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.None)
	testing.expect_value(t, out.attempts, u32(2))
	testing.expect_value(t, script.prompts, 2)
	testing.expect_value(t, script.elapsed_ms, u64(500))
	testing.expect_value(t, out.result.result_text, "ok")
	testing.expect_value(t, len(r.kinds), 1) // the failed attempt left no output
}

@(test)
test_no_retry_for_permanent_unknown_or_after_events :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	cfg.retry = Retry_Policy{5, 10, 10}
	cases := [4][]Script_Step {
		{st_fail(Agent_Error{kind = .Transport, retryable = false}), st_finish(Turn_Result{result_text = "no"})},
		{st_fail(Agent_Error{kind = .Transport, retryable = true, unknown_outcome = true}), st_finish(Turn_Result{result_text = "no"})},
		{st_emit(.TextDelta, "partial"), st_fail(TRANSIENT), st_finish(Turn_Result{result_text = "no"})},
		{st_emit(.Warning, "w"), st_fail(TRANSIENT), st_finish(Turn_Result{result_text = "no"})},
	}
	for steps, i in cases {
		script := Script {
			steps = steps,
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expectf(t, out.err.kind == .Transport, "case %d: %v", i, out.err.kind)
		testing.expectf(t, out.attempts == 1 && script.prompts == 1, "case %d attempts %d", i, out.attempts)
		testing.expectf(t, script.elapsed_ms == 0, "case %d waited", i)
		testing.expectf(t, script.closes == 1, "case %d closes", i)
		if i == 1 {
			testing.expect(t, out.err.unknown_outcome)
		}
		testing.expect_value(t, out.result, Turn_Result{})
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_retry_never_applies_to_non_transport_kinds :: proc(t: ^testing.T) {
	kinds := [?]Error_Kind{.Process, .Protocol, .Codex, .Internal, .InvalidParams, .CloseTimeout}
	for k in kinds {
		steps := [?]Script_Step{st_fail(Agent_Error{kind = k, retryable = true}), st_finish(Turn_Result{result_text = "no"})}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator)
		testing.expectf(t, out.err.kind == k && out.attempts == 1, "kind %v", k)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

// --- cancellation ----------------------------------------------------------------------

@(test)
test_pre_cancel_makes_no_calls :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	flag := Cancel_Flag {
		set        = true,
		trip_after = -1,
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, default_config(.Codex), &r, flag_cancel(&flag), context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, script.opens + script.prompts + script.closes, 0)
	testing.expect_value(t, out.attempts, u32(0))
	testing.expect_value(t, len(r.kinds), 0)
}

@(test)
test_cancel_during_open_closes_once_without_prompt :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	// Poll 1 precedes open, poll 2 follows it.
	flag := Cancel_Flag {
		trip_after = 1,
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, default_config(.Codex), &r, flag_cancel(&flag), context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, script.opens, 1)
	testing.expect_value(t, script.prompts, 0)
	testing.expect_value(t, script.closes, 1)
}

@(test)
test_cancel_just_before_success_discards_result :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	// Polls: before open, after open, before prompt, then the completion check.
	flag := Cancel_Flag {
		trip_after = 3,
	}
	g: Leak_Guard
	a := leak_begin(&g)
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, default_config(.Codex), &r, flag_cancel(&flag), a)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, out.result, Turn_Result{})
	testing.expect_value(t, script.prompts, 1)
	testing.expect_value(t, script.closes, 1)
	free_outcome(&out, a)
	leak_end(t, &g, "late cancel")
	rec_free(&r)
}

@(test)
test_cancel_during_backoff_stops_retries :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_fail(TRANSIENT), st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	// Polls: before open, after open, before prompt, after the failed prompt, then in wait.
	flag := Cancel_Flag {
		trip_after = 4,
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, default_config(.Codex), &r, flag_cancel(&flag), context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, script.prompts, 1)
	testing.expect_value(t, script.closes, 1)
	testing.expect_value(t, script.cursor, 1) // the success step was never consumed
}

@(test)
test_false_sink_cancels_without_retry_or_more_output :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_emit(.TextDelta, "x"), st_emit(.TextDelta, "y"), st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r, 1)
	out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, len(r.kinds), 1)
	testing.expect_value(t, script.cursor, 1)
	testing.expect_value(t, script.prompts, 1)
	testing.expect_value(t, script.closes, 1)
	testing.expect_value(t, out.result, Turn_Result{})
}

IgnoreSink :: struct {
	attempts_after_stop: int,
}

// A driver that ignores a false emit: the core must reject further emits itself.
ignoring_prompt :: proc(
	handle: rawptr,
	input: Turn_Input,
	attempt: u32,
	sink: Event_Sink,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	result: Turn_Result,
	err: Agent_Error,
) {
	p := (^Probe)(handle)
	p.prompts += 1
	for _ in 0 ..< 5 {
		if !sink.emit(sink.ctx, Event{kind = .TextDelta, text = "z"}) {
			p.attempt += 1 // counts rejected emits
		}
	}
	return Turn_Result{result_text = "done"}, {}
}

@(test)
test_core_rejects_emits_after_stop :: proc(t: ^testing.T) {
	p: Probe
	d := probe_driver(&p)
	d.prompt = ignoring_prompt
	r: Recorder
	rec_init(&r, 2)
	out := run_turn(d, default_config(.Codex), simple_input(), rec_sink(&r), Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, len(r.kinds), 2)
	testing.expect_value(t, p.attempt, u32(4)) // 5 emits, the 2nd stopped the sink, 3 more rejected + that one
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, p.closes, 1)
}

// --- allocation --------------------------------------------------------------------------

@(private = "file")
alloc_scenario :: proc(a: mem.Allocator, r: ^Recorder) -> Outcome {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	cfg.extra_env = []Env_Entry{{"X", "zz"}}
	steps := [?]Script_Step {
		st_emit(.TextDelta, "a sk-abc"),
		st_emit(.ThinkingDelta, "t"),
		st_emit(.ResponseSnapshot, "snap sk-abcdef123456 zz"),
		st_emit(.TextDelta, " tail sk-"),
		st_usage(Usage{present = {.Input}, input_tokens = 1}),
		st_finish(Turn_Result{vendor_session_id = "sid", stop_reason = "end"}),
	}
	script := Script {
		steps       = steps[:],
		close_error = Agent_Error{kind = .CloseTimeout, message = "late"},
	}
	return run_turn(scripted_driver(&script), cfg, simple_input(), rec_sink(r), Cancel{}, a)
}

@(test)
test_allocation_failure_sweep_never_leaks :: proc(t: ^testing.T) {
	succeeded := 0
	oom := 0
	for fail_from in 0 ..< 400 {
		g: Leak_Guard
		a := leak_begin(&g, fail_from)
		r: Recorder
		rec_init(&r)
		out := alloc_scenario(a, &r)
		#partial switch out.err.kind {
		case .None:
			succeeded += 1
			testing.expect_value(t, out.result.result_text, "snap [redacted] [redacted] tail sk-")
			testing.expect_value(t, out.result.vendor_session_id, "sid")
			testing.expect_value(t, out.result.stop_reason, "end")
		case .OutOfMemory:
			oom += 1
			testing.expect_value(t, out.err.message, "")
			testing.expect_value(t, out.result, Turn_Result{})
		case .Cancelled:
			// A failed event copy surfaces through the sink path as cancellation of the driver.
			oom += 1
		case:
			testing.expectf(t, false, "fail_from %d: unexpected %v", fail_from, out.err.kind)
		}
		free_outcome(&out, a)
		leak_end(t, &g, "sweep")
		rec_free(&r)
	}
	testing.expect(t, succeeded > 0, "the unconstrained run must succeed")
	testing.expect(t, oom > 0, "some early failure must be injected")
}

@(test)
test_long_streams_and_repeated_turns_are_stable :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", "abcdefghij"}}
	N :: 3000
	steps := make([]Script_Step, N + 1)
	defer delete(steps)
	for i in 0 ..< N {
		steps[i] = st_emit(.TextDelta, "abcdefghij")
	}
	steps[N] = st_finish({})
	g: Leak_Guard
	a := leak_begin(&g)
	for _ in 0 ..< 3 {
		script := Script {
			steps = steps,
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, a)
		testing.expect_value(t, out.err.kind, Error_Kind.None)
		testing.expect_value(t, len(r.kinds), N)
		// Streamed chunks each get a marker; the whole-answer scrub merges the
		// adjacent matches into one run.
		testing.expect_value(t, len(rec_join(&r, {.TextDelta})), N * len("[redacted]"))
		testing.expect_value(t, out.result.result_text, "[redacted]")
		free_all(context.temp_allocator)
		free_outcome(&out, a)
		rec_free(&r)
	}
	leak_end(t, &g, "long")
}

@(test)
test_machine_safe_after_every_run :: proc(t: ^testing.T) {
	// Exercises the machine on a scenario shaped like run_turn's retry path.
	m := machine_init(Retry_Policy{3, 10, 15})
	machine_start_open(&m)
	machine_open_done(&m, true)
	waits := [?]u64{10, 15}
	for w in waits {
		machine_start_prompt(&m)
		testing.expect_value(t, machine_prompt_done(&m, Prompt_Report{kind = .Transport, retryable = true}), Decision.Retry)
		testing.expect_value(t, m.next_wait_ms, w)
		machine_wait_done(&m)
		testing.expect(t, machine_safe(&m))
	}
	machine_start_prompt(&m)
	testing.expect_value(t, machine_prompt_done(&m, Prompt_Report{kind = .Transport, retryable = true}), Decision.Failed)
	machine_start_close(&m)
	machine_close_done(&m, false)
	testing.expect(t, machine_safe(&m))
	testing.expect(t, m.close_failed)
	testing.expect_value(t, m.attempts, u32(3))
	testing.expect_value(t, m.waits, u32(2))
}

// --- access levels and tool outcomes -------------------------------------------------

@(test)
test_access_levels_reach_the_driver :: proc(t: ^testing.T) {
	levels := [?]Access_Level{.Locked, .ReadOnly, .WorkspaceWrite, .DangerFullAccess}
	for level, i in levels {
		cfg := default_config(.Codex)
		cfg.access = level
		p: Probe
		p.emit_result = true
		r: Recorder
		rec_init(&r)
		out := run_turn(probe_driver(&p), cfg, simple_input(), rec_sink(&r), Cancel{}, context.allocator)
		testing.expect_value(t, out.err.kind, Error_Kind.None)
		testing.expect_value(t, int(p.cfg.access), i)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
	bad := default_config(.Codex)
	bad.access = Access_Level(4)
	expect_rejected(t, bad, simple_input(), .InvalidParams, "access level")
}

@(test)
test_access_level_ids :: proc(t: ^testing.T) {
	levels := [?]Access_Level{.Locked, .ReadOnly, .WorkspaceWrite, .DangerFullAccess}
	ids := [?]string{"no-tools", "read-only", "workspace-write", "danger-full-access"}
	testing.expect_value(t, int(Access_Level.Locked), 0)
	for level, i in levels {
		testing.expect_value(t, access_level_id(level), ids[i])
		got, ok := parse_access_level(ids[i])
		testing.expect(t, ok)
		testing.expect_value(t, got, level)
	}
	testing.expect_value(t, access_level_id(Access_Level(4)), "")
	for bad in ([?]string{"", "Read-Only", "full"}) {
		_, ok := parse_access_level(bad)
		testing.expectf(t, !ok, "%q parsed", bad)
	}
}

@(test)
test_describe_config_names_only_unlocked_access :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	text, ok := describe_config(cfg, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, text, "Session_Config{vendor=codex protocol=1.0 model= executable= api_key_env= arguments=0 env=[] extra_env=[] tools=0 permissions=0 web_search=false retry=2}")
	free_string(text, context.allocator)
	cfg.access = .DangerFullAccess
	text, ok = describe_config(cfg, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, text, "Session_Config{vendor=codex protocol=1.0 model= executable= api_key_env= arguments=0 env=[] extra_env=[] tools=0 permissions=0 web_search=false access=danger-full-access retry=2}")
	free_string(text, context.allocator)
}

@(test)
test_tool_counts_survive_run_turn :: proc(t: ^testing.T) {
	counts := Tool_Counts{started = 3, finished = 2, failed = 1, denied = 1}
	steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok", tools = counts})}
	script := Script{steps = steps[:]}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.result.tools, counts)
}

@(private = "file")
expect_tool_outcome :: proc(t: ^testing.T, out: Outcome, kind: Error_Kind, started: u32, what: string) {
	testing.expectf(t, out.err.kind == kind, "%s: kind %v", what, out.err.kind)
	testing.expectf(t, out.err.unknown_outcome == (started > 0), "%s: unknown %v", what, out.err.unknown_outcome)
	testing.expectf(t, !out.err.retryable, "%s: retryable", what)
	testing.expectf(t, out.attempts == 1, "%s: attempts %d", what, out.attempts)
}

@(test)
test_core_failure_after_a_tool_is_unknown :: proc(t: ^testing.T) {
	for started in ([?]u32{0, 1}) {
		// (a) blank text.
		{
			steps := [?]Script_Step{st_finish(Turn_Result{tools = {started = started}})}
			script := Script{steps = steps[:]}
			r: Recorder
			rec_init(&r)
			out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator)
			expect_tool_outcome(t, out, .EmptyResponse, started, "empty")
			free_outcome(&out, context.allocator)
			rec_free(&r)
		}
		// (b) a token that trips after the driver's last poll.
		{
			steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok", tools = {started = started}})}
			script := Script{steps = steps[:]}
			flag := Cancel_Flag{trip_after = 3}
			r: Recorder
			rec_init(&r)
			out := run_scripted(&script, default_config(.Codex), &r, flag_cancel(&flag), context.allocator)
			expect_tool_outcome(t, out, .Cancelled, started, "late cancel")
			free_outcome(&out, context.allocator)
			rec_free(&r)
		}
	}
	// (c) a sink that refuses the final flush: the held tail is delivered only there.
	{
		cfg := default_config(.OpenAi)
		cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
		steps := [?]Script_Step{st_emit(.TextDelta, "sk-"), st_finish(Turn_Result{result_text = "ok", tools = {started = 1}})}
		script := Script{steps = steps[:]}
		r: Recorder
		rec_init(&r, 1)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, script.cursor, 2)
		expect_tool_outcome(t, out, .Cancelled, 1, "refused flush")
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
	// (d) a failing copy of the result.
	{
		copies := 0
		for fail_from in 0 ..< 400 {
			g: Leak_Guard
			a := leak_begin(&g, fail_from)
			steps := [?]Script_Step{st_finish(Turn_Result{result_text = "answer", vendor_session_id = "sid", stop_reason = "end", tools = {started = 1}})}
			script := Script{steps = steps[:]}
			r: Recorder
			rec_init(&r)
			out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, a)
			if out.err.kind == .OutOfMemory && script.cursor == 1 {
				copies += 1
				expect_tool_outcome(t, out, .OutOfMemory, 1, "copy failure")
			}
			free_outcome(&out, a)
			leak_end(t, &g, "tool copy sweep")
			rec_free(&r)
		}
		testing.expect(t, copies > 0, "no result copy failed")
	}
}
