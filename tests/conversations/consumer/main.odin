package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../cursor"
import "../../../process"

bin_dir, run_dir, scratch_dir: string
next_workspace: int
PROMPT :: agent.Turn_Input{prompt = "hello"}

Workspace :: struct {
	cwd, home, tmp: string,
	fds: int,
}

Probe :: struct {
	pid: c.int,
	opens, events, steers: int,
	id: [agent.MAX_CONVERSATION_ID]byte,
	id_size: int,
	cancelled, cancel_on_open, cancel_on_event: bool,
	steer_result: codex.Steer_Result,
}

expect :: proc(ok: bool, label: string, loc := #caller_location) {
	if ok { return }
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

path :: proc(left, right: string) -> string {
	name, err := strings.concatenate({left, "/", right})
	expect(err == nil, "allocate path")
	return name
}

contents :: proc(name: string) -> string {
	data, err := os.read_entire_file(name, context.allocator)
	return "" if err != nil else string(data)
}

directory :: proc(name: string) {
	expect(os.make_directory(name) == nil, "fixture directory")
}

workspace :: proc() -> Workspace {
	next_workspace += 1
	cwd := path(run_dir, fmt.aprintf("workspace-%d", next_workspace))
	w := Workspace{cwd, path(cwd, "home"), path(cwd, "tmp"), process.probe_open_descriptors()}
	directory(w.cwd)
	directory(w.home)
	directory(w.tmp)
	return w
}

prepare :: proc(w: Workspace, scenario: string) {
	for file in ([?]string{"stdin", "argv", "pid", "child-home", "tmp-dir"}) {
		name := path(w.cwd, file)
		if os.exists(name) { expect(os.remove(name) == nil, "reset fixture records") }
	}
	expect(os.write_entire_file(path(w.cwd, "scenario"), transmute([]byte)scenario) == nil, "fixture scenario")
}

checked :: proc(w: Workspace, label: string, launched := true) {
	expect(process.probe_open_descriptors() == w.fds, label)
	pid, ok := strconv.parse_int(contents(path(w.cwd, "pid")))
	if !launched { expect(!ok && !os.exists(path(w.cwd, "argv")), label); return }
	expect(ok && pid > 1 && !process.probe_pid_alive(c.int(pid)), label)
	expect(!process.probe_group_alive(c.int(pid)), label)
	status: posix.siginfo_t
	rc := posix.waitid(.P_PID, posix.id_t(pid), &status, {.EXITED, .NOHANG, .NOWAIT})
	expect(rc == -1 && posix.errno() == .ECHILD, label)
}

spawned :: proc(ctx: rawptr, pid: c.int) { (^Probe)(ctx).pid = pid }

opened :: proc(ctx: rawptr, id: string) {
	p := (^Probe)(ctx)
	p.opens += 1
	p.id_size = copy(p.id[:], transmute([]byte)id)
	if p.cancel_on_open { p.cancelled = true }
}

cancelled :: proc(ctx: rawptr) -> bool { return (^Probe)(ctx).cancelled }

event :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	p := (^Probe)(ctx)
	p.events += 1
	if p.cancel_on_event && ev.kind == .TextDelta { p.cancelled = true }
	return true
}

binding :: proc(_: rawptr, _: codex.Steer_Binding) {}

steer :: proc(ctx: rawptr, b: codex.Steer_Binding) -> (codex.Steer_Command, bool) {
	p := (^Probe)(ctx)
	if p.steers != 0 { return {}, false }
	p.steers += 1
	return {b, 1, process.now_ms() + 2000, "next"}, true
}

steer_result :: proc(ctx: rawptr, _: codex.Steer_Binding, _: u32, result: codex.Steer_Result) {
	(^Probe)(ctx).steer_result = result
}

config :: proc(w: Workspace, vendor: agent.Vendor, exe: string) -> agent.Session_Config {
	cfg := agent.default_config(vendor)
	cfg.accept_unproven_limits = cfg.vendor != .Codex
	cfg.executable, cfg.working_dir = path(bin_dir, exe), w.cwd
	return cfg
}

