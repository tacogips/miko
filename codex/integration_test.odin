package codex

// Real-process tests: the driver launches the synthetic fixture built by
//   mise exec -- odin build codex/tests/fixture -vet -out:"$RAVEN_RUN_DIR"/codex-fixture
// from the repository root and runs it through agent.run_turn. The fixture
// parses stdin independently and exits with a fixed code on any mismatch, so a
// wrong request byte surfaces here as a failed turn. No credentials, network
// or real provider is involved; every directory lives under RAVEN_RUN_DIR.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:strings"
import "core:testing"

import "../agent"
import "../process"

@(private = "file")
make_dir :: proc(path: string) {
	cpath, _ := strings.clone_to_cstring(path, context.temp_allocator)
	_ = process.make_dir(cpath) // an existing directory from an earlier run is fine
}

@(private = "file")
Setup :: struct {
	root, exe, cwd, home, chome: string,
}

@(private = "file")
setup_scenario :: proc(t: ^testing.T, scenario: string) -> (s: Setup, ok: bool) {
	s.root, ok = fixture_root(t)
	if !ok {return s, false}
	s.exe = strings.concatenate({s.root, "/codex-fixture"}, context.temp_allocator)
	base := strings.concatenate({s.root, "/codex-fixture-cwd"}, context.temp_allocator)
	s.cwd = strings.concatenate({base, "/", scenario}, context.temp_allocator)
	s.home = strings.concatenate({s.cwd, "/home"}, context.temp_allocator)
	s.chome = strings.concatenate({s.cwd, "/codex-home"}, context.temp_allocator)
	cexe, _ := strings.clone_to_cstring(s.exe, context.temp_allocator)
	if !process.is_regular_executable(cexe) {
		testing.expectf(t, false, "fixture missing: build it first (%s)", s.exe)
		return s, false
	}
	make_dir(base)
	make_dir(s.cwd)
	make_dir(s.home)
	make_dir(s.chome)
	make_dir(strings.concatenate({s.cwd, "/img"}, context.temp_allocator))
	return s, true
}

@(private = "file")
config_for :: proc(s: Setup) -> agent.Session_Config {
	cfg := agent.default_config(.Codex)
	cfg.executable = s.exe
	cfg.working_dir = s.cwd
	env := make([]agent.Env_Entry, 2, context.temp_allocator)
	env[0] = agent.Env_Entry{"HOME", s.home}
	env[1] = agent.Env_Entry{"CODEX_HOME", s.chome}
	cfg.env = env
	return cfg
}

@(private = "file")
Pid_Rec :: struct {
	pid:    c.int,
	spawns: int,
}

@(private = "file")
record_pid :: proc(ctx: rawptr, pid: c.int) {
	r := (^Pid_Rec)(ctx)
	r.pid = pid
	r.spawns += 1
}

@(private = "file")
Run :: struct {
	out:     agent.Outcome,
	events:  Collector,
	elapsed: u64,
	pid:     Pid_Rec,
	arena:   mem.Dynamic_Arena,
	a:       mem.Allocator,
}

@(private = "file")
exec :: proc(r: ^Run, cfg: agent.Session_Config, input: agent.Turn_Input, opts: ^Options, cancel: agent.Cancel = {}, trusted := true) {
	mem.dynamic_arena_init(&r.arena)
	r.a = mem.dynamic_arena_allocator(&r.arena)
	r.events.events = make([dynamic]Ev, context.temp_allocator)
	opts.spawn_hook = record_pid
	opts.hook_ctx = &r.pid
	opts.trusted_profile = trusted
	started := process.now_ms()
	r.out = agent.run_turn(driver(opts), cfg, input, agent.Event_Sink{ctx = &r.events, emit = col_emit}, cancel, r.a)
	r.elapsed = process.now_ms() - started
}

@(private = "file")
run_free :: proc(r: ^Run) {
	agent.free_outcome(&r.out, r.a)
	mem.dynamic_arena_destroy(&r.arena)
}

// expect_reaped: the leader is gone from the process table and so is its group.
@(private = "file")
expect_reaped :: proc(t: ^testing.T, r: ^Run, what: string) {
	if r.pid.spawns == 0 {
		return
	}
	testing.expect_value(t, r.pid.spawns, 1)
	testing.expectf(t, !process.probe_pid_alive(r.pid.pid), "%s: leader still present", what)
	// The direct child must already be reaped. Orphaned grandchildren are
	// reaped asynchronously by the OS. The fixture sleeps for 30 seconds,
	// so a missing group kill cannot pass this two-second bound.
	if what == "group_holder" || what == "holder_tail" {
		start := process.now_ms()
		for process.probe_group_alive(r.pid.pid) && process.now_ms() - start < 2000 {
			process.sleep_ms(2)
		}
	}
	testing.expectf(t, !process.probe_group_alive(r.pid.pid), "%s: group still present", what)
}

@(private = "file")
HELLO := agent.Turn_Input{prompt = "hello"}

@(private = "file")
env_of :: proc(pairs: ..string) -> []agent.Env_Entry {
	out := make([]agent.Env_Entry, len(pairs) / 2, context.temp_allocator)
	for i in 0 ..< len(out) {
		out[i] = agent.Env_Entry{pairs[2 * i], pairs[2 * i + 1]}
	}
	return out
}

@(private = "file")
strs :: proc(items: ..string) -> []string {
	out := make([]string, len(items), context.temp_allocator)
	copy(out, items)
	return out
}

// --- success paths ---------------------------------------------------------------------------------------

@(test)
test_end_to_end_success_with_usage :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	r: Run
	opts: Options
	exec(&r, config_for(s), HELLO, &opts)
	defer run_free(&r)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.close_error.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.attempts, u32(1))
	testing.expect_value(t, r.out.result.result_text, "Hello")
	testing.expect_value(t, r.out.result.stop_reason, "end_turn")
	testing.expect_value(t, r.out.result.vendor_session_id, "")
	u := r.out.result.usage
	testing.expect_value(t, u.total_tokens, u64(42))
	testing.expect_value(t, u.input_tokens, u64(7))
	testing.expect_value(t, u.output_tokens, u64(3))
	testing.expect(t, .Total in u.present && .Input in u.present && .Output in u.present)
	testing.expect(t, .Cost_USD not_in u.present && .Context_Used not_in u.present)
	testing.expectf(t, r.elapsed < 5000, "elapsed %d ms", r.elapsed)
	expect_reaped(t, &r, "ok")
}

@(test)
test_request_encoding_reaches_the_child_byte_exact :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
	}
	names := [?]string{"model", "system", "encode_override", "encode_schema", "encode_images", "encode_imageonly", "encode_efforts"}
	for name in names {
		s, ok := setup_scenario(t, name)
		if !ok {
			return
		}
		cfg := config_for(s)
		input := HELLO
		imgs: [2]agent.Image_Input
		switch name {
		case "model":
			cfg.model = "gpt-test-1"
			cfg.effort = .High
		case "system":
			cfg.system_prompt = `sys "x"`
			input.prompt = "é \"q\"\n$(touch x)"
		case "encode_override":
			cfg.model = "gpt-test-1"
			cfg.effort = .High
			input.model_override = "ov-2"
			input.effort_override = .Low
		case "encode_schema":
			input.output_schema_json = `{"type":"object","properties":{}}`
		case "encode_images":
			imgs[0] = agent.Image_Input{mime_type = "image/png", local_path = strings.concatenate({s.cwd, "/img/a.png"}, context.temp_allocator)}
			imgs[1] = agent.Image_Input{mime_type = "image/png", data_base64 = "QUJD"}
			input.images = imgs[:2]
		case "encode_imageonly":
			imgs[0] = agent.Image_Input{mime_type = "image/png", data_base64 = "QUJD"}
			input.prompt = ""
			input.images = imgs[:1]
		case "encode_efforts":
			cfg.effort = .XHigh
		}
		r: Run
		opts: Options
		exec(&r, cfg, input, &opts)
		testing.expectf(t, r.out.err.kind == .None, "%s: kind %v code %d", name, r.out.err.kind, r.out.err.code)
		expect_reaped(t, &r, name)
		run_free(&r)
	}
}

