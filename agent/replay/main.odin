package main

// Replay of agent/agent.qnt traces against the production session machine.
//
//   replay [--scenarios] [TRACE.itf.json ...]
//
// Trace mode: every state row is decoded twice, once into an Action (operation
// plus recorded inputs) and once into the expected observables. The Action is run
// on agent.Machine through the same transition procedures run_turn uses
// (machine_start_open, machine_prompt_done, ...). The comparison reads the
// machine's own fields; expected values are never copied into it.
//
// Scenario mode: the six fixed Quint runs are executed end to end through
// agent.run_turn with the scripted driver, and the modeled observables of the
// outcome are compared with the values the Quint run asserts.
//
// Exit codes (trace mode, from quint-odin): 0 pass, 1 mismatch, 2 usage, 3 memory.
// Scenario failures exit 4.

import "core:fmt"
import "core:mem"
import "core:os"
import agent ".."
import q "../../vendor/raven/quint-odin"

// --- typed rows ------------------------------------------------------------------------

Action :: struct {
	op:                                     string,
	a, b, c:                                i64,
	ok, transport, retryable, unknown:      bool,
}

Expected :: struct {
	phase, verdict:                                                                 string,
	acquired, ever_acquired, cancelled, close_failed:                               bool,
	opens, prompts, waits, closes, attempts, attempt_events, total_events:          i64,
	max_attempts, initial, maximum, cur_delay, next_wait:                           i64,
	g_event_retry, g_cancel_prompt, g_success_cancelled, g_no_owner:                bool,
}

// Implementation under test plus ghost tripwires computed from its own behavior.
State :: struct {
	m:                                                                  agent.Machine,
	retries:                                                            u32, // Retry decisions taken so far
	g_event_retry, g_cancel_prompt, g_success_cancelled, g_no_owner:    bool,
}

ROW_FIELDS := [?]string {
	"op", "in_a", "in_b", "in_c", "in_ok", "in_transport", "in_retryable", "in_unknown",
	"phase", "verdict", "acquired", "ever_acquired", "cancelled", "close_failed",
	"opens", "prompts", "waits", "closes", "attempts", "attempt_events", "total_events",
	"max_attempts", "initial", "maximum", "cur_delay", "next_wait",
	"g_event_retry", "g_cancel_prompt", "g_success_cancelled", "g_no_owner",
}

