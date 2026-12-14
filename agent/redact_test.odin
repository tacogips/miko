package agent

import "core:strings"
import "core:testing"

SECRET_VALUE :: "sk-abcdef123456"

@(private = "file")
no_leak :: proc(t: ^testing.T, text: string, what: string) {
	testing.expectf(t, !strings.contains(text, SECRET_VALUE), "%s exposes the secret: %q", what, text)
}

// --- scrubber units ----------------------------------------------------------------

@(private = "file")
scrub_case :: proc(t: ^testing.T, values: []string, text, want: string) {
	s := Secrets {
		values = values,
		a      = context.allocator,
	}
	got, ok := scrub_string(&s, text, context.allocator)
	testing.expect(t, ok)
	testing.expectf(t, got == want, "scrub(%q) = %q, want %q", text, got, want)
	free_string(got, context.allocator)
}

@(test)
test_scrub_longest_and_overlap :: proc(t: ^testing.T) {
	scrub_case(t, nil, "plain", "plain")
	scrub_case(t, []string{"abc"}, "", "")
	scrub_case(t, []string{"abc"}, "xabcx", "x[redacted]x")
	scrub_case(t, []string{"abc"}, "abcabc", "[redacted]")
	scrub_case(t, []string{"abcd", "cdef"}, "xx abcdef yy", "xx [redacted] yy")
	scrub_case(t, []string{"abcdef", "abc"}, "abcdef!", "[redacted]!")
	scrub_case(t, []string{"ab"}, "a b ab", "a b [redacted]")
	scrub_case(t, []string{"abc"}, "ab", "ab")
}

@(test)
test_hold_start_extends_to_touched_match :: proc(t: ^testing.T) {
	vals := []string{"abcd", "cdef"} // sorted longest first is not required for equal lengths
	s := Secrets {
		values = vals,
		a      = context.allocator,
	}
	testing.expect_value(t, hold_start(&s, "zz"), 2)
	testing.expect_value(t, hold_start(&s, "zza"), 2)
	testing.expect_value(t, hold_start(&s, "zzabc"), 2)
	// "abcd" is complete but its suffix "cd" may start "cdef": hold from the match.
	testing.expect_value(t, hold_start(&s, "zzabcd"), 2)
	testing.expect_value(t, hold_start(&s, ""), 0)
}

@(test)
test_buf_growth_and_wipe :: proc(t: ^testing.T) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_release(&b)
	for _ in 0 ..< 1000 {
		testing.expect(t, buf_append(&b, "0123456789"))
	}
	testing.expect_value(t, b.n, 10000)
	buf_drop_front(&b, 9990)
	testing.expect_value(t, buf_string(&b), "0123456789")
	buf_clear(&b)
	testing.expect_value(t, b.n, 0)
	// The cleared prefix is zero.
	testing.expect(t, b.data[0] == 0 && b.data[9] == 0)
}

@(test)
test_secret_selection_rules :: proc(t: ^testing.T) {
	cfg := default_config(.Gemini)
	cfg.env = []Env_Entry {
		{"GEMINI_API_KEY", "g"}, // effective API variable: any length
		{"HOME", "/Users/someone/home"}, // unrelated, long
		{"my_Token", "tok-12345678"},
		{"TOKEN", "short"}, // sensitive name but under eight bytes
		{"Password", "p@ssw0rd!"},
		{"EMPTY_KEY", ""},
		{"Secret_Thing", "12345678"},
	}
	cfg.extra_env = []Env_Entry{{"X", "ab"}, {"Y", ""}}
	s, ok := secrets_collect(cfg, context.allocator)
	testing.expect(t, ok)
	defer secrets_release(&s)
	testing.expect_value(t, len(s.values), 5)
	// Longest first.
	for i in 1 ..< len(s.values) {
		testing.expect(t, len(s.values[i - 1]) >= len(s.values[i]))
	}
	text := "tok-12345678 short p@ssw0rd! ab zab /Users/someone/home g 12345678"
	got, gok := scrub_string(&s, text, context.allocator)
	testing.expect(t, gok)
	defer free_string(got, context.allocator)
	// "short", the HOME path and the empty values remain; every selected value goes.
	want := "[redacted] short [redacted] [redacted] z[redacted] /Users/someone/home [redacted] [redacted]"
	testing.expectf(t, got == want, "got %q", got)
}

// --- streams through run_turn ------------------------------------------------------

@(private = "file")
joined_texts :: proc(r: ^Recorder) -> string {
	return rec_join(r, {.TextDelta, .ResponseSnapshot})
}

