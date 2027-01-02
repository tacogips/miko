package claude

// Authorized fixed effort (Medium): whitelist, layout, argv and override rules.
// Nothing here launches a real provider; process_test.odin covers the child.

import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"
import "../process"

@(private = "file")
EXE :: "/usr/bin/true"

@(private = "file")
BASE_ENV := [?]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}

@(private = "file")
base_config ::proc() -> agent.Session_Config {
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = EXE
	cfg.working_dir = "/tmp"
	cfg.env = BASE_ENV[:]
	return cfg
}

@(private = "file")
open_with :: proc(cfg: agent.Session_Config, a: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	drv := driver(nil)
	return drv.open(drv.ctx, cfg, agent.Cancel{}, a)
}

@(test)
effort_whitelist_is_exact_for_every_enum_byte :: proc(t: ^testing.T) {
	for raw in 0 ..= 255 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		effort := agent.Effort(u8(raw))
		cfg := base_config()
		cfg.model = "claude-test-1"
		cfg.effort = effort
		h, err := open_with(cfg, a)
		if effort == .Unset || effort == .Medium {
			testing.expectf(t, err.kind == .None && h != nil, "effort %d: %v", raw, err.kind)
		} else {
			testing.expectf(t, err.kind == .UnsupportedCapability && h == nil, "effort %d: %v", raw, err.kind)
		}
	}
}

@(test)
medium_requires_a_concrete_valid_model :: proc(t: ^testing.T) {
	cases := [?]struct {
		model: string,
		want:  agent.Error_Kind,
	}{
		{"", .InvalidParams},
		{"bad model", .InvalidParams},
		{"claude-test-1", .None},
	}
	for tc in cases {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cfg := base_config()
		cfg.model = tc.model
		cfg.effort = .Medium
		_, err := open_with(cfg, a)
		testing.expectf(t, err.kind == tc.want, "model %q: %v", tc.model, err.kind)
	}
	// Unset keeps its optional model.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	_, err := open_with(base_config(), mem.dynamic_arena_allocator(&arena))
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
}

@(test)
turn_effort_override_is_never_accepted :: proc(t: ^testing.T) {
	for effort in ([?]agent.Effort{.None, .Low, .Medium, .High, .XHigh, .Max, agent.Effort(99)}) {
		err := validate_input(agent.Turn_Input{prompt = "x", effort_override = effort})
		testing.expectf(t, err.kind == .UnsupportedCapability, "override %v: %v", effort, err.kind)
	}
}

@(test)
layout_matches_the_documented_arithmetic :: proc(t: ^testing.T) {
	ptr := size_of(cstring)
	for exe_len in ([?]int{0, 1, 13, 4095}) {
		for model_len in ([?]int{0, 1, 13, MODEL_MAX_BYTES}) {
			legacy := argv_layout(exe_len, model_len, false)
			med := argv_layout(exe_len, model_len, true)
			// Unset: the pre-existing formula, byte for byte.
			want := exe_len + 1 + ptr
			for arg in FIXED_ARGS { want += len(arg) + 1 + ptr }
			if model_len > 0 { want += len("--model") + 1 + model_len + 1 + 2 * ptr }
			want += ptr
			testing.expect_value(t, legacy.bytes, want)
			testing.expect_value(t, argv_storage_bytes(exe_len, model_len), want)
			testing.expect_value(t, legacy.entries, argv_entries(model_len > 0))
			// Medium adds two entries, 16 string bytes with NULs, two pointers.
			testing.expect_value(t, med.entries, legacy.entries + 2)
			testing.expect_value(t, med.bytes, legacy.bytes + 16 + 2 * ptr)
			testing.expect_value(t, argv_storage_bytes(exe_len, model_len, true), med.bytes)
			testing.expect_value(t, argv_entries(model_len > 0, true), med.entries)
		}
	}
}

@(test)
build_argv_emits_exactly_one_effort_pair_in_order :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	exe, _ := strings.clone_to_cstring(EXE, a)
	collect :: proc(v: [^]cstring) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		for i := 0; v[i] != nil; i += 1 { append(&out, string(v[i])) }
		return out[:]
	}

	// Unset without a model: the fixed vector only.
	h := Handle{exe = exe}
	v, err := build_argv(&h, "", a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	args := collect(v)
	testing.expect_value(t, len(args), 1 + len(FIXED_ARGS))
	// Unset with a model: model pair last, no effort switch.
	v, err = build_argv(&h, "m1", a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	args = collect(v)
	testing.expect_value(t, len(args), 1 + len(FIXED_ARGS) + 2)
	testing.expect_value(t, args[len(args) - 2], "--model")
	for arg in args { testing.expect(t, arg != "--effort") }

	// Medium: fixed vector, model pair, then exactly one effort pair.
	h = Handle{exe = exe, effort = .Medium, model = "m1"}
	v, err = build_argv(&h, "m1", a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	args = collect(v)
	testing.expect_value(t, len(args), 1 + len(FIXED_ARGS) + 4)
	n := len(args)
	testing.expect_value(t, args[n - 4], "--model")
	testing.expect_value(t, args[n - 3], "m1")
	testing.expect_value(t, args[n - 2], "--effort")
	testing.expect_value(t, args[n - 1], "medium")
	effort_flags := 0
	for arg in args { if arg == "--effort" { effort_flags += 1 } }
	testing.expect_value(t, effort_flags, 1)
	for arg, i in FIXED_ARGS { testing.expect_value(t, args[i + 1], arg) }

	// Medium never builds with a differing, empty or any other model.
	for model in ([?]string{"", "m2"}) {
		_, err = build_argv(&h, model, a)
		testing.expectf(t, err.kind == .InvalidParams, "model %q: %v", model, err.kind)
	}
	// A handle can never carry another effort into argv.
	h = Handle{exe = exe, effort = .High, model = "m1"}
	_, err = build_argv(&h, "m1", a)
	testing.expect_value(t, err.kind, agent.Error_Kind.UnsupportedCapability)
}

@(test)
medium_open_budget_is_exact_at_the_byte_limit :: proc(t: ^testing.T) {
	model := "claude-test-1"
	// PATH is the only entry: terminator + "PATH=" value NUL + pointer.
	fixed := size_of(cstring) + len("PATH") + 1 + 1 + size_of(cstring)
	max_value := process.ARG_ENV_BYTES_LIMIT - argv_storage_bytes(len(EXE), len(model), true) - fixed
	for over in 0 ..= 1 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cfg := base_config()
		cfg.model = model
		cfg.effort = .Medium
		cfg.env = []agent.Env_Entry{{"PATH", strings.repeat("a", max_value + over, context.temp_allocator)}}
		h, err := open_with(cfg, a)
		if over == 0 {
			testing.expect_value(t, err.kind, agent.Error_Kind.None)
			testing.expect(t, h != nil)
		} else {
			testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
			testing.expect(t, h == nil)
		}
	}
}

@(test)
medium_turn_rejects_conflicting_override_before_any_launch :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	cfg := base_config()
	cfg.model = "claude-test-1"
	cfg.effort = .Medium
	drv := driver(nil)
	handle, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	_, perr := drv.prompt(handle, agent.Turn_Input{prompt = "x", model_override = "other"}, 1, agent.Event_Sink{}, agent.Cancel{}, a)
	testing.expect_value(t, perr.kind, agent.Error_Kind.InvalidParams)
	testing.expect(t, !perr.unknown_outcome)
	_ = drv.close(handle, a)
}
