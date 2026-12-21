package httpturn

// OpenRouter POST /alpha/decisions. The same single-send settlement as a turn:
// one 200 response, one complete bounded JSON result, one valid decode.

import "core:math"
import "core:mem"
import "core:unicode/utf8"
import "../agent"
import "../wire"

@(private = "file")
Dec :: struct {
	req:       ^Decisions_Request,
	dec:       Decision,
	violation: Answer_Violation,
	refused:   bool,
	// Parsed question criteria used while validating answers.
}

model_family :: proc(model: string) -> Model_Family {
	if has_prefix(model, "perplexity/") || has_prefix(model, "~perplexity/") {
		return .Perplexity
	}
	if has_prefix(model, "typesafe/jev-") {
		return .TypeSafeJev
	}
	return .Other
}

@(private = "file")
has_prefix :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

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

@(private = "file")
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
@(private = "file")
order_of :: proc(keys: []string, a: mem.Allocator) -> ([]int, bool) {
	order, err := make([]int, len(keys), a)
	if err != nil {
		return nil, false
	}
	for i in 0 ..< len(order) {
		j := i
		for j > 0 && keys[order[j - 1]] > keys[i] {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = i
	}
	return order, true
}

@(private = "file")
has_duplicate :: proc(keys: []string, order: []int) -> bool {
	for i in 1 ..< len(order) {
		if keys[order[i]] == keys[order[i - 1]] {
			return true
		}
	}
	return false
}

@(private = "file")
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
@(private = "file")
validate_decisions :: proc(c: ^Checker, req: Decisions_Request) -> bool {
	c.family = model_family(req.model)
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
	if !utf8.valid_string(req.model) || !utf8.valid_string(req.session_id) || !utf8.valid_string(req.user) {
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
			if c.family != .TypeSafeJev {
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
		if len(a.key) == 0 || !refs[i] || !fmt_ok || !base64_valid(a.data_base64) {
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
@(private = "file")
write_request :: proc(o: ^Out, req: Decisions_Request, tmp: mem.Allocator) -> bool {
	out_byte(o, '{')
	if len(req.assets) > 0 {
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

// --- response ----------------------------------------------------------------------

@(private = "file")
date_suffix :: proc(s: string) -> bool {
	digits :: proc(p: string) -> bool {
		for i in 0 ..< len(p) {
			if p[i] < '0' || p[i] > '9' {
				return false
			}
		}
		return true
	}
	switch len(s) {
	case 8:
		return digits(s)
	case 10:
		return s[4] == '-' && s[7] == '-' && digits(s[:4]) && digits(s[5:7]) && digits(s[8:])
	}
	return false
}

// The exact model, or a pinned dated alias, or a latest alias resolved to a version.
model_matches :: proc(requested, actual: string) -> bool {
	if requested == actual {
		return true
	}
	canonical := requested
	if len(canonical) > 5 && canonical[len(canonical) - 5:] == ":free" {
		canonical = canonical[:len(canonical) - 5]
	}
	if has_prefix(actual, canonical) && len(actual) > len(canonical) + 1 && actual[len(canonical)] == '-' {
		if date_suffix(actual[len(canonical) + 1:]) {
			return true
		}
	}
	if len(canonical) > 1 && canonical[0] == '~' && len(canonical) > 8 && canonical[len(canonical) - 7:] == "-latest" {
		prefix := canonical[1:len(canonical) - 7]
		if has_prefix(actual, prefix) && len(actual) > len(prefix) + 2 && actual[len(prefix):len(prefix) + 2] == "-v" {
			version := actual[len(prefix) + 2:]
			ver := version
			date := ""
			has_date := false
			for i in 0 ..< len(version) {
				if version[i] == '-' {
					ver = version[:i]
					date = version[i + 1:]
					has_date = true
					break
				}
			}
			if len(ver) == 0 {
				return false
			}
			for i in 0 ..< len(ver) {
				if !((ver[i] >= '0' && ver[i] <= '9') || ver[i] == '.') {
					return false
				}
			}
			return !has_date || date_suffix(date)
		}
	}
	return false
}

@(private = "file")
probability :: proc(v: f64) -> bool {
	return v == v && v >= 0 && v <= 1
}

@(private = "file")
number_at :: proc(v: wire.Json, key: string) -> (f: f64, present: bool, ok: bool) {
	item, found := wire.json_get(v, key)
	if !found || item.kind == .Null {
		return 0, false, true
	}
	f, ok = wire.json_float(item)
	return f, true, ok
}

@(private = "file")
canonical_index :: proc(k: string, n: int) -> bool {
	if len(k) == 0 || len(k) > 9 || (len(k) > 1 && k[0] == '0') {
		return false
	}
	v := 0
	for i in 0 ..< len(k) {
		if k[i] < '0' || k[i] > '9' {
			return false
		}
		v = v * 10 + int(k[i] - '0')
	}
	return v < n
}

@(private = "file")
dup :: proc(d: ^Dec, s: string, a: mem.Allocator) -> (string, bool) {
	out, ok := agent.dup_string(s, a)
	return out, ok
}

// Decodes one answer into an owned Answer. violation is set on a bad value.
@(private = "file")
decode_answer :: proc(
	d: ^Dec,
	c: ^Checker,
	q: Question,
	key: string,
	v: wire.Json,
	out: ^Answer,
	a: mem.Allocator,
	tmp: mem.Allocator,
) -> (
	ok: bool,
	oom: bool,
) {
	bad :: proc(d: ^Dec) -> (bool, bool) {
		d.violation = .InvalidAnswer
		return false, false
	}
	if v.kind != .Object {
		return bad(d)
	}
	kind, _, kok := wire.json_string(v, "type")
	if !kok {
		return bad(d)
	}
	k, kerr := dup(d, key, a)
	if !kerr {
		return false, true
	}
	out.key = k
	conf, has_conf, cok := number_at(v, "confidence")
	if !cok || (has_conf && !probability(conf)) {
		return bad(d)
	}
	out.confidence, out.has_confidence = conf, has_conf
	if kind == "refusal" {
		out.kind = .Refusal
		d.refused = true
		out.has_confidence = false
		return true, false
	}
	// Optional probability map shared by choice and score answers.
	read_probs :: proc(d: ^Dec, v: wire.Json, out: ^Answer, a: mem.Allocator, n: int, by_index: bool, choices: []Criterion) -> (bool, bool) {
		pv, found := wire.json_get(v, "probabilities")
		if !found || pv.kind == .Null {
			return true, false
		}
		if pv.kind != .Object || len(pv.items) == 0 {
			return false, false
		}
		sum := 0.0
		probs, perr := make([]Probability, len(pv.items), a)
		if perr != nil {
			return false, true
		}
		out.probabilities = probs
		out.has_probabilities = true
		for item, i in pv.items {
			f, fok := wire.json_float(item)
			if !fok || !probability(f) {
				return false, false
			}
			key := pv.keys[i]
			member := false
			if by_index {
				member = canonical_index(key, n)
			} else {
				for ch in choices {
					if ch.key == key {
						member = true
						break
					}
				}
			}
			if !member {
				return false, false
			}
			kc, key_ok := dup(d, key, a)
			if !key_ok {
				return false, true
			}
			probs[i] = Probability{key = kc, value = f}
			sum += f
		}
		if math.abs(sum - 1.0) > f64(len(pv.items)) * 0.005 + 0.000001 {
			return false, false
		}
		return true, false
	}
	switch {
	case kind == "noul" && q.kind == .Noul:
		f, present, fok := number_at(v, "noul")
		if !fok || !present || !probability(f) {
			return bad(d)
		}
		out.kind, out.value = .Noul, f
	case kind == "choice" && q.kind == .Choice:
		choice, present, sok := wire.json_string(v, "choice")
		if !sok || !present {
			return bad(d)
		}
		found := false
		for ch in q.choices {
			if ch.key == choice {
				found = true
				break
			}
		}
		if !found {
			return bad(d)
		}
		cc, cerr := dup(d, choice, a)
		if !cerr {
			return false, true
		}
		out.choice = cc
		out.kind = .Choice
		pok, poom := read_probs(d, v, out, a, 0, false, q.choices)
		if !pok {
			if poom {
				return false, true
			}
			return bad(d)
		}
	case kind == "score" && q.kind == .Score:
		f, present, fok := number_at(v, "score")
		if !fok || !present || f < 0 || f > f64(len(q.scores) - 1) || len(q.scores) == 0 {
			return bad(d)
		}
		out.kind, out.value = .Score, f
		pok, poom := read_probs(d, v, out, a, len(q.scores), true, nil)
		if !pok {
			if poom {
				return false, true
			}
			return bad(d)
		}
		if lv, lfound := wire.json_get(v, "legend"); lfound && lv.kind != .Null {
			if lv.kind != .Object {
				return bad(d)
			}
			legend, lerr := make([]Criterion, len(lv.items), a)
			if lerr != nil {
				return false, true
			}
			out.legend = legend
			out.has_legend = true
			for item, i in lv.items {
				if !canonical_index(lv.keys[i], len(q.scores)) {
					return bad(d)
				}
				kc, lok := dup(d, lv.keys[i], a)
				if !lok {
					return false, true
				}
				legend[i].key = kc
				text := Out{}
				out_init(&text, tmp, DECISION_RESPONSE_LIMIT)
				out_json(&text, item)
				if !out_ok(&text) {
					return false, true
				}
				jc, jok := dup(d, string(out_bytes(&text)), a)
				if !jok {
					return false, true
				}
				legend[i].json = jc
			}
		}
	case kind == "box" && q.kind == .Box:
		bv, bfound := wire.json_get(v, "box")
		if !bfound || bv.kind != .Object {
			return bad(d)
		}
		sides: [4]f64
		names := [4]string{"top", "bottom", "left", "right"}
		for name, i in names {
			f, present, fok := number_at(bv, name)
			if !fok || !present || !probability(f) {
				return bad(d)
			}
			sides[i] = f
		}
		if !(sides[0] < sides[1]) || !(sides[2] < sides[3]) {
			return bad(d)
		}
		out.kind = .Box
		out.top, out.bottom, out.left, out.right = sides[0], sides[1], sides[2], sides[3]
	case:
		return bad(d)
	}
	return true, false
}

@(private = "file")
fail_decoded :: proc(r: ^Run, d: ^Dec, violation: Answer_Violation) -> bool {
	d.violation = violation
	return fail_frame(r)
}

// Parses and validates the buffered response. Runs at clean EOF.
@(private = "file")
decisions_finalize :: proc(r: ^Run) -> bool {
	d := (^Dec)(r.user)
	a := r.a
	if r.s.status != 200 {
		return fail_decoded(r, d, .Decode)
	}
	wire.wipe_arena_reset(&r.frames)
	tmp := r.frame_alloc
	root, fail := wire.json_parse(string(r.body[:]), tmp)
	if fail != .None {
		if fail == .Memory {
			return fail_memory(r)
		}
		return fail_decoded(r, d, .Decode)
	}
	if root.kind != .Object {
		return fail_decoded(r, d, .Decode)
	}
	model, has_model, mok := wire.json_string(root, "model")
	if !mok || !has_model {
		return fail_decoded(r, d, .Decode)
	}
	if !model_matches(d.req.model, model) {
		return fail_decoded(r, d, .Model)
	}
	answers, aok := wire.json_get(root, "answers")
	usage, uok := wire.json_get(root, "usage")
	if !aok || answers.kind != .Object || !uok || usage.kind != .Object {
		return fail_decoded(r, d, .Decode)
	}
	if len(answers.items) != len(d.req.questions) {
		return fail_decoded(r, d, .Keys)
	}
	tokens_in, in_present, iok := wire.json_count(usage, "input_tokens")
	tokens_out, out_present, ook := wire.json_count(usage, "output_tokens")
	if !iok || !ook || !in_present || !out_present {
		return fail_decoded(r, d, .Decode)
	}
	d.dec.usage.input_tokens, d.dec.usage.output_tokens = tokens_in, tokens_out
	if cv, found := wire.json_get(usage, "cost"); found && cv.kind != .Null {
		f, fok := wire.json_float(cv)
		if !fok {
			return fail_decoded(r, d, .Decode)
		}
		if f < 0 {
			return fail_decoded(r, d, .Metadata)
		}
		d.dec.usage.cost, d.dec.usage.has_cost = f, true
	}
	if bv, found := wire.json_get(usage, "is_byok"); found && bv.kind != .Null {
		if bv.kind != .Bool {
			return fail_decoded(r, d, .Decode)
		}
		d.dec.usage.is_byok = .False
		if bv.boolean {
			d.dec.usage.is_byok = .True
		}
	}
	id, has_id, idok := wire.json_string(root, "id")
	prov, has_prov, pok := wire.json_string(root, "provider")
	if !idok || !pok {
		return fail_decoded(r, d, .Decode)
	}
	ok1, ok2, ok3: bool
	d.dec.id, ok1 = agent.dup_string(id, a)
	d.dec.has_id = has_id
	d.dec.model, ok2 = agent.dup_string(model, a)
	d.dec.provider, ok3 = agent.dup_string(prov, a)
	d.dec.has_provider = has_prov
	if !(ok1 && ok2 && ok3) {
		return fail_memory(r)
	}
	// Answers in request key order, exact key set.
	qkeys, kerr := make([]string, len(d.req.questions), tmp)
	if kerr != nil {
		return fail_memory(r)
	}
	for q, i in d.req.questions {
		qkeys[i] = q.key
	}
	order, ook2 := order_of(qkeys, tmp)
	if !ook2 {
		return fail_memory(r)
	}
	list, lerr := make([]Answer, len(order), a)
	if lerr != nil {
		return fail_memory(r)
	}
	d.dec.answers = list
	c := Checker{tmp = tmp}
	for qi, n in order {
		q := d.req.questions[qi]
		av, found := wire.json_get(answers, q.key)
		if !found {
			return fail_decoded(r, d, .Keys)
		}
		ok, oom := decode_answer(d, &c, q, q.key, av, &list[n], a, tmp)
		if oom {
			return fail_memory(r)
		}
		if !ok {
			return fail_decoded(r, d, .InvalidAnswer)
		}
	}
	// Annotations are URL citations with absolute URLs.
	if av, found := wire.json_get(root, "annotations"); found && av.kind != .Null {
		if av.kind != .Array {
			return fail_decoded(r, d, .Decode)
		}
		cites, cerr := make([]Citation, len(av.items), a)
		if cerr != nil {
			return fail_memory(r)
		}
		d.dec.annotations = cites
		for item, i in av.items {
			t, _, tok := wire.json_string(item, "type")
			cv, cfound := wire.json_get(item, "url_citation")
			if item.kind != .Object || !tok || t != "url_citation" || !cfound || cv.kind != .Object {
				return fail_decoded(r, d, .Metadata)
			}
			url, has_url, uok2 := wire.json_string(cv, "url")
			title, has_title, tok2 := wire.json_string(cv, "title")
			text, has_text, xok := wire.json_string(cv, "content")
			if !uok2 || !has_url || !tok2 || !xok || !url_valid(url) {
				return fail_decoded(r, d, .Metadata)
			}
			u1, k1 := agent.dup_string(url, a)
			t1, k2 := agent.dup_string(title, a)
			x1, k3 := agent.dup_string(text, a)
			cites[i] = Citation{url = u1, title = t1, content = x1, has_title = has_title, has_content = has_text}
			if !(k1 && k2 && k3) {
				return fail_memory(r)
			}
		}
	}
	if step(r, .Terminal, true).stop {
		return false
	}
	r.stop_reason = "end_turn"
	return true
}

// An absolute URL: a scheme, "://" and a nonblank remainder without controls.
@(private = "file")
url_valid :: proc(s: string) -> bool {
	i := 0
	for i < len(s) && s[i] != ':' {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (i > 0 && ((c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'))
		if !ok {
			return false
		}
		i += 1
	}
	if i == 0 || i + 3 >= len(s) || s[i + 1] != '/' || s[i + 2] != '/' {
		return false
	}
	for j in 0 ..< len(s) {
		if s[j] <= 0x20 || s[j] == 0x7f {
			return false
		}
	}
	return true
}

free_decision :: proc(d: ^Decision, a: mem.Allocator) {
	agent.free_string(d.id, a)
	agent.free_string(d.model, a)
	agent.free_string(d.provider, a)
	for ans in d.answers {
		agent.free_string(ans.key, a)
		agent.free_string(ans.choice, a)
		for p in ans.probabilities {
			agent.free_string(p.key, a)
		}
		if ans.probabilities != nil {
			delete(ans.probabilities, a)
		}
		for l in ans.legend {
			agent.free_string(l.key, a)
			agent.free_string(l.json, a)
		}
		if ans.legend != nil {
			delete(ans.legend, a)
		}
	}
	if d.answers != nil {
		delete(d.answers, a)
	}
	for c in d.annotations {
		agent.free_string(c.url, a)
		agent.free_string(c.title, a)
		agent.free_string(c.content, a)
	}
	if d.annotations != nil {
		delete(d.annotations, a)
	}
	d^ = {}
}

@(private = "file")
request_failure :: proc(v: Request_Violation) -> Decisions_Error {
	return Decisions_Error{kind = .InvalidRequest, request = v}
}

// Sends one decisions request. On Refused the decision is valid and owned by the
// caller. On any other error the decision is empty. Release with free_decision.
decide :: proc(o: ^Options, req: Decisions_Request, cancel: agent.Cancel, a: mem.Allocator) -> (d: Decision, err: Decisions_Error) {
	if o == nil || o.operation != .Decisions || o.vendor != .OpenRouter || !grant_valid(o.grant, .OpenRouter, .Decisions) {
		return {}, request_failure(.InvalidConfig)
	}
	if o.transport.send == nil || o.clock.now_ms == nil || o.deadline_ms == 0 || o.web_search {
		return {}, request_failure(.InvalidConfig)
	}
	limits := resolve_limits(o.limits)
	var_tmp: wire.Wipe_Arena
	wire.wipe_arena_init(&var_tmp, a)
	defer wire.wipe_arena_destroy(&var_tmp)
	tmp := wire.wipe_arena_allocator(&var_tmp)

	c := Checker{tmp = tmp}
	if !validate_decisions(&c, req) {
		if c.oom {
			return {}, Decisions_Error{kind = .OutOfMemory}
		}
		return {}, request_failure(c.viol)
	}
	body: Out
	out_init(&body, tmp, min(u64(DECISION_REQUEST_LIMIT), limits.request_bytes))
	provider_ok := true
	provider_oom := false
	provider_bad := false
	if req.provider != "" {
		check: Out
		out_init(&check, tmp, DECISION_PROVIDER_LIMIT)
		provider_ok = out_json_text(&check, req.provider, tmp)
		provider_oom = check.oom
		provider_bad = check.bad
	}
	if !provider_ok || !write_request(&body, req, tmp) {
		if provider_oom || body.oom {
			return {}, Decisions_Error{kind = .OutOfMemory}
		}
		if provider_bad || body.bad {
			return {}, request_failure(.InvalidConfig)
		}
		return {}, request_failure(.TooLarge)
	}
	target_len := len(o.grant.base) + len(DECISION_PATH)
	target, terr := make([]u8, target_len, tmp)
	if terr != nil {
		return {}, Decisions_Error{kind = .OutOfMemory}
	}
	copy(target, o.grant.base)
	copy(target[len(o.grant.base):], DECISION_PATH)

	// Parameters are immutable and unaddressable, so the borrowed request is
	// copied into a named local that outlives the synchronous run below.
	request := req
	state := Dec{req = &request}
	r: Run
	run_init(&r, o, .Buffered, limits, cancel, agent.Event_Sink{}, a)
	defer run_destroy(&r)
	r.body_cap = min(u64(DECISION_RESPONSE_LIMIT), limits.response_bytes)
	r.finalize = decisions_finalize
	r.user = &state
	run_send(
		&r,
		Request {
			vendor = .OpenRouter,
			provider = o.grant.provider,
			destination = o.grant.class,
			base = o.grant.base,
			target = string(target),
			media_type = JSON_MEDIA_TYPE,
			body = out_bytes(&body),
		},
	)
	if r.s.phase != .Success {
		free_decision(&state.dec, a)
		e := Decisions_Error {
			fault           = r.s.fault,
			status          = r.s.status,
			unknown_outcome = r.s.unknown,
		}
		switch {
		case r.oom:
			e.kind = .OutOfMemory
		case r.s.fault == .Status:
			e.kind = .Status
		case r.s.fault == .Cancelled || r.s.fault == .Sink:
			e.kind = .Cancelled
		case state.violation != .None:
			e.kind = .Protocol
			e.answer = state.violation
		case r.s.fault == .Protocol || r.s.fault == .Late || r.s.fault == .Duplicate || r.s.fault == .Missing:
			e.kind = .Protocol
			e.answer = .Decode
		case:
			e.kind = .Transport
		}
		return {}, e
	}
	d = state.dec
	if state.refused {
		return d, Decisions_Error{kind = .Refused, fault = .None}
	}
	return d, {}
}
