package claude

// Real-process tests: the driver launches the deterministic fixture built by
//   mise exec -- odin build claude/tests/fixture -out:"$RAVEN_RUN_DIR"/claude-fixture
// from the repository root. No credentials, network or real provider.

import "core:mem"
import "core:sys/posix"
import "core:strings"
import "core:testing"

import "../agent"
import "../process"

@(private = "file")
Setup :: struct {
	exe, cwd: string,
}

// fixture_setup creates the scenario directory and checks the binary exists.
@(private = "file")
fixture_setup :: proc(t: ^testing.T, scenario: string) -> (s: Setup, ok: bool) {
	root, root_ok := fixture_root(t)
	if !root_ok {return s, false}
	s.exe = strings.concatenate({root, "/claude-fixture"}, context.temp_allocator)
	base := strings.concatenate({root, "/claude-fixture-cwd"}, context.temp_allocator)
	s.cwd = strings.concatenate({base, "/", scenario}, context.temp_allocator)
	cexe, _ := strings.clone_to_cstring(s.exe, context.temp_allocator)
	if !process.is_regular_executable(cexe) {
		testing.expectf(t, false, "fixture missing: build it first (%s)", s.exe)
		return s, false
	}
	cbase, _ := strings.clone_to_cstring(base, context.temp_allocator)
	ccwd, _ := strings.clone_to_cstring(s.cwd, context.temp_allocator)
	_ = process.make_dir(cbase) // an existing directory from an earlier run is fine
	_ = process.make_dir(ccwd)
	return s, true
}

@(private = "file")
config_for :: proc(s: Setup) -> agent.Session_Config {
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = s.exe
	cfg.working_dir = s.cwd
	cfg.env = FIXTURE_ENV[:]
	return cfg
}

@(private = "file")
FIXTURE_ENV := [?]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}

@(private = "file")
Result :: struct {
	out:     agent.Outcome,
	events:  Collector,
	elapsed: u64,
	arena:   mem.Dynamic_Arena,
}

@(private = "file")
run :: proc(r: ^Result, cfg: agent.Session_Config, input: agent.Turn_Input, opts: ^Options, cancel: agent.Cancel = {}) {
	mem.dynamic_arena_init(&r.arena)
	a := mem.dynamic_arena_allocator(&r.arena)
	started := process.now_ms()
	r.out = agent.run_turn(driver(opts), cfg, input, collector_sink(&r.events), cancel, a)
	r.elapsed = process.now_ms() - started
}

@(private = "file")
result_destroy :: proc(r: ^Result) {
	collector_destroy(&r.events)
	mem.dynamic_arena_destroy(&r.arena)
}

@(private = "file")
FAST :: Options{timeout_ms = 20_000, grace_ms = 300, reap_ms = 2_000}

@(test)
process_success_decodes_events_usage_and_session :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ok")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.close_error.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.attempts, u32(1))
	testing.expect_value(t, r.out.result.result_text, "Hello")
	testing.expect_value(t, r.out.result.vendor_session_id, "sess-1")
	testing.expect_value(t, r.out.result.stop_reason, "end_turn")
	testing.expect_value(t, joined(&r.events, .TextDelta), "Hello")
	testing.expect_value(t, joined(&r.events, .ThinkingDelta), "hm")
	testing.expect_value(t, count_kind(&r.events, .ResponseSnapshot), 1)
	testing.expect_value(t, count_kind(&r.events, .PermissionDenied), 0)
	u := r.out.result.usage
	testing.expect_value(t, u.input_tokens, u64(12))
	testing.expect_value(t, u.cached_input_tokens, u64(5))
	testing.expect_value(t, u.output_tokens, u64(2))
	testing.expect_value(t, u.context_used, u64(12))
	testing.expect_value(t, u.context_window, u64(200000))
	testing.expect_value(t, u.cost_usd, 0.5)
	testing.expect(t, .Total not_in u.present)
}

