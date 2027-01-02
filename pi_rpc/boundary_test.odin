package pi_rpc

// Encoding, admission and byte-bound vectors. The accept_count vectors mirror
// proofs/Bounds.lean at zero, the limit, the limit plus one and the u64 maximum.

import "core:mem"
import "core:strings"
import "core:testing"
import "../agent"
import "../wire"

@(test)
command_encoding_is_exact_and_escapes_separators :: proc(t: ^testing.T) {
	cases := [?]string{"", "plain", "quote\" back\\ nl\n cr\r tab\t bell\x07", "sep x y", "é€𝄞", "\x00\x1f"}
	for text in cases {
		frame, ok := encode_command(.Prompt, 7, text, context.allocator)
		testing.expect(t, ok)
		testing.expect_value(t, len(frame), command_size(.Prompt, 7, text))
		testing.expect_value(t, frame[len(frame) - 1], u8('\n'))
		body := string(frame[:len(frame) - 1])
		testing.expect(t, !strings.contains(body, "\n") && !strings.contains(body, " ") && !strings.contains(body, " "))
		delete(frame)
	}
	frame, _ := encode_command(.Prompt, 12, "a b\"", context.allocator)
	testing.expect_value(t, string(frame), "{\"type\":\"prompt\",\"id\":\"noko-12\",\"message\":\"a\\u2028b\\\"\"}\n")
	delete(frame)
	frame, _ = encode_command(.Get_State, 1, "", context.allocator)
	testing.expect_value(t, string(frame), "{\"type\":\"get_state\",\"id\":\"noko-1\"}\n")
	delete(frame)
	frame, _ = encode_command(.Set_Model, 2, "vendor/model", context.allocator)
	testing.expect_value(t, string(frame), "{\"type\":\"set_model\",\"id\":\"noko-2\",\"provider\":\"openrouter\",\"modelId\":\"vendor/model\"}\n")
	delete(frame)
	frame, _ = encode_command(.Abort, 4, "", context.allocator)
	testing.expect_value(t, string(frame), "{\"type\":\"abort\",\"id\":\"noko-4\"}\n")
	delete(frame)
	frame, _ = encode_command(.Dialog_Response, 0, "dialog-1", context.allocator)
	testing.expect_value(t, string(frame), "{\"type\":\"extension_ui_response\",\"id\":\"dialog-1\",\"cancelled\":true}\n")
	delete(frame)
	_, ok := encode_command(.Prompt, 1, "x", mem.Allocator{procedure = refuse_all})
	testing.expect(t, !ok)
}

@(test)
ids_format_and_count_digits :: proc(t: ^testing.T) {
	buf: [ID_BUF_BYTES]u8
	testing.expect_value(t, format_id(buf[:], 0), "noko-0")
	testing.expect_value(t, format_id(buf[:], 9), "noko-9")
	testing.expect_value(t, format_id(buf[:], 10), "noko-10")
	testing.expect_value(t, format_id(buf[:], max(u64)), "noko-18446744073709551615")
	testing.expect_value(t, uint_len(max(u64)), 20)
}

