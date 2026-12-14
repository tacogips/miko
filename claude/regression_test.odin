package claude

// Minimized regressions for the round-1 review (claude/review.md, findings
// 1-7). Each test is the smallest input that reproduced the defect. Process-
// level regressions (held pipe tail) live in process_test.odin.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"

// --- finding 1: Closed is absorbing ------------------------------------------------

@(test)
r2_closed_session_is_absorbing_and_never_retries :: proc(t: ^testing.T) {
	// The exact trace Quint found: transient setup failure, finish, close, retry.
	l, ok := run_ops_r2({.Init, .Setup_Fail, .Finish, .Close})
	testing.expect(t, ok)
	testing.expect(t, l.phase == .Closed && !l.retryable && l.closes == 1)
	_, ok = run_ops_r2({.Init, .Setup_Fail, .Finish, .Close, .Retry})
	testing.expect(t, !ok)

	// Every operation other than Init is disabled and leaves state untouched.
	for op in Life_Op {
		if op == .Init {
			continue
		}
		next := l
		testing.expectf(t, !life_step(&next, op), "%v enabled in Closed", op)
		testing.expect(t, next == l)
	}
	// Init (a fresh model instance) is the only way out.
	testing.expect(t, life_step(&l, .Init) && l.phase == .Ready)
}

@(private = "file")
run_ops_r2 :: proc(ops: []Life_Op) -> (l: Life, ok: bool) {
	for op in ops {
		if !life_step(&l, op) || !life_safe(&l) {
			return l, false
		}
	}
	return l, true
}

// --- finding 2: preflight before allocation --------------------------------------------

Count_Alloc :: struct {
	inner:  mem.Allocator,
	allocs: int,
}

count_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^Count_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		c.allocs += 1
	}
	return c.inner.procedure(c.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
r2_open_preflights_storage_before_any_allocation :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	count := Count_Alloc{inner = mem.dynamic_arena_allocator(&arena)}
	a := mem.Allocator{procedure = count_alloc_proc, data = &count}

	exe := "/usr/bin/true"
	open :: proc(cfg: agent.Session_Config, a: mem.Allocator) -> (rawptr, agent.Agent_Error) {
		drv := driver(nil)
		return drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	}

	// PATH is the only entry, so environment storage is
	// terminator + "PATH=" value NUL + pointer.
	fixed := size_of(cstring) + len("PATH") + 1 + 1 + size_of(cstring)
	max_value := ARG_ENV_BYTES_LIMIT - argv_storage_bytes(len(exe), MODEL_MAX_BYTES) - fixed

	{
		cfg := agent.default_config(.ClaudeCode)
		cfg.executable = exe
		cfg.working_dir = "/tmp"
		cfg.env = []agent.Env_Entry{{"PATH", strings.repeat("a", max_value, context.temp_allocator)}}
		h, err := open(cfg, a)
		testing.expect_value(t, err.kind, agent.Error_Kind.None) // exactly at the limit
		testing.expect(t, h != nil)
	}

	count.allocs = 0
	{
		cfg := agent.default_config(.ClaudeCode)
		cfg.executable = exe
		cfg.working_dir = "/tmp"
		cfg.env = []agent.Env_Entry{{"PATH", strings.repeat("a", max_value + 1, context.temp_allocator)}}
		h, err := open(cfg, a)
		testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams) // one byte over
		testing.expect(t, h == nil)
		testing.expect_value(t, count.allocs, 0)
	}

	// Oversized env value, executable, working directory and instructions are
	// all refused without a single scratch allocation.
	big := strings.repeat("x", 3_000_000, context.temp_allocator)
	cases := [?]struct {
		name: string,
		edit: proc(cfg: ^agent.Session_Config, big: string),
	}{
		{"HOME", proc(cfg: ^agent.Session_Config, big: string) {
			cfg.env[1] = {"HOME", big}
		}},
		{"executable", proc(cfg: ^agent.Session_Config, big: string) {
			cfg.executable = strings.concatenate({"/", big}, context.temp_allocator)
		}},
		{"working_dir", proc(cfg: ^agent.Session_Config, big: string) {
			cfg.working_dir = strings.concatenate({"/", big}, context.temp_allocator)
		}},
		{"system_prompt", proc(cfg: ^agent.Session_Config, big: string) {
			cfg.system_prompt = big
		}},
	}
	for tc in cases {
		count.allocs = 0
		cfg := agent.default_config(.ClaudeCode)
		cfg.executable = exe
		cfg.working_dir = "/tmp"
		env := [2]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}, {}}
		cfg.env = env[:1]
		if tc.name == "HOME" {cfg.env = env[:]}
		tc.edit(&cfg, big)
		h, err := open(cfg, a)
		testing.expectf(t, err.kind == .InvalidParams, "%s: %v", tc.name, err.kind)
		testing.expectf(t, h == nil && count.allocs == 0, "%s: allocated %d times", tc.name, count.allocs)
	}
}

