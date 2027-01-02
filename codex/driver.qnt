// Independent Quint model of one Codex app-server session (codex/machine.odin).
//
// State is the record `s`; `op` records "init" initially and then the action
// taken, so every post-state carries the operation that produced it. Inputs
// (reply and notice variants) are encoded in the operation name. Time is not
// modelled numerically: deadlines are the `deadline` action and the TERM/KILL
// budgets appear as the order term -> kill -> overrun. The early bound is the
// state field early_max (2 here, 256 in production); replay reads it.
//
// Checks (repository root):
//   mise exec -- quint typecheck codex/driver.qnt
//   mise exec -- quint test codex/driver.qnt --match '_run$'
//   mise exec -- quint run codex/driver.qnt --invariant=safe
module driver {
  type State = {
    mode: str, refused: bool, limited: bool,
    phase: str, terminal: str, verdict: str,
    pending: int, last_accept: int,
    initialized: bool, thread_bound: bool, turn_bound: bool,
    early: int, early_pending: int, early_max: int,
    handle_out: bool, prompted: bool,
    sent: bool, acked: bool, rejected: bool,
    events: int, events_at_seal: int, denials: int,
    sealed: bool, cancelled: bool, failed: bool, tool_seen: bool,
    interrupt_sent: bool, interrupt_acked: bool, interrupts: int,
    done: bool, unknown: bool, retryable: bool, granted: bool, closed: bool,
    spawns: int, reaps: int, releases: int, closes: int,
    unconsumed: bool,
    stdin_open: bool, out_open: bool, exited: bool, clean: bool,
    termed: bool, group_killed: bool, overrun: bool
  }

  val init_state: State = {
    mode: "ephemeral", refused: false, limited: false,
    phase: "Fresh", terminal: "none", verdict: "pending",
    pending: 0, last_accept: 0,
    initialized: false, thread_bound: false, turn_bound: false,
    early: 0, early_pending: 0, early_max: 2,
    handle_out: false, prompted: false,
    sent: false, acked: false, rejected: false,
    events: 0, events_at_seal: 0, denials: 0,
    sealed: false, cancelled: false, failed: false, tool_seen: false,
    interrupt_sent: false, interrupt_acked: false, interrupts: 0,
    done: false, unknown: false, retryable: false, granted: false, closed: false,
    spawns: 0, reaps: 0, releases: 0, closes: 0,
    unconsumed: false,
    stdin_open: false, out_open: false, exited: false, clean: false,
    termed: false, group_killed: false, overrun: false
  }

  var op: str
  var s: State

  // ---- helpers ---------------------------------------------------------------
  pure def live(x: State): int = x.spawns - x.reaps - x.releases

  pure def live_phase(x: State): bool =
    or { x.phase == "Spawned", x.phase == "Init", x.phase == "Negotiated", x.phase == "Thread",
         x.phase == "Ready", x.phase == "Starting", x.phase == "Active", x.phase == "Settling" }

  pure def may_emit(x: State): bool = and { x.phase == "Active", not(x.sealed), not(x.cancelled) }

  pure def seal(x: State): State = { ...x, sealed: true, events_at_seal: x.events }

  pure def stop(x: State): State =
    { ...x, sealed: true, events_at_seal: x.events, pending: 0, early: 0, early_pending: 0,
      stdin_open: false, phase: "Stopped" }

  pure def fail_turn(x: State): State =
    if (or { x.phase == "Stopped", x.phase == "Fresh" }) x else stop({ ...x, failed: true })

  // ---- replies -----------------------------------------------------------------
  pure def kept(x: State): bool = x.mode != "ephemeral"

  // A kept conversation that was not created or continued: a typed refusal,
  // and no prompt can follow it.
  pure def refuse(x: State, x1: State): State =
    fail_turn({ ...x1, refused: and { kept(x), x.pending == 2 } })

  pure def accept_error(x: State, x1: State): State =
    if (x.pending == 3) fail_turn({ ...x1, rejected: true })
    else if (x.pending == 4) { ...x1, interrupt_acked: true }
    else refuse(x, x1)

  pure def accept(x: State, shape: str, valid: bool): State = {
    val x1 = { ...x, pending: 0, last_accept: x.pending }
    if (shape == "error") accept_error(x, x1)
    else if (not(valid)) fail_turn(x1)
    else if (x.pending == 1) { ...x1, phase: "Negotiated" }
    else if (x.pending == 2) { ...x1, thread_bound: true, phase: "Ready" }
    else if (x.pending == 3)
      { ...x1, turn_bound: true, acked: true, phase: "Active", early_pending: x.early, early: 0 }
    else { ...x1, interrupt_acked: true }
  }

