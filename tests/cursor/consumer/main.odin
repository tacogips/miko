package main

// External Noko-style consumer. It imports only the public cursor.Options,
// cursor.driver and the neutral agent API, and uses the compiled synthetic
// launcher (tests/cursor/fixture) as the peer. Usage:
//   consumer FIXTURE_EXECUTABLE RUN_DIRECTORY
// RUN_DIRECTORY is private to this run (isolated HOME, TMPDIR, TMP and TEMP of
// the harness). The coordinator owns its removal. The consumer creates one
// work, home and tmp directory per case and touches nothing else.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import a "../../../agent"
import cursor "../../../cursor"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	setenv :: proc(name, value: cstring, overwrite: c.int) -> c.int ---
	usleep :: proc(us: c.uint) -> c.int ---
}

WNOHANG :: 1

fixture, root: string
counter: int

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

alive :: proc(pid: c.int) -> bool {
	return pid > 1 && kill(pid, 0) == 0
}

// The group KILL is delivered during shutdown, but init reaps orphans later.
gone_soon :: proc(pid: c.int) -> bool {
	for _ in 0 ..< 200 {
		if !alive(pid) {
			return true
		}
		usleep(10_000)
	}
	return false
}

// --- allocation control -----------------------------------------------------------

Fault :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
	fired:          bool,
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

// --- one turn -------------------------------------------------------------------------

Seen :: struct {
	kinds:  [dynamic]a.Event_Kind,
	texts:  [dynamic]string,
	usages: [dynamic]a.Usage,
	cancel_on_delta, refuse_on_delta, cancelled: bool,
}

on_event :: proc(ctx: rawptr, e: a.Event) -> bool {
	s := (^Seen)(ctx)
	append(&s.kinds, e.kind)
	append(&s.texts, strings.clone(e.text))
	append(&s.usages, e.usage)
	if e.kind == .TextDelta {
		if s.cancel_on_delta {
			s.cancelled = true
		}
		if s.refuse_on_delta {
			return false
		}
	}
	return true
}

is_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Seen)(ctx).cancelled
}

Config_Edit :: #type proc(c: ^a.Session_Config)
Input_Edit :: #type proc(i: ^a.Turn_Input)
Options_Edit :: #type proc(o: ^cursor.Options)

Case :: struct {
	scenario:        string,
	prompt:          string,
	timeout_ms:      u64,
	cancel_on_delta: bool,
	refuse_on_delta: bool,
	precancelled:    bool,
	fail_at:         int,
	resume:          string,
	edit:            Config_Edit,
	edit_input:      Input_Edit,
	edit_options:    Options_Edit,
	launcher:        string, // overrides the fixture path
}

Result :: struct {
	out:     a.Outcome,
	seen:    ^Seen,
	dir:     string,
	work:    string,
	home:    string,
	tmp:     string,
	peak:    int,
	fired:   bool,
	track:   ^mem.Tracking_Allocator,
	fault:   ^Fault,
	elapsed: time.Duration,
}