@(test)
model_and_tool_admission_follow_the_rust_policy :: proc(t: ^testing.T) {
	good := []string{"vendor/model", "a.b-c_d/e:f", "A/1", "v/m/x", "v/m;rm", "v//m"}
	for m in good {
		testing.expect(t, model_syntax(m))
	}
	bad := []string{"", "pi", "model", "/m", "v/", "-v/m", "v /m", "v/m\n", "v/é"}
	for m in bad {
		testing.expectf(t, !model_syntax(m) || m == "pi", "accepted %q", m)
	}
	o := Options{allowed_models = {"vendor/model"}}
	chosen, err := model_choice(&o, "vendor/model")
	testing.expect(t, err.kind == .None && chosen == "vendor/model")
	chosen, err = model_choice(&o, "")
	testing.expect(t, err.kind == .None && chosen == "")
	chosen, err = model_choice(&o, "pi")
	testing.expect(t, err.kind == .None && chosen == "")
	_, err = model_choice(&o, "vendor/other")
	testing.expect_value(t, err.kind, agent.Error_Kind.UnsupportedCapability)
	_, err = model_choice(&Options{allowed_models = {"-x/y"}}, "-x/y")
	testing.expect_value(t, err.kind, agent.Error_Kind.UnsupportedCapability)

	grant := []string{"bash", "read", "edit"}
	csv, ok := admit_tools(grant, {}, context.allocator)
	testing.expect(t, ok && csv == "")
	csv, ok = admit_tools(grant, {"edit", "bash", "bash"}, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, csv, "bash,edit")
	delete(csv)
	_, ok = admit_tools(grant, {"bash", "write"}, context.allocator)
	testing.expect(t, !ok)
	_, ok = admit_tools(grant, {"ba sh"}, context.allocator)
	testing.expect(t, !ok)
	_, ok = admit_tools({"ba sh", ""}, {""}, context.allocator)
	testing.expect(t, !ok)
	_, ok = admit_tools(nil, {"bash"}, context.allocator)
	testing.expect(t, !ok)
}

@(test)
argv_follows_the_policy_order :: proc(t: ^testing.T) {
	words: [ARGV_MAX]string
	n := build_argv(&words, "", "")
	expected := [?]string{"--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-context-files", "--no-mcp", "--no-approve", "--no-tools"}
	testing.expect_value(t, n, len(expected) + 1)
	for want, i in expected {
		testing.expect_value(t, words[i + 1], want)
	}
	n = build_argv(&words, "vendor/model", "")
	testing.expect_value(t, n, len(expected) + 5)
	testing.expect_value(t, words[n - 4], "--provider")
	testing.expect_value(t, words[n - 3], "openrouter")
	testing.expect_value(t, words[n - 2], "--model")
	testing.expect_value(t, words[n - 1], "vendor/model")
	n = build_argv(&words, "", "bash,read")
	testing.expect_value(t, words[n - 2], "--tools")
	testing.expect_value(t, words[n - 1], "bash,read")
}

pi_config :: proc() -> agent.Session_Config {
	c := agent.default_config(.PiRpc)
	c.accept_unproven_limits = true
	c.retry = {max_attempts = 1}
	return c
}

tools_args := []string{"--tools", "bash"}
env_a := []agent.Env_Entry{{"A", "b"}}
env_key := []agent.Env_Entry{{"OPENROUTER_API_KEY", "k"}}
env_other := []agent.Env_Entry{{"OTHER", "k"}}
env_key_synthetic := []agent.Env_Entry{{"OPENROUTER_API_KEY", "synthetic"}}
env_key_empty := []agent.Env_Entry{{"OPENROUTER_API_KEY", ""}}

