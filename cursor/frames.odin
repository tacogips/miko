#+private
package cursor

// Classification of one complete stream-json record. The line is already
// length capped. Here it must be strict UTF-8 and one JSON object whose
// recognized fields have their documented types. The whole record is validated
// before anything is emitted. Provider payloads are never kept: error and tool
// records only select a kind.

import "core:mem"
import "core:unicode/utf8"
import "../agent"
import "../wire"

Record_Kind :: enum u8 {
	Invalid,
	Delta, // subtype delta with string text
	Snapshot, // type text
	Tool, // type tool_call
	Result, // successful terminal result
	Failure, // error evidence of any shape
	Inert, // recognized metadata that carries no answer
}

Record :: struct {
	activity: agent.Activity,
	blocks: []wire.Json, // lifetime: this record's parse arena
	cwd, permission: string,
	has_cwd, has_permission: bool,
	kind:        Record_Kind,
	text:        string, // delta, snapshot or result text, a view into the parse arena
	session:     string, // valid session_id, or "" when absent
	is_blank:    bool, // Result: no nonblank text
	usage:       agent.Usage,
	// Tool records. Only a tool level uses the ledger fields.
	tool_valid:  bool, // call_id, subtype and one *ToolCall object are present
	tool_done:   bool, // completed rather than started
	tool_ok:     bool, // result.success is present
	tool_denied: bool, // result.rejected is present
	tool_id:     string, // a view into the parse arena
	tool_kind:   agent.Tool_Kind,
}

Parse_Status :: enum u8 {
	None,
	Invalid,
	Memory,
}

// Optional unsigned counts and a finite nonnegative cost. Presence is kept,
// including zero. Any present value of the wrong type rejects the record.
parse_usage :: proc(obj: wire.Json) -> (u: agent.Usage, ok: bool) {
	raw, has := wire.json_get(obj, "usage")
	if !has || raw.kind == .Null {
		return {}, true
	}
	if raw.kind != .Object {
		return {}, false
	}
	Count :: struct {
		key:   string,
		field: agent.Usage_Field,
	}
	counts := [?]Count{
		{"input_tokens", .Input}, {"output_tokens", .Output}, {"cached_input_tokens", .Cached_Input},
		{"total_tokens", .Total}, {"reasoning_output_tokens", .Reasoning_Output},
		{"context_used", .Context_Used}, {"context_window", .Context_Window},
	}
	for c in counts {
		n, present, valid := wire.json_count(raw, c.key)
		if !valid {
			return {}, false
		}
		if !present {
			continue
		}
		u.present += {c.field}
		switch c.field {
		case .Input:
			u.input_tokens = n
		case .Output:
			u.output_tokens = n
		case .Cached_Input:
			u.cached_input_tokens = n
		case .Total:
			u.total_tokens = n
		case .Reasoning_Output:
			u.reasoning_output_tokens = n
		case .Context_Used:
			u.context_used = n
		case .Context_Window:
			u.context_window = n
		case .Cost_USD:
		}
	}
	if cost, found := wire.json_get(raw, "cost_usd"); found && cost.kind != .Null {
		value, valid := wire.json_float(cost)
		if !valid || value < 0 {
			return {}, false
		}
		u.present += {.Cost_USD}
		u.cost_usd = value
	}
	return u, true
}

tool_call_kind :: proc(key: string) -> agent.Tool_Kind {
	switch key {
	case "readToolCall", "lsToolCall":
		return .Read
	case "grepToolCall", "globToolCall":
		return .Search
	case "editToolCall", "writeToolCall", "deleteToolCall":
		return .Edit
	case "shellToolCall":
		return .Execute
	}
	return .Other
}

// Reads what a tool level needs and rejects nothing itself.
tool_fields :: proc(rec: ^Record, obj: wire.Json, subtype: string) {
	if subtype != "started" && subtype != "completed" {
		return
	}
	rec.tool_done = subtype == "completed"
	id, has_id, id_ok := wire.json_string(obj, "call_id")
	if !id_ok || !has_id {
		return
	}
	call, found := wire.json_get(obj, "tool_call")
	if !found || call.kind != .Object {
		return
	}
	matches := 0
	body: wire.Json
	for key, i in call.keys {
		if has_suffix(key, "ToolCall") {
			matches += 1
			body = call.items[i]
			rec.tool_kind = tool_call_kind(key)
		}
	}
	if matches != 1 || body.kind != .Object {
		return
	}
	if result, has := wire.json_get(body, "result"); has && result.kind == .Object {
		if ok, present := wire.json_get(result, "success"); present && ok.kind != .Null {
			rec.tool_ok = true
		}
		if no, present := wire.json_get(result, "rejected"); present && no.kind != .Null {
			rec.tool_denied = true
		}
	}
	rec.tool_id = id
	rec.tool_valid = true
}

