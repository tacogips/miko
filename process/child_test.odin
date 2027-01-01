package process

import "core:c"
import "core:testing"

// Real-process tests with synthetic fixtures only: /bin/cat, /bin/sleep and
// /bin/sh run with an empty environment in /tmp. No network, no credentials.

@(private = "file")
Log :: struct {
	events:  [16]Stop_Event,
	n:       int,
	exits:   int,
	last:    Exit_Info,
}

@(private = "file")
log_event :: proc(ctx: rawptr, ev: Stop_Event) {
	l := (^Log)(ctx)
	if l.n < len(l.events) {
		l.events[l.n] = ev
		l.n += 1
	}
}

@(private = "file")
log_exited :: proc(ctx: rawptr, info: Exit_Info) {
	l := (^Log)(ctx)
	l.exits += 1
	l.last = info
}

@(private = "file")
observer :: proc(l: ^Log) -> Observer {
	return Observer{ctx = l, event = log_event, exited = log_exited}
}

@(private = "file")
events_are :: proc(l: ^Log, want: []Stop_Event) -> bool {
	if l.n != len(want) {
		return false
	}
	for i in 0 ..< l.n {
		if l.events[i] != want[i] {
			return false
		}
	}
	return true
}

@(private = "file")
wait_for_exit :: proc(ch: ^Child, ms: u64) -> Exit_Info {
	start := now_ms()
	for {
		info := inspect_exit(ch)
		if info.state != .Running || now_ms() - start > ms {
			return info
		}
		sleep_ms(2)
	}
}

@(private = "file")
group_gone :: proc(pid: c.int, ms: u64) -> bool {
	start := now_ms()
	for probe_group_alive(pid) {
		if now_ms() - start > ms {
			return false
		}
		sleep_ms(2)
	}
	return true
}

