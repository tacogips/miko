// Session state machine of package `agent` (agent/machine.odin, driven by run_turn).
//
// The model covers: ownership of the driver handle, prompt attempts, event
// visibility, cancellation, the retry budget and delay schedule, the primary
// outcome and the close count. It does not model transport, secrets, text or
// allocation; those are covered by the Odin tests.
//
// Every operation records itself in `op` and its inputs in the `in_*` variables
// of its own post-state, so a trace row alone says what happened. Initialization
// records op = "init". The replay driver (agent/replay) decodes the inputs and
// compares every other variable against the production machine.
//
// `safe` is written against the variables only, independent of the transition
// definitions. The g_* variables are ghost tripwires for the four forbidden
// behaviors; `safe` requires them to stay false.
module agent {
  // --- arithmetic shared with proofs/Agent.lean ---------------------------------
  pure def min2(a: int, b: int): int = if (a < b) a else b
  pure def max2(a: int, b: int): int = if (a > b) a else b
  pure def clampA(a: int): int = min2(10, max2(1, a))
  pure def clampI(i: int): int = min2(60000, i)
  pure def clampM(i: int, m: int): int = max2(clampI(i), min2(60000, m))
  pure def nextDelay(prev: int, mx: int): int = min2(mx, 2 * min2(prev, mx))

  // --- inputs of the last operation ---------------------------------------------
  var op: str
  var in_a: int
  var in_b: int
  var in_c: int
  var in_ok: bool
  var in_transport: bool
  var in_retryable: bool
  var in_unknown: bool

  // --- machine state --------------------------------------------------------------
  var phase: str
  var verdict: str
  var acquired: bool
  var ever_acquired: bool
  var cancelled: bool
  var close_failed: bool
  var opens: int
  var prompts: int
  var waits: int
  var closes: int
  var attempts: int
  var attempt_events: int
  var total_events: int
  var max_attempts: int
  var initial: int
  var maximum: int
  var cur_delay: int
  var next_wait: int

  // --- ghost tripwires ------------------------------------------------------------
  var g_event_retry: bool
  var g_cancel_prompt: bool
  var g_success_cancelled: bool
  var g_no_owner: bool

  // --- groups of unchanged variables ----------------------------------------------
  action keepPhase = all { phase' = phase, verdict' = verdict }
  action keepFlags = all {
    acquired' = acquired,
    ever_acquired' = ever_acquired,
    cancelled' = cancelled,
    close_failed' = close_failed,
  }
  action keepCounts = all {
    opens' = opens,
    prompts' = prompts,
    waits' = waits,
    closes' = closes,
    attempts' = attempts,
    attempt_events' = attempt_events,
    total_events' = total_events,
  }
  action keepPolicy = all {
    max_attempts' = max_attempts,
    initial' = initial,
    maximum' = maximum,
    cur_delay' = cur_delay,
    next_wait' = next_wait,
  }
  action keepGhost = all {
    g_event_retry' = g_event_retry,
    g_cancel_prompt' = g_cancel_prompt,
    g_success_cancelled' = g_success_cancelled,
    g_no_owner' = g_no_owner,
  }
  action setInputs(o: str, a: int, b: int, c: int, ok: bool, tr: bool, rt: bool, un: bool): bool = all {
    op' = o,
    in_a' = a,
    in_b' = b,
    in_c' = c,
    in_ok' = ok,
    in_transport' = tr,
    in_retryable' = rt,
    in_unknown' = un,
  }
  action noInputs(o: str): bool = setInputs(o, 0, 0, 0, false, false, false, false)

  // --- operations --------------------------------------------------------------------
  action init_with(ra: int, ri: int, rm: int): bool = all {
    setInputs("init", ra, ri, rm, false, false, false, false),
    phase' = "initial",
    verdict' = "pending",
    acquired' = false,
    ever_acquired' = false,
    cancelled' = false,
    close_failed' = false,
    opens' = 0,
    prompts' = 0,
    waits' = 0,
    closes' = 0,
    attempts' = 0,
    attempt_events' = 0,
    total_events' = 0,
    max_attempts' = clampA(ra),
    initial' = clampI(ri),
    maximum' = clampM(ri, rm),
    cur_delay' = clampI(ri),
    next_wait' = 0,
    g_event_retry' = false,
    g_cancel_prompt' = false,
    g_success_cancelled' = false,
    g_no_owner' = false,
  }

  action init = {
    nondet ra = Set(0, 1, 2, 3, 11).oneOf()
    nondet ri = Set(0, 500, 70000).oneOf()
    nondet rm = Set(0, 100, 4000).oneOf()
    init_with(ra, ri, rm)
  }

