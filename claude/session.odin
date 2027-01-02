package claude

// One prompt attempt: spawn, multiplex stdin/stdout/status in a single
// foreground loop, stop and reap the whole process group, then decide the
// outcome. No threads, no detached waiters.

import "core:c"
import "core:mem"

import "../agent"
import "../process"
import "../wire"

READ_CHUNK :: 16 * 1024
WRITE_CHUNK :: 64 * 1024
DRAIN_READS :: 32

prompt_turn :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.busy {
		return agent.Turn_Result{}, make_error(.Internal, 0, "invalid session handle")
	}
	wire.wipe_string(h.observed_id)
	h.observed_id = ""
	h.busy = true
	defer h.busy = false
	if cancel_requested(cancel) {
		return agent.Turn_Result{}, make_error(.Cancelled, 0, "cancelled")
	}
	if e := validate_input(input); e.kind != .None {
		return agent.Turn_Result{}, e
	}
	model := h.model
	if input.model_override != "" {
		// A turn override can never change an authorized fixed-effort model.
		if h.effort == .Medium && input.model_override != h.model {
			return agent.Turn_Result{}, make_error(.InvalidParams, 0, "model override conflicts with medium effort")
		}
		model = input.model_override
	}
	req, rerr := build_request(h, input, scratch)
	if rerr.kind != .None {
		return agent.Turn_Result{}, rerr
	}
	defer mem.zero_explicit(raw_data(req), len(req))
	argv, aerr := build_argv(h, model, scratch)
	if aerr.kind != .None {
		return agent.Turn_Result{}, aerr
	}
	return run_attempt(h, req, argv, model, attempt, sink, cancel, scratch)
}

@(private = "file")
setup_failure :: proc(r: ^Run, errno: c.int) -> (agent.Turn_Result, agent.Agent_Error) {
	transient := errno == process.EMFILE || errno == process.ENFILE || errno == process.EAGAIN || errno == process.ENOMEM || errno == process.EINTR
	if transient {
		life_apply(r, .Setup_Fail)
	} else {
		life_apply(r, .Spawn_Fail)
	}
	life_apply(r, .Finish)
	retryable := transient && r.life.retryable
	return agent.Turn_Result{}, make_error(.Transport, i64(errno), "child setup failed", false, retryable)
}

@(private = "file")
cancelled_before_spawn :: proc(r: ^Run) -> (agent.Turn_Result, agent.Agent_Error) {
	life_apply(r, .Cancel)
	life_apply(r, .Finish)
	return agent.Turn_Result{}, make_error(.Cancelled, 0, "cancelled")
}

run_attempt :: proc(h: ^Handle, req: []u8, argv: [^]cstring, model: string, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	r, r_err := new(Run, scratch)
	if r_err != nil {
		return agent.Turn_Result{}, make_error(.OutOfMemory, 0, "")
	}
	r.h = h
	r.scratch = scratch
	r.sink = sink
	r.cancel = cancel
	r.req = req
	r.selected_model = model
	process.child_init(&r.child)
	life_apply(r, .Init)

	wire.wipe_arena_init(&r.arena, scratch)
	defer wire.wipe_arena_destroy(&r.arena)
	r.arena_alloc = wire.wipe_arena_allocator(&r.arena)
	frame, f_err := make([dynamic]u8, 0, 4096, scratch)
	text, t_err := make([dynamic]u8, 0, 0, scratch)
	snap, s_err := make([dynamic]u8, 0, 0, scratch)
	if f_err != nil || t_err != nil || s_err != nil {
		return agent.Turn_Result{}, make_error(.OutOfMemory, 0, "")
	}
	r.frame = frame
	r.text = text
	r.snap = snap
	defer wire.wipe_dynamic(&r.frame)
	defer wire.wipe_dynamic(&r.text)
	defer wire.wipe_dynamic(&r.snap)
	agent.tool_ledger_init(&r.tools, scratch)
	defer agent.tool_ledger_destroy(&r.tools)

	r.deadline_ms = now_of(h) + h.limits.timeout_ms

	if cancel_requested(cancel) {
		return cancelled_before_spawn(r)
	}
	if h.setup_hook != nil {
		if e := h.setup_hook(h.hook_ctx, attempt); e != 0 {
			return setup_failure(r, e)
		}
	}
	// Launch is transactional inside process: pipes, a recheck of the token
	// immediately before spawn, and a private group. On any failure no end and
	// no child remains. On success r.child owns everything until cleanup_child.
	spec := process.Launch_Spec{exe = h.exe, argv = argv, envp = h.envp, cwd = h.cwd}
	launched := process.launch(&r.child, spec, launch_cancelled, r)
	switch launched.stage {
	case .None:
	case .Setup:
		return setup_failure(r, launched.err)
	case .Cancelled:
		return cancelled_before_spawn(r)
	case .Spawn:
		life_apply(r, .Spawn_Fail)
		life_apply(r, .Finish)
		return agent.Turn_Result{}, make_error(.Process, i64(launched.err), "child spawn failed")
	}
	life_apply(r, .Spawn)
	if h.spawn_hook != nil {
		h.spawn_hook(h.hook_ctx, process.leader_pid(&r.child))
	}

	pump(r)
	cleanup_child(r)
	result, err = decide(r)
	err = agent.tool_ledger_error(&r.tools, err)
	if err.kind == .None {
		result.tools = r.tools.counts
		result.unproven = r.unproven
		if h.conversation != .Ephemeral {h.observed_id = r.session_id}
	} else {
		// A failed turn returns nothing, so the retained answer text is wiped.
		wire.wipe_string(r.result_text)
		if h.conversation != .Ephemeral {wire.wipe_string(r.session_id)}
	}
	return result, err
}

