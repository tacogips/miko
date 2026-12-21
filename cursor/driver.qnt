// Independent Quint model of one Cursor CLI turn decision (cursor/machine.odin):
// admission, a single spawn, ordered evidence, one terminal result, EOF and
// exit, one release and one commit. Nothing here models the operating system
// or the live CLI.
//
// State is the record `s`. `op` records "init" initially and then the action
// taken, so each post-state carries the operation that produced it. Actions
// whose name ends in a refusal (spawn_again, result_again, progress_late,
// session_conflict, commit_refused) model operations the production machine
// must refuse without changing state. Session IDs are the classes 1 and 2.
//
// Checks (repository root):
//   quint typecheck cursor/driver.qnt
//   quint test cursor/driver.qnt --match '_run$'
//   quint run cursor/driver.qnt --invariant=safe
module driver {
  type State = {
    phase: str, launches: int, terminals: int, session: int,
    spawned: bool, eof: bool, exited: bool, exit_clean: bool,
    released: bool, release_clean: bool, usage: bool,
    fault: str, success: bool
  }

  val init_state: State = {
    phase: "Fresh", launches: 0, terminals: 0, session: 0,
    spawned: false, eof: false, exited: false, exit_clean: false,
    released: false, release_clean: false, usage: false,
    fault: "None", success: false
  }

  var op: str
  var s: State

  // ---- helpers ---------------------------------------------------------------
  pure def decide(x: State, f: str): State = { ...x, phase: "Done", fault: f }
  pure def live(x: State): bool = or { x.phase == "Streaming", x.phase == "Staged" }
  pure def undecided(x: State): bool = and { x.phase != "Fresh", x.phase != "Done" }
  pure def g_spawn(x: State): bool = and { x.phase == "Admitted", x.launches == 0, not(x.spawned) }
  pure def g_result(x: State): bool = and { x.phase == "Streaming", x.terminals == 0 }
  pure def g_exit(x: State): bool = and { x.phase == "Staged", x.eof, not(x.exited) }
  pure def g_release(x: State): bool = and { x.spawned, not(x.released) }
  pure def g_commit(x: State): bool = and {
    x.phase == "Drained", x.spawned, x.eof, x.exited, x.exit_clean,
    x.released, x.release_clean, x.terminals == 1, x.fault == "None"
  }
  pure def class_ok(x: State, c: int): bool = and { live(x), or { x.session == 0, x.session == c } }

  // ---- actions -----------------------------------------------------------------
  action init = all { op' = "init", s' = init_state }

  action do_admit = all { s.phase == "Fresh", s' = { ...s, phase: "Admitted" }, op' = "admit" }
  action do_reject = all {
    or { s.phase == "Fresh", s.phase == "Admitted" }, s' = decide(s, "Invalid"), op' = "reject"
  }
  action do_launch_failed = all {
    s.phase == "Admitted", s.launches == 0, s' = decide(s, "Spawn"), op' = "launch_failed"
  }
  action do_spawn = all {
    g_spawn(s), s' = { ...s, launches: 1, spawned: true, phase: "Streaming" }, op' = "spawn"
  }
  action do_spawn_again = all { not(g_spawn(s)), s.spawned, s' = s, op' = "spawn_again" }

  action do_progress = all { s.phase == "Streaming", s' = s, op' = "progress" }
  action do_progress_late = all { s.phase == "Staged", s' = s, op' = "progress_late" }

  action do_session_a = all { class_ok(s, 1), s' = { ...s, session: 1 }, op' = "session_a" }
  action do_session_b = all { class_ok(s, 2), s' = { ...s, session: 2 }, op' = "session_b" }
  action do_session_conflict = all {
    live(s), s.session != 0, s' = s, op' = "session_conflict"
  }

  action do_result = all {
    g_result(s), s' = { ...s, terminals: 1, usage: false, phase: "Staged" }, op' = "result"
  }
  action do_result_usage = all {
    g_result(s), s' = { ...s, terminals: 1, usage: true, phase: "Staged" }, op' = "result_usage"
  }
  action do_result_blank = all { g_result(s), s' = decide(s, "Empty"), op' = "result_blank" }
  action do_result_again = all { not(g_result(s)), s.terminals == 1, s' = s, op' = "result_again" }

  action do_failure = all { live(s), s' = decide(s, "Protocol"), op' = "failure" }

  action do_eof = all {
    live(s), not(s.eof),
    s' = if (s.phase == "Streaming") decide({ ...s, eof: true }, "Protocol") else { ...s, eof: true },
    op' = "eof"
  }
  action do_exit_clean = all {
    g_exit(s), s' = { ...s, exited: true, exit_clean: true, phase: "Drained" }, op' = "exit_clean"
  }
  action do_exit_bad = all {
    g_exit(s), s' = decide({ ...s, exited: true, exit_clean: false }, "Exit"), op' = "exit_bad"
  }

  action do_cancel = all { undecided(s), s' = decide(s, "Cancelled"), op' = "cancel" }
  action do_expire = all { undecided(s), s' = decide(s, "Timeout"), op' = "expire" }

  action do_release_clean = all {
    g_release(s), s' = { ...s, released: true, release_clean: true }, op' = "release_clean"
  }
  action do_release_bad = all {
    g_release(s),
    s' = if (s.phase != "Done") decide({ ...s, released: true, release_clean: false }, "Release")
         else { ...s, released: true, release_clean: false },
    op' = "release_bad"
  }

