module exposure {
  var op: str
  var positive: bool
  var prompted: bool
  var exposed: bool
  var accepted: bool
  var aborted: bool
  var terminal: bool
  var closed: bool

  action init = all {
    op' = "init", positive' = false, prompted' = false,
    exposed' = false, accepted' = false, aborted' = false, terminal' = false, closed' = false,
  }
  action setup = all {
    not(prompted), not(closed), op' = "setup", positive' = false,
    prompted' = true, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
  }
  action write(p: bool): bool = all {
    prompted, not(closed), not(terminal), not(aborted), op' = "write", positive' = p,
    prompted' = prompted, exposed' = (exposed or p), accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = closed,
  }
  action accept = all {
    prompted, exposed, not(accepted), not(terminal), not(aborted), not(closed),
    op' = "accept", positive' = false, prompted' = prompted, exposed' = exposed,
    accepted' = true, aborted' = aborted, terminal' = terminal, closed' = closed,
  }
  action finish = all {
    prompted, exposed, accepted, not(aborted), not(closed), not(terminal), op' = "finish", positive' = false,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = true, closed' = closed,
  }
  action abort = all {
    prompted, not(aborted), not(closed), not(terminal), op' = "abort", positive' = false,
    prompted' = prompted, exposed' = exposed, accepted' = accepted, aborted' = true, terminal' = terminal, closed' = closed,
  }
  action close = all {
    not(closed), op' = "close", positive' = false, prompted' = prompted,
    exposed' = exposed, accepted' = accepted, aborted' = aborted, terminal' = terminal, closed' = true,
  }
  action step = {
    nondet p = Set(true, false).oneOf()
    any { setup, write(p), accept, finish, abort, close }
  }
  val safe = (exposed implies prompted) and (terminal implies prompted)
  run exposure_run = init.then(setup).then(write(false)).then(write(true)).then(abort).then(close)
  run completion_run = init.then(setup).then(write(true)).then(accept).then(finish).then(close)
}
