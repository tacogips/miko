package claude

// Stream-JSON interpretation. Everything here is synchronous and driven by
// complete, size-checked, UTF-8-validated stdout lines. Frame views (strings
// pointing into the frame buffer) expire when handle_frame returns; anything
// retained is copied into turn scratch first.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../agent"
import "../process"
import "../wire"

// Fixed numeric protocol diagnostics (Agent_Error.code with kind .Protocol).
P_MALFORMED :: 1
P_UTF8 :: 2
P_BLANK :: 3
P_FRAME_LIMIT :: 4
P_TURN_LIMIT :: 5
P_UNKNOWN_TYPE :: 6
P_SESSION_CONFLICT :: 7
P_DUPLICATE_RESULT :: 8
P_AFTER_RESULT :: 9
P_BAD_FIELD :: 10
P_MISSING_RESULT :: 11
P_UNTERMINATED :: 12
P_USAGE :: 13
P_JSON_LIMIT :: 14
P_ANSWER_LIMIT :: 15
P_OUTPUT_AFTER_EXIT :: 16
P_ACCESS_MODE :: 17 // the applied permission mode is missing or differs

Answer_Src :: enum u8 {
	None,
	Result,
	Snapshot,
	Deltas,
}

Failure :: struct {
	kind: agent.Error_Kind,
	code: i64,
	msg:  string,
}

Run :: struct {
	h:            ^Handle,
	scratch:      mem.Allocator,
	sink:         agent.Event_Sink,
	cancel:       agent.Cancel,
	life:         Life,
	life_rejects: int,

	// child: the single owner of the pid and both parent pipe ends
	child:        process.Child,
	req:          []u8,
	req_off:      int,
	write_done:   bool,
	stdin_broken: bool,
	exited:       bool,
	lost:         bool, // leader ownership confirmed lost: no signal, no wait
	overrun:      bool,
	reaped_ok:    bool,
	exit_clean:   bool, // decoded reap status
	exit_code:    i64,

	// stdout framing
	frame:        [dynamic]u8,
	counters:     wire.Stream_Counters,
	arena:        wire.Wipe_Arena, // per-frame decoded strings; wiped on every reset
	arena_alloc:  mem.Allocator,

	// interpretation
	selected_model: string,
	text:           [dynamic]u8,
	snap:           [dynamic]u8,
	result_text:    string,
	session_id:     string,
	init_model:     string,
	stop_reason:    string,
	answer_src:     Answer_Src,
	retained:       u64,
	context_used:   u64,
	have_context:   bool,
	final_usage:    agent.Usage,
	last_usage:     agent.Usage,
	have_final:     bool,
	have_last:      bool,
	result_seen:    bool,
	tools:          agent.Tool_Ledger, // empty at .Locked
	init_seen: bool,
	unproven: agent.Limits,
	mode_ok:        bool, // a valid init confirmed the requested mode

	failed:         bool,
	failure:        Failure,
	deadline_ms:    u64,
	grace_end_ms:   u64,
}

life_apply :: proc(r: ^Run, op: Life_Op) {
	if !life_step(&r.life, op) {
		r.life_rejects += 1
	}
}

// latch records the first failure, seals emission and starts the stop via the
// lifecycle operation that names the cause.
latch :: proc(r: ^Run, kind: agent.Error_Kind, code: i64, msg: string, op: Life_Op) {
	if r.failed {
		return
	}
	r.failed = true
	r.failure = Failure{kind, code, msg}
	life_apply(r, op)
}

protocol :: proc(r: ^Run, code: i64, msg: string) {
	latch(r, .Protocol, code, msg, .Fault)
}

retain_add :: proc(r: ^Run, n: u64) -> bool {
	total, ok := wire.accept_count(r.retained, n, r.h.limits.max_turn_bytes)
	if !ok {
		return false
	}
	r.retained = total
	return true
}

retain_sub :: proc(r: ^Run, n: u64) {
	if n > r.retained {
		r.retained = 0
	} else {
		r.retained -= n
	}
}

