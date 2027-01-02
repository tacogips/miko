package main

// External consumer: only the public pi_rpc.driver and agent.run_turn, with the
// real synthetic child (pi_rpc/tests/fixture) as the peer. Usage:
//   consumer FIXTURE_EXECUTABLE RUN_DIRECTORY
// RUN_DIRECTORY is private to this run; the coordinator owns its cleanup. The
// consumer creates one working directory per case and one shared scratch root
// with a sentinel file, and never touches anything else.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:sys/posix"
import a "../../../agent"
import pi "../.."

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	setenv :: proc(name, value: cstring, overwrite: c.int) -> c.int ---
}

WNOHANG :: 1 // waitpid option: return at once when no child has changed state

fixture, root, scratch: string
counter: int

// The driver takes one absolute deadline before encoding and launch.
// In this single-threaded consumer only, pause its Darwin monotonic clock
// until the peer reaches the operation under test. Bound a missing marker
// so the driver can still time out and reap the child before we fail.
gate: struct {
	marker: cstring,
	start, paused: u64,
	ready: bool,
}

@(export, link_name = "clock_gettime_nsec_np")
consumer_clock :: proc "c" (id: c.int) -> u64 {
	ts: posix.timespec
	if posix.clock_gettime(posix.Clock(id), &ts) != .OK {
		return 0
	}
	now := u64(ts.tv_sec) * 1_000_000_000 + u64(ts.tv_nsec)
	if id != 4 || gate.marker == nil { // CLOCK_MONOTONIC_RAW
		return now
	}
	if gate.start == 0 {
		gate.start = now
	}
	if !gate.ready {
		gate.paused = min(now - gate.start, 10_000_000_000)
		gate.ready = now - gate.start == gate.paused && posix.access(gate.marker, {}) == .OK
	}
	return now - gate.paused
}

expect :: proc(ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL %s (%v)", what, loc)
		os.exit(1)
	}
}

open_descriptors :: proc() -> int {
	count := 0
	for fd in 0 ..< 1024 {
		if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd.GETFD) >= 0 {
			count += 1
		}
	}
	return count
}

// No child of this process may remain, running or waitable.
no_children :: proc() -> bool {
	status: c.int
	return waitpid(-1, &status, WNOHANG) == -1
}

slurp :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return ""
	}
	return string(data)
}

value_of :: proc(text, prefix: string) -> string {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, prefix) {
			return line[len(prefix):]
		}
	}
	return ""
}

pid_of :: proc(path, prefix: string) -> c.int {
	n, ok := strconv.parse_int(value_of(slurp(path), prefix))
	if !ok {
		return 0
	}
	return c.int(n)
}

alive :: proc(pid: c.int) -> bool {
	return pid > 1 && kill(pid, 0) == 0
}

// --- allocation control ------------------------------------------------------------

Fault :: struct {
	backing:         mem.Allocator,
	calls, fail_at:  int,
	fired:           bool,
}

fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// --- one turn ------------------------------------------------------------------------

Config_Edit :: #type proc(c: ^a.Session_Config)
Input_Edit :: #type proc(i: ^a.Turn_Input)

png := []a.Image_Input{{mime_type = "image/png", data_base64 = "AA"}}

Case :: struct {
	scenario:         string,
	prompt:           string,
	model:            string,
	credential:       string,
	grant_model:      bool,
	grant_other:      string, // grant this model instead of the requested one
	grant_credential: bool,
	turn_ms:          u64,
	cancel_on_delta:  bool,
	refuse_on_delta:  bool,
	fail_at:          int,
	edit:             Config_Edit,
	edit_input:       Input_Edit,
}

Sink_State :: struct {
	text:                  [dynamic]u8,
	events, warnings:      int,
	cancel_on_delta:       bool,
	refuse_on_delta:       bool,
	cancelled:             bool,
}

on_event :: proc(ctx: rawptr, e: a.Event) -> bool {
	s := (^Sink_State)(ctx)
	#partial switch e.kind {
	case .TextDelta:
		append(&s.text, ..transmute([]u8)e.text)
		s.events += 1
		if s.cancel_on_delta {
			s.cancelled = true
		}
		if s.refuse_on_delta {
			return false
		}
	case .Warning:
		s.warnings += 1
	}
	return true
}

is_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Sink_State)(ctx).cancelled
}