// launch_cancelled is the last cancellation check before the child exists.
@(private = "file")
launch_cancelled :: proc(ctx: rawptr) -> bool {
	r := (^Run)(ctx)
	return cancel_requested(r.cancel)
}

// mark_exited records the observed leader exit through the lifecycle.
@(private = "file")
mark_exited :: proc(r: ^Run, clean: bool) {
	if r.exited {
		return
	}
	r.exited = true
	if clean {
		life_apply(r, .Exit_Ok)
	} else {
		life_apply(r, .Exit_Bad)
	}
}

@(private = "file")
check_exit :: proc(r: ^Run) -> (lost: bool) {
	info := process.inspect_exit(&r.child)
	switch info.state {
	case .Running:
		return false
	case .Exited:
		mark_exited(r, info.clean)
		return false
	case .Lost:
		r.lost = true
		mark_exited(r, false)
		return true
	}
	return false
}

@(private = "file")
Read_Status :: enum u8 {
	Data, // bytes were read and fed
	Again, // nothing buffered right now
	Closed, // EOF; the pipe is closed
	Failed, // a failure is latched
}

// read_once performs one bounded read (process retries EINTR within its
// budget) so a signal can never truncate the post-exit drain.
@(private = "file")
read_once :: proc(r: ^Run, buf: []u8) -> Read_Status {
	n, status, e := process.read_some(&r.child, buf)
	switch status {
	case .Progress:
		feed(r, buf[:n])
		if r.failed {
			return .Failed
		}
		return .Data
	case .Eof:
		process.close_stdout(&r.child)
		reject_tail(r)
		if r.failed {
			return .Failed
		}
		return .Closed
	case .Would_Block, .Interrupted:
		return .Again
	case .Broken_Pipe, .Failed:
		latch(r, .Transport, i64(e), "stdout read failed", .Fault)
		return .Failed
	}
	return .Failed
}

// reject_tail fails the attempt when stdout ended inside a line. It runs at
// EOF and, for pipes a descendant keeps open, after the final drain.
@(private = "file")
reject_tail :: proc(r: ^Run) {
	if len(r.frame) > 0 && !r.failed {
		protocol(r, P_UNTERMINATED, "unterminated stdout tail")
	}
}

@(private = "file")
write_once :: proc(r: ^Run) {
	if !process.stdin_open(&r.child) {
		return
	}
	if r.failed || r.life.phase == .Result_Pending {
		process.close_stdin(&r.child)
		return
	}
	if r.req_off < len(r.req) {
		chunk := r.req[r.req_off:][:min(len(r.req) - r.req_off, WRITE_CHUNK)]
		n, status, e := process.write_some(&r.child, chunk)
		switch status {
		case .Progress:
			r.req_off += n
			life_apply(r, .Write)
		case .Broken_Pipe:
			r.stdin_broken = true
			process.close_stdin(&r.child)
			return
		case .Would_Block, .Interrupted:
		case .Failed, .Eof:
			latch(r, .Transport, i64(e), "stdin write failed", .Fault)
			return
		}
	}
	if r.req_off == len(r.req) {
		process.close_stdin(&r.child)
		r.write_done = true
		life_apply(r, .Submit_Done)
	}
}

