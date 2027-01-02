package cursor

import "core:testing"
import "../agent"
import "../process"

// Option and configuration admission, exact effort selection and the exact
// argument vector. No process is started here.

good_options :: proc() -> Options {
	return {
		executable = "/opt/synthetic/launcher",
		working_dir = "/work/private/cwd",
		home = "/work/private/home",
		tmp_dir = "/work/private/tmp",
		timeout_ms = 1000,
	}
}

test_args := [1]string{"--force"}
test_env := [1]agent.Env_Entry{{"A", "b"}}

good_config :: proc(o: ^Options) -> agent.Session_Config {
	c := agent.default_config(.Cursor)
	c.accept_unproven_limits = true
	c.executable = o.executable
	c.working_dir = o.working_dir
	return c
}

@(test)
effort_vectors_follow_the_pinned_algorithm :: proc(t: ^testing.T) {
	Row :: struct {
		model:  string,
		effort: agent.Effort,
		want:   string,
		form:   Effort_Form,
	}
	rows := [?]Row{
		{"composer-2", .High, "composer-2", .Exact},
		{"auto", .High, "auto", .Suffix},
		{"claude-sonnet-4", .High, "claude-sonnet-4-high", .Suffix},
		{"claude-sonnet-4", .Medium, "claude-sonnet-4", .Suffix},
		{"claude-sonnet-4-fast", .Medium, "claude-sonnet-4-fast", .Suffix},
		{"claude-sonnet-4-high-fast", .Medium, "claude-sonnet-4-medium-fast", .Suffix},
		{"claude-sonnet-4-high", .Low, "claude-sonnet-4-low", .Suffix},
		{"claude-sonnet-4-max", .None, "claude-sonnet-4-none", .Suffix},
		{"claude-sonnet-4-xhigh", .Max, "claude-sonnet-4-max", .Suffix},
		{"gpt-5.5", .XHigh, "gpt-5.5-extra-high", .Long_Suffix},
		{"gpt-5.5", .Medium, "gpt-5.5-medium", .Long_Suffix},
		{"gpt-5.5-high", .XHigh, "gpt-5.5-extra-high", .Long_Suffix},
		{"gpt-5.5-extra-high", .Low, "gpt-5.5-low", .Long_Suffix},
		{"gpt-5.5-extra-high-fast", .High, "gpt-5.5-high-fast", .Long_Suffix},
		{"gpt-5.5-fast", .XHigh, "gpt-5.5-extra-high-fast", .Long_Suffix},
		{"gpt-5.50", .XHigh, "gpt-5.50-xhigh", .Suffix},
		{"gpt-5.50-xhigh", .XHigh, "gpt-5.50-xhigh", .Suffix},
		{"claude-sonnet-4", .XHigh, "claude-sonnet-4-xhigh", .Suffix},
		{"Claude-Sonnet-4-HIGH", .Low, "Claude-Sonnet-4-HIGH-low", .Suffix},
		{"model-fast", .Unset, "model-fast", .Suffix},
		{"fast-fast", .High, "fast-high-fast", .Suffix},
		{"x-fast", .Low, "x-low-fast", .Suffix},
		{"gpt-5.5-fast", .Medium, "gpt-5.5-medium-fast", .Long_Suffix},
		{"gpt-5.5-xhigh", .XHigh, "gpt-5.5-extra-high", .Long_Suffix},
		{"gpt-5.5-turbo", .XHigh, "gpt-5.5-turbo-extra-high", .Long_Suffix},
		{"claude-sonnet-4-fast", .High, "claude-sonnet-4-high-fast", .Suffix},
		{"composer-2-fast", .High, "composer-2-fast", .Exact},
		{"model-extra-high", .Low, "model-low", .Suffix},
		{"model-extra-high", .XHigh, "model-xhigh", .Suffix},
	}
	for row in rows {
		buf: Model_Buf
		got, ok := resolve_effort(&buf, row.model, row.effort, row.form)
		testing.expectf(t, ok && got == row.want, "%s %v gave %s (%v), want %s", row.model, row.effort, got, ok, row.want)
	}
}

