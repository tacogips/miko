package wire

import "core:mem"
import "core:testing"

// Wipe regressions moved with the storage they cover (claude/review.md round 2,
// finding 5).

@(test)
r2_wipe_arena_zeroes_everything_on_reset :: proc(t: ^testing.T) {
	backing: mem.Dynamic_Arena
	mem.dynamic_arena_init(&backing)
	defer mem.dynamic_arena_destroy(&backing)
	w: Wipe_Arena
	wipe_arena_init(&w, mem.dynamic_arena_allocator(&backing))
	defer wipe_arena_destroy(&w)
	a := wipe_arena_allocator(&w)

	small := make([]u8, 64, a)
	huge := make([]u8, WIPE_BLOCK_BYTES * 3, a) // dedicated oversized block
	for i in 0 ..< len(small) { small[i] = 0xA5 }
	for i in 0 ..< len(huge) { huge[i] = 0x5A }
	grown := make([dynamic]u8, 0, 4, a)
	for _ in 0 ..< 1000 {
		append(&grown, 0xC3) // many resizes inside the arena
	}
	copies := [?][]u8{small, huge, grown[:]}
	free_all(a)
	for c in copies {
		for b in c {
			testing.expect(t, b == 0)
		}
	}
	// Blocks are reused after the reset.
	again := make([]u8, 64, a)
	testing.expect(t, again[0] == 0 && len(again) == 64)
}

@(test)
r2_append_wiped_zeroes_the_superseded_buffer :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	d := make([dynamic]u8, 0, 4, a)
	testing.expect(t, append_wiped(&d, transmute([]u8)string("ABCD")))
	old := raw_data(d)
	testing.expect(t, append_wiped(&d, transmute([]u8)string("EFGHIJ"))) // forces growth
	testing.expect(t, raw_data(d) != old)
	testing.expect_value(t, string(d[:]), "ABCDEFGHIJ")
	for i in 0 ..< 4 {
		testing.expectf(t, old[i] == 0, "old buffer byte %d survived", i)
	}
}
