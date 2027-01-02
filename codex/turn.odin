package codex

// The foreground loop, the prompt callback and child teardown. No threads and
// no detached waiters: every wait is a bounded poll slice owned by the caller.
// Descriptor, pid, signal and wait mechanics live in process; this file decides
// only what the protocol does with the observations.

import "core:mem"

import "../agent"
import "../process"

DRAIN_READS :: 64

// drain_available reads whatever is already buffered, without ever waiting for
// a descendant that may hold the pipe open. It stops at would-block, honors the
// cancellation token between reads and is bounded. A line still pending at the
// cutoff is truncated output, and a pipe still producing after the bound is
// excess output; neither may be accepted as an undecided clean exit. An already
// sealed decision (Stopped) is left untouched.
@(private = "file")
drain_available :: proc(h: ^Handle) {
	buf: [READ_CHUNK]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	producing := false
	for _ in 0 ..< DRAIN_READS {
		if !process.stdout_open(&h.child) || h.eof || h.core.phase == .Stopped {
			producing = false
			break
		}
		_ = poll_cancel(h)
		if h.core.phase == .Stopped {
			return
		}
		producing = read_once(h, buf[:])
		if !producing {
			break
		}
	}
	if h.core.phase == .Stopped {
		return
	}
	if producing && process.stdout_open(&h.child) && !h.eof {
		fault(h, .Protocol, P_OUTPUT_AFTER_EXIT)
		return
	}
	if h.line.n > 0 {
		fault(h, .Protocol, P_UNTERMINATED)
	}
}

// observe_exit applies one leader observation. Complete frames already in the
// pipe are consumed before the exit is classified. Returns true when the
// status is lost.
@(private = "file")
observe_exit :: proc(h: ^Handle, info: process.Exit_Info) -> (lost: bool) {
	switch info.state {
	case .Running:
		return false
	case .Exited:
		drain_available(h)
		h.exit_code = info.code
		if h.core.phase >= .Spawned && h.core.phase <= .Settling && h.fail_code == 0 {
			h.fail_code = info.code
		}
		step(h, .Exit_Ok if info.clean else .Exit_Bad)
		return false
	case .Lost:
		h.lost = true
		// The lost status is the primary error; record it before the exit
		// observation would classify the turn as a plain process failure.
		fault(h, .Transport, process.ECHILD)
		step(h, .Exit_Bad)
		return true
	}
	return false
}

// check_exit observes the leader. Returns true when the status is lost.
check_exit :: proc(h: ^Handle) -> (lost: bool) {
	if process.leader_pid(&h.child) <= 0 || h.core.exited || h.core.spawns == 0 {
		return false
	}
	return observe_exit(h, process.inspect_exit(&h.child))
}

// pump is the single foreground loop. open_mode stops at Ready; otherwise it
// stops when the core has decided (Stopped).
pump :: proc(h: ^Handle, deadline_ms: u64, open_mode: bool) {
	buf: [READ_CHUNK]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	for {
		if h.core.phase == .Stopped {
			return
		}
		if open_mode && h.core.phase == .Ready {
			return
		}
		now := process.now_ms()
		if !h.core.cancelled && cancel_requested(h.cancel) {
			request_cancel(h)
			continue
		}
		limit := deadline_ms
		if h.core.phase == .Settling {
			settle := h.settle_end_ms
			when ODIN_TEST {
				if h.settle_limit_probe != nil {settle = h.settle_limit_probe(h)}
			}
			limit = min(limit, settle)
		}
		if now >= limit {
			if h.fail_code == 0 {
				h.fail_code = process.ETIMEDOUT
			}
			step(h, .Deadline)
			continue
		}
		advance(h)
		if h.core.phase == .Stopped {
			return
		}
		if check_exit(h) {
			fault(h, .Transport, process.ECHILD)
			continue
		}
		if h.core.phase == .Stopped {
			return
		}

		if !open_mode {
			steer_poll(h, now, limit)
			if h.core.phase == .Stopped {return}
			if h.steer.pending != 0 {limit = min(limit, h.steer.deadline_ms)}
		}
		want_in := process.stdin_open(&h.child) && h.out_off < h.outbox.n
		want_out := process.stdout_open(&h.child) && !h.eof
		timeout := min(u64(process.POLL_SLICE_MS), process.remaining_ms(limit, now))
		ready := process.wait_ready(&h.child, want_in, want_out, timeout)
		if ready.failed {
			fault(h, .Transport, i64(ready.err))
			continue
		}
		if ready.stdout_ready {
			read_once(h, buf[:])
		}
		if ready.stdin_ready && h.core.phase != .Stopped && process.stdin_open(&h.child) {
			write_once(h)
		}
	}
}

