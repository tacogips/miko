package agent

// Shared test fixtures: a failing allocator over a tracking allocator, an event
// recorder and a scriptable cancellation source. Nothing here touches I/O.

import "core:mem"
import "core:strings"
import "core:testing"

// --- allocation ----------------------------------------------------------------------

Fail_Alloc :: struct {
	backing:   mem.Allocator,
	fail_from: int, // every allocation after this many succeeds-count fails; -1 never fails
	count:     int,
}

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
		if f.fail_from >= 0 && f.count > f.fail_from {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Leak_Guard :: struct {
	track: mem.Tracking_Allocator,
	fail:  Fail_Alloc,
}

leak_begin :: proc(g: ^Leak_Guard, fail_from: int = -1) -> mem.Allocator {
	mem.tracking_allocator_init(&g.track, context.allocator)
	g.fail = Fail_Alloc {
		backing   = mem.tracking_allocator(&g.track),
		fail_from = fail_from,
	}
	return mem.Allocator{procedure = fail_alloc_proc, data = &g.fail}
}

leak_end :: proc(t: ^testing.T, g: ^Leak_Guard, what: string) {
	testing.expectf(t, len(g.track.allocation_map) == 0, "%s: %d leaked allocations", what, len(g.track.allocation_map))
	testing.expectf(t, len(g.track.bad_free_array) == 0, "%s: %d bad frees", what, len(g.track.bad_free_array))
	mem.tracking_allocator_destroy(&g.track)
}

// --- events --------------------------------------------------------------------------

Recorder :: struct {
	kinds:   [dynamic]Event_Kind,
	texts:   [dynamic]string,
	usages:  [dynamic]Usage,
	stop_at: int, // the emit that makes this many events returns false; -1 never
}

rec_init :: proc(r: ^Recorder, stop_at: int = -1) {
	r^ = Recorder {
		stop_at = stop_at,
	}
}

rec_emit :: proc(ctx: rawptr, e: Event) -> bool {
	r := (^Recorder)(ctx)
	append(&r.kinds, e.kind)
	append(&r.texts, strings.clone(e.text))
	append(&r.usages, e.usage)
	return r.stop_at < 0 || len(r.kinds) < r.stop_at
}

rec_sink :: proc(r: ^Recorder) -> Event_Sink {
	return Event_Sink{ctx = r, emit = rec_emit}
}

rec_free :: proc(r: ^Recorder) {
	for s in r.texts {
		delete(s)
	}
	delete(r.kinds)
	delete(r.texts)
	delete(r.usages)
}

// Concatenation of the texts of the chosen kinds, on the temp allocator.
rec_join :: proc(r: ^Recorder, kinds: bit_set[Event_Kind]) -> string {
	b := strings.builder_make(context.temp_allocator)
	for k, i in r.kinds {
		if k in kinds {
			strings.write_string(&b, r.texts[i])
		}
	}
	return strings.to_string(b)
}

rec_count :: proc(r: ^Recorder, kind: Event_Kind) -> int {
	n := 0
	for k in r.kinds {
		if k == kind {
			n += 1
		}
	}
	return n
}

// --- cancellation --------------------------------------------------------------------

Cancel_Flag :: struct {
	set:        bool,
	trip_after: int, // polls beyond this count report cancellation; -1 never
	polls:      int,
}

flag_requested :: proc(ctx: rawptr) -> bool {
	f := (^Cancel_Flag)(ctx)
	f.polls += 1
	return f.set || (f.trip_after >= 0 && f.polls > f.trip_after)
}

flag_cancel :: proc(f: ^Cancel_Flag) -> Cancel {
	return Cancel{ctx = f, requested = flag_requested}
}

// --- script builders -----------------------------------------------------------------

st_emit :: proc(kind: Event_Kind, text: string) -> Script_Step {
	return Script_Step{kind = .Emit, event = Event{kind = kind, text = text}}
}

st_usage :: proc(u: Usage) -> Script_Step {
	return Script_Step{kind = .Emit, event = Event{kind = .Usage, usage = u}}
}

st_fail :: proc(e: Agent_Error) -> Script_Step {
	return Script_Step{kind = .Fail, err = e}
}

st_finish :: proc(r: Turn_Result) -> Script_Step {
	return Script_Step{kind = .Finish, result = r}
}

st_delay :: proc(ms: u64) -> Script_Step {
	return Script_Step{kind = .Delay, delay_ms = ms}
}

TRANSIENT :: Agent_Error {
	kind      = .Transport,
	code      = 503,
	message   = "busy",
	retryable = true,
}

simple_input :: proc() -> Turn_Input {
	return Turn_Input{prompt = "hello"}
}

// Runs a script through the production core with no host cancellation.
run_scripted :: proc(
	script: ^Script,
	config: Session_Config,
	r: ^Recorder,
	cancel: Cancel,
	a: mem.Allocator,
	input: Turn_Input = {prompt = "hello"},
) -> Outcome {
	return run_turn(scripted_driver(script), config, input, rec_sink(r), cancel, a)
}

// Expected virtual wait for `n` retries under a raw policy, computed independently
// of production code (plain widening arithmetic).
expected_wait_total :: proc(p: Retry_Policy, retries: int) -> u64 {
	initial := min(u64(60000), p.initial_delay_ms)
	maximum := min(u64(60000), p.max_delay_ms)
	if maximum < initial {
		maximum = initial
	}
	total: u64 = 0
	d := initial
	for _ in 0 ..< retries {
		total += d
		d = d * 2
		if d > maximum {
			d = maximum
		}
	}
	return total
}