@(test)
test_cat_roundtrip_then_clean_reap :: proc(t: ^testing.T) {
	before := probe_open_descriptors()
	argv := [?]cstring{"/bin/cat", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/bin/cat", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	testing.expect(t, leader_pid(&ch) > 1 && stdin_open(&ch) && stdout_open(&ch))
	pid := leader_pid(&ch)

	// Nothing to read yet: would-block, not EOF.
	buf: [64]u8
	_, st, _ := read_some(&ch, buf[:])
	testing.expect_value(t, st, Io_Status.Would_Block)

	msg := "hello\n"
	n, wst, _ := write_some(&ch, transmute([]u8)msg)
	testing.expect_value(t, wst, Io_Status.Progress)
	testing.expect_value(t, n, len(msg))

	got := 0
	start := now_ms()
	for got < len(msg) && now_ms() - start < 3000 {
		ready := wait_ready(&ch, false, true, 20)
		testing.expect(t, !ready.failed)
		if ready.stdout_ready {
			k, rst, _ := read_some(&ch, buf[got:])
			if rst == .Progress {
				got += k
			}
		}
	}
	testing.expect_value(t, string(buf[:got]), "hello\n")

	close_stdin(&ch)
	info := wait_for_exit(&ch, 3000)
	testing.expect_value(t, info.state, Exit_State.Exited)
	testing.expect(t, info.clean && info.code == 0)

	// The kernel status stays pinned until shutdown consumes it.
	testing.expect_value(t, inspect_exit(&ch).state, Exit_State.Exited)

	l: Log
	res := shutdown(&ch, .Exited, Policy{grace_ms = 200, reap_ms = 1000}, observer(&l))
	testing.expect(t, res.reaped && res.clean && res.code == 0 && !res.lost && !res.overrun)
	// A reported exit does not run the exit observer a second time; the single
	// residual group cleanup is its own physical signal, then the one waitpid.
	testing.expect(t, events_are(&l, {.Close_Pipes, .Residual_Kill, .Reap}))
	testing.expect_value(t, l.exits, 0)
	testing.expect_value(t, leader_pid(&ch), c.int(0))
	testing.expect(t, !stdin_open(&ch) && !stdout_open(&ch))
	testing.expect(t, !probe_pid_alive(pid))
	testing.expect_value(t, probe_open_descriptors(), before)

	// Cleanup is idempotent: nothing is closed, signaled or waited a second time.
	l2: Log
	res2 := shutdown(&ch, .Running, Policy{}, observer(&l2))
	testing.expect(t, !res2.reaped && l2.n == 0)
}

@(test)
test_sleep_is_terminated_with_ordered_events :: proc(t: ^testing.T) {
	before := probe_open_descriptors()
	argv := [?]cstring{"/bin/sleep", "30", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/bin/sleep", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	testing.expect_value(t, inspect_exit(&ch).state, Exit_State.Running)

	l: Log
	res := shutdown(&ch, .Running, Policy{grace_ms = 2000, reap_ms = 2000}, observer(&l))
	testing.expect(t, res.reaped && !res.clean && res.code == -15 && !res.lost && !res.overrun)
	testing.expect(t, events_are(&l, {.Term, .Close_Pipes, .Residual_Kill, .Reap}))
	testing.expect_value(t, l.exits, 1) // shutdown observed the exit itself
	testing.expect_value(t, l.last.state, Exit_State.Exited)
	testing.expect(t, !probe_pid_alive(pid))
	testing.expect_value(t, probe_open_descriptors(), before)
}

@(test)
test_ignored_term_escalates_to_group_kill :: proc(t: ^testing.T) {
	script: cstring = "trap '' TERM; /bin/sleep 30 & printf R; wait"
	argv := [?]cstring{"/bin/sh", "-c", script, nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/bin/sh", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	// Wait for acknowledgment after the trap and descendant are installed.
	// Always call shutdown, even when the fixture fails to become ready.
	// wait_ready polls at most one short slice, even for long deadlines.
	start := now_ms()
	ready: Ready
	for now_ms() - start < 5000 {
		ready = wait_ready(&ch, false, true, 5000)
		if ready.failed || ready.stdout_ready {break}
	}
	marker: [1]u8
	n, status, _ := read_some(&ch, marker[:])
	testing.expect(t, !ready.failed && ready.stdout_ready && status == .Progress && n == 1 && marker[0] == 'R')

	l: Log
	res := shutdown(&ch, .Running, Policy{grace_ms = 100, reap_ms = 3000}, observer(&l))
	testing.expect(t, res.reaped && !res.clean && res.code == -9 && !res.overrun)
	testing.expect(t, events_are(&l, {.Term, .Kill, .Close_Pipes, .Residual_Kill, .Reap}))
	testing.expect(t, !probe_pid_alive(pid))
	// No descendant of the group survives its leader's release.
	testing.expect(t, group_gone(pid, 2000))
}

@(private = "file")
Jump :: struct {
	calls: u64,
}

@(private = "file")
jump_clock :: proc(ctx: rawptr) -> u64 {
	j := (^Jump)(ctx)
	j.calls += 1
	return j.calls * 1_000_000 // every call is far past every budget
}

@(test)
test_expired_budgets_latch_overrun_once_and_still_reap :: proc(t: ^testing.T) {
	script: cstring = "trap '' TERM; /bin/sleep 30 & printf R; wait"
	argv := [?]cstring{"/bin/sh", "-c", script, nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/bin/sh", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	sleep_ms(20)

	j: Jump
	l: Log
	res := shutdown(&ch, .Running, Policy{grace_ms = 1, reap_ms = 1, clock = jump_clock, clock_ctx = &j}, observer(&l))
	// The injected clock overtakes the budgets. Whether the kernel reports the
	// exit before the reap budget is judged is a race (as in the Claude test),
	// so only the invariant is asserted: overrun is latched at most once, never
	// without the result saying so, and the child is reaped regardless.
	testing.expect(t, res.reaped)
	count := 0
	for i in 0 ..< l.n {
		if l.events[i] == .Overrun {
			count += 1
		}
	}
	want_overrun := 0
	if res.overrun {
		want_overrun = 1
	}
	testing.expect_value(t, count, want_overrun)
	testing.expect_value(t, l.events[l.n - 1], Stop_Event.Reap)
	testing.expect(t, !probe_pid_alive(pid))
}

@(test)
test_lost_ownership_sends_no_signal_and_never_claims_a_reap :: proc(t: ^testing.T) {
	argv := [?]cstring{"/usr/bin/true", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	info := wait_for_exit(&ch, 3000)
	testing.expect_value(t, info.state, Exit_State.Exited)

	// The driver reports loss: shutdown must not signal or wait. The test
	// consumes the zombie itself afterwards through a normal shutdown.
	l: Log
	probe_copy := ch
	probe_copy.in_wr = -1
	probe_copy.out_rd = -1
	probe_copy.pid = pid
	res := shutdown(&probe_copy, .Lost, Policy{grace_ms = 10, reap_ms = 10}, observer(&l))
	testing.expect(t, res.lost && !res.reaped && !res.reap_failed && !res.overrun)
	// Literal events: no Kill and no Reap were performed, so none is reported.
	testing.expect(t, events_are(&l, {.Close_Pipes, .Release_Lost}))
	testing.expect_value(t, leader_pid(&probe_copy), c.int(0))

	// The zombie is untouched (nothing signaled or waited it): the original
	// record still owns it and releases it exactly once.
	testing.expect(t, probe_pid_alive(pid))
	l2: Log
	res2 := shutdown(&ch, .Exited, Policy{grace_ms = 10, reap_ms = 10}, observer(&l2))
	testing.expect(t, res2.reaped && res2.clean)
	testing.expect(t, events_are(&l2, {.Close_Pipes, .Residual_Kill, .Reap}))
}

@(test)
test_confirmed_loss_by_echild_is_observed_and_released_without_a_wait :: proc(t: ^testing.T) {
	argv := [?]cstring{"/usr/bin/true", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	testing.expect_value(t, wait_for_exit(&ch, 3000).state, Exit_State.Exited)

	// Another owner consumes the status: the kernel no longer knows the child.
	st: c.int
	testing.expect_value(t, c_waitpid(pid, &st, 0), pid)
	info := inspect_exit(&ch)
	testing.expect_value(t, info.state, Exit_State.Lost)
	testing.expect_value(t, info.err, ECHILD)

	// Shutdown discovers the loss itself: no signal, no wait, exact events.
	l: Log
	res := shutdown(&ch, .Running, Policy{grace_ms = 10, reap_ms = 10}, observer(&l))
	testing.expect(t, res.lost && !res.reaped && !res.reap_failed)
	testing.expect(t, events_are(&l, {.Close_Pipes, .Release_Lost}))
	testing.expect_value(t, l.exits, 1)
	testing.expect_value(t, l.last.state, Exit_State.Lost)
	testing.expect_value(t, leader_pid(&ch), c.int(0))
}

@(test)
test_failed_waitpid_is_reported_as_failure_not_as_a_reap :: proc(t: ^testing.T) {
	argv := [?]cstring{"/usr/bin/true", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	pid := leader_pid(&ch)
	testing.expect_value(t, wait_for_exit(&ch, 3000).state, Exit_State.Exited)

	// The driver believes the exit is confirmed, but the status was consumed
	// elsewhere, so the one waitpid fails (ECHILD) after the residual kill.
	st: c.int
	testing.expect_value(t, c_waitpid(pid, &st, 0), pid)
	l: Log
	res := shutdown(&ch, .Exited, Policy{grace_ms = 10, reap_ms = 10}, observer(&l))
	testing.expect(t, !res.reaped && res.reap_failed && !res.lost && !res.overrun)
	testing.expect(t, events_are(&l, {.Close_Pipes, .Residual_Kill, .Reap_Failed}))
	testing.expect_value(t, leader_pid(&ch), c.int(0))
	// Release is final: a second shutdown does nothing at all.
	l2: Log
	res2 := shutdown(&ch, .Exited, Policy{}, observer(&l2))
	testing.expect(t, !res2.reaped && !res2.reap_failed && l2.n == 0)
}

@(test)
test_launch_failures_leave_nothing_open :: proc(t: ^testing.T) {
	before := probe_open_descriptors()
	argv := [?]cstring{"/nonexistent/tool", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/nonexistent/tool", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.Spawn)
	testing.expect(t, r.err != 0)
	testing.expect(t, leader_pid(&ch) == 0 && !stdin_open(&ch) && !stdout_open(&ch))
	testing.expect_value(t, probe_open_descriptors(), before)

	// Bad working directory is a spawn failure, not a leaked child.
	argv2 := [?]cstring{"/usr/bin/true", nil}
	r = launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv2[:]), envp = raw_data(envp[:]), cwd = "/nonexistent-dir"})
	testing.expect_value(t, r.stage, Launch_Stage.Spawn)
	testing.expect_value(t, probe_open_descriptors(), before)

	// A cancellation observed immediately before spawn starts nothing.
	r = launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv2[:]), envp = raw_data(envp[:]), cwd = "/tmp"}, always_cancelled, nil)
	testing.expect_value(t, r.stage, Launch_Stage.Cancelled)
	testing.expect(t, leader_pid(&ch) == 0)
	testing.expect_value(t, probe_open_descriptors(), before)
}

@(private = "file")
always_cancelled :: proc(ctx: rawptr) -> bool {
	return true
}

@(test)
test_write_to_exited_child_is_broken_pipe_without_signal :: proc(t: ^testing.T) {
	argv := [?]cstring{"/usr/bin/true", nil}
	envp := [?]cstring{nil}
	ch: Child
	r := launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
	testing.expect_value(t, r.stage, Launch_Stage.None)
	_ = wait_for_exit(&ch, 3000)

	data := []u8{'x'}
	start := now_ms()
	status := Io_Status.Progress
	for now_ms() - start < 2000 {
		_, status, _ = write_some(&ch, data)
		if status == .Broken_Pipe {
			break
		}
		sleep_ms(2)
	}
	testing.expect_value(t, status, Io_Status.Broken_Pipe)

	// Only a read at EOF reports Eof; a closed end reports it without a syscall.
	buf: [8]u8
	_, rst, _ := read_some(&ch, buf[:])
	testing.expect_value(t, rst, Io_Status.Eof)
	close_stdout(&ch)
	_, rst, _ = read_some(&ch, buf[:])
	testing.expect_value(t, rst, Io_Status.Eof)

	l: Log
	res := shutdown(&ch, .Exited, Policy{grace_ms = 10, reap_ms = 1000}, observer(&l))
	testing.expect(t, res.reaped && res.clean)
}

@(test)
test_repeated_launch_and_shutdown_keeps_descriptor_count_stable :: proc(t: ^testing.T) {
	before := probe_open_descriptors()
	argv := [?]cstring{"/usr/bin/true", nil}
	envp := [?]cstring{nil}
	for _ in 0 ..< 20 {
		ch: Child
		r := launch(&ch, Launch_Spec{exe = "/usr/bin/true", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp"})
		if r.stage != .None {
			testing.expectf(t, false, "launch failed: %v %d", r.stage, r.err)
			return
		}
		l: Log
		res := shutdown(&ch, .Running, Policy{grace_ms = 500, reap_ms = 2000}, observer(&l))
		testing.expect(t, res.reaped)
	}
	testing.expect_value(t, probe_open_descriptors(), before)
}

@(test)
test_stderr_modes :: proc(t: ^testing.T) {
	argv := [?]cstring{"/bin/sh", "-c", "printf O; printf E >&2", nil}
	envp := [?]cstring{nil}
	for mode in Stderr_Mode {
		ch: Child
		result := launch(&ch, {exe = "/bin/sh", argv = raw_data(argv[:]), envp = raw_data(envp[:]), cwd = "/tmp", stderr = mode})
		testing.expect(t, result.stage == .None)
		if result.stage != .None do continue
		close_stdin(&ch)
		start := now_ms()
		bytes: [8]u8
		used := 0
		for used < len(bytes) && now_ms() - start < 2000 {
			n, state, _ := read_some(&ch, bytes[used:])
			used += n
			if state == .Eof || state == .Failed do break
			if n == 0 do _ = wait_ready(&ch, false, true, 20)
		}
		stopped := shutdown(&ch, .Running, {grace_ms = 100, reap_ms = 2000}, {})
		testing.expect(t, stopped.reaped && stopped.clean)
		testing.expect_value(t, string(bytes[:used]), "OE" if mode == .Merge else "O")
	}
}