codex_config :: proc(w: Workspace, access: agent.Access_Level) -> agent.Session_Config {
	cfg := config(w, .Codex, "codex")
	cfg.access = access
	cfg.model = "fixture-model"
	env, err := make([]agent.Env_Entry, 2)
	expect(err == nil, "allocate environment")
	env[0], env[1] = {"HOME", w.home}, {"CODEX_HOME", w.home}
	cfg.env = env
	return cfg
}

codex_options :: proc(mode: agent.Conversation_Mode, access: agent.Access_Level) -> codex.Options {
	return {
		trusted_profile = access == .Locked,
		conversation = {mode, "thread-1" if mode == .Resume else ""},
		startup_ms = 4000, turn_ms = 4000, settle_ms = 1000, grace_ms = 100, reap_ms = 1000,
	}
}

run_codex :: proc(w: Workspace, scenario: string, mode: agent.Conversation_Mode, access := agent.Access_Level.Locked) -> agent.Outcome {
	prepare(w, scenario)
	opts := codex_options(mode, access)
	cfg := codex_config(w, access)
	cfg.retry.max_attempts = 10
	return agent.run_turn(codex.driver(&opts), cfg, PROMPT, {}, {}, context.allocator)
}

INIT :: `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"miko","version":"1.0"}}}` + "\n" +
        `{"method":"initialized","params":{}}` + "\n"
LOCKED_CONFIG :: `{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false,"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}`
TOOLS_CONFIG :: `{"web_search":"disabled","mcp_servers":{},"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}`

thread_wire :: proc(w: Workspace, level: agent.Access_Level, head: string) -> string {
	sandbox := [agent.Access_Level]string{.Locked = "read-only", .ReadOnly = "read-only", .WorkspaceWrite = "workspace-write", .DangerFullAccess = "danger-full-access"}
	wire, err := strings.concatenate({INIT, head, `"cwd":"`, w.cwd, `","sandbox":"`, sandbox[level],
	                                 `","approvalPolicy":"never","config":`,
	                                 LOCKED_CONFIG if level == .Locked else TOOLS_CONFIG,
	                                 `,"model":"fixture-model"}}`, "\n"})
	expect(err == nil, "allocate expected thread request")
	return wire
}

codex_ok :: proc(o: agent.Outcome, id, label: string) {
	if o.err.kind != .None || o.close_error.kind != .None { fmt.eprintfln("  turn %v, close %v", o.err, o.close_error) }
	expect(o.err.kind == .None && o.close_error.kind == .None && o.result.vendor_session_id == id && o.result.result_text == "done", label)
}

codex_wire_cases :: proc(w: Workspace) {
	history := path(w.home, "conversation")
	for level in agent.Access_Level {
		label := "codex ephemeral wire"
		o := run_codex(w, "normal", .Ephemeral, level)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "", label)
		head := `{"id":2,"method":"thread/start","params":{"ephemeral":true,`
		expect(strings.has_prefix(contents(path(w.cwd, "stdin")), thread_wire(w, level, head)), label)
		expect(!os.exists(history), label)
		checked(w, label)
	}
	{
		label := "codex create wire"
		o := run_codex(w, "normal", .Create)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "thread-1", label)
		head := `{"id":2,"method":"thread/start","params":{"ephemeral":false,`
		expect(strings.has_prefix(contents(path(w.cwd, "stdin")), thread_wire(w, .Locked, head)), label)
		expect(contents(history) == "1", label)
		checked(w, label)
	}
	{
		label := "codex resume wire"
		o := run_codex(w, "normal", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "thread-1", label)
		head := `{"id":2,"method":"thread/resume","params":{"threadId":"thread-1","excludeTurns":true,`
		expect(strings.has_prefix(contents(path(w.cwd, "stdin")), thread_wire(w, .Locked, head)), label)
		expect(contents(history) == "2", label)
		checked(w, label)
	}
}

