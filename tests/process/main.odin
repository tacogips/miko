package main

import "core:os"
import "core:time"
import a "../../agent"
import c "../../claude"

main :: proc() {
	options := c.Options{timeout_ms=1500, grace_ms=150, reap_ms=1500}
	cfg := a.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = os.args[1]
	cfg.env = []a.Env_Entry{{"PATH","/usr/bin:/bin"}}
	assert(len(os.args) == 10)
	// Handle-free prompt admission as a consumer calls it, with an 8 MiB cap.
	{
		size, fits := c.request_bytes("hello", "", 8 * 1024 * 1024)
		assert(fits && size == 85)
		exact, at_cap := c.request_bytes("hello", "", size)
		assert(at_cap && exact == size)
		short, below := c.request_bytes("hello", "", size - 1)
		assert(!below && short == 0)
	}
	// The last scenario directory is the fixed-effort case: the fixture asserts
	// the exact argv (model pair then one "--effort medium" pair).
	{
		medium := cfg
		medium.working_dir = os.args[4]
		medium.model = "claude-test-1"
		medium.effort = .Medium
		out := a.run_turn(c.driver(&options), medium, {prompt="hello"}, {}, {}, context.allocator)
		assert(out.err.kind == .None && out.close_error.kind == .None && out.attempts == 1)
		assert(out.result.result_text == "Hello")
		a.free_outcome(&out, context.allocator)
		same := a.run_turn(c.driver(&options), medium, {prompt="hello", model_override="claude-test-1"}, {}, {}, context.allocator)
		assert(same.err.kind == .None && same.result.result_text == "Hello")
		a.free_outcome(&same, context.allocator)
		other := a.run_turn(c.driver(&options), medium, {prompt="hello", model_override="override-2"}, {}, {}, context.allocator)
		assert(other.err.kind == .InvalidParams && !other.err.unknown_outcome && other.attempts == 1)
		a.free_outcome(&other, context.allocator)
		bad := medium
		bad.effort = .High
		rejected := a.run_turn(c.driver(&options), bad, {prompt="hello"}, {}, {}, context.allocator)
		assert(rejected.err.kind == .UnsupportedCapability && rejected.attempts == 0)
		a.free_outcome(&rejected, context.allocator)
	}
	for scenario, i in os.args[2:4] {
		start := time.tick_now()
		cfg.working_dir = scenario
		out := a.run_turn(c.driver(&options), cfg, {prompt="hello"}, {}, {}, context.allocator)
		defer a.free_outcome(&out, context.allocator)
		assert(out.close_error.kind == .None && out.attempts == 1)
		if i == 0 {
			assert(out.err.kind == .None && out.result.result_text == "Hello")
		} else {
			assert(out.err.kind == .Transport && out.err.code == 60 && len(out.result.result_text) == 0)
			assert(time.tick_since(start) >= 1500*time.Millisecond)
		}
	}
	// Continuation passes only a separate, verified argument. The protocol
	// fixture checks both argv and the successful result event.
	for scenario,i in os.args[5:] {
		cfg.working_dir = scenario
		options.conversation = {.Create,""}
		if i == 1 || i == 4 {options.conversation = {.Resume,"sess-1"}}
		out := a.run_turn(c.driver(&options),cfg,{prompt="hello"},{},{},context.allocator)
		defer a.free_outcome(&out,context.allocator)
		assert(out.close_error.kind == .None && out.attempts == 1)
		if i <= 1 {
			assert(out.err.kind == .None && out.result.vendor_session_id == "sess-1" && out.result.result_text == "Hello")
		} else {
			assert(out.err.kind == .Protocol && out.result.vendor_session_id == "")
		}
	}

}
