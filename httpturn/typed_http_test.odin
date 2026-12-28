package httpturn

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "../agent"

SYSTEM_BODY :: `{"assets":{"pic":{"data_base64":"AQID","format":"png","type":"image"}},"model":"jev-latest","questions":{"b":{"instructions":"Find","type":"box"},"c":{"criteria":{"a":"A","b":null},"instructions":"Pick","type":"choice"},"n":{"criteria":{"false":"No","true":"Yes"},"instructions":"OK?","type":"noul"},"s":{"criteria":["low","high"],"instructions":"Rate","type":"score"}},"state":{"photo":"pic","text":"fixture"}}`
SYSTEM_REPLY :: `{"model":"jev-test","answers":{"c":{"type":"choice","choice":"a","confidence":0.6,"probabilities":{"a":0.7,"b":0.3}},"s":{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","1":"high"},"probabilities":{"0":0.6,"1":0.4}},"n":{"type":"noul","noul":0.8},"b":{"type":"box","box":{"top":0.1,"bottom":0.8,"left":0.2,"right":0.9},"confidence":0.9}},"usage":{"input_tokens":10,"output_tokens":5}}`
SYSTEM_TEXT_BODY :: `{"assets":{},"model":"m","questions":{"ok":{"instructions":"Ready?","type":"noul"}},"state":"ready"}`
SYSTEM_TEXT_REPLY :: `{"model":"resolved","answers":{"ok":{"type":"noul","noul":0.8}}}`
EXTRACTION_BODY :: `{"model":"other/model","state":"a東京😀!abcdef","fields":{"items":{"type":"list","items":"text","instructions":{"a":[{"b":3,"y":2}],"z":1}},"place":{"type":"text"}}}`
EXTRACTION_REPLY :: `{"id":"r","model":"other/model","answers":{"place":{"type":"text","value":"東京","span":[1,3]},"items":{"type":"list","value":["😀","x"],"spans":[[3,4],null]}},"usage":{"input_tokens":10,"output_tokens":0,"cost":0,"is_byok":false}}`
EXTRACTION_REFUSAL :: `{"model":"other/model","answers":{"place":{"type":"refusal"},"items":{"type":"list","values":["😀","x"],"spans":[[3,4],null]}},"usage":{"input_tokens":10,"output_tokens":0}}`

Typed_Fixture :: struct {
	questions: [4]Question,
	choices: [2]Criterion,
	scores: [2]string,
	assets: [1]Asset,
	text_question: [1]Question,
	fields: [2]Extraction_Field,
}

typed_fixture :: proc(f: ^Typed_Fixture) {
	f.choices = {{key = "b", json = "null"}, {key = "a", json = `"A"`}}
	f.scores = {`"low"`, `"high"`}
	f.questions = {
		{key = "s", kind = .Score, instructions = `"Rate"`, scores = f.scores[:]},
		{key = "n", kind = .Noul, instructions = `"OK?"`, no = `"No"`, yes = `"Yes"`},
		{key = "c", kind = .Choice, instructions = `"Pick"`, choices = f.choices[:]},
		{key = "b", kind = .Box, instructions = `"Find"`},
	}
	f.assets = {{key = "pic", format = "png", data_base64 = "AQID"}}
	f.text_question = {{key = "ok", kind = .Noul, instructions = `"Ready?"`}}
	f.fields = {
		{key = "place", kind = .Text},
		{key = "items", kind = .List, items = .Text, instructions = `{"z":1,"a":[{"y":2,"b":3}]}`},
	}
}

system_fixture :: proc(f: ^Typed_Fixture) -> System_One_Request {
	return {"jev-latest", `{"text":"fixture","photo":"pic"}`, f.questions[:], f.assets[:]}
}

system_text_fixture :: proc(f: ^Typed_Fixture) -> System_One_Request {
	return {"m", `"ready"`, f.text_question[:], nil}
}

extraction_fixture :: proc(f: ^Typed_Fixture) -> Extraction_Request {
	return {"other/model", "a東京😀!abcdef", .Other, f.fields[:]}
}

Typed_Host :: struct {
	t: ^testing.T,
	reply: string,
	expected_body, expected_target, expected_provider: string,
	expected_request_len: int,
	check_image, expected_image: bool,
	expected_operation: Typed_Operation,
	padding: int,
	split: int,
	bytewise: bool,
	sends, delivery: int,
	status: u16,
	end: Termination,
	wrote: bool,
	headless, duplicate_head, bytes_first, omit_body: bool,
	stop: Stop,
	stop_at: int, // 1 before head, 2 within body, 3 before EOF, 4 after decode
	current_stop: Stop,
	polls: int,
	stop_poll: int,
	probe_stop: bool,
}

typed_clock :: proc(ctx: rawptr) -> u64 {
	h := (^Typed_Host)(ctx)
	return 10 if h.current_stop == .Expired else 1
}

typed_revoked :: proc(ctx: rawptr) -> bool {
	return (^Typed_Host)(ctx).current_stop == .Revoked
}

typed_cancelled :: proc(ctx: rawptr) -> bool {
	h := (^Typed_Host)(ctx)
	h.polls += 1
	if h.stop_poll > 0 && h.polls == h.stop_poll {
		h.current_stop = h.stop
	}
	return h.current_stop == .Cancelled
}