no_codex_prompt :: proc(w: Workspace, label: string) {
	expect(!strings.contains(contents(path(w.cwd, "stdin")), `"method":"turn/start"`), label)
	checked(w, label)
}

codex_refusals :: proc(w: Workspace) {
	refusals := [?]struct { scenario, id: string, code: i64 }{
		{"normal", "unknown", -32000}, {"damaged", "thread-1", -32002},
		{"foreign", "thread-1", -32003}, {"old", "thread-1", -32601},
		{"model", "thread-1", -32602},
	}
	for tc in refusals {
		label := "codex resume refused"
		prepare(w, tc.scenario)
		opts := codex_options(.Resume, .Locked)
		opts.conversation.resume_id = tc.id
		probe: Probe
		o := agent.run_turn(codex.driver(&opts), codex_config(w, .Locked), PROMPT, {&probe, event, nil}, {}, context.allocator)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind == .Codex && o.err.code == tc.code && o.err.conversation_refused &&
		       !o.err.unknown_outcome && o.attempts == 0 && probe.events == 0 && o.result.vendor_session_id == "", label)
		no_codex_prompt(w, label)
	}
	wider := [?]string{"other-id", "wider", "sandbox-missing", "network", "root-out", "approval",
	                  "cwd", "model-echo", "thread-cwd", "ephemeral-echo", "active", "system-error"}
	for scenario in wider {
		label := "codex resume other id" if scenario == "other-id" else "codex resume wider"
		level := agent.Access_Level.WorkspaceWrite if scenario == "root-out" else .Locked
		o := run_codex(w, scenario, .Resume, level)
		defer agent.free_outcome(&o, context.allocator)
		code: i64
		switch scenario {
		case "wider", "network", "root-out", "approval", "cwd", "thread-cwd": code = agent.LIMITS_REFUSED
		case "sandbox-missing": code = agent.LIMITS_UNPROVEN
		case "model-echo": code = agent.MODEL_REFUSED
		}
		want := agent.Error_Kind.Protocol if code == 0 else .UnsupportedCapability
		expect(o.err.kind == want && o.err.code == code && !o.err.conversation_refused && !o.err.unknown_outcome && o.attempts == 0, label)
		no_codex_prompt(w, label)
	}
	o := run_codex(w, "root-in", .Resume, .WorkspaceWrite)
	defer agent.free_outcome(&o, context.allocator)
	codex_ok(o, "thread-1", "codex resume wider")
	checked(w, "codex resume wider")
}

codex_hook :: proc() {
	w := workspace()
	label := "codex create hook"
	prepare(w, "normal")
	opts := codex_options(.Create, .Locked)
	p := Probe{cancel_on_open = true}
	// lifetime: p is owned by this call and the synchronous run closes before return.
	opts.conversation_opened, opts.conversation_ctx = opened, &p
	o := agent.run_turn(codex.driver(&opts), codex_config(w, .Locked), PROMPT, {},
	                    {&p, cancelled}, context.allocator)
	defer agent.free_outcome(&o, context.allocator)
	expect(o.err.kind == .Cancelled && !o.err.unknown_outcome && o.result.vendor_session_id == "" &&
	       p.opens == 1 && string(p.id[:p.id_size]) == "thread-1", label)
	no_codex_prompt(w, label)
	prepare(w, "normal")
	opts.conversation = {.Resume, string(p.id[:p.id_size])}
	resumed := agent.run_turn(codex.driver(&opts), codex_config(w, .Locked), PROMPT, {}, {}, context.allocator)
	defer agent.free_outcome(&resumed, context.allocator)
	codex_ok(resumed, "thread-1", label)
	expect(p.opens == 1, label)
	checked(w, label)
}

