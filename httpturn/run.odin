package httpturn

// One admitted exchange. Run owns the borrowed-callback plumbing between the
// host transport and settle_step. Every transition of the exchange, including
// each host signal, passes through settle_step, so the replayed decision core is
// the code that decides. The first failure is latched and later callbacks are
// refused without effects.

import "core:mem"
import "../agent"
import "../wire"

Mode :: enum u8 {
	Sse,
	Buffered,
}

Finalize_Proc :: #type proc(r: ^Run) -> bool

Run :: struct {
	activity_error: agent.Agent_Error,
	o:           ^Options,
	clock:       Clock,
	deadline_ms: u64,
	grant_ctx:   rawptr,
	revoked:     proc(ctx: rawptr) -> bool,
	mode:        Mode,
	limits:      Limits,
	s:           Settle,
	cancel:      agent.Cancel,
	sink:        agent.Event_Sink,
	a:           mem.Allocator, // retained storage
	frames:      wire.Wipe_Arena, // recycled per frame
	frame_alloc: mem.Allocator,
	sse:         Sse,
	ps:          Parse_State,
	items:       [dynamic]Item,
	text:        [dynamic]u8, // answer text only
	id:          [dynamic]u8,
	has_id:      bool,
	stop_reason: string, // static literal
	body:        [dynamic]u8, // buffered response
	body_cap:    u64,
	require_200: bool,
	typed:       bool,
	out_total:   u64, // text and thinking bytes together
	latched:     Stop,
	oom:         bool,
	sends:       int, // transport.send calls, for tests and diagnostics
	finalize:    Finalize_Proc,
	user:        rawptr,
}

run_init :: proc(r: ^Run, o: ^Options, mode: Mode, limits: Limits, cancel: agent.Cancel, sink: agent.Event_Sink, a: mem.Allocator) {
	run_storage_init(r, mode, limits, cancel, a)
	r.o = o
	r.clock, r.deadline_ms = o.clock, o.deadline_ms
	r.grant_ctx, r.revoked = o.grant.ctx, o.grant.revoked
	r.sink = sink
}

@(private)
run_storage_init :: proc(r: ^Run, mode: Mode, limits: Limits, cancel: agent.Cancel, a: mem.Allocator) {
	r^ = Run {
		mode   = mode,
		limits = limits,
		cancel = cancel,
		a      = a,
	}
	wire.wipe_arena_init(&r.frames, a)
	r.frame_alloc = wire.wipe_arena_allocator(&r.frames)
	r.items = make([dynamic]Item, 0, 0, r.frame_alloc)
	r.text = make([dynamic]u8, 0, 0, a)
	r.id = make([dynamic]u8, 0, 0, a)
	r.body = make([dynamic]u8, 0, 0, a)
	if mode == .Sse {
		sse_init(&r.sse, a, limits.line_bytes, limits.response_bytes, limits.events)
	}
}

// Releases everything the run owns. Safe on every exit path.
run_destroy :: proc(r: ^Run) {
	delete(r.text)
	delete(r.id)
	delete(r.body)
	delete(r.sse.line)
	delete(r.sse.data)
	wire.wipe_arena_destroy(&r.frames)
}

// Polls caller cancellation, then revocation, then the deadline. Expiry includes
// equality. The first observation is latched.
poll_stop :: proc(r: ^Run) -> Stop {
	if r.latched != .None {
		return r.latched
	}
	if r.cancel.requested != nil && r.cancel.requested(r.cancel.ctx) {
		r.latched = .Cancelled
	} else if r.revoked != nil && r.revoked(r.grant_ctx) {
		r.latched = .Revoked
	} else if r.clock.now_ms != nil && r.clock.now_ms(r.clock.ctx) >= r.deadline_ms {
		r.latched = .Expired
	}
	return r.latched
}

@(private = "file")
control_stop :: proc(ctx: rawptr) -> Stop {
	return poll_stop((^Run)(ctx))
}

step :: proc(r: ^Run, in_: Input, wrote: bool, status: u16 = 0) -> Verdict {
	return settle_step(&r.s, in_, wrote, status)
}

// True when the exchange is settled, feeding a pending host stop first.
stopped :: proc(r: ^Run, wrote: bool) -> bool {
	if settled(r.s) {
		return true
	}
	if st := poll_stop(r); st != .None {
		step(r, stop_input(st), wrote)
		return true
	}
	return false
}