typed_options :: proc(h: ^Typed_Host, operation: Typed_Operation) -> Typed_Options {
	provider, base := "openrouter", "https://openrouter.ai/api"
	if operation == .SystemOne {
		provider, base = "systemone", "https://api.typesafe.ai/v1"
	}
	return {
		grant = {operation, provider, base, .Public, h, typed_revoked},
		transport = {h, typed_fake_send},
		clock = {h, typed_clock},
		deadline_ms = 10,
	}
}

typed_chunk :: proc(h: ^Typed_Host, receiver: Receiver, input: string) -> bool {
	// The same volatile chunk storage is reused and overwritten at return.
	chunk: [1024]u8
	text := input
	for len(text) != 0 {
		n := min(len(text), len(chunk))
		if h.bytewise {
			n = 1
		}
		copy(chunk[:n], text[:n])
		h.delivery += 1
		ok := receiver.bytes(receiver.ctx, chunk[:n])
		for &b in chunk[:n] {
			b = 0xff
		}
		if !ok {
			return false
		}
		text = text[n:]
	}
	return true
}

typed_fake_send :: proc(ctx: rawptr, req: Typed_Request, control: Control, receiver: Receiver) -> Send_Result {
	h := (^Typed_Host)(ctx)
	h.sends += 1
	testing.expect_value(h.t, req.media_type, "application/json")
	testing.expect_value(h.t, control.deadline_ms, u64(10))
	if h.expected_operation != .None {
		testing.expect_value(h.t, req.operation, h.expected_operation)
	}
	if h.expected_provider != "" {
		testing.expect_value(h.t, req.provider, h.expected_provider)
	}
	if h.expected_target != "" {
		testing.expect_value(h.t, req.target, h.expected_target)
	}
	if h.expected_body != "" {
		testing.expect_value(h.t, string(req.body), h.expected_body)
	}
	if h.expected_request_len > 0 {
		testing.expect_value(h.t, len(req.body), h.expected_request_len)
	}
	if h.check_image {
		testing.expect_value(h.t, req.image_header, h.expected_image)
	}
	finish := Send_Result{end = h.end, possible_write = h.wrote}
	if h.stop_at == 1 {
		h.current_stop = h.stop
		if h.probe_stop {
			testing.expect_value(h.t, control.stop(control.ctx), h.stop)
			return finish
		}
	}
	if h.bytes_first {
		b := [1]u8{'{'}
		receiver.bytes(receiver.ctx, b[:])
		return finish
	}
	if !h.headless && !receiver.head(receiver.ctx, h.status) {
		return finish
	}
	if h.duplicate_head && !receiver.head(receiver.ctx, 500) {
		return finish
	}
	if !h.omit_body {
		if !typed_chunk(h, receiver, h.reply[:h.split]) {
			return finish
		}
		if h.stop_at == 2 {
			h.current_stop = h.stop
		}
		if !typed_chunk(h, receiver, h.reply[h.split:]) {
			return finish
		}
		padding: [4096]u8
		if h.padding > 0 {
			for &b in padding {
				b = ' '
			}
		}
		for left := h.padding; left > 0; left -= len(padding) {
			if !receiver.bytes(receiver.ctx, padding[:min(left, len(padding))]) {
				return finish
			}
		}
	}
	if h.stop_at == 3 {
		h.current_stop = h.stop
	}
	if h.stop_at == 4 {
		h.stop_poll = h.polls + 2 // EOF probe, then the post-decode probe
	}
	return finish
}

@(test)
typed_system_one_wire :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	for split in 0 ..= len(SYSTEM_REPLY) {
		h := Typed_Host{
			t = t, reply = SYSTEM_REPLY, split = split, status = 200,
			expected_target = "https://api.typesafe.ai/v1/systemone", expected_body = SYSTEM_BODY,
			expected_provider = "systemone",
			check_image = true, expected_image = true, expected_operation = .SystemOne,
		}
		o := typed_options(&h, .SystemOne)
		a := context.allocator
		r, err := system_one(&o, system_fixture(&f), {}, a)
		defer free_system_one(&r, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		testing.expect_value(t, h.sends, 1)
		testing.expect_value(t, r.model, "jev-test")
		testing.expect(t, r.has_usage && r.input_tokens == 10 && r.output_tokens == 5)
		if !testing.expect_value(t, len(r.answers), 4) {
			continue
		}
		testing.expect(t, r.answers[0].key == "s" && r.answers[0].kind == .Score)
		testing.expect(t, r.answers[0].value == 0.4 && r.answers[0].confidence == 0.2 && r.answers[0].has_confidence)
		testing.expect(t, r.answers[0].has_legend && r.answers[0].has_probabilities)
		testing.expect_value(t, r.answers[0].legend[0], Criterion{"0", `"low"`})
		testing.expect_value(t, r.answers[0].legend[1], Criterion{"1", `"high"`})
		testing.expect_value(t, r.answers[0].probabilities[0], Probability{"0", 0.6})
		testing.expect_value(t, r.answers[0].probabilities[1], Probability{"1", 0.4})
		testing.expect(t, r.answers[1].key == "n" && r.answers[1].kind == .Noul && r.answers[1].value == 0.8)
		testing.expect(t, r.answers[2].key == "c" && r.answers[2].kind == .Choice)
		testing.expect(t, r.answers[2].choice == "a" && r.answers[2].confidence == 0.6 && r.answers[2].has_confidence)
		testing.expect_value(t, r.answers[2].probabilities[0], Probability{"a", 0.7})
		testing.expect_value(t, r.answers[2].probabilities[1], Probability{"b", 0.3})
		b := r.answers[3]
		testing.expect(t, b.key == "b" && b.kind == .Box && b.confidence == 0.9 && b.has_confidence)
		testing.expect(t, b.top == 0.1 && b.bottom == 0.8 && b.left == 0.2 && b.right == 0.9)
	}
}

