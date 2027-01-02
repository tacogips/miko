package httpturn

// Per vendor frame codecs. Each parser turns one validated JSON frame into an
// ordered list of items and never decides settlement. Content comes first, then
// usage, then the terminal. Unknown output items are tool evidence. A recognized
// event with a malformed field, an unknown stop or a conflicting status is Bad.
// Item text borrows the frame and expires when the frame callback returns.

import "core:strings"
import "../agent"
import "../wire"

Item_Kind :: enum u8 {
	Text,
	Thinking,
	Usage,
	Terminal,
	Trailer,
	Provider_Error,
	Tool,
	Limits_Refused,
	Bad,
}

Item :: struct {
	kind:  Item_Kind,
	text:  string,
	usage: agent.Usage,
	stop:  string,
}

Parse_State :: struct {
	web_search: bool,
	usage:     agent.Usage, // merged so far, carried across frames
	has_usage: bool,
	id:        string, // set by the frame that carried one, borrowed from it
	id_set:    bool,
}

@(private = "file")
path_get :: proc(v: wire.Json, path: ..string) -> (wire.Json, bool) {
	cur := v
	for k in path {
		next, found := wire.json_get(cur, k)
		if !found || next.kind == .Null {
			return {}, false
		}
		cur = next
	}
	return cur, true
}

// present reports a non-null value, ok is false when it is not a string.
@(private = "file")
str_at :: proc(v: wire.Json, path: ..string) -> (s: string, present: bool, ok: bool) {
	n, found := path_get(v, ..path)
	if !found {
		return "", false, true
	}
	if n.kind != .String {
		return "", true, false
	}
	return n.text, true, true
}

@(private = "file")
count_at :: proc(v: wire.Json, path: ..string) -> (n: u64, present: bool, ok: bool) {
	item, found := path_get(v, ..path)
	if !found {
		return 0, false, true
	}
	if item.kind != .Number || !item.is_uint {
		return 0, true, false
	}
	return item.uint_val, true, true
}

@(private = "file")
sat_add :: proc(a, b: u64) -> u64 {
	if a > max(u64) - b {
		return max(u64)
	}
	return a + b
}

@(private = "file")
set_field :: proc(u: ^agent.Usage, f: agent.Usage_Field, v: u64) {
	u.present += {f}
	switch f {
	case .Input:
		u.input_tokens = v
	case .Output:
		u.output_tokens = v
	case .Cached_Input:
		u.cached_input_tokens = v
	case .Total:
		u.total_tokens = v
	case .Reasoning_Output:
		u.reasoning_output_tokens = v
	case .Context_Used:
		u.context_used = v
	case .Context_Window:
		u.context_window = v
	case .Cost_USD:
	}
}

