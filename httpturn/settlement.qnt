// Independent Quint model of one HTTP turn settlement (httpturn/settle.odin):
// at most one send, one latched first failure, one valid terminal, an
// absorbing settled state and a known or uncertain outcome.
//
// State is the record `s`. `op` records "init" initially and then the action
// taken, so every post-state carries the operation that produced it and the
// replay selects the production call by that name. Variants ending in `_w`
// carry a possible write from the host. Statuses 429 and 302 stand for the
// refusals the driver preserves, and the accepted head is status 200. Delta and
// usage are limited to three events per run to keep the model finite, which
// only prunes runs. `retryable` is always false.
//
// Checks (repository root):
//   quint typecheck httpturn/settlement.qnt
//   quint test httpturn/settlement.qnt --match '_run$'
//   quint run httpturn/settlement.qnt --invariant=safe
module settlement {
  type State = {
    phase: str, fault: str, sends: int, head: bool, evidence: bool,
    trailer: bool, emits: int, stopped: bool, unknown: bool,
    retryable: bool, status: int
  }

  val init_state: State = {
    phase: "Idle", fault: "None", sends: 0, head: false, evidence: false,
    trailer: false, emits: 0, stopped: false, unknown: false,
    retryable: false, status: 0
  }

  var op: str
  var s: State

  // ---- decisions ---------------------------------------------------------------
  pure def settled(x: State): bool = or { x.phase == "Success", x.phase == "Failed" }

  pure def fail_s(x: State, f: str, w: bool): State =
    { ...x, phase: "Failed", fault: f, stopped: true,
      unknown: and { x.sends > 0, or { w, x.head } } }

  pure def core(x: State, inp: str, w: bool, st: int): State =
    if (inp == "Admit")
      (if (x.phase == "Idle") { ...x, phase: "Sent", sends: 1 } else fail_s(x, "Protocol", w))
    else if (inp == "Reject")
      (if (x.phase == "Idle") fail_s(x, "Admission", w) else fail_s(x, "Protocol", w))
    else if (inp == "Head")
      (if (x.phase == "Sent") { ...x, phase: "Body", head: true, status: st }
       else fail_s(x, "Protocol", w))
    else if (inp == "Bad_Status")
      (if (x.phase == "Sent")
         { ...fail_s({ ...x, head: true, status: st }, "Status", false), unknown: false }
       else fail_s(x, "Protocol", w))
    else if (inp == "Delta")
      (if (x.phase == "Body") { ...x, emits: x.emits + 1 }
       else if (x.phase == "Evidence") fail_s(x, "Late", w)
       else fail_s(x, "Protocol", w))
    else if (inp == "Usage")
      (if (x.phase == "Body") { ...x, emits: x.emits + 1 }
       else if (x.phase == "Evidence")
         (if (x.trailer) fail_s(x, "Late", w) else { ...x, emits: x.emits + 1 })
       else fail_s(x, "Protocol", w))
    else if (inp == "Terminal")
      (if (x.phase == "Body") { ...x, phase: "Evidence", evidence: true }
       else if (x.phase == "Evidence") fail_s(x, "Duplicate", w)
       else fail_s(x, "Protocol", w))
    else if (inp == "Trailer")
      (if (x.phase == "Evidence")
         (if (x.trailer) fail_s(x, "Duplicate", w) else { ...x, trailer: true })
       else fail_s(x, "Protocol", w))
    else if (inp == "Bad_Frame") fail_s(x, "Protocol", w)
    else if (inp == "Provider_Error") fail_s(x, "Provider", w)
    else if (inp == "Eof")
      (if (x.phase == "Evidence") { ...x, phase: "Success" }
       else if (or { x.phase == "Body", x.phase == "Sent" }) fail_s(x, "Missing", w)
       else fail_s(x, "Protocol", w))
    else if (inp == "Fail") fail_s(x, "Transport", w)
    else if (inp == "Cancel") fail_s(x, "Cancelled", w)
    else if (inp == "Expire") fail_s(x, "Expired", w)
    else if (inp == "Revoke") fail_s(x, "Revoked", w)
    else fail_s(x, "Sink", w)

  // Settled states absorb every input.
  pure def apply(x: State, inp: str, w: bool, st: int): State =
    if (settled(x)) x else core(x, inp, w, st)