@(test)
typed_extraction_wire :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	for split in 0 ..= len(EXTRACTION_REPLY) {
		h := Typed_Host{
			t = t, reply = EXTRACTION_REPLY, split = split, status = 200, bytewise = split == 0,
			expected_target = "https://openrouter.ai/api/alpha/extractions", expected_body = EXTRACTION_BODY,
			expected_provider = "openrouter",
			check_image = true, expected_operation = .Extractions,
		}
		o := typed_options(&h, .Extractions)
		a := context.allocator
		r, err := extract(&o, extraction_fixture(&f), {}, a)
		defer free_extraction(&r, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		testing.expect_value(t, h.sends, 1)
		testing.expect(t, r.has_id && r.id == "r" && r.model == "other/model")
		testing.expect(t, r.usage.input_tokens == 10 && r.usage.output_tokens == 0)
		testing.expect(t, r.usage.has_cost && r.usage.cost == 0 && r.usage.is_byok == .False)
		if !testing.expect_value(t, len(r.answers), 2) {
			continue
		}
		text, list := r.answers[0], r.answers[1]
		testing.expect(t, text.key == "place" && text.kind == .Text && text.has_value && text.has_span)
		testing.expect_value(t, text.value, "東京")
		testing.expect_value(t, text.span, Extraction_Span{1, 3})
		testing.expect(t, list.key == "items" && list.kind == .List && list.has_value)
		if testing.expect_value(t, len(list.items), 2) {
			testing.expect_value(t, list.items[0], Extraction_Item{"😀", true, {3, 4}})
			testing.expect_value(t, list.items[1], Extraction_Item{"x", false, {}})
		}
	}
}

typed_replace :: proc(text, old, new: string) -> string {
	result, _ := strings.replace_all(text, old, new, context.temp_allocator)
	return result
}

@(test)
typed_system_one_results :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	for suffix in ([?]string{"", `,"usage":null`, `,"usage":{"input_tokens":0,"output_tokens":0}`}) {
		reply := strings.concatenate({SYSTEM_TEXT_REPLY[:len(SYSTEM_TEXT_REPLY)-1], suffix, "}"}, context.temp_allocator)
		h := Typed_Host{t = t, reply = reply, status = 201, bytewise = true, expected_body = SYSTEM_TEXT_BODY, check_image = true}
		o := typed_options(&h, .SystemOne)
		r, err := system_one(&o, system_text_fixture(&f), {}, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		testing.expect_value(t, h.sends, 1)
		testing.expect_value(t, r.has_usage, strings.contains(suffix, "input_tokens"))
		testing.expect(t, r.input_tokens == 0 && r.output_tokens == 0)
		free_system_one(&r, a)
	}
	cases := [?]struct{old, new: string, want: Decisions_Error_Kind}{
		{`"jev-test"`, `" "`, .Protocol},
		{`"n":{`, `"x":{`, .Protocol},
		{`"answers":{`, `"answers":{"extra":{"type":"noul","noul":0.8},`, .Protocol},
		{`"type":"noul"`, `"type":"score"`, .Protocol},
		{`"type":"noul"`, `"type":"refusal"`, .Protocol},
		{`,"confidence":0.6`, "", .Protocol},
		{`"choice":"a"`, `"choice":"x"`, .Protocol},
		{`"a":0.7,"b":0.3`, `"a":1`, .Protocol},
		{`"a":0.7,"b":0.3`, `"a":0.7,"b":0.3,"c":0`, .Protocol},
		{`"a":0.7,"b":0.3`, `"a":0.7,"c":0.3`, .Protocol},
		{`"a":0.7,"b":0.3`, `"a":0.5,"b":0.49`, .None},
		{`"a":0.7,"b":0.3`, `"a":0.5,"b":0.48`, .Protocol},
		{`"a":0.7`, `"a":1e999`, .Protocol},
		{`"a":0.7`, `"a":1.01`, .Protocol},
		{`"score":0.4`, `"score":-0.1`, .Protocol},
		{`"score":0.4`, `"score":1.1`, .Protocol},
		{`"legend":{"0":"low","1":"high"},`, "", .Protocol},
		{`"1":"high"`, `"01":"high"`, .Protocol},
		{`"1":"high"`, `"1":"wrong"`, .Protocol},
		{`"1":"high"`, `"1":"high","\u0031":"high"`, .Protocol},
		{`"a":0.7`, `"a":0.7,"\u0061":0.7`, .Protocol},
		{`"top":0.1`, `"top":0.8`, .Protocol},
		{`"top":0.1`, `"top":0.9`, .Protocol},
		{`"right":0.9`, `"right":1.01`, .Protocol},
		{`"output_tokens":5`, `"output_tokens":18446744073709551616`, .Protocol},
		{`,"output_tokens":5`, "", .Protocol},
	}
	for c in cases {
		h := Typed_Host{t = t, status = 200, reply = typed_replace(SYSTEM_REPLY, c.old, c.new)}
		o := typed_options(&h, .SystemOne)
		r, err := system_one(&o, system_fixture(&f), {}, a)
		testing.expectf(t, err.kind == c.want, "%s -> %s: %v", c.old, c.new, err)
		testing.expect_value(t, h.sends, 1)
		if c.want != .None {
			testing.expect(t, r.model == "" && r.answers == nil)
		}
		free_system_one(&r, a)
	}
}

