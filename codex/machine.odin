package codex

// Pure transition function of one Codex app-server session. The production
// pump decodes every observed fact into an Op plus Input, calls core_step and
// performs only the returned effects. codex/driver.qnt models exactly this
// machine and codex/replay compares the two after every step. No I/O here.
//
// Request IDs are fixed: 1 initialize, 2 thread/start, 3 turn/start,
// 4 turn/interrupt. At most one is pending, and it is armed only once its
// whole line has been written.

import "../agent"

EARLY_MAX_DEFAULT :: 256

// Steer serializes one optional follow-up alongside the original turn.
// Its request ID is independent of Core.pending (the handshake/interrupt).
Steer_Write :: enum u8 {None, Queued, Partial, Sent}

Steer_State :: struct {
	binding: Steer_Binding,
	last, pending: u32,
	deadline_ms: u64,
	write: Steer_Write,
	uncertain: bool,
}

Phase :: enum u8 {
	Fresh,
	Spawned,
	Init,
	Negotiated,
	Thread,
	Ready,
	Starting,
	Active,
	Settling,
	Stopped,
}

Terminal :: enum u8 {
	None,
	Completed,
	Failed,
	Interrupted,
	Bad,
}

Verdict :: enum u8 {
	Pending,
	Success,
	Failed,
	Cancelled,
}

Reason :: enum u8 {
	None,
	Cancelled,
	Transport,
	Process,
	Protocol,
	Rpc,
	Unsupported,
	Internal,
	Memory,
	Limits,
}

// Scope is the result of comparing a notice's identities with the bound ones.
Scope :: enum u8 {
	Missing,
	Foreign,
	Conflict,
	Match,
	Candidate, // thread matches, turn explicit, turn not bound yet
}

Note_Kind :: enum u8 {
	Display,
	Warn,
	Completed,
	Failed,
	Interrupted,
	Bad_Status,
	Tool,
	Fatal,
	Other,
	Limit,
}

Id_Kind :: enum u8 {
	None,
	Int,
	Str,
}

Shape :: enum u8 {
	Result,
	Error,
	Both,
	Neither,
}

Op :: enum u8 {
	Init,
	Spawn,
	Spawn_Fail,
	Sent_Initialize,
	Sent_Initialized,
	Sent_Thread,
	Open_Done,
	Prompt_Begin,
	Write_Turn_Part,
	Sent_Turn,
	Sent_Interrupt,
	Reply,
	Request,
	Note,
	Cancel,
	Deadline,
	Fault,
	Eof,
	Term,
	Kill,
	Overrun,
	Exit_Ok,
	Exit_Bad,
	Close_Pipes,
	Reap, // waitpid returned the status
	Release, // the leader was released without a status: waitpid failed or ownership was lost
	Decide,
	Close,
}

// Input carries decoded facts. Only the fields named by the Op are read.
Input :: struct {
	id_kind:    Id_Kind,
	id:         i64,
	shape:      Shape,
	limits, tool: bool,
	valid:      bool, // the decoded result passed its semantic checks
	scope:      Scope,
	note:       Note_Kind,
	from_queue: bool,
	known:      bool, // server request names a known approval method
	reason:     Reason, // Fault only
}

Effect :: enum u8 {
	Emit, // deliver the display record now
	Emit_Denied, // deliver the fixed PermissionDenied event
	Queue, // retain a candidate notice
	Drain, // process retained notices in order
	Interrupt, // write one turn/interrupt
	Respond, // write one denial response
}
Effects :: bit_set[Effect]

Core :: struct {
	mode: agent.Conversation_Mode,
	refused, limited: bool,
	phase:                                              Phase,
	pending, last_accept:                               u8,
	initialized, thread_bound, turn_bound:              bool,
	early, early_pending, early_max:                    int,
	handle_out, prompted:                               bool,
	sent, acked, rejected:                              bool,
	terminal:                                           Terminal,
	verdict:                                            Verdict,
	reason:                                             Reason,
	events, events_at_seal, denials:                    int,
	sealed, cancelled, failed, tool_seen:               bool,
	interrupt_sent, interrupt_acked:                    bool,
	interrupts:                                         int,
	done, unknown, retryable, granted, closed:          bool,
	spawns, reaps, releases, closes:                    int,
	unconsumed:                                         bool, // the leader was released without a status
	stdin_open, out_open, exited, clean:                bool,
	termed, group_killed, overrun:                      bool,
}