codex_direct :: proc(w: Workspace, scenario, label: string) {
	prepare(w, scenario)
	p := Probe{cancel_on_event = scenario == "interrupt"}
	opts := codex_options(.Resume, .Locked)
	// lifetime: p is owned by this call through driver close.
	opts.spawn_hook, opts.hook_ctx = spawned, &p
	if scenario == "steer" { opts.steer = {&p, binding, steer, steer_result} }
	if scenario == "deadline" { opts.startup_ms = 300 }
	cfg := codex_config(w, .Locked)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	d := codex.driver(&opts)
	start := process.now_ms()
	h, open_error := d.open(d.ctx, cfg, {}, a)
	if scenario == "deadline" {
		expect(h == nil && open_error.kind == .Transport && !open_error.conversation_refused &&
		       !open_error.unknown_outcome && process.now_ms() - start <= 1500, label)
		no_codex_prompt(w, label)
		return
	}
	expect(h != nil && open_error.kind == .None && p.pid > 1, label)
	if scenario == "lost-between" {
		expect(posix.kill(posix.pid_t(p.pid), .SIGTERM) == .OK, label)
		info: posix.siginfo_t
		for {
			rc := posix.waitid(.P_PID, posix.id_t(p.pid), &info, {.EXITED, .NOWAIT})
			if rc == -1 && posix.errno() == .EINTR { continue }
			expect(rc == 0 && info.si_pid == posix.pid_t(p.pid), label)
			break
		}
	}
	result, err := d.prompt(h, PROMPT, 1, {&p, event, nil}, {&p, cancelled}, a)
	receipt := codex.observe_interruption(h)
	close := d.close(h, a)
	expect(close.kind == .None, label)
	switch scenario {
	case "lost-between":
		expect(err.kind != .None && !err.conversation_refused && !err.unknown_outcome, label)
		no_codex_prompt(w, label)
	case "interrupt":
		expect(err.kind == .Cancelled && !err.unknown_outcome && receipt == .Interrupted_No_Tools, label)
		expect(strings.count(contents(path(w.cwd, "stdin")), `"method":"turn/interrupt"`) == 1, label)
	case "steer":
		expect(err.kind == .None && result.vendor_session_id == "thread-1" && p.steer_result == .Delivered, label)
		expect(p.steers == 1 && strings.count(contents(path(w.cwd, "stdin")), `"method":"turn/steer"`) == 1, label)
	}
	checked(w, label)
}

codex_turn_cases :: proc(w: Workspace) {
	{
		label := "codex resume lost asking"
		o := run_codex(w, "lost-asking", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind != .None && !o.err.conversation_refused && !o.err.unknown_outcome && o.attempts == 0, label)
		no_codex_prompt(w, label)
	}
	codex_direct(w, "lost-between", "codex resume lost between")
	{
		label := "codex resume rejected"
		o := run_codex(w, "rejected", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind == .Codex && o.err.code == -32004 && o.err.unknown_outcome &&
		       !o.err.conversation_refused && o.attempts == 1 &&
		       strings.count(contents(path(w.cwd, "stdin")), `"method":"turn/start"`) == 1, label)
		checked(w, label)
	}
	for scenario in ([?]string{"usage", "no-base"}) {
		label := "codex resume usage"
		o := run_codex(w, scenario, .Resume)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "thread-1", label)
		u := o.result.usage
		expect(u.context_window == 4096, label)
		if scenario == "usage" {
			expect(u.present == {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window} &&
			       u.input_tokens == 7 && u.output_tokens == 3 && u.cached_input_tokens == 0 &&
			       u.total_tokens == 10 && u.reasoning_output_tokens == 1, label)
		} else { expect(u.present == {.Context_Window}, label) }
		checked(w, label)
	}
	codex_direct(w, "interrupt", "codex resume interrupt")
	codex_direct(w, "steer", "codex resume steer")
	codex_direct(w, "deadline", "codex resume deadline")
}

