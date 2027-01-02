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
			if !build_thread_ask(h) {
				fault(h, .Memory, 0)
				return
			}
			enqueue_frame(h, start, .Sent_Thread, false)
		}
	}
}

// --- reply checks -----------------------------------------------------------------------------

// Validate types before assigning a verdict so a malformed reply stays a
// protocol error even when it also contradicts a requested limit.
thread_result_ok :: proc(h: ^Handle, result: wire.Json, identity: string) -> bool {
	h.limit_reply = false
	strict := h.ask != .Start || h.require_limits
	policy, has_policy, policy_ok := nonblank_string(result, "approvalPolicy")
	folder, has_folder, folder_ok := nonblank_string(result, "cwd")
	if !policy_ok || !folder_ok do return false
	sb, _ := wire.json_get(result, "sandbox")
	#partial switch sb.kind {
	case .Null, .String:
	case .Object:
		if _, present, ok := nonblank_string(sb, "type"); !present || !ok do return false
	case:
		return false
	}
	refused, details_ok := sandbox_details(h, sb, strict)
	if !details_ok do return false
	required, optional: agent.Limits
	if !sandbox_echo_ok(h.access, result) {
		if sb.kind == .Null {
			required += {.Sandbox}
		} else {
			refused += {.Sandbox}
		}
	}
	if strict && sb.kind != .Object do required += {.Sandbox}
	if sb.kind == .Null && h.access == .Locked do optional += {.Sandbox}
	if has_policy {
		if policy != "never" do refused += {.Approval}
	} else if strict || h.access != .DangerFullAccess {
		optional += {.Approval}
	}
	if has_folder {
		if folder != h.cwd_s do refused += {.Folder}
	} else if strict || h.access != .DangerFullAccess {
		optional += {.Folder}
	}

	model_mismatch, missing := false, false
	if strict {
		more, mismatch, absent, valid := strict_reply(h, result, identity)
		if !valid do return false
		refused += more
		model_mismatch, missing = mismatch, absent
		required += optional
	}
	if h.trusted_profile && !strict do optional = {}
	if h.access == .Locked && !h.trusted_profile do optional += {.Tools}
	err := agent.limits_error(refused, {}, h.accept_unproven)
	if err.kind == .None {
		if model_mismatch {
			err = agent.model_error()
		} else if required != {} || missing {
			err = agent.limits_error({}, {.Sandbox}, false)
		} else {
			err = agent.limits_error({}, optional, h.accept_unproven)
		}
	}
	if err.kind != .None {
		h.fail_code, h.limit_reply = err.code, true
		return false
	}
	h.unproven = optional
	return true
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
		if ending(h.ask) { return h.ask_id, result.kind == .Object }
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
		if flat_present && nested_present && flat != nested {
			return "", false
		}
		identity = flat if flat_present else nested
		return identity, (flat_present || nested_present) && thread_result_ok(h, result, identity)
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

item_activity :: proc(t: string) -> agent.Activity {
	switch t {
	case "userMessage", "agentMessage", "reasoning", "plan", "contextCompaction":
		return .Harmless
	case "commandExecution", "fileChange", "mcpToolCall", "webSearch", "dynamicToolCall",
	     "collabAgentToolCall", "collabToolCall", "imageGeneration", "imageView":
		return .Tool
	}
	return .Unknown
}

tool_item_kind :: proc(t: string) -> agent.Tool_Kind {
	switch t {
	case "commandExecution":
		return .Execute
	case "fileChange":
		return .Edit
	case "webSearch":
		return .Search
	case "imageView":
		return .Read
	}
	return .Other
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
		activity := item_activity(ty)
		id: string
		if activity != .Harmless {
			h.receipt_tool_activity = true
			value, _, iok := wire.json_string(item, "id")
			if !iok do return {}, false
			id = value
		}
		switch agent.activity_rule(h.access, activity, id != "") {
		case .Ignore:
		case .Stop:
			m.note = .Tool
			return m, true
		case .Count:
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
		if agent.activity_rule(h.access, .Tool, false) == .Stop do m.note = .Tool
	case "model/rerouted":
		if h.require_limits {
			h.fail_code = MODEL_REFUSED
			m.note = .Limit
		}
	case "turn/diff/updated":
		diff, _, valid := wire.json_string(params, "diff")
		if !valid do return {}, false
		if diff != "" {
			h.receipt_tool_activity = true
			if agent.activity_rule(h.access, .Tool, false) == .Stop do m.note = .Tool
		}
	case "thread/tokenUsage/updated":
		u, valid := usage_of(params)
		if !valid { return {}, false }
		if h.ask == .Resume {
			u = usage_since(h.usage_base, h.have_usage_base, u)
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
	case:
		if (strings.has_prefix(method, "item/") && method != "item/plan/delta" &&
		    !strings.has_prefix(method, "item/reasoning/")) ||
		   strings.has_prefix(method, "hook/") || strings.has_prefix(method, "autoApprovalReview/") {
			h.receipt_tool_activity = true
			if agent.activity_rule(h.access, .Unknown, false) == .Stop do m.note = .Tool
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
	eff := step(h, .Reply, Input{id_kind = e.id_kind, id = e.id.i, shape = e.shape, valid = valid, limits = h.limit_reply})
	after := h.core.phase
	if before == .Thread && after == .Ready && !ending(h.ask) {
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
	activity := agent.Activity.Tool
	// The reply to either request is an error and grants nothing.
	if (strings.has_prefix(e.method, "account/") && strings.has_suffix(e.method, "/refresh")) ||
	   e.method == "attestation/generate" {
		activity = .Harmless
	}
	eff := step(h, .Request, Input{known = known, scope = scope, tool = agent.activity_rule(h.access, activity, false) == .Stop})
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
	note_usage_base(h, e.method, e.params)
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
		if mk.op == .Sent_Thread && h.out_off > mk.start { h.thread_written = true }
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
