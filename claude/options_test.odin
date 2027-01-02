package claude

import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"
import "../process"

@(test)
options_defaults_and_rejections :: proc(t: ^testing.T) {
	l, ok := resolve_options(nil)
	testing.expect(t, ok)
	testing.expect_value(t, l.timeout_ms, u64(120_000))
	testing.expect_value(t, l.grace_ms, u64(500))
	testing.expect_value(t, l.reap_ms, u64(2_000))
	testing.expect_value(t, l.max_frame_bytes, u64(1_048_576))
	testing.expect_value(t, l.max_turn_bytes, u64(16_777_216))

	zero := Options{}
	_, ok = resolve_options(&zero)
	testing.expect(t, ok)

	cases := [?]Options{
		{timeout_ms = 86_400_001},
		{grace_ms = 86_400_001},
		{reap_ms = max(u64)},
		{max_frame_bytes = 2_000_000, max_turn_bytes = 1_000_000},
		{max_turn_bytes = 67_108_865},
		{max_frame_bytes = 20_000_000}, // frame > default turn
	}
	for c in cases {
		cc := c
		_, ok = resolve_options(&cc)
		testing.expectf(t, !ok, "accepted %v", c)
	}
	edge := Options{timeout_ms = 86_400_000, max_frame_bytes = 67_108_864, max_turn_bytes = 67_108_864}
	_, ok = resolve_options(&edge)
	testing.expect(t, ok)
}

@(test)
model_syntax :: proc(t: ^testing.T) {
	good := [?]string{"a", "claude-3.5:x_y", "9", ".a", "a/b"}
	bad := [?]string{"", "-a", "a b", "é", "a\x00"}
	for s in good {
		testing.expectf(t, valid_model(s), "rejected %q", s)
	}
	for s in bad {
		testing.expectf(t, !valid_model(s), "accepted %q", s)
	}
	long := make([]u8, 257)
	defer delete(long)
	for i in 0 ..< len(long) { long[i] = 'a' }
	testing.expect(t, !valid_model(string(long)))
	testing.expect(t, valid_model(string(long[:256])))
}

// The longest model costs "--model" NUL, 256 bytes and NUL, and two pointers.
// Open budgets it even when no model is configured.
@(test)
longest_model_is_budgeted_exactly :: proc(t: ^testing.T) {
	testing.expect_value(t, argv_storage_bytes(13, 256) - argv_storage_bytes(13, 0), 281)
	exe := "/usr/bin/true"
	// PATH is the only entry: terminator + "PATH=" value NUL + pointer.
	fixed := size_of(cstring) + len("PATH") + 1 + 1 + size_of(cstring)
	max_value := process.ARG_ENV_BYTES_LIMIT - argv_storage_bytes(len(exe), 0) - 281 - fixed
	for over in 0 ..= 1 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cfg := agent.default_config(.ClaudeCode)
		cfg.accept_unproven_limits = true
		cfg.executable = exe
		cfg.working_dir = "/tmp"
		cfg.env = []agent.Env_Entry{{"PATH", strings.repeat("a", max_value + over, context.temp_allocator)}}
		drv := driver(nil)
		h, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
		testing.expect_value(t, err.kind, agent.Error_Kind.None if over == 0 else agent.Error_Kind.InvalidParams)
		testing.expect_value(t, h != nil, over == 0)
	}
}

@(private = "file")
Open_Case :: struct {
	name: string,
	want: agent.Error_Kind,
	edit: proc(c: ^agent.Session_Config),
}

