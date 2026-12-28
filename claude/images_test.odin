package claude

import "core:mem"
import "core:testing"
import "../agent"

@(test)
image_request_bytes_and_cache :: proc(t: ^testing.T) {
	images := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
	input := agent.Turn_Input{images = images[:]}
	first, other: mem.Dynamic_Arena
	mem.dynamic_arena_init(&first)
	defer mem.dynamic_arena_destroy(&first)
	mem.dynamic_arena_init(&other)
	a := mem.dynamic_arena_allocator(&first)
	b := mem.dynamic_arena_allocator(&other)
	system_prompt, copied := agent.dup_string("rules", a)
	testing.expect(t, copied)
	if !copied { return }
	h := Handle{limits = Limits{1000, 100, 100, 4096, 65536}, scratch = a, system_prompt = system_prompt}
	expected := `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Instructions:\nrules"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"QUJD"}}]}}` + "\n"
	one, err := build_request(&h, input, a)
	testing.expect(t, err.kind == .None && string(one) == expected)
	two, e := build_request(&h, input, a)
	testing.expect(t, e.kind == .None && string(two) == expected && raw_data(one) == raw_data(two))
	foreign_copy, other_err := build_request(&h, input, b)
	testing.expect(t, other_err.kind == .None && string(foreign_copy) == expected && raw_data(foreign_copy) != raw_data(one))
	mem.dynamic_arena_destroy(&other)
	testing.expect(t, raw_data(h.request) == raw_data(one) && string(h.request) == expected)
	_ = close_session(&h, a)
	testing.expect(t, h.request == nil && h.scratch.procedure == nil)

	without_scratch := Handle{limits = Limits{1000, 100, 100, 4096, 65536}}
	_, err = build_request(&without_scratch, input, a)
	testing.expect(t, err.kind == .None && without_scratch.request == nil)
	input.output_schema_json = "{}"
	testing.expect_value(t, validate_input(input).kind, agent.Error_Kind.UnsupportedCapability)
	input.output_schema_json = ""
	without_scratch.limits.max_frame_bytes = 85
	input.prompt = "This text exceeds a very small frame budget."
	_, err = build_request(&without_scratch, input, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
}
