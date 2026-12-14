package claude

// Integration tests that add to process_test.odin: repeated turns over one
// session handle, descriptor and memory hygiene across many turns, environment
// isolation, PATH resolution order, and chunking equivalence at process level.
// Fixture-backed tests need the binary from
//   mise exec -- odin build claude/tests/fixture -out:.raven/claude-fixture
// No credentials, network or real provider is used; secrets below are synthetic.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import "../agent"
import "../process"

foreign import itg_libc "system:c"

@(default_calling_convention = "c")
foreign itg_libc {
	@(link_name = "dup")
	itg_dup :: proc(fd: c.int) -> c.int ---
	@(link_name = "close")
	itg_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "symlink")
	itg_symlink :: proc(target, link: cstring) -> c.int ---
}

@(private = "file")
itg_root :: proc() -> string {
	buf: [4096]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {
		return ""
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	out, _ := strings.clone(string(buf[:n]), context.temp_allocator)
	return out
}

@(private = "file")
itg_dir :: proc(path: string) {
	cpath, _ := strings.clone_to_cstring(path, context.temp_allocator)
	_ = process.make_dir(cpath) // an existing directory from an earlier run is fine
}

@(private = "file")
Fix :: struct {
	exe, cwd: string,
}

@(private = "file")
itg_fixture :: proc(t: ^testing.T, scenario: string) -> (f: Fix, ok: bool) {
	root := itg_root()
	f.exe = strings.concatenate({root, "/.raven/claude-fixture"}, context.temp_allocator)
	base := strings.concatenate({root, "/.raven/claude-fixture-cwd"}, context.temp_allocator)
	f.cwd = strings.concatenate({base, "/", scenario}, context.temp_allocator)
	cexe, _ := strings.clone_to_cstring(f.exe, context.temp_allocator)
	if !process.is_regular_executable(cexe) {
		testing.expectf(t, false, "fixture missing: build it first (%s)", f.exe)
		return f, false
	}
	itg_dir(base)
	itg_dir(f.cwd)
	return f, true
}

@(private = "file")
ITG_ENV := [?]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}

@(private = "file")
itg_config :: proc(f: Fix) -> agent.Session_Config {
	cfg := agent.default_config(.ClaudeCode)
	cfg.executable = f.exe
	cfg.working_dir = f.cwd
	cfg.env = ITG_ENV[:]
	return cfg
}

@(private = "file")
ITG_OPTS :: Options{timeout_ms = 20_000, grace_ms = 300, reap_ms = 2_000}

// The test runner executes tests on several threads by default, and other
// tests open pipes concurrently. A process-wide descriptor probe is only
// meaningful when this package's tests run on one thread, so those checks are
// enabled by -define:ODIN_TEST_THREADS=1 and skipped (with a log line) otherwise.
@(private = "file")
ITG_THREADS :: #config(ODIN_TEST_THREADS, 0)

@(private = "file")
fd_checks_enabled :: proc(t: ^testing.T) -> bool {
	if ITG_THREADS != 1 {
		fmt.eprintln("descriptor-count assertions skipped: run with -define:ODIN_TEST_THREADS=1")
		return false
	}
	return true
}

// fd_probe returns the lowest free descriptor number: it changes only when a
// descriptor was opened and not closed (or the reverse) in between.
@(private = "file")
fd_probe :: proc() -> int {
	fd := itg_dup(0)
	if fd >= 0 {
		itg_close(fd)
	}
	return int(fd)
}

@(private = "file")
Turn :: struct {
	out:   agent.Outcome,
	col:   Collector,
	arena: mem.Dynamic_Arena,
}

@(private = "file")
turn_run :: proc(tn: ^Turn, cfg: agent.Session_Config, input: agent.Turn_Input, opts: ^Options) {
	mem.dynamic_arena_init(&tn.arena)
	tn.out = agent.run_turn(driver(opts), cfg, input, collector_sink(&tn.col), agent.Cancel{}, mem.dynamic_arena_allocator(&tn.arena))
}

@(private = "file")
turn_destroy :: proc(tn: ^Turn) {
	collector_destroy(&tn.col)
	mem.dynamic_arena_destroy(&tn.arena)
}

// --- repeated turns ------------------------------------------------------------------

