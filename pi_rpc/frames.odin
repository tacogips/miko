package pi_rpc

// Classification of one complete LF-delimited frame. The frame is already
// length-capped; here it must be strict UTF-8 and a single JSON object whose
// type is known. The result borrows the frame arena: use it before the next reset.
// Provider error text is never kept: only a numeric status and a fixed code.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../agent"
import "../wire"

Frame_Kind :: enum u8 {
	Invalid,
	Unknown,
	Response,
	Inert,
	Delta,
	Failure,
	Snapshot,
	Agent_End,
	Settled,
	Retry_Start,
	Retry_End,
	Dialog,
	Tool,
}

Disposition :: enum u8 {
	None,
	Started,
	Handled,
	Other,
}

Provider_Code :: enum u8 {
	None,
	Tpm,
	Rate,
}

Summary :: struct {
	status: u16,
	code:   Provider_Code,
}

// Which part of a tool's life a .Tool frame reports.
Tool_Event :: enum u8 {
	Ignored, // argument streaming and progress
	Start,
	End,
}

Frame :: struct {
	activity: agent.Activity,
	message: wire.Json,     // lifetime: this frame's parse arena
	messages: []wire.Json,  // lifetime: this frame's parse arena
	kind:                       Frame_Kind,
	id, command, text:          string, // response ID and command, delta text, dialog ID
	has_id, success, ok:        bool,
	disposition:                Disposition,
	provider, model_id, alt_id: string, // set_model echo, when present
	has_provider, has_model:    bool,
	has_alt:                    bool,
	summary:                    Summary,
	usage:                      agent.Usage,
	has_assistant:              bool,
	// Only a tool level reads these.
	tool_event:                 Tool_Event,
	tool_id, tool_name:         string,
	tool_valid, tool_failed:    bool, // the required fields are present; isError
}

Parse_Status :: enum u8 {
	None,
	Invalid,
	Memory,
}

// Known inert metadata: skipped, but every byte was already counted.
inert_event :: proc(kind: string) -> bool {
	switch kind {
	case "agent_start", "turn_start", "turn_end", "message_start", "queue_update", "auto_compaction_start", "auto_compaction_end",
	     "compaction_start", "compaction_end", "session_info_changed", "thinking_level_changed", "entry_appended",
	     "summarization_retry_scheduled", "summarization_retry_attempt_start", "summarization_retry_finished":
		return true
	}
	return false
}

// Fire-and-forget extension UI methods that expect no response.
inert_method :: proc(method: string) -> bool {
	switch method {
	case "notify", "setStatus", "setWidget", "setTitle", "set_editor_text":
		return true
	}
	return false
}

// Status from a leading three digit code 400-599 and a fixed provider code.
summarize_text :: proc(raw: string) -> Summary {
	s: Summary
	if len(raw) >= 3 && raw[0] >= '0' && raw[0] <= '9' && raw[1] >= '0' && raw[1] <= '9' && raw[2] >= '0' && raw[2] <= '9' {
		v := int(raw[0] - '0') * 100 + int(raw[1] - '0') * 10 + int(raw[2] - '0')
		if v >= 400 && v <= 599 {
			s.status = u16(v)
		}
	}
	if strings.contains(raw, "tpm_rate_limit_exceeded") {
		s.code = .Tpm
	} else if strings.contains(raw, "rate_limit_exceeded") {
		s.code = .Rate
	}
	return s
}

summarize_message :: proc(msg: wire.Json) -> (s: Summary, ok: bool) {
	text, has, valid := wire.json_string(msg, "errorMessage")
	if !valid {
		return {}, false
	}
	if !has {
		return {}, true
	}
	return summarize_text(text), true
}

// Optional unsigned counts and a finite nonnegative cost, each independent of
// the others. Presence is preserved, including zero.
parse_usage :: proc(msg: wire.Json) -> (u: agent.Usage, ok: bool) {
	raw, has := wire.json_get(msg, "usage")
	if !has || raw.kind == .Null {
		return {}, true
	}
	if raw.kind != .Object {
		return {}, false
	}
	input, has_input, ok_input := wire.json_count(raw, "input")
	output, has_output, ok_output := wire.json_count(raw, "output")
	total, has_total, ok_total := wire.json_count(raw, "totalTokens")
	if !ok_input || !ok_output || !ok_total {
		return {}, false
	}
	if has_input {
		u.present += {.Input}
		u.input_tokens = input
	}
	if has_output {
		u.present += {.Output}
		u.output_tokens = output
	}
	if has_total {
		u.present += {.Total}
		u.total_tokens = total
	}
	cost, has_cost := wire.json_get(raw, "cost")
	if has_cost && cost.kind != .Null {
		if cost.kind != .Object {
			return {}, false
		}
		amount, has_amount := wire.json_get(cost, "total")
		if has_amount && amount.kind != .Null {
			value, finite := wire.json_float(amount)
			if !finite || value < 0 {
				return {}, false
			}
			u.present += {.Cost_USD}
			u.cost_usd = value
		}
	}
	return u, true
}