end_codex :: proc(w: Workspace, scenario, label, id: string, how: codex.Conversation_End) -> agent.Agent_Error {
	prepare(w, scenario)
	opts := codex_options(.Resume, .Locked)
	opts.conversation.resume_id = "-ignored"
	err, close_error := codex.end_conversation(&opts, codex_config(w, .Locked), id, how, {}, context.allocator)
	expect(close_error.kind == .None, label)
	method := "thread/archive" if how == .Archive else "thread/delete"
	want, alloc_err := strings.concatenate({INIT, `{"id":2,"method":"`, method, `","params":{"threadId":"`, id, `"}}`, "\n"})
	expect(alloc_err == nil, label)
	expect(contents(path(w.cwd, "stdin")) == want, label)
	checked(w, label)
	return err
}

codex_ends :: proc(w: Workspace) {
	history := path(w.home, "conversation")
	label := "codex archive"
	expect(end_codex(w, "normal", label, "thread-1", .Archive).kind == .None && contents(history) == "archived", label)
	{
		label = "codex resume refused"
		o := run_codex(w, "normal", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind == .Codex && o.err.code == -32001 && o.err.conversation_refused &&
		       !o.err.unknown_outcome && o.attempts == 0, label)
		no_codex_prompt(w, label)
	}
	{
		label = "codex delete"
		o := run_codex(w, "normal", .Create)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "thread-1", label)
		checked(w, label)
	}
	label = "codex delete lost"
	err := end_codex(w, "delete-lost", label, "thread-1", .Delete)
	expect(err.kind != .None && err.unknown_outcome && !err.conversation_refused, label)
	label = "codex delete"
	expect(end_codex(w, "normal", label, "thread-1", .Delete).kind == .None && !os.exists(history), label)
	{
		o := run_codex(w, "normal", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.conversation_refused && o.err.code == -32000, label)
		no_codex_prompt(w, label)
	}
	label = "codex delete refused"
	err = end_codex(w, "normal", label, "missing", .Delete)
	expect(err.kind == .Codex && err.code == -32000 && err.conversation_refused && !err.unknown_outcome, label)
}

run_acp :: proc(w: Workspace, home, scenario: string, mode: agent.Conversation_Mode,
                level := agent.Access_Level.Locked, vendor := agent.Vendor.Antigravity) -> agent.Outcome {
	prepare(w, scenario)
	cfg := config(w, vendor, "acp")
	cfg.access = level
	if vendor == .Antigravity { cfg.model = "fixture-model" }
	opts := acp.Options{
		scratch_root = scratch_dir, model_grant = cfg.model, turn_ms = 4000, grace_ms = 100,
		conversation = {mode, "acp-1" if mode == .Resume else ""},
		conversation_home = home,
	}
	return agent.run_turn(acp.driver(&opts), cfg, PROMPT, {}, {}, context.allocator)
}

acp_cases :: proc() {
	w := workspace()
	home := path(run_dir, "acp-home")
	directory(home)
	{
		label := "acp create home"
		o := run_acp(w, home, "normal", .Create)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "acp-1", label)
		expect(contents(path(home, "conversation")) == "acp-1" &&
		       contents(path(w.cwd, "child-home")) == home && !os.exists(contents(path(w.cwd, "tmp-dir"))), label)
		checked(w, label)
	}
	{
		label := "acp resume"
		o := run_acp(w, home, "normal", .Resume)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "acp-1", label)
		expect(strings.contains(contents(path(w.cwd, "stdin")), `"method":"session/load"`), label)
		checked(w, label)
	}
	for scenario in ([?]string{"no-load", "load-error", "acp-other", "long-history"}) {
		label := "acp resume refused"
		o := run_acp(w, home, scenario, .Resume)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind != .None && o.err.conversation_refused == (scenario == "load-error") && !o.err.unknown_outcome &&
		       !strings.contains(contents(path(w.cwd, "stdin")), `"method":"session/prompt"`), label)
		checked(w, label)
	}
	for mode in ([?]agent.Conversation_Mode{.Create, .Ephemeral}) {
		label := "acp lasting"
		kept := mode == .Create
		o := run_acp(w, home if kept else "", "lasting", mode, .DangerFullAccess, .CursorAcp)
		defer agent.free_outcome(&o, context.allocator)
		codex_ok(o, "acp-1", label)
		want := `"outcome":"cancelled"` if kept else `"outcome":"selected","optionId":"always"`
		expect(strings.contains(contents(path(w.cwd, "stdin")), want), label)
		checked(w, label)
	}
	label := "acp ephemeral"
	o := run_acp(w, "", "normal", .Ephemeral)
	defer agent.free_outcome(&o, context.allocator)
	codex_ok(o, "acp-1", label)
	child_home := contents(path(w.cwd, "child-home"))
	expect(child_home != "" && !os.exists(child_home), label)
	checked(w, label)
}

