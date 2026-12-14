package process

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"

// Neutral entry type: the package accepts any name/value struct.
@(private = "file")
Entry :: struct {
	name, value: string,
}

Count :: struct {
	inner:  mem.Allocator,
	allocs: int,
}

count_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^Count)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		c.allocs += 1
	}
	return c.inner.procedure(c.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

fail_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
test_check_env_rules :: proc(t: ^testing.T) {
	ok := []Entry{{"A", "1"}, {"B", ""}}
	testing.expect_value(t, check_env(ok), Env_Fault.None)
	testing.expect_value(t, check_env([]Entry{}), Env_Fault.None)
	testing.expect_value(t, check_env([]Entry{{"", "x"}}), Env_Fault.Invalid)
	testing.expect_value(t, check_env([]Entry{{"A=B", "x"}}), Env_Fault.Invalid)
	testing.expect_value(t, check_env([]Entry{{"A", "x\x00y"}}), Env_Fault.Invalid)
	testing.expect_value(t, check_env([]Entry{{"A\x00", "x"}}), Env_Fault.Invalid)
	testing.expect_value(t, check_env([]Entry{{"A", "\xff"}}), Env_Fault.Invalid)
	testing.expect_value(t, check_env([]Entry{{"A", "1"}, {"A", "2"}}), Env_Fault.Duplicate)

	// Exactly the entry limit passes; one more is refused.
	many := make([]Entry, ARG_ENV_ENTRY_LIMIT + 1, context.temp_allocator)
	for i in 0 ..< len(many) {
		many[i] = Entry{strings.concatenate({"K", itoa(i)}, context.temp_allocator), "v"}
	}
	testing.expect_value(t, check_env(many[:ARG_ENV_ENTRY_LIMIT]), Env_Fault.None)
	testing.expect_value(t, check_env(many), Env_Fault.Too_Many)
}

@(private = "file")
itoa :: proc(n: int) -> string {
	buf: [20]u8
	i := len(buf)
	v := n
	if v == 0 {
		i -= 1
		buf[i] = '0'
	}
	for v > 0 {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
	}
	return strings.clone(string(buf[i:]), context.temp_allocator)
}

@(test)
test_plan_env_overrides_win_and_unselected_names_never_pass :: proc(t: ^testing.T) {
	base := []Entry{{"HOME", "/h"}, {"SECRET", "x"}, {"PATH", "/bin"}}
	over := []Entry{{"HOME", "/w"}}
	sel := [?]string{"PATH", "HOME", "LANG"}
	plan, ok := plan_env(sel[:], over, base)
	testing.expect(t, ok)
	testing.expect_value(t, plan.count, 2)
	testing.expect_value(t, plan.names[0], "PATH")
	testing.expect_value(t, plan.values[1], "/w") // override beats base
	// Storage: terminator + per entry (name '=' value NUL pointer).
	want := size_of(cstring) + (len("PATH") + 1 + len("/bin") + 1 + size_of(cstring)) + (len("HOME") + 1 + len("/w") + 1 + size_of(cstring))
	testing.expect_value(t, plan.bytes, want)

	too_many := [ENV_SELECT_MAX + 1]string{}
	_, ok = plan_env(too_many[:], over, base)
	testing.expect(t, !ok)
}

@(test)
test_plan_env_size_saturates_instead_of_wrapping :: proc(t: ^testing.T) {
	testing.expect_value(t, sat_add(max(int), 1), max(int))
	testing.expect_value(t, sat_add(max(int) - 1, 1), max(int))
	testing.expect_value(t, sat_add(1, 2), 3)
}

@(test)
test_build_envp_exact_entries_and_wipe :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	sel := [?]string{"HOME", "LANG"}
	plan, _ := plan_env(sel[:], []Entry{}, []Entry{{"HOME", "/w"}, {"LANG", "C"}})
	envp, ok := build_envp(&plan, a)
	testing.expect(t, ok)
	testing.expect_value(t, string(envp[0]), "HOME=/w")
	testing.expect_value(t, string(envp[1]), "LANG=C")
	testing.expect(t, envp[2] == nil)

	first := envp[0]
	wipe_envp(envp)
	for i in 0 ..< len("HOME=/w") {
		testing.expect_value(t, (^u8)(rawptr(uintptr(rawptr(first)) + uintptr(i)))^, u8(0))
	}
	wipe_envp(envp) // idempotent
	wipe_envp(nil)
}

// Every allocation failure of build_envp reports failure and leaves nothing
// readable behind.
@(test)
test_build_envp_failure_sweep :: proc(t: ^testing.T) {
	sel := [?]string{"HOME", "LANG", "TMPDIR"}
	plan, _ := plan_env(sel[:], []Entry{}, []Entry{{"HOME", "secret-home"}, {"LANG", "C"}, {"TMPDIR", "/t"}})
	for fail_at in 1 ..= plan.count + 1 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		fa := Fail_Nth{inner = mem.dynamic_arena_allocator(&arena), fail_at = fail_at}
		a := mem.Allocator{procedure = fail_nth_proc, data = &fa}
		envp, ok := build_envp(&plan, a)
		testing.expectf(t, !ok && envp == nil, "fail_at %d: build must fail", fail_at)
		// granted[0] is the pointer vector; every entry text after it is wiped.
		for i in 1 ..< len(fa.granted) {
			for b in fa.granted[i] {
				testing.expectf(t, b == 0, "fail_at %d: bytes left behind", fail_at)
			}
		}
		delete(fa.granted)
		mem.dynamic_arena_destroy(&arena)
	}
}

Fail_Nth :: struct {
	inner:   mem.Allocator,
	fail_at: int, // 1-based allocation that fails
	count:   int,
	granted: [dynamic][]byte,
}

fail_nth_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Fail_Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			return nil, .Out_Of_Memory
		}
		out, err := f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			append(&f.granted, out)
		}
		return out, err
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}
