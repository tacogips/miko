package agent

// Provider-independent turn execution. See design.md for the contract.

import "core:mem"
import "core:time"

Channel :: enum u8 {
	None,
	Text,
	Think,
}

@(private = "file")
Queued :: struct {
	kind:  Event_Kind,
	text:  string, // owned by the turn allocator
	usage: Usage,
}

@(private = "file")
Turn :: struct {
	driver:                  Driver,
	config:                  Session_Config, // retry clamped
	input:                   Turn_Input,
	host:                    Event_Sink,
	host_cancel:             Cancel,
	a:                       mem.Allocator,
	arena:                   mem.Dynamic_Arena,
	scratch:                 mem.Allocator,
	secrets:                 Secrets,
	machine:                 Machine,
	handle:                  rawptr,
	cancelled, oom:          bool,
	text_guard, think_guard: Guard,
	answer, out:             Buf,
	queue:                   [dynamic]Queued,
	last_usage:              Usage,
	have_usage:              bool,
	primary:                 Agent_Error, // borrowed until the outcome is built
	close_err:               Agent_Error, // borrowed until the outcome is built
	final:                   Turn_Result, // owned by `a` until moved into the outcome
	have_final:              bool,
}

// --- helpers -----------------------------------------------------------------------

is_blank :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '\v' && c != '\f' {
			return false
		}
	}
	return true
}

@(private = "file")
wipe_string :: proc(s: string) {
	if len(s) == 0 {
		return
	}
	p := ([^]u8)(raw_data(s))
	wipe_bytes(p[:len(s)])
}

@(private = "file")
release_owned :: proc(s: string, a: mem.Allocator) {
	if len(s) > 0 {
		wipe_string(s)
		delete(s, a)
	}
}

channel_of :: proc(k: Event_Kind) -> Channel {
	switch k {
	case .TextDelta, .ResponseSnapshot:
		return .Text
	case .ThinkingDelta:
		return .Think
	case .Warning, .Usage, .PermissionDenied:
		return .None
	}
	return .None
}

// --- cancellation ------------------------------------------------------------------

@(private = "file")
turn_poll :: proc(t: ^Turn) -> bool {
	if t.cancelled {
		return true
	}
	if t.host_cancel.requested != nil && t.host_cancel.requested(t.host_cancel.ctx) {
		t.cancelled = true
	}
	return t.cancelled
}

@(private = "file")
core_cancel_requested :: proc(ctx: rawptr) -> bool {
	return turn_poll((^Turn)(ctx))
}

@(private = "file")
turn_cancel :: proc(t: ^Turn) -> Cancel {
	return Cancel{ctx = t, requested = core_cancel_requested}
}

@(private = "file")
turn_sync_cancel :: proc(t: ^Turn) {
	if turn_poll(t) {
		machine_cancel(&t.machine)
	}
}

// --- stream ------------------------------------------------------------------------

// Delivers to the host. A false return latches cancellation.
@(private = "file")
host_emit :: proc(t: ^Turn, kind: Event_Kind, text: string, usage: Usage) -> bool {
	if t.cancelled || t.oom {
		return false
	}
	if t.host.emit == nil {
		return true
	}
	if !t.host.emit(t.host.ctx, Event{kind = kind, text = text, usage = usage}) {
		t.cancelled = true
		return false
	}
	return true
}

@(private = "file")
turn_blocker :: proc(t: ^Turn) -> Channel {
	if guard_holding(&t.text_guard) {
		return .Text
	}
	if guard_holding(&t.think_guard) {
		return .Think
	}
	return .None
}

@(private = "file")
turn_fail_oom :: proc(t: ^Turn) -> bool {
	t.oom = true
	return false
}

// Applies secret protection and delivers one event now.
@(private = "file")
turn_process :: proc(t: ^Turn, kind: Event_Kind, text: string, usage: Usage) -> bool {
	switch kind {
	case .TextDelta:
		if !buf_append(&t.answer, text) {
			return turn_fail_oom(t)
		}
		buf_clear(&t.out)
		if !guard_push(&t.text_guard, &t.secrets, text, &t.out) {
			return turn_fail_oom(t)
		}
		if t.out.n > 0 {
			return host_emit(t, .TextDelta, buf_string(&t.out), {})
		}
	case .ResponseSnapshot:
		buf_clear(&t.answer)
		if !buf_append(&t.answer, text) {
			return turn_fail_oom(t)
		}
		buf_clear(&t.out)
		if !guard_replace(&t.text_guard, &t.secrets, text, &t.out) {
			return turn_fail_oom(t)
		}
		return host_emit(t, .ResponseSnapshot, buf_string(&t.out), {})
	case .ThinkingDelta:
		buf_clear(&t.out)
		if !guard_push(&t.think_guard, &t.secrets, text, &t.out) {
			return turn_fail_oom(t)
		}
		if t.out.n > 0 {
			return host_emit(t, .ThinkingDelta, buf_string(&t.out), {})
		}
	case .Warning, .PermissionDenied:
		buf_clear(&t.out)
		if !scrub_into(&t.secrets, text, &t.out) {
			return turn_fail_oom(t)
		}
		return host_emit(t, kind, buf_string(&t.out), {})
	case .Usage:
		t.last_usage = usage
		t.have_usage = true
		return host_emit(t, .Usage, "", usage)
	}
	return true
}