// Folds one usage object into next by presence. Absent fields keep their prior
// value, explicit zero stays zero and nothing is inferred, in particular not
// the total and not the cost. False means a present value was unusable.
merge_usage :: proc(vendor: agent.Vendor, u: wire.Json, next: ^agent.Usage) -> bool {
	if u.kind != .Object {
		return true
	}
	input, cached, output, reasoning, total: u64
	has_input, has_cached, has_output, has_reasoning, has_total: bool
	ok: bool
	switch vendor {
	case .OpenAi:
		input, has_input, ok = count_at(u, "input_tokens")
		if !ok {return false}
		cached, has_cached, ok = count_at(u, "input_tokens_details", "cached_tokens")
		if !ok {return false}
		output, has_output, ok = count_at(u, "output_tokens")
		if !ok {return false}
		reasoning, has_reasoning, ok = count_at(u, "output_tokens_details", "reasoning_tokens")
		if !ok {return false}
		total, has_total, ok = count_at(u, "total_tokens")
		if !ok {return false}
	case .Anthropic:
		fresh: u64
		fresh_present: bool
		fresh, fresh_present, ok = count_at(u, "input_tokens")
		if !ok {return false}
		read: u64
		has_read: bool
		read, has_read, ok = count_at(u, "cache_read_input_tokens")
		if !ok {return false}
		created: u64
		created, _, ok = count_at(u, "cache_creation_input_tokens")
		if !ok {return false}
		if fresh_present {
			// Input includes cache reads and creation and never shrinks.
			input = sat_add(sat_add(fresh, read), created)
			if .Input in next.present && next.input_tokens > input {
				input = next.input_tokens
			}
			has_input = true
		}
		cached, has_cached = read, has_read
		output, has_output, ok = count_at(u, "output_tokens")
		if !ok {return false}
		reasoning, has_reasoning, ok = count_at(u, "output_tokens_details", "thinking_tokens")
		if !ok {return false}
	case .Gemini:
		input, has_input, ok = count_at(u, "promptTokenCount")
		if !ok {return false}
		cached, has_cached, ok = count_at(u, "cachedContentTokenCount")
		if !ok {return false}
		candidates, thoughts: u64
		has_candidates, has_thoughts: bool
		candidates, has_candidates, ok = count_at(u, "candidatesTokenCount")
		if !ok {return false}
		thoughts, has_thoughts, ok = count_at(u, "thoughtsTokenCount")
		if !ok {return false}
		reasoning, has_reasoning = thoughts, has_thoughts
		if has_candidates || has_thoughts {
			held: u64
			if has_thoughts {
				held = thoughts
			} else if .Reasoning_Output in next.present {
				held = next.reasoning_output_tokens
			}
			// Candidate counts exclude thought tokens on this API.
			output = sat_add(candidates, held)
			has_output = true
		}
		total, has_total, ok = count_at(u, "totalTokenCount")
		if !ok {return false}
	case .OpenRouter:
		input, has_input, ok = count_at(u, "prompt_tokens")
		if !ok {return false}
		cached, has_cached, ok = count_at(u, "prompt_tokens_details", "cached_tokens")
		if !ok {return false}
		output, has_output, ok = count_at(u, "completion_tokens")
		if !ok {return false}
		reasoning, has_reasoning, ok = count_at(u, "completion_tokens_details", "reasoning_tokens")
		if !ok {return false}
		total, has_total, ok = count_at(u, "total_tokens")
		if !ok {return false}
		if cost, found := path_get(u, "cost"); found {
			value, fine := wire.json_float(cost)
			if !fine || value < 0 {
				return false
			}
			next.present += {.Cost_USD}
			next.cost_usd = value
		}
	case .CursorApi, .ClaudeCode, .Codex, .Cursor, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .PiRpc, .Antigravity:
		return true
	}
	if has_input {set_field(next, .Input, input)}
	if has_cached {set_field(next, .Cached_Input, cached)}
	if has_output {set_field(next, .Output, output)}
	if has_reasoning {set_field(next, .Reasoning_Output, reasoning)}
	if has_total {set_field(next, .Total, total)}
	return true
}

// A tool stop is a non-completion: no tool is run and no tool right is carried.
STOP_TOOL_USE :: "tool_use"

@(private = "file")
canonical_stop :: proc(vendor: agent.Vendor, raw: string) -> (string, bool) {
	#partial switch vendor {
	case .OpenAi:
		switch raw {
		case "completed":
			return "end_turn", true
		case "incomplete":
			return "max_tokens", true
		case "tool_use", "tool_calls":
			return STOP_TOOL_USE, true
		}
	case .Anthropic:
		switch raw {
		case "end_turn", "stop_sequence":
			return "end_turn", true
		case "tool_use":
			return STOP_TOOL_USE, true
		case "max_tokens":
			return "max_tokens", true
		case "refusal":
			return "refusal", true
		}
	case .Gemini:
		switch raw {
		case "STOP":
			return "end_turn", true
		case "MAX_TOKENS":
			return "max_tokens", true
		case "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOOL_CALL":
			return STOP_TOOL_USE, true
		case "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII":
			return "refusal", true
		}
	case .OpenRouter:
		switch raw {
		case "stop":
			return "end_turn", true
		case "tool_calls":
			return STOP_TOOL_USE, true
		case "length":
			return "max_tokens", true
		case "content_filter":
			return "refusal", true
		}
	}
	return "", false
}

