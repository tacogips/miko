module exposure {
  var op: str
  var positive: bool
  var prompted: bool
  var exposed: bool
  var accepted: bool
  var aborted: bool
  var terminal: bool
  var closed: bool
  // Explicit model selection: required by the profile, then acknowledged or refused.
  var required: bool
  var selected: bool
  var refused: bool

  action init = all {
    op' = "init", positive' = false, prompted' = false,
    exposed' = false, accepted' = false, aborted' = false, terminal' = false, closed' = false,
    required' = false, selected' = false, refused' = false,
  }
  action setup = all {
    not(prompted), not(closed), op' = "setup", positive' = false,
    prompted' = true, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
    required' = required, selected' = selected, refused' = refused,
  }
  // The profile latches its need for selection before any request is sent.
  action require = all {
    not(prompted), not(closed), not(required), op' = "require", positive' = false,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
    required' = true, selected' = selected, refused' = refused,
  }
  // One correlated outcome; positive means a successful acknowledgement.
  action choose_model(ack: bool): bool = all {
    required, not(exposed), not(selected), not(refused), not(closed), op' = "select", positive' = ack,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
    required' = required, selected' = ack, refused' = not(ack),
  }
  action write(p: bool): bool = all {
    prompted, not(closed), not(terminal), not(aborted), (not(required) or (selected and not(refused))),
    op' = "write", positive' = p,
    prompted' = prompted, exposed' = (exposed or p), accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
    required' = required, selected' = selected, refused' = refused,
  }
  action accept = all {
    prompted, exposed, not(accepted), not(terminal), not(aborted), not(closed),
    op' = "accept", positive' = false, prompted' = prompted, exposed' = exposed,
    accepted' = true, aborted' = aborted, terminal' = terminal, closed' = closed,
    required' = required, selected' = selected, refused' = refused,
  }
  action finish = all {
    prompted, exposed, accepted, not(aborted), not(closed), not(terminal), op' = "finish", positive' = false,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = true, closed' = closed,
    required' = required, selected' = selected, refused' = refused,
  }
  action abort = all {
    prompted, not(aborted), not(closed), not(terminal), op' = "abort", positive' = false,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = true, terminal' = terminal, closed' = closed,
    required' = required, selected' = selected, refused' = refused,
  }
  action close = all {
    not(closed), op' = "close", positive' = false, prompted' = prompted,
    exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = true,
    required' = required, selected' = selected, refused' = refused,
  }
  action step = {
    nondet p = Set(true, false).oneOf()
    any { setup, require, choose_model(p), write(p), accept, finish, abort, close }
  }
  val safe = (exposed implies prompted) and (terminal implies prompted)
    and (exposed implies (not(required) or selected))
    and (refused implies not(exposed))
    and (not(selected and refused))
  run exposure_run = init.then(setup).then(write(false)).then(write(true)).then(abort).then(close)
  run completion_run = init.then(setup).then(write(true)).then(accept).then(finish).then(close)
  // Selection is acknowledged, then the prompt is exposed and completes.
  run selection_run = init.then(require).then(setup).then(choose_model(true)).then(write(true)).then(accept).then(finish).then(close)
  // A refused selection never reaches a write and leaves the outcome known.
  run refusal_run = init.then(require).then(setup).then(choose_model(false)).then(abort).then(close)
}
