// Independent Quint model of one Claude Code driver session (claude/life.odin).
//
// State is the record `s`; `op` records "init" initially and then the action
// taken, so every post-state carries the operation that produced it. Inputs
// are encoded in the operation name (exit_ok / exit_bad). Time is not modelled
// numerically: grace and reap budgets appear as the order term -> kill ->
// overrun. Progress is checked separately by the `progress` invariant
// (no reachable deadlock before Closed) and by the fixed runs ending Closed.
//
// Checks (repository root):
//   mise exec -- quint typecheck claude/driver.qnt
//   mise exec -- quint test claude/driver.qnt --match '_run$'
//   mise exec -- quint run claude/driver.qnt --invariant=safe
//   mise exec -- quint run claude/driver.qnt --invariant=progress
module driver {
  type State = {
    phase: str,
    spawns: int, reaps: int, releases: int, closes: int, retries: int,
    unconsumed: bool,
    stdin_open: bool, out_open: bool,
    exited: bool, clean: bool, group_killed: bool, termed: bool,
    written: bool, complete: bool, visible: bool,
    sealed: bool, vis_at_seal: bool,
    denied: bool, cancelled: bool, failed: bool,
    result_ok: bool, known: bool, overrun: bool,
    done: bool, success: bool, retryable: bool, transient: bool,
    granted: bool, bad_retry: bool
  }

  val MAX_RETRIES = 1

  val init_state: State = {
    phase: "Ready",
    spawns: 0, reaps: 0, releases: 0, closes: 0, retries: 0,
    unconsumed: false,
    stdin_open: false, out_open: false,
    exited: false, clean: false, group_killed: false, termed: false,
    written: false, complete: false, visible: false,
    sealed: false, vis_at_seal: false,
    denied: false, cancelled: false, failed: false,
    result_ok: false, known: false, overrun: false,
    done: false, success: false, retryable: false, transient: false,
    granted: false, bad_retry: false
  }

  var op: str
  var s: State

  // ---- shared helpers -------------------------------------------------------
  pure def live(x: State): int = x.spawns - x.reaps - x.releases

  pure def in_flight(x: State): bool =
    or { x.phase == "Spawned", x.phase == "Submitted", x.phase == "Streaming", x.phase == "Result_Pending" }

  pure def may_emit(x: State): bool =
    and { or { x.phase == "Spawned", x.phase == "Submitted", x.phase == "Streaming" }, not(x.sealed) }

  pure def seal(x: State): State = { ...x, sealed: true, vis_at_seal: x.visible }

  pure def begin_stop(x: State): State =
    { ...x, sealed: true, vis_at_seal: x.visible, stdin_open: false, phase: "Stopping" }

  // ---- guards ---------------------------------------------------------------
  pure def g_spawn(x: State): bool = and { x.phase == "Ready", not(x.cancelled), live(x) == 0 }
  pure def g_setup_fail(x: State): bool = and { x.phase == "Ready", not(x.cancelled) }
  pure def g_spawn_fail(x: State): bool = and { x.phase == "Ready", not(x.cancelled) }
  pure def g_write(x: State): bool =
    and { or { x.phase == "Spawned", x.phase == "Submitted" }, x.stdin_open, not(x.sealed) }
  pure def g_submit_done(x: State): bool = and { x.phase == "Submitted", x.stdin_open, not(x.sealed) }
  pure def g_emit(x: State): bool = may_emit(x)
  pure def g_result(x: State): bool = and { may_emit(x), not(x.result_ok) }
  pure def g_provider_fail(x: State): bool = and { may_emit(x), not(x.result_ok) }
  pure def g_deny(x: State): bool = and { in_flight(x), not(x.sealed) }
  pure def g_cancel(x: State): bool = and { not(x.done), x.phase != "Closed", not(x.cancelled) }
  pure def g_stop(x: State): bool = and { in_flight(x), not(x.sealed) }
  pure def g_term(x: State): bool = and { x.phase == "Stopping", not(x.exited) }
  pure def g_kill(x: State): bool =
    or {
      and { x.phase == "Stopping", x.termed, not(x.exited) },
      and { live(x) == 1, x.exited, not(x.group_killed) }
    }
  pure def g_overrun(x: State): bool = and { x.phase == "Killed", not(x.exited), not(x.overrun) }
  pure def g_exit(x: State): bool = and { live(x) == 1, not(x.exited) }
  pure def g_close_pipes(x: State): bool = and { x.exited, or { x.stdin_open, x.out_open } }
  pure def g_reap(x: State): bool =
    and { live(x) == 1, x.exited, not(x.stdin_open), not(x.out_open), x.group_killed }
  // Release without a status (failed waitpid or lost ownership): no kill needed.
  pure def g_release(x: State): bool =
    and { live(x) == 1, x.exited, not(x.stdin_open), not(x.out_open) }
  pure def g_finish(x: State): bool = and { x.phase == "Reaped", not(x.done) }
  pure def g_retry(x: State): bool =
    and { x.phase != "Closed", x.closes == 0, x.done, x.retryable, x.retries < MAX_RETRIES, not(x.cancelled) }
  pure def g_close(x: State): bool =
    and {
      x.closes == 0, live(x) == 0,
      or { x.done, and { x.phase == "Ready", x.spawns == 0 } }
    }