// --- teardown -----------------------------------------------------------------------------------

// stop_event maps each actual cleanup operation, in execution order, to the
// core transition that models it. It decides nothing.
@(private = "file")
stop_event :: proc(ctx: rawptr, ev: process.Stop_Event) {
	h := (^Handle)(ctx)
	switch ev {
	case .Term:
		step(h, .Term)
	case .Kill:
		step(h, .Kill)
	case .Overrun:
		h.overrun = true
		step(h, .Overrun)
	case .Close_Pipes:
		step(h, .Close_Pipes)
	case .Residual_Kill:
		// A real group signal. When escalation already killed the group the
		// model already holds it (a second Kill is not a core change).
		if !h.core.group_killed {
			step(h, .Kill)
		}
	case .Reap:
		step(h, .Reap)
	case .Reap_Failed, .Release_Lost:
		// No status was consumed: a release, never a reap.
		step(h, .Release)
	}
}

// stop_exited applies an exit that shutdown itself observed.
@(private = "file")
stop_exited :: proc(ctx: rawptr, info: process.Exit_Info) {
	_ = observe_exit((^Handle)(ctx), info)
}

// teardown stops and reaps the child exactly once through the one shared
// shutdown path. The core must already be Stopped. The group is killed before
// the leader identity is released, a reap overrun keeps foreground ownership
// until the kernel reports the exit, and a status that could not be consumed is
// recorded (reap_fault) instead of being reported as a successful reap.
teardown :: proc(h: ^Handle) {
	if h.reaped {
		return
	}
	if h.ask != .Start && (h.core.prompted || ending(h.ask) && h.core.thread_bound) &&
	   !h.lost && !h.core.exited && process.leader_pid(&h.child) > 0 {
		process.close_stdin(&h.child)
		end := process.now_ms() + h.limits.grace_ms
		for {
			info := process.inspect_exit(&h.child)
			if info.state != .Running {
				observe_exit(h, info)
				break
			}
			left := process.remaining_ms(end, process.now_ms())
			if left == 0 { break }
			process.sleep_ms(min(left, u64(process.IDLE_SLEEP_MS)))
		}
	}
	known := process.Exit_State.Running
	if h.lost {
		known = .Lost
	} else if h.core.exited {
		known = .Exited
	}
	spawned := process.leader_pid(&h.child) > 0 && h.core.spawns != 0
	policy := process.Policy{grace_ms = h.limits.grace_ms, reap_ms = h.limits.reap_ms}
	obs := process.Observer{ctx = h, event = stop_event, exited = stop_exited}
	res := process.shutdown(&h.child, known, policy, obs)
	if !spawned {
		return
	}
	if res.overrun {
		h.overrun = true
	}
	h.reap_ok = res.reaped
	if res.lost || res.reap_failed {
		h.reap_fault = true
	}
	h.reaped = true
}

// --- outcome ----------------------------------------------------------------------------------------

outcome_error :: proc(h: ^Handle) -> agent.Agent_Error {
	c0 := &h.core
	unknown := c0.unknown
	switch c0.verdict {
	case .Cancelled:
		return make_error(.Cancelled, 0, "cancelled", unknown)
	case .Success:
		return agent.Agent_Error{}
	case .Pending, .Failed:
	}
	switch c0.reason {
	case .Transport:
		return make_error(.Transport, h.fail_code, "transport failure", unknown)
	case .Process:
		return make_error(.Process, h.fail_code, "child exited or failed to start", unknown)
	case .Protocol:
		return make_error(.Protocol, h.fail_code, "protocol violation", unknown)
	case .Rpc:
		return make_error(.Codex, h.fail_code, "Codex reported an error", unknown)
	case .Limits:
		err := agent.model_error()
		switch h.fail_code {
		case LIMITS_REFUSED: err = agent.limits_error({.Tools}, {}, false)
		case LIMITS_UNPROVEN: err = agent.limits_error({}, {.Tools}, false)
		}
		err.unknown_outcome = unknown
		return err
	case .Unsupported:
		return make_error(.UnsupportedCapability, 0, "tool activity is not available", unknown)
	case .Memory:
		return agent.Agent_Error{kind = .OutOfMemory, unknown_outcome = unknown}
	case .Cancelled:
		return make_error(.Cancelled, 0, "cancelled", unknown)
	case .Internal, .None:
	}
	return make_error(.Internal, 0, "internal driver failure", unknown)
}