// Releases queued events whose channel is no longer blocked, in arrival order.
@(private = "file")
turn_drain :: proc(t: ^Turn) -> bool {
	for len(t.queue) > 0 {
		blk := turn_blocker(t)
		q := t.queue[0]
		if blk != .None && channel_of(q.kind) != blk {
			break
		}
		ordered_remove(&t.queue, 0)
		ok := turn_process(t, q.kind, q.text, q.usage)
		release_owned(q.text, t.a)
		if !ok {
			return false
		}
	}
	return true
}

// Accepts one driver event. Events of another channel wait behind a held tail so
// the host observes the driver's order.
@(private = "file")
turn_accept :: proc(t: ^Turn, kind: Event_Kind, text: string, usage: Usage) -> bool {
	blk := turn_blocker(t)
	if blk != .None && channel_of(kind) != blk {
		copied, ok := dup_string(text, t.a)
		if !ok {
			return turn_fail_oom(t)
		}
		_, err := append(&t.queue, Queued{kind = kind, text = copied, usage = usage})
		if err != nil {
			release_owned(copied, t.a)
			return turn_fail_oom(t)
		}
		return true
	}
	if !turn_process(t, kind, text, usage) {
		return false
	}
	return turn_drain(t)
}

// The sink handed to drivers.
@(private = "file")
core_emit :: proc(ctx: rawptr, event: Event) -> bool {
	t := (^Turn)(ctx)
	if t.cancelled || t.oom || t.machine.phase != .Prompting {
		return false
	}
	if turn_poll(t) {
		return false
	}
	machine_event(&t.machine)
	if !turn_accept(t, event.kind, event.text, event.usage) {
		return false
	}
	return !t.cancelled && !t.oom
}

@(private = "file")
turn_sink :: proc(t: ^Turn) -> Event_Sink {
	return Event_Sink{ctx = t, emit = core_emit}
}

// Success path: emit protected residual text and any queued events.
@(private = "file")
turn_flush :: proc(t: ^Turn) -> bool {
	for guard_holding(&t.text_guard) || guard_holding(&t.think_guard) || len(t.queue) > 0 {
		blk := turn_blocker(t)
		if blk == .None {
			if !turn_drain(t) {
				return false
			}
			continue
		}
		g := &t.text_guard if blk == .Text else &t.think_guard
		buf_clear(&t.out)
		if !guard_flush(g, &t.secrets, &t.out) {
			return turn_fail_oom(t)
		}
		if t.out.n > 0 {
			kind := Event_Kind.TextDelta if blk == .Text else Event_Kind.ThinkingDelta
			if !host_emit(t, kind, buf_string(&t.out), {}) {
				return false
			}
		}
		if !turn_drain(t) {
			return false
		}
	}
	return true
}

// Failure path: unresolved tails are discarded; queued events still reach the host.
@(private = "file")
turn_abandon :: proc(t: ^Turn) {
	for {
		guard_discard(&t.text_guard)
		guard_discard(&t.think_guard)
		if len(t.queue) == 0 || t.cancelled || t.oom {
			break
		}
		if !turn_drain(t) {
			break
		}
	}
	for q in t.queue {
		release_owned(q.text, t.a)
	}
	clear(&t.queue)
}

// --- validation --------------------------------------------------------------------

@(private = "file")
env_valid :: proc(entries: []Env_Entry) -> bool {
	for e, i in entries {
		if len(e.name) == 0 {
			return false
		}
		for j in 0 ..< i {
			if entries[j].name == e.name {
				return false
			}
		}
	}
	return true
}