  // ---- effects --------------------------------------------------------------
  pure def e_spawn(x: State): State =
    { ...x, spawns: x.spawns + 1, phase: "Spawned", stdin_open: true, out_open: true,
      exited: false, clean: false, group_killed: false }
  pure def e_setup_fail(x: State): State = { ...x, failed: true, transient: true, phase: "Reaped" }
  pure def e_spawn_fail(x: State): State = { ...x, failed: true, phase: "Reaped" }
  pure def e_write(x: State): State = { ...x, written: true, phase: "Submitted" }
  pure def e_submit_done(x: State): State =
    { ...x, stdin_open: false, complete: true, phase: "Streaming" }
  pure def e_emit(x: State): State = { ...x, visible: true }
  pure def e_result(x: State): State =
    { ...x, result_ok: true, known: true, stdin_open: false, phase: "Result_Pending" }
  pure def e_provider_fail(x: State): State = begin_stop({ ...x, known: true, failed: true })
  pure def e_deny(x: State): State = begin_stop({ ...x, denied: true, visible: true, failed: true })
  pure def seal_reaped(x: State): State =
    { ...x, sealed: true, vis_at_seal: x.visible, phase: "Reaped" }
  pure def e_cancel(x: State): State = {
    val t = { ...x, cancelled: true, failed: true }
    if (t.phase == "Ready") seal_reaped(t)
    else if (in_flight(t)) begin_stop(t)
    else seal(t)
  }
  pure def e_stop(x: State): State = begin_stop({ ...x, failed: true })
  pure def e_term(x: State): State = { ...x, termed: true }
  pure def e_kill(x: State): State =
    if (and { x.phase == "Stopping", x.termed, not(x.exited) }) { ...x, phase: "Killed", group_killed: true }
    else { ...x, group_killed: true }
  pure def e_overrun(x: State): State = { ...x, overrun: true }
  pure def e_exit(x: State, ok: bool): State = { ...x, exited: true, clean: ok }
  pure def e_close_pipes(x: State): State = { ...x, stdin_open: false, out_open: false }
  pure def e_reap(x: State): State = { ...x, reaps: x.reaps + 1, phase: "Reaped" }
  pure def e_release(x: State): State =
    { ...x, releases: x.releases + 1, unconsumed: true, phase: "Reaped" }
  pure def e_finish(x: State): State = {
    val ok = and {
      x.result_ok, x.complete, x.clean, x.exited, not(x.failed),
      not(x.overrun), not(x.cancelled), not(x.denied), not(x.unconsumed)
    }
    { ...x, done: true, success: ok, failed: not(ok),
      retryable: and { not(ok), x.transient, not(x.written), not(x.visible), not(x.cancelled), not(x.known) } }
  }
  pure def e_retry(x: State): State =
    { ...init_state, spawns: x.spawns, reaps: x.reaps, releases: x.releases, closes: x.closes,
      retries: x.retries + 1,
      bad_retry: or { x.bad_retry, x.written, x.visible, x.cancelled, x.known } }
  pure def e_close(x: State): State = { ...x, closes: 1, retryable: false, phase: "Closed" }

  // ---- actions --------------------------------------------------------------
  action init = all { op' = "init", s' = init_state }