@(private = "file")
push :: proc(items: ^[dynamic]Item, it: Item) -> bool {
	_, err := append(items, it)
	return err == nil
}

@(private = "file")
bad :: proc(items: ^[dynamic]Item) -> bool {
	return push(items, Item{kind = .Bad})
}

// Appends a text or thinking item. An empty delta carries nothing.
@(private = "file")
push_text :: proc(items: ^[dynamic]Item, kind: Item_Kind, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	return push(items, Item{kind = kind, text = s})
}

@(private = "file")
usage_item :: proc(vendor: agent.Vendor, u: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	next := ps.usage
	if !merge_usage(vendor, u, &next) {
		return bad(items)
	}
	ps.usage = next
	ps.has_usage = true
	return push(items, Item{kind = .Usage, usage = next})
}

// Parses one frame. False only when an item could not be stored.
parse_frame :: proc(vendor: agent.Vendor, root: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	ps.id_set = false
	if root.kind != .Object {
		return bad(items)
	}
	switch vendor {
	case .OpenAi:
		return parse_openai(root, ps, items)
	case .Anthropic:
		return parse_anthropic(root, ps, items)
	case .Gemini:
		return parse_gemini(root, ps, items)
	case .OpenRouter:
		return parse_openrouter(root, ps, items)
	case .CursorApi, .ClaudeCode, .Codex, .Cursor, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .PiRpc, .Antigravity:
		return bad(items)
	}
	return bad(items)
}

@(private = "file")
openai_item :: proc(item: wire.Json, web: bool) -> Item_Kind {
	typ, present, ok := str_at(item, "type")
	if item.kind != .Object || !present || !ok do return .Bad
	if typ == "message" || typ == "reasoning" || (typ == "web_search_call" && web) do return .Text
	return .Tool
}

@(private = "file")
tool_item :: proc(items: ^[dynamic]Item) -> bool {
	if agent.activity_rule(.Locked, .Tool, false) == .Stop do return push(items, Item{kind = .Tool})
	return true
}

@(private = "file")
parse_openai :: proc(root: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	kind, _, kok := str_at(root, "type")
	if !kok {
		return bad(items)
	}
	if kind == "response.failed" || kind == "error" {
		return push(items, Item{kind = .Provider_Error})
	}
	if id, present, ok := str_at(root, "response", "id"); !ok {
		return bad(items)
	} else if present {
		ps.id, ps.id_set = id, true
	}
	if tools, present := path_get(root, "response", "tools"); present {
		if tools.kind != .Array do return bad(items)
		if len(tools.items) > 0 && !ps.web_search do return push(items, Item{kind = .Limits_Refused})
	}
	if kind == "response.output_item.added" || kind == "response.output_item.done" {
		item, _ := path_get(root, "item")
		activity := openai_item(item, ps.web_search)
		if activity == .Bad do return bad(items)
		if activity == .Tool do return tool_item(items)
	}
	if output, present := path_get(root, "response", "output"); present {
		if output.kind != .Array do return bad(items)
		for item in output.items {
			activity := openai_item(item, ps.web_search)
			if activity == .Bad do return bad(items)
			if activity == .Tool do return tool_item(items)
		}
	}
	if strings.has_prefix(kind, "response.function_call_arguments.") ||
	   strings.has_prefix(kind, "response.mcp_call") || strings.has_prefix(kind, "response.image_generation_call.") ||
	   strings.has_prefix(kind, "response.code_interpreter_call") ||
	   (strings.has_prefix(kind, "response.web_search_call.") && !ps.web_search) {
		return tool_item(items)
	}
	delta_kind := Item_Kind.Bad
	if kind == "response.output_text.delta" {
		delta_kind = .Text
	} else if strings.contains(kind, "reasoning") && strings.has_suffix(kind, ".delta") {
		delta_kind = .Thinking
	}
	if delta_kind != .Bad {
		d, present, ok := str_at(root, "delta")
		if !ok || !present {
			return bad(items)
		}
		if !push_text(items, delta_kind, d) {
			return false
		}
	}
	u, has_u := path_get(root, "response", "usage")
	if !has_u {
		u, has_u = path_get(root, "usage")
	}
	if has_u && u.kind == .Object {
		if !usage_item(.OpenAi, u, ps, items) {
			return false
		}
	}
	if kind == "response.completed" || kind == "response.incomplete" || kind == "response.tool_calls" || kind == "response.tool_use" {
		want := kind[len("response."):]
		status, present, ok := str_at(root, "response", "status")
		if !ok do return bad(items)
		if present && (status == "tool_use" || status == "tool_calls") do return tool_item(items)
		if present && status != want do return bad(items)
		stop, _ := canonical_stop(.OpenAi, want)
		return push(items, Item{kind = .Terminal, stop = stop})
	}
	return true
}

