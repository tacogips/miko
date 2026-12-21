package main

// Replays ITF traces of httpturn/settlement.qnt against the production
// decision core (httpturn/settle.odin, the same settle_step the driver calls
// for every admission, frame and host signal). Only the operation name selects
// the input. The expected observables are read separately and compared field
// by field. The implementation state is never written from expected values.
//
//   httpturn-replay trace.itf.json...

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import ht ".."

Call :: struct {
	name:   string,
	input:  ht.Input,
	wrote:  bool,
	status: u16,
}

CALLS :: [?]Call{
	{"admit", .Admit, false, 0},
	{"reject", .Reject, false, 0},
	{"reject_w", .Reject, true, 0},
	{"head", .Head, false, 200},
	{"head_w", .Head, true, 200},
	{"status_429", .Bad_Status, false, 429},
	{"status_302", .Bad_Status, true, 302},
	{"delta", .Delta, false, 0},
	{"usage", .Usage, false, 0},
	{"terminal", .Terminal, false, 0},
	{"trailer", .Trailer, false, 0},
	{"bad_frame", .Bad_Frame, false, 0},
	{"bad_frame_w", .Bad_Frame, true, 0},
	{"provider_error", .Provider_Error, false, 0},
	{"provider_error_w", .Provider_Error, true, 0},
	{"eof", .Eof, false, 0},
	{"eof_w", .Eof, true, 0},
	{"fail", .Fail, false, 0},
	{"fail_w", .Fail, true, 0},
	{"cancel", .Cancel, false, 0},
	{"cancel_w", .Cancel, true, 0},
	{"expire", .Expire, false, 0},
	{"expire_w", .Expire, true, 0},
	{"revoke", .Revoke, false, 0},
	{"revoke_w", .Revoke, true, 0},
	{"sink_stop", .Sink_Stop, false, 0},
	{"sink_stop_w", .Sink_Stop, true, 0},
}

step :: proc(m: ^ht.Settle, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	if name == "init" {
		m^ = {}
		return true
	}
	for call in CALLS {
		if call.name == name {
			ht.settle_step(m, call.input, call.wrote, call.status)
			return true
		}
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

matches :: proc(m: ^ht.Settle, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	good := true
	if !field_str(s, "phase", fmt.tprintf("%v", m.phase)) { good = false }
	if !field_str(s, "fault", fmt.tprintf("%v", m.fault)) { good = false }
	if !field_int(s, "sends", int(m.sends)) { good = false }
	if !field_bool(s, "head", m.head) { good = false }
	if !field_bool(s, "evidence", m.evidence) { good = false }
	if !field_bool(s, "trailer", m.trailer) { good = false }
	if !field_int(s, "emits", int(m.emits)) { good = false }
	if !field_bool(s, "stopped", m.stopped) { good = false }
	if !field_bool(s, "unknown", m.unknown) { good = false }
	if !field_bool(s, "retryable", m.retryable) { good = false }
	if !field_int(s, "status", int(m.status)) { good = false }
	return good
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		append(&paths, arg)
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: httpturn-replay trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(ht.Settle){
		selector = "op",
		actions  = make(map[string]proc(state: ^ht.Settle, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	model.actions["init"] = step
	for call in CALLS {
		model.actions[call.name] = step
	}
	for path in paths {
		state: ht.Settle
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
