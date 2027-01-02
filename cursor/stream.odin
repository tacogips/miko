#+private
package cursor

// Byte framing and record handling for one turn, independent of any process so
// tests can feed arbitrary fragments. Splits only at LF, counts every byte
// before parsing and keeps one reusable line buffer. A record is complete only
// at its LF or at EOF. Results and the session ID stay staged until success.

import "core:mem"
import "../agent"
import "../process"
import "../wire"

DENIED_TEXT :: "cursor tool request rejected"

Stream :: struct {
	m:           Machine,
	sink:        agent.Event_Sink,
	cancel:      agent.Cancel,
	deadline:    u64, // absolute monotonic ms
	line:        []u8,
	line_len:    int,
	counters:    wire.Stream_Counters,
	records:     int,
	tmp:         wire.Wipe_Arena, // one record, reset per record
	tmp_alloc:   mem.Allocator,
	keep:        wire.Wipe_Arena, // staged result and ID until the turn ends
	keep_alloc:  mem.Allocator,
	staged_text: string,
	staged_id:   string,
	usage:       agent.Usage,
	resume:      string, // the caller's ID, never modified
	access:      agent.Access_Level,
	working_dir: string, // lifetime: borrowed from the open session
	tools:       agent.Tool_Ledger, // empty at .Locked
	// Zero selects the locked constants.
	line_limit:   u64,
	stdout_limit: u64,
	record_limit: int,
}

stream_init :: proc(s: ^Stream, backing: mem.Allocator) {
	wire.wipe_arena_init(&s.tmp, backing)
	s.tmp_alloc = wire.wipe_arena_allocator(&s.tmp)
	wire.wipe_arena_init(&s.keep, backing)
	s.keep_alloc = wire.wipe_arena_allocator(&s.keep)
	agent.tool_ledger_init(&s.tools, backing)
}

stream_destroy :: proc(s: ^Stream) {
	agent.tool_ledger_destroy(&s.tools)
	wire.wipe_arena_destroy(&s.tmp)
	wire.wipe_arena_destroy(&s.keep)
	s.staged_text = ""
	s.staged_id = ""
}

stream_cancelled :: proc(c: agent.Cancel) -> bool {
	return c.requested != nil && c.requested(c.ctx)
}

proto :: proc(message: string) -> agent.Agent_Error {
	return {kind = .Protocol, message = message}
}

cancelled_error :: proc() -> agent.Agent_Error {
	return {kind = .Cancelled, message = "cancelled"}
}

TIMEOUT_CODE :: i64(-1001)

timeout_error :: proc() -> agent.Agent_Error {
	return {kind = .Transport, code = TIMEOUT_CODE, message = "cursor deadline exceeded"}
}

// Cancellation or expiry, checked around reads and nonempty records.
check_live :: proc(s: ^Stream) -> agent.Agent_Error {
	if stream_cancelled(s.cancel) {
		return cancelled_error()
	}
	if process.now_ms() >= s.deadline {
		return timeout_error()
	}
	return {}
}

emit :: proc(s: ^Stream, e: agent.Event) -> agent.Agent_Error {
	if s.sink.emit != nil && !s.sink.emit(s.sink.ctx, e) {
		return cancelled_error()
	}
	return check_live(s)
}

copy_keep :: proc(s: ^Stream, text: string) -> (string, bool) {
	buf, err := make([]u8, len(text), s.keep_alloc)
	if err != nil {
		return "", false
	}
	copy(buf, text)
	return string(buf), true
}

// Accounts one tool record of a tool level.
stream_tool :: proc(s: ^Stream, rec: Record) -> agent.Agent_Error {
	if !rec.tool_valid {
		return proto("invalid cursor tool record")
	}
	kind := rec.tool_kind
	change: agent.Tool_Change
	status: agent.Tool_Status
	if rec.tool_done {
		kind, change, status = agent.tool_ledger_end(&s.tools, rec.tool_id, kind, rec.tool_ok)
	} else {
		change, status = agent.tool_ledger_start(&s.tools, rec.tool_id, kind)
	}
	if e := tool_status_error(status); e.kind != .None {
		return e
	}
	if change == .None {
		return check_live(s)
	}
	if e := emit(s, {kind = .Warning, text = agent.tool_text(kind, change)}); e.kind != .None {
		return e
	}
	if rec.tool_done && !rec.tool_ok && rec.tool_denied {
		if e := tool_status_error(agent.tool_ledger_deny(&s.tools)); e.kind != .None {
			return e
		}
		return emit(s, {kind = .PermissionDenied, text = DENIED_TEXT})
	}
	return {}
}

tool_status_error :: proc(status: agent.Tool_Status) -> agent.Agent_Error {
	switch status {
	case .Ok:
	case .Bad_Id:
		return proto("invalid cursor tool ID")
	case .Limit:
		return proto("too many cursor tool records")
	case .Memory:
		return {kind = .OutOfMemory}
	}
	return {}
}