// Streams `full` split at every byte, on both channels, and requires `want`.
@(private = "file")
stream_every_split :: proc(t: ^testing.T, cfg: Session_Config, full, want: string) {
	for k in 0 ..= len(full) {
		steps: [5]Script_Step
		steps[0] = st_emit(.TextDelta, full[:k])
		steps[1] = st_emit(.TextDelta, full[k:])
		steps[2] = st_emit(.ThinkingDelta, full[:k])
		steps[3] = st_emit(.ThinkingDelta, full[k:])
		steps[4] = st_finish({})
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expectf(t, out.err.kind == .None, "split %d: err %v", k, out.err)
		text := joined_texts(&r)
		think := rec_join(&r, {.ThinkingDelta})
		testing.expectf(t, text == want, "split %d text %q != %q", k, text, want)
		testing.expectf(t, think == want, "split %d thinking %q != %q", k, think, want)
		testing.expectf(t, out.result.result_text == want, "split %d result %q", k, out.result.result_text)
		for s in r.texts {
			no_leak(t, s, "event")
		}
		testing.expect_value(t, script.closes, 1)
		free_outcome(&out, context.allocator)
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

@(test)
test_secret_split_at_every_byte :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}, {"HOME", "/Users/someone/home"}}
	stream_every_split(t, cfg, "pre sk-abcdef123456 post", "pre [redacted] post")
	stream_every_split(t, cfg, "sk-abcdef123456", "[redacted]")
	stream_every_split(t, cfg, "sk-abcdef sk-abcdef123456", "sk-abcdef [redacted]")
	stream_every_split(t, cfg, "see /Users/someone/home", "see /Users/someone/home")
}

@(test)
test_short_custom_key_and_overlapping_values_stream :: proc(t: ^testing.T) {
	cfg := default_config(.Codex)
	cfg.extra_env = []Env_Entry{{"CUSTOM", "abcd"}, {"OTHER", "cdef"}}
	stream_every_split(t, cfg, "xx abcdef yy", "xx [redacted] yy")
	cfg2 := default_config(.Anthropic)
	cfg2.api_key_env = "TINY"
	cfg2.env = []Env_Entry{{"TINY", "q"}}
	stream_every_split(t, cfg2, "aqb", "a[redacted]b")
}

@(test)
test_snapshot_then_delta_protects_suffix :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	steps := [?]Script_Step {
		st_emit(.TextDelta, "old"),
		st_emit(.ResponseSnapshot, "see sk-abc"),
		st_emit(.TextDelta, "def123456!"),
		st_finish({}),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.None)
	// A host rebuilds the answer as: snapshot text replaces, deltas append.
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
	testing.expect_value(t, strings.to_string(answer), "see [redacted]!")
	testing.expect_value(t, out.result.result_text, "see [redacted]!")
	free_all(context.temp_allocator)
}

@(test)
test_held_tail_preserves_cross_channel_order :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	steps := [?]Script_Step {
		st_emit(.TextDelta, "sk-abc"),
		st_emit(.ThinkingDelta, "hm"),
		st_emit(.Warning, "note"),
		st_emit(.TextDelta, "def123456"),
		st_finish({}),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
	defer free_outcome(&out, context.allocator)
	defer rec_free(&r)
	testing.expect_value(t, out.err.kind, Error_Kind.None)
	testing.expect_value(t, len(r.kinds), 3)
	if len(r.kinds) == 3 {
		testing.expect_value(t, r.kinds[0], Event_Kind.TextDelta)
		testing.expect_value(t, r.texts[0], "[redacted]")
		testing.expect_value(t, r.kinds[1], Event_Kind.ThinkingDelta)
		testing.expect_value(t, r.kinds[2], Event_Kind.Warning)
	}
}

@(test)
test_unresolved_tail_is_flushed_on_success_and_dropped_on_failure :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	{
		steps := [?]Script_Step{st_emit(.TextDelta, "ends with sk-ab"), st_finish({})}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, joined_texts(&r), "ends with sk-ab")
		testing.expect_value(t, out.result.result_text, "ends with sk-ab")
		free_outcome(&out, context.allocator)
		rec_free(&r)
		free_all(context.temp_allocator)
	}
	{
		steps := [?]Script_Step{st_emit(.TextDelta, "ends with sk-ab"), st_fail(Agent_Error{kind = .Process, message = "died"})}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, joined_texts(&r), "ends with ")
		testing.expect_value(t, out.err.kind, Error_Kind.Process)
		free_outcome(&out, context.allocator)
		rec_free(&r)
		free_all(context.temp_allocator)
	}
}

