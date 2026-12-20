package main

import "core:mem"
import "core:os"
import acp ".."
import q "../../vendor/raven/quint-odin"

Row :: struct {
 op: string,
 positive, prompted, exposed, accepted, terminal, aborted, closed: bool,
 required, selected, refused: bool,
}
State :: struct {
 production: acp.State,
}
FIELDS := [?]string{"op", "positive", "prompted", "exposed", "accepted", "terminal", "aborted", "closed", "required", "selected", "refused"}

decode :: proc(row: q.Record, a: mem.Allocator) -> (r: Row, err: q.Decode_Error) {
 q.require_exact_fields(row, FIELDS[:]) or_return
 r.op = q.expect_string(q.field_value(row, "op")) or_return
 r.positive = q.expect_bool(q.field_value(row, "positive")) or_return
 r.prompted = q.expect_bool(q.field_value(row, "prompted")) or_return
 r.exposed = q.expect_bool(q.field_value(row, "exposed")) or_return
 r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
 r.aborted = q.expect_bool(q.field_value(row, "aborted")) or_return
 r.terminal = q.expect_bool(q.field_value(row, "terminal")) or_return
 r.closed = q.expect_bool(q.field_value(row, "closed")) or_return
 r.required = q.expect_bool(q.field_value(row, "required")) or_return
 r.selected = q.expect_bool(q.field_value(row, "selected")) or_return
 r.refused = q.expect_bool(q.field_value(row, "refused")) or_return
 return
}
init :: proc(s: ^State, a: Row) -> bool {
 if a.op != "init" || a.positive { return false }
 s^ = {}
 return true
}
step :: proc(s: ^State, a: Row) -> bool {
 switch a.op {
 case "setup":
  if a.positive || !acp.start_prompt(&s.production) { return false }
 case "require":
  if a.positive || !acp.require_selection(&s.production) { return false }
 case "select":
  if !acp.record_selection(&s.production, a.positive) { return false }
 case "write":
  if !s.production.prompted || s.production.closed || s.production.terminal || s.production.aborted { return false }
  // The production gate: a required selection must have been acknowledged.
  if !acp.may_write_prompt(s.production) { return false }
  acp.record_write(&s.production, 1 if a.positive else 0)
 case "accept":
  if a.positive || !acp.accept_prompt(&s.production) { return false }
 case "finish":
  if a.positive || !acp.finish_prompt(&s.production, true) { return false }
 case "abort":
  if a.positive || !acp.abort_prompt(&s.production) { return false }
 case "close":
  if a.positive || !acp.close_state(&s.production) { return false }
 case: return false
 }
 return true
}
compare :: proc(s: ^State, e: Row, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := true
 ok = q.check_field(diffs, "prompted", e.prompted, s.production.prompted) && ok
 ok = q.check_field(diffs, "exposed", e.exposed, s.production.exposed) && ok
 ok = q.check_field(diffs, "accepted", e.accepted, s.production.accepted) && ok
 ok = q.check_field(diffs, "aborted", e.aborted, s.production.aborted) && ok
 ok = q.check_field(diffs, "terminal", e.terminal, s.production.terminal) && ok
 ok = q.check_field(diffs, "closed", e.closed, s.production.closed) && ok
 ok = q.check_field(diffs, "required", e.required, s.production.required) && ok
 ok = q.check_field(diffs, "selected", e.selected, s.production.selected) && ok
 ok = q.check_field(diffs, "refused", e.refused, s.production.refused) && ok
 return ok
}
name :: proc(a: Row) -> string { return a.op }
main :: proc() {
 driver := q.Driver(State, Row, Row){name = "acp", decode_action = decode, decode_expected = decode, apply_init = init, apply_step = step, compare = compare, action_name = name}
 os.exit(q.run_cli(driver))
}