@(private = "file")
parse_anthropic :: proc(root: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	kind, _, kok := str_at(root, "type")
	if !kok {
		return bad(items)
	}
	if kind == "error" {
		return push(items, Item{kind = .Provider_Error})
	}
	if id, present, ok := str_at(root, "message", "id"); !ok {
		return bad(items)
	} else if present {
		ps.id, ps.id_set = id, true
	}
	if kind == "content_block_start" {
		typ, present, ok := str_at(root, "content_block", "type")
		if !present || !ok do return bad(items)
		switch typ {
		case "text", "thinking", "redacted_thinking":
		case "server_tool_use", "web_search_tool_result":
			if !ps.web_search do return tool_item(items)
			if typ == "server_tool_use" {
				name, has_name, name_ok := str_at(root, "content_block", "name")
				if !has_name || !name_ok do return bad(items)
				if name != "web_search" do return tool_item(items)
			}
		case: return tool_item(items)
		}
	}
	dtype, has_dtype, dok := str_at(root, "delta", "type")
	if !dok {
		return bad(items)
	}
	if has_dtype && dtype == "text_delta" {
		s, present, ok := str_at(root, "delta", "text")
		if !ok || !present {
			return bad(items)
		}
		if !push_text(items, .Text, s) {
			return false
		}
	} else if has_dtype && dtype == "thinking_delta" {
		s, present, ok := str_at(root, "delta", "thinking")
		if !ok || !present {
			return bad(items)
		}
		if !push_text(items, .Thinking, s) {
			return false
		}
	} else if has_dtype && dtype != "signature_delta" && dtype != "citations_delta" &&
	        !(ps.web_search && dtype == "input_json_delta") {
		return tool_item(items)
	}

	u, has_u := path_get(root, "usage")
	if !has_u {
		u, has_u = path_get(root, "message", "usage")
	}
	if has_u && u.kind == .Object {
		if !usage_item(.Anthropic, u, ps, items) {
			return false
		}
	}
	if kind == "message_stop" {
		return push(items, Item{kind = .Trailer})
	}
	if kind == "message_delta" {
		raw, present, ok := str_at(root, "delta", "stop_reason")
		if !ok {
			return bad(items)
		}
		if present {
			stop, known := canonical_stop(.Anthropic, raw)
			if !known {
				return bad(items)
			}
			return push(items, Item{kind = .Terminal, stop = stop})
		}
	}
	return true
}

