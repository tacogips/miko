package claude

// One prompt attempt: spawn, multiplex stdin/stdout/status in a single
// foreground loop, stop and reap the whole process group, then decide the
// outcome. No threads, no detached waiters.

import "core:c"
import "core:mem"

import "../agent"

READ_CHUNK :: 16 * 1024
WRITE_CHUNK :: 64 * 1024
POLL_SLICE_MS :: 20
DRAIN_READS :: 32

prompt_turn :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.busy {
		return agent.Turn_Result{}, make_error(.Internal, 0, "invalid session handle")
	}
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
close_pair :: proc(a, b: ^c.int) {
	close_fd(a)
	close_fd(b)
}

@(private = "file")
setup_failure :: proc(r: ^Run, errno: c.int) -> (agent.Turn_Result, agent.Agent_Error) {
	transient := errno == EMFILE || errno == ENFILE || errno == EAGAIN || errno == ENOMEM || errno == EINTR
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
	r.in_wr = -1
	r.out_rd = -1
	life_apply(r, .Init)

	wipe_arena_init(&r.arena, scratch)
	defer wipe_arena_destroy(&r.arena)
	r.arena_alloc = wipe_arena_allocator(&r.arena)
	frame, f_err := make([dynamic]u8, 0, 4096, scratch)
	text, t_err := make([dynamic]u8, 0, 0, scratch)
	snap, s_err := make([dynamic]u8, 0, 0, scratch)
	if f_err != nil || t_err != nil || s_err != nil {
		return agent.Turn_Result{}, make_error(.OutOfMemory, 0, "")
	}
	r.frame = frame
	r.text = text
	r.snap = snap
	defer wipe_dynamic(&r.frame)
	defer wipe_dynamic(&r.text)
	defer wipe_dynamic(&r.snap)

	r.deadline_ms = now_of(h) + h.limits.timeout_ms

	if cancel_requested(cancel) {
		return cancelled_before_spawn(r)
	}
	if h.setup_hook != nil {
		if e := h.setup_hook(h.hook_ctx, attempt); e != 0 {
			return setup_failure(r, e)
		}
	}
	in_rd, in_wr, e1 := make_pipe()
	if e1 != 0 {
		return setup_failure(r, e1)
	}
	out_rd, out_wr, e2 := make_pipe()
	if e2 != 0 {
		a, b := in_rd, in_wr
		close_pair(&a, &b)
		return setup_failure(r, e2)
	}
	if c_fcntl(in_wr, F_SETNOSIGPIPE, c.int(1)) != 0 || !set_nonblock(in_wr) || !set_nonblock(out_rd) {
		e := sys_errno()
		a, b, c2, d := in_rd, in_wr, out_rd, out_wr
		close_pair(&a, &b)
		close_pair(&c2, &d)
		return setup_failure(r, e)
	}
	if cancel_requested(cancel) {
		a, b, c2, d := in_rd, in_wr, out_rd, out_wr
		close_pair(&a, &b)
		close_pair(&c2, &d)
		return cancelled_before_spawn(r)
	}
	pid, serr := spawn_child(h.exe, argv, h.envp, h.cwd, in_rd, out_wr)
	a, d := in_rd, out_wr
	close_pair(&a, &d) // the child's ends never stay open in the parent
	if serr != 0 {
		b, c2 := in_wr, out_rd
		close_pair(&b, &c2)
		life_apply(r, .Spawn_Fail)
		life_apply(r, .Finish)
		return agent.Turn_Result{}, make_error(.Process, i64(serr), "child spawn failed")
	}
	r.pid = pid
	r.in_wr = in_wr
	r.out_rd = out_rd
	life_apply(r, .Spawn)

	pump(r)
	cleanup_child(r)
	result, err = decide(r)
	if err.kind != .None {
		// A failed turn returns nothing, so the retained answer text is wiped.
		wipe_string(r.result_text)
	}
	return result, err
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
	state, clean := poll_exit(r.pid)
	switch state {
	case .Running:
		return false
	case .Exited:
		mark_exited(r, clean)
		return false
	case .Lost:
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

// read_once performs one read, retrying EINTR so a signal can never truncate
// the post-exit drain.
@(private = "file")
read_once :: proc(r: ^Run, buf: []u8) -> Read_Status {
	n: int
	e: c.int
	for {
		n = c_read(r.out_rd, raw_data(buf), uint(len(buf)))
		if n >= 0 {
			break
		}
		e = sys_errno()
		if e != EINTR {
			break
		}
	}
	if n > 0 {
		feed(r, buf[:n])
		if r.failed {
			return .Failed
		}
		return .Data
	}
	if n == 0 {
		close_fd(&r.out_rd)
		reject_tail(r)
		if r.failed {
			return .Failed
		}
		return .Closed
	}
	if e == EAGAIN {
		return .Again
	}
	latch(r, .Transport, i64(e), "stdout read failed", .Fault)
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
	if r.in_wr < 0 {
		return
	}
	if r.failed || r.life.phase == .Result_Pending {
		close_fd(&r.in_wr)
		return
	}
	if r.req_off < len(r.req) {
		chunk := min(len(r.req) - r.req_off, WRITE_CHUNK)
		n, e := write_nosigpipe(r.in_wr, &r.req[r.req_off], chunk)
		if n > 0 {
			r.req_off += n
			life_apply(r, .Write)
		} else if e == EPIPE {
			r.stdin_broken = true
			close_fd(&r.in_wr)
			return
		} else if e != EAGAIN && e != EINTR && e != 0 {
			latch(r, .Transport, i64(e), "stdin write failed", .Fault)
			return
		}
	}
	if r.req_off == len(r.req) {
		close_fd(&r.in_wr)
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
	for _ in 0 ..< DRAIN_READS {
		if r.out_rd < 0 || r.failed {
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
	if !r.failed && r.out_rd >= 0 {
		protocol(r, P_OUTPUT_AFTER_EXIT, "stdout still producing after child exit")
	}
}

// pump is the single foreground loop. It returns when the child has exited or
// a failure has been latched; cleanup_child then finishes the job.
pump :: proc(r: ^Run) {
	h := r.h
	buf: [READ_CHUNK]u8
	fds: [2]Pollfd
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
			latch(r, .Transport, ECHILD, "child status unavailable", .Fault)
			return
		}
		if r.exited {
			drain_available(r)
			return
		}
		if now >= r.deadline_ms {
			latch(r, .Transport, ETIMEDOUT, "attempt deadline exceeded", .Deadline)
			return
		}
		if r.result_seen && r.grace_end_ms == 0 {
			r.grace_end_ms = now + h.limits.grace_ms
		}
		if r.result_seen && now >= r.grace_end_ms {
			latch(r, .Process, ETIMEDOUT, "child did not exit after result", .Fault)
			return
		}

		n := 0
		in_slot, out_slot := -1, -1
		if r.in_wr >= 0 {
			fds[n] = Pollfd{fd = r.in_wr, events = POLLOUT}
			in_slot = n
			n += 1
		}
		if r.out_rd >= 0 {
			fds[n] = Pollfd{fd = r.out_rd, events = POLLIN}
			out_slot = n
			n += 1
		}
		timeout := u64(POLL_SLICE_MS)
		if n == 0 {
			timeout = 5
		}
		timeout = min(timeout, remaining_ms(r.deadline_ms, now))
		if r.result_seen {
			timeout = min(timeout, remaining_ms(r.grace_end_ms, now))
		}
		pr := c_poll(raw_data(fds[:]), c.uint(n), c.int(timeout))
		if pr < 0 {
			if e := sys_errno(); e != EINTR {
				latch(r, .Transport, i64(e), "poll failed", .Fault)
				return
			}
			continue
		}
		if pr == 0 {
			continue
		}
		if out_slot >= 0 && fds[out_slot].revents & (POLLIN | POLLHUP | POLLERR) != 0 {
			_ = read_once(r, buf[:])
		}
		if in_slot >= 0 && !r.failed && fds[in_slot].revents != 0 {
			write_once(r)
		}
	}
}

// stop_child runs the graceful-then-forced stop for a live leader.
@(private = "file")
stop_child :: proc(r: ^Run) {
	h := r.h
	signal_group(r.pid, SIGTERM)
	life_apply(r, .Term)
	start := now_of(h)
	for !r.exited {
		if check_exit(r) {
			break
		}
		if r.exited || now_of(h) - start >= h.limits.grace_ms {
			break
		}
		sleep_ms(5)
	}
	if r.exited {
		return
	}
	signal_group(r.pid, SIGKILL)
	life_apply(r, .Kill)
	start = now_of(h)
	for !r.exited {
		if check_exit(r) {
			break
		}
		if r.exited || now_of(h) - start >= h.limits.reap_ms {
			break
		}
		sleep_ms(5)
	}
	if r.exited {
		return
	}
	// Reap budget exceeded: latch the fault and keep ownership until the
	// kernel reports the exit. SIGKILL cannot be ignored, so this ends.
	r.overrun = true
	life_apply(r, .Overrun)
	for !r.exited {
		signal_group(r.pid, SIGKILL)
		if check_exit(r) {
			break
		}
		sleep_ms(10)
	}
}

// cleanup_child releases every per-child resource and reaps the leader.
cleanup_child :: proc(r: ^Run) {
	close_fd(&r.in_wr)
	if r.pid > 0 {
		if !r.exited {
			stop_child(r)
		}
		close_fd(&r.out_rd)
		life_apply(r, .Close_Pipes)
		// Residual group members (for example a descendant holding stdout)
		// die before the leader identity is released by waitpid.
		signal_group(r.pid, SIGKILL)
		if !r.life.group_killed {
			life_apply(r, .Kill)
		}
		r.status, r.reaped_ok = reap_child(r.pid)
		life_apply(r, .Reap)
	}
	close_fd(&r.out_rd)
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
		return fail(r, .Transport, ECHILD, "child status unavailable", unknown)
	}
	code, clean := decode_status(r.status)
	if !clean {
		return fail(r, .Process, code, "child exited abnormally", unknown)
	}
	if r.stdin_broken || !r.write_done {
		return fail(r, .Transport, EPIPE, "child closed stdin early", unknown)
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
		copy_s, ok := clone_str(answer, r.scratch)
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