// retain_string copies s into scratch, charging the turn budget.
retain_string :: proc(r: ^Run, s: string) -> (out: string, ok: bool) {
	if !retain_add(r, u64(len(s))) {
		protocol(r, P_ANSWER_LIMIT, "retained output exceeds the turn limit")
		return "", false
	}
	copy_s, cok := agent.dup_string(s, r.scratch)
	if !cok {
		latch(r, .OutOfMemory, 0, "", .Fault)
		return "", false
	}
	return copy_s, true
}

// poll_cancel latches .Cancelled (through the lifecycle .Cancel operation)
// the moment the token is observed set, whatever the caller was doing.
poll_cancel :: proc(r: ^Run) -> bool {
	if r.failed {
		return true
	}
	if cancel_requested(r.cancel) {
		latch(r, .Cancelled, 0, "cancelled", .Cancel)
		return true
	}
	return false
}

// emit delivers one event through the live sink. Cancellation is observed
// before the callback (nothing is delivered once it is set) and after it (a
// delivered event still counts as visible, but nothing further is delivered).
// A refused event latches .Cancelled; the event still counts as visible.
emit :: proc(r: ^Run, ev: agent.Event) -> bool {
	if r.failed || !life_may_emit(&r.life) {
		return false
	}
	if poll_cancel(r) {
		return false
	}
	life_apply(r, .Emit)
	if r.sink.emit != nil && !r.sink.emit(r.sink.ctx, ev) {
		latch(r, .Cancelled, 0, "event sink stopped", .Cancel)
		return false
	}
	return !poll_cancel(r)
}

deny :: proc(r: ^Run) {
	if poll_cancel(r) {
		return
	}
	emit(r, agent.Event{kind = .PermissionDenied, text = "tool or permission request denied"})
	latch(r, .UnsupportedCapability, 0, "tool or permission request denied", .Deny)
}

// --- tools at a tool level -----------------------------------------------------

mode_missing :: proc(r: ^Run) -> bool {
	return r.h.access != .Locked && !r.mode_ok
}

latch_limits :: proc(r: ^Run, err: agent.Agent_Error) {
	if err.kind != .None do latch(r, err.kind, err.code, err.message, .Fault)
}

block_activity :: proc(typ: string, user: bool) -> agent.Activity {
	if typ == "text" || (user && typ == "image") ||
	   (!user && (typ == "thinking" || typ == "redacted_thinking")) {
		return .Harmless
	}
	if is_tool_type(typ) do return .Tool
	return .Unknown
}

tool_kind_of :: proc(name: string) -> agent.Tool_Kind {
	switch name {
	case "Read":
		return .Read
	case "Glob", "Grep", "WebSearch", "WebFetch":
		return .Search
	case "Edit", "Write", "MultiEdit", "NotebookEdit":
		return .Edit
	case "Bash", "BashOutput", "KillShell":
		return .Execute
	}
	return .Other
}

// tool_accept turns a ledger status into the failure it stands for.
tool_accept :: proc(r: ^Run, status: agent.Tool_Status) -> bool {
	switch status {
	case .Ok:
		return true
	case .Bad_Id:
		protocol(r, P_BAD_FIELD, "invalid tool id")
	case .Limit:
		protocol(r, P_TURN_LIMIT, "tool limit exceeded")
	case .Memory:
		latch(r, .OutOfMemory, 0, "", .Fault)
	}
	return false
}

tool_note :: proc(r: ^Run, kind: agent.Tool_Kind, change: agent.Tool_Change) {
	if change != .None {
		emit(r, agent.Event{kind = .Warning, text = agent.tool_text(kind, change)})
	}
}