// The assistant snapshot may contain blocks even when a delta is present.
assistant_activity :: proc(obj: wire.Json) -> (agent.Activity, []wire.Json, bool) {
	msg, present := wire.json_get(obj, "message")
	if !present do return .Harmless, nil, true
	if msg.kind != .Object do return .Unknown, nil, false
	content, found := wire.json_get(msg, "content")
	if !found || content.kind == .String do return .Harmless, nil, true
	if content.kind != .Array do return .Unknown, nil, false
	activity := agent.Activity.Harmless
	for block in content.items {
		typ, has_type, ok := wire.json_string(block, "type")
		if block.kind != .Object || !has_type || !ok do return .Unknown, nil, false
		if typ != "text" && typ != "thinking" {
			if _, _, id_ok := wire.json_string(block, "id"); !id_ok do return .Unknown, nil, false
			activity = .Unknown
		}
	}
	return activity, content.items, true
}

classify :: proc(line: string, a: mem.Allocator) -> (rec: Record, status: Parse_Status) {
	if !utf8.valid_string(line) {
		return {}, .Invalid
	}
	obj, fail := wire.json_parse(line, a)
	switch fail {
	case .None:
	case .Memory:
		return {}, .Memory
	case .Syntax, .Depth, .Duplicate, .Too_Large:
		return {}, .Invalid
	}
	if obj.kind != .Object {
		return {}, .Invalid
	}
	valid: bool
	session: string
	has_session: bool
	session, has_session, valid = wire.json_string(obj, "session_id")
	if !valid || (has_session && !name_ok(session)) {
		return {}, .Invalid
	}
	rec.session = session
	kind: string
	has_kind: bool
	kind, has_kind, valid = wire.json_string(obj, "type")
	if !valid {
		return {}, .Invalid
	}
	subtype: string
	has_subtype: bool
	subtype, has_subtype, valid = wire.json_string(obj, "subtype")
	if !valid {
		return {}, .Invalid
	}

	if kind == "assistant" {
		rec.activity, rec.blocks, valid = assistant_activity(obj)
		if !valid do return {}, .Invalid
	}

	// Failure evidence first: it wins over any success text on the same record.
	failed := has_kind && kind == "error"
	if has_kind && kind == "result" && has_subtype && subtype != "success" {
		failed = true
	}
	if flag, found := wire.json_get(obj, "is_error"); found && flag.kind != .Null {
		if flag.kind != .Bool {
			return {}, .Invalid
		}
		failed = failed || flag.boolean
	}
	if err, found := wire.json_get(obj, "error"); found && err.kind != .Null {
		failed = true
	}
	if failed {
		rec.kind = .Failure
		return rec, .None
	}

	text: string
	has_text: bool
	if has_subtype && subtype == "delta" && (!has_kind || kind == "text" || kind == "assistant" || kind == "thinking") {
		text, has_text, valid = wire.json_string(obj, "text")
		if !valid || !has_text {
			return {}, .Invalid
		}
		rec.kind = .Delta
		rec.text = text
		return rec, .None
	}
	if !has_kind {
		return {}, .Invalid
	}
	switch kind {
	case "text", "result":
		text, has_text, valid = wire.json_string(obj, "result")
		if !valid {
			return {}, .Invalid
		}
		if !has_text {
			text, has_text, valid = wire.json_string(obj, "text")
			if !valid {
				return {}, .Invalid
			}
		}
		if kind == "text" {
			if !has_text {
				return {}, .Invalid
			}
			rec.kind = .Snapshot
			rec.text = text
			return rec, .None
		}
		rec.kind = .Result
		rec.text = text
		rec.is_blank = !has_text || blank(text)
		if !rec.is_blank {
			u, ok := parse_usage(obj)
			if !ok {
				return {}, .Invalid
			}
			rec.usage = u
		}
		return rec, .None
	case "tool_call":
		_, has_id, id_ok := wire.json_string(obj, "call_id")
		if !id_ok {
			return {}, .Invalid
		}
		if !has_id {
			_, _, id_ok = wire.json_string(obj, "id")
			if !id_ok {
				return {}, .Invalid
			}
		}
		rec.kind, rec.activity = .Tool, .Tool
		tool_fields(&rec, obj, subtype)
		return rec, .None
	case "system":
		if subtype == "init" {
			rec.cwd, rec.has_cwd, valid = wire.json_string(obj, "cwd")
			if !valid do return {}, .Invalid
			rec.permission, rec.has_permission, valid = wire.json_string(obj, "permissionMode")
			if !valid do return {}, .Invalid
		} else if has_subtype {
			rec.activity = .Unknown
		}
		rec.kind = .Inert
		return rec, .None
	case "user", "assistant", "thinking", "connection", "retry":
		rec.kind = .Inert
		return rec, .None
	}
	id, _, id_ok := wire.json_string(obj, "id")
	if !id_ok do return {}, .Invalid
	rec.activity, rec.tool_id = .Unknown, id
	if id != "" {
		rec.kind, rec.tool_valid, rec.tool_kind = .Tool, true, .Other
	}
	return rec, .None
}
