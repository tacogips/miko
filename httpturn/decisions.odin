package httpturn

// OpenRouter POST /alpha/decisions. The same single-send settlement as a turn:
// one 200 response, one complete bounded JSON result, one valid decode.

import "core:math"
import "core:mem"
import "../agent"
import "../wire"

@(private)
Dec :: struct {
	req:       ^Decisions_Request,
	dec:       Decision,
	violation: Answer_Violation,
	refused:   bool,
}

@(private = "file")
has_prefix :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}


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

@(private)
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

// Decodes one answer into an owned Answer. violation is set on a bad value.
@(private)
decode_answer :: proc(
	d: ^Dec,
	q: Question,
	key: string,
	v: wire.Json,
	out: ^Answer,
	a: mem.Allocator,
	tmp: mem.Allocator,
	strict := false,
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
	k, kerr := agent.dup_string(key, a)
	if !kerr {
		return false, true
	}
	out.key = k
	conf, has_conf, cok := number_at(v, "confidence")
	if !cok || (has_conf && !probability(conf)) {
		return bad(d)
	}
	out.confidence, out.has_confidence = conf, has_conf
	if kind == "refusal" && !strict {
		out.kind = .Refusal
		d.refused = true
		out.has_confidence = false
		return true, false
	}
	if strict && q.kind != .Noul && !has_conf {
		return bad(d)
	}
	// Optional probability map shared by choice and score answers.
	read_probs :: proc(v: wire.Json, out: ^Answer, a: mem.Allocator, n: int, by_index: bool, choices: []Criterion, strict: bool) -> (bool, bool) {
		pv, found := wire.json_get(v, "probabilities")
		if !found || pv.kind == .Null {
			return !strict, false
		}
		if pv.kind != .Object || len(pv.items) == 0 {
			return false, false
		}
		if strict && len(pv.items) != n {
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
			kc, key_ok := agent.dup_string(key, a)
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
		cc, cerr := agent.dup_string(choice, a)
		if !cerr {
			return false, true
		}
		out.choice = cc
		out.kind = .Choice
		pok, poom := read_probs(v, out, a, len(q.choices), false, q.choices, strict)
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
		pok, poom := read_probs(v, out, a, len(q.scores), true, nil, strict)
		if !pok {
			if poom {
				return false, true
			}
			return bad(d)
		}
		lv, lfound := wire.json_get(v, "legend")
		if strict && (!lfound || lv.kind != .Object || len(lv.items) != len(q.scores)) {
			return bad(d)
		}
		if lfound && lv.kind != .Null {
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
				dest := i
				if strict {
					// Strict scores have at most ten criteria, so each
					// canonical index is a single digit.
					dest = int(lv.keys[i][0] - '0')
					expected, parse_error := wire.json_parse(q.scores[dest], tmp)
					if parse_error == .Memory {
						return false, true
					}
					if parse_error != .None || !same_json(expected, item) {
						return bad(d)
					}
				}
				kc, lok := agent.dup_string(lv.keys[i], a)
				if !lok {
					return false, true
				}
				legend[dest].key = kc
				text := Out{}
				out_init(&text, tmp, DECISION_RESPONSE_LIMIT)
				out_json(&text, item)
				if !out_ok(&text) {
					return false, true
				}
				jc, jok := agent.dup_string(string(out_bytes(&text)), a)
				if !jok {
					return false, true
				}
				legend[dest].json = jc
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
	usage_value, usage_error := router_usage(usage)
	if usage_error != .None {
		return fail_decoded(r, d, usage_error)
	}
	d.dec.usage = usage_value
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
	for qi, n in order {
		q := d.req.questions[qi]
		av, found := wire.json_get(answers, q.key)
		if !found {
			return fail_decoded(r, d, .Keys)
		}
		ok, oom := decode_answer(d, q, q.key, av, &list[n], a, tmp)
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
	free_answers(d.answers, a)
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

@(private)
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
	post_body_init(&body, tmp, limits)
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
	target, target_ok := post_target(o.grant.base, DECISION_PATH, tmp)
	if !target_ok {
		return {}, Decisions_Error{kind = .OutOfMemory}
	}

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
			target = target,
			media_type = JSON_MEDIA_TYPE,
			body = out_bytes(&body),
		},
	)
	if r.s.phase != .Success {
		free_decision(&state.dec, a)
		return {}, post_fail(&r, state.violation)
	}
	d = state.dec
	if state.refused {
		return d, Decisions_Error{kind = .Refused, fault = .None}
	}
	return d, {}
}

@(private)
router_usage :: proc(usage: wire.Json) -> (Decision_Usage, Answer_Violation) {
	out: Decision_Usage
	tokens_in, in_present, iok := wire.json_count(usage, "input_tokens")
	tokens_out, out_present, ook := wire.json_count(usage, "output_tokens")
	if !iok || !ook || !in_present || !out_present {
		return {}, .Decode
	}
	out.input_tokens, out.output_tokens = tokens_in, tokens_out
	if cv, found := wire.json_get(usage, "cost"); found && cv.kind != .Null {
		f, fok := wire.json_float(cv)
		if !fok {
			return {}, .Decode
		}
		if f < 0 {
			return {}, .Metadata
		}
		out.cost, out.has_cost = f, true
	}
	if bv, found := wire.json_get(usage, "is_byok"); found && bv.kind != .Null {
		if bv.kind != .Bool {
			return {}, .Decode
		}
		out.is_byok = .False
		if bv.boolean {
			out.is_byok = .True
		}
	}
	return out, .None
}

@(private)
free_answers :: proc(answers: []Answer, a: mem.Allocator) {
	for ans in answers {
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
	if answers != nil {
		delete(answers, a)
	}
}