@(test)
configuration_rejects_what_the_host_did_not_pin :: proc(t: ^testing.T) {
	o := Options{executable = "/bin/sh", working_dir = "/tmp", allowed_models = {"vendor/model"}}
	base := pi_config()
	testing.expect_value(t, validate_config(&o, base).kind, agent.Error_Kind.None)
	Case :: struct {
		edit: proc(c: ^agent.Session_Config),
		kind: agent.Error_Kind,
	}
	cases := [?]Case{
		{proc(c: ^agent.Session_Config) {c.executable = "/bin/sh"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.arguments = tools_args}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.working_dir = "/other"}, .InvalidParams},
		{proc(c: ^agent.Session_Config) {c.system_prompt = "x"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.base_url = "x"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.provider_name = "x"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.api_key_env = "K"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.effort = .Low}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.web_search = true}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.permissions = .Ask}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.tool_policy = .WebSearch}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.env = env_a}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.vendor_session_id = "s"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.session_reuse = true}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.retry = {max_attempts = 2}}, .InvalidParams},
		{proc(c: ^agent.Session_Config) {c.retry = {max_attempts = 1, initial_delay_ms = 5, max_delay_ms = 5}}, .InvalidParams},
		{proc(c: ^agent.Session_Config) {c.model = "vendor/other"}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.protocol_version = "0.9"}, .UnsupportedProtocolVersion},
		{proc(c: ^agent.Session_Config) {c.vendor = .Codex}, .InvalidParams},
		{proc(c: ^agent.Session_Config) {c.extra_env = env_key}, .UnsupportedCapability},
		{proc(c: ^agent.Session_Config) {c.extra_env = env_other}, .UnsupportedCapability},
	}
	for c, i in cases {
		cfg := base
		c.edit(&cfg)
		testing.expectf(t, validate_config(&o, cfg).kind == c.kind, "case %d", i)
	}
	// The credential grant is independent of the model grant and the reverse.
	granted := o
	granted.live_credential = true
	keyed := base
	keyed.extra_env = env_key_synthetic
	testing.expect_value(t, validate_config(&granted, keyed).kind, agent.Error_Kind.None)
	keyed.model = "pi"
	testing.expect_value(t, validate_config(&granted, keyed).kind, agent.Error_Kind.None)
	keyed.extra_env = env_key_empty
	testing.expect_value(t, validate_config(&granted, keyed).kind, agent.Error_Kind.UnsupportedCapability)
	ungranted := o
	ungranted.allowed_models = nil
	chosen := base
	chosen.model = "vendor/model"
	testing.expect_value(t, validate_config(&ungranted, chosen).kind, agent.Error_Kind.UnsupportedCapability)
	// Host authority itself must be absolute and clean.
	relative := o
	relative.executable = "pi"
	testing.expect_value(t, validate_config(&relative, base).kind, agent.Error_Kind.InvalidParams)
	dotted := o
	dotted.working_dir = "/a/../b"
	testing.expect_value(t, validate_config(&dotted, base).kind, agent.Error_Kind.InvalidParams)
}

@(test)
input_rejects_everything_but_text :: proc(t: ^testing.T) {
	testing.expect_value(t, validate_input({prompt = "hello"}).kind, agent.Error_Kind.None)
	testing.expect_value(t, validate_input({prompt = "hello", model_override = "m"}).kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, validate_input({prompt = "hello", output_schema_json = "{}"}).kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, validate_input({prompt = "hello", effort_override = .High}).kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, validate_input({prompt = "hello", images = {{mime_type = "image/png", data_base64 = "AA"}}}).kind, agent.Error_Kind.InvalidParams)
	testing.expect_value(t, validate_input({prompt = "bad\xff"}).kind, agent.Error_Kind.InvalidParams)
	big, _ := make([]u8, PROMPT_LIMIT + 1)
	defer delete(big)
	for &b in big {
		b = 'a'
	}
	testing.expect_value(t, validate_input({prompt = string(big)}).kind, agent.Error_Kind.InvalidParams)
	testing.expect_value(t, validate_input({prompt = string(big[:PROMPT_LIMIT])}).kind, agent.Error_Kind.None)
	// The largest prompt, escaped to six bytes per byte, still fits the budget.
	testing.expect(t, 6 * PROMPT_LIMIT + 1024 < COMMAND_LIMIT)
}

@(test)
accept_count_vectors_match_the_proof :: proc(t: ^testing.T) {
	cap := u64(100)
	used, ok := wire.accept_count(0, 0, cap)
	testing.expect(t, ok && used == 0)
	used, ok = wire.accept_count(0, cap, cap)
	testing.expect(t, ok && used == cap)
	used, ok = wire.accept_count(0, cap + 1, cap)
	testing.expect(t, !ok && used == 0)
	used, ok = wire.accept_count(cap, 0, cap)
	testing.expect(t, ok && used == cap)
	used, ok = wire.accept_count(cap, 1, cap)
	testing.expect(t, !ok && used == cap)
	used, ok = wire.accept_count(max(u64), 1, max(u64))
	testing.expect(t, !ok && used == max(u64))
	used, ok = wire.accept_count(max(u64) - 1, 1, max(u64))
	testing.expect(t, ok && used == max(u64))
	used, ok = wire.accept_count(5, max(u64), max(u64))
	testing.expect(t, !ok && used == 5)
}

// --- feed: framing, fragmentation and budgets -----------------------------------------