  // Cancellation latches until Terminal.
  action cancel = all {
    phase != "terminal",
    noInputs("cancel"),
    cancelled' = true,
    acquired' = acquired,
    ever_acquired' = ever_acquired,
    close_failed' = close_failed,
    keepPhase,
    keepCounts,
    keepPolicy,
    keepGhost,
  }

  // Validation failed before any callback.
  action reject = all {
    phase == "initial",
    noInputs("reject"),
    phase' = "terminal",
    verdict' = "failure",
    keepFlags,
    keepCounts,
    keepPolicy,
    keepGhost,
  }

  action start_open = all {
    phase == "initial",
    noInputs("start_open"),
    phase' = if (cancelled) "terminal" else "opening",
    verdict' = if (cancelled) "cancelled" else verdict,
    opens' = if (cancelled) opens else opens + 1,
    prompts' = prompts,
    waits' = waits,
    closes' = closes,
    attempts' = attempts,
    attempt_events' = attempt_events,
    total_events' = total_events,
    keepFlags,
    keepPolicy,
    keepGhost,
  }

  action open_ok = all {
    phase == "opening",
    noInputs("open_ok"),
    phase' = "ready",
    verdict' = verdict,
    acquired' = true,
    ever_acquired' = true,
    cancelled' = cancelled,
    close_failed' = close_failed,
    keepCounts,
    keepPolicy,
    keepGhost,
  }

  action open_fail = all {
    phase == "opening",
    noInputs("open_fail"),
    phase' = "terminal",
    verdict' = if (cancelled) "cancelled" else "failure",
    keepFlags,
    keepCounts,
    keepPolicy,
    keepGhost,
  }

  action start_prompt = {
    val starts = not(cancelled)
    all {
      phase == "ready",
      acquired,
      noInputs("start_prompt"),
      phase' = if (starts) "prompting" else "closing",
      verdict' = if (starts) verdict else "cancelled",
      opens' = opens,
      prompts' = if (starts) prompts + 1 else prompts,
      waits' = waits,
      closes' = closes,
      attempts' = if (starts) attempts + 1 else attempts,
      attempt_events' = if (starts) 0 else attempt_events,
      total_events' = total_events,
      keepFlags,
      keepPolicy,
      g_event_retry' = (g_event_retry or (starts and attempts > 0 and attempt_events > 0)),
      g_cancel_prompt' = (g_cancel_prompt or (starts and cancelled)),
      g_success_cancelled' = g_success_cancelled,
      g_no_owner' = (g_no_owner or (starts and not(acquired))),
    }
  }

  // Events are delivered only while the turn is live.
  action event = all {
    phase == "prompting",
    not(cancelled),
    noInputs("event"),
    attempt_events' = attempt_events + 1,
    total_events' = total_events + 1,
    opens' = opens,
    prompts' = prompts,
    waits' = waits,
    closes' = closes,
    attempts' = attempts,
    keepPhase,
    keepFlags,
    keepPolicy,
    keepGhost,
  }

  action prompt_done(ok: bool, tr: bool, rt: bool, un: bool): bool = {
    val retry = and {
      not(cancelled),
      not(ok),
      tr,
      rt,
      not(un),
      attempt_events == 0,
      attempts < max_attempts,
    }
    val succ = and { not(cancelled), ok }
    all {
      phase == "prompting",
      setInputs("prompt_done", 0, 0, 0, ok, tr, rt, un),
      phase' = if (retry) "backoff" else "closing",
      verdict' = if (cancelled) "cancelled" else if (ok) "success" else if (retry) verdict else "failure",
      next_wait' = if (retry) cur_delay else next_wait,
      cur_delay' = if (retry) nextDelay(cur_delay, maximum) else cur_delay,
      max_attempts' = max_attempts,
      initial' = initial,
      maximum' = maximum,
      keepFlags,
      keepCounts,
      g_event_retry' = (g_event_retry or (retry and attempt_events > 0)),
      g_cancel_prompt' = g_cancel_prompt,
      g_success_cancelled' = (g_success_cancelled or (succ and cancelled)),
      g_no_owner' = g_no_owner,
    }
  }

  action wait_done = all {
    phase == "backoff",
    noInputs("wait_done"),
    phase' = if (cancelled) "closing" else "ready",
    verdict' = if (cancelled) "cancelled" else verdict,
    waits' = if (cancelled) waits else waits + 1,
    opens' = opens,
    prompts' = prompts,
    closes' = closes,
    attempts' = attempts,
    attempt_events' = attempt_events,
    total_events' = total_events,
    keepFlags,
    keepPolicy,
    keepGhost,
  }

  action close_done(ok: bool): bool = all {
    phase == "closing",
    acquired,
    setInputs("close_done", 0, 0, 0, ok, false, false, false),
    phase' = "terminal",
    verdict' = verdict,
    acquired' = false,
    ever_acquired' = ever_acquired,
    cancelled' = cancelled,
    close_failed' = not(ok),
    closes' = closes + 1,
    opens' = opens,
    prompts' = prompts,
    waits' = waits,
    attempts' = attempts,
    attempt_events' = attempt_events,
    total_events' = total_events,
    keepPolicy,
    keepGhost,
  }

