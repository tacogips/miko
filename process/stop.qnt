// Independent Quint model of the child shutdown machine (process/stop.odin).
//
// `op` is "init" initially and then the action taken. Time is not modelled
// numerically: the grace and reap budgets appear as the order term -> escalate
// -> overrun. Inputs (the observed leader exit, or its loss, or the result of
// the one waitpid) are encoded in the operation name (exit_seen / exit_lost /
// reap_ok / reap_fail).
//
// Every operation is one physical action: term, escalate and residual_kill are
// the only signals, reap_ok / reap_fail the only waitpid, release_lost a
// release with no syscall. Overrun waiting sends nothing.
//
// Checks (repository root):
//   mise exec -- quint typecheck process/stop.qnt
//   mise exec -- quint test process/stop.qnt --match '_run$'
//   mise exec -- quint run process/stop.qnt --invariant=safe
//   mise exec -- quint run process/stop.qnt --invariant=no_signal_when_gone
module stop {
  type State = {
    exited: bool, lost: bool, termed: bool, escalated: bool, overrun: bool,
    pipes_closed: bool, residual: bool, released: bool, reaped: bool,
    reap_failed: bool,
    signals: int
  }

  pure val init_state: State = {
    exited: false, lost: false, termed: false, escalated: false, overrun: false,
    pipes_closed: false, residual: false, released: false, reaped: false,
    reap_failed: false,
    signals: 0
  }

  var op: str
  var s: State

  pure def gone(x: State): bool = or { x.exited, x.lost }

  // ---- guards (mirror stop_step in process/stop.odin) -------------------------
  pure def g_exit_seen(x: State): bool = and { not(x.released), not(gone(x)) }
  pure def g_exit_lost(x: State): bool = and { not(x.released), not(gone(x)) }
  pure def g_term(x: State): bool = and { not(x.released), not(gone(x)), not(x.termed) }
  pure def g_escalate(x: State): bool =
    and { not(x.released), not(gone(x)), x.termed, not(x.escalated) }
  pure def g_overrun(x: State): bool =
    and { not(x.released), not(gone(x)), x.escalated, not(x.overrun) }
  pure def g_close_pipes(x: State): bool =
    and { not(x.released), gone(x), not(x.pipes_closed) }
  pure def g_residual(x: State): bool =
    and { not(x.released), x.exited, not(x.lost), x.pipes_closed, not(x.residual) }
  pure def g_reap_ok(x: State): bool =
    and { not(x.released), x.exited, not(x.lost), x.pipes_closed }
  pure def g_reap_fail(x: State): bool = g_reap_ok(x)
  pure def g_release_lost(x: State): bool =
    and { not(x.released), x.lost, x.pipes_closed }

  // ---- effects ----------------------------------------------------------------
  pure def e_term(x: State): State = { ...x, termed: true, signals: x.signals + 1 }
  pure def e_escalate(x: State): State = { ...x, escalated: true, signals: x.signals + 1 }
  pure def e_residual(x: State): State = { ...x, residual: true, signals: x.signals + 1 }

  // ---- actions ----------------------------------------------------------------
  action init = all { op' = "init", s' = init_state }

  action do_exit_seen = all { g_exit_seen(s), s' = { ...s, exited: true }, op' = "exit_seen" }
  action do_exit_lost = all { g_exit_lost(s), s' = { ...s, lost: true }, op' = "exit_lost" }
  action do_term = all { g_term(s), s' = e_term(s), op' = "term" }
  action do_escalate = all { g_escalate(s), s' = e_escalate(s), op' = "escalate" }
  action do_overrun = all { g_overrun(s), s' = { ...s, overrun: true }, op' = "overrun" }
  action do_close_pipes = all { g_close_pipes(s), s' = { ...s, pipes_closed: true }, op' = "close_pipes" }
  action do_residual = all { g_residual(s), s' = e_residual(s), op' = "residual_kill" }
  action do_reap_ok = all {
    g_reap_ok(s),
    s' = { ...s, released: true, reaped: true },
    op' = "reap_ok"
  }
  action do_reap_fail = all {
    g_reap_fail(s),
    s' = { ...s, released: true, reap_failed: true },
    op' = "reap_fail"
  }
  action do_release_lost = all {
    g_release_lost(s),
    s' = { ...s, released: true },
    op' = "release_lost"
  }

  // Released is absorbing: nothing but init is enabled afterwards.
  action step = any {
    do_exit_seen, do_exit_lost, do_term, do_escalate, do_overrun,
    do_close_pipes, do_residual, do_reap_ok, do_reap_fail, do_release_lost
  }

  // ---- properties -------------------------------------------------------------
  pure def any_enabled(x: State): bool = or {
    g_exit_seen(x), g_exit_lost(x), g_term(x), g_escalate(x), g_overrun(x),
    g_close_pipes(x), g_residual(x), g_reap_ok(x), g_reap_fail(x), g_release_lost(x)
  }

  // Judged on the raw guards: no guard may re-enable itself after release.
  val released_absorbing: bool = or { not(s.released), not(any_enabled(s)) }