  // shape: result|error|both|neither; idk: int|str|none; matches: the integer
  // ID equals the pending ID.
  pure def reply_step(x: State, shape: str, idk: str, matches: bool, valid: bool): State =
    if (not(live_phase(x))) x
    else if (or { shape == "both", shape == "neither", idk == "none" }) fail_turn(x)
    else if (or { x.pending == 0, idk != "int", not(matches) }) x
    else accept(x, shape, valid)

  // ---- notices -----------------------------------------------------------------
  pure def scope_for(x: State): str = if (x.phase == "Starting") "Candidate" else "Match"

  pure def count_event(x: State): State =
    if (may_emit(x)) { ...x, events: x.events + 1 } else x

  pure def match_note(x: State, nk: str): State =
    if (nk == "other") x
    else if (or { nk == "display", nk == "warn" }) count_event(x)
    else if (nk == "completed") stop({ ...x, terminal: "completed" })
    else if (nk == "failed") stop({ ...x, terminal: "failed", failed: true })
    else if (nk == "interrupted") stop({ ...x, terminal: "interrupted", failed: true })
    else if (nk == "bad") stop({ ...x, terminal: "bad", failed: true })
    else if (nk == "tool") fail_turn({ ...x, tool_seen: true })
    else if (nk == "limit") fail_turn({ ...x, limited: true })
    else fail_turn(x)

  pure def queue_note(x: State): State =
    if (x.early >= x.early_max) fail_turn(x) else { ...x, early: x.early + 1 }

  pure def starting_note(x: State, scope: str): State =
    if (scope == "Conflict") fail_turn(x)
    else if (or { scope == "Candidate", scope == "Match" }) queue_note(x)
    else x

  pure def active_note(x: State, scope: str, nk: str): State =
    if (scope == "Conflict") fail_turn(x)
    else if (scope != "Match") x
    else match_note(x, nk)

  pure def note_step(x0: State, scope: str, nk: str, from_queue: bool): State = {
    val x = if (from_queue) { ...x0, early_pending: x0.early_pending - 1 } else x0
    if (x.phase == "Starting") starting_note(x, scope)
    else if (or { x.phase == "Active", x.phase == "Settling" }) active_note(x, scope, nk)
    else x
  }

  pure def g_note(x: State, from_queue: bool): bool =
    if (from_queue) x.early_pending > 0 else x.early_pending == 0

  // ---- requests ----------------------------------------------------------------
  pure def g_request(x: State): bool = and { live_phase(x), x.stdin_open }
  pure def request_step(x: State, known: bool, scope: str): State = {
    val x1 = { ...x, denials: x.denials + 1 }
    if (and { known, scope == "Match", may_emit(x) }) { ...x1, events: x1.events + 1 } else x1
  }

  // ---- guards ------------------------------------------------------------------
  pure def g_spawn(x: State): bool = and { x.phase == "Fresh", not(x.cancelled), live(x) == 0, x.spawns == 0 }
  pure def g_spawn_fail(x: State): bool = and { x.phase == "Fresh", x.spawns == 0 }
  pure def g_sent_initialize(x: State): bool = and { x.phase == "Spawned", x.stdin_open }
  pure def g_sent_initialized(x: State): bool = and { x.phase == "Negotiated", not(x.initialized), x.stdin_open }
  pure def g_sent_thread(x: State): bool = and { x.phase == "Negotiated", x.initialized, x.stdin_open }
  pure def g_open_done(x: State): bool = and { x.phase == "Ready", not(x.handle_out), not(x.cancelled) }
  pure def g_prompt_begin(x: State): bool =
    and { x.phase == "Ready", x.handle_out, not(x.prompted), not(x.cancelled) }
  pure def g_write_turn(x: State): bool = and { x.phase == "Ready", x.prompted, x.stdin_open }
  pure def g_sent_interrupt(x: State): bool =
    and { x.phase == "Settling", x.interrupt_sent, x.interrupts == 0, x.stdin_open }
  pure def g_cancel(x: State): bool = and { not(x.done), not(x.closed), not(x.cancelled) }
  pure def g_fail(x: State): bool = live_phase(x)
  pure def g_term(x: State): bool =
    and { x.phase == "Stopped", live(x) == 1, not(x.exited), not(x.termed) }
  pure def g_kill(x: State): bool =
    or {
      and { x.phase == "Stopped", x.termed, not(x.exited), not(x.group_killed), live(x) == 1 },
      and { live(x) == 1, x.exited, not(x.group_killed) }
    }
  pure def g_overrun(x: State): bool =
    and { x.phase == "Stopped", x.group_killed, not(x.exited), not(x.overrun) }
  pure def g_exit(x: State): bool = and { live(x) == 1, not(x.exited) }
  pure def g_close_pipes(x: State): bool = and { x.exited, or { x.stdin_open, x.out_open } }
  pure def g_reap(x: State): bool =
    and { live(x) == 1, x.exited, not(x.stdin_open), not(x.out_open), x.group_killed }
  // Release without a status (failed waitpid or lost ownership): no kill needed.
  pure def g_release(x: State): bool =
    and { live(x) == 1, x.exited, not(x.stdin_open), not(x.out_open) }
  pure def g_decide(x: State): bool = and { x.phase == "Stopped", not(x.done) }
  pure def g_close(x: State): bool =
    and { x.handle_out, x.done, not(x.closed), live(x) == 0, not(x.stdin_open), not(x.out_open) }