@(test)
test_stream_shapes_all_complete_with_expected_text :: proc(t: ^testing.T) {
	Case :: struct {
		name, want: string,
	}
	cases := [?]Case{
		{"split", "Hello"}, {"coalesced", "Hello"}, {"banner", "Hel"}, {"early", "Hello"},
		{"stale", "Hel"}, {"foreign", "Hel"}, {"deny", "Hel"}, {"reasoning", "Hel"},
		{"dup_terminal", "Hel"}, {"stderr_flood", "Hel"}, {"group_holder", "Hel"}, {"term_ignored", "Hel"},
	}
	for c in cases {
		s, ok := setup_scenario(t, c.name)
		if !ok {
			return
		}
		r: Run
		opts := Options{grace_ms = 200, reap_ms = 2000}
		cfg := config_for(s)
		read_only := c.name == "stale" || c.name == "deny"
		if read_only do cfg.access = .ReadOnly
		exec(&r, cfg, HELLO, &opts, trusted = !read_only)
		testing.expectf(t, r.out.err.kind == .None, "%s: kind %v code %d", c.name, r.out.err.kind, r.out.err.code)
		testing.expectf(t, r.out.close_error.kind == .None, "%s: close %v", c.name, r.out.close_error.kind)
		testing.expectf(t, r.out.result.result_text == c.want, "%s: got %q", c.name, r.out.result.result_text)
		testing.expectf(t, r.elapsed < 6000, "%s: elapsed %d ms", c.name, r.elapsed)
		expect_reaped(t, &r, c.name)
		run_free(&r)
	}
}

// --- failures ---------------------------------------------------------------------------------------------------

@(test)
test_failures_are_typed_and_never_retried :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		kind:    agent.Error_Kind,
		unknown: bool,
		code:    i64,
		check:   bool, // compare code
		turn_ms: u64,
		frame:   u64,
	}
	cases := [?]Case{
		{name = "reject", kind = .Codex, unknown = false, code = -32001, check = true},
		{name = "failed", kind = .Codex, unknown = false},
		{name = "interrupted", kind = .Cancelled, unknown = false},
		{name = "nostatus", kind = .Protocol, unknown = true},
		{name = "tool", kind = .UnsupportedCapability, unknown = true},
		{name = "bad_json", kind = .Protocol, unknown = true, code = P_MALFORMED, check = true},
		{name = "silent", kind = .Transport, unknown = true, code = process.ETIMEDOUT, check = true, turn_ms = 300},
		{name = "oversize", kind = .Protocol, unknown = true, code = P_FRAME_LIMIT, check = true, frame = 65536},
	}
	for c in cases {
		s, ok := setup_scenario(t, c.name)
		if !ok {
			return
		}
		r: Run
		opts := Options{turn_ms = c.turn_ms, max_frame_bytes = c.frame, grace_ms = 200}
		exec(&r, config_for(s), HELLO, &opts)
		e := r.out.err
		testing.expectf(t, e.kind == c.kind, "%s: kind %v", c.name, e.kind)
		testing.expectf(t, e.unknown_outcome == c.unknown, "%s: unknown %v", c.name, e.unknown_outcome)
		testing.expectf(t, !e.retryable, "%s: retryable", c.name)
		if c.check {
			testing.expectf(t, e.code == c.code, "%s: code %d", c.name, e.code)
		}
		testing.expectf(t, r.out.attempts == 1, "%s: attempts %d", c.name, r.out.attempts)
		testing.expectf(t, r.pid.spawns == 1, "%s: respawned", c.name)
		testing.expectf(t, r.elapsed < 6000, "%s: elapsed %d ms", c.name, r.elapsed)
		expect_reaped(t, &r, c.name)
		run_free(&r)
	}
}

@(test)
test_acknowledgement_then_disconnect_is_uncertain :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ack_eof")
	if !ok {
		return
	}
	r: Run
	opts: Options
	exec(&r, config_for(s), HELLO, &opts)
	defer run_free(&r)
	testing.expect(t, r.out.err.kind == .Transport || r.out.err.kind == .Process)
	testing.expect(t, r.out.err.unknown_outcome)
	testing.expect(t, !r.out.err.retryable)
	testing.expect_value(t, r.out.attempts, u32(1))
	expect_reaped(t, &r, "ack_eof")
}

@(test)
test_blank_answer_is_an_empty_response_from_the_core :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "blank")
	if !ok {
		return
	}
	r: Run
	opts: Options
	exec(&r, config_for(s), HELLO, &opts)
	defer run_free(&r)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.EmptyResponse)
	expect_reaped(t, &r, "blank")
}

@(test)
test_open_failures_roll_back_without_a_prompt :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		kind:     agent.Error_Kind,
		code:     i64,
		check:    bool,
		start_ms: u64,
	}
	cases := [?]Case{
		{name = "exit_early", kind = .Process},
		{name = "bad_home", kind = .Protocol},
		{name = "thread_fail", kind = .Codex, code = -32002, check = true},
		{name = "open_stall", kind = .Transport, code = process.ETIMEDOUT, check = true, start_ms = 300},
	}
	for c in cases {
		s, ok := setup_scenario(t, c.name)
		if !ok {
			return
		}
		r: Run
		opts := Options{startup_ms = c.start_ms, grace_ms = 200}
		exec(&r, config_for(s), HELLO, &opts)
		e := r.out.err
		testing.expectf(t, e.kind == c.kind || (c.name == "exit_early" && e.kind == .Transport), "%s: kind %v", c.name, e.kind)
		if c.check {
			testing.expectf(t, e.code == c.code, "%s: code %d", c.name, e.code)
		}
		testing.expectf(t, !e.unknown_outcome, "%s: nothing was sent", c.name)
		testing.expectf(t, r.out.attempts == 0, "%s: attempts %d", c.name, r.out.attempts)
		testing.expectf(t, r.out.close_error.kind == .None, "%s: core must not close a failed open", c.name)
		testing.expectf(t, r.elapsed < 6000, "%s: elapsed %d ms", c.name, r.elapsed)
		expect_reaped(t, &r, c.name)
		run_free(&r)
	}
}

// --- cancellation --------------------------------------------------------------------------------------------------

@(private = "file")
Flag :: struct {
	set: bool,
}

@(private = "file")
flag_requested :: proc(ctx: rawptr) -> bool {
	return (^Flag)(ctx).set
}

@(test)
test_cancel_before_open_spawns_nothing :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	flag := Flag{set = true}
	r: Run
	opts: Options
	exec(&r, config_for(s), HELLO, &opts, agent.Cancel{ctx = &flag, requested = flag_requested})
	defer run_free(&r)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, r.pid.spawns, 0)
}