  action fire(name: str, inp: str, w: bool, st: int): bool =
    all { s' = apply(s, inp, w, st), op' = name }

  // ---- actions -----------------------------------------------------------------
  action init = all { op' = "init", s' = init_state }

  action do_admit = fire("admit", "Admit", false, 0)
  action do_reject = fire("reject", "Reject", false, 0)
  action do_reject_w = fire("reject_w", "Reject", true, 0)
  action do_head = fire("head", "Head", false, 200)
  action do_head_w = fire("head_w", "Head", true, 200)
  action do_status_429 = fire("status_429", "Bad_Status", false, 429)
  action do_status_302 = fire("status_302", "Bad_Status", true, 302)
  action do_delta = all { s.emits < 3, fire("delta", "Delta", false, 0) }
  action do_usage = all { s.emits < 3, fire("usage", "Usage", false, 0) }
  action do_terminal = fire("terminal", "Terminal", false, 0)
  action do_trailer = fire("trailer", "Trailer", false, 0)
  action do_bad_frame = fire("bad_frame", "Bad_Frame", false, 0)
  action do_bad_frame_w = fire("bad_frame_w", "Bad_Frame", true, 0)
  action do_provider_error = fire("provider_error", "Provider_Error", false, 0)
  action do_provider_error_w = fire("provider_error_w", "Provider_Error", true, 0)
  action do_eof = fire("eof", "Eof", false, 0)
  action do_eof_w = fire("eof_w", "Eof", true, 0)
  action do_fail = fire("fail", "Fail", false, 0)
  action do_fail_w = fire("fail_w", "Fail", true, 0)
  action do_cancel = fire("cancel", "Cancel", false, 0)
  action do_cancel_w = fire("cancel_w", "Cancel", true, 0)
  action do_expire = fire("expire", "Expire", false, 0)
  action do_expire_w = fire("expire_w", "Expire", true, 0)
  action do_revoke = fire("revoke", "Revoke", false, 0)
  action do_revoke_w = fire("revoke_w", "Revoke", true, 0)
  action do_sink_stop = fire("sink_stop", "Sink_Stop", false, 0)
  action do_sink_stop_w = fire("sink_stop_w", "Sink_Stop", true, 0)

  action step = any {
    do_admit, do_reject, do_reject_w, do_head, do_head_w, do_status_429, do_status_302,
    do_delta, do_usage, do_terminal, do_trailer,
    do_bad_frame, do_bad_frame_w, do_provider_error, do_provider_error_w,
    do_eof, do_eof_w, do_fail, do_fail_w,
    do_cancel, do_cancel_w, do_expire, do_expire_w, do_revoke, do_revoke_w,
    do_sink_stop, do_sink_stop_w
  }

  // ---- properties --------------------------------------------------------------
  // One send at most and never retryable. A fault exists exactly when the turn
  // failed, and a failed turn stops delivery. Success needs the single send, an
  // accepted head, terminal evidence and no uncertainty. Nothing sent is never
  // uncertain and a refused status is known. Evidence follows a head and a
  // trailer follows evidence.
  val safe: bool = and {
    s.sends <= 1, s.sends >= 0, not(s.retryable),
    (s.fault == "None") == (s.phase != "Failed"),
    s.stopped == (s.phase == "Failed"),
    or { s.phase != "Success", and { s.sends == 1, s.head, s.evidence, not(s.unknown) } },
    or { s.sends > 0, not(s.unknown) },
    or { s.fault != "Status", not(s.unknown) },
    or { not(s.evidence), s.head },
    or { not(s.trailer), s.evidence },
    or { s.phase != "Idle", s.sends == 0 },
    or { s.phase != "Sent", and { s.sends == 1, not(s.head) } },
    or { s.phase != "Body", and { s.sends == 1, s.head, not(s.evidence) } },
    or { s.phase != "Evidence", and { s.sends == 1, s.head, s.evidence } },
    or { s.phase == "Failed", not(s.unknown) },
    s.emits >= 0
  }

  // ---- fixed runs --------------------------------------------------------------
  run success_run = init
    .then(do_admit).then(do_head).then(do_delta).then(do_usage).then(do_terminal)
    .then(do_usage).then(do_trailer).then(do_eof)
    .expect(and { s.phase == "Success", s.emits == 3, s.status == 200, not(s.unknown), safe })