  action do_commit = all { g_commit(s), s' = { ...s, phase: "Done", success: true }, op' = "commit" }
  action do_commit_refused = all { not(g_commit(s)), s.spawned, s' = s, op' = "commit_refused" }

  action step = any {
    do_admit, do_reject, do_launch_failed, do_spawn, do_spawn_again,
    do_progress, do_progress_late, do_session_a, do_session_b, do_session_conflict,
    do_result, do_result_usage, do_result_blank, do_result_again,
    do_failure, do_eof, do_exit_clean, do_exit_bad, do_cancel, do_expire,
    do_release_clean, do_release_bad, do_commit, do_commit_refused
  }

  // ---- properties --------------------------------------------------------------
  // At most one launch and one terminal result. Success carries every piece of
  // evidence, a clean joined release and no fault. A fault is never success.
  // A decided turn without success has a fault. Nothing is released that was
  // not spawned.
  val safe: bool = and {
    s.launches <= 1, s.spawned == (s.launches == 1), s.terminals <= 1,
    or { not(s.released), s.spawned },
    or { not(s.success), and {
      s.phase == "Done", s.fault == "None", s.terminals == 1, s.spawned, s.eof,
      s.exited, s.exit_clean, s.released, s.release_clean } },
    or { s.fault == "None", not(s.success) },
    or { s.phase != "Done", or { s.success, s.fault != "None" } },
    or { s.phase != "Drained", and {
      s.terminals == 1, s.exited, s.exit_clean, s.fault == "None", s.spawned, s.eof } },
    or { s.phase != "Staged", and { s.terminals == 1, s.fault == "None", s.spawned } },
    or { s.phase != "Streaming", and { s.fault == "None", s.spawned, s.terminals == 0 } }
  }

  // ---- fixed runs --------------------------------------------------------------
  run success_run = init
    .then(do_admit).then(do_spawn).then(do_progress).then(do_session_a).then(do_result_usage)
    .then(do_eof).then(do_exit_clean).then(do_commit_refused).then(do_release_clean).then(do_commit)
    .expect(and { s.success, s.usage, s.released, s.session == 1, s.launches == 1, safe })

  // Rejection before any effect: no child, nothing uncertain.
  run reject_run = init
    .then(do_admit).then(do_reject)
    .expect(and { s.fault == "Invalid", not(s.spawned), s.launches == 0, not(s.success), safe })

  run launch_failed_run = init
    .then(do_admit).then(do_launch_failed)
    .expect(and { s.fault == "Spawn", not(s.spawned), s.launches == 0, safe })

  // Cancellation after spawn: no success, the child is still released once.
  run cancel_run = init
    .then(do_admit).then(do_spawn).then(do_progress).then(do_cancel).then(do_release_clean)
    .expect(and { s.fault == "Cancelled", s.spawned, s.released, not(s.success), safe })

  run deadline_run = init
    .then(do_admit).then(do_spawn).then(do_expire).then(do_release_clean)
    .expect(and { s.fault == "Timeout", s.spawned, not(s.success), safe })

  // A duplicate terminal result and late records are refused without effect.
  run duplicate_run = init
    .then(do_admit).then(do_spawn).then(do_result).then(do_result_again).then(do_progress_late)
    .then(do_eof).then(do_exit_clean).then(do_release_clean).then(do_commit)
    .expect(and { s.success, s.terminals == 1, not(s.usage), safe })

  // An unknown outcome never relaunches, however often it is attempted.
  run retry_run = init
    .then(do_admit).then(do_spawn).then(do_progress).then(do_failure)
    .then(do_spawn_again).then(do_release_clean).then(do_spawn_again)
    .expect(and { s.fault == "Protocol", s.launches == 1, not(s.success), safe })

  run blank_run = init
    .then(do_admit).then(do_spawn).then(do_result_blank).then(do_release_clean)
    .expect(and { s.fault == "Empty", s.terminals == 0, not(s.success), safe })

  run conflict_run = init
    .then(do_admit).then(do_spawn).then(do_session_a).then(do_session_conflict).then(do_failure)
    .then(do_release_clean)
    .expect(and { s.fault == "Protocol", s.session == 1, not(s.success), safe })

  run exit_bad_run = init
    .then(do_admit).then(do_spawn).then(do_result).then(do_eof).then(do_exit_bad).then(do_release_clean)
    .then(do_commit_refused)
    .expect(and { s.fault == "Exit", not(s.exit_clean), not(s.success), safe })

  // A release overrun or loss fails a turn whose evidence was otherwise complete.
  run overrun_run = init
    .then(do_admit).then(do_spawn).then(do_result).then(do_eof).then(do_exit_clean)
    .then(do_release_bad).then(do_commit_refused)
    .expect(and { s.fault == "Release", s.released, not(s.release_clean), not(s.success), safe })

  run missing_terminal_run = init
    .then(do_admit).then(do_spawn).then(do_progress).then(do_eof).then(do_release_clean)
    .expect(and { s.fault == "Protocol", s.terminals == 0, not(s.success), safe })

  // Success is never granted before the child was joined.
  run unjoined_run = init
    .then(do_admit).then(do_spawn).then(do_result).then(do_eof).then(do_exit_clean)
    .then(do_commit_refused)
    .expect(and { not(s.success), not(s.released), s.phase == "Drained", safe })
}
