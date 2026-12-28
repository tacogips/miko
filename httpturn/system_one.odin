package httpturn

import "core:mem"
import "core:strings"
import "../agent"
import "../wire"

System_One_Request :: struct {
	model: string,
	state: string, // JSON text
	questions: []Question,
	assets: []Asset,
}

// Every string and slice belongs to the allocator supplied to system_one.
System_One_Result :: struct {
	model: string,
	answers: []Answer, // in request order
	has_usage: bool,
	input_tokens, output_tokens: u64,
}

@(private = "file")
System_One_State :: struct {
	questions: []Question,
	result: System_One_Result,
	violation: Answer_Violation,
}

@(private = "file")
Asset_References :: struct {
	keys: []string,
	order: []int,
	seen: []bool,
}

@(private = "file")
reference_asset :: proc(refs: Asset_References, id: string) -> bool {
	lo, hi := 0, len(refs.order)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		i := refs.order[mid]
		if refs.keys[i] == id {
			refs.seen[i] = true
			return true
		}
		if refs.keys[i] < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return false
}

@(private = "file")
scan_references :: proc(v: wire.Json, refs: Asset_References) -> bool {
	if v.kind == .String {
		reference_asset(refs, v.text)
	}
	if v.kind == .Object {
		t, _, _ := wire.json_string(v, "type")
		if t == "image_url" {
			img, found := wire.json_get(v, "image_url")
			id, has_id, id_ok := wire.json_string(img, "url")
			return len(v.items) == 2 && found && img.kind == .Object &&
				len(img.items) == 1 && has_id && id_ok && reference_asset(refs, id)
		}
	}
	for item in v.items {
		if !scan_references(item, refs) {
			return false
		}
	}
	return true
}

@(private = "file")
system_content :: proc(
	text: string, depth: int, tmp: mem.Allocator, refs: Asset_References,
	bad: Request_Violation, allow_null := false,
) -> Decisions_Error {
	v, err := typed_blob(text, depth, tmp, bad)
	if err.kind != .None {
		return err
	}
	switch v.kind {
	case .String:
		if typed_blank(v.text) {
			return request_failure(bad)
		}
	case .Array, .Object:
		if len(v.items) == 0 {
			return request_failure(bad)
		}
	case .Null:
		if !allow_null {
			return request_failure(bad)
		}
	case .Bool, .Number:
		return request_failure(bad)
	}
	if !scan_references(v, refs) {
		return request_failure(.InvalidReference)
	}
	return {}
}

@(private = "file")
canonical_base64 :: proc(s: string) -> bool {
	if !agent.valid_base64(s) {
		return false
	}
	if s[len(s) - 1] != '=' {
		return true
	}
	alphabet :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	if s[len(s) - 2] == '=' {
		return strings.index_byte(alphabet, s[len(s) - 3]) % 16 == 0
	}
	return strings.index_byte(alphabet, s[len(s) - 2]) % 4 == 0
}

@(private = "file")
system_question :: proc(q: Question, refs: Asset_References, tmp: mem.Allocator) -> Decisions_Error {
	bad := request_failure(.InvalidQuestion)
	if err := system_content(q.instructions, 3, tmp, refs, .InvalidQuestion); err.kind != .None {
		return err
	}
	if (q.kind != .Noul && (q.yes != "" || q.no != "")) ||
		(q.kind != .Choice && len(q.choices) != 0) ||
		(q.kind != .Score && len(q.scores) != 0) {
		return bad
	}
	switch q.kind {
	case .Noul:
		if q.yes == "" && q.no == "" {
			return {}
		}
		if err := system_content(q.yes, 4, tmp, refs, .InvalidQuestion); err.kind != .None {
			return err
		}
		return system_content(q.no, 4, tmp, refs, .InvalidQuestion)
	case .Choice:
		if len(q.choices) < 2 || len(q.choices) > 255 {
			return bad
		}
		keys: [255]string
		for ch, i in q.choices {
			if !valid_utf8(ch.key) || typed_blank(ch.key) {
				return bad
			}
			keys[i] = ch.key
			if err := system_content(ch.json, 4, tmp, refs, .InvalidQuestion, true); err.kind != .None {
				return err
			}
		}
		used := keys[:len(q.choices)]
		order, ok := order_of(used, tmp)
		if !ok {
			return {kind = .OutOfMemory}
		}
		if has_duplicate(used, order) {
			return bad
		}
	case .Score:
		if len(q.scores) < 2 || len(q.scores) > 10 {
			return bad
		}
		for score in q.scores {
			if err := system_content(score, 4, tmp, refs, .InvalidQuestion); err.kind != .None {
				return err
			}
		}
	case .Box:
		if len(refs.keys) == 0 {
			return bad
		}
	case:
		return bad
	}
	return {}
}

