package main

// Replays ITF traces of codex/driver.qnt against the production transition
// function (codex/machine.odin, the same core_step the driver pump calls).
//
//   codex-replay [--mutate-reaps | --mutate-correlation | --mutate-refused] trace.itf.json...
//
// Each state's action input is only its `op` name (plus the initial early
// bound); the expected observables are read separately and compared field by
// field. The implementation state is never written from expected values.
// --mutate-reaps shifts the expected reap count on decided turns and
// --mutate-correlation shifts the expected pending request ID; each must
// reject every trace it touches (replay self-test).

import "core:fmt"
import "core:os"

import q "../../vendor/raven/quint-odin"
import codex ".."
import "../../agent"

Mutate :: struct {
	reaps, correlation, refused: bool,
}

mutate := Mutate{}

NAMES :: [?]string{
	"init", "spawn", "spawn_fail", "sent_initialize", "sent_initialized", "sent_thread", "open_done",
	"prompt_begin", "write_turn_part", "sent_turn", "sent_interrupt",
	"reply_ok", "reply_invalid", "reply_limits", "reply_err", "reply_dup", "reply_future", "reply_str", "reply_both", "reply_noid",
	"request_tool", "request_known_match", "request_known_other", "request_unknown",
	"note_display", "note_warn", "note_completed", "note_failed", "note_interrupted", "note_badstatus",
	"note_tool", "note_limit", "note_fatal", "note_other", "note_foreign", "note_missing", "note_conflict",
	"drain_display", "drain_completed", "drain_foreign",
	"cancel", "deadline", "fault", "eof", "term", "kill", "overrun", "exit_ok", "exit_bad",
	"close_pipes", "reap", "release", "decide", "close",
}

scope_for :: proc(c: ^codex.Core) -> codex.Scope {
	if c.phase == .Starting {
		return codex.Scope.Candidate
	}
	return codex.Scope.Match
}

note_input :: proc(c: ^codex.Core, kind: codex.Note_Kind) -> codex.Input {
	return codex.Input{scope = scope_for(c), note = kind}
}

reply_input :: proc(shape: codex.Shape, id_kind: codex.Id_Kind, id: i64, valid: bool) -> codex.Input {
	return codex.Input{shape = shape, id_kind = id_kind, id = id, valid = valid}
}

// input_for decodes an op name into the core operation and its input.
input_for :: proc(c: ^codex.Core, name: string) -> (op: codex.Op, in_: codex.Input, ok: bool) {
	pending := i64(c.pending)
	switch name {
	case "reply_ok":             return .Reply, reply_input(.Result, .Int, pending, true), true
	case "reply_invalid":        return .Reply, reply_input(.Result, .Int, pending, false), true
	case "reply_limits":         return .Reply, codex.Input{id_kind = .Int, id = pending, shape = .Result, limits = true}, true
	case "reply_err":            return .Reply, reply_input(.Error, .Int, pending, false), true
	case "reply_dup":            return .Reply, reply_input(.Result, .Int, i64(c.last_accept), true), true
	case "reply_future":         return .Reply, reply_input(.Result, .Int, pending + 1, true), true
	case "reply_str":            return .Reply, reply_input(.Result, .Str, pending, true), true
	case "reply_both":           return .Reply, reply_input(.Both, .Int, pending, true), true
	case "reply_noid":           return .Reply, reply_input(.Result, .None, 0, true), true
	case "request_tool":         return .Request, codex.Input{tool = true}, true
	case "request_known_match":  return .Request, codex.Input{known = true, scope = .Match}, true
	case "request_known_other":  return .Request, codex.Input{known = true, scope = .Foreign}, true
	case "request_unknown":      return .Request, codex.Input{known = false, scope = .Match}, true
	case "note_display":         return .Note, note_input(c, .Display), true
	case "note_warn":            return .Note, note_input(c, .Warn), true
	case "note_completed":       return .Note, note_input(c, .Completed), true
	case "note_failed":          return .Note, note_input(c, .Failed), true
	case "note_interrupted":     return .Note, note_input(c, .Interrupted), true
	case "note_badstatus":       return .Note, note_input(c, .Bad_Status), true
	case "note_tool":            return .Note, note_input(c, .Tool), true
	case "note_limit":           return .Note, note_input(c, .Limit), true
	case "note_fatal":           return .Note, note_input(c, .Fatal), true
	case "note_other":           return .Note, note_input(c, .Other), true
	case "note_foreign":         return .Note, codex.Input{scope = .Foreign, note = .Display}, true
	case "note_missing":         return .Note, codex.Input{scope = .Missing, note = .Display}, true
	case "note_conflict":        return .Note, codex.Input{scope = .Conflict, note = .Display}, true
	case "drain_display":        return .Note, codex.Input{scope = .Match, note = .Display, from_queue = true}, true
	case "drain_completed":      return .Note, codex.Input{scope = .Match, note = .Completed, from_queue = true}, true
	case "drain_foreign":        return .Note, codex.Input{scope = .Foreign, note = .Display, from_queue = true}, true
	case "fault":                return .Fault, codex.Input{reason = .Protocol}, true
	}
	for candidate in codex.Op {
		if codex.op_name(candidate) == name {
			return candidate, codex.Input{}, true
		}
	}
	return .Init, codex.Input{}, false
}

