module host {
  import agent.* from "../../agent/agent"

  // Cancel must be forwarded by the adapter before prompt_done.
  run final_poll_run = init_with(10, 500, 4000)
    .then(start_open).then(open_ok).then(start_prompt)
    .then(event).then(event).then(cancel)
    .then(prompt_done(true, false, false, false)).then(close_done(true))
    .expect(and { safe, verdict == "cancelled", attempts == 1, waits == 0,
      total_events == 2, closes == 1, not(acquired) })
}