@(test)
typed_extraction_results :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	cases := [?]struct{old, new: string, want: Decisions_Error_Kind}{
		{`"id":"r",`, "", .None},
		{`"id":"r"`, `"id":false`, .Protocol},
		{`"model":"other/model"`, `"model":"other/model-2026-12-20"`, .None},
		{`"model":"other/model"`, `"model":"wrong"`, .Protocol},
		{`"place":{`, `"extra":{`, .Protocol},
		{`"answers":{`, `"answers":{"extra":{"type":"refusal"},`, .Protocol},
		{`"place":{"type":"text"`, `"place":{"type":"list"`, .Protocol},
		{`"output_tokens":0`, `"output_tokens":18446744073709551616`, .Protocol},
		{`"output_tokens":0`, `"output_tokens":1.5`, .Protocol},
		{`"output_tokens":0`, `"output_tokens":-1`, .Protocol},
		{`"is_byok":false`, `"is_byok":0`, .Protocol},
		{`"cost":0`, `"cost":-1`, .Protocol},
		{`"cost":0`, `"cost":1e999`, .Protocol},
		{`,"usage":{"input_tokens":10,"output_tokens":0,"cost":0,"is_byok":false}`, "", .Protocol},
		{`,"value":"東京"`, "", .Protocol},
		{`"value":"東京","span":[1,3]`, `"value":"","span":[0,0]`, .None},
		{`"value":"東京","span":[1,3]`, `"value":null,"span":null`, .None},
		{`"value":"東京","span":[1,3]`, `"value":null`, .None},
		{`"value":"東京"`, `"value":null`, .Protocol},
		{`[1,3]`, "null", .Protocol},
		{`[1,3]`, "[1,7]", .Protocol},
		{`[1,3]`, "[3,1]", .Protocol},
		{`[1,3]`, "[0,12]", .Protocol},
		{`[1,3]`, "[-1,1]", .Protocol},
		{`[1,3]`, "[1.5,3]", .Protocol},
		{`[1,3]`, "[1]", .Protocol},
		{`[1,3]`, "[1,3,4]", .Protocol},
		{`"東京"`, `"大阪"`, .Protocol},
		{`"東京"`, `"a"`, .Protocol},
		{`"😀"`, `"😁"`, .Protocol},
		{`[3,4]`, "[3,5]", .Protocol},
		{`"value":["😀","x"]`, `"values":["😀","x"]`, .None},
		{`"value":["😀","x"]`, `"values":["😀","x"],"value":null`, .Protocol},
		{`"value":["😀","x"]`, `"value":[3,"x"]`, .Protocol},
		{`,"spans":[[3,4],null]`, "", .Protocol},
		{`[[3,4],null]`, "[[3,4]]", .Protocol},
		{`"value":["😀","x"],"spans":[[3,4],null]`, `"value":[],"spans":[]`, .None},
		{`"value":["😀","x"],"spans":[[3,4],null]`, `"value":null,"spans":null`, .None},
		{`"value":["😀","x"]`, `"value":null`, .Protocol},
		{`"type":"text","value":"東京","span":[1,3]`, `"type":"refusal"`, .Refused},
	}
	for c in cases {
		h := Typed_Host{t = t, status = 200, reply = typed_replace(EXTRACTION_REPLY, c.old, c.new)}
		o := typed_options(&h, .Extractions)
		r, err := extract(&o, extraction_fixture(&f), {}, a)
		testing.expectf(t, err.kind == c.want, "%s -> %s: %v", c.old, c.new, err)
		testing.expect_value(t, h.sends, 1)
		if c.want == .Refused && testing.expect_value(t, len(r.answers), 2) {
			testing.expect(t, r.answers[0].kind == .Refusal && r.answers[1].has_value)
		}
		if c.want == .Protocol {
			testing.expect(t, r.model == "" && r.answers == nil)
		}
		free_extraction(&r, a)
	}
	h := Typed_Host{t = t, status = 200, reply = typed_replace(EXTRACTION_REFUSAL, `"😀"`, `"x"`)}
	o := typed_options(&h, .Extractions)
	r, err := extract(&o, extraction_fixture(&f), {}, a)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.Protocol)
	testing.expect(t, r.answers == nil)
	free_extraction(&r, a)
	h.reply = typed_replace(typed_replace(EXTRACTION_REPLY, `"東京"`, `"é"`), `[1,3]`, `[0,2]`)
	req := extraction_fixture(&f)
	req.state = "e\u0301x😀"
	r, err = extract(&o, req, {}, a)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.Protocol)
	free_extraction(&r, a)
	h.reply = typed_replace(EXTRACTION_REPLY, "other/model", "other/model-v1.2-20261210")
	req = extraction_fixture(&f)
	req.model = "~other/model-latest"
	r, err = extract(&o, req, {}, a)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
	free_extraction(&r, a)
}