  // Signals are enabled only before the leader is gone, except the single
  // residual group kill, which needs a confirmed (not lost) exit with the
  // identity still pinned. Hence at most three signals, and none after loss
  // other than those sent while the leader was still live. The overrun state
  // enables no signal: the overrun wait has nothing to send.
  val no_signal_when_gone: bool = and {
    or { not(g_term(s)), not(gone(s)) },
    or { not(g_escalate(s)), not(gone(s)) },
    or { not(g_residual(s)), and { s.exited, not(s.lost) } }
  }

  val safe: bool = and {
    released_absorbing,
    no_signal_when_gone,
    not(and { s.exited, s.lost }),
    or { not(s.released), and { s.pipes_closed, gone(s) } },
    or { not(s.reaped), and { s.released, not(s.lost), not(s.reap_failed) } },
    or { not(s.reap_failed), and { s.released, s.exited, not(s.lost), not(s.reaped) } },
    or { not(s.released), s.reaped == not(or { s.lost, s.reap_failed }) },
    or { not(s.residual), and { s.exited, not(s.lost), s.pipes_closed } },
    or { not(s.escalated), s.termed },
    or { not(s.overrun), s.escalated },
    s.signals >= 0, s.signals <= 3,
    s.signals == (if (s.termed) 1 else 0) + (if (s.escalated) 1 else 0) + (if (s.residual) 1 else 0)
  }

  // Deadlock freedom: every reachable state is released or can still move.
  val progress: bool = or { s.released, any_enabled(s) }

  // ---- fixed runs ---------------------------------------------------------------
  run success_run = init
    .then(do_exit_seen).then(do_close_pipes).then(do_residual).then(do_reap_ok)
    .expect(and { s.released, s.reaped, s.signals == 1, safe })

  run term_run = init
    .then(do_term).then(do_exit_seen).then(do_close_pipes).then(do_residual).then(do_reap_ok)
    .expect(and { s.released, s.reaped, s.termed, s.signals == 2, safe })

  run escalation_run = init
    .then(do_term).then(do_escalate).then(do_exit_seen)
    .then(do_close_pipes).then(do_residual).then(do_reap_ok)
    .expect(and { s.released, s.reaped, s.escalated, s.signals == 3, safe })

  // The overrun wait sends nothing: the signal count is what escalation left.
  run overrun_run = init
    .then(do_term).then(do_escalate).then(do_overrun).then(do_exit_seen)
    .then(do_close_pipes).then(do_residual).then(do_reap_ok)
    .expect(and { s.overrun, s.released, s.reaped, s.signals == 3, safe })

  run overrun_sends_nothing_run = init
    .then(do_term).then(do_escalate).then(do_overrun)
    .expect(and { s.signals == 2, not(g_term(s)), not(g_escalate(s)), not(g_overrun(s)), safe })

  // Loss: no signal and no residual kill; release without a wait or a status.
  run loss_run = init
    .then(do_exit_lost).then(do_close_pipes).then(do_release_lost)
    .expect(and { s.released, s.lost, not(s.reaped), not(s.reap_failed), s.signals == 0, not(s.residual), safe })

  run loss_after_term_run = init
    .then(do_term).then(do_exit_lost).then(do_close_pipes).then(do_release_lost)
    .expect(and { s.released, s.lost, not(s.reaped), s.signals == 1, not(g_residual(s)), safe })

  // A lost leader has no waitpid at all.
  run loss_has_no_wait_run = init
    .then(do_exit_lost).then(do_close_pipes)
    .expect(and { not(g_reap_ok(s)), not(g_reap_fail(s)), g_release_lost(s), safe })

  // A failed waitpid releases without consuming; the residual kill still ran.
  run reap_failure_run = init
    .then(do_exit_seen).then(do_close_pipes).then(do_residual).then(do_reap_fail)
    .expect(and { s.released, s.reap_failed, not(s.reaped), not(s.lost), s.signals == 1, safe })

  // Exactly one release: after a failed wait there is no second wait.
  run reap_failure_is_final_run = init
    .then(do_exit_seen).then(do_close_pipes).then(do_reap_fail)
    .expect(and { not(any_enabled(s)), not(g_reap_ok(s)), not(g_reap_fail(s)), released_absorbing, safe })

  // Release is final: nothing is enabled afterwards.
  run released_absorbing_run = init
    .then(do_exit_seen).then(do_close_pipes).then(do_reap_ok)
    .expect(and { not(any_enabled(s)), released_absorbing, safe })

  // A signal to a gone leader is disabled (the reused-pid hazard).
  run no_term_after_exit_run = init
    .then(do_exit_seen)
    .expect(and { not(g_term(s)), not(g_escalate(s)), safe })

  // Release needs both pipes closed first.
  run reap_needs_pipes_run = init
    .then(do_exit_seen)
    .expect(and { not(g_reap_ok(s)), not(g_reap_fail(s)), g_close_pipes(s), safe })
}