@(test)
test_errors_warnings_and_stop_reason_are_scrubbed :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	// Prompt error message and a close error that carries the secret.
	{
		steps := [?]Script_Step {
			st_emit(.Warning, "warn " + SECRET_VALUE),
			st_emit(.PermissionDenied, "denied " + SECRET_VALUE),
			st_fail(Agent_Error{kind = .Process, code = -7, message = "auth failed for " + SECRET_VALUE, unknown_outcome = true}),
		}
		script := Script {
			steps       = steps[:],
			close_error = Agent_Error{kind = .CloseTimeout, message = "close " + SECRET_VALUE},
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, out.err.message, "auth failed for [redacted]")
		testing.expect_value(t, out.err.kind, Error_Kind.Process)
		testing.expect_value(t, out.err.code, i64(-7))
		testing.expect(t, out.err.unknown_outcome)
		testing.expect_value(t, out.close_error.message, "close [redacted]")
		testing.expect_value(t, out.close_error.kind, Error_Kind.CloseTimeout)
		for s in r.texts {
			no_leak(t, s, "event")
		}
		testing.expect_value(t, rec_count(&r, .Warning), 2) // the script warning and one close warning
		testing.expect_value(t, r.texts[0], "warn [redacted]")
		testing.expect_value(t, r.texts[1], "denied [redacted]")
		testing.expect_value(t, r.texts[len(r.texts) - 1], "close [redacted]")
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
	// Stop reason is scrubbed, the opaque session id is not.
	{
		steps := [?]Script_Step {
			st_finish(Turn_Result{result_text = "ok", vendor_session_id = "sess-opaque-1", stop_reason = "end " + SECRET_VALUE}),
		}
		script := Script {
			steps = steps[:],
		}
		r: Recorder
		rec_init(&r)
		out := run_scripted(&script, cfg, &r, Cancel{}, context.allocator)
		testing.expect_value(t, out.result.stop_reason, "end [redacted]")
		testing.expect_value(t, out.result.vendor_session_id, "sess-opaque-1")
		free_outcome(&out, context.allocator)
		rec_free(&r)
	}
}

@(test)
test_outcome_is_independent_of_borrowed_input :: proc(t: ^testing.T) {
	secret: [15]u8
	copy(secret[:], SECRET_VALUE)
	prompt: [5]u8
	copy(prompt[:], "hello")
	cfg := default_config(.OpenAi)
	cfg.env = []Env_Entry{{"MY_API_KEY", string(secret[:])}}
	steps := [?]Script_Step {
		st_emit(.TextDelta, "x " + SECRET_VALUE),
		st_finish(Turn_Result{vendor_session_id = "s"}),
	}
	script := Script {
		steps = steps[:],
	}
	r: Recorder
	rec_init(&r)
	g: Leak_Guard
	a := leak_begin(&g)
	out := run_scripted(&script, cfg, &r, Cancel{}, a, Turn_Input{prompt = string(prompt[:])})
	// Destroy every borrowed buffer after return.
	for i in 0 ..< len(secret) {
		secret[i] = 'z'
	}
	for i in 0 ..< len(prompt) {
		prompt[i] = 'z'
	}
	testing.expect_value(t, out.result.result_text, "x [redacted]")
	free_outcome(&out, a)
	leak_end(t, &g, "borrowed")
	rec_free(&r)
}

@(test)
test_describe_config_never_shows_values :: proc(t: ^testing.T) {
	cfg := default_config(.OpenAi)
	cfg.api_key_env = "MY_API_KEY"
	cfg.env = []Env_Entry{{"MY_API_KEY", SECRET_VALUE}}
	cfg.extra_env = []Env_Entry{{"CUSTOM", "hunter22"}}
	cfg.arguments = []string{"--token=" + SECRET_VALUE}
	cfg.system_prompt = "never print " + SECRET_VALUE
	cfg.vendor_session_id = "opaque-session"
	text, ok := describe_config(cfg, context.allocator)
	testing.expect(t, ok)
	defer free_string(text, context.allocator)
	no_leak(t, text, "describe")
	testing.expect(t, !strings.contains(text, "hunter22"))
	testing.expect(t, !strings.contains(text, "opaque-session"))
	testing.expect(t, !strings.contains(text, "never print"))
	testing.expect(t, strings.contains(text, "MY_API_KEY=[REDACTED]"))
	testing.expect(t, strings.contains(text, "CUSTOM=[REDACTED]"))
}