  // ---- effects -----------------------------------------------------------------
  pure def cancel_active(x: State, x1: State): State =
    if (and { x.stdin_open, not(x.interrupt_sent) })
      seal({ ...x1, interrupt_sent: true, early: 0, phase: "Settling" })
    else stop({ ...x1, failed: true })

  pure def e_cancel(x: State): State = {
    val x1 = { ...x, cancelled: true }
    if (x.phase == "Fresh") stop({ ...x1, failed: true })
    else if (x.phase == "Active") cancel_active(x, x1)
    else if (or { x.phase == "Settling", x.phase == "Stopped" }) seal(x1)
    else stop({ ...x1, failed: true })
  }

  pure def e_exit(x: State, ok: bool): State = {
    val x1 = { ...x, exited: true, clean: ok }
    if (live_phase(x)) fail_turn(x1) else x1
  }

  pure def e_decide(x: State): State = {
    val v =
      if (x.cancelled) "cancelled"
      else if (and { x.terminal == "completed", not(x.failed), not(x.tool_seen) }) "success"
      else if (x.terminal == "interrupted") "cancelled"
      else "failed"
    val definitive = or { and { x.rejected, not(kept(x)) }, x.terminal == "completed", x.terminal == "failed", x.terminal == "interrupted" }
    { ...x, done: true, verdict: v, retryable: false,
      unknown: and { v != "success", x.sent, not(definitive) } }
  }

  // ---- actions -----------------------------------------------------------------
  action init_as(m: str): bool = all { op' = "init", s' = { ...init_state, mode: m } }
  action init = init_as("ephemeral")
  action init_any = { nondet m = Set("ephemeral", "create", "resume").oneOf() init_as(m) }

  action do_spawn = all { g_spawn(s), s' = { ...s, spawns: 1, phase: "Spawned", stdin_open: true, out_open: true }, op' = "spawn" }
  action do_spawn_fail = all { g_spawn_fail(s), s' = stop({ ...s, failed: true }), op' = "spawn_fail" }
  action do_sent_initialize = all { g_sent_initialize(s), s' = { ...s, phase: "Init", pending: 1 }, op' = "sent_initialize" }
  action do_sent_initialized = all { g_sent_initialized(s), s' = { ...s, initialized: true }, op' = "sent_initialized" }
  action do_sent_thread = all { g_sent_thread(s), s' = { ...s, phase: "Thread", pending: 2 }, op' = "sent_thread" }
  action do_open_done = all { g_open_done(s), s' = { ...s, handle_out: true }, op' = "open_done" }
  action do_prompt_begin = all { g_prompt_begin(s), s' = { ...s, prompted: true }, op' = "prompt_begin" }
  action do_write_turn_part = all { g_write_turn(s), s' = { ...s, sent: true }, op' = "write_turn_part" }
  action do_sent_turn = all { g_write_turn(s), s' = { ...s, sent: true, phase: "Starting", pending: 3 }, op' = "sent_turn" }
  action do_sent_interrupt = all { g_sent_interrupt(s), s' = { ...s, interrupts: 1, pending: 4 }, op' = "sent_interrupt" }

