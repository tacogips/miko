package acp

import "core:testing"
import "core:mem"

@(test)
handoff_budget_escape_expansion :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 empty, ok := encode_request(.Prompt, 42, `session"id`, "", "", 0, nil, a)
 testing.expect(t, ok)
 sample := [1]string{""}
 one, one_ok := encode_request(.Prompt, 42, `session"id`, "", "", 0, sample[:], a)
 testing.expect(t, one_ok)
 overhead := len(one) - len(empty) - 2
 // Leave exactly enough room for a one-byte handoff, then replace it with an escaped byte.
 size := FRAME_LIMIT - (len(empty)-1) - 2*overhead - 2 - 1 - 2 - 1
 data := make([]byte, size, a)
 for &b in data { b = 'a' }
 h := Handoff{text = "x", status = .Frozen}
 blocks := [2]string{string(data), h.text}
 fitted, fits := fit_handoff(blocks[:], &h, 42, `session"id`, a)
 testing.expect(t, fits && len(fitted) == 2 && h.status == .Frozen)
 _, encoded := encode_request(.Prompt, 42, `session"id`, "", "", 0, fitted, a)
 testing.expect(t, encoded)
 h.text = "\n"
 blocks[1] = h.text
 fitted, fits = fit_handoff(blocks[:], &h, 42, `session"id`, a)
 testing.expect(t, fits && len(fitted) == 1 && h.status == .TooLarge)
 finish_handoff(&h, true, false)
 testing.expect(t, h.status == .TooLarge)
}

@(test)
prompt_budget_accounting :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 blocks := [2]string{"quotes \" and newline\n", "日本語\x01"}
 frame, ok := encode_request(.Prompt, 123, "session", "", "", 0, blocks[:], a)
 testing.expect(t, ok && prompt_size(123, "session", blocks[:]) == len(frame)-1)
 data := make([]byte, FRAME_LIMIT+1, a)
 oversized := [1]string{string(data)}
 _, accepted := encode_request(.Prompt, 1, "s", "", "", 0, oversized[:], {})
 testing.expect(t, !accepted)
}
