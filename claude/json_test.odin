package claude

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
with_arena :: proc(arena: ^mem.Dynamic_Arena) -> mem.Allocator {
	mem.dynamic_arena_init(arena)
	return mem.dynamic_arena_allocator(arena)
}

@(test)
json_accepts_valid_frames :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	a := with_arena(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	v, fail := json_parse(`{"a":[1,true,null,"x\né😀"],"b":{"c":-0.5e2},"n":18446744073709551615}`, a)
	testing.expect_value(t, fail, Json_Fail.None)
	arr, _ := json_get(v, "a")
	testing.expect_value(t, len(arr.items), 4)
	testing.expect_value(t, arr.items[3].text, "x\né😀")
	n, _ := json_get(v, "n")
	testing.expect(t, n.is_uint && n.uint_val == max(u64))
}

@(test)
json_rejects_malformed :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	a := with_arena(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	bad := [?]string{
		``, `{`, `{"a":1,}`, `[1,]`, `{"a":1}x`, `{"a":1}{"b":2}`, `01`, `1.`, `-`, `"\x"`,
		`"\ud800"`, `"\udc00"`, "\"a\x01\"", `{"a":1,"a":2}`, `{'a':1}`, `nul`, `[1 2]`,
	}
	for s in bad {
		_, fail := json_parse(s, a)
		testing.expectf(t, fail != .None, "accepted %q", s)
	}
	_, dup := json_parse(`{"a":1,"a":2}`, a)
	testing.expect_value(t, dup, Json_Fail.Duplicate)
}

@(test)
json_depth_limit :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	a := with_arena(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	for depth in ([?]int{1, 64, 65, 200}) {
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< depth { strings.write_byte(&sb, '[') }
		for _ in 0 ..< depth { strings.write_byte(&sb, ']') }
		_, fail := json_parse(strings.to_string(sb), a)
		// At most 64 nested containers are accepted.
		if depth <= 64 {
			testing.expect_value(t, fail, Json_Fail.None)
		} else {
			testing.expect_value(t, fail, Json_Fail.Depth)
		}
	}
}

@(test)
json_number_edges :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	a := with_arena(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	v, _ := json_parse(`[0,18446744073709551616,-1,1.5,1e3]`, a)
	testing.expect(t, v.items[0].is_uint && v.items[0].uint_val == 0)
	testing.expect(t, !v.items[1].is_uint) // u64 max + 1 does not fit
	testing.expect(t, !v.items[2].is_uint)
	testing.expect(t, !v.items[3].is_uint)
	testing.expect(t, !v.items[4].is_uint)
	f, ok := json_float(v.items[3])
	testing.expect(t, ok && f == 1.5)
}
