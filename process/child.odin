package process

// One child process with a pair of parent pipe ends. A Child is a caller-owned,
// address-stable record passed by pointer; the driver embeds it and never keeps
// a second owning copy of the pid or a descriptor. PID, descriptor mutation,
// file actions, signal masks, errno capture and status decoding stay in this
// package. Cleanup is transactional and single-owner: shutdown() releases every
// resource exactly once and leaves the record invalid, so repeated cleanup can
// never close a reused descriptor or signal a reused group.

import "core:c"

Child :: struct {
	pid:    c.int, // 0 when no child is owned
	in_wr:  c.int, // parent end of the child's stdin, -1 when closed
	out_rd: c.int, // parent end of the child's stdout, -1 when closed
}

// child_init leaves every end invalid and no child owned.
child_init :: proc(ch: ^Child) {
	ch.pid = 0
	ch.in_wr = -1
	ch.out_rd = -1
}

// leader_pid is observational (test hooks, diagnostics). It confers no
// ownership and is 0 after the child was released.
leader_pid :: proc(ch: ^Child) -> c.int {
	return ch.pid
}

stdin_open :: proc(ch: ^Child) -> bool {
	return ch.in_wr >= 0
}

stdout_open :: proc(ch: ^Child) -> bool {
	return ch.out_rd >= 0
}

close_stdin :: proc(ch: ^Child) {
	close_raw(&ch.in_wr)
}

close_stdout :: proc(ch: ^Child) {
	close_raw(&ch.out_rd)
}

// --- launch ----------------------------------------------------------------

Stderr_Mode :: enum u8 {Discard, Merge}

Launch_Spec :: struct {
	exe:   cstring,
	argv:  [^]cstring, // NULL terminated
	envp:  [^]cstring, // NULL terminated
	cwd:   cstring,
	stderr: Stderr_Mode,
}

Launch_Stage :: enum u8 {
	None, // launched
	Setup, // pipe or descriptor setup failed (err is the errno)
	Cancelled, // the recheck before spawn refused
	Spawn, // posix_spawn failed (err is its code)
}

Launch_Result :: struct {
	stage: Launch_Stage,
	err:   c.int,
}

Cancel_Check :: #type proc(ctx: rawptr) -> bool

// launch creates two close-on-exec pipes above stdio, makes the parent ends
// nonblocking and SIGPIPE-free, rechecks cancellation immediately before the
// spawn and spawns directly in a private process group with only the intended
// stdio. The child's ends are closed in the parent at once. Failure before or
// during spawn closes every acquired end exactly once and leaves ch invalid.
launch :: proc(ch: ^Child, spec: Launch_Spec, cancelled: Cancel_Check = nil, ctx: rawptr = nil) -> Launch_Result {
	child_init(ch)
	in_rd, in_wr, e1 := make_pipe()
	if e1 != 0 {
		return Launch_Result{.Setup, e1}
	}
	out_rd, out_wr, e2 := make_pipe()
	if e2 != 0 {
		close_raw(&in_rd)
		close_raw(&in_wr)
		return Launch_Result{.Setup, e2}
	}
	if c_fcntl(in_wr, F_SETNOSIGPIPE, c.int(1)) != 0 || !set_nonblock(in_wr) || !set_nonblock(out_rd) {
		e := sys_errno()
		close_raw(&in_rd)
		close_raw(&in_wr)
		close_raw(&out_rd)
		close_raw(&out_wr)
		return Launch_Result{.Setup, e}
	}
	if cancelled != nil && cancelled(ctx) {
		close_raw(&in_rd)
		close_raw(&in_wr)
		close_raw(&out_rd)
		close_raw(&out_wr)
		return Launch_Result{.Cancelled, 0}
	}
	pid, serr := spawn_child(spec.exe, spec.argv, spec.envp, spec.cwd, in_rd, out_wr, spec.stderr)
	close_raw(&in_rd) // the child's ends never stay open in the parent
	close_raw(&out_wr)
	if serr != 0 {
		close_raw(&in_wr)
		close_raw(&out_rd)
		return Launch_Result{.Spawn, serr}
	}
	ch.pid = pid
	ch.in_wr = in_wr
	ch.out_rd = out_rd
	return Launch_Result{}
}

