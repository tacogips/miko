package codex

// Inbound side: line assembly, envelope decoding, identity scoping, mapping and
// the effects the pure core asks for. Every observable fact goes through
// core_step; this file never decides an outcome on its own.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../agent"
import "../process"
import "../wire"

P_MALFORMED :: 1
P_UTF8 :: 2
P_FRAME_LIMIT :: 4
P_SESSION_LIMIT :: 5
P_BAD_FIELD :: 10
P_JSON_LIMIT :: 14
P_ENVELOPE :: 18
P_RESULT :: 19
P_EARLY_OVERFLOW :: 20
P_BANNER :: 21
P_UNTERMINATED :: 22
P_OUTBOX :: 23
P_OUTPUT_AFTER_EXIT :: 24
P_REASONED_LIMIT :: 25
P_ALIAS_CONFLICT :: 27
P_BLANK_LINE :: 28
P_TOOL_LIMIT :: 29

BANNER_MAX :: 4096
EARLY_BYTES_MAX :: 8 * 1024 * 1024
READ_CHUNK :: 16 * 1024
WRITE_CHUNK :: 64 * 1024
OUTBOX_COMPACT :: 64 * 1024 // written prefix at which a partly drained outbox is compacted
REASONED_MAX :: 1024 // distinct reasoning item ids retained per turn

Mark :: struct {
	start, end: int,
	op:         Op,
	latch_sent: bool, // the first positive write into this frame sets `sent`
	latched:    bool,
	steer:      bool,
}

// --- driver step wrappers --------------------------------------------------------------

// step applies one core operation, mirrors the lifecycle in descriptors and
// returns the requested effects.
step :: proc(h: ^Handle, op: Op, in_: Input = {}) -> Effects {
	before := h.core.phase
	enabled, eff := core_step(&h.core, op, in_)
	if !enabled {
		h.rejects += 1
	}
	if h.steer.binding != 0 && !core_may_emit(&h.core) {steer_revoke(h)}
	sync_fds(h)
	if h.core.phase == .Stopped && len(h.early) > 0 {
		release_early(h) // a failed start or any stop discards retained notices
	}
	if before != .Settling && h.core.phase == .Settling {
		h.settle_end_ms = process.now_ms() + h.limits.settle_ms
	}
	return eff
}

// sync_fds closes every descriptor the core no longer owns and drops queued
// output once the request direction is closed.
sync_fds :: proc(h: ^Handle) {
	if !h.core.stdin_open && process.stdin_open(&h.child) {
		process.close_stdin(&h.child)
		wb_clear(&h.outbox)
		h.out_off = 0
		clear(&h.marks)
	}
	if !h.core.out_open && process.stdout_open(&h.child) {
		process.close_stdout(&h.child)
	}
}

fault :: proc(h: ^Handle, reason: Reason, code: i64) {
	if h.core.phase == .Stopped || h.core.phase == .Fresh {
		return
	}
	if h.fail_code == 0 {
		h.fail_code = code
	}
	step(h, .Fault, Input{reason = reason})
}

// request_cancel latches host cancellation or a refused sink.
request_cancel :: proc(h: ^Handle) {
	if h.core.cancelled || h.core.done {
		return
	}
	eff := step(h, .Cancel)
	if .Interrupt in eff {
		enqueue_interrupt(h)
	}
}

// --- outbox ---------------------------------------------------------------------------------

enqueue_frame :: proc(h: ^Handle, frame_start: int, op: Op, latch: bool) -> bool {
	end := h.outbox.n
	if u64(end - h.out_off) > h.limits.frame_bytes + 1_048_576 {
		fault(h, .Transport, P_OUTBOX)
		return false
	}
	_, err := append(&h.marks, Mark{start = frame_start, end = end, op = op, latch_sent = latch})
	if err != nil {
		fault(h, .Memory, 0)
		return false
	}
	return true
}

enqueue_interrupt :: proc(h: ^Handle) {
	if !h.core.stdin_open || h.steer.uncertain && !process.stdin_open(&h.child) {
		return
	}
	start := h.outbox.n
	if !build_interrupt(&h.outbox, h.thread_id, h.turn_id) {
		fault(h, .Memory, 0)
		return
	}
	enqueue_frame(h, start, .Sent_Interrupt, false)
}

