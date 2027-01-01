// The connection lifecycle. A run represents ownership from start through join.
module connection {
  type State = { phase: str, command: str, verify: bool, mark: bool, confirmed: bool, open_runs: int }
  var s: State
  var op: str

  pure def fresh(phase: str): State =
    { phase: phase, command: "None", verify: false, mark: false, confirmed: false, open_runs: 0 }
  pure val initial = fresh("Absent")
  pure def idle(x: State): bool = x.command == "None"
  pure def mutable(x: State): bool = idle(x) and not(x.verify)
  pure def available(x: State): bool = x.phase != "Absent" and x.phase != "Replaced"
  pure def normal(x: State): bool = x.phase.in(Set("Found", "Cancelled", "Connected", "Expired"))
  pure def start(x: State, cmd: str): State = { ...x, command: cmd, open_runs: x.open_runs + 1 }
  pure def end(x: State): State = { ...x, command: "None", open_runs: x.open_runs - 1 }
  pure def back(x: State): State =
    { ...end(x), phase: if (x.mark) "Expired" else "Found", verify: false, confirmed: false }

  action init = all { s' = initial, op' = "init" }
  action do_find_ok = all { mutable(s), s' = fresh("Found"), op' = "find_ok" }
  action do_find_none = all { mutable(s), s' = initial, op' = "find_none" }
  action do_replace = all { idle(s), available(s), s' = fresh("Replaced"), op' = "replace" }
  action do_login_start = all { idle(s), s.phase.in(Set("Found", "Cancelled", "Expired")), s' = { ...start(s, "Login"), phase: "Connecting", confirmed: false }, op' = "login_start" }
  action do_status_start = all { idle(s), or { normal(s), s.verify }, s' = start(s, "Status"), op' = "status_start" }
  action do_logout_start = all { idle(s), normal(s), s' = { ...start(s, "Logout"), phase: "Found", confirmed: false }, op' = "logout_start" }
  action do_login_ok = all { s.command == "Login", s' = { ...end(s), verify: true, mark: false }, op' = "login_ok" }
  action do_login_fail = all { s.command == "Login", s' = back(s), op' = "login_fail" }
  action do_login_cancel = all { s.command == "Login", s' = { ...end(s), phase: "Cancelled" }, op' = "login_cancel" }
  action do_logout_ok = all { s.command == "Logout", s' = { ...end(s), mark: false }, op' = "logout_ok" }
  action do_logout_fail = all { s.command == "Logout", s' = back(s), op' = "logout_fail" }
  action do_yes = all { s.command == "Status", s' = { ...back(s), phase: if (s.mark) "Expired" else "Connected", confirmed: not(s.mark) }, op' = "yes" }
  action do_no = all { s.command == "Status", s' = { ...back(s), phase: "Found", mark: false }, op' = "no" }
  action do_expired = all { s.command == "Status", s' = { ...back(s), phase: "Expired", mark: true }, op' = "expired" }
  action do_unknown = all { s.command == "Status", s' = back(s), op' = "unknown" }
  action do_refuse = all { idle(s), s.phase == "Connected", s' = { ...s, phase: "Expired", mark: true, confirmed: false }, op' = "refuse" }

  action step = any {
    do_find_ok,
    do_find_none,
    do_replace,
    do_login_start,
    do_status_start,
    do_logout_start,
    do_login_ok,
    do_login_fail,
    do_login_cancel,
    do_logout_ok,
    do_logout_fail,
    do_yes,
    do_no,
    do_expired,
    do_unknown,
    do_refuse,
  }

  val safe = all {
    s.open_runs == (if (idle(s)) 0 else 1),
    not(available(s)) implies (idle(s) and not(s.verify) and not(s.mark)),
    (s.phase == "Connected") implies (s.confirmed and not(s.mark) and (idle(s) or s.command == "Status")),
    (s.phase == "Cancelled") implies (idle(s) or s.command == "Status"),
    (s.phase == "Expired") implies s.mark,
    (s.phase == "Connecting") == (s.command == "Login" or s.verify),
  }

  val progress = any {
    mutable(s),
    idle(s) and available(s),
    s.command.in(Set("Login", "Logout", "Status")),
  }

  run login_run = init.then(do_find_ok).then(do_login_start).then(do_login_ok).then(do_status_start).then(do_yes)
    .expect(safe and (s.phase == "Connected"))
  run login_refused_run = init.then(do_find_ok).then(do_login_start).then(do_login_ok).then(do_status_start).then(do_no)
    .expect(safe and (s.phase == "Found"))
  run cancel_run = init.then(do_find_ok).then(do_login_start).then(do_login_cancel)
    .expect(safe and (s.phase == "Cancelled"))
  run expire_run = init.then(do_find_ok).then(do_status_start).then(do_expired)
    .expect(safe and (s.phase == "Expired"))
  run expire_yes_run = init.then(do_find_ok).then(do_status_start).then(do_yes).then(do_refuse).then(do_status_start).then(do_yes)
    .expect(safe and (s.phase == "Expired" and s.mark))
  run logout_run = init.then(do_find_ok).then(do_status_start).then(do_expired).then(do_logout_start).then(do_logout_ok)
    .expect(safe and (s.phase == "Found" and not(s.mark)))
  run logout_failed_run = init.then(do_find_ok).then(do_status_start).then(do_expired).then(do_logout_start).then(do_logout_fail)
    .expect(safe and (s.phase == "Expired" and s.mark))
  run replace_run = init.then(do_find_ok).then(do_status_start).then(do_yes).then(do_replace).then(do_find_ok)
    .expect(safe and (s.phase == "Found" and not(s.confirmed)))
  run replace_while_verifying_run = init.then(do_find_ok).then(do_login_start).then(do_login_ok).then(do_replace)
    .expect(safe and (s.phase == "Replaced" and not(s.verify)))
  run unknown_run = init.then(do_find_ok).then(do_login_start).then(do_login_ok).then(do_status_start).then(do_unknown)
    .expect(safe and (s.phase == "Found" and not(s.verify)))
  run failed_run = init.then(do_find_ok).then(do_login_start).then(do_login_fail).then(do_find_none)
    .expect(safe and (s.phase == "Absent"))
}
