package agent

// Bounded accounting of the tools a provider reports. Pure apart from the
// owned ID copies. A ledger is keyed by tool ID, so replays of a start or an
// end never count twice. Nothing here grants or runs a tool.

import "core:mem"

TOOL_ENTRY_LIMIT :: 4096 // distinct tool IDs in one turn
TOOL_DENIAL_LIMIT :: 4096 // denials in one turn
TOOL_ID_LIMIT :: 256 // bytes in one tool ID

Tool_Kind :: enum u8 {
	Other,
	Read,
	Search,
	Edit,
	Execute,
}

// started counts distinct tool IDs. finished and failed are disjoint, and their
// sum never exceeds started. denied is a separate count: a provider may report a
// denied tool as failed too.
Tool_Counts :: struct {
	started, finished, failed, denied: u32,
}

Tool_Entry :: struct {
	id:     string, // owned by the ledger allocator
	kind:   Tool_Kind,
	closed: bool,
}

Tool_Ledger :: struct {
	entries: [dynamic]Tool_Entry,
	counts:  Tool_Counts,
	a:       mem.Allocator,
}

Tool_Change :: enum u8 {
	None, // duplicate, or refused with a status other than .Ok
	Started,
	Finished,
	Failed,
}

Tool_Status :: enum u8 {
	Ok,
	Bad_Id, // empty or longer than TOOL_ID_LIMIT
	Limit, // an entry or denial limit would be exceeded
	Memory,
}

tool_ledger_init :: proc(l: ^Tool_Ledger, a: mem.Allocator) {
	l^ = {a = a}
	l.entries.allocator = a
}

// Wipes and frees every ID. The counts stay readable.
tool_ledger_destroy :: proc(l: ^Tool_Ledger) {
	for e in l.entries {
		mem.zero_explicit(raw_data(e.id), len(e.id))
		delete(e.id, l.a)
	}
	delete(l.entries)
	l.entries = {}
}

@(private = "file")
tool_find :: proc(l: ^Tool_Ledger, id: string) -> int {
	for e, i in l.entries {
		if e.id == id {
			return i
		}
	}
	return -1
}

@(private = "file")
tool_add :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind, closed: bool) -> Tool_Status {
	if len(l.entries) >= TOOL_ENTRY_LIMIT {
		return .Limit
	}
	owned, ok := dup_string(id, l.a)
	if !ok {
		return .Memory
	}
	if _, err := append(&l.entries, Tool_Entry{owned, kind, closed}); err != nil {
		mem.zero_explicit(raw_data(owned), len(owned))
		delete(owned, l.a)
		return .Memory
	}
	l.counts.started += 1
	return .Ok
}

tool_ledger_start :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind) -> (Tool_Change, Tool_Status) {
	if len(id) == 0 || len(id) > TOOL_ID_LIMIT {
		return .None, .Bad_Id
	}
	if tool_find(l, id) >= 0 {
		return .None, .Ok
	}
	if st := tool_add(l, id, kind, false); st != .Ok {
		return .None, st
	}
	return .Started, .Ok
}

// An end for an ID that never started counts as a start and an end. The kind of
// a known ID is the one its start reported.
tool_ledger_end :: proc(l: ^Tool_Ledger, id: string, kind: Tool_Kind, success: bool) -> (Tool_Kind, Tool_Change, Tool_Status) {
	if len(id) == 0 || len(id) > TOOL_ID_LIMIT {
		return kind, .None, .Bad_Id
	}
	known := kind
	if at := tool_find(l, id); at >= 0 {
		known = l.entries[at].kind
		if l.entries[at].closed {
			return known, .None, .Ok
		}
		l.entries[at].closed = true
	} else if st := tool_add(l, id, kind, true); st != .Ok {
		return kind, .None, st
	}
	if success {
		l.counts.finished += 1
		return known, .Finished, .Ok
	}
	l.counts.failed += 1
	return known, .Failed, .Ok
}

tool_ledger_deny :: proc(l: ^Tool_Ledger) -> Tool_Status {
	if l.counts.denied >= TOOL_DENIAL_LIMIT {
		return .Limit
	}
	l.counts.denied += 1
	return .Ok
}

// A failed turn that started a tool may have changed the world.
tool_ledger_error :: proc(l: ^Tool_Ledger, e: Agent_Error) -> Agent_Error {
	out := e
	if e.kind != .None && l.counts.started > 0 {
		out.unknown_outcome = true
		out.retryable = false
	}
	return out
}

// Fixed display text. Tool names, arguments, paths and output are never shown.
tool_text :: proc(kind: Tool_Kind, change: Tool_Change) -> string {
	TEXT := [Tool_Change][Tool_Kind]string {
		.None = {},
		.Started = {
			.Other = "tool started: other", .Read = "tool started: read", .Search = "tool started: search",
			.Edit = "tool started: edit", .Execute = "tool started: execute",
		},
		.Finished = {
			.Other = "tool finished: other", .Read = "tool finished: read", .Search = "tool finished: search",
			.Edit = "tool finished: edit", .Execute = "tool finished: execute",
		},
		.Failed = {
			.Other = "tool failed: other", .Read = "tool failed: read", .Search = "tool failed: search",
			.Edit = "tool failed: edit", .Execute = "tool failed: execute",
		},
	}
	return TEXT[change][kind]
}