@(test)
model_bound_applies_after_resolution :: proc(t: ^testing.T) {
	long: [NAME_LIMIT]u8
	for &b in long {
		b = 'a'
	}
	long[3] = '-'
	buf: Model_Buf
	_, ok := resolve_effort(&buf, string(long[:]), .High)
	testing.expect(t, !ok, "growing past 256 bytes must be rejected, never clipped")
	_, ok = resolve_effort(&buf, string(long[:]), .Medium)
	testing.expect(t, ok, "an unchanged 256 byte model stays valid")
	tail := string(long[:NAME_LIMIT - len("-high")])
	_, ok = resolve_effort(&buf, tail, .High)
	testing.expect(t, ok, "exactly 256 bytes after resolution is accepted")
}

@(test)
model_and_effort_select_independently :: proc(t: ^testing.T) {
	o := good_options()
	c := good_config(&o)
	buf: Model_Buf
	m, ok := select_model(&buf, c, {prompt = "p", effort_override = .High})
	testing.expect(t, ok && m == "", "no model omits the pair even with an effort")
	c.model = "claude-sonnet-4"
	c.effort = .High
	m, ok = select_model(&buf, c, {prompt = "p"})
	testing.expect(t, ok && m == "claude-sonnet-4-high", m)
	m, ok = select_model(&buf, c, {prompt = "p", effort_override = .Low})
	testing.expect(t, ok && m == "claude-sonnet-4-low", m)
	m, ok = select_model(&buf, c, {prompt = "p", model_override = "gpt-5.5"})
	testing.expect(t, ok && m == "gpt-5.5-high", m)
	c.effort = .Unset
	m, ok = select_model(&buf, c, {prompt = "p", model_override = "gpt-5.5"})
	testing.expect(t, ok && m == "gpt-5.5", "Unset preserves the model")
}

@(test)
admission_rejects_every_unsupported_shape :: proc(t: ^testing.T) {
	o := good_options()
	Edit :: #type proc(c: ^agent.Session_Config)
	Row :: struct {
		name: string,
		edit: Edit,
		kind: agent.Error_Kind,
	}
	rows := [?]Row{
		{"vendor", proc(c: ^agent.Session_Config) {c.vendor = .ClaudeCode}, .InvalidParams},
		{"protocol", proc(c: ^agent.Session_Config) {c.protocol_version = "2.0"}, .UnsupportedProtocolVersion},
		{"effort byte", proc(c: ^agent.Session_Config) {c.effort = agent.Effort(99)}, .InvalidParams},
		{"policy byte", proc(c: ^agent.Session_Config) {c.tool_policy = agent.Tool_Policy(9)}, .InvalidParams},
		{"permission byte", proc(c: ^agent.Session_Config) {c.permissions = agent.Permission_Mode(9)}, .InvalidParams},
		{"executable", proc(c: ^agent.Session_Config) {c.executable = "/opt/other"}, .InvalidParams},
		{"no executable", proc(c: ^agent.Session_Config) {c.executable = ""}, .InvalidParams},
		{"working dir", proc(c: ^agent.Session_Config) {c.working_dir = "/work/private/other"}, .InvalidParams},
		{"arguments", proc(c: ^agent.Session_Config) {c.arguments = test_args[:]}, .UnsupportedCapability},
		{"env", proc(c: ^agent.Session_Config) {c.env = test_env[:]}, .UnsupportedCapability},
		{"extra env", proc(c: ^agent.Session_Config) {c.extra_env = test_env[:]}, .UnsupportedCapability},
		{"endpoint", proc(c: ^agent.Session_Config) {c.base_url = "https://example.invalid"}, .UnsupportedCapability},
		{"provider", proc(c: ^agent.Session_Config) {c.provider_name = "p"}, .UnsupportedCapability},
		{"key", proc(c: ^agent.Session_Config) {c.api_key_env = "K"}, .UnsupportedCapability},
		{"web search", proc(c: ^agent.Session_Config) {c.web_search = true}, .UnsupportedCapability},
		{"permissions", proc(c: ^agent.Session_Config) {c.permissions = .Ask}, .UnsupportedCapability},
		{"tools", proc(c: ^agent.Session_Config) {c.tool_policy = .ShellReadonly}, .UnsupportedCapability},
		{"reuse", proc(c: ^agent.Session_Config) {c.session_reuse = true}, .UnsupportedCapability},
		{"prompt nul", proc(c: ^agent.Session_Config) {c.system_prompt = "a\x00b"}, .InvalidParams},
		{"prompt utf8", proc(c: ^agent.Session_Config) {c.system_prompt = "\xff"}, .InvalidParams},
		{"model dash", proc(c: ^agent.Session_Config) {c.model = "-x"}, .InvalidParams},
		{"model space", proc(c: ^agent.Session_Config) {c.model = "a b"}, .InvalidParams},
		{"model DEL", proc(c: ^agent.Session_Config) {c.model = "a\x7fb"}, .InvalidParams},
		{"id", proc(c: ^agent.Session_Config) {c.vendor_session_id = "a/b"}, .InvalidParams},
	}
	for row in rows {
		c := good_config(&o)
		row.edit(&c)
		e := validate_config(&o, c)
		testing.expectf(t, e.kind == row.kind, "%s gave %v", row.name, e.kind)
	}
	c := good_config(&o)
	testing.expect(t, validate_config(&o, c).kind == .None, "the baseline configuration is admitted")
	c.vendor_session_id = "abc.DEF_1-2"
	c.model = "gpt-5.5"
	c.system_prompt = "be brief"
	testing.expect(t, validate_config(&o, c).kind == .None, "resume ID, model and system prompt are admitted")
	testing.expect(t, validate_config(nil, c).kind == .InvalidParams, "nil options fail closed")
}