// Preflight rejections happen in open: no child is ever created.
@(test)
open_rejects_unsupported_configuration :: proc(t: ^testing.T) {
	env := []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	dup := []agent.Env_Entry{{"PATH", "/usr/bin"}, {"PATH", "/bin"}}
	bad_extra := []agent.Env_Entry{{"ANTHROPIC_API_KEY", "synthetic"}}
	bad_name := []agent.Env_Entry{{"A=B", "x"}}
	args := []string{"--dangerously-skip-permissions"}

	cases := [?]Open_Case{
		{"version", .UnsupportedProtocolVersion, proc(c: ^agent.Session_Config) { c.protocol_version = "2.0" }},
		{"vendor", .InvalidParams, proc(c: ^agent.Session_Config) { c.vendor = .Codex }},
		{"provider", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.provider_name = "p" }},
		{"base_url", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.base_url = "http://x" }},
		{"api_key_env", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.api_key_env = "K" }},
		{"resume", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.vendor_session_id = "s" }},
		{"reuse", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.session_reuse = true }},
		{"web", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.web_search = true }},
		{"tools", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.tool_policy = .ShellReadonly }},
		{"ask", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.permissions = .Ask }},
		{"effort", .UnsupportedCapability, proc(c: ^agent.Session_Config) { c.effort = .None }},
		{"model", .InvalidParams, proc(c: ^agent.Session_Config) { c.model = "bad model" }},
		{"relative cwd", .InvalidParams, proc(c: ^agent.Session_Config) { c.working_dir = "relative" }},
		{"relative exe", .InvalidParams, proc(c: ^agent.Session_Config) { c.executable = "bin/claude" }},
		{"no env", .EnvNotProvided, proc(c: ^agent.Session_Config) { c.env = nil }},
	}
	for tc in cases {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cfg := agent.default_config(.ClaudeCode)
		cfg.accept_unproven_limits = true
		cfg.executable = "/usr/bin/true"
		cfg.working_dir = "/tmp"
		cfg.env = env
		tc.edit(&cfg)
		drv := driver(nil)
		h, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
		testing.expectf(t, err.kind == tc.want, "%s: got %v", tc.name, err.kind)
		testing.expectf(t, h == nil, "%s: handle leaked", tc.name)
	}

	// Remaining cases need slices, so they are spelled out.
	extra_cases := [?]struct {
		name: string,
		want: agent.Error_Kind,
		env, extra: []agent.Env_Entry,
		args: []string,
	}{
		{"dup env", .EnvConflict, dup, nil, nil},
		{"dup extra", .EnvConflict, env, dup, nil},
		{"override", .UnsupportedCapability, env, bad_extra, nil},
		{"bad name", .InvalidParams, bad_name, nil, nil},
		{"arguments", .UnsupportedCapability, env, nil, args},
	}
	for tc in extra_cases {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cfg := agent.default_config(.ClaudeCode)
		cfg.accept_unproven_limits = true
		cfg.executable = "/usr/bin/true"
		cfg.working_dir = "/tmp"
		cfg.env = tc.env
		cfg.extra_env = tc.extra
		cfg.arguments = tc.args
		drv := driver(nil)
		_, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
		testing.expectf(t, err.kind == tc.want, "%s: got %v", tc.name, err.kind)
	}

	// Invalid options are an open-time InvalidParams.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	bad := Options{timeout_ms = 86_400_001}
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/tmp"
	cfg.env = env
	drv := driver(&bad)
	_, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
}

@(test)
prompt_rejects_unsupported_input_before_spawn :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/false" // would fail loudly if ever spawned
	cfg.working_dir = "/tmp"
	cfg.env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	drv := driver(nil)
	h, oerr := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)

	images := []agent.Image_Input{{mime_type = "image/png", data_base64 = "AA=="}}
	cases := [?]struct {
		name:  string,
		input: agent.Turn_Input,
		want:  agent.Error_Kind,
	}{
		{"blank", {prompt = " \n\t"}, .InvalidParams},
		{"invalid utf8", {prompt = "a\xffb"}, .InvalidParams},
		{"image type", {prompt = "x", images = []agent.Image_Input{{mime_type = "text/png", data_base64 = "AA=="}}}, .InvalidParams},
		{"image base64", {prompt = "x", images = []agent.Image_Input{{mime_type = "image/png", data_base64 = "AAA"}}}, .InvalidParams},
		{"image path", {prompt = "x", images = []agent.Image_Input{{mime_type = "image/png", local_path = "picture.png"}}}, .InvalidParams},
		{"schema and image", {prompt = "x", images = images, output_schema_json = "{}"}, .UnsupportedCapability},
		{"schema", {prompt = "x", output_schema_json = "{}"}, .UnsupportedCapability},
		{"effort", {prompt = "x", effort_override = .High}, .UnsupportedCapability},
		{"override", {prompt = "x", model_override = "a b"}, .InvalidParams},
	}
	for tc in cases {
		_, err := drv.prompt(h, tc.input, 1, agent.Event_Sink{}, agent.Cancel{}, a)
		testing.expectf(t, err.kind == tc.want, "%s: got %v", tc.name, err.kind)
		testing.expectf(t, !err.unknown_outcome && !err.retryable, "%s: flags", tc.name)
	}
	testing.expect_value(t, validate_input({prompt = "x", images = images}).kind, agent.Error_Kind.None)
	testing.expect_value(t, validate_input({images = images}).kind, agent.Error_Kind.None)
	cancelled := true
	cancel := agent.Cancel{ctx = &cancelled, requested = proc(ctx: rawptr) -> bool { return (^bool)(ctx)^ }}
	_, err := drv.prompt(h, agent.Turn_Input{prompt = "x"}, 1, agent.Event_Sink{}, cancel, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.Cancelled)

	testing.expect_value(t, drv.close(h, a).kind, agent.Error_Kind.None)
	testing.expect_value(t, drv.close(h, a).kind, agent.Error_Kind.Internal) // handle invalidated
}

@(test)
conversation_modes_validate_before_open :: proc(t: ^testing.T) {
	long: [257]u8
	for &b in long {b = 'a'}
	testing.expect(t,valid_conversation_id(string(long[:256])))
	testing.expect(t,!valid_conversation_id(string(long[:])))
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/tmp"
	cfg.env = []agent.Env_Entry{{"PATH","/usr/bin:/bin"}}
	for mode in ([?]Conversation_Options{
		{.Ephemeral,"present"},{.Create,"present"},{.Resume,""},{.Resume,"--flag"},
		{.Resume,"id with space"},{.Resume,"id\x00suffix"},{.Resume,string(long[:])},
	}) {
		opts := Options{conversation=mode}
		drv := driver(&opts)
		h, err := drv.open(drv.ctx,cfg,{},context.temp_allocator)
		testing.expect(t,h == nil && err.kind == .InvalidParams)
	}
}
