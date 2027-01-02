// Every reachable state of a kept conversation up to one event. Notices that do
// not depend on the mode are left to driver_bounded.qnt.
module driver_kept {
  import driver.* from "./driver"

  action init_kept = { nondet m = Set("create", "resume").oneOf() init_as(m) }

  action step_kept = all { s.events == 0, s.denials == 0, s.early == 0, any {
    do_spawn, do_spawn_fail, do_sent_initialize, do_sent_initialized, do_sent_thread, do_open_done,
    do_prompt_begin, do_write_turn_part, do_sent_turn, do_sent_interrupt,
    do_reply_ok, do_reply_invalid, do_reply_limits, do_reply_err, do_reply_dup, do_reply_both,
    do_note_completed, do_note_failed, do_note_interrupted,
    do_cancel, do_deadline, do_eof, do_exit_ok, do_exit_bad,
    do_term, do_kill, do_close_pipes, do_reap, do_release, do_decide, do_close } }
}