@(test)
host_options_are_checked_lexically :: proc(t: ^testing.T) {
	Edit :: #type proc(o: ^Options)
	rows := [?]Edit{
		proc(o: ^Options) {o.executable = "relative"},
		proc(o: ^Options) {o.working_dir = "/a/../b"},
		proc(o: ^Options) {o.home = "/work/private/tmp"},
		proc(o: ^Options) {o.tmp_dir = o.working_dir},
		proc(o: ^Options) {o.home = "/work/private/cwd/home"},
		proc(o: ^Options) {o.tmp_dir = "/work/private"},
		proc(o: ^Options) {o.timeout_ms = 0},
		proc(o: ^Options) {o.timeout_ms = TURN_MAX_MS + 1},
		proc(o: ^Options) {o.executable = "/opt/x\x00y"},
	}
	for edit in rows {
		o := good_options()
		edit(&o)
		testing.expect(t, validate_options(&o).kind == .InvalidParams, "unsafe options rejected")
	}
	long := make([]u8, process.PATH_MAX_BYTES, context.allocator)
	defer delete(long)
	for &b in long {
		b = 'a'
	}
	long[0] = '/'
	o := good_options()
	o.executable = string(long[:process.PATH_MAX_BYTES - 1])
	testing.expect(t, validate_options(&o).kind == .None, "1023 bytes plus the terminator fit")
	o.executable = string(long)
	testing.expect(t, validate_options(&o).kind == .InvalidParams, "1024 bytes do not fit")
}

@(test)
inputs_are_checked_before_launch :: proc(t: ^testing.T) {
	images := []agent.Image_Input{{mime_type = "image/png", data_base64 = "AA"}}
	rows := [?]struct {
		input: agent.Turn_Input,
		kind:  agent.Error_Kind,
	}{
		{{prompt = "ok"}, .None},
		{{prompt = "  \n\t"}, .InvalidParams},
		{{prompt = ""}, .InvalidParams},
		{{prompt = "a\x00b"}, .InvalidParams},
		{{prompt = "\xc3"}, .InvalidParams},
		{{prompt = "ok", images = images}, .UnsupportedCapability},
		{{prompt = "ok", output_schema_json = "{}"}, .UnsupportedCapability},
		{{prompt = "ok", model_override = "bad model"}, .InvalidParams},
		{{prompt = "ok", effort_override = agent.Effort(42)}, .InvalidParams},
		{{prompt = "-- --force; $(x) `y` 'z' \"q\" \n"}, .None},
	}
	for row in rows {
		testing.expectf(t, validate_input(row.input).kind == row.kind, "input %q", row.input.prompt)
	}
}

@(test)
request_has_the_pinned_flag_order :: proc(t: ^testing.T) {
	r: Request
	build_request(&r, "/x/exe", "", "", "hello")
	want := [?]string{"/x/exe", "--print", "--output-format", "stream-json", "--mode", "ask", "--sandbox", "enabled", "--", "hello"}
	testing.expect_value(t, r.count, len(want))
	for w, i in want {
		testing.expect_value(t, r.words[i], w)
	}
	build_request(&r, "/x/exe", "sess-1", "gpt-5.5-high", "-- $HOME `x`")
	want2 := [?]string{"/x/exe", "--print", "--output-format", "stream-json", "--mode", "ask", "--sandbox", "enabled", "--resume", "sess-1", "--model", "gpt-5.5-high", "--", "-- $HOME `x`"}
	testing.expect_value(t, r.count, len(want2))
	for w, i in want2 {
		testing.expect_value(t, r.words[i], w)
	}
	testing.expect_value(t, prompt_length("sys", "hi"), u64(7))
	testing.expect_value(t, prompt_length("", "hi"), u64(2))
}