Result :: struct {
	out:         a.Outcome,
	text:        string,
	events:      int,
	warnings:    int,
	dir:         string,
	peak:        int,
	fired:       bool,
	track:       ^mem.Tracking_Allocator,
	fault:       ^Fault,
	state:       ^Sink_State,
	elapsed_ms:  i64,
}

execute :: proc(c: Case) -> Result {
	r: Result
	counter += 1
	r.dir = fmt.aprintf("%s/case-%d", root, counter)
	_ = os.make_directory(r.dir)
	assert(os.write_entire_file(fmt.aprintf("%s/scenario", r.dir), c.scenario) == nil)
	opts := pi.Options{executable = fixture, working_dir = r.dir, scratch_root = scratch, turn_ms = c.turn_ms, grace_ms = 150, reap_ms = 1500}
	if opts.turn_ms == 0 {
		opts.turn_ms = 8000
	}
	if c.grant_model {
		opts.allowed_models = {c.model if c.grant_other == "" else c.grant_other}
	}
	opts.live_credential = c.grant_credential
	cfg := a.default_config(.PiRpc)
	cfg.accept_unproven_limits = true
	cfg.retry = {max_attempts = 1}
	cfg.model = c.model
	if c.credential != "" {
		cfg.extra_env = {{"OPENROUTER_API_KEY", c.credential}}
	}
	if c.edit != nil {
		c.edit(&cfg)
	}
	input := a.Turn_Input{prompt = c.prompt if c.prompt != "" else "hello"}
	if c.edit_input != nil {
		c.edit_input(&input)
	}
	r.state = new(Sink_State)
	r.state.cancel_on_delta = c.cancel_on_delta
	r.state.refuse_on_delta = c.refuse_on_delta
	r.state.text = make([dynamic]u8, 0, 0)
	r.track = new(mem.Tracking_Allocator)
	mem.tracking_allocator_init(r.track, context.allocator)
	r.fault = new(Fault)
	r.fault.backing = mem.tracking_allocator(r.track)
	r.fault.fail_at = c.fail_at
	alloc := mem.Allocator{procedure = fault_proc, data = r.fault}
	sink := a.Event_Sink{ctx = r.state, emit = on_event}
	cancel := a.Cancel{ctx = r.state, requested = is_cancelled}
	before := open_descriptors()
	if c.scenario == "stall" || c.scenario == "silent" || c.scenario == "held_pipe" {
		gate.marker = fmt.caprintf("%s/ready", r.dir)
	}
	r.out = a.run_turn(pi.driver(&opts), cfg, input, sink, cancel, alloc)
	if gate.marker != nil {
		expect(gate.ready, fmt.tprintf("%s fixture reached timeout point", c.scenario))
		free(rawptr(gate.marker))
		gate = {}
	}
	expect(open_descriptors() == before, "descriptors closed")
	expect(no_children(), "children reaped")
	r.text = string(r.state.text[:])
	r.events = r.state.events
	r.warnings = r.state.warnings
	r.peak = int(r.track.peak_memory_allocated)
	r.fired = r.fault.fired
	return r
}

finish :: proc(r: ^Result) {
	alloc := mem.Allocator{procedure = fault_proc, data = r.fault}
	a.free_outcome(&r.out, alloc)
	expect(len(r.track.allocation_map) == 0, "no leaked allocation")
	expect(len(r.track.bad_free_array) == 0, "no bad free")
	mem.tracking_allocator_destroy(r.track)
	delete(r.state.text)
	free(r.state)
	free(r.track)
	free(r.fault)
}

// The private run directory the child saw is gone; the sentinel next to it is not.
scratch_clean :: proc(r: Result) {
	home := value_of(slurp(fmt.aprintf("%s/launch.txt", r.dir)), "home:")
	if home != "" {
		expect(!os.exists(home), "private home removed")
		expect(!os.exists(home[:len(home) - len("/home")]), "private directory removed")
	}
	expect(os.exists(fmt.aprintf("%s/sentinel", scratch)), "sentinel intact")
}

launch_text :: proc(r: Result) -> string {
	return slurp(fmt.aprintf("%s/launch.txt", r.dir))
}

commands_text :: proc(r: Result) -> string {
	return slurp(fmt.aprintf("%s/commands.log", r.dir))
}

child_pid :: proc(r: Result) -> c.int {
	return pid_of(fmt.aprintf("%s/launch.txt", r.dir), "pid:")
}

ok_turn :: proc(r: Result) {
	expect(r.out.err.kind == .None && r.out.close_error.kind == .None && r.out.attempts == 1, "turn succeeded")
	scratch_clean(r)
}