core_init :: proc(early_max: int = EARLY_MAX_DEFAULT, mode := agent.Conversation_Mode.Ephemeral) -> Core {
	return Core{early_max = early_max, mode = mode}
}

op_name :: proc(op: Op) -> string {
	switch op {
	case .Init:             return "init"
	case .Spawn:            return "spawn"
	case .Spawn_Fail:       return "spawn_fail"
	case .Sent_Initialize:  return "sent_initialize"
	case .Sent_Initialized: return "sent_initialized"
	case .Sent_Thread:      return "sent_thread"
	case .Open_Done:        return "open_done"
	case .Prompt_Begin:     return "prompt_begin"
	case .Write_Turn_Part:  return "write_turn_part"
	case .Sent_Turn:        return "sent_turn"
	case .Sent_Interrupt:   return "sent_interrupt"
	case .Reply:            return "reply"
	case .Request:          return "request"
	case .Note:             return "note"
	case .Cancel:           return "cancel"
	case .Deadline:         return "deadline"
	case .Fault:            return "fault"
	case .Eof:              return "eof"
	case .Term:             return "term"
	case .Kill:             return "kill"
	case .Overrun:          return "overrun"
	case .Exit_Ok:          return "exit_ok"
	case .Exit_Bad:         return "exit_bad"
	case .Close_Pipes:      return "close_pipes"
	case .Reap:             return "reap"
	case .Release:          return "release"
	case .Decide:           return "decide"
	case .Close:            return "close"
	}
	return "?"
}

phase_name :: proc(p: Phase) -> string {
	switch p {
	case .Fresh:      return "Fresh"
	case .Spawned:    return "Spawned"
	case .Init:       return "Init"
	case .Negotiated: return "Negotiated"
	case .Thread:     return "Thread"
	case .Ready:      return "Ready"
	case .Starting:   return "Starting"
	case .Active:     return "Active"
	case .Settling:   return "Settling"
	case .Stopped:    return "Stopped"
	}
	return "?"
}

terminal_name :: proc(t: Terminal) -> string {
	switch t {
	case .None:        return "none"
	case .Completed:   return "completed"
	case .Failed:      return "failed"
	case .Interrupted: return "interrupted"
	case .Bad:         return "bad"
	}
	return "?"
}

verdict_name :: proc(v: Verdict) -> string {
	switch v {
	case .Pending:   return "pending"
	case .Success:   return "success"
	case .Failed:    return "failed"
	case .Cancelled: return "cancelled"
	}
	return "?"
}

core_live :: proc(c: ^Core) -> int {
	return c.spawns - c.reaps - c.releases
}

// core_may_emit is the only gate production code consults before delivering
// an event to the sink.
core_may_emit :: proc(c: ^Core) -> bool {
	return (c.phase == .Active) && !c.sealed && !c.cancelled
}

@(private = "file")
seal :: proc(c: ^Core) {
	c.sealed = true
	c.events_at_seal = c.events
}

// stop seals emission, clears pending work and closes the request direction.
@(private = "file")
stop :: proc(c: ^Core) {
	seal(c)
	c.pending = 0
	c.early = 0
	c.early_pending = 0
	c.stdin_open = false
	c.phase = .Stopped
}

@(private = "file")
fail :: proc(c: ^Core, reason: Reason) {
	if c.phase == .Stopped || c.phase == .Fresh {
		return
	}
	c.failed = true
	if c.reason == .None {
		c.reason = reason
	}
	stop(c)
}

@(private = "file")
live_phase :: proc(c: ^Core) -> bool {
	return c.phase >= .Spawned && c.phase <= .Settling
}