@(test)
typed_system_one_requests :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	h := Typed_Host{t = t, status = 200, reply = SYSTEM_REPLY}
	o := typed_options(&h, .SystemOne)
	for state in ([?]string{
		`"a pic b"`, `true`, `[]`, `"　"`, `{"photo":"pic","x":{"type":"image_url","image_url":{"url":"https://remote.test"}}}`,
		`{"photo":"pic","x":{"type":"image_url","image_url":{"url":"missing"}}}`,
		`{"photo":"pic","x":{"type":"image_url","image_url":{"url":"pic","extra":1}}}`,
		`{"photo":"pic","\u0070hoto":"pic"}`,
	}) {
		req := system_fixture(&f)
		req.state = state
		r, err := system_one(&o, req, {}, a)
		testing.expectf(t, err.kind == .InvalidRequest, "%s: %v", state, err)
		free_system_one(&r, a)
	}
	for data in ([?]string{"", "AQ=", "AB==", "AAB=", "____"}) {
		f.assets[0].data_base64 = data
		r, err := system_one(&o, system_fixture(&f), {}, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.InvalidRequest)
		free_system_one(&r, a)
	}
	typed_fixture(&f)
	for kind in 0 ..< 9 {
		typed_fixture(&f)
		req := system_fixture(&f)
		dup_assets := [2]Asset{f.assets[0], f.assets[0]}
		switch kind {
		case 0: f.questions[0].key = " "
		case 1: f.questions[0].key = f.questions[1].key
		case 2: f.questions[0].instructions = ""
		case 3: f.questions[1].no = ""
		case 4: f.choices[0].key = f.choices[1].key
		case 5: req.assets, req.state = nil, `"text"`
		case 6: f.assets[0].format = "gif"
		case 7: f.assets[0].key = " "
		case 8: req.assets = dup_assets[:]
		}
		r, err := system_one(&o, req, {}, a)
		testing.expectf(t, err.kind == .InvalidRequest, "case %d: %v", kind, err)
		free_system_one(&r, a)
	}
	testing.expect_value(t, h.sends, 0)
	typed_fixture(&f)
	for format in ([?]string{"jpg", "jpeg"}) {
		f.assets[0].format = format
		req := system_fixture(&f)
		req.state = `{"nested":[{"type":"image_url","image_url":{"url":"pic"}}]}`
		r, err := system_one(&o, req, {}, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		free_system_one(&r, a)
	}
	choices: [256]Criterion
	digits: [256][4]u8
	for &choice, i in choices {
		choice = {strconv.write_int(digits[i][:], i64(i), 10), "null"}
	}
	scores: [11]string
	for &score in scores {
		score = `"good"`
	}
	for c in ([?]struct{kind: Question_Kind, count: int, admitted: bool}{
		{.Choice, 1, false}, {.Choice, 2, true}, {.Choice, 255, true}, {.Choice, 256, false},
		{.Score, 1, false}, {.Score, 2, true}, {.Score, 10, true}, {.Score, 11, false},
	}) {
		q := [1]Question{{key = "q", kind = c.kind, instructions = `"go"`}}
		if c.kind == .Choice {
			q[0].choices = choices[:c.count]
		} else {
			q[0].scores = scores[:c.count]
		}
		req := System_One_Request{model = "m", state = `"state"`, questions = q[:]}
		h.sends = 0
		h.status = 429
		r, err := system_one(&o, req, {}, a)
		testing.expect_value(t, h.sends, 1 if c.admitted else 0)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.Status if c.admitted else .InvalidRequest)
		free_system_one(&r, a)
	}
}

@(test)
typed_extraction_requests :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	h := Typed_Host{t = t, status = 200, reply = EXTRACTION_REPLY}
	o := typed_options(&h, .Extractions)
	for i in 0 ..< 17 {
		typed_fixture(&f)
		req := extraction_fixture(&f)
		switch i {
		case 0: req.fields = nil
		case 1: f.fields[0].key = ""
		case 2: f.fields[0].key = "sp ace"
		case 3: f.fields[0].key = f.fields[1].key
		case 4: f.fields[0].key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		case 5: req.state = "\xff"
		case 6: req.state = "　\t"
		case 7: req.family = Model_Family(255)
		case 8: f.fields[0].kind = Extraction_Field_Kind(255)
		case 9: f.fields[1].items = Extraction_Items(255)
		case 10: f.fields[0].items = .Text
		case 11: f.fields[1].items = .Unset
		case 12: req.family, f.fields[1].items = .Perplexity, .Number
		case 13: req.family, f.fields[1].items = .Perplexity, .Date
		case 14: f.fields[0].instructions = `{"a":2,"\u0061":3}`
		case 15: f.fields[0].instructions = `{"a":`
		case 16: f.fields[0].instructions = "\"\xff\""
		}
		r, err := extract(&o, req, {}, a)
		testing.expectf(t, err.kind == .InvalidRequest, "case %d: %v", i, err)
		free_extraction(&r, a)
	}
	testing.expect_value(t, h.sends, 0)
	typed_fixture(&f)
	for items in ([?]Extraction_Items{.Text, .Number, .Date}) {
		req := extraction_fixture(&f)
		req.family = .Perplexity if items == .Text else .Other
		f.fields[1].items = items
		r, err := extract(&o, req, {}, a)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		free_extraction(&r, a)
	}
	fields: [129]Extraction_Field
	digits: [129][4]u8
	for &field, i in fields {
		field = {key = strconv.write_int(digits[i][:], i64(i), 10), kind = .Text}
	}
	fields[127].key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	for n in ([?]int{1, 128, 129}) {
		req := Extraction_Request{model = "m", state = "state", fields = fields[:n]}
		h.sends = 0
		h.status = 429
		r, err := extract(&o, req, {}, a)
		testing.expect_value(t, h.sends, 0 if n == 129 else 1)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.InvalidRequest if n == 129 else .Status)
		free_extraction(&r, a)
	}
}

