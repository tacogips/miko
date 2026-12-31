package httpturn

import "core:mem"
import "../agent"
import "../wire"

Extraction_Field_Kind :: enum u8 {
	Text,
	List,
}

Extraction_Items :: enum u8 {
	Unset,
	Text,
	Number,
	Date,
}

Extraction_Field :: struct {
	key: string,
	kind: Extraction_Field_Kind,
	items: Extraction_Items,
	instructions: string, // JSON text, empty when absent
}

Extraction_Request :: struct {
	model: string,
	state: string, // plain UTF-8 with no normalization
	family: Model_Family,
	fields: []Extraction_Field,
}

// Coordinates count Unicode scalar values. End is exclusive.
Extraction_Span :: struct {
	start, end: u64,
}

Extraction_Item :: struct {
	value: string,
	has_span: bool,
	span: Extraction_Span,
}

Extraction_Answer_Kind :: enum u8 {
	Text,
	List,
	Refusal,
}

Extraction_Answer :: struct {
	key: string,
	kind: Extraction_Answer_Kind,
	has_value: bool, // distinguishes null from an empty string or list
	value: string, // Text
	has_span: bool,
	span: Extraction_Span, // Text
	items: []Extraction_Item, // List
}

// A successful or refused extraction owns every string and slice.
Extraction_Result :: struct {
	id: string,
	has_id: bool,
	model: string,
	usage: Decision_Usage,
	answers: []Extraction_Answer, // in request order
}

@(private = "file")
Extraction_State :: struct {
	request: Extraction_Request,
	result: Extraction_Result,
	violation: Answer_Violation,
	refused: bool,
}

@(private = "file")
write_extraction :: proc(body: ^Out, req: Extraction_Request, tmp: mem.Allocator) -> Decisions_Error {
	if u64(len(req.state)) > body.cap || len(req.fields) > 128 {
		return request_failure(.TooLarge)
	}
	if typed_blank(req.model) || !agent.valid_model(req.model) || req.family > .TypeSafeJev {
		return request_failure(.InvalidConfig)
	}
	if !valid_utf8(req.state) || typed_blank(req.state) {
		return request_failure(.InvalidState)
	}
	if len(req.fields) == 0 {
		return request_failure(.MissingRequired)
	}
	keys: [128]string
	for field, i in req.fields {
		if !key_valid(field.key) {
			return request_failure(.InvalidKey)
		}
		keys[i] = field.key
		switch field.kind {
		case .Text:
			if field.items != .Unset {
				return request_failure(.InvalidQuestion)
			}
		case .List:
			if field.items <= .Unset || field.items > .Date {
				return request_failure(.InvalidQuestion)
			}
			if req.family == .Perplexity && field.items != .Text {
				return request_failure(.UnsupportedQuestion)
			}
		case:
			return request_failure(.InvalidQuestion)
		}
	}
	used := keys[:len(req.fields)]
	order, ok := order_of(used, tmp)
	if !ok {
		return {kind = .OutOfMemory}
	}
	if has_duplicate(used, order) {
		return request_failure(.InvalidKey)
	}
	out_raw(body, "{\"model\":")
	out_str(body, req.model)
	out_raw(body, ",\"state\":")
	out_str(body, req.state)
	out_raw(body, ",\"fields\":{")
	for idx, n in order {
		if !out_ok(body) {
			return post_body_error(body^)
		}
		field := req.fields[idx]
		if n > 0 {
			out_byte(body, ',')
		}
		out_key(body, field.key)
		if field.kind == .Text {
			out_raw(body, "{\"type\":\"text\"")
		} else {
			names := #partial [Extraction_Items]string{.Text = "text", .Number = "number", .Date = "date"}
			out_raw(body, "{\"type\":\"list\",\"items\":")
			out_str(body, names[field.items])
		}
		if field.instructions != "" {
			instructions, err := typed_blob(field.instructions, 3, tmp, .InvalidQuestion)
			if err.kind != .None {
				return err
			}
			out_raw(body, ",\"instructions\":")
			out_json(body, instructions)
		}
		out_byte(body, '}')
	}
	out_raw(body, "}}")
	if !out_ok(body) {
		return post_body_error(body^)
	}
	return {}
}

// One byte boundary per scalar plus the terminal byte offset. State length
// is at most the encoded request limit, so offsets fit in u32.
@(private = "file")
scalar_boundaries :: proc(state: string, tmp: mem.Allocator) -> ([]u32, bool) {
	count := 0
	for _ in state {
		count += 1
	}
	boundaries, err := make([]u32, count + 1, tmp)
	if err != nil {
		return nil, false
	}
	i := 0
	for _, offset in state {
		boundaries[i] = u32(offset)
		i += 1
	}
	boundaries[count] = u32(len(state))
	return boundaries, true
}

@(private = "file")
read_span :: proc(span: wire.Json, value, state: string, offsets: []u32) -> (Extraction_Span, bool) {
	if span.kind != .Array || len(span.items) != 2 {
		return {}, false
	}
	start, end := span.items[0], span.items[1]
	if !start.is_uint || !end.is_uint ||
		start.uint_val > end.uint_val || end.uint_val >= u64(len(offsets)) {
		return {}, false
	}
	if value != state[offsets[start.uint_val]:offsets[end.uint_val]] {
		return {}, false
	}
	return {start.uint_val, end.uint_val}, true
}