// --- nonblocking I/O ---------------------------------------------------------

Io_Status :: enum u8 {
	Progress, // n > 0 bytes moved
	Would_Block, // nothing now
	Interrupted, // the retry budget was spent on EINTR
	Eof, // read: the writer closed (or this end is closed)
	Broken_Pipe, // write: the reader is gone (or this end is closed)
	Failed, // err holds the captured errno
}

READ_RETRIES :: 8

// read_some performs one nonblocking read, retrying EINTR a bounded number of
// times. It never closes the descriptor; EOF is reported, not inferred.
read_some :: proc(ch: ^Child, buf: []u8) -> (n: int, status: Io_Status, err: c.int) {
	if ch.out_rd < 0 {
		return 0, .Eof, 0
	}
	if len(buf) == 0 {
		return 0, .Would_Block, 0
	}
	for _ in 0 ..< READ_RETRIES {
		r := c_read(ch.out_rd, raw_data(buf), uint(len(buf)))
		if r > 0 {
			return r, .Progress, 0
		}
		if r == 0 {
			return 0, .Eof, 0
		}
		e := sys_errno()
		if e == EINTR {
			continue
		}
		if e == EAGAIN {
			return 0, .Would_Block, 0
		}
		return 0, .Failed, e
	}
	return 0, .Interrupted, EINTR
}

// write_some performs one nonblocking write. Only a positive count is
// progress; callers advance offsets by n only.
write_some :: proc(ch: ^Child, data: []u8) -> (n: int, status: Io_Status, err: c.int) {
	if ch.in_wr < 0 {
		return 0, .Broken_Pipe, EPIPE
	}
	if len(data) == 0 {
		return 0, .Would_Block, 0
	}
	r := c_write(ch.in_wr, raw_data(data), uint(len(data)))
	if r > 0 {
		return r, .Progress, 0
	}
	if r == 0 {
		return 0, .Would_Block, 0
	}
	e := sys_errno()
	switch e {
	case EINTR:
		return 0, .Interrupted, e
	case EAGAIN:
		return 0, .Would_Block, 0
	case EPIPE:
		return 0, .Broken_Pipe, e
	}
	return 0, .Failed, e
}

Ready :: struct {
	stdin_ready:  bool, // the write end reported any event
	stdout_ready: bool, // data, hangup or error on the read end
	interrupted:  bool, // the wait was cut short by a signal
	failed:       bool, // err holds the captured errno
	err:          c.int,
}

// wait_ready waits at most one poll slice for the requested ends. With no end
// of interest it only sleeps, so a loop never spins.
wait_ready :: proc(ch: ^Child, want_in, want_out: bool, timeout_ms: u64) -> (r: Ready) {
	fds: [2]Pollfd
	n := 0
	in_slot, out_slot := -1, -1
	if want_in && ch.in_wr >= 0 {
		fds[n] = Pollfd{fd = ch.in_wr, events = POLLOUT}
		in_slot = n
		n += 1
	}
	if want_out && ch.out_rd >= 0 {
		fds[n] = Pollfd{fd = ch.out_rd, events = POLLIN}
		out_slot = n
		n += 1
	}
	timeout := min(timeout_ms, u64(POLL_SLICE_MS))
	if n == 0 {
		sleep_ms(min(timeout, u64(IDLE_SLEEP_MS)))
		return
	}
	pr := c_poll(raw_data(fds[:]), c.uint(n), c.int(timeout))
	if pr < 0 {
		e := sys_errno()
		if e == EINTR {
			r.interrupted = true
		} else {
			r.failed = true
			r.err = e
		}
		return
	}
	if pr == 0 {
		return
	}
	if out_slot >= 0 && fds[out_slot].revents & (POLLIN | POLLHUP | POLLERR) != 0 {
		r.stdout_ready = true
	}
	if in_slot >= 0 && fds[in_slot].revents != 0 {
		r.stdin_ready = true
	}
	return
}

// --- exit observation ----------------------------------------------------------

Exit_State :: enum u8 {
	Running,
	Exited,
	Lost, // ownership of the leader is confirmed lost
}

Exit_Info :: struct {
	state: Exit_State,
	clean: bool, // exited with status 0
	code:  i64, // exit status, or minus the status of an abnormal termination
	err:   c.int, // the waitid errno behind Lost (ECHILD when confirmed), else 0
}

