// Independent Quint model of one Pi RPC turn decision (pi_rpc/machine.odin):
// single prompt issuance, bounded display, ordered recovery, one terminal
// decision and one release.
//
// State is the record `s`; `op` records "init" initially and then the action
// taken, so every post-state carries the operation that produced it. Inputs
// are encoded in the operation name. Display is counted in units: the limit
// is three units (production: a third of the display limit per unit). Usage
// snapshots a and b stand for 7 input / 3 output and 456 input / 4 output; -1
// is an absent count. Summaries 1 and 2 stand for statuses 429 and 500.
//
// Checks (repository root):
//   mise exec -- quint typecheck pi_rpc/recovery.qnt
//   mise exec -- quint test pi_rpc/recovery.qnt --match '_run$'
//   mise exec -- quint run pi_rpc/recovery.qnt --invariant=safe
module recovery {
  type State = {
    phase: str, issued: int, exposed: bool, definitive: bool,
    tainted: bool, conflict: bool, ended: bool,
    texts: int, bytes: int, u_in: int, u_out: int, summary: int,
    fault: str, terminal: bool, success: bool, released: bool
  }

  val limit = 3

  val init_state: State = {
    phase: "Setup", issued: 0, exposed: false, definitive: false,
    tainted: false, conflict: false, ended: false,
    texts: 0, bytes: 0, u_in: -1, u_out: -1, summary: 0,
    fault: "None", terminal: false, success: false, released: false
  }

  var op: str
  var s: State

  // ---- helpers ---------------------------------------------------------------
  pure def usage_in(u: int): int = if (u == 1) 7 else if (u == 2) 456 else -1
  pure def usage_out(u: int): int = if (u == 1) 3 else if (u == 2) 4 else -1
  pure def with_usage(x: State, u: int): State = { ...x, u_in: usage_in(u), u_out: usage_out(u) }
  pure def cleared(x: State): State = { ...x, u_in: -1, u_out: -1 }

  pure def decide_fail(x: State, f: str, definitive: bool): State =
    { ...x, fault: f, terminal: true, success: false, phase: "Done",
      definitive: or { x.definitive, definitive } }

  pure def consistent(x: State, sm: int): bool =
    or { x.summary == 0, sm == 0, x.summary == sm }

  // ---- guards and effects ----------------------------------------------------
  pure def g_delta(x: State, k: int): bool =
    and { or { x.phase == "Streaming", x.phase == "Retrying" }, x.bytes + k <= limit }

  pure def e_delta(x: State, k: int): State =
    if (k == 0) x else { ...x, bytes: x.bytes + k, texts: x.texts + 1 }

  pure def g_failure(x: State, sm: int): bool =
    or { x.phase == "Streaming", x.phase == "Retrying",
         and { x.phase == "Failed", consistent(x, sm) } }

  pure def e_failure(x: State, sm: int): State =
    if (x.phase == "Streaming")
      cleared({ ...x, tainted: x.texts > 0, phase: "Failed", summary: sm })
    else if (x.phase == "Failed")
      { ...x, summary: if (sm != 0) sm else x.summary }
    else
      cleared({ ...x, conflict: true })

  pure def g_snapshot(x: State): bool =
    or { x.phase == "Streaming", x.phase == "Failed",
         and { x.phase == "Retrying", not(x.conflict), not(x.tainted) } }

  pure def e_snapshot(x: State, u: int): State =
    if (x.phase == "Streaming") with_usage(x, u)
    else if (x.phase == "Failed") x
    else { ...with_usage(x, u), phase: "Fresh" }

  pure def g_end(x: State, assistant: bool): bool =
    or { and { x.phase == "Streaming", not(x.ended) },
         x.phase == "Failed",
         and { x.phase == "Ended", assistant } }

  pure def e_end(x: State, assistant: bool, u: int): State = {
    val y = if (assistant) with_usage(x, u) else x
    if (x.phase == "Streaming") { ...y, ended: true }
    else if (x.phase == "Failed") x
    else { ...with_usage(x, u), phase: "Final" }
  }

  pure def g_settled(x: State): bool =
    or { x.phase == "Streaming", x.phase == "Final", x.phase == "Failed" }

  pure def e_settled(x: State): State =
    if (x.phase == "Failed") decide_fail(x, "Provider", true)
    else if (x.texts == 0) decide_fail(x, "Empty", true)
    else { ...x, phase: "Settled" }

  // ---- actions -----------------------------------------------------------------
  action init = all { op' = "init", s' = init_state }

