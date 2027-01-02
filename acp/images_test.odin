package acp

import "core:c"
import "core:mem"
import "core:testing"
import "../agent"
import "../process"
import "../wire"

@(test)
image_prompt_capability :: proc(t: ^testing.T) {
	cases := [?]struct{version: u32, json: string, accepts: bool}{
		{1, `{"agentCapabilities":{"promptCapabilities":{"image":true}}}`, true},
		{1, `{"agentCapabilities":{"promptCapabilities":{"image":false}}}`, false},
		{1, `{"agentCapabilities":{"promptCapabilities":{"image":"true"}}}`, false},
		{1, `{"agentCapabilities":{"promptCapabilities":{"image":{}}}}`, false},
		{1, `{"agentCapabilities":{"promptCapabilities":{}}}`, false},
		{2, `{"capabilities":{"session":{"prompt":{"image":{}}}}}`, true},
		{2, `{"capabilities":{"session":{"prompt":{"image":null}}}}`, false},
		{2, `{"capabilities":{"session":{"prompt":{"image":true}}}}`, false},
		{2, `{"capabilities":{"session":{"prompt":{}}}}`, false},
	}
	for row in cases {
		root, fail := wire.json_parse(row.json, context.temp_allocator)
		testing.expect(t, fail == .None)
		testing.expect_value(t, image_prompts(root, row.version), row.accepts)
	}
}

Request_Allocation :: struct {
	inner: mem.Allocator,
	allocations, fail_at: int,
	failed: bool,
}

request_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := (^Request_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fault.allocations += 1
		if fault.fail_at != 0 && fault.allocations >= fault.fail_at {
			fault.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return fault.inner.procedure(fault.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
image_request_allocation_failures :: proc(t: ^testing.T) {
	cases := [?]struct{kind: Request_Kind, images: bool, expected: string}{
		{.Initialize, false, `{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}`},
		{.New, false, `{"jsonrpc":"2.0","id":3,"method":"session/new","params":{"cwd":"/w","mcpServers":[]}}`},
		{.Load, false, `{"jsonrpc":"2.0","id":3,"method":"session/load","params":{"sessionId":"s","cwd":"/w","mcpServers":[]}}`},
		{.Set_Model, false, `{"jsonrpc":"2.0","id":3,"method":"session/set_model","params":{"sessionId":"s","modelId":"example"}}`},
		{.Prompt, false, `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"hi"}]}}`},
		{.Prompt, true, `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"hi"},{"type":"image","mimeType":"image/png","data":"QUJD"}]}}`},
	}
	images := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
	for row in cases {
		saw_failure, saw_success := false, false
		for fail_at in 1..=64 {
			// lifetime: this iteration owns the allocation fault counter.
			fault := Request_Allocation{inner = context.allocator, fail_at = fail_at}
			a := mem.Allocator{procedure = request_allocator, data = &fault}
			frame, ok := encode_request(row.kind, 3, "s", "/w", "example", 1, {"hi"}, a, images[:] if row.images else nil)
			if fault.failed {
				testing.expect(t, !ok && frame == "")
				saw_failure = true
			} else {
				testing.expectf(t, ok && len(frame) == len(row.expected) + 1 && frame[:len(frame)-1] == row.expected && frame[len(frame)-1] == '\n', "request kind %v, image %v", row.kind, row.images)
				saw_success = true
			}
			delete(frame, a)
			if saw_success { break }
		}
		testing.expect(t, saw_failure && saw_success)
	}
	frame, ok := encode_request(.Prompt, 3, "s", "/w", "", 1, {"", " "}, context.allocator, images[:])
	defer delete(frame)
	testing.expect(t, ok && frame == `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"image","mimeType":"image/png","data":"QUJD"}]}}` + "\n")
	testing.expect_value(t, image_block_bytes(images[:], nil), len(`{"type":"image","mimeType":"image/png","data":"QUJD"}`))
}

@(private = "file")
Exchange_Probe :: struct {
	stream: ^Stream, // lifetime: image_exchange_prewrite owns both probe and stream
	fault: ^Request_Allocation, // lifetime: owned by the current test case
	writes: int,
}

@(private = "file")
exchange_probe: Exchange_Probe

@(private = "file")
image_test_drain :: proc(_: ^Stream) -> agent.Agent_Error { return {} }

@(private = "file")
image_test_write :: proc(_: ^process.Child, frame: []u8) -> (int, process.Io_Status, c.int) {
	exchange_probe.writes += 1
	reply := ""
	switch exchange_probe.writes {
	case 1:
		reply = `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}}}}` + "\n"
	case 2:
		reply = `{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}` + "\n"
		if exchange_probe.fault != nil {
			// Session ID duplication is the next allocation. Inject the error
			// into the subsequent prompt encoder.
			exchange_probe.fault.fail_at = exchange_probe.fault.allocations + 2
		}
	case:
		return 0, .Eof, 0
	}
	s := exchange_probe.stream
	s.pos = 0
	s.end = copy(s.input[:], reply)
	return len(frame), .Progress, 0
}

@(test)
image_exchange_prewrite :: proc(t: ^testing.T) {
	images := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
	large, err := make([]u8, FRAME_LIMIT, context.allocator)
	testing.expect(t, err == nil)
	if err != nil { return }
	defer delete(large)
	for &b in large { b = 'a' }
	for index in 0..<3 {
		owner: Launch
		s, alloc_err := new(Stream)
		testing.expect(t, alloc_err == nil)
		if alloc_err != nil { return }
		defer free(s)
		fault := Request_Allocation{inner = context.allocator}
		tmp: wire.Wipe_Arena
		wire.wipe_arena_init(&tmp, mem.Allocator{procedure = request_allocator, data = &fault})
		defer wire.wipe_arena_destroy(&tmp)
		// lifetime: owner and fault remain valid until the synchronous exchange returns.
		s.owner = &owner
		s.write_hook, s.drain_hook = image_test_write, image_test_drain
		exchange_probe = {stream = s, fault = &fault if index == 0 else nil}
		defer exchange_probe = {}
		opts: Options
		config := agent.default_config(.CursorAcp)
		config.accept_unproven_limits = true
		config.working_dir = "/w"
		phase: State
		testing.expect(t, start_prompt(&phase))
		a := wire.wipe_arena_allocator(&tmp)
		_, e := exchange(s, &phase, config, &opts, {"hi" if index == 0 else string(large)}, process.now_ms()+5000, {}, {}, a, nil, images[:] if index != 2 else nil)
		testing.expect_value(t, exchange_probe.writes, 2)
		testing.expect(t, !e.unknown_outcome && !s.prompt_complete)
		if index == 0 {
			testing.expect_value(t, e.kind, agent.Error_Kind.OutOfMemory)
			testing.expect(t, fault.failed)
		} else {
			testing.expect_value(t, e.kind, agent.Error_Kind.Protocol)
			testing.expect_value(t, e.message, "cannot encode ACP request")
		}
	}
}