// inspect_exit observes the leader without consuming its status, so the
// process group identity stays valid until shutdown releases it. A transient
// EINTR is not loss.
inspect_exit :: proc(ch: ^Child) -> Exit_Info {
	if ch.pid <= 0 {
		return Exit_Info{state = .Lost}
	}
	info: Siginfo
	if c_waitid(P_PID, c.uint(ch.pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
		e := sys_errno()
		if e == EINTR {
			return Exit_Info{state = .Running}
		}
		// ECHILD confirms the kernel no longer knows this child. Any other
		// errno leaves the identity unverifiable; either way no signal or wait
		// may use the pid, so both are ownership loss and err says which.
		return Exit_Info{state = .Lost, err = e}
	}
	if info.pid == 0 {
		return Exit_Info{state = .Running}
	}
	if info.code == CLD_EXITED {
		return Exit_Info{state = .Exited, clean = info.status == 0, code = i64(info.status)}
	}
	return Exit_Info{state = .Exited, clean = false, code = -i64(info.status)}
}

// --- shutdown -------------------------------------------------------------------

// Stop_Event is reported only after the physical action happened, one event
// per action: no event stands for work that was not done.
Stop_Event :: enum u8 {
	Term, // group TERM was sent
	Kill, // the escalation group KILL was sent
	Overrun, // the reap budget expired (latched once)
	Close_Pipes, // both parent ends are closed
	Residual_Kill, // the group KILL for descendants was sent
	Reap, // waitpid returned the status
	Reap_Failed, // waitpid failed: the status was not consumed
	Release_Lost, // ownership was lost: released with no wait attempted
}

// Observer receives each actual cleanup operation, in execution order, on the
// calling thread and without allocation. ctx is borrowed for the call only.
// exited runs once, when shutdown itself first observes the leader gone or
// lost (it does not run for an exit the driver reported through `known`).
// It may read already available output, but must not start new work.
Observer :: struct {
	ctx:    rawptr,
	event:  proc(ctx: rawptr, ev: Stop_Event),
	exited: proc(ctx: rawptr, info: Exit_Info),
}

Policy :: struct {
	grace_ms:  u64, // TERM to KILL
	reap_ms:   u64, // KILL to exit observation
	clock:     proc(ctx: rawptr) -> u64, // nil selects the monotonic clock
	clock_ctx: rawptr,
}

Shutdown_Result :: struct {
	overrun: bool, // the reap budget expired (reported once)
	lost:    bool, // ownership was lost: no signal or wait was attempted afterwards
	reaped:  bool, // waitpid consumed the status
	reap_failed: bool, // waitpid on a confirmed exit failed; nothing was consumed
	code:    i64, // decoded status, valid when reaped
	clean:   bool, // exited with status 0, valid when reaped
}

@(private)
Stopper :: struct {
	ch:     ^Child,
	policy: Policy,
	obs:    Observer,
	s:      Stop,
}

@(private)
stopper_now :: proc(st: ^Stopper) -> u64 {
	if st.policy.clock != nil {
		return st.policy.clock(st.policy.clock_ctx)
	}
	return now_ms()
}

@(private)
stopper_event :: proc(st: ^Stopper, ev: Stop_Event) {
	if st.obs.event != nil {
		st.obs.event(st.obs.ctx, ev)
	}
}

@(private)
stopper_gone :: proc(st: ^Stopper) -> bool {
	return st.s.exited || st.s.lost
}

@(private)
stopper_poll :: proc(st: ^Stopper) {
	if stopper_gone(st) {
		return
	}
	info := inspect_exit(st.ch)
	switch info.state {
	case .Running:
		return
	case .Exited:
		_ = stop_step(&st.s, .Exit_Seen)
	case .Lost:
		_ = stop_step(&st.s, .Exit_Lost)
	}
	if st.obs.exited != nil {
		st.obs.exited(st.obs.ctx, info)
	}
}

@(private)
stopper_wait :: proc(st: ^Stopper, budget_ms: u64) {
	start := stopper_now(st)
	for !stopper_gone(st) {
		stopper_poll(st)
		if stopper_gone(st) {
			return
		}
		now := stopper_now(st)
		if now >= start && now - start >= budget_ms {
			return
		}
		sleep_ms(IDLE_SLEEP_MS)
	}
}

@(private)
signal_group :: proc(pid: c.int, sig: c.int) {
	if pid > 1 {
		c_kill(-pid, sig)
	}
}

// shutdown stops and releases the child. `known` is the leader state the
// driver has already observed. Order: close stdin, inspect, group TERM to a
// live leader, wait through grace, group KILL, wait through the reap budget,
// latch overrun once and keep foreground ownership until the exit is seen,
// close the remaining end, kill residual group members while the leader
// identity is pinned, then make exactly one release: waitpid (retrying EINTR)
// for a confirmed exit, or none at all after a confirmed loss. Each Stop_Event
// is emitted only after its physical action: a loss emits Release_Lost (never
// Kill or Reap), and a failed waitpid emits Reap_Failed and leaves res.reaped
// false. Overrun waiting never signals. The record is left invalid.
shutdown :: proc(ch: ^Child, known: Exit_State, policy: Policy, obs: Observer) -> (res: Shutdown_Result) {
	close_raw(&ch.in_wr)
	if ch.pid <= 0 {
		close_raw(&ch.out_rd)
		return
	}
	pid := ch.pid
	st := Stopper{ch = ch, policy = policy, obs = obs}
	_ = stop_step(&st.s, .Init)
	switch known {
	case .Exited:
		_ = stop_step(&st.s, .Exit_Seen)
	case .Lost:
		_ = stop_step(&st.s, .Exit_Lost)
	case .Running:
		stopper_poll(&st)
	}
	if stop_step(&st.s, .Term) {
		signal_group(pid, SIGTERM)
		stopper_event(&st, .Term)
		stopper_wait(&st, policy.grace_ms)
	}
	if stop_step(&st.s, .Escalate) {
		signal_group(pid, SIGKILL)
		stopper_event(&st, .Kill)
		stopper_wait(&st, policy.reap_ms)
	}
	if stop_step(&st.s, .Overrun) {
		stopper_event(&st, .Overrun)
		// The group already received KILL, which cannot be ignored, so this only
		// observes until the kernel reports the exit. It sends nothing.
		for !stopper_gone(&st) {
			stopper_poll(&st)
			if stopper_gone(&st) {
				break
			}
			sleep_ms(10)
		}
	}
	close_raw(&ch.out_rd)
	_ = stop_step(&st.s, .Close_Pipes)
	stopper_event(&st, .Close_Pipes)
	// Residual group members (for example a descendant holding stdout) die
	// before the leader identity is released by waitpid.
	if stop_step(&st.s, .Residual_Kill) {
		signal_group(pid, SIGKILL)
		stopper_event(&st, .Residual_Kill)
	}
	if stop_step(&st.s, .Release_Lost) {
		stopper_event(&st, .Release_Lost)
	} else if stop_enabled(st.s, .Reap_Ok) {
		status, ok := reap_child(pid)
		if ok {
			_ = stop_step(&st.s, .Reap_Ok)
			res.reaped = true
			res.code, res.clean = decode_status(status)
			stopper_event(&st, .Reap)
		} else {
			_ = stop_step(&st.s, .Reap_Fail)
			res.reap_failed = true
			stopper_event(&st, .Reap_Failed)
		}
	}
	res.overrun = st.s.overrun
	res.lost = st.s.lost
	ch.pid = 0
	return
}

// --- neutral probes --------------------------------------------------------------

// probe_pid_alive and probe_group_alive report whether signal 0 can be
// delivered. They exist for tests that must assert no process or group remains.
probe_pid_alive :: proc(pid: c.int) -> bool {
	return pid > 1 && c_kill(pid, 0) == 0
}

probe_group_alive :: proc(pid: c.int) -> bool {
	return pid > 1 && c_kill(-pid, 0) == 0
}

// probe_open_descriptors counts the open descriptors below 256, so a test can
// assert that a launch or a failure leaves the descriptor table unchanged.
probe_open_descriptors :: proc() -> int {
	n := 0
	for fd in 0 ..< 256 {
		if c_fcntl(c.int(fd), F_GETFD) != -1 {
			n += 1
		}
	}
	return n
}