message_activity :: proc(msg: wire.Json, role: string) -> (agent.Activity, bool) {
	activity := agent.Activity.Harmless
	switch role {
	case "system", "user", "assistant", "branchSummary", "compactionSummary":
	case "toolResult", "bashExecution", "custom": activity = .Tool
	case: activity = .Unknown
	}
	if content, found := wire.json_get(msg, "content"); found && content.kind != .String && content.kind != .Null {
		if content.kind != .Array do return activity, role == "user"
		for block in content.items {
			typ, has_type, ok := wire.json_string(block, "type")
			if block.kind != .Object || !has_type || !ok do return .Unknown, false
			switch typ {
			case "text", "image", "thinking":
			case "toolCall": activity = .Tool
			case: if activity == .Harmless do activity = .Unknown
			}
		}
	}
	return activity, true
}

// An assistant message: failure evidence or a successful snapshot. Other roles
// are echoes and carry no evidence.
classify_message :: proc(msg: wire.Json, success_kind: Frame_Kind) -> (f: Frame, st: Parse_Status) {
	if msg.kind != .Object {
		return {}, .Invalid
	}
	role, has_role, ok_role := wire.json_string(msg, "role")
	if !ok_role || !has_role {
		return {}, .Invalid
	}
	activity, activity_ok := message_activity(msg, role)
	if !activity_ok do return {}, .Invalid
	f.activity, f.message = activity, msg
	if role != "assistant" {
		f.kind = .Inert
		return f, .None
	}
	f.has_assistant = true
	reason, _, ok_reason := wire.json_string(msg, "stopReason")
	if !ok_reason {
		return {}, .Invalid
	}
	if reason == "error" {
		summary, valid := summarize_message(msg)
		if !valid {
			return {}, .Invalid
		}
		f.kind = .Failure
		f.summary = summary
		return f, .None
	}
	usage, usage_ok := parse_usage(msg)
	if !usage_ok {
		return {}, .Invalid
	}
	f.kind = success_kind
	f.usage = usage
	return f, .None
}

classify_response :: proc(root: wire.Json) -> (f: Frame, st: Parse_Status) {
	id, has_id, ok_id := wire.json_string(root, "id")
	command, has_command, ok_command := wire.json_string(root, "command")
	flag, has_flag := wire.json_get(root, "success")
	_, _, ok_error := wire.json_string(root, "error")
	data, has_data := wire.json_get(root, "data")
	if !ok_id || !has_command || !ok_command || !has_flag || flag.kind != .Bool || !ok_error {
		return {}, .Invalid
	}
	if has_data && data.kind != .Object && data.kind != .Null {
		return {}, .Invalid
	}
	f.kind = .Response
	f.id = id
	f.has_id = has_id
	f.command = command
	f.success = flag.boolean
	if !f.success {
		return f, .None
	}
	switch command {
	case "prompt":
		disposition, has_disposition, ok_disposition := wire.json_string(data, "disposition")
		f.disposition = .Other
		if has_disposition && ok_disposition {
			if disposition == "started" {
				f.disposition = .Started
			} else if disposition == "handled" {
				f.disposition = .Handled
			}
		}
	case "set_model":
		provider, has_provider, ok_provider := wire.json_string(data, "provider")
		model_id, has_model, ok_model := wire.json_string(data, "modelId")
		alt_id, has_alt, ok_alt := wire.json_string(data, "id")
		if !ok_provider || !ok_model || !ok_alt {
			return {}, .Invalid
		}
		f.provider, f.has_provider = provider, has_provider
		f.model_id, f.has_model = model_id, has_model
		f.alt_id, f.has_alt = alt_id, has_alt
	}
	return f, .None
}

