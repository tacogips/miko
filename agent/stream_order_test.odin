package agent

// Independent stream-order tests (round 2). They treat run_turn as a black box over
// the scripted driver and judge it with oracles written here, never with production
// scrubbing code:
//   * archived minimized regressions (tests/stream_order.tsv)
//   * seeded partition/interleave properties: no split-secret disclosure, exact
//     per-channel text, exact answer, ordered delivery across channels
//   * cancellation: no sink emission after the sink or token stops the turn
//   * wait, validation and machine-precedence gaps from the round 1 review
// A failing property prints a script in the tsv mini-language so it can be
// minimized by hand and archived as a row.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

REGRESSION_PATH :: #directory + "tests/stream_order.tsv"

@(private = "file")
STREAM_ENV := [1]Env_Entry{{"MY_API_KEY", SECRET_VALUE}}

@(private = "file")
secret_config :: proc() -> Session_Config {
	c := default_config(.OpenAi)
	c.env = STREAM_ENV[:]
	return c
}

@(private = "file")
leaks :: proc(text: string) -> bool {
	return strings.contains(text, SECRET_VALUE)
}

// Adjacent markers are one run: a whole-text scrub merges back-to-back secrets, while a
// stream cut between them (a held prefix, an interleaved event) emits two markers.
// Comparing after collapsing runs makes the check independent of where cuts fall. The
// corpus never contains the marker text itself.
@(private = "file")
collapse_markers :: proc(s: string) -> string {
	cur := s
	for {
		next, _ := strings.replace_all(cur, REDACTED_MARKER + REDACTED_MARKER, REDACTED_MARKER, context.temp_allocator)
		if len(next) == len(cur) {
			return cur
		}
		cur = next
	}
}

// Independent oracle: every occurrence of the secret becomes a marker, adjacent
// markers merged. The secret has no self-overlap, so left-to-right replacement is exact.
@(private = "file")
oracle_scrub :: proc(s: string) -> string {
	replaced, _ := strings.replace_all(s, SECRET_VALUE, REDACTED_MARKER, context.temp_allocator)
	return collapse_markers(replaced)
}

// --- mini-language -----------------------------------------------------------------

@(private = "file")
kind_code :: proc(k: Event_Kind) -> u8 {
	switch k {
	case .TextDelta:
		return 'T'
	case .ThinkingDelta:
		return 'K'
	case .ResponseSnapshot:
		return 'S'
	case .Warning:
		return 'W'
	case .PermissionDenied:
		return 'D'
	case .Usage:
		return 'U'
	}
	return '?'
}

@(private = "file")
render_events :: proc(r: ^Recorder) -> string {
	if len(r.kinds) == 0 {
		return "~"
	}
	b := strings.builder_make(context.temp_allocator)
	for k, i in r.kinds {
		if i > 0 {
			strings.write_byte(&b, '|')
		}
		strings.write_byte(&b, kind_code(k))
		strings.write_byte(&b, ':')
		if k == .Usage {
			strings.write_u64(&b, r.usages[i].input_tokens)
		} else {
			strings.write_string(&b, r.texts[i])
		}
	}
	return strings.to_string(b)
}

// Text of a script in the mini-language, for failure reports.
@(private = "file")
spec_of :: proc(steps: []Script_Step) -> string {
	b := strings.builder_make(context.temp_allocator)
	for s, i in steps {
		if i > 0 {
			strings.write_byte(&b, '|')
		}
		switch s.kind {
		case .Emit:
			strings.write_byte(&b, kind_code(s.event.kind))
			strings.write_byte(&b, ':')
			if s.event.kind == .Usage {
				strings.write_u64(&b, s.event.usage.input_tokens)
			} else {
				strings.write_string(&b, s.event.text)
			}
		case .Finish:
			strings.write_string(&b, "F:")
			strings.write_string(&b, s.result.result_text)
		case .Fail:
			strings.write_string(&b, "E:")
		case .Delay:
			strings.write_string(&b, "L:")
		}
	}
	return strings.to_string(b)
}