@(test)
r2_open_rejects_a_working_directory_that_is_not_a_directory :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	cfg := agent.default_config(.ClaudeCode)
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/usr/bin/true" // executable regular file: X_OK passes, ENOTDIR at spawn
	cfg.env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	drv := driver(nil)
	h, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
	testing.expect(t, h == nil)
}

// --- finding 4: cancellation is synchronized with delivery -----------------------------

@(private = "file")
Flip :: struct {
	flag:   bool,
	on:     agent.Event_Kind, // set the flag when this kind is delivered
	events: [dynamic]agent.Event_Kind,
}

@(private = "file")
flip_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	f := (^Flip)(ctx)
	append(&f.events, ev.kind)
	if ev.kind == f.on {
		f.flag = true
	}
	return true // the sink never refuses: only the token changes
}

@(private = "file")
flip_cancel :: proc(ctx: rawptr) -> bool {
	return (^Flip)(ctx).flag
}

@(private = "file")
flip_attach :: proc(d: ^DCase, f: ^Flip) {
	d.run.sink = agent.Event_Sink{ctx = f, emit = flip_emit}
	d.run.cancel = agent.Cancel{ctx = f, requested = flip_cancel}
}

@(test)
r2_cancel_inside_a_coalesced_chunk_stops_delivery :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	f := Flip{on = .TextDelta}
	defer delete(f.events)
	flip_attach(&d, &f)
	// Two deltas and a tool block in ONE chunk; the first delta trips the token.
	feed_string(&d,
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}` + "\n" +
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"b"}}}` + "\n" +
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}` + "\n")
	testing.expect(t, d.run.failed)
	testing.expect_value(t, d.run.failure.kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, len(f.events), 1) // no second delta, no PermissionDenied
	testing.expect(t, d.run.life.cancelled)
	testing.expect(t, d.run.life.sealed)
}

@(test)
r2_cancel_observed_before_the_callback_delivers_nothing :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	f := Flip{on = .Usage, flag = true}
	defer delete(f.events)
	flip_attach(&d, &f)
	feed_string(&d, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}` + "\n")
	testing.expect_value(t, len(f.events), 0)
	testing.expect_value(t, d.run.failure.kind, agent.Error_Kind.Cancelled)
}

@(test)
r2_cancel_after_the_final_snapshot_is_recorded_in_the_lifecycle :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	f := Flip{on = .ResponseSnapshot}
	defer delete(f.events)
	flip_attach(&d, &f)
	feed_string(&d, `{"type":"result","subtype":"success","is_error":false,"result":"x"}` + "\n")
	testing.expect(t, d.run.result_seen && !d.run.failed)
	// A clean, reaped child: everything but the late cancellation says success.
	for op in ([?]Life_Op{.Exit_Ok, .Close_Pipes, .Kill, .Reap}) {
		life_apply(d.run, op)
	}
	d.run.exited = true
	d.run.reaped_ok = true
	d.run.write_done = true
	testing.expect_value(t, d.run.life.phase, Phase.Reaped)

	_, err := decide(d.run)
	testing.expect_value(t, err.kind, agent.Error_Kind.Cancelled)
	testing.expect(t, d.run.life.cancelled)
	testing.expect(t, !d.run.life.success)
	testing.expect(t, life_safe(&d.run.life))
	testing.expect_value(t, d.run.life_rejects, 0) // no operation was silently refused
}

// --- finding 5: wiping -----------------------------------------------------------------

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

@(test)
r2_close_wipes_the_instructions :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	cfg := agent.default_config(.ClaudeCode)
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/tmp"
	cfg.env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	cfg.system_prompt = "do-not-leak-these-instructions"
	drv := driver(nil)
	raw, err := drv.open(drv.ctx, cfg, agent.Cancel{}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	h := (^Handle)(raw)
	view := h.system_prompt
	testing.expect_value(t, view, "do-not-leak-these-instructions")
	testing.expect_value(t, drv.close(raw, a).kind, agent.Error_Kind.None)
	for b in transmute([]u8)view {
		testing.expect(t, b == 0)
	}
	testing.expect_value(t, h.system_prompt, "")
}