classify_update :: proc(root: wire.Json) -> (f: Frame, st: Parse_Status) {
	event, has_event := wire.json_get(root, "assistantMessageEvent")
	if !has_event || event.kind != .Object {
		return {}, .Invalid
	}
	kind, has_kind, ok_kind := wire.json_string(event, "type")
	if !has_kind || !ok_kind {
		return {}, .Invalid
	}
	switch {
	case kind == "text_delta":
		delta, has_delta, ok_delta := wire.json_string(event, "delta")
		if !has_delta || !ok_delta {
			return {}, .Invalid
		}
		f.kind = .Delta
		f.text = delta
	case kind == "error":
		f.kind = .Failure
		detail, has_detail := wire.json_get(event, "error")
		if has_detail && detail.kind == .Object {
			summary, valid := summarize_message(detail)
			if !valid {
				return {}, .Invalid
			}
			f.summary = summary
		}
	case strings.has_prefix(kind, "toolcall"):
		f.kind = .Tool
	case kind == "start" || kind == "text_start" || kind == "text_end" ||
	     kind == "thinking_start" || kind == "thinking_delta" || kind == "thinking_end" || kind == "done":
		f.kind = .Inert
	case:
		f.kind, f.activity = .Inert, .Unknown
		id, _, ok := wire.json_string(event, "id")
		if !ok do return {}, .Invalid
		f.tool_id, f.tool_valid, f.tool_event = id, id != "", .Start
	}
	return f, .None
}

classify_end :: proc(root: wire.Json) -> (f: Frame, st: Parse_Status) {
	messages, has_messages := wire.json_get(root, "messages")
	if has_messages && messages.kind != .Array && messages.kind != .Null {
		return {}, .Invalid
	}
	last := -1
	activity := agent.Activity.Harmless
	for item, i in messages.items {
		role, has_role, ok_role := wire.json_string(item, "role")
		if item.kind != .Object || !ok_role || !has_role do return {}, .Invalid
		item_activity, valid := message_activity(item, role)
		if !valid do return {}, .Invalid
		if item_activity != .Harmless do activity = item_activity
		if role == "assistant" do last = i
	}
	f.kind, f.activity, f.messages = .Agent_End, activity, messages.items
	if last < 0 do return f, .None
	f, st = classify_message(messages.items[last], .Agent_End)
	f.activity, f.message, f.messages = activity, {}, messages.items
	return f, st
}

// Classify one frame. The returned strings borrow src and the arena a.
classify :: proc(src: string, a: mem.Allocator) -> (f: Frame, st: Parse_Status) {
	if len(src) == 0 || !utf8.valid_string(src) {
		return {}, .Invalid
	}
	root, fail := wire.json_parse(src, a)
	if fail == .Memory {
		return {}, .Memory
	}
	if fail != .None || root.kind != .Object {
		return {}, .Invalid
	}
	kind, has_kind, ok_kind := wire.json_string(root, "type")
	if !has_kind || !ok_kind {
		return {}, .Invalid
	}
	switch kind {
	case "response":
		return classify_response(root)
	case "message_update":
		return classify_update(root)
	case "message_end":
		msg, has_msg := wire.json_get(root, "message")
		if !has_msg {
			return {}, .Invalid
		}
		return classify_message(msg, .Snapshot)
	case "agent_end":
		return classify_end(root)
	case "agent_settled":
		f.kind = .Settled
	case "auto_retry_start":
		f.kind = .Retry_Start
	case "auto_retry_end":
		flag, has_flag := wire.json_get(root, "success")
		if !has_flag || flag.kind != .Bool {
			return {}, .Invalid
		}
		f.kind = .Retry_End
		f.ok = flag.boolean
	case "error":
		f.kind = .Failure
	case "tool_execution_update":
		f.kind = .Tool
	case "tool_execution_start", "tool_execution_end":
		f.kind = .Tool
		f.tool_event = .Start if kind == "tool_execution_start" else .End
		id, has_id, ok_id := wire.json_string(root, "toolCallId")
		name, has_name, ok_name := wire.json_string(root, "toolName")
		f.tool_id, f.tool_name = id, name
		f.tool_valid = has_id && ok_id && has_name && ok_name
		if f.tool_event == .End {
			flag, has_flag := wire.json_get(root, "isError")
			if !has_flag || flag.kind != .Bool {
				f.tool_valid = false
			} else {
				f.tool_failed = flag.boolean
			}
		}
	case "extension_ui_request":
		id, has_id, ok_id := wire.json_string(root, "id")
		method, has_method, ok_method := wire.json_string(root, "method")
		if !has_id || !ok_id || !has_method || !ok_method {
			return {}, .Invalid
		}
		f.id = id
		f.text = method
		f.kind = Frame_Kind.Inert if inert_method(method) else Frame_Kind.Dialog
	case:
		f.kind = Frame_Kind.Inert if inert_event(kind) else Frame_Kind.Unknown
		if f.kind == .Unknown {
			id, _, ok := wire.json_string(root, "id")
			if !ok do return {}, .Invalid
			f.tool_id, f.tool_event, f.tool_valid = id, .Start, id != ""
		}
	}
	return f, .None
}
