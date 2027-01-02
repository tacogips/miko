package claude

// Allocation-failure tests. A sticky failing allocator makes every allocation
// from the Nth one onward fail, for every N until the operation completes
// without ever hitting a failure. Each run must either match the reference
// exactly or fail closed with .OutOfMemory, and cleanup must stay possible
// without allocating.

import "core:mem"
import "core:testing"

import "../agent"
import "../wire"

@(private = "file")
Fail_Alloc :: struct {
	inner:    mem.Allocator,
	count:    int,
	fail_at:  int, // 1-based index of the first failing allocation; 0 never
	failures: int,
}

@(private = "file")
fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.fail_at > 0 && f.count >= f.fail_at {
			f.failures += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
fail_allocator :: proc(f: ^Fail_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = fail_alloc_proc, data = f}
}

@(private = "file")
ACase :: struct {
	backing: mem.Dynamic_Arena, // owns every byte the failing allocator hands out
	setup:   mem.Dynamic_Arena, // unfailing storage for the Run itself
	fail:    Fail_Alloc,
	h:       Handle,
	col:     Collector,
	run:     ^Run,
}

@(private = "file")
acase_init :: proc(c: ^ACase, fail_at: int) {
	mem.dynamic_arena_init(&c.backing)
	mem.dynamic_arena_init(&c.setup)
	c.fail = Fail_Alloc{inner = mem.dynamic_arena_allocator(&c.backing), fail_at = fail_at}
	fa := fail_allocator(&c.fail)
	good := mem.dynamic_arena_allocator(&c.setup)
	c.h.limits = Limits{1000, 100, 100, 4096, 65536}
	r := new(Run, good)
	c.h.accept_unproven = true
	r.h = &c.h
	r.scratch = fa
	r.sink = collector_sink(&c.col)
	r.selected_model = "claude-test-1"
	r.frame = make([dynamic]u8, 0, 0, fa)
	r.text = make([dynamic]u8, 0, 0, fa)
	r.snap = make([dynamic]u8, 0, 0, fa)
	wire.wipe_arena_init(&r.arena, fa)
	r.arena_alloc = wire.wipe_arena_allocator(&r.arena)
	life_apply(r, .Init)
	life_apply(r, .Spawn)
	life_apply(r, .Write)
	life_apply(r, .Submit_Done)
	c.run = r
}

@(private = "file")
acase_destroy :: proc(c: ^ACase) {
	collector_destroy(&c.col)
	mem.dynamic_arena_destroy(&c.setup)
	mem.dynamic_arena_destroy(&c.backing)
}

@(private = "file")
RESULT_TEXT_STREAM :: `{"type":"system","subtype":"init","session_id":"sess","model":"claude-test-1"}` + "\n" +
	`{"type":"stream_event","session_id":"sess","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hel"}}}` + "\n" +
	`{"type":"stream_event","session_id":"sess","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hmm"}}}` + "\n" +
	`{"type":"stream_event","session_id":"sess","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"lo"}}}` + "\n" +
	`{"type":"result","subtype":"success","is_error":false,"session_id":"sess","result":"Hello","stop_reason":"end_turn","usage":{"input_tokens":1,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":9}}}` + "\n"