step :: proc(state: ^codex.Core, row: q.Row) -> bool {
	name, named := row["op"].(string)
	if !named {
		fmt.eprintln("state has no op")
		return false
	}
	if name == "init" {
		s, has_s := row["s"].(q.Row)
		bound, bound_ok := q.integer(s["early_max"])
		if !has_s || !bound_ok {
			fmt.eprintln("init state has no early_max")
			return false
		}
		name_mode, have_mode := s["mode"].(string)
		mode: agent.Conversation_Mode
		switch name_mode {
		case "ephemeral": mode = .Ephemeral
		case "create": mode = .Create
		case "resume": mode = .Resume
		case: have_mode = false
		}
		if !have_mode {
			fmt.eprintln("init state has no valid mode")
			return false
		}
		state^ = codex.core_init(int(bound), mode)
		return true
	}
	op, in_, ok := input_for(state, name)
	if !ok {
		fmt.eprintln("unknown op", name)
		return false
	}
	enabled, _ := codex.core_step(state, op, in_)
	return enabled
}

Bool_Field :: struct {
	name:  string,
	value: bool,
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

field_int :: proc(s: q.Row, name: string, actual: int, shift: int = 0) -> bool {
	expected, ok := q.integer(s[name])
	if !ok || int(expected) + shift != actual {
		fmt.eprintln("mismatch", name, "expected", int(expected) + shift, "actual", actual)
		return false
	}
	return true
}

matches :: proc(c: ^codex.Core, row: q.Row) -> bool {
	s, ok := row["s"].(q.Row)
	if !ok {
		fmt.eprintln("state has no s record")
		return false
	}
	reap_shift, pending_shift := 0, 0
	if mutate.reaps && c.done {
		reap_shift = 1
	}
	if mutate.correlation {
		pending_shift = 1
	}
	good := true
	if !field_str(s, "mode", codex.mode_name(c.mode)) { good = false }
	if !field_str(s, "phase", codex.phase_name(c.phase)) { good = false }
	if !field_str(s, "terminal", codex.terminal_name(c.terminal)) { good = false }
	if !field_str(s, "verdict", codex.verdict_name(c.verdict)) { good = false }
	ints := [?]struct {
		name:   string,
		value:  int,
		shift:  int,
	}{
		{"pending", int(c.pending), pending_shift}, {"last_accept", int(c.last_accept), 0},
		{"early", c.early, 0}, {"early_pending", c.early_pending, 0}, {"early_max", c.early_max, 0},
		{"events", c.events, 0}, {"events_at_seal", c.events_at_seal, 0}, {"denials", c.denials, 0},
		{"interrupts", c.interrupts, 0}, {"spawns", c.spawns, 0}, {"reaps", c.reaps, reap_shift},
		{"releases", c.releases, 0}, {"closes", c.closes, 0},
	}
	for f in ints {
		if !field_int(s, f.name, f.value, f.shift) { good = false }
	}
	flags := [?]Bool_Field{
		{"refused", c.refused && !mutate.refused}, {"limited", c.limited},
		{"initialized", c.initialized}, {"thread_bound", c.thread_bound}, {"turn_bound", c.turn_bound},
		{"handle_out", c.handle_out}, {"prompted", c.prompted}, {"sent", c.sent}, {"acked", c.acked},
		{"rejected", c.rejected}, {"sealed", c.sealed}, {"cancelled", c.cancelled}, {"failed", c.failed},
		{"tool_seen", c.tool_seen}, {"interrupt_sent", c.interrupt_sent}, {"interrupt_acked", c.interrupt_acked},
		{"done", c.done}, {"unknown", c.unknown}, {"retryable", c.retryable}, {"granted", c.granted},
		{"closed", c.closed}, {"stdin_open", c.stdin_open}, {"out_open", c.out_open}, {"exited", c.exited},
		{"clean", c.clean}, {"termed", c.termed}, {"group_killed", c.group_killed}, {"overrun", c.overrun},
		{"unconsumed", c.unconsumed},
	}
	for f in flags {
		if !field_bool(s, f.name, f.value) { good = false }
	}
	return good && codex.core_safe(c)
}

main :: proc() {
	paths := make([dynamic]string)
	defer delete(paths)
	for arg in os.args[1:] {
		switch arg {
		case "--mutate-reaps":
			mutate.reaps = true
		case "--mutate-correlation":
			mutate.correlation = true
		case "--mutate-refused":
			mutate.refused = true
		case:
			append(&paths, arg)
		}
	}
	if len(paths) == 0 {
		fmt.eprintln("usage: codex-replay [--mutate-reaps | --mutate-correlation | --mutate-refused] trace.itf.json...")
		os.exit(2)
	}
	model := q.Model(codex.Core){
		selector = "op",
		actions  = make(map[string]proc(state: ^codex.Core, row: q.Row) -> bool),
		matches  = matches,
	}
	defer delete(model.actions)
	for name in NAMES {
		model.actions[name] = step
	}
	for path in paths {
		state: codex.Core
		if !q.replay(model, &state, path) {
			fmt.eprintln("FAIL", path)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(paths), "traces")
}
