package codex

import "core:mem"

import "../agent"
import "../process"
import "../wire"

Conversation_End :: enum u8 {Archive, Delete}

@(private)
Thread_Ask :: enum u8 {Start, Create, Resume, Archive, Delete}

@(private)
ask_mode :: proc(ask: Thread_Ask) -> agent.Conversation_Mode {
	switch ask {
	case .Start: return .Ephemeral
	case .Create: return .Create
	case .Resume, .Archive, .Delete: return .Resume
	}
	return .Ephemeral
}

@(private)
ending :: proc(ask: Thread_Ask) -> bool {
	return ask == .Archive || ask == .Delete
}

@(private)
build_thread_ask :: proc(h: ^Handle) -> bool {
	switch h.ask {
	case .Start, .Create:
		return build_thread_start(&h.outbox, h.cwd_s, h.model, h.access, h.ask == .Start)
	case .Resume:
		return build_thread_resume(&h.outbox, h.ask_id, h.cwd_s, h.model, h.access)
	case .Archive, .Delete:
		return build_thread_end(&h.outbox, h.ask_id, .Delete if h.ask == .Delete else .Archive)
	}
	return false
}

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

@(private)
sandbox_details :: proc(h: ^Handle, sb: wire.Json, strict: bool) -> (refused: agent.Limits, valid: bool) {
	if network, found := wire.json_get(sb, "networkAccess"); found && h.access != .DangerFullAccess {
		if network.kind != .Bool do return {}, false
		if network.boolean do refused += {.Network}
	}
	if roots, found := wire.json_get(sb, "writableRoots"); found && h.access == .WorkspaceWrite && strict {
		if roots.kind != .Array do return {}, false
		for root in roots.items {
			if root.kind != .String do return {}, false
			if !process.abs_clean(root.text) || !process.under(root.text, h.cwd_s) do refused += {.Sandbox}
		}
	}
	return refused, true
}

@(private)
strict_reply :: proc(h: ^Handle, result: wire.Json, identity: string) -> (refused: agent.Limits, model_mismatch, missing, valid: bool) {
	if !agent.valid_conversation_id(identity) || (h.ask == .Resume && identity != h.ask_id) {
		return {}, false, false, false
	}
	model, present, ok := nonblank_string(result, "model")
	if !ok do return {}, false, false, false
	thread, _ := wire.json_get(result, "thread")
	if thread.kind != .Object do return {}, false, false, false
	if id, found, valid_id := nonblank_string(thread, "id"); !found || !valid_id || id != identity {
		return {}, false, false, false
	}
	ephemeral, has_ephemeral := wire.json_get(thread, "ephemeral")
	if has_ephemeral && ephemeral.kind != .Bool do return {}, false, false, false
	if h.ask != .Start {
		if !has_ephemeral || ephemeral.boolean do return {}, false, false, false
	} else if has_ephemeral && !ephemeral.boolean {
		refused += {.Sandbox}
	}
	if wd, found := wire.json_get(thread, "cwd"); found {
		if wd.kind != .String do return {}, false, false, false
		if wd.text != h.cwd_s do refused += {.Folder}
	}
	status, _ := wire.json_get(thread, "status")
	if status.kind != .Object do return {}, false, false, false
	ty, found, status_ok := nonblank_string(status, "type")
	valid = found && status_ok && (ty == "idle" || ty == "notLoaded")
	return refused, present && h.model != "" && model != h.model, !present || !has_ephemeral, valid
}

@(private)
usage_of :: proc(params: wire.Json) -> (agent.Usage, bool) {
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
	return u, true
}

@(private)
usage_since :: proc(base: agent.Usage, known: bool, now: agent.Usage) -> agent.Usage {
	u := now
	fields := [?]struct {
		key: agent.Usage_Field,
		value: ^u64, // lifetime: owned by local u through the loop
		before: u64,
	}{
		{.Input, &u.input_tokens, base.input_tokens},
		{.Output, &u.output_tokens, base.output_tokens},
		{.Cached_Input, &u.cached_input_tokens, base.cached_input_tokens},
		{.Total, &u.total_tokens, base.total_tokens},
		{.Reasoning_Output, &u.reasoning_output_tokens, base.reasoning_output_tokens},
	}
	for f in fields {
		if known && f.key in base.present && f.key in u.present && f.value^ >= f.before {
			f.value^ -= f.before
		} else {
			f.value^ = 0
			u.present -= {f.key}
		}
	}
	return u
}

@(private)
note_usage_base :: proc(h: ^Handle, method: string, params: wire.Json) {
	if h.ask != .Resume || method != "thread/tokenUsage/updated" || !h.core.thread_bound || h.core.phase == .Starting {
		return
	}
	id := ident_of(params)
	if id.conflict || !id.have_thread || !id.have_turn || id.thread != h.thread_id || id.turn == h.turn_id {
		return
	}
	if u, valid := usage_of(params); valid && u.present != {} {
		h.usage_base, h.have_usage_base = u, true
	}
}

// end_conversation archives or deletes a conversation in a separate process.
// The caller supplies the same configuration and isolation as for a turn.
// options.conversation does not participate in this operation.
end_conversation :: proc(options: ^Options, config: agent.Session_Config, id: string, how: Conversation_End,
	cancel: agent.Cancel, a: mem.Allocator) -> (err, close_error: agent.Agent_Error) {
	if cancel_requested(cancel) { return make_error(.Cancelled, 0, "cancelled"), {} }
	if !agent.valid_conversation_id(id) || (how != .Archive && how != .Delete) {
		return make_error(.InvalidParams, 0, "invalid conversation end"), {}
	}
	limits, ok := resolve_options(options)
	if !ok { return make_error(.InvalidParams, 0, "invalid driver options"), {} }
	arena: wire.Wipe_Arena
	wire.wipe_arena_init(&arena, a)
	defer wire.wipe_arena_destroy(&arena)
	ask := Thread_Ask.Delete if how == .Delete else Thread_Ask.Archive
	h, e := negotiate(options, limits, config, cancel, wire.wipe_arena_allocator(&arena), ask, id)
	if e.kind != .None { return e, {} }

	confirmed := h.core.thread_bound
	if !confirmed && !h.core.refused && cancel_requested(cancel) { request_cancel(h) }
	e = {}
	if h.core.phase != .Stopped { fault(h, .Internal, 0) }
	step(h, .Decide)
	if !confirmed {
		e = outcome_error(h)
		e.conversation_refused = h.core.refused && h.core.reason == .Rpc
		e.unknown_outcome = h.thread_written && !e.conversation_refused
	}
	h.cancel = {}
	teardown(h)
	release_handle(h)
	return e, cleanup_error(h)
}