Collected :: struct {
	text:   [dynamic]u8,
	events: int,
}

collect :: proc(ctx: rawptr, e: agent.Event) -> bool {
	c := (^Collected)(ctx)
	if e.kind == .TextDelta {
		append(&c.text, ..transmute([]u8)e.text)
		c.events += 1
	}
	return true
}

Feed :: struct {
	turn:   Turn,
	handle: Handle,
	got:    Collected,
}

feed_begin :: proc(f: ^Feed) {
	f.turn.h = &f.handle
	f.turn.frame = make([]u8, FRAME_LIMIT)
	f.turn.text = make([dynamic]u8, 0, 0)
	f.got.text = make([dynamic]u8, 0, 0)
	wire.wipe_arena_init(&f.turn.tmp, context.allocator)
	f.turn.tmp_alloc = wire.wipe_arena_allocator(&f.turn.tmp)
	f.turn.sink = {ctx = &f.got, emit = collect}
	f.turn.m.phase = .Streaming
	f.turn.m.exposed = true
}

feed_end :: proc(f: ^Feed) {
	wire.wipe_arena_destroy(&f.turn.tmp)
	delete(f.turn.frame)
	delete(f.turn.text)
	delete(f.got.text)
}

@(test)
locked_echoed_user_content_is_inert_unless_it_contains_a_tool :: proc(t: ^testing.T) {
	for c in ([?]struct {message: string, kind: agent.Error_Kind}{
		{`{"role":"user","content":{"text":"echo"}}`, .None},
		{`{"role":"assistant","content":{"text":"echo"}}`, .Protocol},
		{`{"role":"user","content":[{"type":"toolCall"}]}`, .UnsupportedCapability},
	}) {
		for end in ([?]bool{false, true}) {
			f: Feed
			feed_begin(&f)
			defer feed_end(&f)
			f.handle.config.access = .Locked
			line := strings.concatenate({`{"type":"message_end","message":`, c.message, "}\n"}, context.temp_allocator)
			if end {
				line = strings.concatenate({`{"type":"agent_end","messages":[`, c.message, "]}\n"}, context.temp_allocator)
			}
			err := feed(&f.turn, transmute([]u8)line)
			testing.expectf(t, err.kind == c.kind, "%s: got %v, expected %v", line, err.kind, c.kind)
			testing.expect_value(t, f.got.events, 0)
			if c.kind == .None {
				testing.expect(t, !f.turn.m.terminal && f.turn.m.ended == end)
			}
		}
	}
}

@(test)
fragmented_scalars_and_separators_reassemble_in_order :: proc(t: ^testing.T) {
	f: Feed
	feed_begin(&f)
	defer feed_end(&f)
	// Raw U+2028 and a four byte scalar inside the JSON string, delivered one byte at a time.
	line := "{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"a b\U0001D11Ez\"}}\n"
	for i in 0 ..< len(line) {
		err := feed(&f.turn, transmute([]u8)line[i:i + 1])
		testing.expect_value(t, err.kind, agent.Error_Kind.None)
	}
	testing.expect_value(t, string(f.turn.text[:]), "a b\U0001D11Ez")
	testing.expect_value(t, string(f.got.text[:]), "a b\U0001D11Ez")
	testing.expect_value(t, f.got.events, 1)
	testing.expect_value(t, f.turn.frames, 1)
	// CRLF is accepted; a CR in the middle of the payload is not.
	crlf := "{\"type\":\"agent_start\"}\r\n"
	testing.expect_value(t, feed(&f.turn, transmute([]u8)crlf).kind, agent.Error_Kind.None)
	// Two frames in one chunk are processed in order.
	pair := "{\"type\":\"agent_start\"}\n{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"!\"}}\n"
	testing.expect_value(t, feed(&f.turn, transmute([]u8)pair).kind, agent.Error_Kind.None)
	testing.expect_value(t, string(f.turn.text[:]), "a b\U0001D11Ez!")
}

