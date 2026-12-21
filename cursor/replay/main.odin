package main

// Replays ITF traces of cursor/driver.qnt against the production settlement
// core (cursor/machine.odin, the functions the driver calls for every record,
// exit and release). Only the operation name selects the production call. The
// expected observables are read separately and compared field by field. The
// implementation state is never written from expected values.
//
//   cursor-replay [--mutate-join|--mutate-duplicate|--mutate-retry] trace.itf.json...
//
// A mutation emulates a defective production machine, so a trace that reaches
// the corresponding operation must then diverge from the model. A model
// refusal (spawn_again, result_again, progress_late, session_conflict,
// commit_refused) requires the production operation to refuse.

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import cursor ".."

NAMES :: [?]string{
	"init", "admit", "reject", "launch_failed", "spawn", "spawn_again",
	"progress", "progress_late", "session_a", "session_b", "session_conflict",
	"result", "result_usage", "result_blank", "result_again",
	"failure", "eof", "exit_clean", "exit_bad", "cancel", "expire",
	"release_clean", "release_bad", "commit", "commit_refused",
}

Mutation :: enum u8 {
	None,
	Join, // the release is not recorded: the join was removed
	Duplicate, // a duplicate terminal result is admitted
	Retry, // an unknown outcome is launched again
}

mutation: Mutation

step :: proc(m: ^cursor.Machine, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	switch name {
	case "init":
		m^ = {}
		return true
	case "admit":
		return cursor.machine_admit(m)
	case "reject":
		return cursor.machine_reject(m, .Invalid)
	case "launch_failed":
		return cursor.machine_launch_failed(m)
	case "spawn":
		return cursor.machine_spawn(m)
	case "spawn_again":
		refused := !cursor.machine_spawn(m)
		if mutation == .Retry {
			m.launches += 1
		}
		return refused
	case "progress":
		return cursor.machine_progress(m)
	case "progress_late":
		return !cursor.machine_progress(m)
	case "session_a":
		return cursor.machine_session(m, 1)
	case "session_b":
		return cursor.machine_session(m, 2)
	case "session_conflict":
		return !cursor.machine_session(m, 3 - m.session)
	case "result":
		return cursor.machine_result(m, false, false)
	case "result_usage":
		return cursor.machine_result(m, false, true)
	case "result_blank":
		return cursor.machine_result(m, true, false)
	case "result_again":
		refused := !cursor.machine_result(m, false, false)
		if mutation == .Duplicate {
			m.terminals += 1
		}
		return refused
	case "failure":
		return cursor.machine_failure(m)
	case "eof":
		return cursor.machine_eof(m)
	case "exit_clean":
		return cursor.machine_exit(m, true)
	case "exit_bad":
		return cursor.machine_exit(m, false)
	case "cancel":
		return cursor.machine_fail(m, .Cancelled)
	case "expire":
		return cursor.machine_fail(m, .Timeout)
	case "release_clean":
		ok := cursor.machine_release(m, true)
		if mutation == .Join {
			m.released = false
			m.release_clean = false
		}
		return ok
	case "release_bad":
		return cursor.machine_release(m, false)
	case "commit":
		return cursor.machine_commit(m)
	case "commit_refused":
		return !cursor.machine_commit(m)
	}
	fmt.eprintln("unknown op", name)
	return false
}

field_bool :: proc(s: q.Row, name: string, actual: bool) -> bool {
	expected, ok := s[name].(bool)
	if !ok || expected != actual {
		fmt.eprintln("mismatch", name, "expected", s[name], "actual", actual)
		return false
	}
	return true
}

field_str :: proc(s: q.Row, name: string, actual: string) -> bool {
	expected, ok := s[name].(string)
	if !ok || expected != actual {
		fmt.eprintln("mismatch", name, "expected", s[name], "actual", actual)
		return false
	}
	return true
}

field_int :: proc(s: q.Row, name: string, actual: int) -> bool {
	expected, ok := q.integer(s[name])
	if !ok || int(expected) != actual {
		fmt.eprintln("mismatch", name, "expected", expected, "actual", actual)
		return false
	}
	return true
}

matches :: proc(m: ^cursor.Machine, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	good := true
	if !field_str(s, "phase", fmt.tprintf("%v", m.phase)) { good = false }
	if !field_str(s, "fault", fmt.tprintf("%v", m.fault)) { good = false }
	if !field_int(s, "launches", int(m.launches)) { good = false }
	if !field_int(s, "terminals", int(m.terminals)) { good = false }
	if !field_int(s, "session", int(m.session)) { good = false }
	if !field_bool(s, "spawned", m.spawned) { good = false }
	if !field_bool(s, "eof", m.eof) { good = false }
	if !field_bool(s, "exited", m.exited) { good = false }
	if !field_bool(s, "exit_clean", m.exit_clean) { good = false }
	if !field_bool(s, "released", m.released) { good = false }
	if !field_bool(s, "release_clean", m.release_clean) { good = false }
	if !field_bool(s, "usage", m.usage) { good = false }
	if !field_bool(s, "success", m.success) { good = false }
	spawned, has_spawned := s["spawned"].(bool)
	success, has_success := s["success"].(bool)
	if !has_spawned || !has_success || cursor.machine_unknown(m^) != (spawned && !success) {
		fmt.eprintln("mismatch unknown actual", cursor.machine_unknown(m^))
		good = false
	}
	return good
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		switch arg {
		case "--mutate-join":
			mutation = .Join
		case "--mutate-duplicate":
			mutation = .Duplicate
		case "--mutate-retry":
			mutation = .Retry
		case:
			append(&paths, arg)
		}
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: cursor-replay [--mutate-join|--mutate-duplicate|--mutate-retry] trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(cursor.Machine){
		selector = "op",
		actions  = make(map[string]proc(state: ^cursor.Machine, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	for name in NAMES {
		model.actions[name] = step
	}
	for path in paths {
		state: cursor.Machine
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