  action do_reply_ok = all { s' = reply_step(s, "result", "int", true, true), op' = "reply_ok" }
  action do_reply_invalid = all { s' = reply_step(s, "result", "int", true, false), op' = "reply_invalid" }
  action do_reply_limits = all {
    s.pending == 2,
    s' = fail_turn({ ...s, pending: 0, last_accept: 2, limited: true }),
    op' = "reply_limits"
  }
  action do_reply_err = all { s' = reply_step(s, "error", "int", true, false), op' = "reply_err" }
  action do_reply_dup = all { s' = reply_step(s, "result", "int", false, true), op' = "reply_dup" }
  action do_reply_future = all { s' = reply_step(s, "result", "int", false, true), op' = "reply_future" }
  action do_reply_str = all { s' = reply_step(s, "result", "str", true, true), op' = "reply_str" }
  action do_reply_both = all { s' = reply_step(s, "both", "int", true, true), op' = "reply_both" }
  action do_reply_noid = all { s' = reply_step(s, "result", "none", false, true), op' = "reply_noid" }

  action do_request_tool = all {
    g_request(s), s.sent,
    s' = fail_turn({ ...s, denials: s.denials + 1, tool_seen: true }),
    op' = "request_tool"
  }
  action do_request_known_match = all { g_request(s), s' = request_step(s, true, "Match"), op' = "request_known_match" }
  action do_request_known_other = all { g_request(s), s' = request_step(s, true, "Foreign"), op' = "request_known_other" }
  action do_request_unknown = all { g_request(s), s' = request_step(s, false, "Match"), op' = "request_unknown" }

  action do_note_display = all { g_note(s, false), s' = note_step(s, scope_for(s), "display", false), op' = "note_display" }
  action do_note_warn = all { g_note(s, false), s' = note_step(s, scope_for(s), "warn", false), op' = "note_warn" }
  action do_note_completed = all { g_note(s, false), s' = note_step(s, scope_for(s), "completed", false), op' = "note_completed" }
  action do_note_failed = all { g_note(s, false), s' = note_step(s, scope_for(s), "failed", false), op' = "note_failed" }
  action do_note_interrupted = all { g_note(s, false), s' = note_step(s, scope_for(s), "interrupted", false), op' = "note_interrupted" }
  action do_note_badstatus = all { g_note(s, false), s' = note_step(s, scope_for(s), "bad", false), op' = "note_badstatus" }
  action do_note_tool = all { g_note(s, false), s' = note_step(s, scope_for(s), "tool", false), op' = "note_tool" }
  action do_note_limit = all { g_note(s, false), s' = note_step(s, scope_for(s), "limit", false), op' = "note_limit" }
  action do_note_fatal = all { g_note(s, false), s' = note_step(s, scope_for(s), "fatal", false), op' = "note_fatal" }
  action do_note_other = all { g_note(s, false), s' = note_step(s, scope_for(s), "other", false), op' = "note_other" }
  action do_note_foreign = all { g_note(s, false), s' = note_step(s, "Foreign", "display", false), op' = "note_foreign" }
  action do_note_missing = all { g_note(s, false), s' = note_step(s, "Missing", "display", false), op' = "note_missing" }
  action do_note_conflict = all { g_note(s, false), s' = note_step(s, "Conflict", "display", false), op' = "note_conflict" }
  action do_drain_display = all { g_note(s, true), s' = note_step(s, "Match", "display", true), op' = "drain_display" }
  action do_drain_completed = all { g_note(s, true), s' = note_step(s, "Match", "completed", true), op' = "drain_completed" }
  action do_drain_foreign = all { g_note(s, true), s' = note_step(s, "Foreign", "display", true), op' = "drain_foreign" }

  action do_cancel = all { g_cancel(s), s' = e_cancel(s), op' = "cancel" }
  action do_deadline = all { g_fail(s), s' = fail_turn(s), op' = "deadline" }
  action do_fault = all { g_fail(s), s' = fail_turn(s), op' = "fault" }
  action do_eof = all { g_fail(s), s' = fail_turn(s), op' = "eof" }
  action do_term = all { g_term(s), s' = { ...s, termed: true }, op' = "term" }
  action do_kill = all { g_kill(s), s' = { ...s, group_killed: true }, op' = "kill" }
  action do_overrun = all { g_overrun(s), s' = { ...s, overrun: true }, op' = "overrun" }
  action do_exit_ok = all { g_exit(s), s' = e_exit(s, true), op' = "exit_ok" }
  action do_exit_bad = all { g_exit(s), s' = e_exit(s, false), op' = "exit_bad" }
  action do_close_pipes = all { g_close_pipes(s), s' = { ...s, stdin_open: false, out_open: false }, op' = "close_pipes" }
  action do_reap = all { g_reap(s), s' = { ...s, reaps: s.reaps + 1 }, op' = "reap" }
  action do_release = all {
    g_release(s),
    s' = { ...s, releases: s.releases + 1, unconsumed: true },
    op' = "release"
  }
  action do_decide = all { g_decide(s), s' = e_decide(s), op' = "decide" }
  action do_close = all { g_close(s), s' = { ...s, closed: true, closes: 1 }, op' = "close" }

