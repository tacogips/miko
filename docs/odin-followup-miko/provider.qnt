module provider {
  import driver.* from "../../codex/driver"

  run duplicate_terminal_run = open_prefix
    .then(do_reply_ok).then(do_reply_dup).then(do_note_display)
    .then(do_note_completed).then(do_note_completed).then(do_note_failed)
    .then(do_note_display).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill)
    .then(do_reap).then(do_close).then(do_note_interrupted).then(do_note_display)
    .expect(and { safe, s.verdict == "success", s.terminal == "completed",
      s.events == 1, s.closes == 1, s.reaps == 1, not(g_decide(s)), not(g_close(s)) })

  run early_stop_run = open_prefix
    .then(do_note_completed).then(do_note_display).then(do_reply_ok)
    .then(do_drain_completed).then(do_note_display).then(do_note_failed).then(do_decide)
    .expect(and { safe, s.early_pending == 0, s.events == 0, s.terminal == "completed" })

  run ack_only_cancel_run = open_prefix
    .then(do_reply_ok).then(do_note_display).then(do_cancel).then(do_sent_interrupt)
    .then(do_reply_ok).then(do_reply_dup).then(do_note_display).then(do_request_known_match)
    .then(do_deadline).then(do_note_completed).then(do_decide)
    .then(do_term).then(do_exit_bad).then(do_close_pipes).then(do_kill).then(do_reap).then(do_close)
    .expect(and { safe, s.events == 1, s.denials == 1, s.unknown, s.verdict == "cancelled",
      s.interrupt_acked, s.interrupts == 1, s.closes == 1, s.reaps == 1 })
}