// drain_available reads whatever is already buffered after the leader exits.
// Reaching EAGAIN with a partial line buffered means a descendant holds the
// pipe open behind an unterminated tail: that is a protocol failure, exactly
// as at EOF. A pipe that is still producing after the bounded drain is one
// too, so output can never be silently left unread.
@(private = "file")
drain_available :: proc(r: ^Run) {
	buf: [READ_CHUNK]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	for _ in 0 ..< DRAIN_READS {
		if !process.stdout_open(&r.child) || r.failed {
			return
		}
		if poll_cancel(r) {
			return
		}
		if read_once(r, buf[:]) != .Data {
			reject_tail(r)
			return
		}
	}
	if !r.failed && process.stdout_open(&r.child) {
		protocol(r, P_OUTPUT_AFTER_EXIT, "stdout still producing after child exit")
	}
}

// pump is the single foreground loop. It returns when the child has exited or
// a failure has been latched; cleanup_child then finishes the job.
pump :: proc(r: ^Run) {
	h := r.h
	buf: [READ_CHUNK]u8
	defer mem.zero_explicit(raw_data(buf[:]), len(buf))
	for {
		if r.failed {
			return
		}
		now := now_of(h)
		if cancel_requested(r.cancel) {
			latch(r, .Cancelled, 0, "cancelled", .Cancel)
			return
		}
		// Exit status is polled before any budget is judged, so a child that
		// already exited cleanly is never reported as a timeout.
		if check_exit(r) {
			latch(r, .Transport, process.ECHILD, "child status unavailable", .Fault)
			return
		}
		if r.exited {
			drain_available(r)
			return
		}
		if now >= r.deadline_ms {
			latch(r, .Transport, process.ETIMEDOUT, "attempt deadline exceeded", .Deadline)
			return
		}
		if r.result_seen && r.grace_end_ms == 0 {
			r.grace_end_ms = now + h.limits.grace_ms
		}
		if r.result_seen && now >= r.grace_end_ms {
			latch(r, .Process, process.ETIMEDOUT, "child did not exit after result", .Fault)
			return
		}

		timeout := min(u64(process.POLL_SLICE_MS), process.remaining_ms(r.deadline_ms, now))
		if r.result_seen {
			timeout = min(timeout, process.remaining_ms(r.grace_end_ms, now))
		}
		ready := process.wait_ready(&r.child, process.stdin_open(&r.child), process.stdout_open(&r.child), timeout)
		if ready.failed {
			latch(r, .Transport, i64(ready.err), "poll failed", .Fault)
			return
		}
		if ready.stdout_ready {
			_ = read_once(r, buf[:])
		}
		if ready.stdin_ready && !r.failed {
			write_once(r)
		}
	}
}

// stop_event maps each actual cleanup operation, in execution order, to the
// lifecycle transition that models it. It decides nothing.
@(private = "file")
stop_event :: proc(ctx: rawptr, ev: process.Stop_Event) {
	r := (^Run)(ctx)
	switch ev {
	case .Term:
		life_apply(r, .Term)
	case .Kill:
		life_apply(r, .Kill)
	case .Overrun:
		r.overrun = true
		life_apply(r, .Overrun)
	case .Close_Pipes:
		life_apply(r, .Close_Pipes)
	case .Residual_Kill:
		// A real group signal. When escalation already killed the group the
		// model already holds it (a second Kill is not a lifecycle change).
		if !r.life.group_killed {
			life_apply(r, .Kill)
		}
	case .Reap:
		life_apply(r, .Reap)
	case .Reap_Failed, .Release_Lost:
		// No status was consumed: a release, never a reap, and never a success.
		life_apply(r, .Release)
	}
}

// stop_exited records an exit that shutdown itself observed.
@(private = "file")
stop_exited :: proc(ctx: rawptr, info: process.Exit_Info) {
	r := (^Run)(ctx)
	if info.state == .Lost {
		r.lost = true
	}
	mark_exited(r, info.state == .Exited && info.clean)
}

