package main

// Replays ITF traces of process/stop.qnt against the production shutdown
// machine (process/stop.odin, the same stop_step child.shutdown calls).
//
//   .raven/process-replay [--mutate-signals] trace.itf.json...
//
// Each state's action input is only its `op` name; the expected observables
// are read separately and compared field by field. The implementation state is
// never written from expected values. --mutate-signals shifts the expected
// signal count by one once any signal was sent and must reject each named
// trace that sent one (replay self-test).

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import process ".."

Mutate :: struct {
	signals: bool,
}

mutate := Mutate{}

Bool_Field :: struct {
	name:  string,
	value: bool,
}

step :: proc(state: ^process.Stop, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	op, ok := process.stop_op_parse(name)
	if !ok {
		fmt.eprintln("unknown op", name)
		return false
	}
	return process.stop_step(state, op)
}

field_bool :: proc(s: q.Row, name: string, actual: bool) -> bool {
	expected, ok := s[name].(bool)
	if !ok || expected != actual {
		fmt.eprintln("mismatch", name, "expected", s[name], "actual", actual)
		return false
	}
	return true
}

matches :: proc(st: ^process.Stop, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	good := true
	shift := 0
	if mutate.signals && st.signals > 0 { shift = 1 }
	expected, int_ok := q.integer(s["signals"])
	if !int_ok || int(expected) + shift != st.signals {
		fmt.eprintln("mismatch signals expected", int(expected) + shift, "actual", st.signals)
		good = false
	}
	flags := [?]Bool_Field{
		{"exited", st.exited}, {"lost", st.lost}, {"termed", st.termed},
		{"escalated", st.escalated}, {"overrun", st.overrun},
		{"pipes_closed", st.pipes_closed}, {"residual", st.residual},
		{"released", st.released}, {"reaped", st.reaped}, {"reap_failed", st.reap_failed},
	}
	for f in flags {
		if !field_bool(s, f.name, f.value) { good = false }
	}
	return good && process.stop_safe(st)
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		if arg == "--mutate-signals" {
			mutate.signals = true
		} else {
			append(&paths, arg)
		}
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: process-replay [--mutate-signals] trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(process.Stop){
		selector = "op",
		actions  = make(map[string]proc(state: ^process.Stop, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	for op in process.Stop_Op {
		model.actions[process.stop_op_name(op)] = step
	}
	for path in paths {
		state: process.Stop
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