@(test)
frame_budget_counts_the_cr_and_rejects_one_byte_more :: proc(t: ^testing.T) {
	f: Feed
	feed_begin(&f)
	defer feed_end(&f)
	filler, _ := make([]u8, FRAME_LIMIT + 2)
	defer delete(filler)
	for &b in filler {
		b = 'x'
	}
	// Exactly the limit parses as a frame (and is then rejected as JSON), not as an overflow.
	err := feed(&f.turn, filler[:FRAME_LIMIT])
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	err = feed(&f.turn, []u8{'\n'})
	testing.expect_value(t, err.message, "invalid pi RPC frame")
	// One byte more overflows before parsing.
	f.turn.frame_len = 0
	f.turn.counters = {}
	err = feed(&f.turn, filler[:FRAME_LIMIT + 1])
	testing.expect_value(t, err.message, "pi RPC output limit exceeded")
	// The optional CR is part of the payload budget.
	f.turn.frame_len = 0
	f.turn.counters = {}
	err = feed(&f.turn, filler[:FRAME_LIMIT - 1])
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	err = feed(&f.turn, []u8{'\r', '\n'})
	testing.expect_value(t, err.message, "invalid pi RPC frame")
	f.turn.frame_len = 0
	f.turn.counters = {}
	err = feed(&f.turn, filler[:FRAME_LIMIT])
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	err = feed(&f.turn, []u8{'\r'})
	testing.expect_value(t, err.message, "pi RPC output limit exceeded")
}

@(test)
stdout_total_and_frame_count_are_bounded_including_skipped_frames :: proc(t: ^testing.T) {
	f: Feed
	feed_begin(&f)
	defer feed_end(&f)
	skipped := "{\"type\":\"agent_start\"}\n"
	f.turn.counters.total = STDOUT_LIMIT - u64(len(skipped))
	testing.expect_value(t, feed(&f.turn, transmute([]u8)skipped).kind, agent.Error_Kind.None)
	testing.expect_value(t, f.turn.counters.total, u64(STDOUT_LIMIT))
	err := feed(&f.turn, transmute([]u8)skipped)
	testing.expect_value(t, err.message, "pi RPC output limit exceeded")
	f.turn.counters = {}
	f.turn.frames = FRAME_COUNT_LIMIT
	err = feed(&f.turn, transmute([]u8)skipped)
	testing.expect_value(t, err.message, "too many pi RPC frames")
	// A flood of skipped frames stays within one reusable arena.
	f.turn.frames = 0
	f.turn.counters = {}
	for _ in 0 ..< 1000 {
		testing.expect_value(t, feed(&f.turn, transmute([]u8)skipped).kind, agent.Error_Kind.None)
	}
	testing.expect_value(t, len(f.turn.tmp.blocks), 1)
}

@(test)
oversized_display_and_late_events_are_rejected :: proc(t: ^testing.T) {
	f: Feed
	feed_begin(&f)
	defer feed_end(&f)
	f.turn.m.bytes = TEXT_LIMIT - 1
	over := "{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"ab\"}}\n"
	err := feed(&f.turn, transmute([]u8)over)
	testing.expect_value(t, err.message, "unexpected pi RPC event")
	testing.expect_value(t, len(f.turn.text), 0)
	f.turn.m.phase = .Settled
	late := "{\"type\":\"agent_start\"}\n"
	err = feed(&f.turn, transmute([]u8)late)
	testing.expect_value(t, err.message, "pi RPC output after settlement")
	testing.expect_value(t, f.got.events, 0)
}

@(test)
image_command_size_and_allocation :: proc(t: ^testing.T) {
	images := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
	_, failed := encode_command(.Prompt, 2, "hi", mem.Allocator{procedure = refuse_all}, images[:])
	testing.expect(t, !failed)
	frame, ok := encode_command(.Prompt, 2, "hi", context.allocator, images[:])
	defer delete(frame)
	testing.expect(t, ok && string(frame) == `{"type":"prompt","id":"noko-2","message":"hi","images":[{"type":"image","data":"QUJD","mimeType":"image/png"}]}` + "\n")
	testing.expect_value(t, len(frame), command_size(.Prompt, 2, "hi", images[:]))
}