@(private = "file")
decode_extraction_answer :: proc(
	out: ^Extraction_Answer, v: wire.Json, field: Extraction_Field,
	state: string, offsets: []u32, a: mem.Allocator,
) -> (valid, oom: bool) {
	kind, has_kind, kind_ok := wire.json_string(v, "type")
	if !has_kind || !kind_ok {
		return false, false
	}
	ok: bool
	out.key, ok = agent.dup_string(field.key, a)
	if !ok {
		return false, true
	}
	if kind == "refusal" {
		out.kind = .Refusal
		return true, false
	}
	value, present := wire.json_get(v, "value")
	switch {
	case kind == "text" && field.kind == .Text:
		out.kind = .Text
		location, _ := wire.json_get(v, "span")
		if !present || value.kind != .String {
			return present && value.kind == .Null && location.kind == .Null, false
		}
		out.span, ok = read_span(location, value.text, state, offsets)
		if !ok {
			return false, false
		}
		out.has_value, out.has_span = true, true
		out.value, ok = agent.dup_string(value.text, a)
		return ok, !ok
	case kind == "list" && field.kind == .List:
		out.kind = .List
		if alias, aliased := wire.json_get(v, "values"); aliased {
			if present {
				return false, false
			}
			value, present = alias, true
		}
		locations, _ := wire.json_get(v, "spans")
		if !present || value.kind != .Array {
			return present && value.kind == .Null && locations.kind == .Null, false
		}
		if locations.kind != .Array || len(locations.items) != len(value.items) {
			return false, false
		}
		items, err := make([]Extraction_Item, len(value.items), a)
		if err != nil {
			return false, true
		}
		out.items, out.has_value = items, true
		for item, i in value.items {
			if item.kind != .String {
				return false, false
			}
			if location := locations.items[i]; location.kind != .Null {
				items[i].span, ok = read_span(location, item.text, state, offsets)
				if !ok {
					return false, false
				}
				items[i].has_span = true
			}
			items[i].value, ok = agent.dup_string(item.text, a)
			if !ok {
				return false, true
			}
		}
		return true, false
	}
	return false, false
}

@(private = "file")
extraction_finalize :: proc(r: ^Run) -> bool {
	s := (^Extraction_State)(r.user)
	root, ok := typed_root(r, &s.violation)
	if !ok {
		return false
	}
	bad :: proc(r: ^Run, s: ^Extraction_State, reason: Answer_Violation) -> bool {
		s.violation = reason
		return fail_frame(r)
	}
	model, present, mok := wire.json_string(root, "model")
	if !present || !mok {
		return bad(r, s, .Decode)
	}
	if !model_matches(s.request.model, model) {
		return bad(r, s, .Model)
	}
	answers, found := wire.json_get(root, "answers")
	usage, uok := wire.json_get(root, "usage")
	id, has_id, id_ok := wire.json_string(root, "id")
	if !found || answers.kind != .Object || !uok || usage.kind != .Object || !id_ok {
		return bad(r, s, .Decode)
	}
	if len(answers.items) != len(s.request.fields) {
		return bad(r, s, .Keys)
	}
	usage_value, usage_error := router_usage(usage)
	if usage_error != .None {
		return bad(r, s, usage_error)
	}
	offsets, bok := scalar_boundaries(s.request.state, r.frame_alloc)
	if !bok {
		return fail_memory(r)
	}
	s.result.usage = usage_value
	s.result.id, ok = agent.dup_string(id, r.a)
	if !ok {
		return fail_memory(r)
	}
	s.result.has_id = has_id
	s.result.model, ok = agent.dup_string(model, r.a)
	if !ok {
		return fail_memory(r)
	}
	list, err := make([]Extraction_Answer, len(s.request.fields), r.a)
	if err != nil {
		return fail_memory(r)
	}
	s.result.answers = list
	for field, i in s.request.fields {
		v, has := wire.json_get(answers, field.key)
		if !has {
			return bad(r, s, .Keys)
		}
		valid, oom := decode_extraction_answer(&list[i], v, field, s.request.state, offsets, r.a)
		if oom {
			return fail_memory(r)
		}
		if !valid {
			return bad(r, s, .InvalidAnswer)
		}
		s.refused |= list[i].kind == .Refusal
	}
	return !step(r, .Terminal, true).stop
}

// Performs one bounded extraction POST. Refused returns the complete validated
// result with refusal answers identified by kind. Other failures return zero.
extract :: proc(
	o: ^Typed_Options, req: Extraction_Request, cancel: agent.Cancel, a: mem.Allocator,
) -> (Extraction_Result, Decisions_Error) {
	route, ok := typed_route(o, .Extractions)
	if !ok {
		return {}, request_failure(.InvalidConfig)
	}
	scratch: wire.Wipe_Arena
	wire.wipe_arena_init(&scratch, a)
	defer wire.wipe_arena_destroy(&scratch)
	tmp := wire.wipe_arena_allocator(&scratch)
	body: Out
	post_body_init(&body, tmp, o.limits)
	if err := write_extraction(&body, req, tmp); err.kind != .None {
		return {}, err
	}
	state := Extraction_State{request = req}
	err := typed_post(o, route, &body, false, cancel, a, tmp, extraction_finalize, &state, &state.violation)
	if err.kind != .None {
		free_extraction(&state.result, a)
		return {}, err
	}
	if state.refused {
		return state.result, {kind = .Refused}
	}
	return state.result, {}
}

free_extraction :: proc(result: ^Extraction_Result, a: mem.Allocator) {
	agent.free_string(result.id, a)
	agent.free_string(result.model, a)
	for answer in result.answers {
		agent.free_string(answer.key, a)
		agent.free_string(answer.value, a)
		for item in answer.items {
			agent.free_string(item.value, a)
		}
		if answer.items != nil {
			delete(answer.items, a)
		}
	}
	if result.answers != nil {
		delete(result.answers, a)
	}
	result^ = {}
}
