package connect

import "core:mem"

import "../agent"
import "../process"
import "../wire"

status :: proc(c: ^Connection, o: Call_Options = {}) -> Answer {
	return run_command(c, .Status, o)
}

login :: proc(c: ^Connection, o: Call_Options = {}) -> Answer {
	answer := run_command(c, .Login, o)
	if answer.reason != .None do return answer
	confirmation := run_command(c, .Status, {cancel = o.cancel})
	if c.state.verify {
		// A failure before launch (for example allocation) still consumes
		// the pending observation. The program may have stored a login.
		_ = step(&c.state, .status_start)
		_ = step(&c.state, .unknown)
	}
	confirmation.overrun = confirmation.overrun || answer.overrun
	if confirmation.reason == .None && confirmation.status != .Connected do confirmation.reason = .Not_Confirmed
	return confirmation
}

logout :: proc(c: ^Connection, o: Call_Options = {}) -> Answer {
	return run_command(c, .Logout, o)
}

@(private)
run_command :: proc(c: ^Connection, cmd: Command, o: Call_Options) -> Answer {
	if c.state.command != .None || c.state.phase == .Absent do return {reason = .Not_Ready}
	if !check_identity(c) do return {reason = .Replaced}
	vendor := c.program.vendor
	p := provider(vendor)
	words: [3]cstring
	stderr := process.Stderr_Mode.Merge
	start: Operation
	deadline: u64 = 15_000
	switch cmd {
	case .None: return {reason = .Unsupported}
	case .Login:
		words = p.device_login if o.device else p.login
		start = .login_start
		deadline = 300_000
	case .Status:
		words, stderr, start = p.status, p.status_stderr, .status_start
	case .Logout:
		words, start = p.logout, .logout_start
	}
	if words[0] == nil do return {reason = .Unsupported}
	next := c.state
	if !step(&next, start) do return {reason = .Not_Ready}
	if !c.prepared.ready || !prepared_dirs_valid(&c.prepared) do return {reason = .Not_Ready}
	if o.timeout_ms != 0 do deadline = min(o.timeout_ms, 900_000)

	exe_buf, cwd_buf: Path_Buffer
	exe := as_cstr(c.program.path, &exe_buf)
	cwd := as_cstr(c.prepared.work, &cwd_buf)
	// lifetime: strings in the launch vectors belong to the stack, provider
	// literals or the local wiping arena. process.launch borrows them.
	argv: [5]cstring
	argv[0] = exe
	copy(argv[1:], words[:])
	entries := [?]agent.Env_Entry{
		{"HOME", c.prepared.home}, {"TMPDIR", c.prepared.tmp}, {"PATH", SAFE_PATH},
		{"CODEX_HOME", c.prepared.codex_home},
	}
	names := [?]string{"HOME", "TMPDIR", "PATH", "CODEX_HOME"}
	n := 4 if vendor == .Codex else 3
	plan, planned := process.plan_env(names[:n], entries[:n], nil)
	if !planned do return {reason = .Start_Failed}
	arena: wire.Wipe_Arena
	wire.wipe_arena_init(&arena, c.allocator)
	defer wire.wipe_arena_destroy(&arena)
	env, ok := process.build_envp(&plan, wire.wipe_arena_allocator(&arena))
	if !ok do return {reason = .Out_Of_Memory}
	out, output_err := new(Output, wire.wipe_arena_allocator(&arena))
	if output_err != nil do return {reason = .Out_Of_Memory}
	c.state = next

	child: process.Child
	t0 := process.now_ms()
	launch := process.launch(&child, {
		exe = exe, argv = raw_data(argv[:]), envp = env, cwd = cwd, stderr = stderr,
	}, process.Cancel_Check(o.cancel.requested), o.cancel.ctx)
	if launch.stage != .None {
		answer := Answer{reason = .Cancelled if launch.stage == .Cancelled else .Start_Failed}
		finish_command(c, cmd, &answer)
		return answer
	}
	if cmd != .Login do process.close_stdin(&child)
	answer := collect(c, &child, out, cmd, o, t0, deadline)
	finish_command(c, cmd, &answer)
	if !check_identity(c) {
		return {reason = .Replaced, exit_code = answer.exit_code, overrun = answer.overrun}
	}
	return answer
}

// lifetime: run_command owns child until shutdown returns. It is released
// exactly once here, including cancellation, failed I/O and the output limit.
@(private)
collect :: proc(c: ^Connection, child: ^process.Child, out: ^Output, cmd: Command, o: Call_Options, t0, deadline: u64) -> Answer {
	buffer: [8192]u8
	defer mem.zero_explicit(&buffer, size_of(buffer))
	total := 0
	observed: process.Exit_Info
	answer: Answer
	for {
		if o.cancel.requested != nil && o.cancel.requested(o.cancel.ctx) {
			answer.reason = .Cancelled
			break
		}
		left := process.remaining_ms(deadline, process.now_ms() - t0)
		if left == 0 {
			answer.reason = .Timed_Out
			break
		}
		observed = process.inspect_exit(child)
		if observed.state == .Lost do break
		n, io, _ := process.read_some(child, buffer[:])
		if io == .Progress {
			if n > OUTPUT_LIMIT - total {
				answer.reason = .Too_Much_Output
				break
			}
			total += n
			output_bytes(out, buffer[:n], c.program.vendor, cmd, o)
			continue
		}
		if io == .Failed {
			answer.reason = .Program_Failed
			break
		}
		if io == .Interrupted do continue
		if observed.state == .Exited do break
		if io == .Eof do process.close_stdout(child)
		wait := min(left, u64(process.POLL_SLICE_MS))
		if process.stdout_open(child) {
			ready := process.wait_ready(child, false, true, wait)
			if ready.failed {
				answer.reason = .Program_Failed
				break
			}
		} else {
			process.sleep_ms(wait)
		}
	}
	if answer.reason == .None && out.line_bytes > 0 && out.escape == .Text {
		output_line(out, c.program.vendor, cmd, o)
		if o.cancel.requested != nil && o.cancel.requested(o.cancel.ctx) do answer.reason = .Cancelled
	}
	stopped := process.shutdown(child, observed.state, {grace_ms = 500, reap_ms = 2000}, {})
	answer.overrun, answer.exit_code = stopped.overrun, stopped.code
	if stopped.lost || stopped.reap_failed || !stopped.reaped {
		answer.reason = .Child_Lost
		return answer
	}
	if answer.reason != .None do return answer
	if !prepared_dirs_valid(&c.prepared) {
		answer.reason = .Not_Ready
		return answer
	}
	if cmd == .Status {
		answer.status, answer.reason = read_status(c.program.vendor, stopped.code, out, c.allocator)
	} else if !stopped.clean {
		answer.reason = .Program_Failed
		answer.message = out.last
	}
	return answer
}

@(private)
finish_command :: proc(c: ^Connection, cmd: Command, answer: ^Answer) {
	op: Operation
	switch cmd {
	case .None: unreachable()
	case .Login:
		#partial switch answer.reason {
		case .None: op = .login_ok
		case .Cancelled: op = .login_cancel
		case: op = .login_fail
		}
	case .Logout:
		op = .logout_ok if answer.reason == .None else .logout_fail
	case .Status:
		switch answer.status {
		case .Unknown: op = .unknown
		case .Connected: op = .yes
		case .Not_Connected: op = .no
		case .Expired: op = .expired
		}
	}
	_ = step(&c.state, op)
	if answer.status == .Connected && c.state.phase == .Expired do answer.status = .Expired
}