@(private = "file")
parse_gemini :: proc(root: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	if _, has_err := path_get(root, "error"); has_err {
		return push(items, Item{kind = .Provider_Error})
	}
	stop := ""
	has_stop := false
	if cands, found := path_get(root, "candidates"); found {
		if cands.kind != .Array {
			return bad(items)
		}
		if len(cands.items) > 0 {
			c0 := cands.items[0]
			if c0.kind != .Object {
				return bad(items)
			}
			if parts, has_parts := path_get(c0, "content", "parts"); has_parts {
				if parts.kind != .Array {
					return bad(items)
				}
				for part in parts.items {
					if part.kind != .Object {
						return bad(items)
					}
					for key in part.keys {
						if key != "text" && key != "thought" && key != "thoughtSignature" do return tool_item(items)
					}
					if _, _, valid := str_at(part, "thoughtSignature"); !valid do return bad(items)
					text, present, ok := str_at(part, "text")
					if !ok {
						return bad(items)
					}
					if !present {
						continue
					}
					pkind := Item_Kind.Text
					if t, has_t := path_get(part, "thought"); has_t {
						if t.kind != .Bool {
							return bad(items)
						}
						if t.boolean {
							pkind = .Thinking
						}
					}
					if !push_text(items, pkind, text) {
						return false
					}
				}
			}
			raw, present, ok := str_at(c0, "finishReason")
			if !ok {
				return bad(items)
			}
			if present {
				s, known := canonical_stop(.Gemini, raw)
				if !known {
					return bad(items)
				}
				stop, has_stop = s, true
			}
		}
	}
	if u, has_u := path_get(root, "usageMetadata"); has_u && u.kind == .Object {
		if !usage_item(.Gemini, u, ps, items) {
			return false
		}
	}
	if has_stop {
		return push(items, Item{kind = .Terminal, stop = stop})
	}
	return true
}

@(private = "file")
parse_openrouter :: proc(root: wire.Json, ps: ^Parse_State, items: ^[dynamic]Item) -> bool {
	if _, has_err := path_get(root, "error"); has_err {
		return push(items, Item{kind = .Provider_Error})
	}
	stop := ""
	has_stop := false
	if choices, found := path_get(root, "choices"); found {
		if choices.kind != .Array {
			return bad(items)
		}
		if len(choices.items) > 0 {
			c0 := choices.items[0]
			if c0.kind != .Object {
				return bad(items)
			}
			if delta, has_delta := path_get(c0, "delta"); has_delta {
				if delta.kind != .Object do return bad(items)
				for key in delta.keys {
					switch key {
					case "role", "content", "reasoning", "reasoning_details", "refusal", "annotations":
					case "tool_calls":
						calls, present := path_get(delta, key)
						if present && calls.kind != .Array do return bad(items)
						if len(calls.items) > 0 do return tool_item(items)
					case:
						value, present := path_get(delta, key)
						if present && !(value.kind == .Array && len(value.items) == 0) do return tool_item(items)
					}
				}
			}
			content, has_content, ok1 := str_at(c0, "delta", "content")
			reasoning, has_reasoning, ok2 := str_at(c0, "delta", "reasoning")
			if !ok1 || !ok2 {
				return bad(items)
			}
			if has_content && !push_text(items, .Text, content) {
				return false
			}
			if has_reasoning && !push_text(items, .Thinking, reasoning) {
				return false
			}
			raw, present, ok := str_at(c0, "finish_reason")
			if !ok {
				return bad(items)
			}
			if present {
				if raw == "error" {
					return push(items, Item{kind = .Provider_Error})
				}
				s, known := canonical_stop(.OpenRouter, raw)
				if !known {
					return bad(items)
				}
				stop, has_stop = s, true
			}
		}
	}
	if u, has_u := path_get(root, "usage"); has_u && u.kind == .Object {
		if !usage_item(.OpenRouter, u, ps, items) {
			return false
		}
	}
	if has_stop {
		return push(items, Item{kind = .Terminal, stop = stop})
	}
	return true
}