init_limits :: proc(s: ^Stream, rec: Record) -> agent.Agent_Error {
	if s.access == .DangerFullAccess do return {}
	refused: agent.Limits
	if rec.has_cwd {
		reported_buffer, expected_buffer: [process.PATH_MAX_BYTES]u8
		reported, reported_ok := process.real_path(rec.cwd, &reported_buffer)
		expected, expected_ok := process.real_path(s.working_dir, &expected_buffer)
		if !reported_ok || !expected_ok || reported != expected do refused += {.Folder}
	}
	if rec.has_permission && rec.permission != "default" && rec.permission != "ask" && rec.permission != "plan" {
		refused += {.Approval}
	}
	return agent.limits_error(refused, {}, false)
}

// Validates one whole record, then applies it. The first error is returned and
// the caller fails the machine.
stream_record :: proc(s: ^Stream, line: string) -> agent.Agent_Error {
	wire.wipe_arena_reset(&s.tmp)
	rec, st := classify(line, s.tmp_alloc)
	switch st {
	case .Memory:
		return {kind = .OutOfMemory}
	case .Invalid:
		return proto("invalid cursor record")
	case .None:
	}
	if e := init_limits(s, rec); e.kind != .None do return e
	if agent.activity_rule(s.access, rec.activity, rec.tool_id != "") == .Stop {
		return {kind = .UnsupportedCapability, message = "cursor tool activity is not available"}
	}
	if rec.session != "" {
		class: u8 = 1
		if s.staged_id == "" {
			copied, ok := copy_keep(s, rec.session)
			if !ok {
				return {kind = .OutOfMemory}
			}
			s.staged_id = copied
		} else if s.staged_id != rec.session {
			class = 2
		}
		if !machine_session(&s.m, class) {
			return proto("conflicting or late cursor session ID")
		}
	}
	if rec.activity == .Unknown && len(rec.blocks) != 0 {
		if !machine_progress(&s.m) do return proto("cursor output after the terminal result")
		for block in rec.blocks {
			typ, _, _ := wire.json_string(block, "type")
			if typ == "text" || typ == "thinking" do continue
			id, _, _ := wire.json_string(block, "id")
			if agent.activity_rule(s.access, .Unknown, id != "") == .Count {
				if e := stream_tool(s, {tool_valid = true, tool_id = id, tool_kind = .Other}); e.kind != .None do return e
			}
		}
	}
	switch rec.kind {
	case .Invalid:
		return proto("invalid cursor record")
	case .Failure:
		if !machine_failure(&s.m) {
			return proto("cursor output after the decision")
		}
		return proto("cursor CLI reported an error")
	case .Inert:
		if !machine_progress(&s.m) {
			return proto("cursor output after the terminal result")
		}
	case .Tool:
		if !machine_progress(&s.m) do return proto("cursor output after the terminal result")
		return stream_tool(s, rec)
	case .Delta, .Snapshot:
		if !machine_progress(&s.m) do return proto("cursor output after the terminal result")
		if rec.kind == .Delta && rec.text == "" do break
		kind := agent.Event_Kind.TextDelta if rec.kind == .Delta else .ResponseSnapshot
		if e := emit(s, {kind = kind, text = rec.text}); e.kind != .None do return e
	case .Result:
		if !machine_result(&s.m, rec.is_blank, rec.usage.present != {}) {
			return proto("unexpected cursor terminal result")
		}
		if rec.is_blank {
			return {kind = .EmptyResponse, message = "cursor returned no text"}
		}
		text, ok := copy_keep(s, rec.text)
		if !ok {
			return {kind = .OutOfMemory}
		}
		s.staged_text = text
		s.usage = rec.usage
	}
	return check_live(s)
}

// Applies one complete line: CR is dropped and an empty record is ignored.
stream_line :: proc(s: ^Stream, length: int) -> agent.Agent_Error {
	n := length
	if n > 0 && s.line[n - 1] == '\r' {
		n -= 1
	}
	if n == 0 {
		return {}
	}
	s.records += 1
	if s.records > (s.record_limit if s.record_limit != 0 else RECORD_LIMIT) {
		return proto("too many cursor records")
	}
	return stream_record(s, string(s.line[:n]))
}

stream_feed :: proc(s: ^Stream, data: []u8) -> agent.Agent_Error {
	rest := data
	for len(rest) > 0 {
		seg, has_lf := wire.next_segment(rest)
		line_limit := s.line_limit if s.line_limit != 0 else u64(FRAME_LIMIT)
		stdout_limit := s.stdout_limit if s.stdout_limit != 0 else u64(STDOUT_LIMIT)
		if !wire.take_bytes(&s.counters, u64(len(seg)), has_lf, line_limit, stdout_limit) {
			return proto("cursor output limit exceeded")
		}
		copy(s.line[s.line_len:], seg)
		s.line_len += len(seg)
		consumed := len(seg)
		if has_lf {
			consumed += 1
		}
		rest = rest[consumed:]
		if !has_lf {
			continue
		}
		n := s.line_len
		s.line_len = 0
		records := s.records
		if e := stream_line(s, n); e.kind != .None {
			return e
		}
		// run_stream checks liveness before each read of at most CHUNK_BYTES.
		if s.records == records {
			continue
		}
		if e := check_live(s); e.kind != .None {
			return e
		}
	}
	return {}
}

// A complete final object without LF is accepted at EOF. Any other tail is a
// truncated record.
stream_finish :: proc(s: ^Stream) -> agent.Agent_Error {
	n := s.line_len
	s.line_len = 0
	if n == 0 {
		return {}
	}
	return stream_line(s, n)
}