  // A refusal is known and later input is absorbed with the status kept.
  run status_run = init
    .then(do_admit).then(do_status_429).then(do_delta).then(do_fail_w)
    .expect(and { s.fault == "Status", s.status == 429, not(s.unknown), s.stopped, safe })

  // A redirect is a refusal, never followed.
  run redirect_run = init
    .then(do_admit).then(do_status_302)
    .expect(and { s.fault == "Status", s.status == 302, not(s.unknown), s.sends == 1, safe })

  run admission_run = init
    .then(do_reject_w)
    .expect(and { s.fault == "Admission", s.sends == 0, not(s.unknown), safe })

  run missing_run = init
    .then(do_admit).then(do_head).then(do_delta).then(do_eof)
    .expect(and { s.fault == "Missing", s.unknown, s.emits == 1, safe })

  run empty_run = init
    .then(do_admit).then(do_eof)
    .expect(and { s.fault == "Missing", not(s.unknown), safe })

  run duplicate_run = init
    .then(do_admit).then(do_head).then(do_terminal).then(do_terminal)
    .expect(and { s.fault == "Duplicate", s.evidence, safe })

  run trailer_duplicate_run = init
    .then(do_admit).then(do_head).then(do_terminal).then(do_trailer).then(do_trailer)
    .expect(and { s.fault == "Duplicate", s.trailer, safe })

  run late_content_run = init
    .then(do_admit).then(do_head).then(do_terminal).then(do_delta)
    .expect(and { s.fault == "Late", s.unknown, s.emits == 0, safe })

  run late_usage_run = init
    .then(do_admit).then(do_head).then(do_terminal).then(do_trailer).then(do_usage)
    .expect(and { s.fault == "Late", s.trailer, safe })

  run provider_run = init
    .then(do_admit).then(do_head).then(do_delta).then(do_provider_error)
    .expect(and { s.fault == "Provider", s.unknown, safe })

  run provider_unsent_run = init
    .then(do_admit).then(do_provider_error)
    .expect(and { s.fault == "Provider", not(s.unknown), safe })

  run transport_clean_run = init
    .then(do_admit).then(do_fail)
    .expect(and { s.fault == "Transport", not(s.unknown), safe })

  run transport_wrote_run = init
    .then(do_admit).then(do_fail_w)
    .expect(and { s.fault == "Transport", s.unknown, safe })

  // A stop after terminal evidence fails the turn with the outcome unknown.
  run stop_after_evidence_run = init
    .then(do_admit).then(do_head).then(do_delta).then(do_terminal).then(do_cancel)
    .expect(and { s.fault == "Cancelled", s.evidence, s.unknown, s.stopped, safe })

  run expire_run = init
    .then(do_admit).then(do_expire_w)
    .expect(and { s.fault == "Expired", s.unknown, safe })

  run revoke_run = init
    .then(do_admit).then(do_head).then(do_revoke)
    .expect(and { s.fault == "Revoked", s.unknown, safe })

  run sink_run = init
    .then(do_admit).then(do_head).then(do_delta).then(do_sink_stop)
    .expect(and { s.fault == "Sink", s.unknown, s.emits == 1, safe })

  run protocol_run = init
    .then(do_head)
    .expect(and { s.fault == "Protocol", s.sends == 0, not(s.unknown), safe })

  run second_send_run = init
    .then(do_admit).then(do_admit)
    .expect(and { s.fault == "Protocol", s.sends == 1, not(s.unknown), safe })

  run bad_frame_run = init
    .then(do_admit).then(do_head).then(do_bad_frame)
    .expect(and { s.fault == "Protocol", s.unknown, safe })

  // Success absorbs a later failure, and a failure absorbs a later success.
  run absorb_success_run = init
    .then(do_admit).then(do_head).then(do_terminal).then(do_eof).then(do_fail_w).then(do_cancel_w)
    .expect(and { s.phase == "Success", s.fault == "None", not(s.unknown), not(s.stopped), safe })

  run absorb_failure_run = init
    .then(do_admit).then(do_head).then(do_fail).then(do_terminal).then(do_eof)
    .expect(and { s.fault == "Transport", s.phase == "Failed", not(s.evidence), safe })
}