@(test)
integration_one_session_serves_repeated_attempts :: proc(t: ^testing.T) {
	f, ok := itg_fixture(t, "ok")
	if !ok { return }
	opts := ITG_OPTS
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	drv := driver(&opts)
	h, oerr := drv.open(drv.ctx, itg_config(f), agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if oerr.kind != .None { return }

	fd_checks := fd_checks_enabled(t)
	before := fd_probe()
	first: Collector
	defer collector_destroy(&first)
	for attempt in 1 ..= 3 {
		col: Collector
		res, err := drv.prompt(h, agent.Turn_Input{prompt = "hello"}, u32(attempt), collector_sink(&col), agent.Cancel{}, a)
		testing.expectf(t, err.kind == .None, "attempt %d: %v/%d", attempt, err.kind, err.code)
		testing.expect_value(t, res.result_text, "Hello")
		testing.expect_value(t, res.vendor_session_id, "sess-1")
		testing.expect_value(t, joined(&col, .TextDelta), "Hello")
		if attempt == 1 {
			for e in col.events {
				text, _ := strings.clone(e.text)
				append(&first.events, Seen{e.kind, text, e.usage})
			}
		} else {
			// Every attempt is indistinguishable from the first: nothing carries over.
			testing.expect_value(t, len(col.events), len(first.events))
			for i in 0 ..< min(len(col.events), len(first.events)) {
				testing.expect(t, col.events[i].kind == first.events[i].kind && col.events[i].text == first.events[i].text && col.events[i].usage == first.events[i].usage)
			}
		}
		collector_destroy(&col)
	}
	if fd_checks {
		testing.expect_value(t, fd_probe(), before) // no descriptor outlives a prompt
	}
	testing.expect_value(t, drv.close(h, a).kind, agent.Error_Kind.None)
}

@(test)
integration_failed_attempt_leaves_no_state_for_the_next :: proc(t: ^testing.T) {
	f, ok := itg_fixture(t, "error_result")
	if !ok { return }
	opts := ITG_OPTS
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	drv := driver(&opts)
	h, oerr := drv.open(drv.ctx, itg_config(f), agent.Cancel{}, a)
	testing.expect_value(t, oerr.kind, agent.Error_Kind.None)
	if oerr.kind != .None { return }
	for attempt in 1 ..= 3 {
		col: Collector
		res, err := drv.prompt(h, agent.Turn_Input{prompt = "hello"}, u32(attempt), collector_sink(&col), agent.Cancel{}, a)
		testing.expect_value(t, err.kind, agent.Error_Kind.Process)
		testing.expect(t, !err.retryable) // visible output was produced
		testing.expect_value(t, res.result_text, "")
		testing.expect_value(t, res.vendor_session_id, "")
		testing.expect_value(t, joined(&col, .TextDelta), "Hel") // never accumulated across attempts
		collector_destroy(&col)
	}
	testing.expect_value(t, drv.close(h, a).kind, agent.Error_Kind.None)
}

// --- descriptor and memory hygiene ----------------------------------------------------

@(test)
integration_many_turns_of_every_outcome_leak_nothing :: proc(t: ^testing.T) {
	scenarios := [?]string{"ok", "exit7", "error_result", "bad_json", "partial_exit", "deny_tool", "group_holder", "stderr_flood", "dup_result", "empty"}
	// Warm up once so lazily created process-wide descriptors cannot be mistaken
	// for leaks.
	for s in scenarios[:1] {
		f, ok := itg_fixture(t, s)
		if !ok { return }
		opts := ITG_OPTS
		tn: Turn
		turn_run(&tn, itg_config(f), agent.Turn_Input{prompt = "hello"}, &opts)
		turn_destroy(&tn)
	}
	fd_checks := fd_checks_enabled(t)
	before := fd_probe()
	testing.expect(t, before >= 0)
	for round in 0 ..< 3 {
		for s in scenarios {
			f, ok := itg_fixture(t, s)
			if !ok { return }
			opts := ITG_OPTS
			tn: Turn
			turn_run(&tn, itg_config(f), agent.Turn_Input{prompt = "hello"}, &opts)
			testing.expectf(t, tn.out.attempts == 1, "%s round %d: attempts %d", s, round, tn.out.attempts)
			testing.expectf(t, tn.out.close_error.kind == .None, "%s round %d: close error %v", s, round, tn.out.close_error.kind)
			turn_destroy(&tn)
			if fd_checks {
				now := fd_probe()
				testing.expectf(t, now == before, "%s round %d: descriptor count changed (%d -> %d)", s, round, before, now)
			}
		}
	}
}

@(test)
integration_driver_allocates_only_from_the_turn_scratch :: proc(t: ^testing.T) {
	f, ok := itg_fixture(t, "ok")
	if !ok { return }
	opts := ITG_OPTS
	for _ in 0 ..< 3 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, mem.tracking_allocator(&track), mem.tracking_allocator(&track))
		col: Collector
		out := agent.run_turn(driver(&opts), itg_config(f), agent.Turn_Input{prompt = "hello"}, collector_sink(&col), agent.Cancel{}, mem.dynamic_arena_allocator(&arena))
		testing.expect_value(t, out.err.kind, agent.Error_Kind.None)
		testing.expect_value(t, out.result.result_text, "Hello")
		collector_destroy(&col)
		mem.dynamic_arena_destroy(&arena)
		// Everything the turn needed lived in scratch and went away with it.
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
}