@(private = "file")
parse_steps :: proc(spec: string, steps: ^[dynamic]Script_Step) -> bool {
	for tok in strings.split(spec, "|", context.temp_allocator) {
		if len(tok) < 2 || tok[1] != ':' {
			return false
		}
		body := tok[2:]
		switch tok[0] {
		case 'T':
			append(steps, st_emit(.TextDelta, body))
		case 'K':
			append(steps, st_emit(.ThinkingDelta, body))
		case 'S':
			append(steps, st_emit(.ResponseSnapshot, body))
		case 'W':
			append(steps, st_emit(.Warning, body))
		case 'D':
			append(steps, st_emit(.PermissionDenied, body))
		case 'U':
			n, ok := strconv.parse_u64(body)
			if !ok {
				return false
			}
			append(steps, st_usage(Usage{present = {.Input}, input_tokens = n}))
		case 'F':
			append(steps, st_finish(Turn_Result{result_text = body}))
		case 'E':
			append(steps, st_fail(Agent_Error{kind = .Process, message = "died"}))
		case:
			return false
		}
	}
	return true
}

// --- archived regressions --------------------------------------------------------

@(private = "file")
check_row :: proc(t: ^testing.T, cols: []string) {
	name := cols[0]
	steps: [dynamic]Script_Step
	defer delete(steps)
	if !testing.expectf(t, parse_steps(cols[1], &steps), "%s: unparsable steps %q", name, cols[1]) {
		return
	}
	flag := Cancel_Flag {
		trip_after = -1,
	}
	if cols[2] != "-" {
		n, ok := strconv.parse_int(strings.trim_prefix(cols[2], "trip:"))
		if !testing.expectf(t, ok, "%s: bad cancel column %q", name, cols[2]) {
			return
		}
		flag.trip_after = n
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	defer rec_free(&r)
	g: Leak_Guard
	a := leak_begin(&g)
	out := run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(&r), flag_cancel(&flag), a)

	got := render_events(&r)
	testing.expectf(t, got == cols[3], "%s: events %q, want %q", name, got, cols[3])
	for s in r.texts {
		testing.expectf(t, !leaks(s), "%s: event exposes the secret: %q", name, s)
	}
	if strings.has_prefix(cols[4], "ok:") {
		testing.expectf(t, out.err.kind == .None, "%s: error %v", name, out.err.kind)
		testing.expectf(t, out.result.result_text == cols[4][3:], "%s: result %q, want %q", name, out.result.result_text, cols[4][3:])
	} else {
		want := strings.trim_prefix(cols[4], "err:")
		kind := fmt.tprintf("%v", out.err.kind)
		testing.expectf(t, kind == want, "%s: error %s, want %s", name, kind, want)
		testing.expectf(t, out.result == Turn_Result{}, "%s: failure carries a result", name)
	}
	testing.expectf(t, script.closes == 1, "%s: closes %d", name, script.closes)
	free_outcome(&out, a)
	leak_end(t, &g, name)
}

@(test)
test_archived_stream_order_regressions :: proc(t: ^testing.T) {
	data, err := os.read_entire_file(REGRESSION_PATH, context.allocator)
	if !testing.expectf(t, err == nil, "cannot read %s: %v", REGRESSION_PATH, err) {
		return
	}
	defer delete(data)
	rows := 0
	for line in strings.split_lines(string(data), context.temp_allocator) {
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		cols := strings.split(line, "\t", context.temp_allocator)
		if !testing.expectf(t, len(cols) == 5, "row %q has %d columns", line, len(cols)) {
			continue
		}
		check_row(t, cols)
		rows += 1
	}
	testing.expectf(t, rows >= 16, "only %d archived rows", rows)
	free_all(context.temp_allocator)
}

// --- seeded generators -------------------------------------------------------------

@(private = "file")
Rng :: struct {
	s: u64,
}

@(private = "file")
rng_n :: proc(r: ^Rng, n: int) -> int {
	r.s = r.s * 6364136223846793005 + 1442695040888963407
	return int((r.s >> 33) % u64(n))
}

// Random cut of s into chunks; occasionally an empty chunk.
@(private = "file")
chunk_up :: proc(r: ^Rng, s: string) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	start := 0
	for i in 1 ..< len(s) {
		if rng_n(r, 3) == 0 {
			append(&out, s[start:i])
			start = i
			if rng_n(r, 12) == 0 {
				append(&out, "")
			}
		}
	}
	append(&out, s[start:])
	return out
}

