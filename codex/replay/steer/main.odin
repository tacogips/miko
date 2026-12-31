package main

import "core:mem"
import "core:os"

import codex "../.."
import q "../../../vendor/raven/quint-odin"

VARS := [?]string{"inp", "result"}
FIELDS := [?]string{"op", "write", "matched", "accepted", "rejected"}
Op :: enum u8 {Init, Lost, Reply}
Action :: struct {
	op: Op,
	write: codex.Steer_Write,
	matched, accepted, rejected: bool,
}

decode_action :: proc(row: q.Record, _: mem.Allocator) -> (a: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, FIELDS[:]) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	switch op {
	case "init": a.op = .Init
	case "lost": a.op = .Lost
	case "reply": a.op = .Reply
	case: return {}, q.Decode_Fault{.Type_Mismatch, "invalid operation", 0}
	}
	write := q.expect_int(q.field_value(inp, "write"), u8) or_return
	if write > u8(codex.Steer_Write.Sent) {
		return {}, q.Decode_Fault{.Type_Mismatch, "invalid write phase", 0}
	}
	a.write = codex.Steer_Write(write)
	a.matched = q.expect_bool(q.field_value(inp, "matched")) or_return
	a.accepted = q.expect_bool(q.field_value(inp, "accepted")) or_return
	a.rejected = q.expect_bool(q.field_value(inp, "rejected")) or_return
	return
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (u8, q.Decode_Error) {
	return q.expect_int(q.field_value(row, "result"), u8)
}

apply_init :: proc(s: ^codex.Steer_Result, a: Action) -> bool {
	s^ = .None
	return a == {}
}

apply_step :: proc(s: ^codex.Steer_Result, a: Action) -> bool {
	switch a.op {
	case .Init: return false
	case .Lost: s^ = codex.steer_lost_result(a.write)
	case .Reply: s^ = codex.steer_reply_result(a.write, a.matched, a.accepted, a.rejected)
	}
	return true
}

compare :: proc(s: ^codex.Steer_Result, want: u8, diffs: ^[dynamic]q.Field_Diff) -> bool {
	return q.check_field(diffs, "result", want, u8(s^))
}

main :: proc() {
	driver := q.Driver(codex.Steer_Result, u8, Action){
		name = "codex-steer",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
	}
	os.exit(q.run_cli(driver))
}