@(test)
typed_allocation_failures_unwind :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	for reply in ([?]string{SYSTEM_REPLY, EXTRACTION_REPLY, EXTRACTION_REFUSAL}) {
		is_system := reply == SYSTEM_REPLY
		operation := Typed_Operation.SystemOne if is_system else .Extractions
		for allowed in 0 ..< 128 {
			fail := Fail_Alloc{backing = context.allocator, fail_from = allowed}
			a := fail_allocator(&fail)
			h := Typed_Host{t = t, status = 200, reply = reply}
			o := typed_options(&h, operation)
			err: Decisions_Error
			if is_system {
				r: System_One_Result
				r, err = system_one(&o, system_fixture(&f), {}, a)
				if err.kind != .None {
					testing.expect(t, r.model == "" && r.answers == nil)
				}
				free_system_one(&r, a)
				free_system_one(&r, a)
			} else {
				r: Extraction_Result
				r, err = extract(&o, extraction_fixture(&f), {}, a)
				if err.kind != .None && err.kind != .Refused {
					testing.expect(t, r.model == "" && r.answers == nil)
				}
				free_extraction(&r, a)
				free_extraction(&r, a)
			}
			testing.expect(t, h.sends <= 1)
			if err.kind != .OutOfMemory {
				want := Decisions_Error_Kind.Refused if reply == EXTRACTION_REFUSAL else .None
				testing.expect_value(t, err.kind, want)
				testing.expect_value(t, h.sends, 1)
				break
			}
			testing.expect(t, allowed < 127)
		}
		}
}

typed_call :: proc(
	o: ^Typed_Options, operation: Typed_Operation, f: ^Typed_Fixture, cancel: agent.Cancel, a: mem.Allocator,
) -> Decisions_Error {
	if operation == .SystemOne {
		r, err := system_one(o, system_text_fixture(f), cancel, a)
		if err.kind != .None {
			testing.expect((^Typed_Host)(o.transport.ctx).t, r.model == "" && r.answers == nil)
		}
		free_system_one(&r, a)
		return err
	}
	r, err := extract(o, extraction_fixture(f), cancel, a)
	if err.kind != .None && err.kind != .Refused {
		testing.expect((^Typed_Host)(o.transport.ctx).t, r.model == "" && r.answers == nil)
	}
	free_extraction(&r, a)
	return err
}

@(test)
typed_grant_provider_must_match_exactly :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	h := Typed_Host{t = t, status = 200, reply = SYSTEM_TEXT_REPLY}
	for provider in ([?]string{"typesafe", "SystemOne", "openrouter", ""}) {
		o := typed_options(&h, .SystemOne)
		o.grant.provider = provider
		err := typed_call(&o, .SystemOne, &f, {}, context.allocator)
		testing.expectf(t, err.kind == .InvalidRequest && err.request == .InvalidConfig,
			"provider %q: %v", provider, err)
		testing.expect_value(t, h.sends, 0)
	}

	h.reply = EXTRACTION_REPLY
	o := typed_options(&h, .Extractions)
	o.grant.provider = "systemone"
	err := typed_call(&o, .Extractions, &f, {}, context.allocator)
	testing.expect(t, err.kind == .InvalidRequest && err.request == .InvalidConfig)
	testing.expect_value(t, h.sends, 0)
}

@(test)
typed_grants_are_operation_and_path_specific :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	for operation in ([?]Typed_Operation{.SystemOne, .Extractions}) {
		reply := SYSTEM_TEXT_REPLY if operation == .SystemOne else EXTRACTION_REPLY
		h := Typed_Host{t = t, status = 200, reply = reply}
		o := typed_options(&h, operation)
		cancel := agent.Cancel{ctx = &h, requested = typed_cancelled}
		for i in 0 ..< 15 {
			o = typed_options(&h, operation)
			base := o.grant.base
			switch i {
			case 0: o.grant = typed_options(&h, .Extractions if operation == .SystemOne else .SystemOne).grant
			case 1: o.grant.operation = .None
			case 2: o.grant.operation = Typed_Operation(255)
			case 3: o.grant.provider = "other"
			case 4: o.grant.base = "https://example.test/api" if operation == .SystemOne else "https://example.test/v1"
			case 5: o.grant.base = "https://example.test/x/v1" if operation == .SystemOne else "https://example.test/x/api"
			case 6: o.grant.base = strings.concatenate({base, "/"}, context.temp_allocator)
			case 7: o.grant.base = strings.concatenate({base, "?q=1"}, context.temp_allocator)
			case 8: o.grant.base = strings.concatenate({base, "#x"}, context.temp_allocator)
			case 9: o.grant.class = .Loopback
			case 10: o.grant.base = base[1:] // invalid scheme
			case 11: o.grant.base = "http://example.test/v1" if operation == .SystemOne else "http://example.test/api"
			case 12: o.transport.send = nil
			case 13: o.grant.revoked = nil
			case 14: o.deadline_ms = 0
			}
			err := typed_call(&o, operation, &f, cancel, context.allocator)
			testing.expectf(t, err.kind == .InvalidRequest && err.request == .InvalidConfig, "case %d: %v", i, err)
		}
		o = typed_options(&h, operation)
		for stop in ([?]Stop{.Cancelled, .Revoked, .Expired}) {
			h.current_stop = stop
			err := typed_call(&o, operation, &f, cancel, context.allocator)
			testing.expect(t, !err.unknown_outcome && !err.retryable)
			testing.expect_value(t, err.kind, Decisions_Error_Kind.Cancelled if stop == .Cancelled else .Transport)
		}
		testing.expect_value(t, h.sends, 0)
		h.current_stop = .None
		o.grant.class = .Loopback
		o.grant.base = "http://127.0.0.1:8080/v1" if operation == .SystemOne else "http://127.0.0.1:8080/api"
		h.expected_target = "http://127.0.0.1:8080/v1/systemone" if operation == .SystemOne else "http://127.0.0.1:8080/api/alpha/extractions"
		err := typed_call(&o, operation, &f, cancel, context.allocator)
		testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
		testing.expect_value(t, h.sends, 1)
	}
}