@(private = "file")
CORPUS := [?]string {
	"sk-abcdef123456",
	"pre sk-abcdef123456 post",
	"sk-abc sk-abcdef123456",
	"ends sk-ab",
	"sk-abcdef12345",
	"ssk-abcdef123456",
	"plain words",
	"sk-sk-abcdef123456x",
	"sk-abcdef123456sk-abcdef123456",
	"x sk-",
}

@(private = "file")
Mixed :: struct {
	steps:     [dynamic]Script_Step,
	raw_text:  string,
	raw_think: string,
	warnings:  int,
	usages:    int,
	emits:     int,
}

// A random interleaving of text chunks, thinking chunks, warnings and usage events.
@(private = "file")
gen_mixed :: proc(r: ^Rng) -> Mixed {
	m: Mixed
	m.steps = make([dynamic]Script_Step, 0, 16, context.temp_allocator)
	m.raw_text = CORPUS[rng_n(r, len(CORPUS))]
	m.raw_think = CORPUS[rng_n(r, len(CORPUS))]
	tc := chunk_up(r, m.raw_text)
	kc := chunk_up(r, m.raw_think)
	i, j := 0, 0
	for i < len(tc) || j < len(kc) {
		switch rng_n(r, 6) {
		case 0:
			if rng_n(r, 2) == 0 {
				append(&m.steps, st_emit(.Warning, fmt.tprintf("w%d", m.warnings)))
				m.warnings += 1
			} else {
				append(&m.steps, st_usage(Usage{present = {.Input}, input_tokens = u64(m.usages)}))
				m.usages += 1
			}
		case 1, 2, 3:
			if i < len(tc) {
				append(&m.steps, st_emit(.TextDelta, tc[i]))
				i += 1
			}
		case:
			if j < len(kc) {
				append(&m.steps, st_emit(.ThinkingDelta, kc[j]))
				j += 1
			}
		}
	}
	m.emits = len(m.steps)
	append(&m.steps, st_finish({}))
	return m
}

// --- properties: partitions and interleavings -------------------------------------

@(test)
test_partition_interleave_never_discloses_and_keeps_text_exact :: proc(t: ^testing.T) {
	rng := Rng {
		s = 20261215,
	}
	for trial in 0 ..< 4000 {
		m := gen_mixed(&rng)
		script := Script {
			steps = m.steps[:],
		}
		r: Recorder
		rec_init(&r)
		g: Leak_Guard
		a := leak_begin(&g)
		out := run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(&r), Cancel{}, a)

		spec := spec_of(m.steps[:])
		want_text := oracle_scrub(m.raw_text)
		want_think := oracle_scrub(m.raw_think)
		got_text := rec_join(&r, {.TextDelta})
		got_think := rec_join(&r, {.ThinkingDelta})
		ok := out.err.kind == .None
		ok = ok && collapse_markers(got_text) == want_text && collapse_markers(got_think) == want_think
		ok = ok && out.result.result_text == want_text // one whole-text scrub: already merged
		for s in r.texts {
			ok = ok && !leaks(s)
		}
		ok = ok && !leaks(got_text) && !leaks(got_think)
		// Warnings and usage arrive complete and in driver order.
		w, u := 0, 0
		for k, idx in r.kinds {
			#partial switch k {
			case .Warning:
				ok = ok && r.texts[idx] == fmt.tprintf("w%d", w)
				w += 1
			case .Usage:
				ok = ok && r.usages[idx].input_tokens == u64(u)
				u += 1
			}
		}
		ok = ok && w == m.warnings && u == m.usages
		ok = ok && script.closes == 1
		if !testing.expectf(
			t,
			ok,
			"trial %d fails: err %v text %q (want %q) think %q (want %q) result %q spec %s",
			trial,
			out.err.kind,
			got_text,
			want_text,
			got_think,
			want_think,
			out.result.result_text,
			spec,
		) {
			free_outcome(&out, a)
			leak_end(t, &g, "partition failure")
			rec_free(&r)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, a)
		leak_end(t, &g, "partition")
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

// Alphabet that can hold secret prefixes but never completes the secret, so output
// equals input byte for byte and every output byte maps back to its arrival event.
@(private = "file")
PIECES := [?]string{"s", "k", "-", "a", "b", "x", "sk-", "sk-ab", "q", "sk-abc", "ssk"}