@(test)
test_refused_sink_interrupts_once_and_settles :: proc(t: ^testing.T) {
	names := [?]string{"cancel", "cancel_terminal_first"}
	for name in names {
		s, ok := setup_scenario(t, name)
		if !ok {
			return
		}
		r: Run
		r.events.stop_at = 1
		opts: Options
		exec(&r, config_for(s), HELLO, &opts)
		testing.expectf(t, r.out.err.kind == .Cancelled, "%s: kind %v", name, r.out.err.kind)
		testing.expectf(t, !r.out.err.unknown_outcome, "%s: terminal interrupted is definitive", name)
		testing.expectf(t, len(r.events.events) == 1, "%s: %d events after refusal", name, len(r.events.events))
		testing.expectf(t, r.elapsed < 4000, "%s: elapsed %d ms", name, r.elapsed)
		expect_reaped(t, &r, name)
		run_free(&r)
	}
}

@(test)
test_ignored_interrupt_escalates_within_bounds :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "cancel_ignored")
	if !ok {
		return
	}
	r: Run
	r.events.stop_at = 1
	opts := Options{settle_ms = 200, grace_ms = 200, reap_ms = 2000}
	exec(&r, config_for(s), HELLO, &opts)
	defer run_free(&r)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect(t, r.out.err.unknown_outcome) // no terminal evidence ever arrived
	testing.expect_value(t, r.out.close_error.kind, agent.Error_Kind.None)
	testing.expectf(t, r.elapsed < 4000, "elapsed %d ms", r.elapsed)
	expect_reaped(t, &r, "cancel_ignored")
}

// --- direct handle lifecycle ------------------------------------------------------------------------------------------

@(test)
test_direct_lifecycle_owns_each_resource_once :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec}
	col := Collector{}
	col.events = make([dynamic]Ev, context.temp_allocator)
	sink := agent.Event_Sink{ctx = &col, emit = col_emit}

	hp, oerr := open_session(&opts, config_for(s), agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if hp == nil {
		return
	}
	h := (^Handle)(hp)
	testing.expect_value(t, h.core.phase, Phase.Ready)
	testing.expect_value(t, h.thread_id, "thr-1")
	testing.expect(t, h.core.handle_out && process.stdin_open(&h.child) && process.stdout_open(&h.child))

	res, perr := prompt_turn(hp, HELLO, 1, sink, agent.Cancel{}, a)
	testing.expect_value(t, perr.kind, agent.Error_Kind.None)
	testing.expect_value(t, res.stop_reason, "end_turn")
	testing.expect_value(t, h.turn_id, "turn-1")
	testing.expect_value(t, h.core.verdict, Verdict.Success)
	testing.expect_value(t, h.core.terminal, Terminal.Completed)

	// One prompt per session: a repeat or a later attempt number is refused
	// without a byte written.
	_, again := prompt_turn(hp, HELLO, 1, sink, agent.Cancel{}, a)
	testing.expect_value(t, again.kind, agent.Error_Kind.Internal)
	_, later := prompt_turn(hp, HELLO, 2, sink, agent.Cancel{}, a)
	testing.expect_value(t, later.kind, agent.Error_Kind.Internal)

	cerr := close_session(hp, a)
	testing.expect_value(t, cerr.kind, agent.Error_Kind.None)
	testing.expect_value(t, h.core.spawns, 1)
	testing.expect_value(t, h.core.reaps, 1)
	testing.expect_value(t, h.core.closes, 1)
	testing.expect(t, !process.stdin_open(&h.child) && !process.stdout_open(&h.child))
	testing.expect(t, h.reaped && h.reap_ok && !h.overrun)
	testing.expect_value(t, h.rejects, 0) // the pump never asked the core for a disabled step
	testing.expect(t, core_safe(&h.core))
	testing.expect_value(t, close_session(hp, a).kind, agent.Error_Kind.Internal) // exactly one close
	testing.expect(t, !process.probe_pid_alive(rec.pid))
}

@(test)
test_close_without_prompt_tears_down :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "term_ignored")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	// term_ignored only starts ignoring TERM after turn/start, but a close
	// before any prompt must still terminate and reap the child.
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec, grace_ms = 200}
	hp, oerr := open_session(&opts, config_for(s), agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if hp == nil {
		return
	}
	h := (^Handle)(hp)
	started := process.now_ms()
	cerr := close_session(hp, a)
	testing.expect_value(t, cerr.kind, agent.Error_Kind.None)
	testing.expect(t, process.now_ms() - started < 4000)
	testing.expect_value(t, h.core.reaps, 1)
	testing.expect_value(t, h.core.closes, 1)
	testing.expect_value(t, h.core.verdict, Verdict.Failed)
	testing.expect(t, !h.core.unknown) // nothing was ever written for a turn
	testing.expect(t, !process.probe_pid_alive(rec.pid))
}

// --- admission -------------------------------------------------------------------------------------------------------------

@(test)
test_admission_rejects_before_any_spawn :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	run_case :: proc(t: ^testing.T, s: Setup, name: string, want: agent.Error_Kind, edit: proc(cfg: ^agent.Session_Config, s: Setup), trusted := true) {
		cfg := config_for(s)
		edit(&cfg, s)
		r: Run
		opts: Options
		exec(&r, cfg, HELLO, &opts, trusted = trusted)
		testing.expectf(t, r.out.err.kind == want, "%s: kind %v", name, r.out.err.kind)
		testing.expectf(t, r.pid.spawns == 0, "%s: spawned", name)
		testing.expectf(t, r.out.attempts == 0 || r.out.attempts == 1, "%s: attempts", name)
		run_free(&r)
	}
	run_case(t, s, "relative exe", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.executable = "codex" })
	run_case(t, s, "dotdot exe", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.executable = "/usr/../bin/true" })
	run_case(t, s, "empty exe", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.executable = "" })
	run_case(t, s, "relative cwd", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.working_dir = "work" })
	run_case(t, s, "dotdot cwd", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.working_dir = "/tmp/../tmp" })
	run_case(t, s, "missing exe", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.executable = "/nonexistent/codex" })
	run_case(t, s, "empty env", .EnvNotProvided, proc(c: ^agent.Session_Config, s: Setup) { c.env = nil })
	run_case(t, s, "no home", .EnvNotProvided, proc(c: ^agent.Session_Config, s: Setup) {
		c.env = env_of("CODEX_HOME", s.chome)
	})
	run_case(t, s, "no codex home", .EnvNotProvided, proc(c: ^agent.Session_Config, s: Setup) {
		c.env = env_of("HOME", s.home)
	})
	run_case(t, s, "home outside", .EnvConflict, proc(c: ^agent.Session_Config, s: Setup) {
		c.env = env_of("HOME", "/tmp", "CODEX_HOME", s.chome)
	})
	run_case(t, s, "codex home relative", .EnvConflict, proc(c: ^agent.Session_Config, s: Setup) {
		c.env = env_of("HOME", s.home, "CODEX_HOME", "codex-home")
	})
	run_case(t, s, "tmpdir outside", .EnvConflict, proc(c: ^agent.Session_Config, s: Setup) {
		c.extra_env = env_of("TMPDIR", "/tmp")
	})
	run_case(t, s, "extra path", .EnvConflict, proc(c: ^agent.Session_Config, s: Setup) {
		c.extra_env = env_of("PATH", "/usr/bin")
	})
	run_case(t, s, "extra token", .EnvConflict, proc(c: ^agent.Session_Config, s: Setup) {
		c.extra_env = env_of("OPENAI_API_KEY", "synthetic")
	})
	run_case(t, s, "arguments", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) {
		c.arguments = strs("--dangerously-bypass-approvals-and-sandbox")
	})
	run_case(t, s, "provider", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.provider_name = "x" })
	run_case(t, s, "base url", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.base_url = "http://localhost" })
	run_case(t, s, "api key env", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.api_key_env = "K" })
	run_case(t, s, "reuse", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.session_reuse = true })
	run_case(t, s, "resume", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.vendor_session_id = "thr-0" })
	run_case(t, s, "tools", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.tool_policy = .ShellReadonly })
	run_case(t, s, "permissions", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.permissions = .Ask })
	run_case(t, s, "web search", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) { c.web_search = true })
	run_case(t, s, "bad model", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.model = "a b" })
	run_case(t, s, "vendor", .InvalidParams, proc(c: ^agent.Session_Config, s: Setup) { c.vendor = .ClaudeCode })
	run_case(t, s, "protocol", .UnsupportedProtocolVersion, proc(c: ^agent.Session_Config, s: Setup) { c.protocol_version = "0.9" })
	run_case(t, s, "unsafe profile", .UnsupportedCapability, proc(c: ^agent.Session_Config, s: Setup) {}, false)
}