// core_step applies one operation and reports whether it was enabled. A
// disabled operation leaves the state untouched. An enabled operation that is
// ignorable by design (stale reply, foreign notice) is a no-op that still
// reports enabled.
core_step :: proc(c: ^Core, op: Op, in_: Input = {}) -> (enabled: bool, eff: Effects) {
	switch op {
	case .Init:
		max_early := c.early_max
		c^ = core_init(max_early, c.mode)
		return true, {}

	case .Spawn:
		if c.phase != .Fresh || c.cancelled || core_live(c) != 0 || c.spawns != 0 {
			return false, {}
		}
		c.spawns = 1
		c.phase = .Spawned
		c.stdin_open = true
		c.out_open = true
		return true, {}

	case .Spawn_Fail:
		if c.phase != .Fresh || c.spawns != 0 {
			return false, {}
		}
		c.failed = true
		c.reason = .Process
		stop(c)
		return true, {}

	case .Sent_Initialize:
		if c.phase != .Spawned || !c.stdin_open {
			return false, {}
		}
		c.phase = .Init
		c.pending = 1
		return true, {}

	case .Sent_Initialized:
		if c.phase != .Negotiated || c.initialized || !c.stdin_open {
			return false, {}
		}
		c.initialized = true
		return true, {}

	case .Sent_Thread:
		if c.phase != .Negotiated || !c.initialized || !c.stdin_open {
			return false, {}
		}
		c.phase = .Thread
		c.pending = 2
		return true, {}

	case .Open_Done:
		if c.phase != .Ready || c.handle_out || c.cancelled {
			return false, {}
		}
		c.handle_out = true
		return true, {}

	case .Prompt_Begin:
		if c.phase != .Ready || !c.handle_out || c.prompted || c.cancelled {
			return false, {}
		}
		c.prompted = true
		return true, {}

	case .Write_Turn_Part:
		if c.phase != .Ready || !c.prompted || !c.stdin_open {
			return false, {}
		}
		c.sent = true
		return true, {}

	case .Sent_Turn:
		if c.phase != .Ready || !c.prompted || !c.stdin_open {
			return false, {}
		}
		c.sent = true
		c.phase = .Starting
		c.pending = 3
		return true, {}

	case .Sent_Interrupt:
		if c.phase != .Settling || !c.interrupt_sent || c.interrupts != 0 || !c.stdin_open {
			return false, {}
		}
		c.interrupts = 1
		c.pending = 4
		return true, {}

	case .Reply:
		if !live_phase(c) {
			return true, {} // after the stop nothing can be admitted
		}
		if in_.shape == .Both || in_.shape == .Neither || in_.id_kind == .None {
			fail(c, .Protocol)
			return true, {}
		}
		if c.pending == 0 || in_.id_kind != .Int || in_.id != i64(c.pending) {
			return true, {} // stale, duplicate, future or lookalike: no effect
		}
		id := c.pending
		c.pending = 0
		c.last_accept = id
		if id == 2 && c.mode != .Ephemeral && in_.shape == .Error {
			c.refused = true
		}
		if in_.shape == .Error {
			switch id {
			case 3:
				c.rejected = true
				fail(c, .Rpc)
			case 4:
				c.interrupt_acked = true
			case:
				fail(c, .Rpc)
			}
			return true, {}
		}
		if !in_.valid {
			if id == 2 && in_.limits {
				c.limited = true
				fail(c, .Limits)
			} else {
				fail(c, .Protocol)
			}
			return true, {}
		}
		switch id {
		case 1:
			c.phase = .Negotiated
		case 2:
			c.thread_bound = true
			c.phase = .Ready
		case 3:
			c.turn_bound = true
			c.acked = true
			c.phase = .Active
			c.early_pending = c.early
			c.early = 0
			if c.early_pending > 0 {
				eff += {.Drain}
			}
		case 4:
			c.interrupt_acked = true
		}
		return true, eff

	case .Request:
		if !live_phase(c) || !c.stdin_open {
			return false, {}
		}
		c.denials += 1
		if in_.tool && c.sent {
			c.tool_seen = true
			fail(c, .Unsupported)
			return true, {}
		}
		eff += {.Respond}
		if in_.known && in_.scope == .Match && core_may_emit(c) {
			c.events += 1
			eff += {.Emit_Denied}
		}
		return true, eff

	case .Note:
		return step_note(c, in_)

	case .Cancel:
		if c.done || c.closed || c.cancelled {
			return false, {}
		}
		c.cancelled = true
		if c.reason == .None {
			c.reason = .Cancelled
		}
		switch c.phase {
		case .Fresh:
			c.failed = true
			stop(c)
		case .Active:
			if c.stdin_open && !c.interrupt_sent {
				c.interrupt_sent = true
				seal(c)
				c.early = 0
				c.phase = .Settling
				eff += {.Interrupt}
			} else {
				c.failed = true
				stop(c)
			}
		case .Settling:
			seal(c)
		case .Spawned, .Init, .Negotiated, .Thread, .Ready, .Starting:
			c.failed = true
			stop(c)
		case .Stopped:
			seal(c)
		}
		return true, eff

	case .Deadline, .Fault, .Eof:
		if !live_phase(c) {
			return false, {}
		}
		reason := Reason.Transport
		if op == .Fault {
			reason = in_.reason
			if reason == .None {
				reason = .Internal
			}
		}
		fail(c, reason)
		return true, {}

	case .Term:
		if c.phase != .Stopped || core_live(c) != 1 || c.exited || c.termed {
			return false, {}
		}
		c.termed = true
		return true, {}

	case .Kill:
		if c.phase == .Stopped && c.termed && !c.exited && !c.group_killed && core_live(c) == 1 {
			c.group_killed = true
			return true, {}
		}
		if core_live(c) == 1 && c.exited && !c.group_killed {
			c.group_killed = true
			return true, {}
		}
		return false, {}

	case .Overrun:
		if c.phase != .Stopped || !c.group_killed || c.exited || c.overrun {
			return false, {}
		}
		c.overrun = true
		return true, {}

	case .Exit_Ok, .Exit_Bad:
		if core_live(c) != 1 || c.exited {
			return false, {}
		}
		c.exited = true
		c.clean = op == .Exit_Ok
		if live_phase(c) {
			fail(c, .Process)
		}
		return true, {}

	case .Close_Pipes:
		if !c.exited || (!c.stdin_open && !c.out_open) {
			return false, {}
		}
		c.stdin_open = false
		c.out_open = false
		return true, {}

	case .Reap:
		if core_live(c) != 1 || !c.exited || c.stdin_open || c.out_open || !c.group_killed {
			return false, {}
		}
		c.reaps += 1
		return true, {}

	case .Release:
		// No kill is required: a lost leader is never signaled, and a failed
		// waitpid follows the residual kill. Exactly one of Reap or Release.
		if core_live(c) != 1 || !c.exited || c.stdin_open || c.out_open {
			return false, {}
		}
		c.releases += 1
		c.unconsumed = true
		return true, {}

	case .Decide:
		if c.phase != .Stopped || c.done {
			return false, {}
		}
		c.done = true
		switch {
		case c.cancelled:
			c.verdict = .Cancelled
		case c.terminal == .Completed && !c.failed && !c.tool_seen:
			c.verdict = .Success
		case c.terminal == .Interrupted:
			c.verdict = .Cancelled
		case:
			c.verdict = .Failed
		}
		definitive := (c.rejected && c.mode == .Ephemeral) || c.terminal == .Completed || c.terminal == .Failed || c.terminal == .Interrupted
		c.unknown = c.verdict != .Success && c.sent && !definitive
		c.retryable = false
		return true, {}

	case .Close:
		if !c.handle_out || !c.done || c.closed || core_live(c) != 0 || c.stdin_open || c.out_open {
			return false, {}
		}
		c.closed = true
		c.closes = 1
		return true, {}
	}
	return false, {}
}

