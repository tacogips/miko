package httpturn

import "core:mem"
import "core:slice"
import "core:unicode/utf8"
import "../agent"
import "../wire"

@(private = "file")
rune_count :: proc(s: string) -> int {
	n := 0
	for _ in s {
		n += 1
	}
	return n
}

@(private = "file")
content :: proc(v: wire.Json) -> bool {
	switch v.kind {
	case .Null:
		return false
	case .String:
		return !agent.is_blank(v.text)
	case .Array, .Object:
		return len(v.items) > 0
	case .Bool, .Number:
		return true
	}
	return true
}

@(private)
key_valid :: proc(k: string) -> bool {
	if len(k) == 0 || len(k) > 64 {
		return false
	}
	for i in 0 ..< len(k) {
		c := k[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Index order of keys, ascending by bytes.
@(private)
order_of :: proc(keys: []string, a: mem.Allocator) -> ([]int, bool) {
	order, err := make([]int, len(keys), a)
	if err != nil {
		return nil, false
	}
	for &idx, i in order {
		idx = i
	}
	// lifetime: key_view and its borrowed keys live through the inline sort.
	key_view := keys
	less :: proc(i, j: int, ctx: rawptr) -> bool {
		k := (^[]string)(ctx)^
		return k[i] < k[j] || (k[i] == k[j] && i < j)
	}
	slice.sort_by_with_data(order, less, &key_view)
	return order, true
}

@(private)
has_duplicate :: proc(keys: []string, order: []int) -> bool {
	for i in 1 ..< len(order) {
		if keys[order[i]] == keys[order[i - 1]] {
			return true
		}
	}
	return false
}

@(private)
Checker :: struct {
	tmp:    mem.Allocator,
	family: Model_Family,
	assets: []Asset,
	refs:   []bool,
	oom:    bool,
	viol:   Request_Violation,
}

@(private = "file")
parse_blob :: proc(c: ^Checker, text: string, bad: Request_Violation) -> (v: wire.Json, ok: bool) {
	json, fail := wire.json_parse(text, c.tmp)
	switch fail {
	case .None:
		return json, true
	case .Memory:
		c.oom = true
	case .Depth:
		c.viol = .Depth
	case .Syntax, .Duplicate, .Too_Large:
		c.viol = bad
	}
	return {}, false
}

@(private = "file")
scan :: proc(c: ^Checker, v: wire.Json, perplexity_scan: bool) -> bool {
	switch v.kind {
	case .String:
		for a, i in c.assets {
			if a.key == v.text {
				c.refs[i] = true
			}
		}
	case .Array:
		for item in v.items {
			if !scan(c, item, perplexity_scan) {
				return false
			}
		}
	case .Object:
		if perplexity_scan && c.family == .Perplexity {
			if t, found := wire.json_get(v, "type"); found && t.kind == .String && t.text == "image_url" {
				c.viol = .InvalidReference
				return false
			}
		}
		for item in v.items {
			if !scan(c, item, perplexity_scan) {
				return false
			}
		}
	case .Null, .Bool, .Number:
	}
	return true
}

@(private = "file")
blob :: proc(c: ^Checker, text: string, bad: Request_Violation, perplexity_scan: bool) -> (wire.Json, bool) {
	v, ok := parse_blob(c, text, bad)
	if !ok {
		return {}, false
	}
	if !scan(c, v, perplexity_scan) {
		return {}, false
	}
	return v, true
}

// Validates the whole request. On failure c.viol or c.oom says why.
@(private)
validate_decisions :: proc(c: ^Checker, req: Decisions_Request) -> bool {
	c.family = req.family
	c.assets = req.assets
	refs, rerr := make([]bool, len(req.assets), c.tmp)
	if rerr != nil {
		c.oom = true
		return false
	}
	c.refs = refs
	if agent.is_blank(req.model) || len(req.questions) == 0 || agent.is_blank(req.state) {
		c.viol = .MissingRequired
		return false
	}
	if !agent.valid_model(req.model) || req.family > .TypeSafeJev || !utf8.valid_string(req.session_id) || !utf8.valid_string(req.user) {
		c.viol = .InvalidConfig
		return false
	}
	if rune_count(req.session_id) > 256 || rune_count(req.user) > 256 {
		c.viol = .InvalidConfig
		return false
	}
	// State: a string, a nonempty object or a nonempty array of parts.
	state, ok := parse_blob(c, req.state, .InvalidState)
	if !ok {
		return false
	}
	switch state.kind {
	case .String:
		if agent.is_blank(state.text) {
			c.viol = .MissingRequired
			return false
		}
		for a, i in req.assets {
			if a.key == state.text {
				refs[i] = true
			}
		}
	case .Object:
		if len(state.items) == 0 {
			c.viol = .MissingRequired
			return false
		}
		for item in state.items {
			if !scan(c, item, true) {
				return false
			}
		}
	case .Array:
		if len(state.items) == 0 {
			c.viol = .MissingRequired
			return false
		}
		for part in state.items {
			switch part.kind {
			case .String:
				for a, i in req.assets {
					if a.key == part.text {
						refs[i] = true
					}
				}
			case .Object:
				t, tpresent, tok := wire.json_string(part, "type")
				img, has_img := wire.json_get(part, "image_url")
				url := ""
				url_present := false
				url_ok := false
				if has_img && img.kind == .Object {
					url, url_present, url_ok = wire.json_string(img, "url")
				}
				if !tok || !tpresent || t != "image_url" || len(part.items) != 2 || !has_img || img.kind != .Object || !url_present || !url_ok || len(img.items) != 1 {
					c.viol = .InvalidState
					return false
				}
				if c.family == .Perplexity {
					c.viol = .InvalidReference
					return false
				}
				for a, i in req.assets {
					if a.key == url {
						refs[i] = true
					}
				}
			case .Null, .Bool, .Number, .Array:
				c.viol = .InvalidState
				return false
			}
		}
	case .Null, .Bool, .Number:
		c.viol = .InvalidState
		return false
	}
	// Questions, in key order. Keys are 1 to 64 safe characters and unique.
	qkeys, kerr := make([]string, len(req.questions), c.tmp)
	if kerr != nil {
		c.oom = true
		return false
	}
	for q, i in req.questions {
		if !key_valid(q.key) {
			c.viol = .InvalidKey
			return false
		}
		qkeys[i] = q.key
	}
	qorder, qok := order_of(qkeys, c.tmp)
	if !qok {
		c.oom = true
		return false
	}
	if has_duplicate(qkeys, qorder) {
		c.viol = .InvalidKey
		return false
	}
	for q in req.questions {
		switch q.kind {
		case .Noul:
			has_i := q.instructions != ""
			has_c := q.yes != "" || q.no != ""
			if (!has_i && !has_c) || (has_c && (q.yes == "" || q.no == "")) {
				c.viol = .InvalidQuestion
				return false
			}
			if has_i {
				v, vok := blob(c, q.instructions, .InvalidQuestion, true)
				if !vok {
					return false
				}
				if !content(v) {
					c.viol = .InvalidQuestion
					return false
				}
			}
			if has_c {
				for text in ([2]string{q.yes, q.no}) {
					v, vok := blob(c, text, .InvalidQuestion, true)
					if !vok {
						return false
					}
					if v.kind == .Null {
						c.viol = .InvalidQuestion
						return false
					}
				}
			}
		case .Choice:
			if len(q.choices) < 2 {
				c.viol = .InvalidQuestion
				return false
			}
			ckeys, cerr := make([]string, len(q.choices), c.tmp)
			if cerr != nil {
				c.oom = true
				return false
			}
			for ch, i in q.choices {
				if agent.is_blank(ch.key) {
					c.viol = .InvalidQuestion
					return false
				}
				ckeys[i] = ch.key
				v, vok := blob(c, ch.json, .InvalidQuestion, true)
				if !vok {
					return false
				}
				if v.kind == .Null {
					c.viol = .InvalidQuestion
					return false
				}
			}
			corder, cok := order_of(ckeys, c.tmp)
			if !cok {
				c.oom = true
				return false
			}
			if has_duplicate(ckeys, corder) {
				c.viol = .InvalidQuestion
				return false
			}
			if q.instructions != "" {
				if _, vok := blob(c, q.instructions, .InvalidQuestion, true); !vok {
					return false
				}
			}
		case .Score:
			if len(q.scores) == 0 {
				c.viol = .InvalidQuestion
				return false
			}
			for text in q.scores {
				v, vok := blob(c, text, .InvalidQuestion, true)
				if !vok {
					return false
				}
				if !content(v) {
					c.viol = .InvalidQuestion
					return false
				}
			}
			if q.instructions != "" {
				if _, vok := blob(c, q.instructions, .InvalidQuestion, true); !vok {
					return false
				}
			}
		case .Box:
			if c.family == .Perplexity {
				c.viol = .UnsupportedQuestion
				return false
			}
			v, vok := blob(c, q.instructions, .InvalidQuestion, true)
			if !vok {
				return false
			}
			if !content(v) {
				c.viol = .InvalidQuestion
				return false
			}
		}
	}
	akeys, aerr := make([]string, len(req.assets), c.tmp)
	if aerr != nil {
		c.oom = true
		return false
	}
	for a, i in req.assets {
		akeys[i] = a.key
	}
	aorder, aok := order_of(akeys, c.tmp)
	if !aok {
		c.oom = true
		return false
	}
	if has_duplicate(akeys, aorder) {
		c.viol = .InvalidAsset
		return false
	}
	for a, i in req.assets {
		fmt_ok := a.format == "png" || a.format == "jpg" || a.format == "jpeg"
		if len(a.key) == 0 || !refs[i] || !fmt_ok || !agent.valid_base64(a.data_base64) {
			c.viol = .InvalidAsset
			return false
		}
	}
	for text in ([2]string{req.provider, req.trace}) {
		if text == "" {
			continue
		}
		if _, vok := parse_blob(c, text, .InvalidConfig); !vok {
			return false
		}
	}
	return true
}

@(private = "file")
write_blob :: proc(o: ^Out, text: string, tmp: mem.Allocator) {
	out_json_text(o, text, tmp)
}

// Serializes a validated request with sorted keys.
@(private)
write_request :: proc(o: ^Out, req: Decisions_Request, tmp: mem.Allocator, system_one := false) -> bool {
	out_byte(o, '{')
	if len(req.assets) > 0 || system_one {
		akeys, aerr := make([]string, len(req.assets), tmp)
		if aerr != nil {
			o.oom = true
			return false
		}
		for a, i in req.assets {
			akeys[i] = a.key
		}
		order, order_ok := order_of(akeys, tmp)
		if !order_ok {
			o.oom = true
			return false
		}
		out_raw(o, "\"assets\":{")
		for idx, n in order {
			if n > 0 {
				out_byte(o, ',')
			}
			a := req.assets[idx]
			out_key(o, a.key)
			out_raw(o, "{\"data_base64\":")
			out_str(o, a.data_base64)
			out_raw(o, ",\"format\":")
			out_str(o, a.format)
			if system_one {
				out_raw(o, ",\"type\":\"image\"")
			}
			out_byte(o, '}')
		}
		out_raw(o, "},")
	}
	out_raw(o, "\"model\":")
	out_str(o, req.model)
	if req.provider != "" {
		out_raw(o, ",\"provider\":")
		write_blob(o, req.provider, tmp)
	}
	out_raw(o, ",\"questions\":{")
	qkeys, qkerr := make([]string, len(req.questions), tmp)
	if qkerr != nil {
		o.oom = true
		return false
	}
	for q, i in req.questions {
		qkeys[i] = q.key
	}
	qorder, qorder_ok := order_of(qkeys, tmp)
	if !qorder_ok {
		o.oom = true
		return false
	}
	for idx, n in qorder {
		if n > 0 {
			out_byte(o, ',')
		}
		q := req.questions[idx]
		out_key(o, q.key)
		out_byte(o, '{')
		switch q.kind {
		case .Noul:
			if q.yes != "" {
				out_raw(o, "\"criteria\":{\"false\":")
				write_blob(o, q.no, tmp)
				out_raw(o, ",\"true\":")
				write_blob(o, q.yes, tmp)
				out_byte(o, '}')
				if q.instructions != "" {
					out_byte(o, ',')
				}
			}
			if q.instructions != "" {
				out_raw(o, "\"instructions\":")
				write_blob(o, q.instructions, tmp)
			}
			out_raw(o, ",\"type\":\"noul\"")
		case .Choice:
			out_raw(o, "\"criteria\":{")
			ckeys, ckerr := make([]string, len(q.choices), tmp)
			if ckerr != nil {
				o.oom = true
				return false
			}
			for ch, i in q.choices {
				ckeys[i] = ch.key
			}
			corder, corder_ok := order_of(ckeys, tmp)
			if !corder_ok {
				o.oom = true
				return false
			}
			for cidx, cn in corder {
				if cn > 0 {
					out_byte(o, ',')
				}
				out_key(o, q.choices[cidx].key)
				write_blob(o, q.choices[cidx].json, tmp)
			}
			out_byte(o, '}')
			if q.instructions != "" {
				out_raw(o, ",\"instructions\":")
				write_blob(o, q.instructions, tmp)
			}
			out_raw(o, ",\"type\":\"choice\"")
		case .Score:
			out_raw(o, "\"criteria\":[")
			for text, sn in q.scores {
				if sn > 0 {
					out_byte(o, ',')
				}
				write_blob(o, text, tmp)
			}
			out_byte(o, ']')
			if q.instructions != "" {
				out_raw(o, ",\"instructions\":")
				write_blob(o, q.instructions, tmp)
			}
			out_raw(o, ",\"type\":\"score\"")
		case .Box:
			out_raw(o, "\"instructions\":")
			write_blob(o, q.instructions, tmp)
			out_raw(o, ",\"type\":\"box\"")
		}
		out_byte(o, '}')
	}
	out_byte(o, '}')
	if req.session_id != "" {
		out_raw(o, ",\"session_id\":")
		out_str(o, req.session_id)
	}
	out_raw(o, ",\"state\":")
	write_blob(o, req.state, tmp)
	if req.trace != "" {
		out_raw(o, ",\"trace\":")
		write_blob(o, req.trace, tmp)
	}
	if req.user != "" {
		out_raw(o, ",\"user\":")
		out_str(o, req.user)
	}
	out_byte(o, '}')
	return out_ok(o)
}

