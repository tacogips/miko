package main

import "core:fmt"
import "core:os"
import "core:reflect"

import c ".."
import q "../../vendor/raven/quint-odin"

mutate_runs: bool

initial :: proc(state: ^c.State, _: q.Row) -> bool {
	state^ = {}
	return true
}

dispatch :: proc(state: ^c.State, row: q.Row) -> bool {
	name, ok := row["op"].(string)
	if !ok do return false
	for op in c.Operation {
		if reflect.enum_string(op) == name do return c.step(state, op)
	}
	return false
}

matches :: proc(state: ^c.State, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok do return false
	runs, valid := q.integer(s["open_runs"])
	actual := state.open_runs
	if mutate_runs && actual > 0 do actual += 1
	if !valid || runs != i64(actual) {
		fmt.eprintln("mismatch open_runs expected", runs, "actual", actual)
		return false
	}
	phase, p_ok := s["phase"].(string)
	command, c_ok := s["command"].(string)
	if !p_ok || phase != reflect.enum_string(state.phase) || !c_ok || command != reflect.enum_string(state.command) {
		fmt.eprintln("mismatch phase or command", phase, command, state^)
		return false
	}
	verify, v_ok := s["verify"].(bool)
	mark, m_ok := s["mark"].(bool)
	confirmed, f_ok := s["confirmed"].(bool)
	if !v_ok || verify != state.verify || !m_ok || mark != state.mark || !f_ok || confirmed != state.confirmed {
		fmt.eprintln("mismatch verify, mark or confirmed", verify, mark, confirmed, state^)
		return false
	}
	return true
}

main :: proc() {
	paths := os.args[1:]
	if len(paths) > 0 && paths[0] == "--mutate-runs" {
		mutate_runs = true
		paths = paths[1:]
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: connect-replay [--mutate-runs] TRACE...")
		os.exit(2)
	}
	model := q.Model(c.State){selector = "op", matches = matches}
	actions, err := make(type_of(model.actions), len(c.Operation) + 1)
	if err != nil do os.exit(2)
	defer delete(actions)
	model.actions = actions
	if _, init_err := map_insert(&model.actions, "init", initial); init_err != nil do os.exit(2)
	for op in c.Operation {
		if _, set_err := map_insert(&model.actions, reflect.enum_string(op), dispatch); set_err != nil do os.exit(2)
	}
	for path in paths {
		state: c.State
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