fail_turn :: proc(r: Result, kind: a.Error_Kind, what: string) {
	fmt.printfln("  %s: %v %q", what, r.out.err.kind, r.out.err.message)
	expect(r.out.err.kind == kind, what)
	expect(r.out.result.result_text == "", "no result text on failure")
	expect(r.out.close_error.kind == .None, "clean release after failure")
	scratch_clean(r)
	pid := child_pid(r)
	expect(pid == 0 || !alive(pid), "child gone")
}

// Rejected before spawn: the fixture never ran.
denied :: proc(r: Result, kind: a.Error_Kind, what: string) {
	expect(r.out.err.kind == kind && !r.out.err.unknown_outcome, what)
	expect(!os.exists(fmt.aprintf("%s/launch.txt", r.dir)), "no child launched")
	scratch_clean(r)
}

EXPECTED_ARGS :: "arg:--mode\narg:rpc\narg:--no-session\narg:--no-extensions\narg:--no-skills\narg:--no-prompt-templates\narg:--no-themes\narg:--no-context-files\narg:--no-mcp\narg:--no-approve\narg:--no-tools\n"

main :: proc() {
	expect(len(os.args) == 3, "usage: consumer FIXTURE RUN_DIRECTORY")
	fixture = os.args[1]
	root = os.args[2]
	scratch = fmt.aprintf("%s/scratch", root)
	_ = os.make_directory(scratch)
	assert(os.write_entire_file(fmt.aprintf("%s/sentinel", scratch), "keep") == nil)
	setenv("PI_TEST_CANARY", "1", 1)

	// Streaming, LF framing, fragmented Unicode, direct argv and an empty base environment.
	{
		r := execute({scenario = "normal"})
		ok_turn(r)
		expect(r.out.result.result_text == "hello world" && r.text == "hello world", "text and display match")
		expect(r.out.result.stop_reason == "end_turn" && r.out.result.vendor_session_id == "", "stop reason without session")
		launched := launch_text(r)
		expect(strings.has_prefix(launched, EXPECTED_ARGS), "argv in policy order")
		for name in ([?]string{"env:HOME", "env:TMP", "env:TEMP", "env:TMPDIR"}) {
			expect(strings.contains(launched, name), "private env present")
		}
		expect(!strings.contains(launched, "OPENROUTER_API_KEY"), "no credential by default")
		commands := commands_text(r)
		expect(strings.contains(commands, `{"type":"get_state","id":"noko-1"}`), "get_state delivered")
		expect(strings.contains(commands, `{"type":"prompt","id":"noko-2","message":"hello"}`), "prompt delivered once")
		expect(strings.count(commands, `"type":"prompt"`) == 1, "single prompt")
		finish(&r)
	}

	// Independent grants: the model, the credential and both, and denial before spawn.
	{
		both := Case{scenario = "normal", model = "vendor/model", credential = "synthetic-key-123456", grant_model = true, grant_credential = true}
		r := execute(both)
		ok_turn(r)
		launched := launch_text(r)
		expect(strings.contains(launched, "arg:--provider\narg:openrouter\narg:--model\narg:vendor/model\n"), "model argv")
		expect(strings.contains(launched, "env:OPENROUTER_API_KEY"), "credential granted")
		commands := commands_text(r)
		expect(strings.contains(commands, `{"type":"set_model","id":"noko-2","provider":"openrouter","modelId":"vendor/model"}`), "set_model delivered")
		expect(strings.contains(commands, `"id":"noko-3","message":"hello"`), "prompt follows set_model")
		finish(&r)

		for variant in 0 ..< 4 {
			c := both
			c.scenario = "normal"
			switch variant {
			case 0:
				c.grant_model = false
			case 1:
				c.grant_credential = false
			case 2:
				c.model = "vendor/other"
				c.grant_other = "vendor/model"
			case 3:
				c.model = "bad model"
				c.grant_model = true
			}
			d := execute(c)
			denied(d, .UnsupportedCapability, "independent grant required")
			finish(&d)
		}
		// A model grant does not admit the credential and the reverse; the placeholder needs neither.
		only_model := execute({scenario = "normal", model = "vendor/model", grant_model = true})
		ok_turn(only_model)
		expect(!strings.contains(launch_text(only_model), "OPENROUTER_API_KEY"), "model grant admits no credential")
		finish(&only_model)
		only_key := execute({scenario = "normal", model = "pi", credential = "synthetic-key-123456", grant_credential = true})
		ok_turn(only_key)
		expect(strings.contains(launch_text(only_key), "env:OPENROUTER_API_KEY") && !strings.contains(launch_text(only_key), "--provider"), "credential grant admits no model")
		finish(&only_key)
	}

	// Unsupported options and reuse are refused before any child exists.
	{
		edits := [?]Config_Edit{
			proc(c: ^a.Session_Config) {c.session_reuse = true},
			proc(c: ^a.Session_Config) {c.vendor_session_id = "s-1"},
			proc(c: ^a.Session_Config) {c.executable = "/bin/sh"},
			proc(c: ^a.Session_Config) {c.effort = .High},
			proc(c: ^a.Session_Config) {c.system_prompt = "x"},
			proc(c: ^a.Session_Config) {c.retry = {max_attempts = 3}},
		}
		for edit in edits {
			r := execute({scenario = "normal", edit = edit})
			expect(r.out.err.kind != .None && !r.out.err.unknown_outcome, "unsupported option refused")
			expect(!os.exists(fmt.aprintf("%s/launch.txt", r.dir)), "no child launched")
			finish(&r)
		}
		inputs := [?]Input_Edit{
			proc(i: ^a.Turn_Input) {i.model_override = "m"},
			proc(i: ^a.Turn_Input) {i.output_schema_json = "{}"},
			proc(i: ^a.Turn_Input) {i.effort_override = .Low},
			proc(i: ^a.Turn_Input) {i.images = png},
		}
		for edit in inputs {
			r := execute({scenario = "normal", edit_input = edit})
			expect(r.out.err.kind != .None, "unsupported input refused")
			expect(!os.exists(fmt.aprintf("%s/launch.txt", r.dir)), "no child launched")
			finish(&r)
		}
	}

	// Dialogs are cancelled and fail closed; no approval is ever requested.
	for scenario in ([?]string{"dialog", "unknown_dialog"}) {
		r := execute({scenario = scenario})
		fail_turn(r, .UnsupportedCapability, scenario)
		expect(r.warnings >= 1 && r.out.err.unknown_outcome, "dialog warning and uncertain delivery")
		expect(strings.contains(commands_text(r), `{"type":"extension_ui_response","id":"dialog-1","cancelled":true}`), "dialog cancelled")
		finish(&r)
	}
	{
		r := execute({scenario = "notify"})
		ok_turn(r)
		expect(r.out.result.result_text == "quiet", "fire-and-forget UI request is inert")
		finish(&r)
	}

	// Distinct failures: malformed, oversized, exit, death, tool, unknown event, rejected prompt.
	Failure :: struct {
		scenario: string,
		kind:     a.Error_Kind,
		unknown:  bool,
	}
	failures := [?]Failure{
		{"malformed", .Protocol, true},
		{"oversized", .Protocol, true},
		{"exit", .Process, true},
		{"die", .Process, true},
		{"tool", .UnsupportedCapability, true},
		{"unknown_event", .UnsupportedCapability, true},
		{"prompt_failed", .Process, false},
		{"bad_disposition", .Protocol, true},
		{"stale_reply", .Protocol, true},
		{"conflicting_reply", .Protocol, true},
		{"handled_then_text", .Protocol, true},
		{"drop_settled", .Process, true},
		{"duplicate_settled", .Protocol, true},
		{"late_output", .Protocol, true},
		{"late_flood", .Protocol, true},
		{"trailing_partial", .Protocol, true},
		{"nonzero_exit", .Process, true},
		{"retry_reordered", .Protocol, true},
		{"retry_partial", .Protocol, true},
		{"retry_repeated", .Protocol, true},
		{"retry_conflict", .Protocol, true},
		{"retry_mixed", .Protocol, true},
		{"conflict_summary", .Protocol, true},
		{"usage_bad", .Protocol, true},
		{"empty", .EmptyResponse, false},
		{"frame_flood", .Protocol, true},
		{"byte_flood", .Protocol, true},
		{"cap_text_over", .Protocol, true},
		{"state_fail", .Process, false},
	}
	for f in failures {
		r := execute({scenario = f.scenario})
		fail_turn(r, f.kind, f.scenario)
		expect(r.out.err.unknown_outcome == f.unknown, fmt.aprintf("%s delivery certainty", f.scenario))
		finish(&r)
	}
	{
		r := execute({scenario = "model_conflict", model = "vendor/model", grant_model = true})
		fail_turn(r, .UnsupportedCapability, "contradictory model state")
		expect(r.out.err.code == a.MODEL_REFUSED, "model refused code")
		finish(&r)
		r = execute({scenario = "model_reject", model = "vendor/model", grant_model = true})
		fail_turn(r, .Process, "rejected model selection")
		expect(!strings.contains(commands_text(r), `"type":"prompt"`), "no prompt after a failed selection")
		finish(&r)
	}

	// Handled alone permits empty text.
	{
		r := execute({scenario = "handled"})
		ok_turn(r)
		expect(r.out.result.result_text == "" && r.out.result.stop_reason == "handled", "handled disposition")
		finish(&r)
	}

	// Provider errors: sanitized, status and fixed code kept, 429 retryable; recovery and its totals.
	for scenario in ([?]string{"retry_failure", "error"}) {
		r := execute({scenario = scenario})
		fail_turn(r, .Transport, scenario)
		message := r.out.err.message
		expect(r.out.err.code == 429 && r.out.err.retryable && !r.out.err.unknown_outcome, "429 is retryable and definitive")
		expect(strings.contains(message, "provider_error_code=tpm_rate_limit_exceeded") && strings.contains(message, "retryable"), "fixed code and retry hint")
		expect(!strings.contains(message, "secret-token") && !strings.contains(message, "raw"), "provider text not reflected")
		finish(&r)
	}
	{
		r := execute({scenario = "retry_success"})
		ok_turn(r)
		u := r.out.result.usage
		expect(r.out.result.result_text == "pong" && r.text == "pong", "recovered answer")
		expect(u.present == {.Input, .Output, .Cost_USD}, "usage presence")
		expect(u.input_tokens == 456 && u.output_tokens == 4 && u.cost_usd == 0.125, "recovered totals, not summed")
		finish(&r)
		r = execute({scenario = "usage"})
		ok_turn(r)
		u = r.out.result.usage
		expect(u.present == {.Input, .Output, .Total} && u.input_tokens == 7 && u.output_tokens == 3 && u.total_tokens == 42, "vendor total kept")
		finish(&r)
		r = execute({scenario = "usage_zero"})
		ok_turn(r)
		u = r.out.result.usage
		expect(u.present == {.Input, .Cost_USD} && u.input_tokens == 0 && u.cost_usd == 0, "zero is present")
		finish(&r)
	}

	// Redaction across delta boundaries covers the credential and the private paths.
	{
		key := "synthetic-key-123456"
		r := execute({scenario = "secret_delta", model = "pi", credential = key, grant_credential = true})
		ok_turn(r)
		home := value_of(launch_text(r), "home:")
		expect(len(r.text) > 0 && !strings.contains(r.text, key) && !strings.contains(r.text, key[:10]) && !strings.contains(r.text, home), "display redacted")
		expect(!strings.contains(r.out.result.result_text, key) && !strings.contains(r.out.result.result_text, home), "result redacted")
		finish(&r)
	}

	// Cap edges: exactly the display limit passes; skipped output keeps memory bounded.
	{
		r := execute({scenario = "cap_text", turn_ms = 30000})
		ok_turn(r)
		expect(len(r.out.result.result_text) == 4 * 1024 * 1024, "display cap edge")
		finish(&r)
		r = execute({scenario = "skip_flood", turn_ms = 30000})
		ok_turn(r)
		expect(r.out.result.result_text == "done", "skipped frames do not change the answer")
		expect(r.peak < 12 * 1024 * 1024, "skipped output keeps peak memory bounded")
		fmt.printfln("  skip_flood peak %d bytes", r.peak)
		finish(&r)
	}

	// Cancellation on a delta: observed abort, ignored termination, group gone.
	{
		r := execute({scenario = "cancel", cancel_on_delta = true})
		expect(r.out.err.kind == .Cancelled && r.out.err.unknown_outcome && r.out.close_error.kind == .None, "cancelled with uncertain delivery")
		expect(strings.contains(commands_text(r), `{"type":"abort","id":"noko-3"}`), "abort delivered with a fresh ID")
		expect(!alive(child_pid(r)), "child ignoring TERM was killed")
		scratch_clean(r)
		finish(&r)
		r = execute({scenario = "cancel", refuse_on_delta = true})
		expect(r.out.err.kind == .Cancelled && strings.contains(commands_text(r), `"type":"abort"`), "sink refusal aborts")
		expect(!alive(child_pid(r)), "child gone after refusal")
		finish(&r)
	}

	// Stalled writer, silent peer and held pipes end at the deadline with the group gone.
	{
		big, _ := make([]u8, 2 * 1024 * 1024)
		for &b in big {
			b = 'a'
		}
		r := execute({scenario = "stall", turn_ms = 1500, prompt = string(big)})
		fail_turn(r, .Transport, "stalled write")
		expect(r.out.err.code == pi.TIMEOUT_CODE && r.out.err.unknown_outcome, "timeout with uncertain delivery")
		expect(!strings.contains(commands_text(r), `"type":"abort"`), "no abort into a half written command")
		finish(&r)
		delete(big)
		r = execute({scenario = "silent", turn_ms = 700})
		fail_turn(r, .Transport, "silent peer")
		expect(r.out.err.code == pi.TIMEOUT_CODE && !r.out.err.unknown_outcome, "setup timeout never exposed the prompt")
		finish(&r)
		r = execute({scenario = "held_pipe", turn_ms = 1500})
		fail_turn(r, .Transport, "held pipe")
		grandchild := pid_of(fmt.aprintf("%s/grandchild.pid", r.dir), "")
		// shutdown reaps the leader. The orphan's new parent reaps it
		// asynchronously after the residual group receives SIGKILL.
		expect(grandchild > 1, "held pipe fixture recorded the descendant")
		start := time.tick_now()
		for alive(grandchild) && time.tick_since(start) < pi.REAP_MAX_MS * time.Millisecond {
			time.sleep(time.Millisecond)
		}
		expect(!alive(grandchild), "descendant holding the pipe killed")
		finish(&r)
	}

	// Repeated invocations through one driver and one Options.
	{
		before := open_descriptors()
		for _ in 0 ..< 3 {
			r := execute({scenario = "usage"})
			ok_turn(r)
			finish(&r)
		}
		expect(open_descriptors() == before, "descriptors stable across turns")
	}

	// A handle is one prompt: a second prompt on it is refused, close stays clean.
	{
		counter += 1
		dir := fmt.aprintf("%s/case-%d", root, counter)
		_ = os.make_directory(dir)
		assert(os.write_entire_file(fmt.aprintf("%s/scenario", dir), "usage") == nil)
		opts := pi.Options{executable = fixture, working_dir = dir, scratch_root = scratch, turn_ms = 8000, grace_ms = 150, reap_ms = 1500}
		d := pi.driver(&opts)
		cfg := a.default_config(.PiRpc)
		cfg.accept_unproven_limits = true
		cfg.retry = {max_attempts = 1}
		handle, err := d.open(d.ctx, cfg, {}, context.allocator)
		expect(err.kind == .None && handle != nil, "open")
		first, first_err := d.prompt(handle, {prompt = "hello"}, 1, {}, {}, context.allocator)
		expect(first_err.kind == .None && first.result_text == "ok", "first prompt")
		_, second_err := d.prompt(handle, {prompt = "hello"}, 1, {}, {}, context.allocator)
		expect(second_err.kind == .Internal, "second prompt refused")
		expect(d.close(handle, context.allocator).kind == .None, "close")
		free(handle)
		// A fresh handle refuses a second attempt number.
		handle, err = d.open(d.ctx, cfg, {}, context.allocator)
		expect(err.kind == .None, "reopen")
		_, attempt_err := d.prompt(handle, {prompt = "hello"}, 2, {}, {}, context.allocator)
		expect(attempt_err.kind == .InvalidParams, "attempt two refused")
		expect(d.close(handle, context.allocator).kind == .None, "close after refusal")
		free(handle)
	}

	// Allocation failure at every allocation site: success or out of memory, never a leak.
	{
		sites := 0
		for n in 1 ..< 600 {
			r := execute({scenario = "usage", fail_at = n})
			if !r.fired {
				ok_turn(r)
				finish(&r)
				break
			}
			sites += 1
			expect(r.out.err.kind == .OutOfMemory || r.out.err.kind == .None, fmt.aprintf("allocation %d fails cleanly (%v)", n, r.out.err.kind))
			expect(r.out.result.result_text == "" || r.out.err.kind == .None, "no partial result")
			finish(&r)
		}
		expect(sites > 10 && sites < 599, "allocation sweep terminated")
		fmt.printfln("  allocation sites exercised: %d", sites)
	}
	fmt.println("pi_rpc consumer OK")
}