// --- environment isolation ---------------------------------------------------------------

@(test)
integration_only_allowed_environment_reaches_the_child :: proc(t: ^testing.T) {
	// The fixture exits 96 on any variable outside PATH/HOME/TMPDIR/LANG/LC_ALL,
	// and on a PATH that is not exactly the one configured.
	f, ok := itg_fixture(t, "ok")
	if !ok { return }
	opts := ITG_OPTS
	base := []agent.Env_Entry{
		{"PATH", "/usr/bin:/bin"},
		{"HOME", "/var/empty"},
		{"ANTHROPIC_API_KEY", "synthetic-not-a-key"},
		{"AWS_SECRET_ACCESS_KEY", "synthetic-not-a-key"},
		{"DYLD_INSERT_LIBRARIES", "/nonexistent.dylib"},
		{"SHELL", "/bin/sh"},
	}
	extra := []agent.Env_Entry{{"LANG", "C"}, {"LC_ALL", "C"}, {"TMPDIR", "/tmp"}}
	cfg := itg_config(f)
	cfg.env = base
	cfg.extra_env = extra
	tn: Turn
	defer turn_destroy(&tn)
	turn_run(&tn, cfg, agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expectf(t, tn.out.err.kind == .None, "child saw a forbidden environment: %v/%d", tn.out.err.kind, tn.out.err.code)
	testing.expect_value(t, tn.out.result.result_text, "Hello")
}

@(test)
integration_environment_override_of_path_is_applied_not_merged :: proc(t: ^testing.T) {
	// extra_env replaces PATH rather than adding a second entry; the fixture
	// rejects both a wrong value and a duplicate.
	f, ok := itg_fixture(t, "ok")
	if !ok { return }
	opts := ITG_OPTS
	cfg := itg_config(f)
	cfg.env = []agent.Env_Entry{{"PATH", "/definitely/not/used"}}
	cfg.extra_env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	tn: Turn
	defer turn_destroy(&tn)
	turn_run(&tn, cfg, agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expectf(t, tn.out.err.kind == .None, "%v/%d", tn.out.err.kind, tn.out.err.code)
}

// --- PATH resolution ---------------------------------------------------------------------

@(test)
integration_claude_resolves_in_path_order_and_only_through_absolute_components :: proc(t: ^testing.T) {
	root := itg_root()
	base := strings.concatenate({root, "/.raven/claude-path-test"}, context.temp_allocator)
	first := strings.concatenate({base, "/first"}, context.temp_allocator)
	second := strings.concatenate({base, "/second"}, context.temp_allocator)
	empty := strings.concatenate({base, "/empty"}, context.temp_allocator)
	itg_dir(strings.concatenate({root, "/.raven"}, context.temp_allocator))
	itg_dir(base)
	itg_dir(first)
	itg_dir(second)
	itg_dir(empty)
	// Links may already exist from an earlier run; EEXIST is fine.
	itg_symlink("/usr/bin/true", strings.clone_to_cstring(strings.concatenate({first, "/claude"}, context.temp_allocator), context.temp_allocator))
	itg_symlink("/usr/bin/false", strings.clone_to_cstring(strings.concatenate({second, "/claude"}, context.temp_allocator), context.temp_allocator))

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	want_first := strings.concatenate({first, "/claude"}, context.temp_allocator)
	want_second := strings.concatenate({second, "/claude"}, context.temp_allocator)

	exe, err := resolve_claude(strings.concatenate({first, ":", second}, context.temp_allocator), a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	testing.expect_value(t, string(exe), want_first)

	exe, err = resolve_claude(strings.concatenate({second, ":", first}, context.temp_allocator), a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	testing.expect_value(t, string(exe), want_second)

	// A directory without the executable is skipped, not an error.
	exe, err = resolve_claude(strings.concatenate({empty, ":", second}, context.temp_allocator), a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	testing.expect_value(t, string(exe), want_second)

	// Not found anywhere.
	_, err = resolve_claude(empty, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.Process)

	// Relative and empty components are rejected, even after a usable one.
	bad_paths := [?]string{
		"",
		":",
		"relative",
		".",
		strings.concatenate({"bin:", second}, context.temp_allocator),
		strings.concatenate({empty, "::", second}, context.temp_allocator),
		strings.concatenate({empty, ":"}, context.temp_allocator),
		strings.concatenate({empty, ":./x"}, context.temp_allocator),
	}
	for bad in bad_paths {
		_, e := resolve_claude(bad, a)
		testing.expectf(t, e.kind == .InvalidParams, "%q: %v", bad, e.kind)
	}
	// Every component is validated before any is searched: a later bad
	// component rejects the PATH even behind a usable earlier hit.
	_, err = resolve_claude(strings.concatenate({first, ":relative"}, context.temp_allocator), a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)

	// A directory named claude, or a non-executable file, is not a match.
	dir_claude := strings.concatenate({base, "/dirhit"}, context.temp_allocator)
	itg_dir(dir_claude)
	itg_dir(strings.concatenate({dir_claude, "/claude"}, context.temp_allocator))
	exe, err = resolve_claude(strings.concatenate({dir_claude, ":", second}, context.temp_allocator), a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	testing.expect_value(t, string(exe), want_second)
	_, err = resolve_claude(dir_claude, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.Process)

	// A component too long for the storage budget is refused before any copy.
	long := strings.repeat("/a", process.ARG_ENV_BYTES_LIMIT, context.temp_allocator)
	_, err = resolve_claude(long, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
}

// --- chunking equivalence at process level -----------------------------------------------

@(test)
integration_byte_at_a_time_child_output_equals_burst_output :: proc(t: ^testing.T) {
	fa, oka := itg_fixture(t, "ok")
	if !oka { return }
	fb, okb := itg_fixture(t, "chunky")
	if !okb { return }
	opts := ITG_OPTS
	burst, drip: Turn
	defer turn_destroy(&burst)
	defer turn_destroy(&drip)
	turn_run(&burst, itg_config(fa), agent.Turn_Input{prompt = "hello"}, &opts)
	turn_run(&drip, itg_config(fb), agent.Turn_Input{prompt = "hello"}, &opts)
	testing.expect_value(t, burst.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, drip.out.err.kind, agent.Error_Kind.None)
	testing.expect_value(t, drip.out.result, burst.out.result)
	testing.expect_value(t, len(drip.col.events), len(burst.col.events))
	for i in 0 ..< min(len(drip.col.events), len(burst.col.events)) {
		a, b := burst.col.events[i], drip.col.events[i]
		testing.expectf(t, a.kind == b.kind && a.text == b.text && a.usage == b.usage, "event %d differs", i)
	}
}

// --- cancellation racing a denial ----------------------------------------------------------

@(private = "file")
Racer :: struct {
	col:  Collector,
	flag: bool,
}

@(private = "file")
racer_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	r := (^Racer)(ctx)
	ok := collect_emit(&r.col, ev)
	if ev.kind == .PermissionDenied {
		r.flag = true // the caller cancels while the denial is being delivered
	}
	return ok
}

@(test)
integration_cancel_racing_a_denial_emits_one_denial_and_nothing_after :: proc(t: ^testing.T) {
	f, ok := itg_fixture(t, "deny_tool")
	if !ok { return }
	opts := Options{timeout_ms = 20_000, grace_ms = 200, reap_ms = 2_000}
	rc: Racer
	defer collector_destroy(&rc.col)
	cancel := agent.Cancel{ctx = &rc.flag, requested = proc(ctx: rawptr) -> bool { return (^bool)(ctx)^ }}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	started := process.now_ms()
	out := agent.run_turn(driver(&opts), itg_config(f), agent.Turn_Input{prompt = "hello"}, agent.Event_Sink{ctx = &rc, emit = racer_emit}, cancel, mem.dynamic_arena_allocator(&arena))
	elapsed := process.now_ms() - started
	// Whichever fault latched first wins, but the outcome is a failure with a
	// single denial, no answer and no event after it.
	testing.expect(t, out.err.kind == .UnsupportedCapability || out.err.kind == .Cancelled)
	testing.expect_value(t, count_kind(&rc.col, .PermissionDenied), 1)
	testing.expect_value(t, count_kind(&rc.col, .ResponseSnapshot), 0)
	testing.expect_value(t, out.result.result_text, "")
	testing.expect(t, out.err.unknown_outcome)
	testing.expect_value(t, out.attempts, u32(1))
	n := len(rc.col.events)
	if n > 0 {
		testing.expect_value(t, rc.col.events[n - 1].kind, agent.Event_Kind.PermissionDenied)
	}
	testing.expectf(t, elapsed < 5_000, "took %d ms", elapsed)
}