cursor_cases :: proc() {
	w := workspace()
	home, tmp := path(run_dir, "cursor-home"), path(run_dir, "cursor-tmp")
	directory(home)
	directory(tmp)
	cfg := config(w, .Cursor, "cursor")
	opts := cursor.Options{executable = cfg.executable, working_dir = w.cwd, home = home, tmp_dir = tmp, timeout_ms = 4000}
	for mode in agent.Conversation_Mode {
		label := codex.mode_name(mode)
		label = fmt.aprintf("cursor %s", label)
		prepare(w, "normal")
		opts.conversation = agent.Conversation_Options{mode, "cursor-1" if mode == .Resume else ""}
		o := agent.run_turn(cursor.driver(&opts), cfg, PROMPT, {}, {}, context.allocator)
		defer agent.free_outcome(&o, context.allocator)
		if mode == .Ephemeral {
			expect(o.err.kind == .UnsupportedCapability && o.attempts == 0, label)
			checked(w, label, launched = false)
			continue
		}
		codex_ok(o, "cursor-1", label)
		prefix :: "7:--print\n15:--output-format\n11:stream-json\n6:--mode\n3:ask\n9:--sandbox\n7:enabled\n"
		want := prefix + "2:--\n5:hello\n"
		if mode == .Resume { want = prefix + "8:--resume\n8:cursor-1\n2:--\n5:hello\n" }
		expect(contents(path(w.cwd, "argv")) == want, label)
		checked(w, label)
	}
	for scenario in ([?]string{"cursor-other", "cursor-missing"}) {
		label := "cursor resume"
		prepare(w, scenario)
		p: Probe
		o := agent.run_turn(cursor.driver(&opts), cfg, PROMPT, {&p, event, nil}, {}, context.allocator)
		defer agent.free_outcome(&o, context.allocator)
		expect(o.err.kind == .Protocol && o.err.unknown_outcome && o.result.vendor_session_id == "" && p.events == 0, label)
		checked(w, label)
	}
	label := "cursor create"
	prepare(w, "cursor-missing")
	opts.conversation = agent.Conversation_Options{.Create, ""}
	o := agent.run_turn(cursor.driver(&opts), cfg, PROMPT, {}, {}, context.allocator)
	defer agent.free_outcome(&o, context.allocator)
	expect(o.err.kind == .Protocol && o.err.unknown_outcome, label)
	checked(w, label)
}

main :: proc() {
	expect(len(os.args) == 3, "conversation consumer arguments")
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	bin_dir, run_dir = os.args[1], os.args[2]
	scratch_dir = path(run_dir, "scratch")
	directory(scratch_dir)
	old := claude.Options{conversation = claude.Conversation_Options{claude.Conversation_Mode.Create, ""}}
	shared: agent.Conversation_Options = old.conversation
	old.conversation = shared
	expect(old.conversation.mode == .Create && claude.valid_conversation_id("abc"), "claude source")
	w := workspace()
	codex_wire_cases(w)
	codex_hook()
	codex_refusals(w)
	codex_turn_cases(w)
	codex_ends(w)
	acp_cases()
	cursor_cases()
	fmt.println("conversation acceptance passed")
}