  action do_spawn = all { g_spawn(s), s' = e_spawn(s), op' = "spawn" }
  action do_setup_fail = all { g_setup_fail(s), s' = e_setup_fail(s), op' = "setup_fail" }
  action do_spawn_fail = all { g_spawn_fail(s), s' = e_spawn_fail(s), op' = "spawn_fail" }
  action do_write = all { g_write(s), s' = e_write(s), op' = "write" }
  action do_submit_done = all { g_submit_done(s), s' = e_submit_done(s), op' = "submit_done" }
  action do_emit = all { g_emit(s), s' = e_emit(s), op' = "emit" }
  action do_result = all { g_result(s), s' = e_result(s), op' = "result" }
  action do_provider_fail = all { g_provider_fail(s), s' = e_provider_fail(s), op' = "provider_fail" }
  action do_deny = all { g_deny(s), s' = e_deny(s), op' = "deny" }
  action do_cancel = all { g_cancel(s), s' = e_cancel(s), op' = "cancel" }
  action do_deadline = all { g_stop(s), s' = e_stop(s), op' = "deadline" }
  action do_fault = all { g_stop(s), s' = e_stop(s), op' = "fault" }
  action do_term = all { g_term(s), s' = e_term(s), op' = "term" }
  action do_kill = all { g_kill(s), s' = e_kill(s), op' = "kill" }
  action do_overrun = all { g_overrun(s), s' = e_overrun(s), op' = "overrun" }
  action do_exit_ok = all { g_exit(s), s' = e_exit(s, true), op' = "exit_ok" }
  action do_exit_bad = all { g_exit(s), s' = e_exit(s, false), op' = "exit_bad" }
  action do_close_pipes = all { g_close_pipes(s), s' = e_close_pipes(s), op' = "close_pipes" }
  action do_reap = all { g_reap(s), s' = e_reap(s), op' = "reap" }
  action do_release = all { g_release(s), s' = e_release(s), op' = "release" }
  action do_finish = all { g_finish(s), s' = e_finish(s), op' = "finish" }
  action do_retry = all { g_retry(s), s' = e_retry(s), op' = "retry" }
  action do_close = all { g_close(s), s' = e_close(s), op' = "close" }

  // Closed is absorbing: no operation is enabled once the session is closed
  // (claude/life.odin rejects every operation but Init in Closed).
  action step = all {
    s.phase != "Closed",
    any {
      do_spawn, do_setup_fail, do_spawn_fail, do_write, do_submit_done, do_emit,
      do_result, do_provider_fail, do_deny, do_cancel, do_deadline, do_fault,
      do_term, do_kill, do_overrun, do_exit_ok, do_exit_bad, do_close_pipes,
      do_reap, do_release, do_finish, do_retry, do_close
    }
  }

  // ---- properties -----------------------------------------------------------
  pure def any_enabled(x: State): bool = or {
    g_spawn(x), g_setup_fail(x), g_spawn_fail(x), g_write(x), g_submit_done(x),
    g_emit(x), g_result(x), g_provider_fail(x), g_deny(x), g_cancel(x), g_stop(x),
    g_term(x), g_kill(x), g_overrun(x), g_exit(x), g_close_pipes(x), g_reap(x),
    g_release(x), g_finish(x), g_retry(x), g_close(x)
  }

  // Closed is absorbing: judged on the raw guards, independent of the
  // `phase != "Closed"` wrapper in `step`, so no guard may re-enable itself.
  val closed_absorbing: bool = or { s.phase != "Closed", not(any_enabled(s)) }

  // At most one live child, reaps <= spawns, no grant, no emission after the
  // stop, no unsafe retry, success only with a validated result, a complete
  // request and a clean exit, no terminal ownership, one close.
  val safe: bool = and {
    closed_absorbing,
    live(s) <= 1, live(s) >= 0, s.reaps + s.releases <= s.spawns,
    not(s.granted), not(s.bad_retry), s.closes <= 1,
    or { not(s.sealed), s.visible == s.vis_at_seal },
    // A leader released without a status is never a success.
    or { not(s.unconsumed), and { s.releases >= 1, not(s.success) } },
    or {
      not(s.success),
      and {
        s.result_ok, s.complete, s.clean, s.exited, not(s.overrun), not(s.unconsumed),
        not(s.cancelled), not(s.denied), or { s.phase == "Reaped", s.phase == "Closed" }
      }
    },
    or { not(s.retryable), and { not(s.written), not(s.visible), not(s.cancelled), not(s.known) } },
    or { s.phase != "Closed", and { live(s) == 0, not(s.stdin_open), not(s.out_open), not(s.retryable) } },
    // One close, and it is exactly what puts the session in Closed.
    (s.closes == 1) == (s.phase == "Closed")
  }

  // Deadlock freedom: every reachable state is Closed or can still move.
  val progress: bool = or { s.phase == "Closed", any_enabled(s) }