@(test)
test_delivery_follows_arrival_order_across_channels :: proc(t: ^testing.T) {
	rng := Rng {
		s = 77,
	}
	for trial in 0 ..< 4000 {
		steps := make([dynamic]Script_Step, 0, 16, context.temp_allocator)
		raw_t := strings.builder_make(context.temp_allocator)
		raw_k := strings.builder_make(context.temp_allocator)
		owner_t := make([dynamic]int, 0, 32, context.temp_allocator) // byte -> arrival event
		owner_k := make([dynamic]int, 0, 32, context.temp_allocator)
		n := 2 + rng_n(&rng, 11)
		for e in 0 ..< n {
			switch rng_n(&rng, 5) {
			case 0:
				if rng_n(&rng, 2) == 0 {
					append(&steps, st_emit(.Warning, fmt.tprintf("%d", e)))
				} else {
					append(&steps, st_usage(Usage{present = {.Input}, input_tokens = u64(e)}))
				}
			case 1, 2:
				piece := PIECES[rng_n(&rng, len(PIECES))]
				append(&steps, st_emit(.TextDelta, piece))
				strings.write_string(&raw_t, piece)
				for _ in 0 ..< len(piece) {
					append(&owner_t, e)
				}
			case:
				piece := PIECES[rng_n(&rng, len(PIECES))]
				append(&steps, st_emit(.ThinkingDelta, piece))
				strings.write_string(&raw_k, piece)
				for _ in 0 ..< len(piece) {
					append(&owner_k, e)
				}
			}
		}
		// Blank-safe: a final result guarantees success even if no text arrived.
		append(&steps, st_finish(Turn_Result{result_text = "done"}))

		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(&r), Cancel{}, context.allocator)

		ok := out.err.kind == .None
		off_t, off_k := 0, 0
		prev := -1
		why := ""
		text_t := strings.to_string(raw_t)
		text_k := strings.to_string(raw_k)
		for k, idx in r.kinds {
			first, last := -1, -1
			txt := r.texts[idx]
			#partial switch k {
			case .TextDelta:
				if len(txt) == 0 {
					continue
				}
				if off_t + len(txt) > len(text_t) || text_t[off_t:off_t + len(txt)] != txt {
					ok = false
					why = "text content"
				} else {
					first, last = owner_t[off_t], owner_t[off_t + len(txt) - 1]
					off_t += len(txt)
				}
			case .ThinkingDelta:
				if len(txt) == 0 {
					continue
				}
				if off_k + len(txt) > len(text_k) || text_k[off_k:off_k + len(txt)] != txt {
					ok = false
					why = "thinking content"
				} else {
					first, last = owner_k[off_k], owner_k[off_k + len(txt) - 1]
					off_k += len(txt)
				}
			case .Warning:
				v, vok := strconv.parse_int(txt)
				ok = ok && vok
				first, last = v, v
			case .Usage:
				first, last = int(r.usages[idx].input_tokens), int(r.usages[idx].input_tokens)
			}
			if !ok {
				break
			}
			if first < prev {
				ok = false
				why = "out of arrival order"
				break
			}
			prev = max(prev, last)
		}
		ok = ok && off_t == len(text_t) && off_k == len(text_k)
		if !testing.expectf(t, ok, "trial %d: %s; events %s; spec %s", trial, why, render_events(&r), spec_of(steps[:])) {
			free_outcome(&out, context.allocator)
			rec_free(&r)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, context.allocator)
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