// --- prompt -----------------------------------------------------------------------------------------

prompt_turn :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.busy || h.core.prompted || attempt != 1 || h.core.phase != .Ready {
		return agent.Turn_Result{}, make_error(.Internal, 0, "invalid session handle")
	}
	h.busy = true
	defer h.busy = false
	h.cancel = cancel
	h.sink = sink
	defer {
		h.cancel = {}
		h.sink = {}
	}
	if cancel_requested(cancel) {
		request_cancel(h)
		return agent.Turn_Result{}, make_error(.Cancelled, 0, "cancelled")
	}
	if e := validate_turn(input, h.cwd_s, h.limits.frame_bytes, scratch); e.kind != .None {
		return agent.Turn_Result{}, e
	}
	model := h.model
	if input.model_override != "" {
		model = input.model_override
	}
	effort := h.effort
	if input.effort_override != .Unset {
		effort = input.effort_override
	}
	vendor_id: string
	if h.ask == .Create || h.ask == .Resume {
		ok: bool
		vendor_id, ok = agent.dup_string(h.thread_id, scratch)
		if !ok { return {}, {kind = .OutOfMemory} }
	}
	// Encode before any state change: an invalid or oversize request writes
	// no turn byte and leaves the session untouched.
	start := h.outbox.n
	if len(input.images) != 0 {
		size, fits := turn_frame_size(h.thread_id, h.system_prompt, model, effort, input, h.limits.frame_bytes)
		if !fits {
			return {}, make_error(.InvalidParams, 0, "request exceeds the frame limit")
		}
		// Keep room for control frames while the prompt is in flight.
		if !wb_reserve(&h.outbox, size + 4096) {
			return {}, {kind = .OutOfMemory}
		}
		h.elide.key = "url"
	}
	// A rejected request is removed alone: earlier queued frames and their marks
	// stay consistent with the outbox.
	if !build_turn_start(&h.outbox, h.thread_id, h.system_prompt, model, effort, input) {
		wb_truncate(&h.outbox, start)
		return agent.Turn_Result{}, agent.Agent_Error{kind = .OutOfMemory}
	}
	if u64(h.outbox.n - start) > h.limits.frame_bytes {
		wb_truncate(&h.outbox, start)
		return agent.Turn_Result{}, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	if enabled, _ := core_step(&h.core, .Prompt_Begin); !enabled {
		wb_truncate(&h.outbox, start)
		return agent.Turn_Result{}, make_error(.Internal, 0, "invalid session handle")
	}
	if !enqueue_frame(h, start, .Sent_Turn, true) {
		step(h, .Decide)
		return agent.Turn_Result{}, agent.tool_ledger_error(&h.tools, outcome_error(h))
	}

	pump(h, process.now_ms() + h.limits.turn_ms, false)

	// Cancellation is checked once more before anything is committed.
	if cancel_requested(cancel) {
		request_cancel(h)
	}
	if h.core.phase != .Stopped {
		fault(h, .Internal, 0)
	}
	step(h, .Decide)
	if h.steer.uncertain {
		return {}, agent.tool_ledger_error(&h.tools, make_error(.Transport, h.fail_code, "steer outcome unavailable", true))
	}
	if h.core.verdict != .Success {
		return agent.Turn_Result{}, agent.tool_ledger_error(&h.tools, outcome_error(h))
	}
	result.tools = h.tools.counts
	result.unproven = h.unproven
	result.stop_reason = "end_turn"
	result.vendor_session_id = vendor_id
	if h.have_usage {
		result.usage = h.last_usage
	}
	return result, agent.Agent_Error{}
}
