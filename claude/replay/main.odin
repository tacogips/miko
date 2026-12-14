package main

// Replays ITF traces of claude/driver.qnt against the production lifecycle
// (claude/life.odin, the same life_step the driver loop calls).
//
//   .raven/claude-replay [--mutate-reaps] trace.itf.json...
//
// Each state's action input is only its `op` name; the expected observables
// are read separately and compared field by field. The implementation state is
// never written from expected values. --mutate-reaps shifts the expected reap
// count after a release or a completed turn. Some traces end at release
// to check that losing ownership cannot be followed by a reap.

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import claude ".."

Mutate :: struct {
	reaps: bool,
}

mutate := Mutate{}

Bool_Field :: struct {
	name:  string,
	value: bool,
}

step :: proc(state: ^claude.Life, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	op, ok := claude.life_op_parse(name)
	if !ok {
		fmt.eprintln("unknown op", name)
		return false
	}
	// Quint's init is a state, not a transition the implementation may refuse.
	return claude.life_step(state, op)
}

field_bool :: proc(s: q.Row, name: string, actual: bool) -> bool {
	expected, ok := s[name].(bool)
	if !ok || expected != actual {
		fmt.eprintln("mismatch", name, "expected", s[name], "actual", actual)
		return false
	}
	return true
}

field_int :: proc(s: q.Row, name: string, actual: int, shift: int = 0) -> bool {
	expected, ok := q.integer(s[name])
	if !ok || int(expected) + shift != actual {
		fmt.eprintln("mismatch", name, "expected", int(expected) + shift, "actual", actual)
		return false
	}
	return true
}

matches :: proc(l: ^claude.Life, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	phase, phase_ok := s["phase"].(string)
	if !phase_ok || phase != claude.phase_name(l.phase) {
		fmt.eprintln("mismatch phase expected", s["phase"], "actual", claude.phase_name(l.phase))
		return false
	}
	shift := 0
	if mutate.reaps && (l.done || l.unconsumed) { shift = 1 }
	good := true
	if !field_int(s, "spawns", l.spawns) { good = false }
	if !field_int(s, "reaps", l.reaps, shift) { good = false }
	if !field_int(s, "releases", l.releases) { good = false }
	if !field_int(s, "closes", l.closes) { good = false }
	if !field_int(s, "retries", l.retries) { good = false }
	flags := [?]Bool_Field{
		{"stdin_open", l.stdin_open}, {"out_open", l.out_open}, {"exited", l.exited},
		{"clean", l.clean}, {"group_killed", l.group_killed}, {"termed", l.termed},
		{"written", l.written}, {"complete", l.complete}, {"visible", l.visible},
		{"sealed", l.sealed}, {"vis_at_seal", l.vis_at_seal}, {"denied", l.denied},
		{"cancelled", l.cancelled}, {"failed", l.failed}, {"result_ok", l.result_ok},
		{"known", l.known}, {"overrun", l.overrun}, {"done", l.done},
		{"success", l.success}, {"retryable", l.retryable}, {"transient", l.transient},
		{"granted", l.granted}, {"bad_retry", l.bad_retry}, {"unconsumed", l.unconsumed},
	}
	for f in flags {
		if !field_bool(s, f.name, f.value) { good = false }
	}
	return good && claude.life_safe(l)
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		if arg == "--mutate-reaps" {
			mutate.reaps = true
		} else {
			append(&paths, arg)
		}
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: claude-replay [--mutate-reaps] trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(claude.Life){
		selector = "op",
		actions  = make(map[string]proc(state: ^claude.Life, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	for op in claude.Life_Op {
		model.actions[claude.life_op_name(op)] = step
	}
	for path in paths {
		state: claude.Life
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