// walk_tools accounts every tool block and tool result of message.content.
// ok is false once a failure is latched.
walk_tools :: proc(r: ^Run, v: wire.Json, what: string, user := false) -> (ok: bool) {
	msg, present, mok := opt_kind(v, "message", .Object)
	if !mok {
		protocol(r, P_BAD_FIELD, what)
		return false
	}
	if !present {
		return true
	}
	content, cfound := wire.json_get(msg, "content")
	if !cfound || content.kind == .Null || content.kind == .String {
		return true
	}
	if content.kind != .Array {
		protocol(r, P_BAD_FIELD, what)
		return false
	}
	for item in content.items {
		if item.kind != .Object {
			protocol(r, P_BAD_FIELD, what)
			return false
		}
		t, has_t, t_ok := wire.json_string(item, "type")
		if !t_ok || !has_t {
			protocol(r, P_BAD_FIELD, what)
			return false
		}
		if !account_block(r, item, t, what, user) do return false
	}
	return true
}

// Account one complete block or a previously unseen stream block.
account_block :: proc(r: ^Run, item: wire.Json, t, what: string, user: bool) -> bool {
	activity := block_activity(t, user)
	if activity == .Harmless do return true
	end_id, _, end_ok := wire.json_string(item, "tool_use_id")
	start_id, _, start_ok := wire.json_string(item, "id")
	if !end_ok || !start_ok {
		protocol(r, P_BAD_FIELD, what)
		return false
	}
	if agent.activity_rule(r.h.access, activity, start_id != "" || end_id != "") != .Count do return true
	if mode_missing(r) {
		latch_limits(r, agent.limits_error({}, {.Approval}, false))
		return false
	}
	if t == "tool_result" || (activity == .Unknown && end_id != "") {
		id, _, id_ok := wire.json_string(item, "tool_use_id")
		failed := false
		if e, found := wire.json_get(item, "is_error"); found && e.kind != .Null {
			if e.kind != .Bool {
				protocol(r, P_BAD_FIELD, what)
				return false
			}
			failed = e.boolean
		}
		if !id_ok {
			protocol(r, P_BAD_FIELD, what)
			return false
		}
		kind, change, status := agent.tool_ledger_end(&r.tools, id, .Other, !failed)
		if !tool_accept(r, status) {
			return false
		}
		tool_note(r, kind, change)
	} else {
		id, _, id_ok := wire.json_string(item, "id")
		name, _, name_ok := wire.json_string(item, "name")
		if !id_ok || !name_ok {
			protocol(r, P_BAD_FIELD, what)
			return false
		}
		kind := .Other if activity == .Unknown else tool_kind_of(name)
		change, status := agent.tool_ledger_start(&r.tools, id, kind)
		if !tool_accept(r, status) {
			return false
		}
		tool_note(r, kind, change)
	}
	if r.failed {
		return false
	}
	return true
}

// --- stdout line assembly ---------------------------------------------------

// feed splits chunk into lines, accounting bytes against the frame and turn
// limits before anything is appended.
feed :: proc(r: ^Run, chunk: []u8) {
	i := 0
	for i < len(chunk) && !r.failed {
		if poll_cancel(r) {
			return
		}
		part, has_lf := wire.next_segment(chunk[i:])
		seg := len(part)
		fcap := r.h.limits.max_frame_bytes
		tcap := r.h.limits.max_turn_bytes
		if !wire.take_bytes(&r.counters, u64(seg), has_lf, fcap, tcap) {
			if _, ok := wire.accept_count(r.counters.frame, u64(seg), fcap); !ok {
				protocol(r, P_FRAME_LIMIT, "stdout line exceeds the frame limit")
			} else {
				protocol(r, P_TURN_LIMIT, "stdout exceeds the turn limit")
			}
			return
		}
		if seg > 0 {
			if !wire.append_wiped(&r.frame, part) {
				latch(r, .OutOfMemory, 0, "", .Fault)
				return
			}
		}
		if has_lf {
			process_frame(r)
			clear(&r.frame)
			i += seg + 1
		} else {
			i += seg
		}
	}
}