execute :: proc(c: Case) -> Result {
	r: Result
	counter += 1
	r.dir = fmt.aprintf("%s/case-%d", root, counter)
	r.work = fmt.aprintf("%s/work", r.dir)
	r.home = fmt.aprintf("%s/home", r.dir)
	r.tmp = fmt.aprintf("%s/tmp", r.dir)
	_ = os.make_directory(r.dir)
	for d in ([?]string{r.work, r.home, r.tmp}) {
		expect(os.make_directory(d) == nil, "private directory")
	}
	expect(os.write_entire_file(fmt.aprintf("%s/scenario", r.work), c.scenario) == nil, "scenario")
	opts := cursor.Options{
		executable = c.launcher if c.launcher != "" else fixture,
		working_dir = r.work,
		home = r.home,
		tmp_dir = r.tmp,
		timeout_ms = c.timeout_ms if c.timeout_ms != 0 else 8000,
	}
	if c.edit_options != nil {
		c.edit_options(&opts)
	}
	cfg := a.default_config(.Cursor)
	cfg.accept_unproven_limits = true
	cfg.executable = opts.executable
	cfg.working_dir = opts.working_dir
	cfg.vendor_session_id = c.resume
	if c.edit != nil {
		c.edit(&cfg)
	}
	input := a.Turn_Input{prompt = c.prompt if c.prompt != "" else "hello"}
	if c.edit_input != nil {
		c.edit_input(&input)
	}
	r.seen = new(Seen)
	r.seen.cancel_on_delta = c.cancel_on_delta
	r.seen.refuse_on_delta = c.refuse_on_delta
	r.seen.cancelled = c.precancelled
	r.track = new(mem.Tracking_Allocator)
	mem.tracking_allocator_init(r.track, context.allocator)
	r.fault = new(Fault)
	r.fault.backing = mem.tracking_allocator(r.track)
	r.fault.fail_at = c.fail_at
	alloc := mem.Allocator{procedure = fault_proc, data = r.fault}
	sink := a.Event_Sink{ctx = r.seen, emit = on_event}
	cancel := a.Cancel{ctx = r.seen, requested = is_cancelled}
	before := open_descriptors()
	start := time.tick_now()
	r.out = a.run_turn(cursor.driver(&opts), cfg, input, sink, cancel, alloc)
	r.elapsed = time.tick_since(start)
	expect(open_descriptors() == before, "descriptors closed")
	expect(no_children(), "children reaped")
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
	for t in r.seen.texts {
		delete(t)
	}
	delete(r.seen.kinds)
	delete(r.seen.texts)
	delete(r.seen.usages)
	free(r.seen)
	free(r.track)
	free(r.fault)
}

launch_text :: proc(r: Result) -> string {
	return slurp(fmt.aprintf("%s/launch.txt", r.work))
}

launches :: proc(r: Result) -> int {
	return strings.count(slurp(fmt.aprintf("%s/launches.log", r.work)), "launch\n")
}

child_pid :: proc(r: Result) -> c.int {
	n, ok := strconv.parse_int(value_of(launch_text(r), "pid:"))
	return c.int(n) if ok else 0
}

arg :: proc(s: string) -> string {
	return fmt.aprintf("arg:%d\n%s\n", len(s), s)
}

BASE_ARGS :: "arg:7\n--print\narg:15\n--output-format\narg:11\nstream-json\n"

expected_args :: proc(tail: ..string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, BASE_ARGS)
	for flag in ([?]string{"--mode", "ask", "--sandbox", "enabled"}) do strings.write_string(&b, arg(flag))
	for t in tail {
		strings.write_string(&b, arg(t))
	}
	return strings.to_string(b)
}

event_texts :: proc(r: Result, kind: a.Event_Kind) -> [dynamic]string {
	out := make([dynamic]string)
	for k, i in r.seen.kinds {
		if k == kind {
			append(&out, r.seen.texts[i])
		}
	}
	return out
}

joined :: proc(parts: [dynamic]string) -> string {
	return strings.concatenate(parts[:])
}

ok_turn :: proc(r: Result) {
	expect(r.out.err.kind == .None && r.out.close_error.kind == .None && r.out.attempts == 1, "turn succeeded")
	expect(launches(r) == 1, "exactly one launch")
}

SENTINELS :: [?]string{"SENTINEL", "/Users/", "secret", "final answer", "hello"}

// A failure after spawn: unknown, never retried, safe diagnostics, no result.
fail_unknown :: proc(r: Result, kind: a.Error_Kind, what: string) {
	fmt.printfln("  %s: %v %q code=%d", what, r.out.err.kind, r.out.err.message, r.out.err.code)
	expect(r.out.err.kind == kind, what)
	expect(r.out.err.unknown_outcome && !r.out.err.retryable, "unknown and not retryable")
	expect(r.out.attempts == 1 && launches(r) == 1, "no retry, one launch")
	expect(r.out.result.result_text == "" && r.out.result.vendor_session_id == "", "no result on failure")
	for s in SENTINELS {
		expect(!strings.contains(r.out.err.message, s), "diagnostic is free of provider content")
	}
	expect(!strings.contains(r.out.err.message, r.dir) && !strings.contains(r.out.err.message, fixture), "no path in diagnostics")
	expect(r.out.close_error.kind == .None, "clean release after failure")
	for t in event_texts(r, .ResponseSnapshot) {
		expect(t != "final answer", "a failed turn never publishes the staged answer")
	}
	pid := child_pid(r)
	expect(pid == 0 || gone_soon(pid), "child gone")
}