// --- memory ------------------------------------------------------------------------------------------------------------------

@(private = "file")
Failing :: struct {
	backing:   mem.Allocator,
	fail_from: int, // allocations after this many requests fail; -1 never fails
	count:     int,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.fail_from >= 0 && f.count > f.fail_from {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_repeated_turns_do_not_leak :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	for _ in 0 ..< 4 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		base := mem.tracking_allocator(&track)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, base, base)
		a := mem.dynamic_arena_allocator(&arena)

		rec: Pid_Rec
		opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec}
		col := Collector{}
		col.events = make([dynamic]Ev, context.temp_allocator)
		out := agent.run_turn(driver(&opts), config_for(s), HELLO, agent.Event_Sink{ctx = &col, emit = col_emit}, agent.Cancel{}, a)
		testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
		testing.expect_value(t, out.result.result_text, "Hello")
		agent.free_outcome(&out, a)
		mem.dynamic_arena_destroy(&arena)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
		testing.expect(t, !process.probe_pid_alive(rec.pid))
	}
}

// Every allocation request the turn makes is failed in turn. The turn must end
// with a typed error or success, never leak, and never leave a child behind.
@(test)
test_allocation_failure_sweep_never_leaks_or_orphans :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	succeeded := false
	for n in 0 ..< 400 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		base := mem.tracking_allocator(&track)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, base, base)
		inner := mem.dynamic_arena_allocator(&arena)
		fa := Failing{backing = inner, fail_from = n}
		a := mem.Allocator{procedure = failing_proc, data = &fa}

		rec: Pid_Rec
		opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec}
		col := Collector{}
		col.events = make([dynamic]Ev, context.temp_allocator)
		out := agent.run_turn(driver(&opts), config_for(s), HELLO, agent.Event_Sink{ctx = &col, emit = col_emit}, agent.Cancel{}, a)
		kind := out.err.kind
		retryable := out.err.retryable
		if kind == .None {
			succeeded = true
		}
		// Free through the same allocator the outcome was built with, without
		// injecting further failures.
		fa.fail_from = -1
		agent.free_outcome(&out, a)
		mem.dynamic_arena_destroy(&arena)
		leaked := len(track.allocation_map)
		bad := len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaked == 0, "n=%d: %d leaked allocations", n, leaked)
		testing.expectf(t, bad == 0, "n=%d: %d bad frees", n, bad)
		testing.expectf(t, !retryable, "n=%d: retryable", n)
		testing.expectf(t, rec.spawns <= 1, "n=%d: respawned", n)
		if rec.spawns == 1 {
			testing.expectf(t, !process.probe_pid_alive(rec.pid), "n=%d: orphaned child", n)
			testing.expectf(t, !process.probe_group_alive(rec.pid), "n=%d: orphaned group", n)
		}
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded, "a run without injected failure must succeed")
}

// --- lost ownership and admission by file type ----------------------------------------------------------------

// A foreign owner consumes the leader's status during the first event and the
// token is cancelled: the primary outcome is an error, shutdown finds the
// identity lost (no signal, no wait, no phantom kill or reap) and the lost
// status is reported only through close.
@(private = "file")
Thief :: struct {
	rec:    ^Pid_Rec,
	cancel: bool,
	stolen: bool,
	quiet:  bool, // steal the status without requesting cancellation
}

@(private = "file")
thief_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	th := (^Thief)(ctx)
	if !th.stolen {
		th.stolen = true
		p := posix.pid_t(th.rec.pid)
		_ = posix.kill(p, .SIGKILL)
		status: c.int
		_ = posix.waitpid(p, &status, {})
		th.cancel = !th.quiet
	}
	return true
}

// With no earlier cancellation or error, a lost leader status is itself the
// primary failure: Transport/ECHILD, not a plain process exit.
@(test)
test_lost_status_without_prior_error_is_a_transport_failure :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "cancel_ignored")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	th := Thief{rec = &rec, quiet = true}
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec, grace_ms = 200}
	out := agent.run_turn(driver(&opts), config_for(s), HELLO, agent.Event_Sink{ctx = &th, emit = thief_emit}, agent.Cancel{}, a)
	defer agent.free_outcome(&out, a)
	testing.expect(t, th.stolen)
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, out.err.code, i64(process.ECHILD))
	testing.expect(t, !process.probe_pid_alive(rec.pid))
}

@(test)
test_lost_status_is_reported_through_close_without_replacing_the_primary_error :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "cancel_ignored")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	th := Thief{rec = &rec}
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec, grace_ms = 200}
	cancel := agent.Cancel{ctx = &th, requested = proc(ctx: rawptr) -> bool { return (^Thief)(ctx).cancel }}
	out := agent.run_turn(driver(&opts), config_for(s), HELLO, agent.Event_Sink{ctx = &th, emit = thief_emit}, cancel, a)
	defer agent.free_outcome(&out, a)
	testing.expect(t, th.stolen)
	testing.expect(t, out.err.kind != .None) // the primary outcome is untouched by the cleanup fault
	testing.expect_value(t, out.close_error.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, out.close_error.code, i64(process.ECHILD))
	testing.expect(t, !process.probe_pid_alive(rec.pid))
}

@(test)
test_lost_status_on_a_session_is_a_release_not_a_reap :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "cancel_ignored")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec, grace_ms = 200}
	hp, oerr := open_session(&opts, config_for(s), agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if hp == nil {
		return
	}
	h := (^Handle)(hp)
	// The status is consumed elsewhere before close.
	p := posix.pid_t(rec.pid)
	_ = posix.kill(p, .SIGKILL)
	status: c.int
	_ = posix.waitpid(p, &status, {})

	cerr := close_session(hp, a)
	testing.expect_value(t, cerr.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, cerr.code, i64(process.ECHILD))
	testing.expect_value(t, h.core.reaps, 0) // no reap was performed or claimed
	testing.expect_value(t, h.core.releases, 1)
	testing.expect(t, h.core.unconsumed && h.reap_fault && !h.reap_ok && !h.overrun)
	testing.expect_value(t, h.core.closes, 1)
	testing.expect(t, core_safe(&h.core))
	testing.expect_value(t, h.rejects, 0)
}