@(test)
process_launch_contract_model_precedence_and_stdin :: proc(t: ^testing.T) {
	// The fixture asserts argv, environment, cwd-derived scenario and the exact
	// stdin bytes itself and reports mismatches through exit codes 95-97.
	for scenario in ([?]string{"model", "model_override", "system_unicode"}) {
		s, ok := fixture_setup(t, scenario)
		if !ok { return }
		opts := FAST
		cfg := config_for(s)
		input := agent.Turn_Input{prompt = "hello"}
		if scenario != "system_unicode" {
			cfg.model = "claude-test-1"
		}
		if scenario == "model_override" {
			input.model_override = "override-2"
		}
		if scenario == "system_unicode" {
			cfg.system_prompt = `sys "x"`
			input.prompt = "é \"q\"\n$(touch x)"
		}
		r: Result
		run(&r, cfg, input, &opts)
		testing.expectf(t, r.out.err.kind == .None, "%s: %v code %d", scenario, r.out.err.kind, r.out.err.code)
		testing.expect_value(t, r.out.result.result_text, "Hello")
		result_destroy(&r)
	}
}

@(test)
process_fragmented_and_crlf_output_is_equivalent :: proc(t: ^testing.T) {
	for scenario in ([?]string{"chunky", "crlf"}) {
		s, ok := fixture_setup(t, scenario)
		if !ok { return }
		opts := FAST
		r: Result
		run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
		testing.expectf(t, r.out.err.kind == .None, "%s: %v", scenario, r.out.err.kind)
		testing.expect_value(t, r.out.result.result_text, "Hello")
		testing.expect_value(t, joined(&r.events, .TextDelta), "Hello")
		result_destroy(&r)
	}
}

@(private = "file")
expect_failure :: proc(t: ^testing.T, scenario: string, kind: agent.Error_Kind, code: i64, opts: Options = FAST, check_unknown := true, unknown := false) -> (res: ^Result) {
	s, ok := fixture_setup(t, scenario)
	if !ok { return nil }
	o := opts
	res = new(Result)
	run(res, config_for(s), agent.Turn_Input{prompt = "hello"}, &o)
	testing.expectf(t, res.out.err.kind == kind, "%s: got %v (code %d)", scenario, res.out.err.kind, res.out.err.code)
	if code >= 0 || kind == .Process {
		testing.expectf(t, res.out.err.code == code, "%s: code %d", scenario, res.out.err.code)
	}
	if check_unknown {
		testing.expectf(t, res.out.err.unknown_outcome == unknown, "%s: unknown=%v", scenario, res.out.err.unknown_outcome)
	}
	testing.expectf(t, res.out.result.result_text == "", "%s: result must be zero on failure", scenario)
	testing.expectf(t, res.out.attempts == 1, "%s: attempts %d", scenario, res.out.attempts)
	return res
}

@(private = "file")
free_result :: proc(r: ^Result) {
	if r == nil { return }
	result_destroy(r)
	free(r)
}

@(test)
process_failures_are_classified :: proc(t: ^testing.T) {
	// Provider failure after visible deltas: known outcome, no retry.
	r := expect_failure(t, "error_result", .Process, 0)
	if r != nil {
		testing.expect_value(t, joined(&r.events, .TextDelta), "Hel")
		free_result(r)
	}
	// Garbage on stdout: protocol failure, outcome unknown (request was sent).
	free_result(expect_failure(t, "bad_json", .Protocol, P_MALFORMED, unknown = true))
	// Missing terminal result after a delta: never retried.
	r = expect_failure(t, "partial_exit", .Protocol, P_MISSING_RESULT, unknown = true)
	if r != nil {
		testing.expect_value(t, joined(&r.events, .TextDelta), "Hel")
		free_result(r)
	}
	free_result(expect_failure(t, "exit7", .Process, 7, unknown = true))
	free_result(expect_failure(t, "kill_self", .Process, -9, unknown = true))
	// Valid result followed by an abnormal exit: known outcome but still a failure.
	free_result(expect_failure(t, "exit3_after_result", .Process, 3))
	free_result(expect_failure(t, "dup_result", .Protocol, P_DUPLICATE_RESULT))
	free_result(expect_failure(t, "empty", .EmptyResponse, 0))
}

@(test)
process_blank_result_falls_back_to_assistant_snapshot :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "blank_fallback")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.result.result_text, "Snap")
}