// Rejected before spawn: the fixture never ran and nothing is uncertain.
denied :: proc(r: Result, kind: a.Error_Kind, what: string) {
	expect(r.out.err.kind == kind && !r.out.err.unknown_outcome && !r.out.err.retryable, what)
	expect(launches(r) == 0 && launch_text(r) == "", "no child launched")
	expect(len(r.seen.kinds) == 0, "no event before admission")
}

main :: proc() {
	expect(len(os.args) == 3, "usage: consumer FIXTURE RUN_DIRECTORY")
	fixture = os.args[1]
	root = os.args[2]
	setenv("CURSOR_TEST_CANARY", "1", 1)

	// Streaming, fragmented UTF-8, exact argv, cwd, environment and stdin EOF.
	{
		r := execute({scenario = "normal"})
		ok_turn(r)
		expect(r.out.result.result_text == "final answer", "authoritative result")
		expect(r.out.result.vendor_session_id == "sess-1", "session ID from the stream")
		expect(r.out.result.stop_reason == "end_turn", "stop reason")
		expect(r.out.result.usage.present == {}, "no usage means unknown")
		expect(joined(event_texts(r, .TextDelta)) == "hello  world", "fragmented text delta")
		expect(len(event_texts(r, .Warning)) == 0, "harmless stream does not warn")
		expect(len(event_texts(r, .Usage)) == 0, "no Usage event without usage")
		launched := launch_text(r)
		expect(strings.has_prefix(launched, expected_args("--", "hello")), "argv in pinned order")
		expect(strings.contains(launched, fmt.aprintf("env:HOME=%s\nenv:TMPDIR=%s\nstdin_eof:true\n", r.home, r.tmp)), "environment is HOME and TMPDIR only, stdin at EOF")
		expect(strings.contains(launched, "cwd:") && strings.contains(value_of(launched, "cwd:"), "/work"), "explicit working directory")
		expect(!strings.contains(launched, "CANARY") && !strings.contains(launched, "PATH="), "nothing inherited")
		finish(&r)
	}

	// Literal metacharacters, system prompt, model, effort and resume.
	{
		prompt := "-- --force $(touch pwned) `id` ; | & \"q\" 'z'\n$HOME é *"
		r := execute({scenario = "usage", prompt = prompt, resume = "sess-9", edit = proc(c: ^a.Session_Config) {
			c.model = "claude-sonnet-4"
			c.effort = .High
			c.system_prompt = "be brief"
		}})
		ok_turn(r)
		want := expected_args("--resume", "sess-9", "--model", "claude-sonnet-4-high", "--", fmt.aprintf("be brief\n\n%s", prompt))
		expect(strings.has_prefix(launch_text(r), want), "literal prompt, resume, model and effort")
		expect(!os.exists(fmt.aprintf("%s/pwned", r.work)), "no shell expansion")
		finish(&r)

		r = execute({scenario = "usage", edit = proc(c: ^a.Session_Config) {
			c.model = "claude-sonnet-4"
			c.effort = .High
		}, edit_input = proc(i: ^a.Turn_Input) {
			i.model_override = "gpt-5.5"
			i.effort_override = .XHigh
		}, edit_options = proc(o: ^cursor.Options) {
			o.effort_form = .Long_Suffix
		}})
		ok_turn(r)
		expect(strings.has_prefix(launch_text(r), expected_args("--model", "gpt-5.5-extra-high", "--", "hello")), "overrides select independently")
		finish(&r)

		r = execute({scenario = "usage", edit = proc(c: ^a.Session_Config) {
			c.effort = .High
		}})
		ok_turn(r)
		expect(strings.has_prefix(launch_text(r), expected_args("--", "hello")), "an effort alone omits the model pair")
		finish(&r)
	}

	// Usage: complete, explicit zero and absent are distinct.
	{
		r := execute({scenario = "usage"})
		ok_turn(r)
		u := r.out.result.usage
		expect(u.present == {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Used, .Context_Window, .Cost_USD}, "all eight fields present")
		expect(u.input_tokens == 3 && u.output_tokens == 2 && u.cached_input_tokens == 1 && u.total_tokens == 5, "token counts")
		expect(u.reasoning_output_tokens == 0 && u.context_used == 9 && u.context_window == 200000 && u.cost_usd == 0.5, "remaining fields, explicit zero kept")
		usages := 0
		for k, i in r.seen.kinds {
			if k == .Usage {
				usages += 1
				expect(r.seen.usages[i] == u, "the event equals the returned value")
			}
		}
		expect(usages == 1, "one Usage event")
		finish(&r)

		r = execute({scenario = "zero_usage"})
		ok_turn(r)
		expect(r.out.result.usage.present == {.Input, .Output} && r.out.result.usage.input_tokens == 0, "zero is not unknown")
		expect(r.out.result.vendor_session_id == "", "a fresh call inherits nothing")
		finish(&r)

		r = execute({scenario = "bad_usage"})
		fail_unknown(r, .Protocol, "ill-typed usage")
		finish(&r)
	}

	// Explicit resume returns the supplied ID when the stream has none, and a fresh call resets.
	{
		r := execute({scenario = "zero_usage", resume = "sess-7"})
		ok_turn(r)
		expect(r.out.result.vendor_session_id == "sess-7", "supplied ID is returned")
		expect(strings.has_prefix(launch_text(r), expected_args("--resume", "sess-7", "--", "hello")), "resume flag")
		finish(&r)
		r = execute({scenario = "zero_usage"})
		ok_turn(r)
		expect(r.out.result.vendor_session_id == "", "fresh call has no ID")
		finish(&r)
	}

	// Framing variants that must succeed.
	for name in ([?]string{"crlf_coalesced", "no_lf_final", "eof_then_exit"}) {
		r := execute({scenario = name})
		ok_turn(r)
		expect(r.out.result.result_text == "final answer", name)
		if name == "crlf_coalesced" {
			expect(joined(event_texts(r, .TextDelta)) == "ab", "ordered deltas across CRLF and blank lines")
		}

		finish(&r)
	}

	{
		r := execute({scenario = "tool", edit = proc(c: ^a.Session_Config) { c.access = .ReadOnly }})
		ok_turn(r)
		w := event_texts(r, .Warning)
		expect(len(w) >= 1, "the tool activity warning was delivered")
		for text in w do expect(!strings.contains(text, "SENTINEL"), "tool payload is never forwarded")
		finish(&r)
	}

	// Structured and ambiguous failures.
	Row :: struct {
		scenario: string,
		kind:     a.Error_Kind,
		code:     i64,
	}
	rows := [?]Row{
		{"malformed", .Protocol, 0},
		{"tool", .UnsupportedCapability, 0},
		{"stream_tool", .UnsupportedCapability, 0},
		{"unterminated", .Protocol, 0},
		{"no_terminal", .Protocol, 0},
		{"no_output", .Protocol, 0},
		{"blank", .EmptyResponse, 0},
		{"error_result", .Protocol, 0},
		{"error_record", .Protocol, 0},
		{"duplicate_result", .Protocol, 0},
		{"late_record", .Protocol, 0},
		{"conflict_id", .Protocol, 0},
		{"oversize", .Protocol, 0},
		{"flood_lines", .Protocol, 0},
		{"flood_empty", .Protocol, 0},
		{"exit_after_result", .Process, 3},
		{"signal_after_result", .Process, -9},
	}
	for row in rows {
		r := execute({scenario = row.scenario, timeout_ms = 60_000})
		fail_unknown(r, row.kind, row.scenario)
		if row.code != 0 {
			expect(r.out.err.code == row.code, "exit status preserved")
		}
		finish(&r)
	}

	// Deadlines under silence, continuous output, ignored TERM and a held pipe.
	for name in ([?]string{"silent", "trickle", "ignore_term", "held_pipe"}) {
		r := execute({scenario = name, timeout_ms = 700})
		fail_unknown(r, .Transport, name)
		expect(r.out.err.code == -1001, "deadline code")
		expect(r.elapsed < 700 * time.Millisecond + 250 * time.Millisecond + 1000 * time.Millisecond + 3 * time.Second, "teardown within its bounded budgets")
		if name == "held_pipe" {
			n, ok := strconv.parse_int(strings.trim_space(slurp(fmt.aprintf("%s/grandchild.pid", r.work))))
			expect(ok && gone_soon(c.int(n)), "the group member holding stdout was joined")
		}
		finish(&r)
	}

	// Cancellation after spawn, sink refusal and cancellation before spawn.
	{
		r := execute({scenario = "cancel", cancel_on_delta = true})
		fail_unknown(r, .Cancelled, "cancel after spawn")
		finish(&r)
		r = execute({scenario = "cancel", refuse_on_delta = true})
		fail_unknown(r, .Cancelled, "sink refusal")
		finish(&r)
		r = execute({scenario = "normal", precancelled = true})
		denied(r, .Cancelled, "cancel before spawn")
		finish(&r)
	}

	// Admission rejects with zero launches.
	{
		Edit :: struct {
			name: string,
			kind: a.Error_Kind,
			cfg:  Config_Edit,
			in_:  Input_Edit,
			opt:  Options_Edit,
		}
		table := [?]Edit{
			{name = "vendor", kind = .InvalidParams, cfg = proc(c: ^a.Session_Config) {c.vendor = .ClaudeCode}},
			{name = "protocol", kind = .UnsupportedProtocolVersion, cfg = proc(c: ^a.Session_Config) {c.protocol_version = "2.0"}},
			{name = "permissions", kind = .UnsupportedCapability, cfg = proc(c: ^a.Session_Config) {c.permissions = .Ask}},
			{name = "tools", kind = .UnsupportedCapability, cfg = proc(c: ^a.Session_Config) {c.tool_policy = .WebSearch}},
			{name = "reuse", kind = .UnsupportedCapability, cfg = proc(c: ^a.Session_Config) {c.session_reuse = true}},
			{name = "endpoint", kind = .UnsupportedCapability, cfg = proc(c: ^a.Session_Config) {c.base_url = "https://example.invalid"}},
			{name = "wrong executable", kind = .InvalidParams, cfg = proc(c: ^a.Session_Config) {c.executable = "/bin/sh"}},
			{name = "bad model", kind = .InvalidParams, cfg = proc(c: ^a.Session_Config) {c.model = "bad model"}},
			{name = "blank prompt", kind = .InvalidParams, in_ = proc(i: ^a.Turn_Input) {i.prompt = " \n"}},
			{name = "schema", kind = .UnsupportedCapability, in_ = proc(i: ^a.Turn_Input) {i.output_schema_json = "{}"}},
			{name = "model override", kind = .InvalidParams, in_ = proc(i: ^a.Turn_Input) {i.model_override = "-bad"}},
			{name = "no timeout", kind = .InvalidParams, opt = proc(o: ^cursor.Options) {o.timeout_ms = 0}},
			{name = "relative home", kind = .InvalidParams, opt = proc(o: ^cursor.Options) {o.home = "home"}},
			{name = "shared directory", kind = .InvalidParams, opt = proc(o: ^cursor.Options) {o.tmp_dir = o.home}},
		}
		for row in table {
			r := execute({scenario = "normal", edit = row.cfg, edit_input = row.in_, edit_options = row.opt})
			denied(r, row.kind, row.name)
			finish(&r)
		}
		// A launcher that is not an executable file never spawns.
		expect(os.write_entire_file(fmt.aprintf("%s/not-executable", root), "x") == nil, "plain file")
		r := execute({scenario = "normal", launcher = fmt.aprintf("%s/not-executable", root)})
		denied(r, .InvalidParams, "plain file launcher")
		finish(&r)
	}

	// Boundary: an oversize aggregate request is rejected without a launch.
	{
		big := strings.repeat("x", 128 * 1024)
		r := execute({scenario = "normal", prompt = big})
		denied(r, .InvalidParams, "request over 128 KiB")
		finish(&r)
		fits := strings.repeat("x", 100 * 1024)
		r = execute({scenario = "normal", prompt = fits})
		ok_turn(r)
		finish(&r)
	}

	// Inputs are copied: overwriting them afterwards changes nothing.
	{
		prompt := make([]u8, 5)
		copy(prompt, "hello")
		r := execute({scenario = "normal", prompt = string(prompt)})
		for &b in prompt {
			b = 'Z'
		}
		ok_turn(r)
		expect(r.out.result.result_text == "final answer", "outcome independent of inputs")
		finish(&r)
	}

	// Repeated turns through fresh options, descriptors stable.
	{
		before := open_descriptors()
		for _ in 0 ..< 3 {
			r := execute({scenario = "usage"})
			ok_turn(r)
			finish(&r)
		}
		expect(open_descriptors() == before, "descriptors stable across turns")
	}

	// One handle admits one prompt and one attempt.
	{
		counter += 1
		dir := fmt.aprintf("%s/case-%d", root, counter)
		work, home, tmp := fmt.aprintf("%s/work", dir), fmt.aprintf("%s/home", dir), fmt.aprintf("%s/tmp", dir)
		_ = os.make_directory(dir)
		for d in ([?]string{work, home, tmp}) {
			_ = os.make_directory(d)
		}
		expect(os.write_entire_file(fmt.aprintf("%s/scenario", work), "usage") == nil, "scenario")
		opts := cursor.Options{executable = fixture, working_dir = work, home = home, tmp_dir = tmp, timeout_ms = 8000}
		d := cursor.driver(&opts)
		cfg := a.default_config(.Cursor)
		cfg.accept_unproven_limits = true
		cfg.executable = fixture
		cfg.working_dir = work
		handle, err := d.open(d.ctx, cfg, {}, context.allocator)
		expect(err.kind == .None && handle != nil, "open")
		first, first_err := d.prompt(handle, {prompt = "hello"}, 1, {}, {}, context.allocator)
		expect(first_err.kind == .None && first.result_text == "final answer", "first prompt")
		_, second_err := d.prompt(handle, {prompt = "hello"}, 1, {}, {}, context.allocator)
		expect(second_err.kind == .Internal, "second prompt refused")
		expect(d.close(handle, context.allocator).kind == .None, "close")
		expect(d.close(handle, context.allocator).kind == .Internal, "double close refused")
		expect(strings.count(slurp(fmt.aprintf("%s/launches.log", work)), "launch\n") == 1, "one launch")
		free(handle)
	}

	// Allocation failure at every site: success or out of memory, never a leak or relaunch.
	{
		sites := 0
		for n in 1 ..< 3000 {
			r := execute({scenario = "usage", fail_at = n})
			if !r.fired {
				ok_turn(r)
				finish(&r)
				break
			}
			sites += 1
			expect(r.out.err.kind == .OutOfMemory || r.out.err.kind == .None, fmt.aprintf("allocation %d fails cleanly (%v)", n, r.out.err.kind))
			expect(r.out.result.result_text == "" || r.out.err.kind == .None, "no partial result")
			expect(launches(r) <= 1 && !r.out.err.retryable, "no relaunch after an allocation failure")
			finish(&r)
		}
		expect(sites > 10 && sites < 2999, "allocation sweep terminated")
		fmt.printfln("  allocation sites exercised: %d", sites)
	}
	fmt.println("cursor consumer OK")
}