process_frame :: proc(r: ^Run) {
	n := len(r.frame)
	if n > 0 && r.frame[n - 1] == '\r' {
		n -= 1
	}
	line := string(r.frame[:n])
	if n == 0 {
		protocol(r, P_BLANK, "blank stdout line")
		return
	}
	if !utf8.valid_string(line) {
		protocol(r, P_UTF8, "stdout line is not UTF-8")
		return
	}
	// Decoded strings of this frame are wiped as soon as it has been handled.
	defer free_all(r.arena_alloc)
	v, fail := wire.json_parse(line, r.arena_alloc)
	switch fail {
	case .None:
		handle_frame(r, v)
	case .Syntax, .Duplicate:
		protocol(r, P_MALFORMED, "malformed JSON frame")
	case .Depth, .Too_Large:
		protocol(r, P_JSON_LIMIT, "JSON frame exceeds structural limits")
	case .Memory:
		latch(r, .OutOfMemory, 0, "", .Fault)
	}
}

// --- frame interpretation -----------------------------------------------------

is_tool_type :: proc(t: string) -> bool {
	return t == "tool_use" || t == "tool_result" || t == "server_tool_use" || t == "mcp_tool_use"
}

// opt_kind reads an optional field of one required kind: absent and null are
// both "not present"; any other kind is malformed (ok = false).
opt_kind :: proc(v: wire.Json, key: string, k: wire.Json_Kind) -> (item: wire.Json, present: bool, ok: bool) {
	it, found := wire.json_get(v, key)
	if !found || it.kind == .Null {
		return wire.Json{}, false, true
	}
	if it.kind != k {
		return wire.Json{}, true, false
	}
	return it, true, true
}

// scan_tools inspects message.content. tool reports a tool block (checked
// first, so a denial is never masked by a later malformed item); bad reports
// a malformed message, content, item or item type.
scan_tools :: proc(v: wire.Json, user := false) -> (tool: bool, bad: bool) {
	msg, present, ok := opt_kind(v, "message", .Object)
	if !ok {
		return false, true
	}
	if !present {
		return false, false
	}
	content, cfound := wire.json_get(msg, "content")
	if !cfound || content.kind == .Null || content.kind == .String {
		return false, false
	}
	if content.kind != .Array {
		return false, true
	}
	for item in content.items {
		if item.kind != .Object {
			return false, true
		}
		t, has_t, t_ok := wire.json_string(item, "type")
		if !t_ok || !has_t {
			return false, true
		}
		if agent.activity_rule(.Locked, block_activity(t, user), false) == .Stop {
			return true, false
		}
	}
	return false, false
}

handle_frame :: proc(r: ^Run, v: wire.Json) {
	if v.kind != .Object {
		protocol(r, P_BAD_FIELD, "frame is not an object")
		return
	}
	ftype, has_type, type_ok := wire.json_string(v, "type")
	if !has_type || !type_ok {
		protocol(r, P_BAD_FIELD, "frame type missing")
		return
	}
	if r.result_seen {
		if ftype == "result" {
			protocol(r, P_DUPLICATE_RESULT, "duplicate result")
		} else {
			protocol(r, P_AFTER_RESULT, "record after result")
		}
		return
	}
	sid, sid_present, sid_ok := wire.json_string(v, "session_id")
	if !sid_ok {
		protocol(r, P_BAD_FIELD, "invalid session id")
		return
	}
	if sid_present && len(sid) > 0 {
		if r.session_id == "" {
			copy_s, ok := retain_string(r, sid)
			if !ok {
				return
			}
			r.session_id = copy_s
		} else if r.session_id != sid {
			protocol(r, P_SESSION_CONFLICT, "conflicting session ids")
			return
		}
	}
	switch ftype {
	case "system":
		on_system(r, v)
	case "stream_event":
		on_stream_event(r, v)
	case "assistant":
		on_assistant(r, v)
	case "user":
		if r.h.access != .Locked {
			walk_tools(r, v, "invalid user message", true)
			return
		}
		tool, bad := scan_tools(v, true)
		if bad {
			protocol(r, P_BAD_FIELD, "invalid user message")
		} else if tool {
			deny(r)
		}
	case "result":
		on_result(r, v)
	case "control_request":
		deny(r)
	case "rate_limit_event", "keep_alive":
		// progress only
	case "tool_progress", "tool_use_summary":
		if agent.activity_rule(r.h.access, .Tool, false) == .Stop do deny(r)
	case:
		if agent.activity_rule(r.h.access, .Unknown, false) == .Stop {
			deny(r)
		} else {
			protocol(r, P_UNKNOWN_TYPE, "unknown record type")
		}
	}
}

