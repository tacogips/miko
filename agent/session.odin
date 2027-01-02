package agent

// Provider-independent turn execution. See design.md for the contract.

import "core:mem"
import "core:time"

// Stream channels. Each has its own secret guard fed in arrival order.
@(private = "file")
Chan :: enum u8 {
	Text,
	Think,
}

// Delivery queue entry. The queue is the single ordered output of a turn:
//   Anchor   marks where a stream event arrived; it emits nothing.
//   Fragment already-scrubbed text released from a guard; always deliverable.
//   Event    a warning, denial or usage record, scrubbed at arrival.
// `mark` holds, per channel, the raw bytes fed before the entry arrived. An Anchor
// or Event is deliverable once every guard has released at least that many raw
// bytes, so nothing overtakes text that arrived earlier and is still held.
@(private = "file")
Slot_Role :: enum u8 {
	Anchor,
	Fragment,
	Event,
}

@(private = "file")
Slot :: struct {
	role:  Slot_Role,
	kind:  Event_Kind,
	text:  string, // owned by the turn allocator
	usage: Usage,
	mark:  [Chan]int,
}

@(private = "file")
Turn :: struct {
	driver:         Driver,
	config:         Session_Config, // retry clamped
	input:          Turn_Input,
	host:           Event_Sink,
	host_cancel:    Cancel,
	a:              mem.Allocator,
	arena:          mem.Dynamic_Arena,
	scratch:        mem.Allocator,
	secrets:        Secrets,
	machine:        Machine,
	handle:         rawptr,
	cancelled, oom: bool,
	guards:         [Chan]Guard,
	answer, out:    Buf,
	queue:          [dynamic]Slot,
	last_usage:     Usage,
	have_usage:     bool,
	primary:        Agent_Error, // borrowed until the outcome is built
	close_err:      Agent_Error, // borrowed until the outcome is built
	final:          Turn_Result, // owned by `a` until moved into the outcome
	have_final:     bool,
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
	// Poll before every emission: once the token has tripped, nothing more reaches
	// the sink, including queued events released together by one driver event.
	if turn_poll(t) {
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
turn_fail_oom :: proc(t: ^Turn) -> bool {
	t.oom = true
	return false
}

// Raw bytes fed to each guard so far: the position of "now" in every channel.
@(private = "file")
turn_marks :: proc(t: ^Turn) -> (m: [Chan]int) {
	for c in Chan {
		m[c] = t.guards[c].fed
	}
	return
}

// True when every guard has released all bytes before `mark`.
@(private = "file")
turn_ready :: proc(t: ^Turn, mark: [Chan]int) -> bool {
	for c in Chan {
		if t.guards[c].base < mark[c] {
			return false
		}
	}
	return true
}

@(private = "file")
turn_insert :: proc(t: ^Turn, at: int, s: Slot) -> bool {
	if at >= len(t.queue) {
		_, err := append(&t.queue, s)
		return err == nil
	}
	_, err := inject_at(&t.queue, at, s)
	return err == nil
}

// Delivers released text now when nothing is queued, otherwise queues a copy at `at`.
@(private = "file")
turn_put_fragment :: proc(t: ^Turn, at: int, kind: Event_Kind, text: string) -> bool {
	if len(t.queue) == 0 {
		return host_emit(t, kind, text, {})
	}
	copied, ok := dup_string(text, t.a)
	if !ok {
		return turn_fail_oom(t)
	}
	if !turn_insert(t, at, Slot{role = .Fragment, kind = kind, text = copied}) {
		release_owned(copied, t.a)
		return turn_fail_oom(t)
	}
	return true
}

// Scrubs and places the first `h` pending bytes of channel `c`, which the caller then
// commits. Each byte lands before the first queued entry that arrived after it, so
// delivery follows arrival order across channels. A cut never separates a secret: a
// secret spanning an interleaved entry is replaced by one marker placed before that
// entry. The first fragment carries `first` (and is emitted even when empty when
// `force_first`, as a snapshot must); later fragments are deltas.
@(private = "file")
turn_release :: proc(t: ^Turn, c: Chan, h: int, first: Event_Kind, force_first: bool) -> bool {
	g := &t.guards[c]
	data := buf_string(&g.pending)[:h]
	delta := Event_Kind.TextDelta if c == .Text else Event_Kind.ThinkingDelta
	kind := first
	first_due := force_first
	pos := 0
	for pos < h || first_due {
		at := len(t.queue)
		end := h
		for s, i in t.queue {
			if s.role != .Fragment && s.mark[c] > g.base + pos {
				at = i
				end = min(h, s.mark[c] - g.base)
				break
			}
		}
		if end < h {
			end = straddle_end(&t.secrets, data, end)
		}
		end = max(end, pos)
		buf_clear(&t.out)
		if !scrub_into(&t.secrets, data[pos:end], &t.out) {
			return turn_fail_oom(t)
		}
		if t.out.n > 0 || first_due {
			if !turn_put_fragment(t, at, kind, buf_string(&t.out)) {
				return false
			}
		}
		first_due = false
		kind = delta
		pos = end
	}
	return true
}

// Delivers the deliverable prefix of the queue in order.
@(private = "file")
turn_pump :: proc(t: ^Turn) -> bool {
	done := 0
	ok := true
	for done < len(t.queue) {
		s := t.queue[done]
		if s.role != .Fragment && !turn_ready(t, s.mark) {
			break
		}
		done += 1
		switch s.role {
		case .Anchor:
		case .Fragment:
			ok = host_emit(t, s.kind, s.text, {})
		case .Event:
			ok = host_emit(t, s.kind, s.text, s.usage)
		}
		release_owned(s.text, t.a)
		if !ok {
			break
		}
	}
	if done > 0 {
		remove_range(&t.queue, 0, done)
	}
	return ok
}

// Queues or delivers an event that is not part of a text stream.
@(private = "file")
turn_accept_event :: proc(t: ^Turn, kind: Event_Kind, text: string, usage: Usage) -> bool {
	mark := turn_marks(t)
	if len(t.queue) == 0 && turn_ready(t, mark) {
		return host_emit(t, kind, text, usage)
	}
	copied, ok := dup_string(text, t.a)
	if !ok {
		return turn_fail_oom(t)
	}
	if !turn_insert(t, len(t.queue), Slot{role = .Event, kind = kind, text = copied, usage = usage, mark = mark}) {
		release_owned(copied, t.a)
		return turn_fail_oom(t)
	}
	return true
}

// Feeds the channel guard immediately, in arrival order, so a secret split across
// any interleaved events is still found. Only delivery waits.
@(private = "file")
turn_accept_stream :: proc(t: ^Turn, kind: Event_Kind, text: string) -> bool {
	c := Chan.Think if kind == .ThinkingDelta else Chan.Text
	g := &t.guards[c]
	// The answer is exact on arrival, whatever is still held back for delivery.
	if kind == .TextDelta {
		if !buf_append(&t.answer, text) {
			return turn_fail_oom(t)
		}
	} else if kind == .ResponseSnapshot {
		buf_clear(&t.answer)
		if !buf_append(&t.answer, text) {
			return turn_fail_oom(t)
		}
		guard_discard(g) // the replaced tail is never delivered
	}
	mark := turn_marks(t)
	if len(t.queue) > 0 || !turn_ready(t, mark) {
		if !turn_insert(t, len(t.queue), Slot{role = .Anchor, mark = mark}) {
			return turn_fail_oom(t)
		}
	}
	if !guard_feed(g, text) {
		return turn_fail_oom(t)
	}
	h := guard_safe_len(g, &t.secrets)
	ok := turn_release(t, c, h, kind, kind == .ResponseSnapshot)
	guard_commit(g, h)
	return ok && turn_pump(t)
}

// Accepts one driver event.
@(private = "file")
turn_accept :: proc(t: ^Turn, kind: Event_Kind, text: string, usage: Usage) -> bool {
	switch kind {
	case .TextDelta, .ResponseSnapshot, .ThinkingDelta:
		return turn_accept_stream(t, kind, text)
	case .Warning, .PermissionDenied:
		buf_clear(&t.out)
		if !scrub_into(&t.secrets, text, &t.out) {
			return turn_fail_oom(t)
		}
		return turn_accept_event(t, kind, buf_string(&t.out), {})
	case .Usage:
		t.last_usage = usage
		t.have_usage = true
		return turn_accept_event(t, .Usage, "", usage)
	}
	return true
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
turn_protect :: proc(ctx: rawptr, value: string) -> bool {
 t := (^Turn)(ctx)
 owned, ok := dup_string(value, t.a)
 if !ok { t.oom = true; return false }
 values, err := make([]string, len(t.secrets.values) + 1, t.a)
 if err != nil { free_string(owned, t.a); t.oom = true; return false }
 copy(values, t.secrets.values)
 values[len(values)-1] = owned
 for i in 1..<len(values) {
  v := values[i]; j := i
  for j > 0 && len(values[j-1]) < len(v) { values[j] = values[j-1]; j -= 1 }
  values[j] = v
 }
 if t.secrets.values != nil { delete(t.secrets.values, t.a) }
 t.secrets.values = values
 t.secrets.owned = owned
 return true
}

@(private = "file")
turn_sink :: proc(t: ^Turn) -> Event_Sink {
	return Event_Sink{ctx = t, emit = core_emit, protect = turn_protect}
}

// Success path: emit protected residual text and any queued events.
@(private = "file")
turn_flush :: proc(t: ^Turn) -> bool {
	for c in Chan {
		g := &t.guards[c]
		n := g.pending.n
		if n == 0 {
			continue
		}
		delta := Event_Kind.TextDelta if c == .Text else Event_Kind.ThinkingDelta
		ok := turn_release(t, c, n, delta, false)
		guard_commit(g, n)
		if !ok {
			return false
		}
	}
	return turn_pump(t)
}

// Failure path: unresolved tails are discarded; text already released and queued
// events still reach the host, in order, unless cancellation was requested.
@(private = "file")
turn_abandon :: proc(t: ^Turn) {
	for c in Chan {
		guard_discard(&t.guards[c])
	}
	if !t.cancelled && !t.oom {
		turn_pump(t)
	}
	for s in t.queue {
		release_owned(s.text, t.a)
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
	if config.access > .DangerFullAccess {
		return {kind = .InvalidParams, message = "unknown access level"}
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
	if d.open == nil || d.prompt == nil || d.close == nil {
		return {kind = .InvalidParams, message = "driver needs open, prompt and close"}
	}
	if len(input.images) != 0 && d.images != nil {
		support := image_support(d, config)
		if support.answer == .No {
			return {kind = .UnsupportedCapability, message = support.reason}
		}
		if e := check_images(input.images, support.limits, config.working_dir); e.kind != .None {
			return e
		}
		if d.image_request_check != nil {
			return d.image_request_check(d.ctx, config, input)
		}
	}
	if d.images == nil {
		for img in input.images {
			if is_blank(img.mime_type) || (is_blank(img.data_base64) && is_blank(img.local_path)) {
				return {kind = .InvalidParams, message = "image needs a MIME type and data or a path"}
			}
		}
	}
	return {}
}

// --- waiting -----------------------------------------------------------------------

@(private = "file")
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
	if is_blank(raw) && !result.allow_empty_text {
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
	// The answer and usage are recorded on arrival, so the flush only delivers held
	// tails and queued events. A cancellation seen here is latched by the caller.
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
		allow_empty_text  = result.allow_empty_text,
		tools             = result.tools,
		unproven          = result.unproven,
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
		// Poll before committing completion: a token tripped since the last event
		// must stop the held tail and queued events from reaching the sink.
		turn_sync_cancel(t)

		report: Prompt_Report
		if t.oom {
			report.fatal = true
			t.primary = Agent_Error{kind = .OutOfMemory, unknown_outcome = perr.unknown_outcome}
		} else if perr.kind != .None {
			report = Prompt_Report {
				kind            = perr.kind,
				retryable       = perr.retryable,
				unknown_outcome = perr.unknown_outcome,
			}
			t.primary = perr
		} else if !t.cancelled {
			ok, cerr := turn_complete(t, result)
			if ok {
				report.ok = true
			} else {
				report.kind = cerr.kind
				report.fatal = t.oom
				t.primary = cerr
			}
			// Observe cancellation requested by the final flush callback.
			turn_sync_cancel(t)
		}

		// The driver succeeded, but its tools may have changed the world.
		if result.tools.started > 0 && (!report.ok || t.cancelled) {
			t.primary.unknown_outcome = true
			t.primary.retryable = false
			report.unknown_outcome = true
			report.retryable = false
		}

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
	for s in t.queue {
		release_owned(s.text, t.a)
	}
	delete(t.queue)
	for c in Chan {
		guard_release(&t.guards[c])
	}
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
	for c in Chan {
		guard_init(&t.guards[c], a)
	}
	buf_init(&t.answer, a)
	buf_init(&t.out, a)
	t.queue = make([dynamic]Slot, 0, 0, a)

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