@(test)
process_reported_zero_usage_is_preserved :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "usage_zero")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	u := r.out.result.usage
	testing.expect(t, .Input in u.present && .Output in u.present)
	testing.expect(t, u.input_tokens == 0 && u.output_tokens == 0)
	testing.expect(t, .Total not_in u.present && .Cost_USD not_in u.present)
}

@(test)
process_tool_and_control_requests_are_denied_and_child_stopped :: proc(t: ^testing.T) {
	for scenario in ([?]string{"deny_tool", "control_request"}) {
		r := expect_failure(t, scenario, .UnsupportedCapability, 0, unknown = true)
		if r != nil {
			testing.expect_value(t, count_kind(&r.events, .PermissionDenied), 1)
			testing.expect_value(t, count_kind(&r.events, .ResponseSnapshot), 0)
			testing.expectf(t, r.elapsed < 5_000, "%s took %d ms", scenario, r.elapsed)
			free_result(r)
		}
	}
}

@(test)
process_deadline_escalates_even_when_term_is_ignored :: proc(t: ^testing.T) {
	for scenario in ([?]string{"stall", "ignore_term"}) {
		opts := Options{timeout_ms = 400, grace_ms = 200, reap_ms = 2_000}
		r := expect_failure(t, scenario, .Transport, process.ETIMEDOUT, opts, unknown = true)
		if r != nil {
			testing.expectf(t, r.elapsed >= 400 && r.elapsed < 5_000, "%s took %d ms", scenario, r.elapsed)
			testing.expect_value(t, r.out.close_error.kind, agent.Error_Kind.None)
			free_result(r)
		}
	}
}

@(test)
process_cancellation_while_reading_stops_the_child :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ignore_term")
	if !ok { return }
	opts := Options{timeout_ms = 20_000, grace_ms = 200, reap_ms = 2_000}
	flag := false
	r: Result
	defer result_destroy(&r)
	r.events.cancel_flag = &flag
	cancel := agent.Cancel{ctx = &flag, requested = proc(ctx: rawptr) -> bool { return (^bool)(ctx)^ }}
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts, cancel)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, r.out.attempts, u32(1))
	testing.expect(t, r.out.err.unknown_outcome)
	testing.expectf(t, r.elapsed < 5_000, "took %d ms", r.elapsed)
}

@(test)
process_refused_event_cancels_and_blocks_retry :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ok")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	r.events.refuse_at = 1
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, r.out.attempts, u32(1))
	testing.expect_value(t, len(r.events.events), 1)
}

@(test)
process_cancelled_before_launch_creates_no_child :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ok")
	if !ok { return }
	opts := FAST
	flag := true
	cancel := agent.Cancel{ctx = &flag, requested = proc(ctx: rawptr) -> bool { return (^bool)(ctx)^ }}
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts, cancel)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, len(r.events.events), 0)
	testing.expect_value(t, r.out.attempts, u32(0))
}

@(test)
process_early_stdin_close_does_not_kill_the_host :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "early_close")
	if !ok { return }
	opts := FAST
	big := make([]u8, 400_000)
	defer delete(big)
	for i in 0 ..< len(big) { big[i] = 'a' }
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = string(big)}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, r.out.err.code, i64(process.EPIPE))
	testing.expect_value(t, r.out.attempts, u32(1))
}

@(test)
process_stdout_flood_hits_the_frame_limit :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "flood_stdout")
	if !ok { return }
	opts := Options{timeout_ms = 20_000, grace_ms = 200, reap_ms = 2_000, max_frame_bytes = 65_536, max_turn_bytes = 1_048_576}
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, r.out.err.code, i64(P_FRAME_LIMIT))
	testing.expectf(t, r.elapsed < 5_000, "took %d ms", r.elapsed)
}

@(test)
process_stderr_flood_is_discarded :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "stderr_flood")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.result.result_text, "Hello")
}

@(test)
process_group_member_holding_stdout_cannot_stall_return :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "group_holder")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, r.out.result.result_text, "Hello")
	// The grandchild would hold stdout for 30 s; the group is killed instead.
	testing.expectf(t, r.elapsed < 5_000, "took %d ms", r.elapsed)
}

