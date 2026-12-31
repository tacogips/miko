package typed_example

import "core:fmt"
import ht "../.."

// These checks only compile when explicitly selected. Each must fail with
// a type mismatch at the grant field.
when #config(TYPED_EXAMPLE_LEGACY_GRANT, false) {
	bad_typed_options := ht.Typed_Options{grant = ht.Grant{}}
}
when #config(TYPED_EXAMPLE_TYPED_GRANT, false) {
	bad_legacy_options := ht.Options{grant = ht.Typed_Grant{}}
}

main :: proc() {
	// A sample host with two explicitly issued grants and a synthetic send.
	system_options := ht.Typed_Options{
		grant = {
			operation = .SystemOne, provider = "systemone",
			base = "https://api.typesafe.ai/v1", class = .Public, revoked = live,
		},
		transport = {send = send},
		clock = {now_ms = now},
		deadline_ms = 10,
	}
	extraction_options := system_options
	extraction_options.grant = {
		operation = .Extractions, provider = "openrouter",
		base = "https://openrouter.ai/api", class = .Public, revoked = live,
	}
	a := context.allocator
	qs := []ht.Question{{key = "ok", kind = .Noul, instructions = `"Ready?"`}}
	d, de := ht.system_one(&system_options, {
		model = "m", state = `"ready"`, questions = qs,
	}, {}, a)
	defer ht.free_system_one(&d, a)
	assert(de.kind == .None)
	assert(d.answers[0].value == 0.9)

	fields := []ht.Extraction_Field{{key = "place", kind = .Text}}
	x, xe := ht.extract(&extraction_options, {
		model = "other/model", family = .Other, state = "a東京", fields = fields,
	}, {}, a)
	defer ht.free_extraction(&x, a)
	assert(xe.kind == .None)
	assert(x.answers[0].has_value && x.answers[0].value == "東京")
	assert(x.answers[0].span == ht.Extraction_Span{1, 3})
	fmt.println("offline typed HTTP example passed")
}

live :: proc(_: rawptr) -> bool { return false }
now :: proc(_: rawptr) -> u64 { return 1 }

send :: proc(_: rawptr, req: ht.Typed_Request, control: ht.Control, receiver: ht.Receiver) -> ht.Send_Result {
	if control.stop(control.ctx) != .None {
		return {end = .Failure}
	}
	reply: string
	switch req.operation {
	case .None:
		return {end = .Failure}
	case .SystemOne:
		assert(req.provider == "systemone")
		assert(req.target == "https://api.typesafe.ai/v1/systemone" && !req.image_header)
		assert(string(req.body) == `{"assets":{},"model":"m","questions":{"ok":{"instructions":"Ready?","type":"noul"}},"state":"ready"}`)
		reply = `{"model":"resolved","answers":{"ok":{"type":"noul","noul":0.9}}}`
	case .Extractions:
		assert(req.provider == "openrouter")
		assert(req.target == "https://openrouter.ai/api/alpha/extractions" && !req.image_header)
		assert(string(req.body) == `{"model":"other/model","state":"a東京","fields":{"place":{"type":"text"}}}`)
		reply = `{"model":"other/model","answers":{"place":{"type":"text","value":"東京","span":[1,3]}},"usage":{"input_tokens":0,"output_tokens":0}}`
	}
	if receiver.head(receiver.ctx, 200) {
		receiver.bytes(receiver.ctx, transmute([]u8)reply)
	}
	return {end = .Eof, possible_write = true}
}
