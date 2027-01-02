package main

import "core:fmt"
import "core:strings"
import a "../../agent"

// Consumer-side regression. Never log provider text, even on a failure.
Capture :: struct {
	answer, reasoning: strings.Builder,
	order: bool, index: int, mismatch: bool,
}

record :: proc(ctx: rawptr, event: a.Event) -> bool {
	c := cast(^Capture)ctx
	if c.order {
		want := [6]a.Event{{kind=.ThinkingDelta,text="s"}, {kind=.TextDelta,text="s"}, {kind=.Warning,text="notice"}, {kind=.TextDelta,text="1"}, {kind=.ThinkingDelta,text="o"}, {kind=.TextDelta,text="2"}}
		if c.index >= len(want) {c.mismatch = true} else if event.kind != want[c.index].kind || event.text != want[c.index].text {c.mismatch = true}
		c.index += 1
	}
	if event.kind == .TextDelta {strings.write_string(&c.answer, event.text)}
	if event.kind == .ThinkingDelta {strings.write_string(&c.reasoning, event.text)}
	return true
}

check :: proc(split: int, flip: bool, separator: a.Event_Kind, exposed: ^int) -> bool {
	token := "fixture-only"
	first, second := a.Event_Kind.TextDelta, a.Event_Kind.ThinkingDelta
	if flip {first, second = second, first}
	cfg := a.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.extra_env = []a.Env_Entry{{"TEST_VALUE", token}}
	s := a.Script{steps=[]a.Script_Step{
		{kind=.Emit, event={kind=first, text=token[:split]}},
		{kind=.Emit, event={kind=second, text=token[:split]}},
		{kind=.Emit, event={kind=separator, text="notice"}},
		{kind=.Emit, event={kind=second, text=token[split:]}},
		{kind=.Finish, result={result_text="ok"}},
	}}
	c: Capture
	defer strings.builder_destroy(&c.answer)
	defer strings.builder_destroy(&c.reasoning)
	out := a.run_turn(a.scripted_driver(&s), cfg, {prompt="test"}, {ctx=&c, emit=record}, {}, context.allocator)
	defer a.free_outcome(&out, context.allocator)
	emitted := strings.to_string(c.answer) if flip else strings.to_string(c.reasoning)
	if strings.contains(emitted, token) {exposed^ += 1}
	return out.err.kind == .None && s.closes == 1 && emitted == "[redacted]"
}

main :: proc() {
	check_order()
	check_late_cancel()
	bad, exposed := 0, 0
	for i in 1..<len("fixture-only") {
		for k in ([]a.Event_Kind{.Warning, .Usage}) {
			for flip in ([]bool{false,true}) {
				if !check(i,flip,k,&exposed) {bad += 1}
			}
		}
	}
	fmt.println("Mismatches across 44 stream partitions",bad,"unmasked",exposed)
	assert(bad == 0)
}

// A pending reasoning suffix must not reorder text around a warning.
// Finish has no answer of its own, so the fallback must include every chunk.
check_order :: proc() {
	cfg := a.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.extra_env = []a.Env_Entry{{"TEST_VALUE", "sample-token"}}
	s := a.Script{steps=[]a.Script_Step{
		{kind=.Emit, event={kind=.ThinkingDelta,text="s"}},
		{kind=.Emit, event={kind=.TextDelta,text="s"}},
		{kind=.Emit, event={kind=.Warning,text="notice"}},
		{kind=.Emit, event={kind=.TextDelta,text="1"}},
		{kind=.Emit, event={kind=.ThinkingDelta,text="o"}},
		{kind=.Emit, event={kind=.TextDelta,text="2"}},
		{kind=.Finish},
	}}
	c := Capture{order=true}
	defer strings.builder_destroy(&c.answer)
	defer strings.builder_destroy(&c.reasoning)
	out := a.run_turn(a.scripted_driver(&s), cfg, {prompt="test"}, {ctx=&c, emit=record}, {}, context.allocator)
	defer a.free_outcome(&out, context.allocator)
	assert(out.err.kind == .None && s.closes == 1 && out.result.result_text == "s12")
	assert(!c.mismatch && c.index == 6)
	assert(strings.to_string(c.answer) == "s12" && strings.to_string(c.reasoning) == "so")
}

// An external cancellation may arrive inside the first callback of a burst.
// Even a callback returning true cannot authorize delivery after that signal.
check_late_cancel :: proc() {
	cfg := a.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.extra_env = []a.Env_Entry{{"TEST_VALUE", "sample-token"}}
	s := a.Script{steps=[]a.Script_Step{
		{kind=.Emit, event={kind=.TextDelta,text="s"}},
		{kind=.Emit, event={kind=.Warning,text="warning"}},
		{kind=.Emit, event={kind=.TextDelta,text="1"}},
		{kind=.Finish, result={result_text="unreachable"}},
	}}
	count := 0
	sink := a.Event_Sink{ctx=&count, emit=proc(ctx: rawptr, _: a.Event) -> bool {
		(cast(^int)ctx)^ += 1
		return true
	}}
	cancel := a.Cancel{ctx=&count, requested=proc(ctx: rawptr) -> bool {return (cast(^int)ctx)^ > 0}}
	out := a.run_turn(a.scripted_driver(&s), cfg, {prompt="test"}, sink, cancel, context.allocator)
	defer a.free_outcome(&out, context.allocator)
	assert(count == 1 && s.closes == 1 && out.err.kind == .Cancelled && out.result.result_text == "")
}