  action step = any {
    do_spawn, do_spawn_fail, do_sent_initialize, do_sent_initialized, do_sent_thread, do_open_done,
    do_prompt_begin, do_write_turn_part, do_sent_turn, do_sent_interrupt,
    do_reply_ok, do_reply_invalid, do_reply_limits, do_reply_err, do_reply_dup, do_reply_future, do_reply_str,
    do_reply_both, do_reply_noid,
    do_request_tool, do_request_known_match, do_request_known_other, do_request_unknown,
    do_note_display, do_note_warn, do_note_completed, do_note_failed, do_note_interrupted,
    do_note_badstatus, do_note_tool, do_note_limit, do_note_fatal, do_note_other, do_note_foreign, do_note_missing,
    do_note_conflict, do_drain_display, do_drain_completed, do_drain_foreign,
    do_cancel, do_deadline, do_fault, do_eof, do_term, do_kill, do_overrun, do_exit_ok, do_exit_bad,
    do_close_pipes, do_reap, do_release, do_decide, do_close
  }

  // ---- properties --------------------------------------------------------------
  // At most one live child, reaps <= spawns, no grant, no event after the seal,
  // pending IDs only in their own phase, success only from an explicit matching
  // completion on a bound and acknowledged turn that was never cancelled,
  // uncertainty only after a write and never alongside success, no terminal
  // ownership at close, one close, one interrupt, never retryable.
  val safe: bool = and {
    live(s) <= 1, live(s) >= 0, s.reaps + s.releases <= s.spawns, s.spawns <= 1,
    or { not(s.unconsumed), and { s.releases == 1, s.reaps == 0 } },
    not(s.granted), not(s.retryable), s.closes <= 1, s.interrupts <= 1,
    or { not(s.sealed), s.events == s.events_at_seal },
    s.pending >= 0, s.pending <= 4, s.early <= s.early_max, s.early >= 0, s.early_pending >= 0,
    or { s.pending != 1, s.phase == "Init" },
    or { s.pending != 2, s.phase == "Thread" },
    or { s.pending != 3, and { s.phase == "Starting", s.sent } },
    or { s.pending != 4, and { s.phase == "Settling", s.interrupts == 1 } },
    or { not(s.turn_bound), and { s.acked, s.sent } },
    or { s.verdict != "success",
         and { s.terminal == "completed", s.turn_bound, s.acked, not(s.cancelled),
               not(s.tool_seen), not(s.failed) } },
    or { s.terminal != "completed", s.turn_bound },
    or { not(s.unknown), and { s.sent, s.verdict != "success" } },
    or { not(s.limited), and { s.failed, s.verdict != "success", not(s.refused) } },
    s.mode.in(Set("ephemeral", "create", "resume")),
    or { not(s.refused), and { kept(s), not(s.sent), not(s.prompted), not(s.handle_out),
         not(s.thread_bound), not(s.unknown), s.events == 0, s.phase == "Stopped", s.verdict != "success" } },
    or { not(and { s.done, kept(s), s.rejected, s.verdict != "success" }), s.unknown },
    or { not(s.closed), and { live(s) == 0, not(s.stdin_open), not(s.out_open) } }
  }

  // ---- fixed runs --------------------------------------------------------------
  // Shared prefix: negotiated, thread bound, handle returned, turn written.
  run open_prefix = init
    .then(do_spawn).then(do_sent_initialize).then(do_reply_ok).then(do_sent_initialized)
    .then(do_sent_thread).then(do_reply_ok).then(do_open_done)
    .then(do_prompt_begin).then(do_sent_turn)

