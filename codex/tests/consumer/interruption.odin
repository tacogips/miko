package main

import "core:c"
import "core:mem"
import "core:strings"

import "../../../agent"
import "../../../codex"

Interruption_Check :: struct {
	handle: rawptr, // lifetime: owned by the caller until close
	events: int,
}

interruption_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	p := (^Interruption_Check)(ctx)
	assert(codex.observe_interruption(p.handle) == .Unavailable)
	assert(event == agent.Event{kind = .TextDelta, text = "Hel"})
	p.events += 1
	return true
}

interruption_cancel :: proc(ctx: rawptr) -> bool {
	p := (^Interruption_Check)(ctx)
	assert(codex.observe_interruption(p.handle) == .Unavailable)
	return p.events != 0
}

interruption_consumer :: proc(fixture, root: string) {
	assert(codex.observe_interruption(nil) == .Unavailable)
	cases := [?]struct {
		name: string,
		access: agent.Access_Level,
		receipt: codex.Interruption_Receipt,
	}{
		{"receipt_ack_first", .Locked, .Interrupted_No_Tools},
		{"receipt_ro_foreign", .ReadOnly, .Interrupted_No_Tools},
		{"receipt_ro_command_output", .ReadOnly, .Unavailable},
		{"receipt_completed", .Locked, .Unavailable},
	}
	for tc in cases {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		scratch := mem.dynamic_arena_allocator(&arena)
		cwd, cwd_err := strings.concatenate({root, "/", tc.name}, scratch)
		assert(cwd_err == nil)
		home, home_err := strings.concatenate({cwd, "/home"}, scratch)
		assert(home_err == nil)
		codex_home, codex_home_err := strings.concatenate({cwd, "/codex-home"}, scratch)
		assert(codex_home_err == nil)
		make_dir(cwd)
		make_dir(home)
		make_dir(codex_home)
		config := agent.default_config(.Codex)
		config.executable, config.working_dir, config.access = fixture, cwd, tc.access
		env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", codex_home}}
		config.env = env[:]
		options := codex.Options{trusted_profile = tc.access == .Locked, settle_ms = 2000}
		driver := codex.driver(&options)
		descriptors := open_descriptors()
		handle, opened := driver.open(driver.ctx, config, {}, scratch)
		assert(opened.kind == .None && handle != nil)
		assert(codex.observe_interruption(handle) == .Unavailable)
		probe := Interruption_Check{handle = handle}
		result, err := driver.prompt(handle, {prompt = "hello"}, 1,
			{ctx = &probe, emit = interruption_emit}, {ctx = &probe, requested = interruption_cancel}, scratch)
		assert(probe.events == 1 && result == {})
		assert(err.kind == .Cancelled && !err.unknown_outcome && !err.retryable)
		copied := codex.observe_interruption(handle)
		assert(copied == tc.receipt && codex.observe_interruption(handle) == copied)
		assert(driver.close(handle, scratch).kind == .None)
		assert(copied == tc.receipt)
		assert(open_descriptors() == descriptors)
		status: c.int
		assert(waitpid(-1, &status, 1) == -1)
	}
}
