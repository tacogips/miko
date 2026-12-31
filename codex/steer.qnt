// Follow-up correlation is modeled separately from the four fixed handshake
// IDs in driver. The pump supplies the observed write boundary and reply
// facts. A delivered result needs a complete write and exact matching ID.
module steer {
  type Input = { op: str, write: int, matched: bool, accepted: bool, rejected: bool }
  var inp: Input
  var result: int

  action init = all {
    inp' = { op: "init", write: 0, matched: false, accepted: false, rejected: false },
    result' = 0,
  }

  action lost(write: int): bool = all {
    inp' = { op: "lost", write: write, matched: false, accepted: false, rejected: false },
    result' = if (write == 0) 0 else if (write == 1) 2 else 3,
  }

  action reply(write: int, matched: bool, accepted: bool, rejected: bool): bool = all {
    inp' = { op: "reply", write: write, matched: matched, accepted: accepted, rejected: rejected },
    result' = if (write == 3 and matched and accepted != rejected)
              (if (accepted) 1 else 2)
              else 3,
  }

  action step = {
    nondet write = oneOf(Set(0, 1, 2, 3))
    nondet m = oneOf(Set(true, false))
    nondet a = oneOf(Set(true, false))
    nondet r = oneOf(Set(true, false))
    any { lost(write), reply(write, m, a, r) }
  }

  def safe = result == 1 implies inp.write == 3 and inp.matched and inp.accepted and not(inp.rejected)

  run cancelled_run = init.then(lost(1)).expect(result == 2 and safe)
  run partial_run = init.then(lost(2)).expect(result == 3 and safe)
  run late_run = init.then(lost(3)).expect(result == 3 and safe)
  run crossed_run = init.then(reply(3, false, true, false)).expect(result == 3 and safe)
  run delivered_run = init.then(reply(3, true, true, false)).expect(result == 1 and safe)
}