// cleanup_child releases every per-child resource and reaps the leader through
// the one shared shutdown path. Foreground ownership is kept until the kernel
// reports the exit; the stop is never retried after an uncertain result.
cleanup_child :: proc(r: ^Run) {
	h := r.h
	known := process.Exit_State.Running
	if r.lost {
		known = .Lost
	} else if r.exited {
		known = .Exited
	}
	policy := process.Policy{grace_ms = h.limits.grace_ms, reap_ms = h.limits.reap_ms, clock = h.clock, clock_ctx = h.clock_ctx}
	obs := process.Observer{ctx = r, event = stop_event, exited = stop_exited}
	res := process.shutdown(&r.child, known, policy, obs)
	r.reaped_ok = res.reaped
	if res.lost || res.reap_failed {
		// Recorded whatever the turn outcome is, so close can report it
		// without replacing a primary error.
		h.reap_fault = true
	}
	r.exit_code = res.code
	r.exit_clean = res.clean
	if res.overrun {
		r.overrun = true
	}
}

// decide turns the final state into the attempt outcome.
decide :: proc(r: ^Run) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	unknown := r.life.written && !r.life.known
	fail :: proc(r: ^Run, kind: agent.Error_Kind, code: i64, msg: string, unknown: bool) -> (agent.Turn_Result, agent.Agent_Error) {
		life_apply(r, .Finish)
		if r.overrun {
			r.h.cleanup_fault = true
		}
		return agent.Turn_Result{}, make_error(kind, code, msg, unknown)
	}

	if r.failed {
		return fail(r, r.failure.kind, r.failure.code, r.failure.msg, unknown)
	}
	if !r.reaped_ok {
		return fail(r, .Transport, process.ECHILD, "child status unavailable", unknown)
	}
	if !r.exit_clean {
		return fail(r, .Process, r.exit_code, "child exited abnormally", unknown)
	}
	if r.stdin_broken || !r.write_done {
		return fail(r, .Transport, process.EPIPE, "child closed stdin early", unknown)
	}
	if !r.result_seen {
		return fail(r, .Protocol, P_MISSING_RESULT, "missing terminal result", unknown)
	}

	answer: string
	switch r.answer_src {
	case .None:
		return fail(r, .EmptyResponse, 0, "empty response", false)
	case .Result:
		answer = r.result_text
	case .Snapshot:
		answer = string(r.snap[:])
	case .Deltas:
		answer = string(r.text[:])
	}
	if cancel_requested(r.cancel) {
		latch(r, .Cancelled, 0, "cancelled", .Cancel)
		return fail(r, .Cancelled, 0, "cancelled", false)
	}
	if r.overrun {
		life_apply(r, .Finish)
		return agent.Turn_Result{}, make_error(.CloseTimeout, 0, "child reap exceeded its budget")
	}
	if r.sink.emit != nil && !r.sink.emit(r.sink.ctx, agent.Event{kind = .ResponseSnapshot, text = answer}) {
		latch(r, .Cancelled, 0, "event sink stopped", .Cancel)
		return fail(r, .Cancelled, 0, "event sink stopped", false)
	}
	if cancel_requested(r.cancel) {
		// Cancellation observed after the snapshot was delivered: the
		// lifecycle must record it, or Finish would count the turn a success.
		latch(r, .Cancelled, 0, "cancelled", .Cancel)
		return fail(r, .Cancelled, 0, "cancelled", false)
	}
	life_apply(r, .Finish)
	if !r.life.success {
		return agent.Turn_Result{}, make_error(.Internal, 0, "lifecycle rejected the result")
	}

	// The result text, session id and stop reason are already turn-scratch
	// copies (retain_string) that outlive close; only text still living in a
	// wiped working buffer needs a fresh copy. No second copy of the result
	// text is left behind.
	out_text := answer
	if r.answer_src != .Result {
		copy_s, ok := agent.dup_string(answer, r.scratch)
		if !ok {
			return agent.Turn_Result{}, make_error(.OutOfMemory, 0, "")
		}
		out_text = copy_s
	}
	result.result_text = out_text
	result.vendor_session_id = r.session_id
	result.stop_reason = r.stop_reason
	if r.have_final {
		result.usage = r.final_usage
	} else if r.have_last {
		result.usage = r.last_usage
	}
	return result, agent.Agent_Error{}
}
