package main

import a "../../agent"

check_turns :: proc() {
	cfg := a.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	input := a.Turn_Input{prompt = "日本語の資料"}
	finish := a.Script_Step{kind = .Finish, result = {result_text = "完了"}}
	for uncertain in ([]bool{false, true}) {
		fail := a.Script_Step{kind = .Fail, err = {kind = .Transport, retryable = true, unknown_outcome = uncertain}}
		s := a.Script{steps = []a.Script_Step{fail, finish}}
		out := a.run_turn(a.scripted_driver(&s), cfg, input, {}, {}, context.allocator)
		defer a.free_outcome(&out, context.allocator)
		assert(s.opens == 1 && s.closes == 1)
		if uncertain {
			assert(out.err.kind == .Transport && s.prompts == 1 && s.elapsed_ms == 0)
		} else {
			assert(out.err.kind == .None && s.prompts == 2 && s.elapsed_ms == 500)
			assert(out.result.result_text == "完了")
		}
	}
	s := a.Script{steps = []a.Script_Step{finish}}
	cancel := a.Cancel{requested = proc(_: rawptr) -> bool {return true}}
	out := a.run_turn(a.scripted_driver(&s), cfg, input, {}, cancel, context.allocator)
	defer a.free_outcome(&out, context.allocator)
	assert(out.err.kind == .Cancelled && s.opens == 0 && s.prompts == 0 && s.closes == 0)
}