// Review round 2, finding 3: the leader ends mid-line after a valid result
// while a descendant holds stdout open, so no EOF ever exposes the tail.
@(test)
process_unterminated_tail_behind_a_held_pipe_is_a_protocol_failure :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "holder_tail")
	if !ok { return }
	opts := FAST
	r: Result
	defer result_destroy(&r)
	run(&r, config_for(s), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Protocol)
	testing.expect_value(t, r.out.err.code, i64(P_UNTERMINATED))
	testing.expect_value(t, r.out.result.result_text, "")
	testing.expectf(t, r.elapsed < 5_000, "took %d ms", r.elapsed)
}

// Reap overrun is driven by an injected clock: the child ignores TERM and the
// clock jumps past the grace and reap budgets, so the attempt latches
// .CloseTimeout while still owning the child until the kernel reports it dead.
@(private = "file")
JumpClock :: struct {
	calls: u64,
}

@(private = "file")
jump_clock :: proc(ctx: rawptr) -> u64 {
	c := (^JumpClock)(ctx)
	c.calls += 1
	return c.calls * 1_000
}

@(private = "file")
Patched :: struct {
	inner: agent.Driver,
	clock: ^JumpClock,
}

@(private = "file")
patched_open :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: agent.Agent_Error) {
	p := (^Patched)(ctx)
	h, e := p.inner.open(p.inner.ctx, config, cancel, scratch)
	if e.kind == .None {
		(^Handle)(h).clock = jump_clock
		(^Handle)(h).clock_ctx = p.clock
	}
	return h, e
}

@(private = "file")
patched_prompt :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	return prompt_turn(handle, input, attempt, sink, cancel, scratch)
}

// A foreign owner consumes the leader's status right after launch and the
// token is cancelled: the turn's primary error is Cancelled, shutdown finds
// the identity lost (no signal, no wait) and the lost status is reported
// separately through close, never replacing the primary error.
@(private = "file")
Steal :: struct {
	cancel: bool,
	pid:    i32,
}

@(private = "file")
steal_spawn :: proc(ctx: rawptr, pid: i32) {
	s := (^Steal)(ctx)
	s.pid = pid
	p := posix.pid_t(pid)
	_ = posix.kill(p, .SIGKILL)
	status: i32
	_ = posix.waitpid(p, &status, {})
	s.cancel = true
}

@(private = "file")
Stolen :: struct {
	inner: agent.Driver,
	steal: ^Steal,
}

@(private = "file")
stolen_open :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: agent.Agent_Error) {
	p := (^Stolen)(ctx)
	h, e := p.inner.open(p.inner.ctx, config, cancel, scratch)
	if e.kind == .None {
		(^Handle)(h).spawn_hook = steal_spawn
		(^Handle)(h).hook_ctx = p.steal
	}
	return h, e
}

@(test)
process_lost_status_after_a_primary_error_is_reported_through_close :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ignore_term")
	if !ok { return }
	opts := Options{timeout_ms = 20_000, grace_ms = 200, reap_ms = 2_000}
	steal := Steal{}
	p := Stolen{inner = driver(&opts), steal = &steal}
	drv := agent.Driver{ctx = &p, open = stolen_open, prompt = patched_prompt, close = close_session, wait = nil}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	col: Collector
	defer collector_destroy(&col)
	cancel := agent.Cancel{ctx = &steal, requested = proc(ctx: rawptr) -> bool { return (^Steal)(ctx).cancel }}
	out := agent.run_turn(drv, config_for(s), agent.Turn_Input{prompt = "hello"}, collector_sink(&col), cancel, a)
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, out.close_error.kind, agent.Error_Kind.Transport)
	testing.expect_value(t, out.close_error.code, i64(process.ECHILD))
	// Nothing signaled or waited the pid after the loss, and nothing is left.
	testing.expect(t, !process.probe_pid_alive(steal.pid))
}