@(private = "file")
step_note :: proc(c: ^Core, in_: Input) -> (enabled: bool, eff: Effects) {
	if in_.from_queue {
		if c.early_pending == 0 {
			return false, {}
		}
		c.early_pending -= 1
	} else if c.early_pending != 0 {
		return false, {} // retained notices go first
	}
	switch c.phase {
	case .Fresh, .Spawned, .Init, .Negotiated, .Thread, .Ready, .Stopped:
		return true, {} // before turn/start is fully written, or after the stop
	case .Starting:
		switch in_.scope {
		case .Conflict:
			fail(c, .Protocol)
		case .Candidate, .Match:
			if c.early >= c.early_max {
				fail(c, .Protocol)
			} else {
				c.early += 1
				eff += {.Queue}
			}
		case .Foreign, .Missing:
		}
		return true, eff
	case .Active, .Settling:
		switch in_.scope {
		case .Conflict:
			fail(c, .Protocol)
			return true, {}
		case .Foreign, .Missing, .Candidate:
			return true, {}
		case .Match:
		}
		switch in_.note {
		case .Other:
		case .Display, .Warn:
			if core_may_emit(c) {
				c.events += 1
				eff += {.Emit}
			}
		case .Completed:
			c.terminal = .Completed
			stop(c)
		case .Failed:
			c.terminal = .Failed
			c.failed = true
			if c.reason == .None {
				c.reason = .Rpc
			}
			stop(c)
		case .Interrupted:
			c.terminal = .Interrupted
			c.failed = true
			if c.reason == .None {
				c.reason = .Cancelled
			}
			stop(c)
		case .Bad_Status:
			c.terminal = .Bad
			c.failed = true
			if c.reason == .None {
				c.reason = .Protocol
			}
			stop(c)
		case .Tool:
			c.tool_seen = true
			fail(c, .Unsupported)
		case .Fatal:
			fail(c, .Rpc)
		case .Limit:
			c.limited = true
			fail(c, .Limits)
		}
		return true, eff
	}
	return true, {}
}