emit_event :: proc(r: ^Run, ev: agent.Event) -> bool {
	if r.sink.emit == nil {
		return true
	}
	if !r.sink.emit(r.sink.ctx, ev) {
		step(r, .Sink_Stop, true)
		return false
	}
	return true
}

append_bytes :: proc(d: ^[dynamic]u8, s: string) -> bool {
	_, err := append_string(d, s)
	return err == nil
}

fail_frame :: proc(r: ^Run) -> bool {
	step(r, .Bad_Frame, true)
	return false
}

fail_memory :: proc(r: ^Run) -> bool {
	r.oom = true
	step(r, .Bad_Frame, true)
	return false
}

@(private = "file")
apply_item :: proc(r: ^Run, it: Item) -> bool {
	switch it.kind {
	case .Text, .Thinking:
		if r.out_total + u64(len(it.text)) > r.limits.output_bytes {
			return fail_frame(r)
		}
		v := step(r, .Delta, true)
		if v.stop {
			return false
		}
		r.out_total += u64(len(it.text))
		if it.kind == .Text {
			if !append_bytes(&r.text, it.text) {
				return fail_memory(r)
			}
		}
		if v.emit {
			kind := agent.Event_Kind.TextDelta
			if it.kind == .Thinking {
				kind = .ThinkingDelta
			}
			return emit_event(r, agent.Event{kind = kind, text = it.text})
		}
	case .Usage:
		v := step(r, .Usage, true)
		if v.stop {
			return false
		}
		if v.emit {
			return emit_event(r, agent.Event{kind = .Usage, usage = it.usage})
		}
	case .Terminal:
		if it.stop == STOP_TOOL_USE {
			r.activity_error = {kind = .UnsupportedCapability, message = "HTTP tool activity is not available"}
			return fail_frame(r)
		}
		v := step(r, .Terminal, true)
		if v.stop {
			return false
		}
		r.stop_reason = it.stop
	case .Trailer:
		return !step(r, .Trailer, true).stop
	case .Provider_Error:
		step(r, .Provider_Error, true)
		return false
	case .Tool:
		r.activity_error = {kind = .UnsupportedCapability, message = "HTTP tool activity is not available"}
		return fail_frame(r)
	case .Limits_Refused:
		r.activity_error = agent.limits_error({.Tools}, {}, false)
		return fail_frame(r)
	case .Bad:
		return fail_frame(r)
	}
	return true
}

@(private = "file")
frame_callback :: proc(ctx: rawptr, data: string) -> bool {
	r := (^Run)(ctx)
	if stopped(r, true) {
		return false
	}
	if data == "[DONE]" {
		// Only the chat completions framing ends with this marker.
		if r.o.vendor != .OpenRouter {
			return fail_frame(r)
		}
		return !step(r, .Trailer, true).stop
	}
	wire.wipe_arena_reset(&r.frames)
	r.items = make([dynamic]Item, 0, 0, r.frame_alloc)
	root, fail := wire.json_parse(data, r.frame_alloc)
	if fail != .None {
		if fail == .Memory {
			return fail_memory(r)
		}
		return fail_frame(r)
	}
	if !parse_frame(r.o.vendor, root, &r.ps, &r.items) {
		return fail_memory(r)
	}
	if r.ps.id_set {
		clear(&r.id)
		if !append_bytes(&r.id, r.ps.id) {
			return fail_memory(r)
		}
		r.has_id = true
	}
	for it in r.items {
		if !apply_item(r, it) {
			return false
		}
	}
	return true
}

@(private = "file")
recv_head :: proc(ctx: rawptr, status: u16) -> bool {
	r := (^Run)(ctx)
	if stopped(r, true) {
		return false
	}
	if status >= 200 && status < 300 && (!r.require_200 || status == 200) {
		return !step(r, .Head, true, status).stop
	}
	step(r, .Bad_Status, true, status)
	return false
}

@(private = "file")
recv_bytes :: proc(ctx: rawptr, chunk: []u8) -> bool {
	r := (^Run)(ctx)
	if stopped(r, true) {
		return false
	}
	if r.s.phase != .Body && r.s.phase != .Evidence {
		return fail_frame(r)
	}
	switch r.mode {
	case .Sse:
		st := sse_feed(&r.sse, chunk, r, frame_callback)
		switch st {
		case .Ok:
			return !settled(r.s)
		case .Stop:
			if !settled(r.s) {
				fail_frame(r)
			}
			return false
		case .Memory:
			return fail_memory(r)
		case .Malformed, .Overflow:
			return fail_frame(r)
		}
	case .Buffered:
		if u64(len(chunk)) > r.body_cap - u64(len(r.body)) {
			return fail_frame(r)
		}
		if _, err := append(&r.body, ..chunk); err != nil {
			return fail_memory(r)
		}
		return true
	}
	return false
}