  run success_run = open_prefix
    .then(do_reply_ok).then(do_note_display).then(do_note_completed).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill).then(do_reap).then(do_close)
    .expect(and { s.verdict == "success", s.phase == "Stopped", s.reaps == 1, s.closes == 1,
                  s.events == 1, not(s.unknown), safe })

  // Open failure: rollback finishes locally and the core never closes.
  run rollback_run = init
    .then(do_spawn).then(do_sent_initialize).then(do_reply_err).then(do_decide)
    .then(do_term).then(do_kill).then(do_exit_bad).then(do_close_pipes).then(do_reap)
    .expect(and { s.verdict == "failed", s.closes == 0, s.reaps == 1, not(s.handle_out), safe })

  run spawn_failure_run = init
    .then(do_spawn_fail).then(do_decide)
    .expect(and { s.verdict == "failed", s.spawns == 0, not(s.unknown), safe })

  // Notices before turn/start is answered: retained, then processed in order
  // once the pair is bound.
  run early_terminal_run = open_prefix
    .then(do_note_display).then(do_note_completed).then(do_reply_ok)
    .then(do_drain_display).then(do_drain_completed).then(do_decide)
    .expect(and { s.verdict == "success", s.events == 1, s.early_pending == 0, safe })

  // Acknowledgement alone never completes: EOF after the reply is unknown.
  run ack_only_run = open_prefix
    .then(do_reply_ok).then(do_eof).then(do_decide)
    .expect(and { s.verdict == "failed", s.unknown, s.acked, s.terminal == "none", safe })

  // Stale, duplicate, future, string-lookalike and colliding IDs change nothing.
  run collision_run = open_prefix
    .then(do_reply_dup).then(do_reply_future).then(do_reply_str).then(do_request_known_match)
    .then(do_request_unknown)
    .then(do_reply_ok).then(do_note_completed).then(do_decide)
    .expect(and { s.verdict == "success", s.denials == 2, s.last_accept == 3, safe })

  // The same stale replies and colliding requests leave the pending ID alone.
  run collision_pending_run = open_prefix
    .then(do_reply_dup).then(do_reply_future).then(do_reply_str).then(do_request_known_match)
    .then(do_request_unknown)
    .expect(and { s.pending == 3, s.phase == "Starting", s.denials == 2, not(s.acked), safe })

  run rejection_run = open_prefix
    .then(do_reply_err).then(do_decide)
    .expect(and { s.verdict == "failed", s.rejected, not(s.unknown), s.pending == 0, safe })

  run partial_write_run = init
    .then(do_spawn).then(do_sent_initialize).then(do_reply_ok).then(do_sent_initialized)
    .then(do_sent_thread).then(do_reply_ok).then(do_open_done).then(do_prompt_begin)
    .then(do_write_turn_part).then(do_fault).then(do_decide)
    .expect(and { s.verdict == "failed", s.unknown, s.sent, s.pending == 0, safe })

  run cancel_interrupt_run = open_prefix
    .then(do_reply_ok).then(do_cancel).then(do_sent_interrupt).then(do_reply_ok)
    .then(do_note_interrupted).then(do_decide)
    .expect(and { s.verdict == "cancelled", s.interrupts == 1, s.interrupt_acked, not(s.unknown), safe })

  // A terminal can establish the outcome before the interrupt reply arrives.
  run terminal_before_reply_run = open_prefix
    .then(do_reply_ok).then(do_cancel).then(do_sent_interrupt).then(do_note_interrupted)
    .then(do_reply_ok).then(do_decide)
    .expect(and { s.verdict == "cancelled", not(s.interrupt_acked), s.pending == 0, safe })

  // Cancellation stays primary even when the matching completion arrives.
  run cancel_primary_run = open_prefix
    .then(do_reply_ok).then(do_cancel).then(do_sent_interrupt).then(do_note_completed)
    .then(do_decide)
    .expect(and { s.verdict == "cancelled", s.terminal == "completed", not(s.unknown), safe })

  run cancel_before_prompt_run = init
    .then(do_spawn).then(do_sent_initialize).then(do_reply_ok).then(do_sent_initialized)
    .then(do_sent_thread).then(do_reply_ok).then(do_open_done).then(do_cancel).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill).then(do_reap).then(do_close)
    .expect(and { s.verdict == "cancelled", not(s.sent), not(s.unknown), s.closes == 1, safe })

  run deadline_run = open_prefix
    .then(do_deadline).then(do_decide)
    .expect(and { s.verdict == "failed", s.unknown, s.pending == 0, safe })

  run tool_run = open_prefix
    .then(do_reply_ok).then(do_note_tool).then(do_decide)
    .expect(and { s.verdict == "failed", s.tool_seen, safe })

  run denial_run = open_prefix
    .then(do_reply_ok).then(do_request_known_match).then(do_request_known_other).then(do_note_completed)
    .then(do_decide)
    .expect(and { s.verdict == "success", s.denials == 2, s.events == 1, not(s.granted), safe })

  run foreign_run = open_prefix
    .then(do_reply_ok).then(do_note_foreign).then(do_note_missing).then(do_note_display)
    .then(do_note_conflict).then(do_decide)
    .expect(and { s.verdict == "failed", s.events == 1, safe })

  run foreign_only_run = open_prefix
    .then(do_reply_ok).then(do_note_foreign).then(do_note_missing).then(do_note_display)
    .expect(and { s.events == 1, s.phase == "Active", safe })

  run early_overflow_run = open_prefix
    .then(do_note_display).then(do_note_display).then(do_note_display).then(do_decide)
    .expect(and { s.verdict == "failed", s.early == 0, s.unknown, safe })

  // The child is killed after the turn; a reap overrun is a cleanup fault, not
  // a verdict change.
  run overrun_run = open_prefix
    .then(do_reply_ok).then(do_note_completed).then(do_decide)
    .then(do_term).then(do_kill).then(do_overrun).then(do_exit_bad).then(do_close_pipes).then(do_reap)
    .then(do_close)
    .expect(and { s.verdict == "success", s.overrun, s.reaps == 1, s.closes == 1, safe })

  // A group member keeps stdout open: the pipe is closed by the driver and the
  // group is killed before the leader identity is released.
  run held_pipe_run = open_prefix
    .then(do_reply_ok).then(do_note_completed).then(do_decide).then(do_exit_ok)
    .then(do_kill).then(do_close_pipes).then(do_reap).then(do_close)
    .expect(and { s.verdict == "success", s.group_killed, s.closes == 1, safe })

  // Lost ownership after a decided success: the leader is released with no kill
  // and no reap (no phantom operations), the verdict is untouched and the
  // missing status is a cleanup fault reported through close.
  run lost_release_run = open_prefix
    .then(do_reply_ok).then(do_note_completed).then(do_decide).then(do_exit_bad)
    .then(do_close_pipes).then(do_release).then(do_close)
    .expect(and { s.verdict == "success", s.unconsumed, s.releases == 1, s.reaps == 0,
                  not(s.group_killed), s.closes == 1, safe })

  // A lost leader status before any decision: the transport fault comes first
  // (it is the primary error), then the exit observation is the physical
  // consequence; the leader is released with no signal and no reap.
  run lost_before_decision_run = open_prefix
    .then(do_reply_ok).then(do_fault).then(do_decide).then(do_exit_bad)
    .then(do_close_pipes).then(do_release).then(do_close)
    .expect(and { s.verdict == "failed", s.unconsumed, s.releases == 1, s.reaps == 0,
                  not(s.group_killed), s.closes == 1, safe })

  // A failed waitpid after the residual kill: released, never counted as a reap.
  run failed_wait_run = open_prefix
    .then(do_reply_ok).then(do_note_completed).then(do_decide).then(do_exit_ok)
    .then(do_kill).then(do_close_pipes).then(do_release).then(do_close)
    .expect(and { s.verdict == "success", s.unconsumed, s.reaps == 0, s.releases == 1,
                  s.group_killed, s.closes == 1, safe })

  // A release is final: no reap, no second release.
  run release_is_final_run = open_prefix
    .then(do_reply_ok).then(do_note_completed).then(do_decide).then(do_exit_bad)
    .then(do_close_pipes).then(do_release)
    .expect(and { not(g_reap(s)), not(g_release(s)), live(s) == 0, g_close(s), safe })

  run failed_status_run = open_prefix
    .then(do_reply_ok).then(do_note_failed).then(do_decide)
    .expect(and { s.verdict == "failed", s.terminal == "failed", not(s.unknown), safe })

  run bad_status_run = open_prefix
    .then(do_reply_ok).then(do_note_badstatus).then(do_decide)
    .expect(and { s.verdict == "failed", s.terminal == "bad", s.unknown, safe })

  run exit_before_terminal_run = open_prefix
    .then(do_reply_ok).then(do_exit_ok).then(do_decide)
    .expect(and { s.verdict == "failed", s.unknown, s.exited, s.phase == "Stopped", safe })

  // ---- kept conversations ------------------------------------------------------
  run ask_create = init_as("create").then(do_spawn).then(do_sent_initialize).then(do_reply_ok)
    .then(do_sent_initialized).then(do_sent_thread)
  run ask_resume = init_as("resume").then(do_spawn).then(do_sent_initialize).then(do_reply_ok)
    .then(do_sent_initialized).then(do_sent_thread)
  run create_run = ask_create.then(do_reply_ok).then(do_open_done).then(do_prompt_begin).then(do_sent_turn)
    .then(do_reply_ok).then(do_note_display).then(do_note_completed).then(do_decide)
    .then(do_exit_ok).then(do_kill).then(do_close_pipes).then(do_reap).then(do_close)
    .expect(and { s.mode == "create", s.verdict == "success", s.closes == 1, not(s.refused), safe })
  run resume_run = ask_resume.then(do_reply_ok).then(do_open_done).then(do_prompt_begin).then(do_sent_turn)
    .then(do_reply_ok).then(do_note_display).then(do_note_completed).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill).then(do_reap).then(do_close)
    .expect(and { s.mode == "resume", s.verdict == "success", s.closes == 1, not(s.refused), safe })
  run create_refused_run = ask_create.then(do_reply_err).then(do_decide)
    .expect(and { s.refused, s.verdict == "failed", not(s.sent), not(s.unknown), safe })
  run resume_refused_run = ask_resume.then(do_reply_err).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill).then(do_reap)
    .expect(and { s.refused, s.verdict == "failed", not(s.sent), not(s.unknown), s.closes == 0,
                  not(g_prompt_begin(s)), not(g_write_turn(s)), safe })
  run resume_mismatch_run = ask_resume.then(do_reply_invalid).then(do_decide)
    .expect(and { not(s.refused), not(s.thread_bound), not(s.sent), not(s.unknown), safe })
  run limits_refused_run = ask_resume.then(do_reply_limits).then(do_decide)
    .expect(and { s.limited, not(s.refused), not(s.sent), s.verdict == "failed", safe })
  run request_tool_run = open_prefix.then(do_request_tool).then(do_decide)
    .expect(and { s.tool_seen, s.denials == 1, s.unknown, s.verdict == "failed", safe })
  run reroute_run = open_prefix.then(do_reply_ok).then(do_note_limit).then(do_decide)
    .expect(and { s.limited, s.unknown, s.verdict == "failed", safe })
  run ephemeral_refused_run = init.then(do_spawn).then(do_sent_initialize).then(do_reply_ok)
    .then(do_sent_initialized).then(do_sent_thread).then(do_reply_err).then(do_decide)
    .expect(and { not(s.refused), s.verdict == "failed", not(s.unknown), safe })
  // A failed initialize says nothing about the conversation.
  run resume_init_error_run = init_as("resume").then(do_spawn).then(do_sent_initialize).then(do_reply_err)
    .then(do_decide).expect(and { not(s.refused), s.verdict == "failed", not(s.unknown), safe })
  // Lost before the answer: nobody refused, nothing of a prompt was sent.
  run resume_lost_asking_run = ask_resume.then(do_eof).then(do_decide)
    .expect(and { not(s.refused), not(s.sent), not(s.unknown), s.verdict == "failed", safe })
  // Lost between the answer and the prompt.
  run resume_lost_between_run = ask_resume.then(do_reply_ok).then(do_open_done).then(do_prompt_begin)
    .then(do_eof).then(do_decide)
    .expect(and { s.thread_bound, not(s.refused), not(s.sent), not(s.unknown), s.verdict == "failed", safe })
  run resume_lost_sent_run = ask_resume.then(do_reply_ok).then(do_open_done).then(do_prompt_begin)
    .then(do_write_turn_part).then(do_eof).then(do_decide)
    .expect(and { not(s.refused), s.sent, s.unknown, safe })
  // Refused after the prompt was sent: uncertain in a kept conversation.
  run resume_rejected_run = ask_resume.then(do_reply_ok).then(do_open_done).then(do_prompt_begin)
    .then(do_sent_turn).then(do_reply_err).then(do_decide)
    .expect(and { s.rejected, not(s.refused), s.unknown, not(s.retryable), safe })
  run resume_interrupt_run = ask_resume.then(do_reply_ok).then(do_open_done).then(do_prompt_begin)
    .then(do_sent_turn).then(do_reply_ok).then(do_cancel).then(do_sent_interrupt).then(do_reply_ok)
    .then(do_note_interrupted).then(do_decide)
    .expect(and { s.verdict == "cancelled", s.interrupts == 1, not(s.unknown), safe })
  run resume_cancel_asking_run = ask_resume.then(do_cancel).then(do_decide)
    .expect(and { s.verdict == "cancelled", not(s.refused), not(s.sent), not(s.unknown), safe })
}
