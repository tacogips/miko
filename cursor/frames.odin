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
	kind:        Record_Kind,
	text:        string, // delta, snapshot or result text, a view into the parse arena
	session:     string, // valid session_id, or "" when absent
	is_blank:    bool, // Result: no nonblank text
	usage:       agent.Usage,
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
	if has_subtype && subtype == "delta" {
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
		rec.kind = .Tool
		return rec, .None
	case "system", "user", "assistant", "thinking":
		rec.kind = .Inert
		return rec, .None
	}
	return {}, .Invalid
}