@(test)
r2_request_is_one_exact_allocation_with_no_stray_copy :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	count := Count_Alloc{inner = mem.dynamic_arena_allocator(&arena)}
	a := mem.Allocator{procedure = count_alloc_proc, data = &count}
	// Control bytes expand sixfold: the worst case for sizing.
	h := Handle{limits = Limits{1000, 100, 100, 1 << 20, 1 << 22}, system_prompt = "\x01\x02 sys \"q\""}
	req, err := build_request(&h, agent.Turn_Input{prompt = "\x01\x1f\t\n é \\"}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.None)
	testing.expect_value(t, count.allocs, 1) // no instructions copy, no growth
	testing.expect(t, len(req) > 0 && req[len(req) - 1] == '\n')

	// A rejected request allocates nothing at all.
	count.allocs = 0
	tiny := Handle{limits = Limits{1000, 100, 100, 32, 64}}
	_, err = build_request(&tiny, agent.Turn_Input{prompt = "x \x01\x01\x01\x01\x01"}, a)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
	testing.expect_value(t, count.allocs, 0)
}

// --- finding 6: strict field types -------------------------------------------------------

@(private = "file")
r2_expect_code :: proc(t: ^testing.T, input: string, code: i64) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	feed_string(&d, input)
	testing.expectf(t, d.run.failed, "%q accepted", input)
	testing.expectf(t, d.run.failure.kind == .Protocol && d.run.failure.code == code,
		"%q: got %v/%d, want Protocol/%d", input, d.run.failure.kind, d.run.failure.code, code)
}

@(private = "file")
r2_expect_clean :: proc(t: ^testing.T, input: string) {
	d: DCase
	dcase_init(&d, 4096, 65536)
	defer dcase_destroy(&d)
	feed_string(&d, input)
	testing.expectf(t, !d.run.failed, "%q rejected: %v/%d", input, d.run.failure.kind, d.run.failure.code)
}

@(test)
r2_recognized_fields_of_the_wrong_type_are_protocol_failures :: proc(t: ^testing.T) {
	res :: `{"type":"result","subtype":"success","is_error":false,"result":"x"`
	// Result frame.
	r2_expect_code(t, res + `,"permission_denials":{"tool":"Bash"}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, res + `,"permission_denials":true}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, res + `,"usage":[]}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"usage":{"output_tokens":1,"output_tokens_details":"x"}}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"modelUsage":[]}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"modelUsage":{"m":5}}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"modelUsage":{"m":{"contextWindow":"1"}}}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"modelUsage":{"m":{"contextWindow":-3}}}` + "\n", P_USAGE)
	r2_expect_code(t, res + `,"total_cost_usd":"1"}` + "\n", P_USAGE)
	// system / stream_event / assistant / user frames.
	r2_expect_code(t, `{"type":"system","subtype":7}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"stream_event","event":{"type":3}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"stream_event","event":{"type":"content_block_start","content_block":"x"}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":9}}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":false}}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"assistant","message":{"content":{}}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"assistant","message":{"content":["x"]}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"assistant","message":{"content":[{"text":"x"}]}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"assistant","message":{"content":[],"usage":"x"}}` + "\n", P_USAGE)
	r2_expect_code(t, `{"type":"assistant","parent_tool_use_id":5,"message":{"content":[]}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"user","message":{"content":{}}}` + "\n", P_BAD_FIELD)
	r2_expect_code(t, `{"type":"user","message":[]}` + "\n", P_BAD_FIELD)

	// Null means absent for optional fields; a plain string user message is fine.
	r2_expect_clean(t, res + `,"permission_denials":null,"usage":null,"modelUsage":null,"total_cost_usd":null}` + "\n")
	r2_expect_clean(t, res + `,"permission_denials":[]}` + "\n")
	r2_expect_clean(t, `{"type":"user","message":{"content":"echo"}}` + "\n")
	r2_expect_clean(t, `{"type":"assistant","message":{"content":[],"usage":null}}` + "\n")
}

@(test)
r2_empty_assistant_content_is_clean :: proc(t: ^testing.T) {
	// The path that used to ignore the allocator error: an empty array.
	r2_expect_clean(t, `{"type":"assistant","message":{"content":[]}}` + "\n")
}
