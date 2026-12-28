package httpturn

import "core:mem"
import "core:testing"
import "../agent"
import "../wire"

@(private = "file")
Image_Allocation :: struct {
	backing: mem.Allocator,
	at, fail_at: int,
	hit: bool,
}

@(private = "file")
image_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Image_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.at += 1
		if f.at >= f.fail_at {
			f.hit = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, align, old, old_size, loc)
}

@(test)
image_body_allocation_failures :: proc(t: ^testing.T) {
	for vendor in ([4]agent.Vendor{.OpenAi, .OpenRouter, .Anthropic, .Gemini}) {
		env: Env
		env_init(&env, vendor, 200, {})
		defer env_free(&env)
		cfg := env_config(&env)
		img := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
		input := agent.Turn_Input{prompt = "hi", images = img[:]}
		reference, e := build_turn(&env.opts, cfg, input, context.temp_allocator, REQUEST_LIMIT)
		testing.expect_value(t, e.kind, agent.Error_Kind.None)
		saw_failure, saw_success := false, false
		for n in 1..=64 {
			// lifetime: this loop owns the injection counter and request arena.
			arena: wire.Wipe_Arena
			wire.wipe_arena_init(&arena, context.allocator)
			fault := Image_Allocation{backing = wire.wipe_arena_allocator(&arena), fail_at = n}
			built, err := build_turn(&env.opts, cfg, input, {procedure = image_allocation, data = &fault}, REQUEST_LIMIT)
			if fault.hit {
				saw_failure = true
				testing.expect(t, err.kind == .OutOfMemory && len(built.body) == 0)
			} else {
				saw_success = true
				testing.expect(t, err.kind == .None && string(built.body) == string(reference.body))
			}
			wire.wipe_arena_destroy(&arena)
			if saw_success { break }
		}
		testing.expect(t, saw_failure && saw_success)
	}
}