// Fixed messages only: nothing from the request is echoed into diagnostics.
validate_request :: proc(d: Driver, config: Session_Config, input: Turn_Input) -> Agent_Error {
	if config.protocol_version != AGENT_PROTOCOL_VERSION {
		return {kind = .UnsupportedProtocolVersion, message = "unsupported protocol version"}
	}
	if !vendor_valid(config.vendor) {
		return {kind = .InvalidParams, message = "unknown vendor"}
	}
	if config.tool_policy != .NoTools {
		return {kind = .UnsupportedCapability, message = "tools are not available to this session"}
	}
	if config.permissions != .None {
		return {kind = .UnsupportedCapability, message = "permission negotiation is not available"}
	}
	if config.web_search {
		return {kind = .UnsupportedCapability, message = "web search is not available to this session"}
	}
	if config.effort > .Max || input.effort_override > .Max {
		return {kind = .InvalidParams, message = "unknown effort level"}
	}
	if !env_valid(config.env) || !env_valid(config.extra_env) {
		return {kind = .InvalidParams, message = "environment entries need unique non-empty names"}
	}
	if is_blank(input.prompt) && len(input.images) == 0 {
		return {kind = .InvalidParams, message = "turn needs a prompt or an image"}
	}
	for img in input.images {
		if len(img.mime_type) == 0 || (len(img.data_base64) == 0 && len(img.local_path) == 0) {
			return {kind = .InvalidParams, message = "image needs a MIME type and data or a path"}
		}
	}
	if d.open == nil || d.prompt == nil || d.close == nil {
		return {kind = .InvalidParams, message = "driver needs open, prompt and close"}
	}
	return {}
}

// --- waiting -----------------------------------------------------------------------

LOCAL_WAIT_SLICE_MS :: u64(10)

// Cancellable sleep in short slices. True when the full delay elapsed.
@(private = "file")
turn_local_wait :: proc(t: ^Turn, ms: u64) -> bool {
	remaining := ms
	for remaining > 0 {
		if turn_poll(t) {
			return false
		}
		slice := min(remaining, LOCAL_WAIT_SLICE_MS)
		time.sleep(time.Duration(slice) * time.Millisecond)
		remaining -= slice
	}
	return !turn_poll(t)
}

// --- completion ----------------------------------------------------------------------

@(private = "file")
turn_free_final :: proc(t: ^Turn) {
	if t.have_final {
		free_string(t.final.result_text, t.a)
		free_string(t.final.vendor_session_id, t.a)
		free_string(t.final.stop_reason, t.a)
		t.final = {}
		t.have_final = false
	}
}

// Chooses and scrubs the final result, then flushes protected residual text.
@(private = "file")
turn_complete :: proc(t: ^Turn, result: Turn_Result) -> (ok: bool, err: Agent_Error) {
	raw := result.result_text
	if is_blank(raw) {
		raw = buf_string(&t.answer)
	}
	if is_blank(raw) {
		return false, Agent_Error{kind = .EmptyResponse, message = "agent returned an empty response"}
	}
	text, ok1 := scrub_string(&t.secrets, raw, t.a)
	stop, ok2 := scrub_string(&t.secrets, result.stop_reason, t.a)
	sid, ok3 := dup_string(result.vendor_session_id, t.a)
	if !(ok1 && ok2 && ok3) {
		free_string(text, t.a)
		free_string(stop, t.a)
		free_string(sid, t.a)
		t.oom = true
		return false, Agent_Error{kind = .OutOfMemory}
	}
	// Flush first: queued usage events are only recorded once they are processed.
	if !turn_flush(t) && t.oom {
		free_string(text, t.a)
		free_string(stop, t.a)
		free_string(sid, t.a)
		return false, Agent_Error{kind = .OutOfMemory}
	}
	// A false sink during the flush is a cancellation; the machine decides.
	usage := result.usage
	if usage.present == {} && t.have_usage {
		usage = t.last_usage
	}
	turn_free_final(t)
	t.final = Turn_Result {
		result_text       = text,
		vendor_session_id = sid,
		stop_reason       = stop,
		usage             = usage,
	}
	t.have_final = true
	return true, {}
}

// --- driving -------------------------------------------------------------------------

@(private = "file")
turn_close_warning :: proc(t: ^Turn, e: Agent_Error) {
	if t.cancelled || t.oom || turn_poll(t) {
		return
	}
	msg := e.message if len(e.message) > 0 else "session close failed"
	buf_clear(&t.out)
	if !scrub_into(&t.secrets, msg, &t.out) {
		return
	}
	host_emit(t, .Warning, buf_string(&t.out), {})
}

