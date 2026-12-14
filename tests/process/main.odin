package main

import "core:os"
import "core:time"
import a "../../agent"
import c "../../claude"

main :: proc() {
	options := c.Options{timeout_ms=1500, grace_ms=150, reap_ms=1500}
	cfg := a.default_config(.ClaudeCode)
	cfg.executable = os.args[1]
	cfg.env = []a.Env_Entry{{"PATH","/usr/bin:/bin"}}
	assert(len(os.args) == 4)
	for scenario, i in os.args[2:] {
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
}