  action do_setup_done = all { s.phase == "Setup", s' = { ...s, phase: "Ready" }, op' = "setup_done" }
  action do_write = all {
    s.phase == "Ready", s.issued == 0,
    s' = { ...s, phase: "Written", issued: 1, exposed: true }, op' = "write"
  }
  action do_started = all { s.phase == "Written", s' = { ...s, phase: "Streaming" }, op' = "started" }
  action do_handled = all { s.phase == "Written", s' = { ...s, phase: "Handled" }, op' = "handled" }

  action do_delta0 = all { g_delta(s, 0), s' = e_delta(s, 0), op' = "delta0" }
  action do_delta1 = all { g_delta(s, 1), s' = e_delta(s, 1), op' = "delta1" }
  action do_delta2 = all { g_delta(s, 2), s' = e_delta(s, 2), op' = "delta2" }

  action do_failure_plain = all { g_failure(s, 0), s' = e_failure(s, 0), op' = "failure_plain" }
  action do_failure_a = all { g_failure(s, 1), s' = e_failure(s, 1), op' = "failure_a" }
  action do_failure_b = all { g_failure(s, 2), s' = e_failure(s, 2), op' = "failure_b" }

  action do_snapshot_none = all { g_snapshot(s), s' = e_snapshot(s, 0), op' = "snapshot_none" }
  action do_snapshot_a = all { g_snapshot(s), s' = e_snapshot(s, 1), op' = "snapshot_a" }
  action do_snapshot_b = all { g_snapshot(s), s' = e_snapshot(s, 2), op' = "snapshot_b" }

  action do_retry_start = all {
    s.phase == "Failed", not(s.tainted), s' = { ...s, phase: "Retrying" }, op' = "retry_start"
  }
  action do_retry_end_ok = all { s.phase == "Fresh", s' = { ...s, phase: "Ended" }, op' = "retry_end_ok" }
  action do_retry_end_bad = all {
    or { s.phase == "Failed", s.phase == "Retrying", s.phase == "Fresh" },
    s' = decide_fail(s, "Provider", true), op' = "retry_end_bad"
  }

  action do_end_none = all { g_end(s, false), s' = e_end(s, false, 0), op' = "end_none" }
  action do_end_a = all { g_end(s, true), s' = e_end(s, true, 1), op' = "end_a" }
  action do_end_b = all { g_end(s, true), s' = e_end(s, true, 2), op' = "end_b" }

  action do_settled = all { g_settled(s), s' = e_settled(s), op' = "settled" }
  action do_drained = all {
    or { s.phase == "Settled", s.phase == "Handled" },
    s' = { ...s, phase: "Done", terminal: true, success: true, definitive: true }, op' = "drained"
  }
  action do_release = all { s.terminal, not(s.released), s' = { ...s, released: true }, op' = "release" }

  action do_fail_protocol = all { not(s.terminal), s' = decide_fail(s, "Protocol", false), op' = "fail_protocol" }
  action do_fail_process = all { not(s.terminal), s' = decide_fail(s, "Process", false), op' = "fail_process" }
  action do_fail_cancelled = all { not(s.terminal), s' = decide_fail(s, "Cancelled", false), op' = "fail_cancelled" }
  action do_fail_timeout = all { not(s.terminal), s' = decide_fail(s, "Timeout", false), op' = "fail_timeout" }
  action do_fail_memory = all { not(s.terminal), s' = decide_fail(s, "Memory", false), op' = "fail_memory" }

  action step = any {
    do_setup_done, do_write, do_started, do_handled,
    do_delta0, do_delta1, do_delta2,
    do_failure_plain, do_failure_a, do_failure_b,
    do_snapshot_none, do_snapshot_a, do_snapshot_b,
    do_retry_start, do_retry_end_ok, do_retry_end_bad,
    do_end_none, do_end_a, do_end_b,
    do_settled, do_drained, do_release,
    do_fail_protocol, do_fail_process, do_fail_cancelled, do_fail_timeout, do_fail_memory
  }

