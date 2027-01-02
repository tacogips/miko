package httpturn

// The public agent.Driver for CursorApi, OpenAi, OpenRouter, Anthropic and
// Gemini. Noko passes httpturn.driver(options) to agent.run_turn.
//
//   open    validates the grant, transport, clock and session configuration
//   prompt  validates and encodes one request, admits one send, settles
//   close   marks the session closed and reports misuse
//
// One session serves one turn. There is no retry and no fallback. The host
// applies authorization out of band for the granted provider and base.

import "core:mem"
import "../agent"
import "../wire"

Handle :: struct {
	o:        ^Options,
	config:   agent.Session_Config,
	prompted: bool,
	closed:   bool,
}

driver :: proc(options: ^Options) -> agent.Driver {
	return agent.Driver{ctx = rawptr(options), open = open_session, prompt = prompt_turn, close = close_session, images = image_support}
}

@(private = "file")
open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	o := (^Options)(ctx)
	if cancel.requested != nil && cancel.requested(cancel.ctx) {
		return nil, {kind = .Cancelled}
	}
	if e := validate_config(o, config); e.kind != .None {
		return nil, e
	}
	h, err := new(Handle, scratch)
	if err != nil {
		return nil, {kind = .OutOfMemory}
	}
	h.o = o
	h.config = config
	return rawptr(h), {}
}

@(private = "file")
close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return {kind = .Internal, message = "invalid httpturn session"}
	}
	h.closed = true
	return {}
}

// Cursor API answers with one complete JSON object. One snapshot is emitted
// from its result, or from the nonempty id, status, latestRunId and url fields.
@(private = "file")
cursor_finalize :: proc(r: ^Run) -> bool {
	wire.wipe_arena_reset(&r.frames)
	root, fail := wire.json_parse(string(r.body[:]), r.frame_alloc)
	if fail != .None {
		if fail == .Memory {
			return fail_memory(r)
		}
		return fail_frame(r)
	}
	if root.kind != .Object {
		return fail_frame(r)
	}
	result, has_result, ok := wire.json_string(root, "result")
	if !ok {
		return fail_frame(r)
	}
	id, has_id, id_ok := wire.json_string(root, "id")
	if !id_ok {
		return fail_frame(r)
	}
	if has_result {
		if !append_bytes(&r.text, result) {
			return fail_memory(r)
		}
	} else {
		names := [4]string{"id", "status", "latestRunId", "url"}
		first := true
		for name in names {
			value, present, vok := wire.json_string(root, name)
			if !vok {
				return fail_frame(r)
			}
			if !present || len(value) == 0 {
				continue
			}
			if !first && !append_bytes(&r.text, ", ") {
				return fail_memory(r)
			}
			first = false
			if !append_bytes(&r.text, name) || !append_bytes(&r.text, ": ") || !append_bytes(&r.text, value) {
				return fail_memory(r)
			}
		}
	}
	if has_id && len(id) > 0 {
		if !append_bytes(&r.id, id) {
			return fail_memory(r)
		}
		r.has_id = true
	}
	v := step(r, .Delta, true)
	if v.stop {
		return false
	}
	if v.emit && !emit_event(r, agent.Event{kind = .ResponseSnapshot, text = string(r.text[:])}) {
		return false
	}
	if step(r, .Terminal, true).stop {
		return false
	}
	r.stop_reason = "end_turn"
	return true
}

@(private = "file")
prompt_turn :: proc(
	handle: rawptr,
	input: agent.Turn_Input,
	attempt: u32,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	result: agent.Turn_Result,
	err: agent.Agent_Error,
) {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return {}, {kind = .Internal, message = "invalid httpturn session"}
	}
	if h.prompted {
		return {}, {kind = .Protocol, message = "httpturn serves one turn per session"}
	}
	h.prompted = true
	o := h.o
	limits := resolve_limits(o.limits)
	r: Run
	cursor := o.vendor == .CursorApi
	mode := Mode.Sse
	if cursor {
		mode = .Buffered
	}
	run_init(&r, o, mode, limits, cancel, sink, scratch)
	r.ps.web_search = o.web_search
	defer run_destroy(&r)

	built, berr := build_turn(o, h.config, input, scratch, limits.request_bytes)
	if berr.kind != .None {
		return {}, berr
	}
	defer if len(input.images) != 0 {
		mem.zero_explicit(raw_data(built.body), len(built.body))
	}
	if cursor {
		r.body_cap = min(u64(CURSOR_RESPONSE_LIMIT), limits.response_bytes)
		r.finalize = cursor_finalize
	}
	req := Request {
		vendor           = o.vendor,
		provider         = o.grant.provider,
		destination      = o.grant.class,
		base             = o.grant.base,
		target           = built.target,
		media_type       = JSON_MEDIA_TYPE,
		protocol_version = built.protocol_version,
		body             = built.body,
	}
	run_send(&r, req)
	if r.s.phase != .Success {
		return {}, fault_error(&r)
	}
	// Retained storage belongs to the turn scratch, so it is handed over.
	result.result_text = string(r.text[:])
	r.text = nil
	if r.has_id {
		result.vendor_session_id = string(r.id[:])
		r.id = nil
	} else {
		result.vendor_session_id = h.config.vendor_session_id
	}
	result.stop_reason = r.stop_reason
	if cursor do result.unproven = {.Tools}
	if r.ps.has_usage {
		result.usage = r.ps.usage
	}
	return result, {}
}

@(private)
image_support :: proc(ctx: rawptr, _: agent.Session_Config) -> agent.Image_Support {
 o := (^Options)(ctx)
 if o == nil {
  return {reason = "HTTP image support requires vendor options"}
 }
 return vendor_image_support(o.vendor, resolve_limits(o.limits).request_bytes)
}