@(test)
test_snapshot_then_deltas_partitioned_and_interleaved :: proc(t: ^testing.T) {
	rng := Rng {
		s = 424242,
	}
	for trial in 0 ..< 1500 {
		pre := CORPUS[rng_n(&rng, len(CORPUS))]
		snap := CORPUS[rng_n(&rng, len(CORPUS))]
		post := CORPUS[rng_n(&rng, len(CORPUS))]
		steps := make([dynamic]Script_Step, 0, 16, context.temp_allocator)
		for c in chunk_up(&rng, pre) {
			append(&steps, st_emit(.TextDelta, c))
			if rng_n(&rng, 3) == 0 {
				append(&steps, st_emit(.ThinkingDelta, "sk-ab"))
			}
		}
		append(&steps, st_emit(.ResponseSnapshot, snap))
		for c in chunk_up(&rng, post) {
			append(&steps, st_emit(.TextDelta, c))
			if rng_n(&rng, 3) == 0 {
				append(&steps, st_emit(.Warning, "w"))
			}
		}
		append(&steps, st_finish({}))
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(&r), Cancel{}, context.allocator)

		// A host rebuilds the answer: snapshots replace, deltas append.
		answer := strings.builder_make(context.temp_allocator)
		for k, i in r.kinds {
			#partial switch k {
			case .ResponseSnapshot:
				strings.builder_reset(&answer)
				strings.write_string(&answer, r.texts[i])
			case .TextDelta:
				strings.write_string(&answer, r.texts[i])
			}
		}
		want := oracle_scrub(strings.concatenate({snap, post}, context.temp_allocator))
		ok := out.err.kind == .None
		ok = ok && collapse_markers(strings.to_string(answer)) == want && out.result.result_text == want
		for s in r.texts {
			ok = ok && !leaks(s)
		}
		if !testing.expectf(
			t,
			ok,
			"trial %d: rebuilt %q result %q want %q spec %s",
			trial,
			strings.to_string(answer),
			out.result.result_text,
			want,
			spec_of(steps[:]),
		) {
			free_outcome(&out, context.allocator)
			rec_free(&r)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, context.allocator)
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

// --- cancellation -------------------------------------------------------------------