  // ---- properties --------------------------------------------------------------
  // Single issuance and exposure; the terminal decision is unique and final;
  // success is definitive and fault free; a recovered answer never follows a
  // mixed or conflicting attempt; failed usage is never inherited; the display
  // bound holds; release only after the decision.
  val safe: bool = and {
    s.issued <= 1, s.exposed == (s.issued == 1),
    s.terminal == (s.phase == "Done"),
    or { not(s.success), and { s.terminal, s.definitive, s.exposed, s.fault == "None" } },
    or { s.success, s.fault != "None", not(s.terminal) },
    or { s.fault == "None", and { s.terminal, not(s.success) } },
    or { not(s.released), s.terminal },
    s.bytes <= limit, s.bytes >= 0, s.texts >= 0,
    or { s.texts > 0, s.bytes == 0 },
    or { not(or { s.phase == "Retrying", s.phase == "Fresh", s.phase == "Ended", s.phase == "Final" }),
         not(s.tainted) },
    or { not(or { s.phase == "Fresh", s.phase == "Ended", s.phase == "Final" }), not(s.conflict) },
    or { s.phase != "Failed", and { s.u_in == -1, s.u_out == -1 } },
    or { not(s.success), s.phase == "Done" },
    or { not(and { s.exposed, not(s.definitive) }), not(s.success) }
  }

  // ---- fixed runs --------------------------------------------------------------
  run normal_run = init
    .then(do_setup_done).then(do_write).then(do_started).then(do_delta1)
    .then(do_snapshot_a).then(do_end_a).then(do_settled).then(do_drained).then(do_release)
    .expect(and { s.success, s.u_in == 7, s.u_out == 3, s.texts == 1, s.released, safe })

  // Handled alone is a success without text.
  run handled_run = init
    .then(do_setup_done).then(do_write).then(do_handled).then(do_drained).then(do_release)
    .expect(and { s.success, s.texts == 0, s.u_in == -1, safe })

  // A failed attempt, retry, fresh success, retry end and matching end, in order.
  run recovery_run = init
    .then(do_setup_done).then(do_write).then(do_started)
    .then(do_failure_a).then(do_retry_start).then(do_delta1).then(do_snapshot_none)
    .then(do_retry_end_ok).then(do_end_b).then(do_settled).then(do_drained).then(do_release)
    .expect(and { s.success, s.u_in == 456, s.u_out == 4, s.summary == 1, not(s.tainted), safe })

  // An unretried provider error is a definitive failure with its summary.
  run provider_run = init
    .then(do_setup_done).then(do_write).then(do_started)
    .then(do_failure_a).then(do_failure_plain).then(do_snapshot_b).then(do_end_b).then(do_settled).then(do_release)
    .expect(and { s.fault == "Provider", s.summary == 1, s.u_in == -1, not(s.success), safe })

  run retry_failure_run = init
    .then(do_setup_done).then(do_write).then(do_started)
    .then(do_failure_a).then(do_retry_start).then(do_retry_end_bad).then(do_release)
    .expect(and { s.fault == "Provider", s.definitive, not(s.success), safe })

  // Visible text before the failure forbids recovery.
  run mixed_run = init
    .then(do_setup_done).then(do_write).then(do_started)
    .then(do_delta1).then(do_failure_b).then(do_settled).then(do_release)
    .expect(and { s.tainted, s.fault == "Provider", s.summary == 2, safe })

  // A second failed attempt inside the retry blocks the fresh snapshot.
  run conflict_run = init
    .then(do_setup_done).then(do_write).then(do_started)
    .then(do_failure_a).then(do_retry_start).then(do_failure_plain).then(do_retry_end_bad).then(do_release)
    .expect(and { s.conflict, s.fault == "Provider", not(s.success), safe })

  run empty_run = init
    .then(do_setup_done).then(do_write).then(do_started).then(do_settled).then(do_release)
    .expect(and { s.fault == "Empty", s.definitive, not(s.success), safe })

  // Cancellation after exposure leaves the outcome unknown.
  run cancel_run = init
    .then(do_setup_done).then(do_write).then(do_started).then(do_delta1).then(do_fail_cancelled).then(do_release)
    .expect(and { s.fault == "Cancelled", s.exposed, not(s.definitive), not(s.success), safe })

  // Extra output after provisional success discards it.
  run late_run = init
    .then(do_setup_done).then(do_write).then(do_started).then(do_delta1).then(do_settled)
    .then(do_fail_protocol).then(do_release)
    .expect(and { s.fault == "Protocol", not(s.success), s.terminal, safe })

  // The display bound is exact: three units fit, nothing more.
  run cap_run = init
    .then(do_setup_done).then(do_write).then(do_started).then(do_delta2).then(do_delta1)
    .then(do_settled).then(do_drained).then(do_release)
    .expect(and { s.success, s.bytes == 3, s.texts == 2, safe })

  // A failure before the prompt is written is not an uncertain delivery.
  run early_failure_run = init
    .then(do_setup_done).then(do_fail_process).then(do_release)
    .expect(and { s.fault == "Process", not(s.exposed), s.issued == 0, safe })
}
