package main

// Replays ITF traces of pi_rpc/recovery.qnt against the production decision
// core (pi_rpc/machine.odin, the same functions the driver calls for every
// frame). Only the operation name selects the production call; the expected
// observables are read separately and compared field by field. The
// implementation state is never written from expected values.
//
//   pi-rpc-replay trace.itf.json...
//
// Display is counted in units of a third of the display limit so that the
// model's bound of three units is the production bound exactly.

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import "../../agent"
import pi ".."

UNIT :: pi.TEXT_LIMIT / 3

NAMES :: [?]string{
	"init", "setup_done", "write", "started", "handled",
	"delta0", "delta1", "delta2",
	"failure_plain", "failure_a", "failure_b",
	"snapshot_none", "snapshot_a", "snapshot_b",
	"retry_start", "retry_end_ok", "retry_end_bad",
	"end_none", "end_a", "end_b",
	"settled", "drained", "release",
	"fail_protocol", "fail_process", "fail_cancelled", "fail_timeout", "fail_memory",
}

usage_for :: proc(id: int) -> agent.Usage {
	switch id {
	case 1:
		return {present = {.Input, .Output}, input_tokens = 7, output_tokens = 3}
	case 2:
		return {present = {.Input, .Output}, input_tokens = 456, output_tokens = 4}
	}
	return {}
}

summary_for :: proc(id: int) -> pi.Summary {
	switch id {
	case 1:
		return {status = 429}
	case 2:
		return {status = 500}
	}
	return {}
}

step :: proc(m: ^pi.Machine, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	switch name {
	case "init":
		m^ = {}
		return true
	case "setup_done":
		return pi.machine_setup_done(m)
	case "write":
		return pi.machine_write(m)
	case "started":
		return pi.machine_started(m)
	case "handled":
		return pi.machine_handled(m)
	case "delta0":
		return pi.machine_delta(m, 0)
	case "delta1":
		return pi.machine_delta(m, UNIT)
	case "delta2":
		return pi.machine_delta(m, 2 * UNIT)
	case "failure_plain":
		return pi.machine_failure(m, summary_for(0))
	case "failure_a":
		return pi.machine_failure(m, summary_for(1))
	case "failure_b":
		return pi.machine_failure(m, summary_for(2))
	case "snapshot_none":
		return pi.machine_snapshot(m, usage_for(0))
	case "snapshot_a":
		return pi.machine_snapshot(m, usage_for(1))
	case "snapshot_b":
		return pi.machine_snapshot(m, usage_for(2))
	case "retry_start":
		return pi.machine_retry_start(m)
	case "retry_end_ok":
		return pi.machine_retry_end(m, true)
	case "retry_end_bad":
		return pi.machine_retry_end(m, false)
	case "end_none":
		return pi.machine_agent_end(m, false, usage_for(0))
	case "end_a":
		return pi.machine_agent_end(m, true, usage_for(1))
	case "end_b":
		return pi.machine_agent_end(m, true, usage_for(2))
	case "settled":
		return pi.machine_settled(m)
	case "drained":
		return pi.machine_drained(m)
	case "release":
		return pi.machine_release(m)
	case "fail_protocol":
		return pi.machine_fail(m, .Protocol)
	case "fail_process":
		return pi.machine_fail(m, .Process)
	case "fail_cancelled":
		return pi.machine_fail(m, .Cancelled)
	case "fail_timeout":
		return pi.machine_fail(m, .Timeout)
	case "fail_memory":
		return pi.machine_fail(m, .Memory)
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

UNMAPPED_SUMMARY_ID :: -9 // a summary the model does not enumerate

summary_id :: proc(s: pi.Summary) -> int {
	if s.code != .None {
		return UNMAPPED_SUMMARY_ID
	}
	switch s.status {
	case 0:
		return 0
	case 429:
		return 1
	case 500:
		return 2
	}
	return UNMAPPED_SUMMARY_ID
}

matches :: proc(m: ^pi.Machine, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	u_in, u_out := -1, -1
	if .Input in m.usage.present {
		u_in = int(m.usage.input_tokens)
	}
	if .Output in m.usage.present {
		u_out = int(m.usage.output_tokens)
	}
	good := true
	if !field_str(s, "phase", fmt.tprintf("%v", m.phase)) { good = false }
	if !field_str(s, "fault", fmt.tprintf("%v", m.fault)) { good = false }
	if !field_int(s, "issued", int(m.issued)) { good = false }
	if !field_int(s, "texts", int(m.texts)) { good = false }
	if !field_int(s, "bytes", int(m.bytes / u64(UNIT))) { good = false }
	if !field_int(s, "u_in", u_in) { good = false }
	if !field_int(s, "u_out", u_out) { good = false }
	if !field_int(s, "summary", summary_id(m.summary)) { good = false }
	if !field_bool(s, "exposed", m.exposed) { good = false }
	if !field_bool(s, "definitive", m.definitive) { good = false }
	if !field_bool(s, "tainted", m.tainted) { good = false }
	if !field_bool(s, "conflict", m.conflict) { good = false }
	if !field_bool(s, "ended", m.ended) { good = false }
	if !field_bool(s, "terminal", m.terminal) { good = false }
	if !field_bool(s, "success", m.success) { good = false }
	if !field_bool(s, "released", m.released) { good = false }
	exposed, has_exposed := s["exposed"].(bool)
	definitive, has_definitive := s["definitive"].(bool)
	if !has_exposed || !has_definitive || pi.machine_unknown(m^) != (exposed && !definitive) {
		fmt.eprintln("mismatch unknown actual", pi.machine_unknown(m^))
		good = false
	}
	return good
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		append(&paths, arg)
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: pi-rpc-replay trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(pi.Machine){
		selector = "op",
		actions  = make(map[string]proc(state: ^pi.Machine, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	for name in NAMES {
		model.actions[name] = step
	}
	for path in paths {
		state: pi.Machine
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