@(test)
test_admission_checks_file_types_and_lengths_before_any_spawn :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "ok")
	if !ok {
		return
	}
	run_case :: proc(t: ^testing.T, s: Setup, name: string, edit: proc(cfg: ^agent.Session_Config, s: Setup)) {
		cfg := config_for(s)
		edit(&cfg, s)
		r: Run
		opts: Options
		exec(&r, cfg, HELLO, &opts)
		testing.expectf(t, r.out.err.kind == .InvalidParams, "%s: kind %v", name, r.out.err.kind)
		testing.expectf(t, r.pid.spawns == 0, "%s: spawned", name)
		run_free(&r)
	}
	run_case(t, s, "directory executable", proc(c: ^agent.Session_Config, s: Setup) { c.executable = "/tmp" })
	run_case(t, s, "file working directory", proc(c: ^agent.Session_Config, s: Setup) {
		// HOME and CODEX_HOME are lexically under it, so only the file type fails.
		c.working_dir = s.exe
		c.env = env_of("HOME", strings.concatenate({s.exe, "/home"}, context.temp_allocator),
			"CODEX_HOME", strings.concatenate({s.exe, "/codex-home"}, context.temp_allocator))
	})
	run_case(t, s, "overlong executable", proc(c: ^agent.Session_Config, s: Setup) {
		c.executable = strings.repeat("/a", 600, context.temp_allocator)
	})
	run_case(t, s, "overlong working directory", proc(c: ^agent.Session_Config, s: Setup) {
		long := strings.repeat("/a", 600, context.temp_allocator)
		c.working_dir = long
		c.env = env_of("HOME", strings.concatenate({long, "/home"}, context.temp_allocator),
			"CODEX_HOME", strings.concatenate({long, "/codex-home"}, context.temp_allocator))
	})
}

// sweep_allocation_failures fails every allocation request of one turn in
// turn: none may leak, orphan a child, or classify well-formed input as a
// protocol violation (an allocation failure is Memory, never Protocol).
@(private = "file")
sweep_allocation_failures :: proc(t: ^testing.T, scenario: string, input: agent.Turn_Input, bound: int) {
	s, ok := setup_scenario(t, scenario)
	if !ok {
		return
	}
	succeeded := false
	saw_memory := false
	for n in 0 ..< bound {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		base := mem.tracking_allocator(&track)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, base, base)
		inner := mem.dynamic_arena_allocator(&arena)
		fa := Failing{backing = inner, fail_from = n}
		a := mem.Allocator{procedure = failing_proc, data = &fa}

		rec: Pid_Rec
		opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec}
		col := Collector{}
		col.events = make([dynamic]Ev, context.temp_allocator)
		out := agent.run_turn(driver(&opts), config_for(s), input, agent.Event_Sink{ctx = &col, emit = col_emit}, agent.Cancel{}, a)
		kind := out.err.kind
		if kind == .None {
			succeeded = true
		}
		if kind == .OutOfMemory {
			saw_memory = true
		}
		fa.fail_from = -1
		agent.free_outcome(&out, a)
		mem.dynamic_arena_destroy(&arena)
		leaked := len(track.allocation_map)
		bad := len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaked == 0 && bad == 0, "%s n=%d: %d leaked, %d bad frees", scenario, n, leaked, bad)
		testing.expectf(t, kind != .Protocol, "%s n=%d: allocation failure classified as protocol", scenario, n)
		if rec.spawns == 1 {
			testing.expectf(t, !process.probe_pid_alive(rec.pid), "%s n=%d: orphaned child", scenario, n)
		}
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded, "a run without injected failure must succeed")
	testing.expect(t, saw_memory, "injected failures must surface as OutOfMemory errors")
}

// A turn schema inside a failing-allocation sweep.
@(test)
test_allocation_failure_sweep_covers_schema_and_never_leaks :: proc(t: ^testing.T) {
	sweep_allocation_failures(t, "encode_schema",
		agent.Turn_Input{prompt = "hello", output_schema_json = `{"type":"object","properties":{}}`}, 600)
}

// Reasoning items carry summary/content arrays that join_strings copies: a
// failed copy is a Memory fault with the arrays released, not a protocol one.
@(test)
test_allocation_failure_sweep_covers_reasoning_arrays :: proc(t: ^testing.T) {
	sweep_allocation_failures(t, "reasoning", HELLO, 800)
}

@(private = "file")
Replay_Probe :: struct {
	flag:  ^Flag,
	count: int,
}

@(private = "file")
replay_probe_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	p := (^Replay_Probe)(ctx)
	p.count += 1
	p.flag.set = true // cancel while the rest of the queue is still pending
	return true
}

// Cancellation observed while queued notices are being replayed seals the
// turn at once: later queued display events are never emitted, and the
// retained copies are wiped and released exactly once.
@(test)
test_cancel_during_early_replay_stops_delivery_and_releases_queue :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "early")
	if !ok {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rec: Pid_Rec
	opts := Options{trusted_profile = true, spawn_hook = record_pid, hook_ctx = &rec, settle_ms = 200, grace_ms = 200, reap_ms = 2000}
	flag := Flag{}
	cancel := agent.Cancel{ctx = &flag, requested = flag_requested}
	seen := Replay_Probe{flag = &flag}
	sink := agent.Event_Sink{ctx = &seen, emit = replay_probe_emit}

	hp, oerr := open_session(&opts, config_for(s), cancel, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if hp == nil {
		return
	}
	h := (^Handle)(hp)
	_, perr := prompt_turn(hp, HELLO, 1, sink, cancel, a)
	testing.expect_value(t, perr.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, seen.count, 1) // "Hel" only; "lo" and the terminal were never delivered
	testing.expect_value(t, len(h.early), 0)
	testing.expect_value(t, h.early_bytes, u64(0))
	testing.expect(t, !h.draining)
	testing.expect(t, core_safe(&h.core))
	_ = close_session(hp, a)
	testing.expect(t, !process.probe_pid_alive(rec.pid))
}

// A descendant holds stdout open and the leader ends mid-line: there is never
// an EOF to expose the unterminated tail, so the drain after exit must reject
// it as a protocol failure instead of calling the turn a plain process exit.
@(test)
test_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure :: proc(t: ^testing.T) {
	s, ok := setup_scenario(t, "holder_tail")
	if !ok {
		return
	}
	r: Run
	opts := Options{grace_ms = 200, reap_ms = 2000}
	exec(&r, config_for(s), HELLO, &opts)
	defer run_free(&r)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, r.out.err.code, i64(P_UNTERMINATED))
	testing.expect_value(t, r.out.result.result_text, "")
	testing.expectf(t, r.elapsed < 5_000, "took %d ms", r.elapsed)
	expect_reaped(t, &r, "holder_tail")
}

// Force the retained string to succeed and the following queue growth to
// fail. Inspect storage before its arena is released or reused.
@(test)
test_failed_queue_growth_wipes_unpublished_copy :: proc(t: ^testing.T) {
	r: Rig
	if !testing.expect(t, rig_open(&r)) {
		return
	}
	defer rig_close(&r)
	h := r.h
	to_starting(h)
	secret :: "pending-event-93"
	testing.expect(t, wb_put(&h.line, secret))
	buffer: [128]byte
	for &b in buffer {
		b = 0xa5
	}
	arena: mem.Arena
	mem.arena_init(&arena, buffer[:])
	fail := Failing{backing = context.allocator, fail_from = 0}
	prev_scratch, prev_queue := h.scratch, h.early
	defer {
		h.scratch, h.early = prev_scratch, prev_queue
	}
	h.scratch = mem.arena_allocator(&arena)
	h.early = make([dynamic]string, 0, 0, mem.Allocator{procedure = failing_proc, data = &fail})
	queue_line(h)
	testing.expect(t, fail.count > 0)
	testing.expect_value(t, h.core.reason, Reason.Memory)
	testing.expect_value(t, len(h.early), 0)
	testing.expect_value(t, h.early_bytes, u64(0))
	if testing.expect(t, arena.offset >= len(secret)) {
		for b in buffer[arena.offset - len(secret):arena.offset] {
			testing.expect_value(t, b, byte(0))
		}
	}
}