// Maps how send ended onto the settlement machine.
@(private = "file")
conclude :: proc(r: ^Run, res: Send_Result) {
	if settled(r.s) {
		return
	}
	wrote := res.possible_write
	// Typed hosts can observe a stop before returning a transport termination.
	if r.typed && r.latched != .None {
		step(r, stop_input(r.latched), wrote)
		return
	}
	switch res.end {
	case .Eof:
		if stopped(r, wrote) {
			return
		}
		if r.mode == .Sse && !sse_finish(&r.sse) {
			step(r, .Bad_Frame, wrote)
			return
		}
		if r.mode == .Buffered && r.s.phase == .Body && r.finalize != nil {
			if !r.finalize(r) {
				return
			}
			if stopped(r, wrote) {
				return
			}
		}
		step(r, .Eof, wrote)
	case .Failure:
		step(r, .Fail, wrote)
	case .Cancelled:
		step(r, .Cancel, wrote)
	case .Expired:
		step(r, .Expire, wrote)
	case .Revoked:
		step(r, .Revoke, wrote)
	}
}

// Admits and dispatches at most one send. A pending stop or a refused admission
// leaves the send count at zero.
@(private)
run_admit :: proc(r: ^Run) -> (Control, Receiver, bool) {
	if stopped(r, false) {
		return {}, {}, false
	}
	if step(r, .Admit, false).stop {
		return {}, {}, false
	}
	r.sends += 1
	return Control{ctx = r, deadline_ms = r.deadline_ms, idle_ms = IDLE_MS, stop = control_stop},
		Receiver{ctx = r, head = recv_head, bytes = recv_bytes}, true
}

run_send :: proc(r: ^Run, req: Request) {
	control, receiver, admitted := run_admit(r)
	if admitted {
		conclude(r, r.o.transport.send(r.o.transport.ctx, req, control, receiver))
	}
}

@(private)
run_typed_send :: proc(r: ^Run, transport: Typed_Transport, req: Typed_Request) {
	control, receiver, admitted := run_admit(r)
	if admitted {
		conclude(r, transport.send(transport.ctx, req, control, receiver))
	}
}

// Refuses a run that failed validation before any send.
run_reject :: proc(r: ^Run) {
	step(r, .Reject, false)
}

// A fixed diagnostic per fault. Nothing from the provider or host appears.
fault_error :: proc(r: ^Run) -> agent.Agent_Error {
	s := r.s
	if r.activity_error.kind != .None {
		err := r.activity_error
		err.unknown_outcome = s.unknown
		return err
	}
	if r.oom {
		return {kind = .OutOfMemory, unknown_outcome = s.unknown}
	}
	e := agent.Agent_Error {
		unknown_outcome = s.unknown,
		retryable       = false,
	}
	switch s.fault {
	case .None:
		e.kind = .Internal
		e.message = "turn ended without a result"
	case .Admission:
		e.kind = .InvalidParams
		e.message = "request was not admitted"
	case .Status:
		e.kind = .Transport
		e.code = i64(s.status)
		switch {
		case s.status == 429:
			e.message = "provider rate limited the request"
		case s.status >= 300 && s.status < 400:
			e.message = "provider redirect refused"
		case:
			e.message = "provider returned an error status"
		}
	case .Protocol:
		e.kind = .Protocol
		e.code = -32012
		e.message = "malformed provider response"
	case .Late:
		e.kind = .Protocol
		e.code = -32012
		e.message = "provider content after completion"
	case .Duplicate:
		e.kind = .Protocol
		e.code = -32012
		e.message = "duplicate provider completion"
	case .Missing:
		e.kind = .Protocol
		e.code = -32012
		e.message = "provider response ended without completion"
	case .Provider:
		e.kind = .Transport
		e.code = -32010
		e.message = "provider reported an error"
	case .Transport:
		e.kind = .Transport
		e.code = -32010
		e.message = "transport failed"
	case .Cancelled, .Sink:
		e.kind = .Cancelled
	case .Expired:
		e.kind = .Transport
		e.code = -32010
		e.message = "deadline expired"
	case .Revoked:
		e.kind = .Transport
		e.code = -32010
		e.message = "endpoint authorization revoked"
	}
	return e
}