on_system :: proc(r: ^Run, v: wire.Json) {
	subtype, _, sub_ok := wire.json_string(v, "subtype")
	if !sub_ok {
		protocol(r, P_BAD_FIELD, "invalid system subtype")
		return
	}
	if subtype != "init" {
		if (strings.has_prefix(subtype, "task_") || strings.has_prefix(subtype, "hook_") ||
		    subtype == "permission_denied") && agent.activity_rule(r.h.access, .Tool, false) == .Stop {
			deny(r)
		}
		return
	}
	mode, mode_present, mode_ok := wire.json_string(v, "permissionMode")
	if !mode_ok {
		protocol(r, P_BAD_FIELD, "invalid permission mode")
		return
	}
	refused, missing: agent.Limits
	if mode_present {
		if mode != permission_mode(r.h.access) do refused += {.Approval}
	} else {
		missing += {.Approval}
	}
	if r.h.access == .Locked {
		tools, has_tools := wire.json_get(v, "tools")
		mcp, has_mcp := wire.json_get(v, "mcp_servers")
		if (has_tools && tools.kind != .Array) || (has_mcp && mcp.kind != .Array) {
			protocol(r, P_BAD_FIELD, "invalid init tool list")
			return
		}
		if !has_tools do missing += {.Tools}
		if len(tools.items) != 0 || len(mcp.items) != 0 do refused += {.Tools}
	}
	err := agent.limits_error(refused, missing, r.h.access == .Locked && r.h.accept_unproven)
	if err.kind != .None {
		latch_limits(r, err)
		return
	}
	r.init_seen, r.mode_ok = true, mode_present
	r.unproven = missing
	model, present, ok := wire.json_string(v, "model")
	if !ok {
		protocol(r, P_BAD_FIELD, "invalid init model")
		return
	}
	if present && r.init_model == "" {
		copy_s, cok := retain_string(r, model)
		if cok {
			r.init_model = copy_s
		}
	}
}

on_stream_event :: proc(r: ^Run, v: wire.Json) {
	ev, found := wire.json_get(v, "event")
	if !found || ev.kind != .Object {
		protocol(r, P_BAD_FIELD, "invalid stream event")
		return
	}
	etype, _, etype_ok := wire.json_string(ev, "type")
	if !etype_ok {
		protocol(r, P_BAD_FIELD, "invalid stream event type")
		return
	}
	if r.h.access != .Locked {
		_, has_parent, parent_ok := wire.json_string(v, "parent_tool_use_id")
		if !parent_ok {
			protocol(r, P_BAD_FIELD, "invalid parent tool use id")
			return
		}
		if has_parent {
			return // subagent text is not the answer
		}
	}
	switch etype {
	case "content_block_start":
		cb, cfound, cb_ok := opt_kind(ev, "content_block", .Object)
		if !cb_ok {
			protocol(r, P_BAD_FIELD, "invalid content block")
			return
		}
		if cfound {
			t, has_type, t_ok := wire.json_string(cb, "type")
			if !t_ok || !has_type {
				protocol(r, P_BAD_FIELD, "invalid content block type")
				return
			}
			activity := block_activity(t, false)
			if agent.activity_rule(r.h.access, activity, false) == .Stop {
				deny(r)
			} else if activity == .Unknown {
				_ = account_block(r, cb, t, "invalid content block", false)
			}
		}
	case "content_block_delta":
		delta, dfound := wire.json_get(ev, "delta")
		if !dfound || delta.kind != .Object {
			protocol(r, P_BAD_FIELD, "invalid delta")
			return
		}
		dtype, _, dtype_ok := wire.json_string(delta, "type")
		if !dtype_ok {
			protocol(r, P_BAD_FIELD, "invalid delta type")
			return
		}
		switch dtype {
		case "text_delta":
			text, present, ok := wire.json_string(delta, "text")
			if !present || !ok {
				protocol(r, P_BAD_FIELD, "invalid text delta")
				return
			}
			if len(text) == 0 {
				return
			}
			if !retain_add(r, u64(len(text))) {
				protocol(r, P_ANSWER_LIMIT, "retained output exceeds the turn limit")
				return
			}
			if !wire.append_wiped(&r.text, transmute([]u8)text) {
				latch(r, .OutOfMemory, 0, "", .Fault)
				return
			}
			emit(r, agent.Event{kind = .TextDelta, text = text})
		case "thinking_delta":
			text, present, ok := wire.json_string(delta, "thinking")
			if !present || !ok {
				protocol(r, P_BAD_FIELD, "invalid thinking delta")
				return
			}
			if len(text) > 0 {
				emit(r, agent.Event{kind = .ThinkingDelta, text = text})
			}
		case "signature_delta", "citations_delta":
			// These deltas carry no answer.
		case:
			if agent.activity_rule(r.h.access, .Unknown, false) == .Stop do deny(r)
		}
	}
}