Audit :: struct {
    pid: Pid_Rec,
    events: [dynamic]agent.Event,
    closes, reaps, interrupts: int,
    flipped, released, ack, timed_out: bool,
    mode: string,
    last: int,
    settle_marker: cstring,
    expire_after_receipt: bool,
}
audit_spawn :: proc(ctx: rawptr, pid: c.int) {
    record_pid(&(^Audit)(ctx).pid, pid)
}
audit_sink :: proc(ctx: rawptr, ev: agent.Event) -> bool {
    a := (^Audit)(ctx)
    copy := ev
    copy.text, _ = strings.clone(ev.text, context.temp_allocator)
    append(&a.events, copy)
    if len(a.events)==a.last {
        if a.mode=="token" { a.flipped=true }
        if a.mode=="refuse" { return false }
    }
    return true
}
audit_close :: proc(hp: rawptr, alloc: mem.Allocator) -> agent.Agent_Error {
    h := (^Handle)(hp)
    a := (^Audit)(h.hook_ctx)
    if a.mode=="close" { a.flipped=true }
    a.timed_out = h.fail_code==process.ETIMEDOUT
    e := close_session(hp, alloc)
    a.closes += 1
    a.reaps += int(h.core.reaps)
    a.interrupts = int(h.core.interrupts)
    a.ack = h.core.interrupt_acked
    a.released = !process.stdin_open(&h.child) && !process.stdout_open(&h.child) && h.reap_ok && h.closed && len(h.early)==0 && h.early_bytes==0 && h.rejects==0 && core_safe(&h.core)
    return e
}
audit_open :: proc(ctx: rawptr, cfg: agent.Session_Config, cancel: agent.Cancel, alloc: mem.Allocator) -> (rawptr, agent.Agent_Error) {
    handle, err := open_session(ctx, cfg, cancel, alloc)
    if err.kind == .None {
        h := (^Handle)(handle)
        a := (^Audit)(h.hook_ctx)
        if a.settle_marker != nil { h.settle_limit_probe = audit_settle_limit }
    }
    return handle, err
}
audit_settle_limit :: proc(h: ^Handle) -> u64 {
    a := (^Audit)(h.hook_ctx)
    receipt: posix.stat_t
    if a.expire_after_receipt && posix.stat(a.settle_marker, &receipt) == .OK {
        return process.now_ms()
    }
    // The bounded real turn deadline remains in force. The synthetic peer
    // signals it actually received the denial before the timeout is sampled.
    return max(u64)
}
audit_case :: proc(t: ^testing.T, name: string, mode := "accept") {
    s, ok := setup_scenario(t, name)
    if !ok {return}
    cfg := config_for(s)
    cfg.retry.max_attempts = 10
    if name=="flush" || name=="tail" {
        cfg.env = env_of("HOME",s.home,"CODEX_HOME",s.chome,"AUDIT_SECRET","HelloWorld")
    }
    settling := name=="settle_ack" || name=="settle_done"
    if settling { cfg.access = .ReadOnly }
    marker, _ := strings.clone_to_cstring(strings.concatenate({s.cwd,"/denied.ok"},context.temp_allocator),context.temp_allocator)
    if settling { _ = posix.rmdir(marker) }
    a := Audit{mode=mode, last=2, events=make([dynamic]agent.Event,context.temp_allocator)}
    if settling {
        a.settle_marker = marker
        a.expire_after_receipt = name == "settle_ack"
    }
    if settling || name=="tail" { a.last=1 }
    opts := Options{trusted_profile=!settling, spawn_hook=audit_spawn, hook_ctx=&a, settle_ms=350, grace_ms=150, turn_ms=3000}
    d := driver(&opts)
    d.open = audit_open
    d.close = audit_close
    sink := agent.Event_Sink{ctx=&a,emit=audit_sink}
    token := agent.Cancel{ctx=&a,requested=proc(ctx:rawptr)->bool {return (^Audit)(ctx).flipped}}
    out := agent.run_turn(d,cfg,HELLO,sink,token,context.allocator)
    defer agent.free_outcome(&out,context.allocator)
    receipt := settling && posix.rmdir(marker)=={}
    fmt.printf("%s %s kind=%v unknown=%v result=%v events=%v receipt=%v timeout=%v closes=%d reaps=%d\n",name,mode,out.err.kind,out.err.unknown_outcome,out.result,a.events,receipt,a.timed_out,a.closes,a.reaps)
    testing.expect(t, a.pid.spawns==1 && out.attempts==1 && !out.err.retryable && out.close_error.kind==.None)
    testing.expect(t, a.closes==1 && a.reaps==1 && a.released)
    r := Run{pid=a.pid}
    expect_reaped(t,&r,name)
    testing.expect(t,out.err.unknown_outcome==(name=="settle_ack"))
    testing.expectf(t,a.timed_out==(name=="settle_ack"),"deadline mismatch %s",name)
    testing.expectf(t,receipt==settling,"missing denial receipt %s",name)
    testing.expect(t,a.flipped==(mode=="token" || mode=="close"))
    testing.expect(t,a.interrupts==int(settling) && a.ack==settling)
    full := agent.Usage{present={.Input,.Output,.Cached_Input,.Total,.Reasoning_Output,.Context_Window},input_tokens=7,output_tokens=3,total_tokens=42,reasoning_output_tokens=1,context_window=200000}
    zero := agent.Usage{present={.Total}}
    expected := [?]agent.Event{{kind=.TextDelta,text="Hel"},{kind=.Usage,usage=full},{kind=.Usage,usage=full},{kind=.Usage,usage=zero}}
    want := expected[:2]
    if settling { want=expected[1:2] }
    if name=="dup" { want=expected[:] }
    if name=="tail" { want=expected[:1] }
    testing.expect_value(t,len(a.events),len(want))
    for ev,i in want {
        if i<len(a.events) { testing.expect_value(t,a.events[i],ev) }
    }
    if name=="failure_first" {
        testing.expect(t,out.err.kind==.Codex && out.result=={})
    } else if mode=="token" || mode=="refuse" {
        testing.expectf(t,out.err.kind==.Cancelled && out.result=={},"expected cancellation and empty result %s %s",name,mode)
    } else {
        usage := full
        if name=="dup" { usage=zero }
        if name=="tail" { usage={} }
        testing.expect(t,out.err.kind==.None && out.result.result_text=="Hel" && out.result.usage==usage)
    }
}
@(test)
audit_delivery :: proc(t: ^testing.T) {
    for name in ([?]string{"dup","early_dup","failure_first"}) {audit_case(t,name)}
    for name in ([?]string{"settle_ack","settle_done"}) {audit_case(t,name,"refuse")}
    for name in ([?]string{"flush","tail"}) {
        for mode in ([?]string{"accept","refuse","close"}) {audit_case(t,name,mode)}
    }
}
@(test)
audit_last_callback :: proc(t: ^testing.T) {
    audit_case(t,"flush","token")
    audit_case(t,"tail","token")
}