@(test)
typed_first_terminal_fault_and_no_replay :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	for operation in ([?]Typed_Operation{.SystemOne, .Extractions}) {
		reply := SYSTEM_TEXT_REPLY if operation == .SystemOne else EXTRACTION_REPLY
		h := Typed_Host{t = t, status = 200, reply = reply}
		o := typed_options(&h, operation)
		for stop in ([?]Stop{.Cancelled, .Revoked, .Expired}) {
			for at in 1 ..= 4 {
				h = {t = t, status = 200, reply = reply, stop = stop, stop_at = at, split = 5, wrote = true}
				cancel := agent.Cancel{ctx = &h, requested = typed_cancelled}
				err := typed_call(&o, operation, &f, cancel, context.allocator)
				want := Fault.Cancelled
				if stop == .Revoked {
					want = .Revoked
				} else if stop == .Expired {
					want = .Expired
				}
				testing.expectf(t, err.fault == want && err.unknown_outcome && !err.retryable, "%v at %d: %v", operation, at, err)
				testing.expect_value(t, h.sends, 1)
			}
		}
		for c in ([?]struct{headless, wrote: bool, stop: Stop, fault: Fault, unknown: bool}{
			{true, false, .None, .Transport, false},
			{true, true, .None, .Transport, true},
			{false, false, .None, .Transport, true},
			{true, false, .Revoked, .Revoked, false},
			{true, true, .Cancelled, .Cancelled, true},
		}) {
			h = {t = t, status = 200, reply = reply, headless = c.headless, omit_body = c.headless, wrote = c.wrote, end = .Failure}
			if c.stop != .None {
				h.stop, h.stop_at, h.probe_stop = c.stop, 1, true
			}
			err := typed_call(&o, operation, &f, {ctx = &h, requested = typed_cancelled}, context.allocator)
			testing.expectf(t, err.fault == c.fault && err.unknown_outcome == c.unknown && !err.retryable, "%v: %v", c, err)
			testing.expect_value(t, h.sends, 1)
		}
		for status in ([?]u16{201, 302, 429, 500}) {
			h = {t = t, status = status, reply = reply, wrote = true, end = .Failure}
			if status == 201 && operation == .SystemOne {
				continue
			}
			err := typed_call(&o, operation, &f, {}, context.allocator)
			testing.expect(t, err.kind == .Status && err.status == status && !err.unknown_outcome && !err.retryable)
			testing.expect(t, h.sends == 1 && h.delivery == 0)
		}
		for i in 0 ..< 9 {
			h = {t = t, status = 200, reply = reply}
			fault := Fault.Protocol
			switch i {
			case 0: h.headless, h.omit_body, fault = true, true, .Missing
			case 1: h.duplicate_head = true
			case 2: h.bytes_first = true
			case 3: h.omit_body = true
			case 4: h.reply = reply[:len(reply)-1]
			case 5: h.reply = strings.concatenate({reply, "{}"}, context.temp_allocator)
			case 6: h.reply = `{"error":{"message":"synthetic"}}`; fault = .Provider
			case 7: h.reply = "{\"model\":\"\xff\"}"
			case 8: h.reply = `{"model":"m","\u006dodel":"m"}`
			}
			err := typed_call(&o, operation, &f, {}, context.allocator)
			testing.expectf(t, err.fault == fault && !err.retryable, "case %d: %v", i, err)
			testing.expect_value(t, h.sends, 1)
		}
	}
}