on_assistant :: proc(r: ^Run, v: wire.Json) {
	if r.h.access != .Locked {
		if !walk_tools(r, v, "invalid assistant message") {
			return
		}
	} else {
		tool, bad := scan_tools(v)
		if tool {
			deny(r)
			return
		}
		if bad {
			protocol(r, P_BAD_FIELD, "invalid assistant message")
			return
		}
	}
	if e, has_err := wire.json_get(v, "error"); has_err && e.kind != .Null && !(e.kind == .Bool && !e.boolean) {
		latch(r, .Process, 0, "provider reported failure", .Provider_Fail)
		return
	}
	_, has_parent, parent_ok := wire.json_string(v, "parent_tool_use_id")
	if !parent_ok {
		protocol(r, P_BAD_FIELD, "invalid parent tool use id")
		return
	}
	if has_parent {
		return // nested (sub-agent) output never becomes the answer
	}
	msg, found := wire.json_get(v, "message")
	if !found || msg.kind != .Object {
		protocol(r, P_BAD_FIELD, "invalid assistant message")
		return
	}
	content, cpresent, content_ok := opt_kind(msg, "content", .Array)
	if !content_ok {
		protocol(r, P_BAD_FIELD, "invalid assistant content")
		return
	}
	if cpresent {
		joined, jerr := make([dynamic]u8, 0, 64, r.arena_alloc)
		if jerr != nil {
			latch(r, .OutOfMemory, 0, "", .Fault)
			return
		}
		for item in content.items {
			t, _, _ := wire.json_string(item, "type") // object with a string type: checked by scan_tools
			if t != "text" {
				continue
			}
			s, present, ok := wire.json_string(item, "text")
			if !present || !ok {
				protocol(r, P_BAD_FIELD, "invalid text block")
				return
			}
			if _, err := append(&joined, ..transmute([]u8)s); err != nil {
				latch(r, .OutOfMemory, 0, "", .Fault)
				return
			}
			if u64(len(joined)) > r.h.limits.max_turn_bytes {
				protocol(r, P_ANSWER_LIMIT, "retained output exceeds the turn limit")
				return
			}
		}
		if len(strings.trim_space(string(joined[:]))) > 0 {
			retain_sub(r, u64(len(r.snap)))
			clear(&r.snap)
			if !retain_add(r, u64(len(joined))) {
				protocol(r, P_ANSWER_LIMIT, "retained output exceeds the turn limit")
				return
			}
			if !wire.append_wiped(&r.snap, joined[:]) {
				latch(r, .OutOfMemory, 0, "", .Fault)
				return
			}
		}
	}
	usage_obj, ufound, usage_ok := opt_kind(msg, "usage", .Object)
	if !usage_ok {
		protocol(r, P_USAGE, "invalid usage object")
		return
	}
	if ufound {
		fresh, has_fresh, ok1 := wire.json_count(usage_obj, "input_tokens")
		cc, _, ok2 := wire.json_count(usage_obj, "cache_creation_input_tokens")
		cr, _, ok3 := wire.json_count(usage_obj, "cache_read_input_tokens")
		if !ok1 || !ok2 || !ok3 {
			protocol(r, P_USAGE, "invalid usage counts")
			return
		}
		if has_fresh {
			used, sum_ok := add3_checked(fresh, cc, cr)
			if !sum_ok {
				protocol(r, P_USAGE, "usage counts overflow")
				return
			}
			r.context_used = used
			r.have_context = true
			u := agent.Usage{present = {.Context_Used}, context_used = used}
			r.last_usage = u
			r.have_last = true
			emit(r, agent.Event{kind = .Usage, usage = u})
		}
	}
}