@(private = "file")
Steer_Probe :: struct {
	binding, observed: Steer_Binding,
	calls, resolved, revoked: int,
	outcome: Steer_Result,
}

@(private = "file")
probe_steer_observe :: proc(ctx: rawptr, binding: Steer_Binding) {
	probe := (^Steer_Probe)(ctx)
	probe.binding = binding
	if binding == 0 {probe.revoked += 1} else {probe.observed = binding}
}

@(private = "file")
probe_steer_poll :: proc(ctx: rawptr, binding: Steer_Binding) -> (Steer_Command, bool) {
	probe := (^Steer_Probe)(ctx)
	if probe.calls != 0 || binding == 0 || binding != probe.binding {return {}, false}
	probe.calls += 1
	return {binding, 1, process.now_ms() + 1000, `keep "going"`}, true
}

@(private = "file")
probe_steer_result :: proc(ctx: rawptr, binding: Steer_Binding, ordinal: u32, outcome: Steer_Result) {
	probe := (^Steer_Probe)(ctx)
	if binding == probe.binding && ordinal == 1 {
		probe.resolved += 1
		probe.outcome = outcome
	}
}

@(test)
test_steer_uses_bound_turn_and_resolves_once :: proc(t: ^testing.T) {
	cases := [?]struct {name: string, want: Steer_Result}{
		{"steer_ok", .Delivered}, {"steer_rejected", .Failed},
		{"steer_wrong_turn", .Unknown}, {"steer_cross_reply", .Unknown}, {"steer_terminal", .Unknown},
	}
	previous: Steer_Binding
	for c in cases {
		s, ok := setup_scenario(t, c.name)
		if !ok {return}
		probe: Steer_Probe
		opts := Options{turn_ms = 3000, steer = {&probe, probe_steer_observe, probe_steer_poll, probe_steer_result}}
		r: Run
		exec(&r, config_for(s), HELLO, &opts)
		defer run_free(&r)
		testing.expect(t, probe.observed != 0 && probe.observed != previous && probe.binding == 0)
		testing.expect(t, probe.calls == 1 && probe.resolved == 1 && probe.revoked == 1)
		testing.expect_value(t, probe.outcome, c.want)
		if c.want == .Unknown {
			testing.expect(t, r.out.err.kind == .Transport && r.out.err.unknown_outcome)
		} else {
			testing.expect(t, r.out.err.kind == .None)
		}
		expect_reaped(t, &r, c.name)
		previous = probe.observed
	}
}

@(test)
test_steer_cancel_and_late_result_classify_write_boundary :: proc(t: ^testing.T) {
	states := [?]Steer_Write{.Queued, .Partial, .Sent}
	for write in states {
		r: Rig
		if !testing.expect(t, rig_open(&r)) {return}
		defer rig_close(&r)
		probe: Steer_Probe
		r.h.steer_hooks = {&probe, probe_steer_observe, probe_steer_poll, probe_steer_result}
		to_starting(r.h)
		testing.expect(t, probe.binding == 0)
		feed_line(r.h, REPLY3)
		if !testing.expect(t, probe.binding != 0) {return}
		r.h.steer.pending, r.h.steer.last, r.h.steer.write = 1, 1, write
		r.h.steer.deadline_ms = process.now_ms() + 1000
		request_cancel(r.h)
		testing.expect(t, probe.binding == 0 && probe.revoked == 1 && probe.resolved == 1)
		testing.expect_value(t, probe.outcome, Steer_Result.Failed if write == .Queued else Steer_Result.Unknown)
		feed_line(r.h, `{"id":5,"result":{"turnId":"turn-1"}}`)
		testing.expect(t, probe.resolved == 1)
		feed_line(r.h, `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"interrupted"}}}`)
		step(r.h, .Decide)
		testing.expect(t, r.h.core.terminal == .Interrupted && !r.h.core.unknown)
		want := Interruption_Receipt.Interrupted_No_Tools if write == .Queued else .Unavailable
		testing.expect_value(t, observe_interruption(r.h), want)
	}
}

@(private = "file")
Receipt_Probe :: struct {
	handle: rawptr, // lifetime: the direct session owner keeps scratch alive through close
	cancel, refuse, spontaneous, premature: bool,
	events: [dynamic]agent.Event,
	steer: Steer_Probe,
}

@(private = "file")
receipt_callback_check :: proc(p: ^Receipt_Probe) {
	if observe_interruption(p.handle) != .Unavailable {
		p.premature = true
	}
}

@(private = "file")
receipt_cancel :: proc(ctx: rawptr) -> bool {
	p := (^Receipt_Probe)(ctx)
	receipt_callback_check(p)
	return p.cancel
}

@(private = "file")
receipt_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	p := (^Receipt_Probe)(ctx)
	receipt_callback_check(p)
	owned := ev
	owned.text, _ = strings.clone(ev.text, context.temp_allocator)
	_, err := append(&p.events, owned)
	assert(err == nil)
	if ev.kind == .TextDelta && !p.spontaneous {
		p.cancel = !p.refuse
		return !p.refuse
	}
	return true
}

@(private = "file")
receipt_steer_observe :: proc(ctx: rawptr, binding: Steer_Binding) {
	p := (^Receipt_Probe)(ctx)
	receipt_callback_check(p)
	probe_steer_observe(&p.steer, binding)
}

@(private = "file")
receipt_steer_poll :: proc(ctx: rawptr, binding: Steer_Binding) -> (Steer_Command, bool) {
	p := (^Receipt_Probe)(ctx)
	receipt_callback_check(p)
	return probe_steer_poll(&p.steer, binding)
}

@(private = "file")
receipt_steer_result :: proc(ctx: rawptr, binding: Steer_Binding, ordinal: u32, result: Steer_Result) {
	p := (^Receipt_Probe)(ctx)
	receipt_callback_check(p)
	probe_steer_result(&p.steer, binding, ordinal, result)
}

@(private = "file")
Receipt_Case :: struct {
	name: string,
	terminal: Terminal,
	events: int,
	unknown, available: bool,
	kind: agent.Error_Kind,
	steer: Steer_Result,
}

