package process

import "core:mem"
import "core:strings"
import "core:testing"

// Private helper tests that moved with their code (previously in
// codex/boundary_test.odin and claude/integration_test.odin).

@(test)
test_abs_clean_and_under :: proc(t: ^testing.T) {
	testing.expect(t, abs_clean("/a"))
	testing.expect(t, abs_clean("/a/b.c"))
	testing.expect(t, !abs_clean("/"))
	testing.expect(t, !abs_clean(""))
	testing.expect(t, !abs_clean("a"))
	testing.expect(t, !abs_clean("/a/"))
	testing.expect(t, !abs_clean("//a"))
	testing.expect(t, !abs_clean("/a/./b"))
	testing.expect(t, !abs_clean("/a/../b"))
	testing.expect(t, !abs_clean("/a\x00b"))
	testing.expect(t, !abs_clean("/a\xff"))
	testing.expect(t, under("/w/home", "/w"))
	testing.expect(t, under("/w", "/w"))
	testing.expect(t, !under("/w2", "/w"))
	testing.expect(t, !under("/", "/w"))
	// Prefix collisions are component-wise.
	testing.expect(t, !under("/w/homework", "/w/home"))
	testing.expect(t, path_confined("/w/img/a.png", "/w"))
	testing.expect(t, !path_confined("/w", "/w")) // strictly below
	testing.expect(t, !path_confined("/w/../x", "/w"))
	testing.expect(t, !path_confined("/w2/a", "/w"))
}

@(test)
test_restricted_arg_boundaries :: proc(t: ^testing.T) {
	testing.expect(t, restricted_arg("a", 128, "._:-"))
	testing.expect(t, restricted_arg("claude-sonnet-4.5:x_y", 128, "._:-"))
	testing.expect(t, !restricted_arg("", 128, "._:-"))
	testing.expect(t, !restricted_arg("-a", 128, "._:-")) // alphanumeric first
	testing.expect(t, !restricted_arg("a b", 128, "._:-"))
	testing.expect(t, !restricted_arg("a/b", 128, "._:-"))
	testing.expect(t, !restricted_arg("é", 128, "._:-"))
	exact := strings.repeat("a", 128, context.temp_allocator)
	testing.expect(t, restricted_arg(exact, 128, "._:-"))
	testing.expect(t, !restricted_arg(strings.repeat("a", 129, context.temp_allocator), 128, "._:-"))
	testing.expect(t, !restricted_arg("a.b", 128, "")) // punctuation is a parameter
}

@(test)
test_file_checks_follow_kind :: proc(t: ^testing.T) {
	testing.expect(t, is_regular_executable("/usr/bin/true"))
	testing.expect(t, !is_regular_executable("/tmp")) // a directory is never an executable
	testing.expect(t, !is_regular_executable("/nonexistent/x"))
	testing.expect(t, is_searchable_dir("/tmp"))
	testing.expect(t, !is_searchable_dir("/usr/bin/true")) // a regular file is not a cwd
	testing.expect(t, !is_searchable_dir("/nonexistent"))
}

@(test)
test_find_executable_validates_every_component_first :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	exe, fault := find_executable("/usr/bin:/bin", "true", 100, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.None)
	testing.expect(t, exe != nil && string(exe) == "/usr/bin/true" || string(exe) == "/bin/true")

	// A bad component after a hit still rejects the whole PATH.
	_, fault = find_executable("/usr/bin:relative", "true", 100, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Bad_Component)
	_, fault = find_executable("/usr/bin::/bin", "true", 100, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Bad_Component)
	_, fault = find_executable("", "true", 100, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Bad_Component)

	// A directory named like the executable is skipped.
	_, fault = find_executable("/tmp", "", 0, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Not_Found)
	_, fault = find_executable("/usr/bin", "no-such-tool-xyz", 0, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Not_Found)
}

@(test)
test_find_executable_budget_edges :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// "/usr/bin" + "/" + "true" is 13 bytes: exactly at the limit passes, one
	// byte under the need fails before any allocation.
	exe_len := len("/usr/bin") + 1 + len("true")
	_, fault := find_executable("/usr/bin", "true", 100, exe_len + 100, a)
	testing.expect_value(t, fault, Path_Fault.None)
	_, fault = find_executable("/usr/bin", "true", 100, exe_len + 99, a)
	testing.expect_value(t, fault, Path_Fault.Too_Large)
	// An overhead larger than the limit cannot wrap.
	_, fault = find_executable("/usr/bin", "true", max(int), 10, a)
	testing.expect_value(t, fault, Path_Fault.Too_Large)

	counting := Count{inner = a}
	ca := mem.Allocator{procedure = count_proc, data = &counting}
	_, fault = find_executable("/usr/bin:/bin:rel", "true", 0, ARG_ENV_BYTES_LIMIT, ca)
	testing.expect_value(t, fault, Path_Fault.Bad_Component)
	testing.expect_value(t, counting.allocs, 0)
}

@(test)
test_find_executable_frees_every_rejected_candidate :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	// Two misses precede the hit: only the hit stays allocated.
	exe, fault := find_executable("/nonexistent-a:/nonexistent-b:/usr/bin", "true", 0, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.None)
	testing.expect(t, exe != nil)
	testing.expect_value(t, len(track.allocation_map), 1)
	delete(exe, a)
	testing.expect_value(t, len(track.allocation_map), 0)

	// No hit: nothing at all is left behind.
	_, fault = find_executable("/nonexistent-a:/tmp", "true", 0, ARG_ENV_BYTES_LIMIT, a)
	testing.expect_value(t, fault, Path_Fault.Not_Found)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_find_executable_reports_allocation_failure :: proc(t: ^testing.T) {
	_, fault := find_executable("/usr/bin", "true", 0, ARG_ENV_BYTES_LIMIT, mem.Allocator{procedure = fail_proc})
	testing.expect_value(t, fault, Path_Fault.Out_Of_Memory)
}