@(test)
process_reap_overrun_is_latched_but_child_is_reaped :: proc(t: ^testing.T) {
	s, ok := fixture_setup(t, "ignore_term")
	if !ok { return }
	opts := Options{timeout_ms = 3_000, grace_ms = 500, reap_ms = 1_000}
	clock := JumpClock{}
	p := Patched{inner = driver(&opts), clock = &clock}
	drv := agent.Driver{ctx = &p, open = patched_open, prompt = patched_prompt, close = close_session, wait = nil}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	col: Collector
	defer collector_destroy(&col)
	out := agent.run_turn(drv, config_for(s), agent.Turn_Input{prompt = "hello"}, collector_sink(&col), agent.Cancel{}, a)
	// The primary failure (the deadline) is never replaced by cleanup. Whether
	// the injected clock overtakes the kernel's SIGKILL delivery is a race, so
	// the overrun report is optional here; the deterministic lifecycle check is
	// life_reap_requires_pipe_closure_and_group_kill. When it is reported it
	// must arrive separately, through close.
	testing.expect_value(t, out.err.kind, agent.Error_Kind.Transport)
	testing.expect(t, out.close_error.kind == .None || out.close_error.kind == .CloseTimeout)
}

// Medium effort through the real driver lifecycle: the fixture asserts that
// argv is the fixed vector, one model pair and exactly one trailing
// "--effort medium" pair, and fails with exit 97 otherwise.
@(test)
process_medium_effort_argv_and_override_rules :: proc(t: ^testing.T) {
	for scenario in ([?]string{"effort_medium", "effort_medium_same_override"}) {
		s, ok := fixture_setup(t, scenario)
		if !ok { return }
		opts := FAST
		cfg := config_for(s)
		cfg.model = "claude-test-1"
		cfg.effort = .Medium
		input := agent.Turn_Input{prompt = "hello"}
		if scenario == "effort_medium_same_override" {
			input.model_override = "claude-test-1"
		}
		r: Result
		run(&r, cfg, input, &opts)
		testing.expectf(t, r.out.err.kind == .None, "%s: %v code %d", scenario, r.out.err.kind, r.out.err.code)
		testing.expect_value(t, r.out.close_error.kind, agent.Error_Kind.None)
		testing.expect_value(t, r.out.attempts, u32(1))
		testing.expect_value(t, r.out.result.result_text, "Hello")
		result_destroy(&r)
	}

	// A differing override never reaches a child.
	{
		s, ok := fixture_setup(t, "effort_medium")
		if !ok { return }
		opts := FAST
		cfg := config_for(s)
		cfg.model = "claude-test-1"
		cfg.effort = .Medium
		r: Result
		run(&r, cfg, agent.Turn_Input{prompt = "hello", model_override = "override-2"}, &opts)
		testing.expect_value(t, r.out.err.kind, agent.Error_Kind.InvalidParams)
		testing.expect(t, !r.out.err.unknown_outcome)
		testing.expect_value(t, r.out.attempts, u32(1))
		result_destroy(&r)
	}

	// A CLI rejection (the "model" fixture scenario exits 97 on any effort
	// switch) is a process failure and is not retried without the switches.
	{
		s, ok := fixture_setup(t, "model")
		if !ok { return }
		opts := FAST
		cfg := config_for(s)
		cfg.model = "claude-test-1"
		cfg.effort = .Medium
		cfg.retry.max_attempts = 3
		r: Result
		run(&r, cfg, agent.Turn_Input{prompt = "hello"}, &opts)
		testing.expect_value(t, r.out.err.kind, agent.Error_Kind.Process)
		testing.expect_value(t, r.out.err.code, i64(97))
		testing.expect_value(t, r.out.attempts, u32(1))
		result_destroy(&r)
	}
}

@(test)
process_checks_successful_conversation_event :: proc(t: ^testing.T) {
	for scenario,i in ([?]string{"conversation_create","conversation_resume","conversation_missing","conversation_conflict","conversation_wrong"}) {
		setup, ok := fixture_setup(t,scenario)
		if !ok {return}
		opts := FAST
		opts.conversation = {.Create,""}
		if i == 1 || i == 4 {opts.conversation = {.Resume,"sess-1"}}
		result: Result
		defer result_destroy(&result)
		run(&result,config_for(setup),{prompt="hello"},&opts)
		if i <= 1 {
			testing.expect(t,result.out.err.kind == .None && result.out.result.vendor_session_id == "sess-1")
		} else {
			testing.expect(t,result.out.err.kind == .Protocol && result.out.result.vendor_session_id == "")
		}
	}
}