  // ---- fixed runs -----------------------------------------------------------
  run success_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_emit).then(do_result)
    .then(do_exit_ok).then(do_close_pipes).then(do_kill).then(do_reap).then(do_finish).then(do_close)
    .expect(and { s.success, s.phase == "Closed", s.reaps == 1, s.closes == 1, safe })

  // Minimized regression (review finding 1): a transient setup failure that is
  // closed must not be retryable, and nothing is enabled afterwards.
  run closed_not_retryable_run = init
    .then(do_setup_fail).then(do_finish).then(do_close)
    .expect(and { s.phase == "Closed", s.closes == 1, not(s.retryable), not(g_retry(s)),
                  not(any_enabled(s)), safe })

  run spawn_failure_run = init
    .then(do_spawn_fail).then(do_finish).then(do_close)
    .expect(and { not(s.success), not(s.retryable), s.spawns == 0, s.phase == "Closed", safe })

  run retry_run = init
    .then(do_setup_fail).then(do_finish).then(do_retry)
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result)
    .then(do_exit_ok).then(do_close_pipes).then(do_kill).then(do_reap).then(do_finish).then(do_close)
    .expect(and { s.success, s.retries == 1, not(s.bad_retry), s.phase == "Closed", safe })

  run partial_failure_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_emit).then(do_fault)
    .then(do_term).then(do_kill).then(do_exit_bad).then(do_close_pipes).then(do_reap).then(do_finish)
    .expect(and { not(s.success), s.visible, not(s.retryable), safe })

  run deny_run = init
    .then(do_spawn).then(do_write).then(do_deny)
    .then(do_term).then(do_kill).then(do_exit_bad).then(do_close_pipes).then(do_reap)
    .then(do_finish).then(do_close)
    .expect(and { s.denied, not(s.success), not(s.granted), s.phase == "Closed", safe })

  run cancel_write_run = init
    .then(do_spawn).then(do_write).then(do_cancel)
    .then(do_term).then(do_kill).then(do_exit_bad).then(do_close_pipes).then(do_reap).then(do_finish)
    .expect(and { s.cancelled, not(s.success), not(s.retryable), s.known == false, safe })

  run deadline_kill_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_deadline)
    .then(do_term).then(do_kill).then(do_exit_bad).then(do_close_pipes).then(do_reap)
    .then(do_finish).then(do_close)
    .expect(and { not(s.success), s.phase == "Closed", s.reaps == 1, safe })

  // A group member keeps stdout open: the pipe is closed by the driver and the
  // group is killed before the leader identity is released.
  run held_pipe_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result).then(do_exit_ok)
    .then(do_kill).then(do_close_pipes).then(do_reap).then(do_finish).then(do_close)
    .expect(and { s.success, s.group_killed, s.phase == "Closed", safe })

  // Second result frame: protocol fault after a validated result.
  run duplicate_result_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result).then(do_fault)
    .then(do_term).then(do_kill).then(do_exit_ok).then(do_close_pipes).then(do_reap)
    .then(do_finish).then(do_close)
    .expect(and { not(s.success), s.known, not(s.retryable), s.phase == "Closed", safe })

  run reap_overrun_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_deadline)
    .then(do_term).then(do_kill).then(do_overrun).then(do_exit_bad)
    .then(do_close_pipes).then(do_reap).then(do_finish).then(do_close)
    .expect(and { s.overrun, not(s.success), s.reaps == 1, s.phase == "Closed", safe })

  // Lost ownership after a clean result: released with no kill and no reap, so
  // the clean outcome is never a success and no phantom kill or reap is counted.
  run lost_release_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result).then(do_exit_bad)
    .then(do_close_pipes).then(do_release).then(do_finish).then(do_close)
    .expect(and { not(s.success), s.unconsumed, s.releases == 1, s.reaps == 0,
                  not(s.group_killed), s.phase == "Closed", safe })

  // A failed waitpid after the residual kill: released, never a success, even
  // with a validated result and a clean exit status observed earlier.
  run failed_wait_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result).then(do_exit_ok)
    .then(do_kill).then(do_close_pipes).then(do_release).then(do_finish).then(do_close)
    .expect(and { not(s.success), s.clean, s.unconsumed, s.releases == 1, s.reaps == 0,
                  s.group_killed, s.phase == "Closed", safe })

  // A release is final: no reap and no second release can follow it.
  run release_is_final_run = init
    .then(do_spawn).then(do_write).then(do_submit_done).then(do_result).then(do_exit_bad)
    .then(do_close_pipes).then(do_release)
    .expect(and { not(g_reap(s)), not(g_release(s)), live(s) == 0, safe })
}