@(test)
test_false_sink_stops_all_later_emission_in_any_queue_state :: proc(t: ^testing.T) {
	rng := Rng {
		s = 9001,
	}
	for trial in 0 ..< 1500 {
		m := gen_mixed(&rng)
		stop := 1 + rng_n(&rng, 4)
		script := Script {
			steps = m.steps[:],
		}
		r: Recorder
		rec_init(&r, stop)
		g: Leak_Guard
		a := leak_begin(&g)
		out := run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(&r), Cancel{}, a)
		ok := len(r.kinds) <= stop
		ok = ok && (len(r.kinds) == stop) == (out.err.kind == .Cancelled)
		ok = ok && (out.err.kind == .Cancelled || out.err.kind == .None)
		ok = ok && script.closes == 1
		if out.err.kind == .Cancelled {
			ok = ok && out.result == Turn_Result{}
		}
		for s in r.texts {
			ok = ok && !leaks(s)
		}
		if !testing.expectf(t, ok, "trial %d stop %d: %d events, err %v, spec %s", trial, stop, len(r.kinds), out.err.kind, spec_of(m.steps[:])) {
			free_outcome(&out, a)
			leak_end(t, &g, "stop failure")
			rec_free(&r)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, a)
		leak_end(t, &g, "false sink")
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

// The sink itself trips the token after `trip_at` events and keeps returning true.
@(private = "file")
Trip_Sink :: struct {
	rec:     Recorder,
	flag:    ^Cancel_Flag,
	trip_at: int,
}

@(private = "file")
trip_emit :: proc(ctx: rawptr, e: Event) -> bool {
	s := (^Trip_Sink)(ctx)
	rec_emit(&s.rec, e)
	if len(s.rec.kinds) >= s.trip_at {
		s.flag.set = true
	}
	return true
}

@(test)
test_token_tripped_inside_sink_stops_later_emission :: proc(t: ^testing.T) {
	rng := Rng {
		s = 31337,
	}
	for trial in 0 ..< 1500 {
		m := gen_mixed(&rng)
		flag := Cancel_Flag {
			trip_after = -1,
		}
		ts := Trip_Sink {
			flag    = &flag,
			trip_at = 1 + rng_n(&rng, 4),
		}
		rec_init(&ts.rec)
		script := Script {
			steps = m.steps[:],
		}
		g: Leak_Guard
		a := leak_begin(&g)
		out := run_turn(
			scripted_driver(&script),
			secret_config(),
			simple_input(),
			Event_Sink{ctx = &ts, emit = trip_emit},
			flag_cancel(&flag),
			a,
		)
		ok := len(ts.rec.kinds) <= ts.trip_at
		ok = ok && (out.err.kind == .Cancelled || out.err.kind == .None)
		ok = ok && script.closes == 1
		if out.err.kind == .Cancelled {
			ok = ok && out.result == Turn_Result{}
		}
		for s in ts.rec.texts {
			ok = ok && !leaks(s)
		}
		if !testing.expectf(t, ok, "trial %d trip %d: %d events, err %v, spec %s", trial, ts.trip_at, len(ts.rec.kinds), out.err.kind, spec_of(m.steps[:])) {
			free_outcome(&out, a)
			leak_end(t, &g, "trip failure")
			rec_free(&ts.rec)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, a)
		leak_end(t, &g, "trip")
		rec_free(&ts.rec)
		free_all(context.temp_allocator)
	}
}

// Wraps the scripted prompt and trips the token as the prompt returns, so the first
// poll after it (before completion is committed) is the one that observes it. The
// Script is the first field so the handle (the script pointer) is also the context.
@(private = "file")
Late_Ctx :: struct {
	script: Script,
	flag:   ^Cancel_Flag,
}

@(private = "file")
late_prompt :: proc(
	handle: rawptr,
	input: Turn_Input,
	attempt: u32,
	sink: Event_Sink,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	result: Turn_Result,
	err: Agent_Error,
) {
	inner := scripted_driver(nil).prompt
	result, err = inner(handle, input, attempt, sink, cancel, scratch)
	(^Late_Ctx)(handle).flag.set = true
	return
}

// A token that trips as the prompt returns delivers nothing from the completion
// flush: the output is a prefix of the uncancelled run.
@(test)
test_late_token_emits_nothing_from_the_completion_flush :: proc(t: ^testing.T) {
	rng := Rng {
		s = 555,
	}
	for trial in 0 ..< 1000 {
		m := gen_mixed(&rng)

		full_script := Script {
			steps = m.steps[:],
		}
		fr: Recorder
		rec_init(&fr)
		full := run_turn(scripted_driver(&full_script), secret_config(), simple_input(), rec_sink(&fr), Cancel{}, context.allocator)

		flag := Cancel_Flag {
			trip_after = -1,
		}
		late := Late_Ctx {
			script = Script{steps = m.steps[:]},
			flag   = &flag,
		}
		script := &late.script
		d := scripted_driver(script)
		d.prompt = late_prompt
		r: Recorder
		rec_init(&r)
		out := run_turn(d, secret_config(), simple_input(), rec_sink(&r), flag_cancel(&flag), context.allocator)

		ok := out.err.kind == .Cancelled && out.result == Turn_Result{}
		ok = ok && len(r.kinds) <= len(fr.kinds)
		for i in 0 ..< min(len(r.kinds), len(fr.kinds)) {
			ok = ok && r.kinds[i] == fr.kinds[i] && r.texts[i] == fr.texts[i]
		}
		// Whatever the token let through is free of the secret and of any held tail.
		for s in r.texts {
			ok = ok && !leaks(s)
		}
		ok = ok && script.closes == 1
		// Held tails exist whenever the raw text ends in a secret prefix.
		if strings.has_suffix(m.raw_text, "sk-ab") || strings.has_suffix(m.raw_text, "sk-") {
			ok = ok && !strings.has_suffix(rec_join(&r, {.TextDelta}), "sk-ab")
		}
		if !testing.expectf(t, ok, "trial %d: err %v, %d of %d events, spec %s", trial, out.err.kind, len(r.kinds), len(fr.kinds), spec_of(m.steps[:])) {
			free_outcome(&out, context.allocator)
			free_outcome(&full, context.allocator)
			rec_free(&r)
			rec_free(&fr)
			free_all(context.temp_allocator)
			return
		}
		free_outcome(&out, context.allocator)
		free_outcome(&full, context.allocator)
		rec_free(&r)
		rec_free(&fr)
		free_all(context.temp_allocator)
	}
}

// --- allocation ---------------------------------------------------------------------

@(private = "file")
blocked_scenario :: proc(a: mem.Allocator, r: ^Recorder) -> Outcome {
	steps := [?]Script_Step {
		st_emit(.TextDelta, "see sk-abc"),
		st_emit(.ThinkingDelta, "sk-abc"),
		st_emit(.Warning, "w"),
		st_usage(Usage{present = {.Input}, input_tokens = 2}),
		st_emit(.ThinkingDelta, "def123456"),
		st_emit(.TextDelta, "def123456 tail sk-a"),
		st_finish({}),
	}
	script := Script {
		steps = steps[:],
	}
	return run_turn(scripted_driver(&script), secret_config(), simple_input(), rec_sink(r), Cancel{}, a)
}

@(test)
test_allocation_failure_sweep_over_a_blocked_queue :: proc(t: ^testing.T) {
	for fail_from in 0 ..< 200 {
		g: Leak_Guard
		a := leak_begin(&g, fail_from)
		r: Recorder
		rec_init(&r)
		out := blocked_scenario(a, &r)
		for s in r.texts {
			testing.expectf(t, !leaks(s), "fail_from %d: event exposes the secret", fail_from)
		}
		#partial switch out.err.kind {
		case .None:
			testing.expectf(t, out.result.result_text == "see [redacted] tail sk-a", "fail_from %d: result %q", fail_from, out.result.result_text)
		case .OutOfMemory, .Cancelled:
			testing.expectf(t, out.result == Turn_Result{}, "fail_from %d: failure carries a result", fail_from)
		case:
			testing.expectf(t, false, "fail_from %d: unexpected %v", fail_from, out.err.kind)
		}
		free_outcome(&out, a)
		leak_end(t, &g, "blocked sweep")
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

// --- the default cancellable wait ---------------------------------------------------

@(test)
test_default_local_wait_sleeps_then_retries :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_fail(TRANSIENT), st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	cfg := default_config(.Codex)
	cfg.retry = Retry_Policy{2, 15, 15}
	d := scripted_driver(&script)
	d.wait = nil // exercise the core's own sliced sleep
	r: Recorder
	rec_init(&r)
	defer rec_free(&r)
	start := time.tick_now()
	out := run_turn(d, cfg, simple_input(), rec_sink(&r), Cancel{}, context.allocator)
	elapsed := time.tick_since(start)
	defer free_outcome(&out, context.allocator)
	testing.expect_value(t, out.err.kind, Error_Kind.None)
	testing.expect_value(t, out.result.result_text, "ok")
	testing.expect_value(t, out.attempts, u32(2))
	testing.expect_value(t, script.prompts, 2)
	testing.expect_value(t, script.closes, 1)
	testing.expect_value(t, script.elapsed_ms, u64(0)) // the virtual wait hook was not used
	testing.expectf(t, elapsed >= 10 * time.Millisecond, "wait returned after %v", elapsed)
}

@(test)
test_default_local_wait_is_cancelled_between_slices :: proc(t: ^testing.T) {
	steps := [?]Script_Step{st_fail(TRANSIENT), st_finish(Turn_Result{result_text = "ok"})}
	script := Script {
		steps = steps[:],
	}
	cfg := default_config(.Codex)
	cfg.retry = Retry_Policy{2, 5000, 5000}
	d := scripted_driver(&script)
	d.wait = nil
	// Polls: before open, after open, loop top, after the failed prompt, first slice
	// start; the poll after one 10 ms slice trips.
	flag := Cancel_Flag {
		trip_after = 5,
	}
	r: Recorder
	rec_init(&r)
	defer rec_free(&r)
	start := time.tick_now()
	out := run_turn(d, cfg, simple_input(), rec_sink(&r), flag_cancel(&flag), context.allocator)
	elapsed := time.tick_since(start)
	defer free_outcome(&out, context.allocator)
	testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
	testing.expect_value(t, script.prompts, 1)
	testing.expect_value(t, script.closes, 1)
	testing.expect_value(t, script.cursor, 1)
	testing.expectf(t, elapsed < 2 * time.Second, "cancelled wait still slept %v", elapsed)
}

// --- remaining review gaps ----------------------------------------------------------

@(test)
test_whitespace_only_image_metadata_is_rejected :: proc(t: ^testing.T) {
	bad1 := []Image_Input{{mime_type = "  ", data_base64 = "AAAA"}}
	bad2 := []Image_Input{{mime_type = "image/png", data_base64 = " \t", local_path = "\n"}}
	bad3 := []Image_Input{{mime_type = "image/png", data_base64 = "", local_path = " "}}
	cases := [3][]Image_Input{bad1, bad2, bad3}
	for imgs, i in cases {
		steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator, Turn_Input{prompt = "x", images = imgs})
		testing.expectf(t, out.err.kind == .InvalidParams, "case %d: %v", i, out.err.kind)
		testing.expectf(t, script.opens == 0, "case %d: opened", i)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
	// A path alone, or data alone, is still accepted.
	good1 := []Image_Input{{mime_type = "image/png", local_path = "/tmp/a.png"}}
	good2 := []Image_Input{{mime_type = "image/png", data_base64 = "AAAA"}}
	ok_cases := [2][]Image_Input{good1, good2}
	for imgs, i in ok_cases {
		steps := [?]Script_Step{st_finish(Turn_Result{result_text = "ok"})}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, default_config(.Codex), &r, Cancel{}, context.allocator, Turn_Input{prompt = "x", images = imgs})
		testing.expectf(t, out.err.kind == .None, "ok case %d: %v", i, out.err.kind)
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_fatal_failure_takes_precedence_over_cancellation :: proc(t: ^testing.T) {
	m := machine_init(Retry_Policy{3, 1, 1})
	testing.expect(t, machine_start_open(&m))
	machine_open_done(&m, true)
	testing.expect(t, machine_start_prompt(&m))
	machine_cancel(&m)
	d := machine_prompt_done(&m, Prompt_Report{fatal = true})
	testing.expect_value(t, d, Decision.Failed)
	testing.expect_value(t, m.verdict, Verdict.Failure)
	testing.expect(t, machine_start_close(&m))
	machine_close_done(&m, true)
	testing.expect(t, machine_safe(&m))
}

@(private = "file")
Final_Flush_Ctx :: struct {
	script: Script,
	flag: Cancel_Flag,
	mode: string,
	rec: Recorder,
	last: int,
}

@(private = "file")
final_flush_emit :: proc(ctx: rawptr, e: Event) -> bool {
	c := (^Final_Flush_Ctx)(ctx)
	rec_emit(&c.rec, e)
	if len(c.rec.kinds) == c.last {
		if c.mode == "token" { c.flag.set = true }
		if c.mode == "refuse" { return false }
	}
	return true
}

@(private = "file")
final_flush_close :: proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error {
	c := (^Final_Flush_Ctx)(handle)
	if c.mode == "close" { c.flag.set = true }
	return scripted_driver(nil).close(handle, scratch)
}

@(test)
test_final_flush_cancellation_and_close_controls :: proc(t: ^testing.T) {
	usage := Usage{present = {.Input, .Total}, input_tokens = 7, total_tokens = 9}
	for with_usage in ([?]bool{false, true}) {
		for mode in ([?]string{"accept", "refuse", "token", "close"}) {
			steps := [dynamic]Script_Step{}
			append(&steps, st_emit(.TextDelta, "sk-ab"))
			if with_usage { append(&steps, st_usage(usage)) }
			append(&steps, st_finish(Turn_Result{result_text = "sk-ab"}))
			c := Final_Flush_Ctx{script = Script{steps = steps[:]}, flag = Cancel_Flag{trip_after = -1}, mode = mode, last = 1 + int(with_usage)}
			rec_init(&c.rec)
			d := scripted_driver(&c.script)
			d.close = final_flush_close
			out := run_turn(d, secret_config(), simple_input(), Event_Sink{ctx = &c, emit = final_flush_emit}, flag_cancel(&c.flag), context.allocator)
			testing.expect_value(t, len(c.rec.kinds), c.last)
			if len(c.rec.kinds) == c.last {
				testing.expect_value(t, c.rec.kinds[0], Event_Kind.TextDelta)
				testing.expect_value(t, c.rec.texts[0], "sk-ab")
				if with_usage {
					testing.expect_value(t, c.rec.kinds[1], Event_Kind.Usage)
					testing.expect_value(t, c.rec.usages[1], usage)
				}
			}
			if mode == "token" || mode == "refuse" {
				testing.expect_value(t, out.err.kind, Error_Kind.Cancelled)
				testing.expect(t, out.result == Turn_Result{})
			} else {
				testing.expect_value(t, out.err.kind, Error_Kind.None)
				testing.expect_value(t, out.result.result_text, "sk-ab")
			}
			testing.expect_value(t, out.attempts, u32(1))
			testing.expect_value(t, c.script.prompts, 1)
			testing.expect_value(t, c.script.closes, 1)
			free_outcome(&out, context.allocator)
			rec_free(&c.rec)
			delete(steps)
		}
	}
}