@(private = "file")
live_receipt_case :: proc(t: ^testing.T, tc: Receipt_Case, close_fault: agent.Error_Kind = .None) {
	s, ok := setup_scenario(t, tc.name)
	if !ok {return}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	cfg := config_for(s)
	read_only := strings.has_prefix(tc.name, "receipt_ro_")
	if read_only {
		cfg.access = .ReadOnly
		cfg.accept_unproven_limits = true
	}
	rec: Pid_Rec
	opts := Options{trusted_profile = !read_only, spawn_hook = record_pid, hook_ctx = &rec,
		settle_ms = 750, grace_ms = 50, reap_ms = 2000, turn_ms = 5000}
	p := Receipt_Probe{
		cancel = tc.name == "receipt_early_cancel",
		refuse = tc.name == "receipt_refused",
		spontaneous = tc.name == "receipt_spontaneous",
	}
	p.events.allocator = context.temp_allocator
	if tc.steer != .None {
		opts.steer = {&p, receipt_steer_observe, receipt_steer_poll, receipt_steer_result}
	}
	d := driver(&opts)
	hp, opened := d.open(d.ctx, cfg, {}, a)
	testing.expect_value(t, opened.kind, agent.Error_Kind.None)
	if !testing.expect(t, hp != nil) {return}
	p.handle = hp
	testing.expect_value(t, observe_interruption(hp), Interruption_Receipt.Unavailable)
	result, err := d.prompt(hp, HELLO, 1, {ctx = &p, emit = receipt_emit}, {ctx = &p, requested = receipt_cancel}, a)
	h := (^Handle)(hp)
	want := Interruption_Receipt.Interrupted_No_Tools if tc.available else .Unavailable
	before := h.core
	steer_before := h.steer
	receipt := observe_interruption(hp)
	testing.expectf(t, receipt == want, "%s: receipt %v, expected %v", tc.name, receipt, want)
	testing.expect_value(t, observe_interruption(hp), want)
	testing.expect(t, h.core == before && h.steer == steer_before && !h.busy && !h.closed && !h.reaped)
	testing.expect(t, !p.premature && d.wait == nil && !err.retryable)
	testing.expect_value(t, err.kind, tc.kind)
	testing.expect_value(t, err.unknown_outcome, tc.unknown)
	testing.expect_value(t, result, agent.Turn_Result{})
	testing.expect_value(t, h.core.terminal, tc.terminal)
	testing.expect_value(t, len(p.events), tc.events)
	if len(p.events) > 0 {
		testing.expect_value(t, p.events[len(p.events) - 1], agent.Event{kind = .TextDelta, text = "Hel"})
	}
	if tc.name == "receipt_ro_active_tool" {
		testing.expect_value(t, h.tools.counts.started, u32(1))
		if len(p.events) > 0 {
			testing.expect_value(t, p.events[0], agent.Event{kind = .Warning, text = "tool started: execute"})
		}
	} else {
		// In particular, activity during settlement must never add ledger entries.
		testing.expect_value(t, h.tools.counts, agent.Tool_Counts{})
	}
	if tc.steer != .None {
		testing.expect(t, p.steer.observed != 0 && p.steer.binding == 0 && p.steer.revoked == 1)
		testing.expect(t, p.steer.calls == 1 && p.steer.resolved == 1)
		testing.expect_value(t, p.steer.outcome, tc.steer)
	}
	switch tc.name {
	case "receipt_ack_first", "receipt_ack_only", "receipt_error_ack_only":
		testing.expect(t, h.core.interrupt_acked && h.core.interrupts == 1)
	case "receipt_terminal_first":
		testing.expect(t, !h.core.interrupt_acked && h.core.interrupts == 1)
	case "receipt_early_cancel":
		testing.expect(t, !h.core.sent && h.core.interrupts == 0)
	case "receipt_rejected":
		testing.expect(t, h.core.rejected && !h.core.acked)
	}
	if close_fault == .Transport {
		// Deliberately consume the real fixture's status before the normal owner
		// closes. A valid prompt receipt cannot certify this cleanup.
		pid := posix.pid_t(rec.pid)
		testing.expect(t, posix.kill(pid, .SIGKILL) == {})
		status: c.int
		testing.expect_value(t, posix.waitpid(pid, &status, {}), pid)
	} else if close_fault == .CloseTimeout {
		// Inject the recorded overrun fact. A real scheduling race cannot be
		// relied on to force waitpid past its budget on every run.
		h.overrun = true
	}
	cerr := d.close(hp, a)
	p.handle = nil
	testing.expect_value(t, cerr.kind, close_fault)
	// Inspect cleanup bookkeeping in the still-owned arena. The API borrow
	// ended at close and only the copied enum is used after that point.
	testing.expect(t, rec.spawns == 1 && h.core.closes == 1 && h.closed && h.reaped)
	testing.expect(t, !process.stdin_open(&h.child) && !process.stdout_open(&h.child))
	testing.expect(t, h.rejects == 0 && core_safe(&h.core))
	testing.expect(t, !process.probe_pid_alive(rec.pid) && !process.probe_group_alive(rec.pid))
	if close_fault == .Transport {
		testing.expect(t, cerr.code == process.ECHILD && h.reap_fault && !h.reap_ok)
		testing.expect(t, h.core.releases == 1 && h.core.reaps == 0)
	} else {
		testing.expect(t, h.reap_ok && h.core.reaps == 1 && h.core.releases == 0)
	}
	if tc.name == "receipt_kill" {
		testing.expect_value(t, h.exit_code, i64(-9))
	}
	testing.expect_value(t, receipt, want)
}

@(test)
test_live_interruption_receipt :: proc(t: ^testing.T) {
	testing.expect_value(t, observe_interruption(nil), Interruption_Receipt.Unavailable)
	cases := [?]Receipt_Case{
		{"receipt_ack_first", .Interrupted, 1, false, true, .Cancelled, .None},
		{"receipt_terminal_first", .Interrupted, 1, false, true, .Cancelled, .None},
		{"receipt_spontaneous", .Interrupted, 1, false, true, .Cancelled, .None},
		{"receipt_ro_foreign", .Interrupted, 1, false, true, .Cancelled, .None},
		{"receipt_ack_only", .None, 1, true, false, .Cancelled, .None},
		{"receipt_error_ack_only", .None, 1, true, false, .Cancelled, .None},
		{"receipt_kill", .None, 1, true, false, .Cancelled, .None},
		{"receipt_eof", .None, 1, true, false, .Cancelled, .None},
		{"receipt_wrong_thread", .None, 1, true, false, .Cancelled, .None},
		{"receipt_wrong_turn", .None, 1, true, false, .Cancelled, .None},
		{"receipt_unscoped", .None, 1, true, false, .Cancelled, .None},
		{"receipt_conflict", .None, 1, true, false, .Cancelled, .None},
		{"receipt_bad_terminal", .Bad, 1, true, false, .Cancelled, .None},
		{"receipt_completed", .Completed, 1, false, false, .Cancelled, .None},
		{"receipt_failed", .Failed, 1, false, false, .Cancelled, .None},
		{"receipt_early_cancel", .None, 0, false, false, .Cancelled, .None},
		{"receipt_rejected", .None, 0, false, false, .Codex, .None},
		{"receipt_refused", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_locked_tool", .None, 1, true, false, .Cancelled, .None},
		{"receipt_ro_active_tool", .Interrupted, 2, true, false, .Cancelled, .None},
		{"receipt_ro_active_output", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_retained", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_late_tool", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_late_end", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_command_output", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_file_output", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_mcp_progress", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_terminal_interaction", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_ro_denied", .Interrupted, 1, false, false, .Cancelled, .None},
		{"receipt_steer_delivered", .Interrupted, 1, false, true, .Cancelled, .Delivered},
		{"receipt_steer_rejected", .Interrupted, 1, false, true, .Cancelled, .Failed},
		{"receipt_steer_pending", .Interrupted, 1, true, false, .Transport, .Unknown},
		{"receipt_steer_cross", .None, 0, true, false, .Transport, .Unknown},
		{"receipt_steer_wrong_turn", .None, 0, true, false, .Transport, .Unknown},
		{"receipt_steer_malformed", .None, 0, true, false, .Transport, .Unknown},
		{"receipt_steer_timeout", .None, 0, true, false, .Transport, .Unknown},
	}
	for tc in cases {
		live_receipt_case(t, tc)
	}
}

@(test)
test_interruption_receipt_requires_checked_close :: proc(t: ^testing.T) {
	tc := Receipt_Case{"receipt_ack_first", .Interrupted, 1, false, true, .Cancelled, .None}
	live_receipt_case(t, tc, .Transport)
	live_receipt_case(t, tc, .CloseTimeout)
}