// core_safe is the Odin counterpart of the Quint `safe` invariant.
core_safe :: proc(c: ^Core) -> bool {
	if c.limited && (!c.failed || c.verdict == .Success || c.refused) {
		return false
	}
	if c.refused && (c.mode == .Ephemeral || c.sent || c.prompted || c.handle_out || c.thread_bound || c.unknown || c.events != 0) {
		return false
	}
	if c.done && c.mode != .Ephemeral && c.rejected && c.verdict != .Success && !c.unknown {
		return false
	}
	if core_live(c) > 1 || core_live(c) < 0 || c.reaps + c.releases > c.spawns || c.spawns > 1 {
		return false
	}
	if c.unconsumed && (c.releases != 1 || c.reaps != 0) {
		return false
	}
	if c.granted || c.retryable || c.closes > 1 || c.interrupts > 1 {
		return false
	}
	if c.sealed && c.events != c.events_at_seal {
		return false
	}
	if c.pending > 4 || c.early > c.early_max || c.early < 0 || c.early_pending < 0 {
		return false
	}
	switch c.pending {
	case 1:
		if c.phase != .Init {return false}
	case 2:
		if c.phase != .Thread {return false}
	case 3:
		if c.phase != .Starting || !c.sent {return false}
	case 4:
		if c.phase != .Settling || c.interrupts != 1 {return false}
	}
	if c.turn_bound && (!c.acked || !c.sent) {
		return false
	}
	if c.verdict == .Success {
		if !(c.terminal == .Completed && c.turn_bound && c.acked && !c.cancelled && !c.tool_seen && !c.failed) {
			return false
		}
	}
	if c.terminal == .Completed && !c.turn_bound {
		return false
	}
	if c.unknown && (!c.sent || c.verdict == .Success) {
		return false
	}
	if c.closed && (core_live(c) != 0 || c.stdin_open || c.out_open) {
		return false
	}
	return true
}

// A definitive reply can settle only the fully written matching request.
steer_reply_result :: proc(write: Steer_Write, matched, accepted, rejected: bool) -> Steer_Result {
	if write != .Sent || !matched || accepted == rejected {return .Unknown}
	return .Delivered if accepted else .Failed
}

// Lost transport has a definite result only before the first byte.
steer_lost_result :: proc(write: Steer_Write) -> Steer_Result {
	switch write {
	case .None: return .None
	case .Queued: return .Failed
	case .Partial, .Sent: return .Unknown
	}
	return .Unknown
}

mode_name :: proc(mode: agent.Conversation_Mode) -> string {
	switch mode {
	case .Ephemeral: return "ephemeral"
	case .Create: return "create"
	case .Resume: return "resume"
	}
	return ""
}