// advance queues the handshake frames the core phase calls for.
advance :: proc(h: ^Handle) {
	if !h.core.stdin_open {
		return
	}
	#partial switch h.core.phase {
	case .Spawned:
		if !h.q_init {
			h.q_init = true
			start := h.outbox.n
			if !build_initialize(&h.outbox) {
				fault(h, .Memory, 0)
				return
			}
			enqueue_frame(h, start, .Sent_Initialize, false)
		}
	case .Negotiated:
		if !h.q_thread {
			h.q_thread = true
			start := h.outbox.n
			if !build_initialized(&h.outbox) {
				fault(h, .Memory, 0)
				return
			}
			if !enqueue_frame(h, start, .Sent_Initialized, false) {
				return
			}
			start = h.outbox.n
			if !build_thread_start(&h.outbox, h.cwd_s, h.model, h.access) {
				fault(h, .Memory, 0)
				return
			}
			enqueue_frame(h, start, .Sent_Thread, false)
		}
	}
}

// --- JSON helpers ---------------------------------------------------------------------------

json_i64 :: proc(v: wire.Json) -> (n: i64, ok: bool) {
	if v.kind != .Number {
		return 0, false
	}
	t := v.text
	neg := false
	i := 0
	if len(t) > 0 && t[0] == '-' {
		neg = true
		i = 1
	}
	if i >= len(t) {
		return 0, false
	}
	acc: u64 = 0
	for ; i < len(t); i += 1 {
		ch := t[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		d := u64(ch - '0')
		if acc > (max(u64) - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	if neg {
		if acc > 9223372036854775808 {
			return 0, false
		}
		if acc == 0 {
			return 0, true
		}
		return -i64(acc - 1) - 1, true
	}
	if acc > u64(max(i64)) {
		return 0, false
	}
	return i64(acc), true
}

// nonblank_string reads an optional nonblank string. ok is false for a present
// value of another type or a blank string.
nonblank_string :: proc(v: wire.Json, key: string) -> (s: string, present: bool, ok: bool) {
	item, found := wire.json_get(v, key)
	if !found || item.kind == .Null {
		return "", false, true
	}
	if item.kind != .String || strings.trim_space(item.text) == "" {
		return "", true, false
	}
	return item.text, true, true
}

// alias_pair reads obj[key] and obj[nested].id and requires agreement.
alias_pair :: proc(obj: wire.Json, key, nested: string) -> (s: string, have: bool, conflict: bool) {
	a, a_present, a_ok := nonblank_string(obj, key)
	if !a_ok {
		return "", false, true
	}
	b: string
	b_present := false
	if inner, found := wire.json_get(obj, nested); found && inner.kind != .Null {
		if inner.kind != .Object {
			return "", false, true
		}
		bs, bp, bok := nonblank_string(inner, "id")
		if !bok {
			return "", false, true
		}
		b, b_present = bs, bp
	}
	if a_present && b_present {
		if a != b {
			return "", false, true
		}
		return a, true, false
	}
	if a_present {
		return a, true, false
	}
	if b_present {
		return b, true, false
	}
	return "", false, false
}

ident_of :: proc(params: wire.Json) -> Ident {
	if params.kind != .Object {
		return Ident{}
	}
	id: Ident
	t, th, tc := alias_pair(params, "threadId", "thread")
	u, uh, uc := alias_pair(params, "turnId", "turn")
	id.thread, id.have_thread = t, th
	id.turn, id.have_turn = u, uh
	id.conflict = tc || uc
	return id
}

// --- envelope --------------------------------------------------------------------------------

Env_Kind :: enum u8 {
	Reply,
	Request,
	Notification,
}

Env :: struct {
	kind:     Env_Kind,
	id:       Req_Id,
	id_kind:  Id_Kind,
	method:   string,
	shape:    Shape,
	result:   wire.Json,
	params:   wire.Json,
	rpc_code: i64,
}

// decode_envelope accepts exactly one JSON-RPC-like object. A reply must carry
// a typed ID; a method with an ID is a server request, without one a
// notification. Mixed shapes, null IDs and unknown ID types are malformed.
decode_envelope :: proc(v: wire.Json) -> (e: Env, ok: bool) {
	if v.kind != .Object {
		return {}, false
	}
	if ver, found := wire.json_get(v, "jsonrpc"); found {
		if ver.kind != .String || ver.text != "2.0" {
			return {}, false
		}
	}
	method_v, has_method := wire.json_get(v, "method")
	id_v, has_id := wire.json_get(v, "id")
	result_v, has_result := wire.json_get(v, "result")
	error_v, has_error := wire.json_get(v, "error")
	params_v, has_params := wire.json_get(v, "params")
	e.params = params_v
	if has_id {
		switch id_v.kind {
		case .Number:
			n, nok := json_i64(id_v)
			if !nok {
				return {}, false
			}
			e.id_kind = .Int
			e.id = Req_Id{i = n}
		case .String:
			e.id_kind = .Str
			e.id = Req_Id{is_str = true, s = id_v.text}
		case .Null, .Bool, .Array, .Object:
			return {}, false
		}
	}
	if has_method {
		if method_v.kind != .String || len(method_v.text) == 0 || has_result || has_error {
			return {}, false
		}
		// A server request carries no params, null, or one object. Anything
		// else is malformed, not an unscoped request to answer.
		if has_id && has_params && params_v.kind != .Null && params_v.kind != .Object {
			return {}, false
		}
		e.method = method_v.text
		e.kind = .Request if has_id else .Notification
		return e, true
	}
	if !has_id {
		return {}, false
	}
	e.kind = .Reply
	switch {
	case has_result && has_error:
		e.shape = .Both
	case has_result:
		e.shape = .Result
		e.result = result_v
	case has_error:
		e.shape = .Error
		if error_v.kind != .Object {
			return {}, false
		}
		code_v, found := wire.json_get(error_v, "code")
		if !found {
			return {}, false
		}
		code, cok := json_i64(code_v)
		if !cok {
			return {}, false
		}
		e.rpc_code = code
	case:
		e.shape = .Neither
	}
	return e, true
}

// --- reply checks -----------------------------------------------------------------------------

// sandbox_echo_ok judges the sandbox the server says it applied. .Locked keeps
// the present rule: checked only when present. A tool level requires it, and
// only the level that was asked for is accepted.
sandbox_echo_ok :: proc(access: agent.Access_Level, result: wire.Json) -> bool {
	sb, found := wire.json_get(result, "sandbox")
	if !found || sb.kind == .Null {
		return access == .Locked
	}
	value: string
	if sb.kind == .String {
		value = sb.text
	} else if sb.kind == .Object {
		ty, tp, tok := nonblank_string(sb, "type")
		if !tok || !tp {
			return false
		}
		value = ty
	} else {
		return false
	}
	switch access {
	case .Locked, .ReadOnly:
		return value == "read-only" || value == "readOnly"
	case .WorkspaceWrite:
		return value == "workspace-write" || value == "workspaceWrite"
	case .DangerFullAccess:
		return value == "danger-full-access" || value == "dangerFullAccess"
	}
	return false
}

// check_result validates the result of the pending request and returns the
// identity it carries (thread for 2, turn for 3).
check_result :: proc(h: ^Handle, id: u8, result: wire.Json) -> (identity: string, valid: bool) {
	switch id {
	case 1:
		if result.kind != .Object {
			return "", false
		}
		if home, present, ok := nonblank_string(result, "codexHome"); !ok {
			return "", false
		} else if present && home != h.codex_home {
			return "", false
		}
		return "", true
	case 2:
		if result.kind != .Object {
			return "", false
		}
		flat, flat_present, flat_ok := nonblank_string(result, "threadId")
		if !flat_ok {
			return "", false
		}
		nested: string
		nested_present := false
		if t, found := wire.json_get(result, "thread"); found && t.kind != .Null {
			if t.kind != .Object {
				return "", false
			}
			ns, np, nok := nonblank_string(t, "id")
			if !nok {
				return "", false
			}
			nested, nested_present = ns, np
		}
		// Contradictory negotiated settings fail closed.
		if pol, present, ok := nonblank_string(result, "approvalPolicy"); !ok || (present && pol != "never") {
			return "", false
		}
		if !sandbox_echo_ok(h.access, result) {
			return "", false
		}
		if wd, present, ok := nonblank_string(result, "cwd"); !ok || (present && wd != h.cwd_s) {
			return "", false
		}
		switch {
		case flat_present && nested_present:
			if flat != nested {
				return "", false
			}
			return flat, true
		case flat_present:
			return flat, true
		case nested_present:
			return nested, true
		}
		return "", false
	case 3:
		if result.kind != .Object {
			return "", false
		}
		flat, flat_present, flat_ok := nonblank_string(result, "turnId")
		if !flat_ok {
			return "", false
		}
		nested: string
		nested_present := false
		if t, found := wire.json_get(result, "turn"); found && t.kind != .Null {
			if t.kind != .Object {
				return "", false
			}
			ns, np, nok := nonblank_string(t, "id")
			if !nok {
				return "", false
			}
			nested, nested_present = ns, np
			if echoed, ep, eok := nonblank_string(t, "threadId"); !eok || (ep && echoed != h.thread_id) {
				return "", false
			}
		}
		if echoed, ep, eok := nonblank_string(result, "threadId"); !eok || (ep && echoed != h.thread_id) {
			return "", false
		}
		switch {
		case flat_present && nested_present:
			if flat != nested {
				return "", false
			}
			return flat, true
		case flat_present:
			return flat, true
		case nested_present:
			return nested, true
		}
		return "", false
	case 4:
		return "", true
	}
	return "", false
}

// --- mapping ----------------------------------------------------------------------------------

Mapped :: struct {
	note:      Note_Kind,
	ev:        agent.Event_Kind,
	text:      string, // borrowed from the frame arena
	usage:     agent.Usage,
	item_id:   string,
	mark_item: bool,
	// A tool item at a tool level: the operation the ledger is asked for
	// (.None when this notice is not one).
	tool_id:     string, // borrowed from the frame arena
	tool_kind:   agent.Tool_Kind,
	tool_change: agent.Tool_Change,
}

is_tool_item :: proc(t: string) -> bool {
	switch t {
	case "commandExecution", "fileChange", "mcpToolCall", "webSearch", "dynamicToolCall",
	     "collabAgentToolCall", "collabToolCall", "imageGeneration":
		return true
	}
	return false
}

tool_item_kind :: proc(t: string) -> agent.Tool_Kind {
	switch t {
	case "commandExecution":
		return .Execute
	case "fileChange":
		return .Edit
	case "webSearch":
		return .Search
	}
	return .Other
}

reasoned_has :: proc(h: ^Handle, id: string) -> bool {
	for r in h.reasoned {
		if r == id {
			return true
		}
	}
	return false
}

Join_Status :: enum u8 {
	Ok,
	Malformed, // not an array of strings
	Memory, // allocation failed: never a malformed-input verdict
}

// join_strings joins the string elements of an array with LF.
join_strings :: proc(arr: wire.Json, a: mem.Allocator) -> (s: string, status: Join_Status) {
	if arr.kind != .Array {
		return "", .Malformed
	}
	for it in arr.items {
		if it.kind != .String {
			return "", .Malformed
		}
	}
	parts, perr := make([]string, len(arr.items), a)
	if perr != nil {
		return "", .Memory
	}
	for it, i in arr.items {
		parts[i] = it.text
	}
	joined, err := strings.join(parts, "\n", a)
	if err != nil {
		return "", .Memory
	}
	return joined, .Ok
}

// map_note interprets a notification already scoped to this turn. ok is false
// for a malformed payload.
map_note :: proc(h: ^Handle, method: string, params: wire.Json) -> (m: Mapped, ok: bool) {
	m.note = .Other
	switch method {
	case "item/agentMessage/delta":
		d, present, dok := wire.json_string(params, "delta")
		if !dok || !present {
			return {}, false
		}
		if d != "" {
			m.note, m.ev, m.text = .Display, .TextDelta, d
		}
	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		d, present, dok := wire.json_string(params, "delta")
		if !dok || !present {
			return {}, false
		}
		iid, _, iok := nonblank_string(params, "itemId")
		if !iok {
			return {}, false
		}
		if d != "" {
			m.note, m.ev, m.text = .Display, .ThinkingDelta, d
			m.item_id, m.mark_item = iid, iid != ""
		}
	case "item/started", "item/completed":
		item, found := wire.json_get(params, "item")
		if !found || item.kind != .Object {
			return {}, false
		}
		ty, tp, tok := wire.json_string(item, "type")
		if !tok || !tp {
			return {}, false
		}
		if is_tool_item(ty) {
			h.receipt_tool_activity = true
			if h.access == .Locked {
				m.note = .Tool
				return m, true
			}
			id, _, iok := wire.json_string(item, "id")
			if !iok {
				return {}, false
			}
			change := agent.Tool_Change.Started
			if method == "item/completed" {
				status, present, sok := wire.json_string(item, "status")
				if !sok {
					return {}, false
				}
				change = .Finished if !present || status == "completed" else .Failed
			}
			m.note, m.ev = .Display, .Warning
			m.tool_id, m.tool_kind, m.tool_change = id, tool_item_kind(ty), change
			return m, true
		}
		if method != "item/completed" {
			return m, true
		}
		switch ty {
		case "agentMessage":
			txt, tpresent, ok2 := wire.json_string(item, "text")
			if !ok2 || !tpresent {
				return {}, false
			}
			m.note, m.ev, m.text = .Display, .ResponseSnapshot, txt
		case "reasoning":
			iid, ip, iok := nonblank_string(item, "id")
			if !iok {
				return {}, false
			}
			if ip && reasoned_has(h, iid) {
				return m, true
			}
			text := ""
			if sv, sf := wire.json_get(item, "summary"); sf && sv.kind != .Null {
				joined, jstat := join_strings(sv, h.arena_alloc)
				if jstat != .Ok {
					if jstat == .Memory {
						fault(h, .Memory, 0)
					}
					return {}, false
				}
				text = joined
			}
			if text == "" {
				if cv, cf := wire.json_get(item, "content"); cf && cv.kind != .Null {
					joined, jstat := join_strings(cv, h.arena_alloc)
					if jstat != .Ok {
						if jstat == .Memory {
							fault(h, .Memory, 0)
						}
						return {}, false
					}
					text = joined
				}
			}
			if text != "" {
				m.note, m.ev, m.text = .Display, .ThinkingDelta, text
				m.item_id, m.mark_item = iid, ip
			}
		}
	case "item/commandExecution/outputDelta", "item/fileChange/outputDelta", "item/mcpToolCall/progress",
	     "item/commandExecution/terminalInteraction":
		h.receipt_tool_activity = true
		if h.access == .Locked {
			m.note = .Tool
		}
	case "thread/tokenUsage/updated":
		tu, found := wire.json_get(params, "tokenUsage")
		if !found || tu.kind != .Object {
			return {}, false
		}
		u: agent.Usage
		if total, tf := wire.json_get(tu, "total"); tf && total.kind != .Null {
			if total.kind != .Object {
				return {}, false
			}
			fields := [?]struct {
				key:   string,
				field: agent.Usage_Field,
			}{
				{"inputTokens", .Input},
				{"outputTokens", .Output},
				{"cachedInputTokens", .Cached_Input},
				{"totalTokens", .Total},
				{"reasoningOutputTokens", .Reasoning_Output},
			}
			for f in fields {
				n, present, cok := wire.json_count(total, f.key)
				if !cok {
					return {}, false
				}
				if !present {
					continue
				}
				u.present += {f.field}
				switch f.field {
				case .Input:            u.input_tokens = n
				case .Output:           u.output_tokens = n
				case .Cached_Input:     u.cached_input_tokens = n
				case .Total:            u.total_tokens = n
				case .Reasoning_Output: u.reasoning_output_tokens = n
				case .Context_Used, .Context_Window, .Cost_USD:
				}
			}
		}
		if n, present, cok := wire.json_count(tu, "modelContextWindow"); !cok {
			return {}, false
		} else if present {
			u.present += {.Context_Window}
			u.context_window = n
		}
		if u.present != {} {
			m.note, m.ev, m.usage = .Display, .Usage, u
		}
	case "turn/completed":
		turn, found := wire.json_get(params, "turn")
		if !found || turn.kind != .Object {
			m.note = .Bad_Status
			return m, true
		}
		status, sp, sok := wire.json_string(turn, "status")
		if !sok || !sp {
			m.note = .Bad_Status
			return m, true
		}
		if e, ef := wire.json_get(turn, "error"); ef && e.kind != .Null {
			m.note = .Failed if status == "failed" else .Bad_Status
			return m, true
		}
		switch status {
		case "completed":   m.note = .Completed
		case "failed":      m.note = .Failed
		case "interrupted": m.note = .Interrupted
		case:               m.note = .Bad_Status
		}
	case "error":
		retry, rf := wire.json_get(params, "willRetry")
		if rf && retry.kind == .Bool && retry.boolean {
			m.note, m.ev, m.text = .Warn, .Warning, RETRY_TEXT
		} else {
			m.note = .Fatal
		}
	}
	return m, true
}

// --- delivery -----------------------------------------------------------------------------------

// emit_event delivers one event. Cancellation is observed before the callback
// (nothing is delivered once the token is set) and after it (a token change on
// a true return applies Cancel immediately, so nothing further is delivered).
// A refusing sink also cancels.
emit_event :: proc(h: ^Handle, ev: agent.Event) {
	if poll_cancel(h) {
		return
	}
	if h.sink.emit != nil && !h.sink.emit(h.sink.ctx, ev) {
		h.sink_stopped = true
		request_cancel(h)
		return
	}
	_ = poll_cancel(h)
}

// tool_accept turns a ledger status into the fault it stands for.
tool_accept :: proc(h: ^Handle, status: agent.Tool_Status) -> bool {
	switch status {
	case .Ok:
		return true
	case .Bad_Id:
		fault(h, .Protocol, P_BAD_FIELD)
	case .Limit:
		fault(h, .Protocol, P_TOOL_LIMIT)
	case .Memory:
		fault(h, .Memory, 0)
	}
	return false
}

deliver :: proc(h: ^Handle, m: Mapped) {
	if m.tool_change != .None {
		kind := m.tool_kind
		change: agent.Tool_Change
		status: agent.Tool_Status
		if m.tool_change == .Started {
			change, status = agent.tool_ledger_start(&h.tools, m.tool_id, kind)
		} else {
			kind, change, status = agent.tool_ledger_end(&h.tools, m.tool_id, kind, m.tool_change == .Finished)
		}
		if tool_accept(h, status) && change != .None {
			emit_event(h, agent.Event{kind = .Warning, text = agent.tool_text(kind, change)})
		}
		return
	}
	if m.mark_item && m.item_id != "" && !reasoned_has(h, m.item_id) {
		// The distinct-id list is bounded (and so is its linear lookup): a
		// stream of unique ids fails closed instead of growing without limit.
		if len(h.reasoned) >= REASONED_MAX {
			fault(h, .Protocol, P_REASONED_LIMIT)
			return
		}
		copy_id, ok := agent.dup_string(m.item_id, h.scratch)
		if !ok {
			fault(h, .Memory, 0)
			return
		}
		if _, err := append(&h.reasoned, copy_id); err != nil {
			wire.wipe_string(copy_id)
			fault(h, .Memory, 0)
			return
		}
	}
	if m.ev == .Usage {
		h.last_usage = m.usage
		h.have_usage = true
	}
	emit_event(h, agent.Event{kind = m.ev, text = m.text, usage = m.usage})
}

// --- frame processing --------------------------------------------------------------------------

handle_reply :: proc(h: ^Handle, e: Env) {
	if steer_reply(h, e) {return}
	identity: string
	valid := false
	pending := h.core.pending
	if e.shape == .Result && e.id_kind == .Int && pending != 0 && e.id.i == i64(pending) {
		identity, valid = check_result(h, pending, e.result)
	}
	if e.shape == .Error && e.id_kind == .Int && pending != 0 && pending != 4 && e.id.i == i64(pending) {
		h.fail_code = e.rpc_code
	}
	before := h.core.phase
	eff := step(h, .Reply, Input{id_kind = e.id_kind, id = e.id.i, shape = e.shape, valid = valid})
	after := h.core.phase
	if before == .Thread && after == .Ready {
		s, ok := agent.dup_string(identity, h.scratch)
		if !ok {
			fault(h, .Memory, 0)
			return
		}
		h.thread_id = s
	}
	if before == .Starting && after == .Active {
		s, ok := agent.dup_string(identity, h.scratch)
		if !ok {
			fault(h, .Memory, 0)
			return
		}
		h.turn_id = s
		if .Drain in eff {
			drain_early(h)
		}
		steer_publish(h)
	}
	if before == .Starting && after == .Stopped {
		release_early(h)
	}
}

handle_request :: proc(h: ^Handle, e: Env) {
	scope := scope_classify(h.core.thread_bound, h.thread_id, h.core.turn_bound, h.turn_id, ident_of(e.params))
	if scope == .Conflict {
		// Conflicting identity aliases are malformed, never answered or scoped.
		fault(h, .Protocol, P_ALIAS_CONFLICT)
		return
	}
	_, known := known_request_result(e.method)
	eff := step(h, .Request, Input{known = known, scope = scope})
	if .Respond in eff {
		start := h.outbox.n
		if !build_response(&h.outbox, e.id, e.method) {
			fault(h, .Memory, 0)
			return
		}
		if !enqueue_frame(h, start, .Init, false) {
			return // the stop sealed the stream: no denial record may follow it
		}
	}
	if .Emit_Denied in eff {
		if h.access != .Locked && !tool_accept(h, agent.tool_ledger_deny(&h.tools)) {
			return
		}
		emit_event(h, agent.Event{kind = .PermissionDenied, text = DENIED_TEXT})
	}
}

handle_note :: proc(h: ^Handle, e: Env, from_queue: bool) {
	scope := scope_classify(h.core.thread_bound, h.thread_id, h.core.turn_bound, h.turn_id, ident_of(e.params))
	m := Mapped{note = .Other}
	if scope == .Match {
		mm, ok := map_note(h, e.method, e.params)
		if !ok {
			fault(h, .Protocol, P_BAD_FIELD)
			return
		}
		m = mm
	}
	eff := step(h, .Note, Input{scope = scope, note = m.note, from_queue = from_queue})
	if .Queue in eff {
		queue_line(h)
	}
	if .Emit in eff {
		deliver(h, m)
	}
}

// queue_line retains a copy of the current line for notices that arrive
// before turn/start is answered.
queue_line :: proc(h: ^Handle) {
	n := u64(h.line.n)
	total, ok := wire.accept_count(h.early_bytes, n, EARLY_BYTES_MAX)
	if !ok {
		fault(h, .Protocol, P_EARLY_OVERFLOW)
		return
	}
	copy_line, cok := agent.dup_string(string(h.line.data[:h.line.n]), h.scratch)
	if !cok {
		fault(h, .Memory, 0)
		return
	}
	if _, err := append(&h.early, copy_line); err != nil {
		wire.wipe_string(copy_line)
		fault(h, .Memory, 0)
		return
	}
	h.early_bytes = total
}

// release_early wipes and drops the retained notices. While drain_early is
// decoding, the current borrowed line must stay valid even if a nested stop
// calls this, so the drain owns the wipe and runs it exactly once at its end.
release_early :: proc(h: ^Handle) {
	if h.draining {
		return
	}
	for s in h.early {
		if len(s) > 0 {
			mem.zero_explicit(raw_data(s), len(s))
		}
	}
	clear(&h.early)
	h.early_bytes = 0
}

// parse_json parses one line in the frame arena. ok is false exactly when a
// fault was raised, with the precise reason: allocation failure is a Memory
// fault, never a malformed-input verdict.
parse_json :: proc(h: ^Handle, line: string) -> (v: wire.Json, ok: bool) {
	free_all(h.arena_alloc)
	parsed, fail := wire.json_parse(line, h.arena_alloc)
	switch fail {
	case .None:
		return parsed, true
	case .Syntax, .Duplicate:
		fault(h, .Protocol, P_MALFORMED)
	case .Depth, .Too_Large:
		fault(h, .Protocol, P_JSON_LIMIT)
	case .Memory:
		fault(h, .Memory, 0)
	}
	return wire.Json{}, false
}

// poll_cancel applies a cancellation request the moment the token is observed
// set, whatever the caller was doing. The core refuses every later emission.
poll_cancel :: proc(h: ^Handle) -> bool {
	if h.core.cancelled {
		return true
	}
	if cancel_requested(h.cancel) {
		request_cancel(h)
		return true
	}
	return false
}

// drain_early processes retained notices in arrival order, filtered by the
// bound pair, before any newer input. The token is polled between notices.
drain_early :: proc(h: ^Handle) {
	h.draining = true
	items := h.early
	for line in items {
		_ = poll_cancel(h)
		if h.core.phase == .Stopped {
			break
		}
		v, parsed := parse_json(h, line)
		if !parsed {
			break
		}
		e, ok := decode_envelope(v)
		if !ok || e.kind != .Notification {
			fault(h, .Protocol, P_ENVELOPE)
			break
		}
		handle_note(h, e, true)
	}
	h.draining = false
	release_early(h)
}

process_line :: proc(h: ^Handle) {
	n := h.line.n
	if n > 0 && h.line.data[n - 1] == '\r' {
		n -= 1
	}
	pre_init := h.core.phase == .Spawned || h.core.phase == .Init
	if n == 0 {
		// Blank lines are tolerated only before initialization.
		if !pre_init {
			fault(h, .Protocol, P_BLANK_LINE)
		}
		return
	}
	line := string(h.line.data[:n])
	if pre_init {
		// Leading ASCII blanks never hide JSON from the parser: only a line
		// whose first visible byte is not a JSON opener is a banner.
		first := 0
		for first < n && (line[first] == ' ' || line[first] == '\t') {
			first += 1
		}
		if first == n {
			return
		}
		if line[first] != '{' && line[first] != '[' {
			if n > BANNER_MAX {
				fault(h, .Protocol, P_BANNER)
			}
			if !utf8.valid_string(line) {
				fault(h, .Protocol, P_UTF8)
			}
			return
		}
	}
	if !utf8.valid_string(line) {
		fault(h, .Protocol, P_UTF8)
		return
	}
	v, parsed := parse_json(h, line)
	if !parsed {
		return
	}
	e, ok := decode_envelope(v)
	if !ok {
		fault(h, .Protocol, P_ENVELOPE)
		return
	}
	switch e.kind {
	case .Reply:
		handle_reply(h, e)
	case .Request:
		handle_request(h, e)
	case .Notification:
		handle_note(h, e, false)
	}
}

// feed splits chunk into lines, charging the frame and session budgets before
// anything is appended.
feed :: proc(h: ^Handle, chunk: []u8) {
	i := 0
	for i < len(chunk) && h.core.phase != .Stopped {
		// The token is applied between lines of one chunk, not only between reads.
		_ = poll_cancel(h)
		if h.core.phase == .Stopped {
			return
		}
		part, has_lf := wire.next_segment(chunk[i:])
		seg := len(part)
		if !wire.take_bytes(&h.counters, u64(seg), has_lf, h.limits.frame_bytes, h.limits.session_bytes) {
			if _, fits := wire.accept_count(h.counters.frame, u64(seg), h.limits.frame_bytes); !fits {
				fault(h, .Protocol, P_FRAME_LIMIT)
			} else {
				fault(h, .Protocol, P_SESSION_LIMIT)
			}
			return
		}
		if !wb_put_bytes(&h.line, part) {
			fault(h, .Memory, 0)
			return
		}
		if has_lf {
			process_line(h)
			wb_clear(&h.line)
			i += seg + 1
		} else {
			i += seg
		}
	}
}

// read_once reads one chunk. It reports whether more data may be waiting.
read_once :: proc(h: ^Handle, buf: []u8) -> (more: bool) {
	if !process.stdout_open(&h.child) || h.eof {
		return false
	}
	n, status, e := process.read_some(&h.child, buf)
	switch status {
	case .Progress:
		chunk := buf[:n]
		if h.elide.key != "" {
			chunk = wire.elide(&h.elide, chunk)
			if h.elide.dropped > agent.IMAGE_ECHO_LIMIT {
				fault(h, .Protocol, P_SESSION_LIMIT)
				return false
			}
		}
		feed(h, chunk)
		return h.core.phase != .Stopped
	case .Eof:
		h.eof = true
		if h.line.n > 0 {
			fault(h, .Protocol, P_UNTERMINATED)
		}
		if h.core.phase != .Stopped {
			step(h, .Eof)
		}
		return false
	case .Would_Block, .Interrupted:
		return false
	case .Broken_Pipe, .Failed:
		fault(h, .Transport, i64(e))
		return false
	}
	return false
}

// write_once writes one chunk of the outbox and fires the marks it completes.
// Only a positive write advances the offset.
write_once :: proc(h: ^Handle) {
	if !process.stdin_open(&h.child) || h.out_off >= h.outbox.n {
		return
	}
	end := h.outbox.n
	if len(h.marks) > 0 && h.marks[0].steer {
		if cancel_requested(h.cancel) {
			request_cancel(h)
			return
		}
		if process.now_ms() >= h.steer.deadline_ms {
			steer_poll(h, process.now_ms(), h.steer.deadline_ms)
			return
		}
		end = h.marks[0].end
	}
	chunk := h.outbox.data[h.out_off:][:min(end - h.out_off, WRITE_CHUNK)]
	n, status, e := process.write_some(&h.child, chunk)
	switch status {
	case .Progress:
	case .Would_Block, .Interrupted:
		return
	case .Broken_Pipe, .Failed, .Eof:
		fault(h, .Transport, i64(e))
		return
	}
	h.out_off += n
	for len(h.marks) > 0 && process.stdin_open(&h.child) {
		mk := &h.marks[0]
		if mk.latch_sent && !mk.latched && h.out_off > mk.start {
			mk.latched = true
			step(h, .Write_Turn_Part)
		}
		if !process.stdin_open(&h.child) || len(h.marks) == 0 {
			break
		}
		if mk.steer {
			h.steer.write = .Sent if h.out_off >= mk.end else .Partial
		}
		if h.out_off < mk.end {
			break
		}
		op := mk.op
		ordered_remove(&h.marks, 0)
		if op != .Init {
			step(h, op)
		}
	}
	if process.stdin_open(&h.child) && h.out_off >= h.outbox.n {
		wb_clear(&h.outbox)
		h.out_off = 0
	} else if h.out_off >= OUTBOX_COMPACT && h.out_off >= h.outbox.n - h.out_off {
		compact_outbox(h)
	}
}

// compact_outbox drops the already written prefix of a partly drained outbox,
// keeping the used length at most twice the unsent rest plus 64 KiB after writes.
// Marks keep pointing at the same bytes. Only the front mark
// can start before the offset and it has already latched.
compact_outbox :: proc(h: ^Handle) {
	off := h.out_off
	if off <= 0 || off > h.outbox.n {
		return
	}
	wb_drop_front(&h.outbox, off)
	for &mk in h.marks {
		mk.start = max(mk.start - off, 0)
		mk.end -= off
	}
	h.out_off = 0
}