@(private = "file")
sweep_stream :: proc(t: ^testing.T, name: string, stream: string) {
	ref: DCase
	dcase_init(&ref, 4096, 65536)
	defer dcase_destroy(&ref)
	feed(ref.run, transmute([]u8)stream)
	testing.expectf(t, !ref.run.failed, "%s: reference failed", name)

	saw_failure, saw_clean := false, false
	for n in 1 ..= 800 {
		c: ACase
		acase_init(&c, n)
		feed(c.run, transmute([]u8)stream)
		r := c.run

		// Whatever was delivered is an exact prefix of the reference events.
		testing.expectf(t, len(c.col.events) <= len(ref.col.events), "%s n=%d: extra events", name, n)
		for i in 0 ..< min(len(c.col.events), len(ref.col.events)) {
			ea, eb := c.col.events[i], ref.col.events[i]
			testing.expectf(t, ea.kind == eb.kind && ea.text == eb.text && ea.usage == eb.usage, "%s n=%d: event %d diverged", name, n, i)
		}

		if r.failed {
			saw_failure = true
			testing.expectf(t, r.failure.kind == .OutOfMemory, "%s n=%d: failed as %v/%d, want OutOfMemory", name, n, r.failure.kind, r.failure.code)
			testing.expectf(t, r.life.sealed && life_safe(&r.life), "%s n=%d: lifecycle unsafe after OOM", name, n)
			// Cleanup is pure state: the stop path needs no allocation.
			before := c.fail.count
			life_apply(r, .Term)
			testing.expect_value(t, c.fail.count, before)
		} else {
			// A swallowed failure must not have changed any observable result.
			testing.expectf(t, r.result_seen, "%s n=%d: no failure but no result", name, n)
			testing.expectf(t, r.result_text == ref.run.result_text, "%s n=%d: result text", name, n)
			testing.expectf(t, r.session_id == ref.run.session_id, "%s n=%d: session id", name, n)
			testing.expectf(t, r.final_usage == ref.run.final_usage, "%s n=%d: usage", name, n)
			testing.expectf(t, len(c.col.events) == len(ref.col.events), "%s n=%d: events missing", name, n)
			if c.fail.failures == 0 {
				saw_clean = true
			}
		}
		clean := c.fail.failures == 0
		acase_destroy(&c)
		if clean {
			break
		}
	}
	testing.expectf(t, saw_failure, "%s: the sweep never injected a failure", name)
	testing.expectf(t, saw_clean, "%s: the sweep never reached an allocation-free-failure run", name)
}

@(test)
alloc_interpreter_fails_closed_on_every_allocation :: proc(t: ^testing.T) {
	sweep_stream(t, "normal", NORMAL)
	sweep_stream(t, "result text", RESULT_TEXT_STREAM)
}

@(test)
alloc_request_encoding_fails_closed :: proc(t: ^testing.T) {
	good_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&good_arena)
	defer mem.dynamic_arena_destroy(&good_arena)
	good := mem.dynamic_arena_allocator(&good_arena)

	images := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJD"}}
	for cached in ([2]bool{false, true}) {
		for with_image in ([2]bool{false, true}) {
			for system in ([?]string{"", "be brief \"now\""}) {
				reference := Handle{limits = Limits{1000, 100, 100, 1 << 20, 1 << 22}, system_prompt = system}
				input := agent.Turn_Input{prompt = "prompt é \"q\"\n"}
				if cached { reference.scratch = good }
				if with_image { input.images = images[:] }
				ref, rerr := build_request(&reference, input, good)
				testing.expect_value(t, rerr.kind, agent.Error_Kind.None)

				reached_clean, saw_failure := false, false
				for n in 1 ..= 64 {
					backing: mem.Dynamic_Arena
					mem.dynamic_arena_init(&backing)
					f := Fail_Alloc{inner = mem.dynamic_arena_allocator(&backing), fail_at = n}
					a := fail_allocator(&f)
					h := Handle{limits = reference.limits, system_prompt = system}
					if cached { h.scratch = a }
					req, err := build_request(&h, input, a)
					#partial switch err.kind {
					case .None:
						// Success must be byte-identical: never a request that silently
						// lost its instructions block.
						testing.expectf(t, string(req) == string(ref), "n=%d system=%q: request differs from the reference", n, system)
					case .OutOfMemory:
						saw_failure = true
						testing.expect(t, h.request == nil)
						testing.expect(t, req == nil)
						testing.expect(t, !err.unknown_outcome && !err.retryable)
					case:
						testing.expectf(t, false, "n=%d: unexpected %v", n, err.kind)
					}
					done := f.failures == 0
					mem.dynamic_arena_destroy(&backing)
					if done {
						reached_clean = true
						break
					}
				}
				testing.expect(t, reached_clean && saw_failure)
			}
		}
	}
}

