package main

// Separate consumer of the public codex surface against the local fixture. The
// session is reached only through driver, open, prompt, the observations and close.
// Arguments are the fixture executable and an empty clean absolute directory.

import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

import "../../../agent"
import "../../../codex"
import "../../../process"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
}

ID_BYTES :: 9 // the fixture thread id "thr-é€"

open_descriptors :: proc() -> int {
	count := 0
	for fd in 0 ..< 1024 {
		if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(1)) >= 0 {
			count += 1
		}
	}
	return count
}

Seen :: struct {
	kind:  agent.Event_Kind,
	text:  string,
	usage: agent.Usage,
}

Watch :: struct {
	handle:         rawptr,
	observe:        bool,
	stop_on_denial: bool,
	denied_before:  bool, // the startup scenario expects true from the first read
	denied:         bool,
	events:         [dynamic]Seen,
}

expect_peer :: proc(handle: rawptr, denied: bool) {
	got, available := codex.observe_peer(handle)
	assert(available)
	assert(got == codex.Peer_Observation{has_denials = denied, thread_id_bytes = ID_BYTES})
}

emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	w := (^Watch)(ctx)
	if event.kind == .PermissionDenied {
		w.denied = true
	}
	if w.observe {
		expect_peer(w.handle, w.denied_before || w.denied)
	}
	append(&w.events, Seen{event.kind, strings.clone(event.text), event.usage})
	return !(w.stop_on_denial && event.kind == .PermissionDenied)
}

Record :: struct {
	events:      [dynamic]Seen,
	stop_reason: string,
	usage:       agent.Usage,
	kind:        agent.Error_Kind,
	code:        i64,
	unknown:     bool,
	close_kind:  agent.Error_Kind,
	transcript:  string,
}

join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

make_dir :: proc(path: string) {
	if !os.exists(path) {
		assert(os.make_directory(path) == nil)
	}
}

// run drives one session in the scenario directory. The same directory serves
// the observed and unobserved runs so that their wire bytes are comparable.
run :: proc(fixture, root, scenario: string, observe, send_prompt: bool) -> (record: Record) {
	cwd := join(root, "/", scenario)
	home := join(cwd, "/home")
	codex_home := join(cwd, "/codex-home")
	transcript := join(cwd, "/transcript")
	make_dir(cwd)
	make_dir(home)
	make_dir(codex_home)
	if os.exists(transcript) {
		assert(os.remove(transcript) == nil)
	}

	descriptors := open_descriptors()
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	options := codex.Options{trusted_profile = scenario == "peer_startup"}
	d := codex.driver(&options)
	config := agent.default_config(.Codex)
	config.executable = fixture
	config.working_dir = cwd
	env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", codex_home}}
	config.env = env[:]
	if !options.trusted_profile do config.access = .ReadOnly

	handle, open_err := d.open(d.ctx, config, {}, scratch)
	assert(open_err.kind == .None)
	denied_at_open := scenario == "peer_startup"
	if observe {
		expect_peer(handle, denied_at_open)
	}

	if send_prompt {
		watch := Watch{
			handle         = handle,
			observe        = observe,
			stop_on_denial = scenario == "peer_cancel",
			denied_before  = denied_at_open,
		}
		result, err := d.prompt(handle, agent.Turn_Input{prompt = "hello"}, 1, agent.Event_Sink{ctx = &watch, emit = emit}, {}, scratch)
		if observe {
			expect_peer(handle, true)
			expect_peer(handle, true)
		}
		// The startup scenario raises no event for its denials.
		assert(watch.denied == !denied_at_open)
		record.events = watch.events
		record.stop_reason = strings.clone(result.stop_reason)
		record.usage = result.usage
		record.kind, record.code, record.unknown = err.kind, err.code, err.unknown_outcome
	}

	record.close_kind = d.close(handle, scratch).kind
	assert(record.close_kind == .None)

	// The child is reaped and every descriptor is returned.
	assert(open_descriptors() == descriptors)
	status: c.int
	assert(waitpid(-1, &status, 1) == -1)

	// An immediate close can end the child before it has read any further line,
	// but every handshake line was consumed before open returned.
	data, read_err := os.read_entire_file(transcript, context.allocator)
	assert(read_err == nil)
	record.transcript = string(data)
	return record
}

same :: proc(a, b: Record) {
	assert(a.transcript == b.transcript)
	assert(a.stop_reason == b.stop_reason)
	assert(a.usage == b.usage)
	assert(a.kind == b.kind && a.code == b.code && a.unknown == b.unknown)
	assert(a.close_kind == b.close_kind)
	assert(len(a.events) == len(b.events))
	for event, i in a.events {
		assert(event == b.events[i])
	}
}

Steer_Check :: struct {
	binding: codex.Steer_Binding,
	sent: bool,
	delivered: int,
}

steer_observe :: proc(ctx: rawptr, binding: codex.Steer_Binding) {
	(^Steer_Check)(ctx).binding = binding
}

steer_next :: proc(ctx: rawptr, bound: codex.Steer_Binding) -> (codex.Steer_Command, bool) {
	check := (^Steer_Check)(ctx)
	if check.sent {return {}, false}
	assert(bound != 0 && bound == check.binding)
	check.sent = true
	return {bound, 1, process.now_ms() + 1000, `keep "going"`}, true
}

steer_result :: proc(ctx: rawptr, bound: codex.Steer_Binding, ordinal: u32, result: codex.Steer_Result) {
	check := (^Steer_Check)(ctx)
	assert(bound == check.binding && ordinal == 1 && result == .Delivered)
	check.delivered += 1
}

steer_consumer :: proc(fixture, root: string) {
	cwd := join(root, "/steer_ok")
	home, codex_home := join(cwd, "/home"), join(cwd, "/codex-home")
	make_dir(cwd)
	make_dir(home)
	make_dir(codex_home)
	env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", codex_home}}
	config := agent.default_config(.Codex)
	config.executable, config.working_dir, config.env = fixture, cwd, env[:]
	probe: Steer_Check
	options := codex.Options{trusted_profile = true, steer = {&probe, steer_observe, steer_next, steer_result}}
	outcome := agent.run_turn(codex.driver(&options), config, {prompt = "hello"}, {}, {}, context.allocator)
	defer agent.free_outcome(&outcome, context.allocator)
	assert(outcome.err.kind == .None)
	assert(probe.sent && probe.delivered == 1 && probe.binding == 0)
}

main :: proc() {
	assert(len(os.args) == 3)
	fixture, root := os.args[1], os.args[2]
	steer_consumer(fixture, root)
	interruption_consumer(fixture, root)

	nil_value, nil_available := codex.observe_peer(nil)
	assert(!nil_available)
	assert(nil_value == codex.Peer_Observation{})

	Case :: struct {
		scenario: string,
		kind:     agent.Error_Kind,
		events:   int,
	}
	cases := [?]Case{
		{"peer_startup", .None, 2},
		{"peer_clean", .None, 3},
		{"peer_failed", .Codex, 3},
		{"peer_cancel", .Cancelled, 2},
	}
	for tc in cases {
		observed := run(fixture, root, tc.scenario, true, true)
		unobserved := run(fixture, root, tc.scenario, false, true)
		assert(observed.kind == tc.kind)
		assert(len(observed.events) == tc.events)
		assert(observed.transcript != "")
		same(observed, unobserved)
	}

	// Open followed directly by close, with and without a startup denial.
	for scenario in ([?]string{"peer_startup", "peer_clean"}) {
		same(run(fixture, root, scenario, true, false), run(fixture, root, scenario, false, false))
	}
}
