package codex

import "core:strings"

import "../wire"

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