@(test)
alloc_open_fails_closed_without_leaking_a_handle :: proc(t: ^testing.T) {
	env := []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/tmp"
	cfg.env = env
	cfg.model = "claude-test-1"
	cfg.system_prompt = "be brief"

	reached_clean := false
	for n in 1 ..= 400 {
		backing: mem.Dynamic_Arena
		mem.dynamic_arena_init(&backing)
		f := Fail_Alloc{inner = mem.dynamic_arena_allocator(&backing), fail_at = n}
		fa := fail_allocator(&f)
		drv := driver(nil)
		h, err := drv.open(drv.ctx, cfg, agent.Cancel{}, fa)
		#partial switch err.kind {
		case .None:
			testing.expect(t, h != nil)
			// Close must not need to allocate and must succeed even when the
			// allocator is already failing.
			before := f.count
			cerr := drv.close(h, fa)
			testing.expect_value(t, cerr.kind, agent.Error_Kind.None)
			testing.expect_value(t, f.count, before)
		case .OutOfMemory:
			testing.expectf(t, h == nil, "n=%d: handle returned with OutOfMemory", n)
			testing.expect(t, !err.unknown_outcome && !err.retryable)
		case:
			testing.expectf(t, false, "n=%d: unexpected %v", n, err.kind)
		}
		done := f.failures == 0
		mem.dynamic_arena_destroy(&backing)
		if done {
			reached_clean = true
			break
		}
	}
	testing.expect(t, reached_clean)
}

// The Medium launch layout adds argv entries; open and argv construction must
// still fail closed on every allocation failure and close without allocating.
@(test)
alloc_open_medium_effort_fails_closed :: proc(t: ^testing.T) {
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	cfg.executable = "/usr/bin/true"
	cfg.working_dir = "/tmp"
	cfg.env = []agent.Env_Entry{{"PATH", "/usr/bin:/bin"}}
	cfg.model = "claude-test-1"
	cfg.effort = .Medium

	reached_clean := false
	for n in 1 ..= 400 {
		backing: mem.Dynamic_Arena
		mem.dynamic_arena_init(&backing)
		f := Fail_Alloc{inner = mem.dynamic_arena_allocator(&backing), fail_at = n}
		fa := fail_allocator(&f)
		drv := driver(nil)
		h, err := drv.open(drv.ctx, cfg, agent.Cancel{}, fa)
		#partial switch err.kind {
		case .None:
			before := f.count
			testing.expect_value(t, drv.close(h, fa).kind, agent.Error_Kind.None)
			testing.expect_value(t, f.count, before)
		case .OutOfMemory:
			testing.expectf(t, h == nil, "n=%d: handle returned with OutOfMemory", n)
		case:
			testing.expectf(t, false, "n=%d: unexpected %v", n, err.kind)
		}
		done := f.failures == 0
		mem.dynamic_arena_destroy(&backing)
		if done {
			reached_clean = true
			break
		}
	}
	testing.expect(t, reached_clean)
}

// A run that already holds its limits never grows its frame buffer past the
// cap, however many frames pass through it.
@(test)
alloc_frame_buffer_stays_bounded_over_many_frames :: proc(t: ^testing.T) {
	d: DCase
	dcase_init(&d, 256, 1 << 20)
	defer dcase_destroy(&d)
	line := `{"type":"keep_alive","pad":"` + "0123456789012345678901234567890123456789" + `"}` + "\n"
	peak := 0
	for _ in 0 ..< 2000 {
		feed(d.run, transmute([]u8)string(line))
		peak = max(peak, cap(d.run.frame))
	}
	testing.expect(t, !d.run.failed)
	// Capacity is independent of the number of frames; it only tracks the
	// longest line, which is far below the 1 MiB turn budget.
	testing.expectf(t, peak <= 4096, "frame buffer capacity grew to %d", peak)
}