@(test)
longest_model_adds_exactly_its_bytes :: proc(t: ^testing.T) {
	home, tmp := "/h", "/t"
	model: [256]u8
	for &b in model {
		b = 'm'
	}
	r: Request
	build_request(&r, "/e", "", "", "")
	fixed: u64 = 2 * size_of(cstring)
	for i in 0 ..< r.count {
		fixed += u64(len(r.words[i])) + 1 + size_of(cstring)
	}
	fixed += u64(len("HOME=") + len(home)) + 1 + size_of(cstring)
	fixed += u64(len("TMPDIR=") + len(tmp)) + 1 + size_of(cstring)
	// "--model" NUL, 256 bytes and NUL, and two pointers.
	room := process.ARG_ENV_BYTES_LIMIT - fixed - 281
	build_request(&r, "/e", "", string(model[:]), "")
	testing.expect(t, request_fits(r, room, home, tmp), "the exact byte limit is accepted")
	testing.expect(t, !request_fits(r, room + 1, home, tmp), "one byte more is rejected")
}

@(test)
aggregate_request_limits_are_exact :: proc(t: ^testing.T) {
	home, tmp := "/h", "/t"
	r: Request
	build_request(&r, "/e", "", "", "")
	fixed: u64 = 2 * size_of(cstring)
	for i in 0 ..< r.count {
		fixed += u64(len(r.words[i])) + 1 + size_of(cstring)
	}
	fixed += u64(len("HOME=") + len(home)) + 1 + size_of(cstring)
	fixed += u64(len("TMPDIR=") + len(tmp)) + 1 + size_of(cstring)
	room := process.ARG_ENV_BYTES_LIMIT - fixed
	testing.expect(t, request_fits(r, room, home, tmp), "the exact byte limit is accepted")
	testing.expect(t, !request_fits(r, room + 1, home, tmp), "one byte more is rejected")
	testing.expect(t, request_fits(r, 0, home, tmp), "an empty prompt fits")
	testing.expect(t, !request_fits(r, max(u64), home, tmp), "the u64 maximum cannot wrap")
}

@(test)
image_refusal_message :: proc(t: ^testing.T) {
	input := agent.Turn_Input{prompt = "hi", images = {{mime_type = "image/png", data_base64 = "QUJD"}}}
	testing.expect_value(t, validate_input(input).message, "the Cursor CLI has no documented way to attach an image")
	testing.expect_value(t, agent.image_support(driver(nil), {}).answer, agent.Image_Answer.No)
	testing.expect_value(t, validate_input({prompt = "hi", output_schema_json = "{}"}).message, "unsupported cursor prompt options")
}

@(test)
conversation_mode_rows :: proc(t: ^testing.T) {
	rows := [?]struct {
		options: Maybe(agent.Conversation_Options),
		legacy, resume: string,
		explicit: bool,
		kind: agent.Error_Kind,
	}{
		{nil, "legacy", "legacy", false, .None},
		{agent.Conversation_Options{}, "", "", false, .UnsupportedCapability},
		{agent.Conversation_Options{.Create, ""}, "", "", true, .None},
		{agent.Conversation_Options{.Create, ""}, "legacy", "", false, .InvalidParams},
		{agent.Conversation_Options{.Resume, "a.b"}, "", "a.b", true, .None},
		{agent.Conversation_Options{.Resume, "a/b"}, "", "", false, .InvalidParams},
		{agent.Conversation_Options{.Resume, ""}, "", "", false, .InvalidParams},
		{agent.Conversation_Options{.Resume, "a.b"}, "legacy", "", false, .InvalidParams},
	}
	for row in rows {
		o := good_options()
		o.conversation = row.options
		c := good_config(&o)
		c.vendor_session_id = row.legacy
		resolved, explicit, e := resolve_conversation(&o, c)
		testing.expect_value(t, e.kind, row.kind)
		testing.expect_value(t, explicit, row.explicit)
		testing.expect_value(t, resolved.resume_id, row.resume)
	}
}