// context_window picks modelUsage.contextWindow by exact reported model, then
// the selected model, then a sole entry; ambiguity omits the value.
// Absent modelUsage or an absent window omits the value; a modelUsage that is
// not an object, an entry that is not an object, or a window that is not a
// non-negative integer is malformed (bad = true).
context_window :: proc(v: wire.Json, init_model, selected: string) -> (w: u64, ok: bool, bad: bool) {
	mu, found, mu_ok := opt_kind(v, "modelUsage", .Object)
	if !mu_ok {
		return 0, false, true
	}
	if !found {
		return 0, false, false
	}
	for item in mu.items {
		if item.kind != .Object {
			return 0, false, true
		}
		if _, _, nok := wire.json_count(item, "contextWindow"); !nok {
			return 0, false, true
		}
	}
	for name in ([2]string{init_model, selected}) {
		if name == "" {
			continue
		}
		for key, i in mu.keys {
			if key == name {
				n, present, _ := wire.json_count(mu.items[i], "contextWindow")
				return n, present, false
			}
		}
	}
	if len(mu.keys) == 1 {
		n, present, _ := wire.json_count(mu.items[0], "contextWindow")
		return n, present, false
	}
	return 0, false, false
}

on_result :: proc(r: ^Run, v: wire.Json) {
	r.result_seen = true
	pd, pd_found, pd_ok := opt_kind(v, "permission_denials", .Array)
	if !pd_ok {
		protocol(r, P_BAD_FIELD, "invalid permission denials")
		return
	}
	if pd_found && len(pd.items) > 0 {
		if r.h.access == .Locked {
			deny(r)
			return
		}
		// The turn survived these denials, so they are only counted.
		for _ in pd.items {
			if !tool_accept(r, agent.tool_ledger_deny(&r.tools)) {
				return
			}
			emit(r, agent.Event{kind = .PermissionDenied, text = "tool or permission request denied"})
			if r.failed {
				return
			}
		}
	}
	subtype, _, sub_ok := wire.json_string(v, "subtype")
	is_error := false
	if ie, found := wire.json_get(v, "is_error"); found && ie.kind != .Null {
		if ie.kind != .Bool {
			protocol(r, P_BAD_FIELD, "invalid is_error")
			return
		}
		is_error = ie.boolean
	}
	if !sub_ok {
		protocol(r, P_BAD_FIELD, "invalid subtype")
		return
	}
	if is_error || subtype != "success" {
		latch(r, .Process, 0, "provider reported failure", .Provider_Fail)
		return
	}
	if r.h.conversation != .Ephemeral {
		session, present, valid := wire.json_string(v, "session_id")
		if !present || !valid || !valid_conversation_id(session) ||
		   (r.h.conversation == .Resume && session != string(r.h.resume_id)) {
			protocol(r, P_SESSION_CONFLICT, "missing or inconsistent continuation event")
			return
		}
	}
	if mode_missing(r) {
		latch_limits(r, agent.limits_error({}, {.Approval}, false))
		return
	}
	if r.h.access == .Locked && !r.init_seen {
		r.unproven = {.Tools, .Approval}
		if err := agent.limits_error({}, r.unproven, r.h.accept_unproven); err.kind != .None {
			latch_limits(r, err)
			return
		}
	}
	text, text_present, text_ok := wire.json_string(v, "result")
	if !text_ok {
		protocol(r, P_BAD_FIELD, "invalid result text")
		return
	}
	stop, _, stop_ok := wire.json_string(v, "stop_reason")
	if !stop_ok {
		protocol(r, P_BAD_FIELD, "invalid stop reason")
		return
	}

	// Final usage.
	usage := agent.Usage{}
	own := false
	u, u_found, u_kind_ok := opt_kind(v, "usage", .Object)
	if !u_kind_ok {
		protocol(r, P_USAGE, "invalid usage object")
		return
	}
	if u_found {
		fresh, has_fresh, e1 := wire.json_count(u, "input_tokens")
		cc, _, e2 := wire.json_count(u, "cache_creation_input_tokens")
		cr, has_cr, e3 := wire.json_count(u, "cache_read_input_tokens")
		out, has_out, e4 := wire.json_count(u, "output_tokens")
		total, has_total, e5 := wire.json_count(u, "total_tokens")
		reasoning, has_reasoning, e6 := u64(0), false, true
		details, dfound, d_ok := opt_kind(u, "output_tokens_details", .Object)
		if !d_ok {
			protocol(r, P_USAGE, "invalid usage details")
			return
		}
		if dfound {
			reasoning, has_reasoning, e6 = wire.json_count(details, "reasoning_tokens")
		}
		if !(e1 && e2 && e3 && e4 && e5 && e6) {
			protocol(r, P_USAGE, "invalid usage counts")
			return
		}
		if has_fresh {
			sum, sum_ok := add3_checked(fresh, cc, cr)
			if !sum_ok {
				protocol(r, P_USAGE, "usage counts overflow")
				return
			}
			usage.present += {.Input}
			usage.input_tokens = sum
		}
		if has_cr {
			usage.present += {.Cached_Input}
			usage.cached_input_tokens = cr
		}
		if has_out {
			usage.present += {.Output}
			usage.output_tokens = out
		}
		if has_total {
			usage.present += {.Total}
			usage.total_tokens = total
		}
		if has_reasoning {
			usage.present += {.Reasoning_Output}
			usage.reasoning_output_tokens = reasoning
		}
	}
	if cost, found := wire.json_get(v, "total_cost_usd"); found && cost.kind != .Null {
		f, fok := wire.json_float(cost)
		if !fok || f < 0 {
			protocol(r, P_USAGE, "invalid cost")
			return
		}
		usage.present += {.Cost_USD}
		usage.cost_usd = f
	}
	w, wok, w_bad := context_window(v, r.init_model, r.selected_model)
	if w_bad {
		protocol(r, P_USAGE, "invalid model usage")
		return
	}
	if wok {
		usage.present += {.Context_Window}
		usage.context_window = w
	}
	own = card(usage.present) > 0
	if r.have_context {
		usage.present += {.Context_Used}
		usage.context_used = r.context_used
	}

	// Stage the answer source: nonblank result, else assistant snapshot, else deltas.
	if text_present && len(strings.trim_space(text)) > 0 {
		copy_s, ok := retain_string(r, text)
		if !ok {
			return
		}
		r.result_text = copy_s
		r.answer_src = .Result
	} else if len(strings.trim_space(string(r.snap[:]))) > 0 {
		r.answer_src = .Snapshot
	} else if len(strings.trim_space(string(r.text[:]))) > 0 {
		r.answer_src = .Deltas
	}
	if stop != "" {
		copy_s, ok := retain_string(r, stop)
		if !ok {
			return
		}
		r.stop_reason = copy_s
	}
	if own {
		r.final_usage = usage
		r.have_final = true
		emit(r, agent.Event{kind = .Usage, usage = usage})
	}
	if r.failed {
		return
	}
	life_apply(r, .Result)
}