  // The finished turn stays finished.
  action idle = all {
    phase == "terminal",
    noInputs("idle"),
    keepPhase,
    keepFlags,
    keepCounts,
    keepPolicy,
    keepGhost,
  }

  action step = {
    nondet ok = Set(true, false).oneOf()
    nondet tr = Set(true, false).oneOf()
    nondet rt = Set(true, false).oneOf()
    nondet un = Set(true, false).oneOf()
    any {
      cancel,
      reject,
      start_open,
      open_ok,
      open_fail,
      start_prompt,
      event,
      prompt_done(ok, tr, rt, un),
      wait_done,
      close_done(ok),
      idle,
    }
  }

  // --- independent safety property ---------------------------------------------------
  val safe = and {
    // No prompt without ownership; attempts and prompts agree and stay in budget.
    prompts > 0 implies ever_acquired,
    attempts == prompts,
    prompts <= max_attempts,
    max_attempts >= 1 and max_attempts <= 10,
    initial <= maximum and maximum <= 60000,
    next_wait <= maximum,
    cur_delay <= maximum,
    // At most A - 1 waits.
    waits <= attempts and waits < max_attempts,
    // A scheduled retry implies no output in that attempt and budget left.
    phase == "backoff" implies and { attempt_events == 0, attempts < max_attempts },
    // Ownership and exactly one close.
    closes <= 1,
    acquired implies closes == 0,
    acquired implies ever_acquired,
    phase == "terminal" implies and {
      not(acquired),
      verdict != "pending",
      closes == (if (ever_acquired) 1 else 0),
    },
    phase == "closing" implies acquired,
    phase == "prompting" implies acquired,
    // Events only inside a prompt.
    total_events >= attempt_events,
    attempt_events > 0 implies attempts > 0,
    // Forbidden behaviors.
    not(g_event_retry),
    not(g_cancel_prompt),
    not(g_success_cancelled),
    not(g_no_owner),
  }

  // --- fixed scenarios (`quint test`) -------------------------------------------------
  run success_run = init_with(2, 500, 4000)
    .then(start_open)
    .then(open_ok)
    .then(start_prompt)
    .then(event)
    .then(prompt_done(true, false, false, false))
    .then(close_done(true))
    .then(all {
      assert(verdict == "success" and closes == 1 and attempts == 1 and waits == 0 and not(close_failed)),
      idle,
    })

  run open_failure_run = init_with(2, 500, 4000)
    .then(start_open)
    .then(open_fail)
    .then(all {
      assert(verdict == "failure" and opens == 1 and prompts == 0 and closes == 0 and not(ever_acquired)),
      idle,
    })

  run retry_exhausted_run = init_with(2, 500, 4000)
    .then(start_open)
    .then(open_ok)
    .then(start_prompt)
    .then(prompt_done(false, true, true, false))
    .then(all { assert(phase == "backoff" and next_wait == 500), wait_done })
    .then(start_prompt)
    .then(prompt_done(false, true, true, false))
    .then(close_done(true))
    .then(all {
      assert(verdict == "failure" and attempts == 2 and prompts == 2 and waits == 1 and closes == 1),
      idle,
    })

  run cancel_wait_run = init_with(3, 500, 4000)
    .then(start_open)
    .then(open_ok)
    .then(start_prompt)
    .then(prompt_done(false, true, true, false))
    .then(cancel)
    .then(wait_done)
    .then(close_done(true))
    .then(all {
      assert(verdict == "cancelled" and attempts == 1 and waits == 0 and closes == 1),
      idle,
    })

  run partial_failure_run = init_with(2, 500, 4000)
    .then(start_open)
    .then(open_ok)
    .then(start_prompt)
    .then(event)
    .then(prompt_done(false, true, true, false))
    .then(close_done(true))
    .then(all {
      assert(verdict == "failure" and attempts == 1 and waits == 0 and total_events == 1 and closes == 1),
      idle,
    })

  run close_failure_run = init_with(2, 500, 4000)
    .then(start_open)
    .then(open_ok)
    .then(start_prompt)
    .then(prompt_done(true, false, false, false))
    .then(close_done(false))
    .then(all {
      assert(verdict == "success" and close_failed and closes == 1),
      idle,
    })

  // `quint test` only runs definitions whose names end in "Test" by default.
  run success_runTest = success_run
  run open_failure_runTest = open_failure_run
  run retry_exhausted_runTest = retry_exhausted_run
  run cancel_wait_runTest = cancel_wait_run
  run partial_failure_runTest = partial_failure_run
  run close_failure_runTest = close_failure_run
}