@(test)
typed_limits_and_depth_include_envelopes :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	for operation in ([?]Typed_Operation{.SystemOne, .Extractions}) {
		reply := SYSTEM_TEXT_REPLY if operation == .SystemOne else EXTRACTION_REPLY
		request_len := len(SYSTEM_TEXT_BODY) if operation == .SystemOne else len(EXTRACTION_BODY)
		h := Typed_Host{t = t, status = 200, reply = reply}
		o := typed_options(&h, operation)
		for i in 0 ..< 3 {
			h.sends = 0
			o.limits.request_bytes = u64(request_len - int(i == 1))
			o.limits.response_bytes = u64(len(reply) - int(i == 2))
			err := typed_call(&o, operation, &f, {}, a)
			want := [3]Decisions_Error_Kind{.None, .InvalidRequest, .Protocol}
			testing.expect_value(t, err.kind, want[i])
			testing.expect_value(t, h.sends, 0 if i == 1 else 1)
		}
		o.limits = {}
		for i in 0 ..< 2 {
			h.sends = 0
			// instructions begins three containers inside either request.
			open := strings.repeat("[", 61 + i, context.temp_allocator)
			close := strings.repeat("]", 61 + i, context.temp_allocator)
			ins := strings.concatenate({open, "0", close}, context.temp_allocator)
			f.text_question[0].instructions, f.fields[0].instructions = ins, ins
			err := typed_call(&o, operation, &f, {}, a)
			testing.expect_value(t, err.kind, Decisions_Error_Kind.None if i == 0 else .InvalidRequest)
			testing.expect_value(t, h.sends, 1 if i == 0 else 0)
			if i == 1 {
				testing.expect_value(t, err.request, Request_Violation.Depth)
			}
		}
		typed_fixture(&f)
		for i in 0 ..< 2 {
			h.sends = 0
			// One object plus 63 or 64 more containers in the response.
			open := strings.repeat("[", 63 + i, context.temp_allocator)
			close := strings.repeat("]", 63 + i, context.temp_allocator)
			h.reply = strings.concatenate({reply[:len(reply)-1], `,"extra":`, open, "0", close, "}"}, context.temp_allocator)
			err := typed_call(&o, operation, &f, {}, a)
			testing.expect_value(t, err.kind, Decisions_Error_Kind.None if i == 0 else .Protocol)
			testing.expect_value(t, h.sends, 1)
		}
		for i in 0 ..< 2 {
			h.sends = 0
			h.reply = reply
			h.padding = DECISION_RESPONSE_LIMIT - len(reply) + i
			err := typed_call(&o, operation, &f, {}, a)
			testing.expect_value(t, err.kind, Decisions_Error_Kind.None if i == 0 else .Protocol)
			testing.expect_value(t, h.sends, 1)
		}
		h.padding = 0
		state_len := DECISION_REQUEST_LIMIT - request_len
		state_len += len("ready") if operation == .SystemOne else len(extraction_fixture(&f).state)
		padding, alloc_err := make([]u8, state_len + 3, a)
		if !testing.expect(t, alloc_err == nil) {
			continue
		}
		defer delete(padding, a)
		for &b in padding {
			b = 'x'
		}
		for i in 0 ..< 2 {
			h.sends = 0
			h.expected_request_len = DECISION_REQUEST_LIMIT
			err: Decisions_Error
			if operation == .SystemOne {
				padding[0] = '"'
				padding[state_len + i + 1] = '"'
				q := system_text_fixture(&f)
				q.state = string(padding[:state_len + i + 2])
				r: System_One_Result
				r, err = system_one(&o, q, {}, a)
				free_system_one(&r, a)
				padding[state_len + i + 1] = 'x'
			} else {
				q := extraction_fixture(&f)
				q.state = string(padding[:state_len + i])
				h.reply = `{"model":"other/model","answers":{"place":{"type":"text","value":"x","span":[0,1]},"items":{"type":"list","value":[],"spans":[]}},"usage":{"input_tokens":0,"output_tokens":0}}`
				r: Extraction_Result
				r, err = extract(&o, q, {}, a)
				free_extraction(&r, a)
			}
			testing.expect_value(t, err.kind, Decisions_Error_Kind.None if i == 0 else .InvalidRequest)
			testing.expect_value(t, h.sends, 1 if i == 0 else 0)
		}
	}
}

@(test)
typed_owned_results_outlive_borrowed_inputs :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	key := [5]u8{'p', 'l', 'a', 'c', 'e'}
	text: [64]u8
	source := extraction_fixture(&f).state
	copy(text[:], source)
	req := extraction_fixture(&f)
	req.state = string(text[:len(source)])
	f.fields[0].key = string(key[:])
	h := Typed_Host{t = t, reply = EXTRACTION_REPLY, status = 200}
	o := typed_options(&h, .Extractions)
	r, err := extract(&o, req, {}, a)
	defer free_extraction(&r, a)
	testing.expect_value(t, err.kind, Decisions_Error_Kind.None)
	mem.zero_explicit(raw_data(key[:]), len(key))
	mem.zero_explicit(raw_data(text[:]), len(text))
	if testing.expect_value(t, len(r.answers), 2) {
		testing.expect_value(t, r.answers[0].key, "place")
		testing.expect_value(t, r.answers[0].value, "東京")
		testing.expect_value(t, r.answers[1].items[0].value, "😀")
	}
}

@(test)
typed_json_escapes_strings_and_preserves_source_bytes :: proc(t: ^testing.T) {
	f: Typed_Fixture
	typed_fixture(&f)
	a := context.allocator
	h := Typed_Host{
		t = t, status = 200, reply = SYSTEM_TEXT_REPLY,
		expected_body = `{"assets":{},"model":"m","questions":{"ok":{"instructions":"Ready?","type":"noul"}},"state":"a\"\\\n東京"}`,
	}
	o := typed_options(&h, .SystemOne)
	d := system_text_fixture(&f)
	d.state = `"a\u0022\u005c\u000a東京"`
	s, se := system_one(&o, d, {}, a)
	defer free_system_one(&s, a)
	testing.expect_value(t, se.kind, Decisions_Error_Kind.None)
	testing.expect_value(t, h.sends, 1)

	h = {
		t = t, status = 200,
		reply = `{"model":"other/model","answers":{"place":{"type":"text","value":"\"\\\n東京","span":[1,6]}},"usage":{"input_tokens":0,"output_tokens":0}}`,
		expected_body = `{"model":"other/model","state":"a\"\\\n東京","fields":{"place":{"type":"text"}}}`,
	}
	o = typed_options(&h, .Extractions)
	req := extraction_fixture(&f)
	req.state = "a\"\\\n東京"
	req.fields = req.fields[:1]
	x, xe := extract(&o, req, {}, a)
	defer free_extraction(&x, a)
	testing.expect_value(t, xe.kind, Decisions_Error_Kind.None)
	testing.expect_value(t, h.sends, 1)
	if testing.expect_value(t, len(x.answers), 1) {
		testing.expect_value(t, x.answers[0].value, "\"\\\n東京")
		testing.expect_value(t, x.answers[0].span, Extraction_Span{1, 6})
	}
}
