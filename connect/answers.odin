package connect

import "core:mem"

import "../agent"
import "../process"
import "../wire"

Status :: enum u8 {Unknown, Connected, Not_Connected, Expired}
Call_Reason :: enum u8 {
	None, Unsupported, Not_Ready, Replaced, Start_Failed, Timed_Out, Cancelled,
	Program_Failed, Too_Much_Output, Not_Confirmed, Child_Lost, Out_Of_Memory,
}
Message :: struct {data: [400]u8, len: int}
Answer :: struct {status: Status, reason: Call_Reason, exit_code: i64, overrun: bool, message: Message}

Notice_Kind :: enum u8 {Link, Code}
// lifetime: text borrows the running command's line buffer for the callback.
Notice :: struct {kind: Notice_Kind, text: string}
Call_Options :: struct {
	timeout_ms: u64,
	cancel: agent.Cancel,
	device: bool,
	// lifetime: the host owns the cancellation and notice contexts until return.
	notice: proc(ctx: rawptr, n: Notice),
	notice_ctx: rawptr,
}

@(private)
read_status :: proc(vendor: agent.Vendor, code: i64, out: ^Output, backing: mem.Allocator) -> (Status, Call_Reason) {
	if code != 0 && code != 1 do return .Unknown, .Not_Confirmed
	#partial switch vendor {
	case .Codex:
		if code == 0 && out.yes do return .Connected, .None
		if code == 1 && out.no do return .Not_Connected, .None
	case .ClaudeCode:
		if out.truncated do return .Unknown, .Not_Confirmed
		text := string(out.json[:out.json_len])
		if !process.valid_text(text) do return .Unknown, .Not_Confirmed
		arena: wire.Wipe_Arena
		wire.wipe_arena_init(&arena, backing)
		defer wire.wipe_arena_destroy(&arena)
		obj, err := wire.json_parse(text, wire.wipe_arena_allocator(&arena))
		if err == .Memory do return .Unknown, .Out_Of_Memory
		if err != .None do return .Unknown, .Not_Confirmed
		value, present := wire.json_get(obj, "loggedIn")
		if present && value.kind == .Bool {
			if code == 0 && value.boolean do return .Connected, .None
			if !value.boolean do return .Not_Connected, .None
		}
	case .Antigravity:
		return (.Connected if code == 0 else .Not_Connected), .None
	}
	return .Unknown, .Not_Confirmed
}