@(private = "file")
turn_drive :: proc(t: ^Turn) {
	m := &t.machine
	d := t.driver

	if t.oom {
		machine_reject(m)
		t.primary = Agent_Error{kind = .OutOfMemory}
		return
	}
	if turn_poll(t) {
		machine_cancel(m)
		machine_start_open(m)
		return
	}
	if verr := validate_request(d, t.config, t.input); verr.kind != .None {
		machine_reject(m)
		t.primary = verr
		return
	}
	if !machine_start_open(m) {
		return
	}

	handle, oerr := d.open(d.ctx, t.config, turn_cancel(t), t.scratch)
	open_ok := oerr.kind == .None
	if open_ok && handle == nil {
		open_ok = false
		oerr = Agent_Error {
			kind    = .Protocol,
			message = "driver open returned no handle",
		}
	}
	turn_sync_cancel(t)
	machine_open_done(m, open_ok)
	if !open_ok {
		t.primary = oerr
		return
	}
	t.handle = handle

	attempts: for {
		turn_sync_cancel(t)
		if !machine_start_prompt(m) {
			break attempts
		}
		result, perr := d.prompt(t.handle, t.input, m.attempts, turn_sink(t), turn_cancel(t), t.scratch)

		report: Prompt_Report
		if t.oom {
			report.fatal = true
			t.primary = Agent_Error{kind = .OutOfMemory}
		} else if perr.kind != .None {
			report = Prompt_Report {
				kind            = perr.kind,
				retryable       = perr.retryable,
				unknown_outcome = perr.unknown_outcome,
			}
			t.primary = perr
		} else {
			ok, cerr := turn_complete(t, result)
			if ok {
				report.ok = true
			} else {
				report.kind = cerr.kind
				report.fatal = t.oom
				t.primary = cerr
			}
		}
		turn_sync_cancel(t)

		switch machine_prompt_done(m, report) {
		case .Retry:
			delay := m.next_wait_ms
			if delay > 0 {
				done: bool
				if d.wait != nil {
					done = d.wait(d.ctx, delay, turn_cancel(t))
				} else {
					done = turn_local_wait(t, delay)
				}
				if !done {
					t.cancelled = true
				}
			}
			turn_sync_cancel(t)
			machine_wait_done(m)
			if m.phase != .Ready {
				break attempts
			}
		case .Succeeded:
			break attempts
		case .Failed, .Cancelled, .Rejected:
			turn_abandon(t)
			break attempts
		}
	}

	if machine_start_close(m) {
		cerr := d.close(t.handle, t.scratch)
		t.handle = nil
		machine_close_done(m, cerr.kind == .None)
		t.close_err = cerr
		if cerr.kind != .None {
			turn_close_warning(t, cerr)
		}
	}
}

@(private = "file")
turn_outcome :: proc(t: ^Turn) -> Outcome {
	m := &t.machine
	out := Outcome {
		attempts = m.attempts,
	}
	switch m.verdict {
	case .Success:
		out.result = t.final
		t.final = {}
		t.have_final = false
	case .Cancelled:
		out.err = Agent_Error {
			kind = .Cancelled,
			unknown_outcome = t.primary.unknown_outcome,
		}
	case .Failure, .Pending:
		e := t.primary
		if e.kind == .None {
			e = Agent_Error {
				kind    = .Internal,
				message = "turn ended without a result",
			}
		}
		out.err = sanitize_error(&t.secrets, e, t.a)
	}
	if t.close_err.kind != .None {
		out.close_error = sanitize_error(&t.secrets, t.close_err, t.a)
	}
	return out
}

@(private = "file")
turn_teardown :: proc(t: ^Turn) {
	turn_free_final(t)
	for q in t.queue {
		release_owned(q.text, t.a)
	}
	delete(t.queue)
	guard_release(&t.text_guard)
	guard_release(&t.think_guard)
	buf_release(&t.answer)
	buf_release(&t.out)
	secrets_release(&t.secrets)
	mem.dynamic_arena_destroy(&t.arena)
}

// Runs one turn: open, bounded prompt attempts, close. Exactly one Outcome is
// returned after cleanup. The caller releases it with free_outcome(a).
run_turn :: proc(
	driver: Driver,
	config: Session_Config,
	input: Turn_Input,
	sink: Event_Sink,
	cancel: Cancel,
	a: mem.Allocator,
) -> Outcome {
	t: Turn
	t.driver = driver
	t.config = config
	t.config.retry = clamp_retry(config.retry)
	t.input = input
	t.host = sink
	t.host_cancel = cancel
	t.a = a
	mem.dynamic_arena_init(&t.arena, a, a)
	t.scratch = mem.dynamic_arena_allocator(&t.arena)
	t.machine = machine_init(config.retry)
	guard_init(&t.text_guard, a)
	guard_init(&t.think_guard, a)
	buf_init(&t.answer, a)
	buf_init(&t.out, a)
	t.queue = make([dynamic]Queued, 0, 0, a)

	secrets, secrets_ok := secrets_collect(config, a)
	if secrets_ok {
		t.secrets = secrets
	} else {
		t.oom = true
	}
	t.secrets.a = a

	turn_drive(&t)
	out := turn_outcome(&t)
	turn_teardown(&t)
	return out
}

free_outcome :: proc(outcome: ^Outcome, a: mem.Allocator) {
	free_string(outcome.result.result_text, a)
	free_string(outcome.result.vendor_session_id, a)
	free_string(outcome.result.stop_reason, a)
	free_string(outcome.err.message, a)
	free_string(outcome.close_error.message, a)
	outcome^ = {}
}