get_string :: proc(row: q.Record, name: string) -> (string, q.Decode_Error) {
	v, e := q.expect_string(q.field_value(row, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return v, nil
}

get_bool :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	v, e := q.expect_bool(q.field_value(row, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return v, nil
}

get_int :: proc(row: q.Record, name: string) -> (i64, q.Decode_Error) {
	v, e := q.expect_int(q.field_value(row, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_FIELDS[:]) or_return
	r.op = get_string(row, "op") or_return
	r.a = get_int(row, "in_a") or_return
	r.b = get_int(row, "in_b") or_return
	r.c = get_int(row, "in_c") or_return
	r.ok = get_bool(row, "in_ok") or_return
	r.transport = get_bool(row, "in_transport") or_return
	r.retryable = get_bool(row, "in_retryable") or_return
	r.unknown = get_bool(row, "in_unknown") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_FIELDS[:]) or_return
	r.phase = get_string(row, "phase") or_return
	r.verdict = get_string(row, "verdict") or_return
	r.acquired = get_bool(row, "acquired") or_return
	r.ever_acquired = get_bool(row, "ever_acquired") or_return
	r.cancelled = get_bool(row, "cancelled") or_return
	r.close_failed = get_bool(row, "close_failed") or_return
	r.opens = get_int(row, "opens") or_return
	r.prompts = get_int(row, "prompts") or_return
	r.waits = get_int(row, "waits") or_return
	r.closes = get_int(row, "closes") or_return
	r.attempts = get_int(row, "attempts") or_return
	r.attempt_events = get_int(row, "attempt_events") or_return
	r.total_events = get_int(row, "total_events") or_return
	r.max_attempts = get_int(row, "max_attempts") or_return
	r.initial = get_int(row, "initial") or_return
	r.maximum = get_int(row, "maximum") or_return
	r.cur_delay = get_int(row, "cur_delay") or_return
	r.next_wait = get_int(row, "next_wait") or_return
	r.g_event_retry = get_bool(row, "g_event_retry") or_return
	r.g_cancel_prompt = get_bool(row, "g_cancel_prompt") or_return
	r.g_success_cancelled = get_bool(row, "g_success_cancelled") or_return
	r.g_no_owner = get_bool(row, "g_no_owner") or_return
	return
}

// --- implementation driver ----------------------------------------------------------------

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.ok || a.transport || a.retryable || a.unknown {
		return false
	}
	if a.a < 0 || a.a > i64(max(u32)) || a.b < 0 || a.c < 0 {
		return false
	}
	s^ = State {
		m = agent.machine_init(agent.Retry_Policy{max_attempts = u32(a.a), initial_delay_ms = u64(a.b), max_delay_ms = u64(a.c)}),
	}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	m := &s.m
	if a.a != 0 || a.b != 0 || a.c != 0 {return false}
	if a.op != "prompt_done" && (a.transport || a.retryable || a.unknown) {return false}
	if a.op != "prompt_done" && a.op != "close_done" && a.ok {return false}
	switch a.op {
	case "cancel":
		if m.phase == .Terminal {
			return false
		}
		agent.machine_cancel(m)
	case "reject":
		agent.machine_reject(m)
	case "start_open":
		agent.machine_start_open(m)
	case "open_ok":
		agent.machine_open_done(m, true)
	case "open_fail":
		agent.machine_open_done(m, false)
	case "start_prompt":
		before_attempts := m.attempts
		before_events := m.attempt_events
		agent.machine_start_prompt(m)
		if m.attempts > before_attempts {
			s.g_event_retry ||= before_attempts > 0 && before_events > 0
			s.g_cancel_prompt ||= m.cancelled
			s.g_no_owner ||= !m.acquired
		}
	case "event":
		agent.machine_event(m)
	case "prompt_done":
		report := agent.Prompt_Report {
			ok              = a.ok,
			kind            = agent.Error_Kind.Transport if a.transport else agent.Error_Kind.Process,
			retryable       = a.retryable,
			unknown_outcome = a.unknown,
		}
		before_events := m.attempt_events
		decision := agent.machine_prompt_done(m, report)
		s.g_success_cancelled ||= decision == .Succeeded && m.cancelled
		s.g_event_retry ||= decision == .Retry && before_events > 0
		if decision == .Retry {
			s.retries += 1
		}
	case "wait_done":
		agent.machine_wait_done(m)
	case "close_done":
		if !agent.machine_start_close(m) {
			return false
		}
		agent.machine_close_done(m, a.ok)
	case "idle":
		if m.phase != .Terminal {
			return false
		}
	case:
		return false
	}
	// An illegal transition counts as a rejected action.
	return m.faults == 0
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.m
	ok := true
	ok = q.check_field(diffs, "phase", e.phase, agent.phase_name(m.phase)) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, agent.verdict_name(m.verdict)) && ok
	ok = q.check_field(diffs, "acquired", e.acquired, m.acquired) && ok
	ok = q.check_field(diffs, "ever_acquired", e.ever_acquired, m.ever_acquired) && ok
	ok = q.check_field(diffs, "cancelled", e.cancelled, m.cancelled) && ok
	ok = q.check_field(diffs, "close_failed", e.close_failed, m.close_failed) && ok
	ok = q.check_field(diffs, "opens", e.opens, i64(m.opens)) && ok
	ok = q.check_field(diffs, "prompts", e.prompts, i64(m.prompts)) && ok
	ok = q.check_field(diffs, "waits", e.waits, i64(m.waits)) && ok
	ok = q.check_field(diffs, "closes", e.closes, i64(m.closes)) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, i64(m.attempts)) && ok
	ok = q.check_field(diffs, "attempt_events", e.attempt_events, i64(m.attempt_events)) && ok
	ok = q.check_field(diffs, "total_events", e.total_events, i64(m.total_events)) && ok
	ok = q.check_field(diffs, "max_attempts", e.max_attempts, i64(m.policy.max_attempts)) && ok
	ok = q.check_field(diffs, "initial", e.initial, i64(m.policy.initial_delay_ms)) && ok
	ok = q.check_field(diffs, "maximum", e.maximum, i64(m.policy.max_delay_ms)) && ok
	ok = q.check_field(diffs, "next_wait", e.next_wait, i64(m.next_wait_ms)) && ok
	ok = q.check_field(diffs, "g_event_retry", e.g_event_retry, s.g_event_retry) && ok
	ok = q.check_field(diffs, "g_cancel_prompt", e.g_cancel_prompt, s.g_cancel_prompt) && ok
	ok = q.check_field(diffs, "g_success_cancelled", e.g_success_cancelled, s.g_success_cancelled) && ok
	ok = q.check_field(diffs, "g_no_owner", e.g_no_owner, s.g_no_owner) && ok
	ok = q.check_field(diffs, "faults", i64(0), i64(m.faults)) && ok
	// cur_delay is the model's schedule cursor. The machine derives each wait from
	// the attempt number, so the actual value is the production schedule evaluated
	// for the next retry: after k retries it is the delay of retry k + 1.
	ok = q.check_field(diffs, "cur_delay", e.cur_delay, i64(agent.retry_delay(m.policy, s.retries + 1))) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

driver :: proc() -> q.Driver(State, Expected, Action) {
	return q.Driver(State, Expected, Action) {
		name = "agent",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

// --- end-to-end scenarios (mirror the asserts of the six Quint runs) --------------------------

Poll :: struct {
	polls, trip_after: int,
}

poll_requested :: proc(ctx: rawptr) -> bool {
	p := (^Poll)(ctx)
	p.polls += 1
	return p.trip_after >= 0 && p.polls > p.trip_after
}

count_emit :: proc(ctx: rawptr, e: agent.Event) -> bool {
	(^int)(ctx)^ += 1
	return true
}

Scenario :: struct {
	name:                                                    string,
	steps:                                                   []agent.Script_Step,
	retry:                                                   agent.Retry_Policy,
	open_error, close_error:                                 agent.Agent_Error,
	trip_after:                                              int,
	// Values asserted by the Quint run of the same name.
	want_kind:                                               agent.Error_Kind,
	opens, prompts, closes, attempts, events:                int,
	elapsed_ms:                                              u64,
	close_failed:                                            bool,
}

TRANSIENT :: agent.Agent_Error {
	kind      = .Transport,
	code      = 503,
	message   = "busy",
	retryable = true,
}

check :: proc(failures: ^int, name, field: string, want, got: $T) {
	if want != got {
		fmt.eprintfln("scenario %s: %s = %v, want %v", name, field, got, want)
		failures^ += 1
	}
}

run_scenario :: proc(sc: Scenario) -> (failures: int) {
	steps := sc.steps
	script := agent.Script {
		steps       = steps,
		open_error  = sc.open_error,
		close_error = sc.close_error,
	}
	cfg := agent.default_config(.Codex)
	cfg.retry = sc.retry
	events := 0
	poll := Poll {
		trip_after = sc.trip_after,
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	out := agent.run_turn(
		agent.scripted_driver(&script),
		cfg,
		agent.Turn_Input{prompt = "hello"},
		agent.Event_Sink{ctx = &events, emit = count_emit},
		agent.Cancel{ctx = &poll, requested = poll_requested},
		a,
	)
	check(&failures, sc.name, "error kind", sc.want_kind, out.err.kind)
	check(&failures, sc.name, "opens", sc.opens, script.opens)
	check(&failures, sc.name, "prompts", sc.prompts, script.prompts)
	check(&failures, sc.name, "closes", sc.closes, script.closes)
	check(&failures, sc.name, "attempts", sc.attempts, int(out.attempts))
	check(&failures, sc.name, "events", sc.events, events)
	check(&failures, sc.name, "virtual elapsed", sc.elapsed_ms, script.elapsed_ms)
	check(&failures, sc.name, "close kind", agent.Error_Kind.CloseTimeout if sc.close_failed else agent.Error_Kind.None, out.close_error.kind)
	check(&failures, sc.name, "result text", "ok" if sc.want_kind == .None else "", out.result.result_text)
	check(&failures, sc.name, "result session", "", out.result.vendor_session_id)
	check(&failures, sc.name, "result stop reason", "", out.result.stop_reason)
	check(&failures, sc.name, "result usage", agent.Usage{}, out.result.usage)
	agent.free_outcome(&out, a)
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("scenario %s: %d leaks, %d bad frees", sc.name, len(track.allocation_map), len(track.bad_free_array))
		failures += 1
	}
	if failures == 0 {
		fmt.printfln("scenario %s ok", sc.name)
	}
	return
}

run_scenarios :: proc() -> int {
	ok_result := agent.Turn_Result{result_text = "ok"}
	default_retry := agent.Retry_Policy{2, 500, 4000}
	failures := 0

	s1 := [?]agent.Script_Step{{kind = .Emit, event = {kind = .TextDelta, text = "x"}}, {kind = .Finish, result = ok_result}}
	failures += run_scenario(Scenario{name = "success_run", steps = s1[:], retry = default_retry, trip_after = -1, want_kind = .None, opens = 1, prompts = 1, closes = 1, attempts = 1, events = 1})

	failures += run_scenario(
		Scenario {
			name = "open_failure_run",
			retry = default_retry,
			open_error = agent.Agent_Error{kind = .Process, message = "spawn"},
			trip_after = -1,
			want_kind = .Process,
			opens = 1,
		},
	)

	s3 := [?]agent.Script_Step{{kind = .Fail, err = TRANSIENT}, {kind = .Fail, err = TRANSIENT}}
	failures += run_scenario(Scenario{name = "retry_exhausted_run", steps = s3[:], retry = default_retry, trip_after = -1, want_kind = .Transport, opens = 1, prompts = 2, closes = 1, attempts = 2, elapsed_ms = 500})

	// Polls: before open, after open, before prompt, after the failed prompt, then inside the wait.
	s4 := [?]agent.Script_Step{{kind = .Fail, err = TRANSIENT}, {kind = .Finish, result = ok_result}}
	failures += run_scenario(Scenario{name = "cancel_wait_run", steps = s4[:], retry = agent.Retry_Policy{3, 500, 4000}, trip_after = 4, want_kind = .Cancelled, opens = 1, prompts = 1, closes = 1, attempts = 1, elapsed_ms = 500})

	s5 := [?]agent.Script_Step{{kind = .Emit, event = {kind = .TextDelta, text = "x"}}, {kind = .Fail, err = TRANSIENT}, {kind = .Finish, result = ok_result}}
	failures += run_scenario(Scenario{name = "partial_failure_run", steps = s5[:], retry = default_retry, trip_after = -1, want_kind = .Transport, opens = 1, prompts = 1, closes = 1, attempts = 1, events = 1})

	s6 := [?]agent.Script_Step{{kind = .Finish, result = ok_result}}
	failures += run_scenario(
		Scenario {
			name = "close_failure_run",
			steps = s6[:],
			retry = default_retry,
			close_error = agent.Agent_Error{kind = .CloseTimeout},
			trip_after = -1,
			want_kind = .None,
			opens = 1,
			prompts = 1,
			closes = 1,
			attempts = 1,
			events = 1, // the close warning
			close_failed = true,
		},
	)
	return failures
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "--scenarios" {
		os.exit(4 if run_scenarios() != 0 else 0)
	}
	os.exit(q.run_cli(driver()))
}