@(private = "file")
validate_system_one :: proc(req: System_One_Request, limit: u64, tmp: mem.Allocator) -> Decisions_Error {
	if !agent.valid_model(req.model) || typed_blank(req.model) || len(req.questions) == 0 {
		return request_failure(.MissingRequired)
	}
	// Even the empty JSON envelopes for these entries need these bytes.
	// Bound the counts before sizing the key and reference tables.
	if u64(len(req.questions)) > limit / 32 || u64(len(req.assets)) > limit / 44 {
		return request_failure(.TooLarge)
	}
	keys, akerr := make([]string, len(req.assets), tmp)
	if akerr != nil {
		return {kind = .OutOfMemory}
	}
	remaining := limit
	for asset, i in req.assets {
		if u64(len(asset.data_base64)) > remaining {
			return request_failure(.TooLarge)
		}
		remaining -= u64(len(asset.data_base64))
		if !valid_utf8(asset.key) || typed_blank(asset.key) ||
			(asset.format != "png" && asset.format != "jpg" && asset.format != "jpeg") ||
			!canonical_base64(asset.data_base64) {
			return request_failure(.InvalidAsset)
		}
		keys[i] = asset.key
	}
	order, aok := order_of(keys, tmp)
	if !aok {
		return {kind = .OutOfMemory}
	}
	if has_duplicate(keys, order) {
		return request_failure(.InvalidAsset)
	}
	seen, serr := make([]bool, len(keys), tmp)
	if serr != nil {
		return {kind = .OutOfMemory}
	}
	refs := Asset_References{keys, order, seen}
	if err := system_content(req.state, 1, tmp, refs, .InvalidState); err.kind != .None {
		return err
	}
	qkeys, qkerr := make([]string, len(req.questions), tmp)
	if qkerr != nil {
		return {kind = .OutOfMemory}
	}
	for q, i in req.questions {
		if !valid_utf8(q.key) || typed_blank(q.key) {
			return request_failure(.InvalidKey)
		}
		qkeys[i] = q.key
		if err := system_question(q, refs, tmp); err.kind != .None {
			return err
		}
	}
	qorder, qok := order_of(qkeys, tmp)
	if !qok {
		return {kind = .OutOfMemory}
	}
	if has_duplicate(qkeys, qorder) {
		return request_failure(.InvalidKey)
	}
	for used in refs.seen {
		if !used {
			return request_failure(.InvalidReference)
		}
	}
	return {}
}

@(private)
same_json :: proc(a, b: wire.Json) -> bool {
	if a.kind != b.kind || len(a.items) != len(b.items) {
		return false
	}
	switch a.kind {
	case .Null:
		return true
	case .Bool:
		return a.boolean == b.boolean
	case .String:
		return a.text == b.text
	case .Number:
		if a.text == b.text {
			return true
		}
		has_fraction :: proc(s: string) -> bool {
			for c in s {
				if c == '.' || c == 'e' || c == 'E' {
					return true
				}
			}
			return false
		}
		if !has_fraction(a.text) || !has_fraction(b.text) {
			return false
		}
		av, aok := wire.json_float(a)
		bv, bok := wire.json_float(b)
		return aok && bok && av == bv
	case .Array:
		for item, i in a.items {
			if !same_json(item, b.items[i]) {
				return false
			}
		}
	case .Object:
		for item, i in a.items {
			other, found := wire.json_get(b, a.keys[i])
			if !found || !same_json(item, other) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
system_finalize :: proc(r: ^Run) -> bool {
	s := (^System_One_State)(r.user)
	root, ok := typed_root(r, &s.violation)
	if !ok {
		return false
	}
	bad :: proc(r: ^Run, s: ^System_One_State, reason: Answer_Violation) -> bool {
		s.violation = reason
		return fail_frame(r)
	}
	model, present, mok := wire.json_string(root, "model")
	if !mok || !present || typed_blank(model) {
		return bad(r, s, .Model)
	}
	answers, found := wire.json_get(root, "answers")
	if !found || answers.kind != .Object {
		return bad(r, s, .Decode)
	}
	if len(answers.items) != len(s.questions) {
		return bad(r, s, .Keys)
	}
	if usage, has_usage := wire.json_get(root, "usage"); has_usage && usage.kind != .Null {
		ni, hi, iok := wire.json_count(usage, "input_tokens")
		no, ho, ook := wire.json_count(usage, "output_tokens")
		if usage.kind != .Object || !hi || !ho || !iok || !ook {
			return bad(r, s, .Decode)
		}
		s.result.has_usage = true
		s.result.input_tokens, s.result.output_tokens = ni, no
	}
	s.result.model, ok = agent.dup_string(model, r.a)
	if !ok {
		return fail_memory(r)
	}
	list, err := make([]Answer, len(s.questions), r.a)
	if err != nil {
		return fail_memory(r)
	}
	s.result.answers = list
	for q, i in s.questions {
		v, has := wire.json_get(answers, q.key)
		if !has {
			return bad(r, s, .Keys)
		}
		decode: Dec
		valid, oom := decode_answer(&decode, q, q.key, v, &list[i], r.a, r.frame_alloc, true)
		if oom {
			return fail_memory(r)
		}
		if !valid {
			return bad(r, s, .InvalidAnswer)
		}
	}
	return !step(r, .Terminal, true).stop
}

// Performs one bounded System One POST. Only success returns an owned result.
system_one :: proc(
	o: ^Typed_Options, req: System_One_Request, cancel: agent.Cancel, a: mem.Allocator,
) -> (System_One_Result, Decisions_Error) {
	route, ok := typed_route(o, .SystemOne)
	if !ok {
		return {}, request_failure(.InvalidConfig)
	}
	scratch: wire.Wipe_Arena
	wire.wipe_arena_init(&scratch, a)
	defer wire.wipe_arena_destroy(&scratch)
	tmp := wire.wipe_arena_allocator(&scratch)
	body: Out
	post_body_init(&body, tmp, o.limits)
	if err := validate_system_one(req, body.cap, tmp); err.kind != .None {
		return {}, err
	}
	request := Decisions_Request{model = req.model, state = req.state, questions = req.questions, assets = req.assets}
	if !write_request(&body, request, tmp, true) {
		return {}, post_body_error(body)
	}
	state := System_One_State{questions = req.questions}
	err := typed_post(o, route, &body, len(req.assets) > 0, cancel, a, tmp, system_finalize, &state, &state.violation)
	if err.kind != .None {
		free_system_one(&state.result, a)
		return {}, err
	}
	return state.result, {}
}

free_system_one :: proc(result: ^System_One_Result, a: mem.Allocator) {
	agent.free_string(result.model, a)
	free_answers(result.answers, a)
	result^ = {}
}
