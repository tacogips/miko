package claude

// Storage that wipes what it owned before releasing it. Prompt, system and
// model text pass through frame views, decoded JSON strings and growing
// buffers; none of them may linger in turn scratch after the turn.

import "base:runtime"
import "core:mem"

WIPE_BLOCK_BYTES :: 16 * 1024
WIPE_ALIGN :: 16

Wipe_Block :: struct {
	bytes: []u8,
	used:  int,
}

// Wipe_Arena is a bump arena over backing. free_all and destroy zero every
// byte handed out (zero_explicit, not elided) before blocks are reused or
// released. Blocks stay allocated across free_all so a long turn reuses them.
Wipe_Arena :: struct {
	backing: mem.Allocator,
	blocks:  [dynamic]Wipe_Block,
	cur:     int,
}

wipe_arena_init :: proc(a: ^Wipe_Arena, backing: mem.Allocator) {
	a.backing = backing
	// Zero capacity: nothing is allocated here, and the list is bound to
	// backing so a later append can never fall back to context.allocator.
	a.blocks = make([dynamic]Wipe_Block, 0, 0, backing)
	a.cur = 0
}

wipe_arena_allocator :: proc(a: ^Wipe_Arena) -> mem.Allocator {
	return mem.Allocator{procedure = wipe_arena_proc, data = a}
}

wipe_arena_reset :: proc(a: ^Wipe_Arena) {
	for &blk in a.blocks {
		if blk.used > 0 {
			mem.zero_explicit(raw_data(blk.bytes), blk.used)
			blk.used = 0
		}
	}
	a.cur = 0
}

wipe_arena_destroy :: proc(a: ^Wipe_Arena) {
	wipe_arena_reset(a)
	for blk in a.blocks {
		mem.free_bytes(blk.bytes, a.backing)
	}
	delete(a.blocks)
	a.blocks = nil
	a.cur = 0
}

@(private = "file")
fit :: proc(blk: ^Wipe_Block, size, align: int) -> (out: []byte, ok: bool) {
	base := uintptr(raw_data(blk.bytes))
	start := mem.align_forward_uintptr(base + uintptr(blk.used), uintptr(align)) - base
	if int(start) + size > len(blk.bytes) {
		return nil, false
	}
	blk.used = int(start) + size
	return blk.bytes[int(start):int(start) + size], true
}

@(private = "file")
wipe_arena_alloc :: proc(a: ^Wipe_Arena, size, alignment: int) -> ([]byte, runtime.Allocator_Error) {
	if size <= 0 {
		return nil, nil
	}
	align := max(alignment, 1)
	for i := a.cur; i < len(a.blocks); i += 1 {
		if out, ok := fit(&a.blocks[i], size, align); ok {
			a.cur = i
			return out, nil
		}
	}
	want := max(WIPE_BLOCK_BYTES, size + align + WIPE_ALIGN)
	bytes, err := mem.alloc_bytes(want, WIPE_ALIGN, a.backing)
	if err != nil {
		return nil, err
	}
	// Fresh storage may be dirty; it is zeroed once so a later reset never has
	// to guess what a block held.
	mem.zero_explicit(raw_data(bytes), len(bytes))
	if _, aerr := append(&a.blocks, Wipe_Block{bytes = bytes}); aerr != nil {
		mem.free_bytes(bytes, a.backing)
		return nil, aerr
	}
	a.cur = len(a.blocks) - 1
	out, ok := fit(&a.blocks[a.cur], size, align)
	if !ok {
		return nil, .Out_Of_Memory
	}
	return out, nil
}

@(private = "file")
wipe_arena_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	a := (^Wipe_Arena)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return wipe_arena_alloc(a, size, alignment)
	case .Free:
		return nil, .Mode_Not_Implemented
	case .Free_All:
		wipe_arena_reset(a)
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil {
			return wipe_arena_alloc(a, size, alignment)
		}
		if size <= old_size {
			return ([^]byte)(old_memory)[:size], nil
		}
		fresh, err := wipe_arena_alloc(a, size, alignment)
		if err != nil {
			return nil, err
		}
		copy(fresh, ([^]byte)(old_memory)[:old_size])
		return fresh, nil
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free_All, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, nil
}

// append_wiped appends data to d. When d must grow, the superseded buffer is
// wiped before it is released, so no stale copy of earlier data is left in
// scratch. It reports false on allocation failure and leaves d unchanged.
append_wiped :: proc(d: ^[dynamic]u8, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	need := len(d^) + len(data)
	if need > cap(d^) {
		newcap := max(cap(d^) * 2, need, 256)
		fresh, err := make([dynamic]u8, len(d^), newcap, d.allocator)
		if err != nil {
			return false
		}
		copy(fresh[:], d^[:])
		wipe_dynamic(d)
		delete(d^)
		d^ = fresh
	}
	_, aerr := append(d, ..data)
	return aerr == nil
}

// wipe_dynamic zeroes the whole capacity of d.
wipe_dynamic :: proc(d: ^[dynamic]u8) {
	if cap(d^) > 0 {
		mem.zero_explicit(raw_data(d^), cap(d^))
	}
}

// wipe_string zeroes the bytes of a scratch-owned string in place.
wipe_string :: proc(s: string) {
	if len(s) > 0 {
		mem.zero_explicit(raw_data(s), len(s))
	}
}
