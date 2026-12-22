package claude

// request_bytes against independently written records and the bytes that
// build_request emits. Failures report case IDs and counts only.

import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"

@(private = "file")
PREFIX :: `{"type":"user","message":{"role":"user","content":[`
@(private = "file")
OPEN :: `{"type":"text","text":"`
@(private = "file")
LABEL :: `Instructions:\n`

@(private = "file")
ESCAPED_CONTROLS :: `\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f` +
	`\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f`

// Count_Alloc and count_alloc_proc come from regression_test.odin.
@(private = "file")
count_allocator :: proc(c: ^Count_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = count_alloc_proc, data = c}
}

@(private = "file")
handle_for :: proc(system: string, frame_cap: u64) -> Handle {
	return Handle{limits = Limits{1000, 100, 100, frame_cap, frame_cap}, system_prompt = system}
}

@(private = "file")
expected_record :: proc(escaped_prompt, escaped_system: string, with_system: bool) -> string {
	system_block := ""
	if with_system {
		system_block = strings.concatenate({OPEN, LABEL, escaped_system, `"},`}, context.temp_allocator)
	}
	return strings.concatenate({PREFIX, system_block, OPEN, escaped_prompt, `"}]}}`, "\n"}, context.temp_allocator)
}

// record_matches reports whether both the measurement and the built bytes
// agree with want.
@(private = "file")
record_matches :: proc(prompt, system, want: string) -> bool {
	size, ok := request_bytes(prompt, system, MAX_TURN_LIMIT)
	h := handle_for(system, MAX_TURN_LIMIT)
	req, err := build_request(&h, agent.Turn_Input{prompt = prompt}, context.temp_allocator)
	return ok && err.kind == .None && size == u64(len(want)) && len(req) == len(want) && string(req) == want
}

@(private = "file")
check_case :: proc(t: ^testing.T, id, prompt, system, escaped_prompt, escaped_system: string) {
	want := expected_record(escaped_prompt, escaped_system, system != "")
	n := u64(len(want))
	formula := 80 + len(escaped_prompt)
	if system != "" {
		formula = 121 + len(escaped_system) + len(escaped_prompt)
	}
	testing.expectf(t, len(want) == formula, "%s: expected record %d, formula %d", id, len(want), formula)
	testing.expectf(t, record_matches(prompt, system, want), "%s: record mismatch, want %d bytes", id, n)

	counter := Count_Alloc{inner = context.allocator}
	{
		context.allocator = count_allocator(&counter)
		context.temp_allocator = count_allocator(&counter)
		for frame_cap in ([?]u64{n, n + 1, 8 * 1024 * 1024, MAX_TURN_LIMIT}) {
			size, ok := request_bytes(prompt, system, frame_cap)
			testing.expectf(t, ok && size == n, "%s: cap %d gave %d, want %d", id, frame_cap, size, n)
		}
		for frame_cap in ([?]u64{0, 1, n - 1, MAX_TURN_LIMIT + 1, max(u64)}) {
			size, ok := request_bytes(prompt, system, frame_cap)
			testing.expectf(t, !ok && size == 0, "%s: cap %d admitted %d", id, frame_cap, size)
		}
	}
	testing.expectf(t, counter.allocs == 0, "%s: measurement allocated %d times", id, counter.allocs)
}

@(test)
request_size_matches_independent_records :: proc(t: ^testing.T) {
	check_case(t, "empty", "", "", "", "")
	check_case(t, "system-only", "", "sys", "", "sys")
	check_case(t, "blank", "  \t", " ", `  \t`, " ")
	check_case(t, "escapes", "a\"b\\c\x7f", "\"\\", "a\\\"b\\\\c\x7f", `\"\\`)

	invalid := [?]u8{0xff, 0xc0, 0x80}
	raw := string(invalid[:])
	check_case(t, "invalid-utf8", raw, raw, raw, raw)

	controls: [32]u8
	for i in 0 ..< len(controls) {
		controls[i] = u8(i)
	}
	all := string(controls[:])
	escaped := string(ESCAPED_CONTROLS)
	testing.expect_value(t, len(escaped), 172)
	check_case(t, "controls-prompt", all, "", escaped, "")
	check_case(t, "controls-system", "", all, "", escaped)
	check_case(t, "controls-both", all, all, escaped, escaped)

	long := strings.repeat("é漢🙂", 4096, context.temp_allocator)
	check_case(t, "multibyte", long, long, long, long)
}

// This negative control checks that the comparison above notices a drifted record.
@(test)
request_size_comparison_detects_drift :: proc(t: ^testing.T) {
	want := expected_record("hello", "sys", true)
	testing.expect(t, record_matches("hello", "sys", want))

	no_lf := want[:len(want) - 1]
	testing.expect(t, !record_matches("hello", "sys", no_lf))
	extra := strings.concatenate({want, "\n"}, context.temp_allocator)
	testing.expect(t, !record_matches("hello", "sys", extra))
	// Same length, blocks in the wrong order.
	system_block := strings.concatenate({OPEN, LABEL, `sys"}`}, context.temp_allocator)
	swapped := strings.concatenate({PREFIX, OPEN, `hello"},`, system_block, `]}}`, "\n"}, context.temp_allocator)
	testing.expect_value(t, len(swapped), len(want))
	testing.expect(t, !record_matches("hello", "sys", swapped))
}

@(test)
request_size_rejects_what_cannot_fit :: proc(t: ^testing.T) {
	long := strings.repeat("a", 200, context.temp_allocator)
	controls := "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01"
	Case :: struct {
		id, prompt, system: string,
		frame_cap:          u64,
	}
	cases := [?]Case{
		{"raw-prompt", long, "", 100},
		{"raw-system", "", long, 150},
		{"raw-sum", long[:30], long[:30], 160},
		{"fixed-only", "", "", 79},
		{"expanded-prompt", controls, "", 100},
		{"expanded-system", "", controls, 150},
		{"zero-cap", "", "", 0},
	}
	for c in cases {
		size, ok := request_bytes(c.prompt, c.system, c.frame_cap)
		testing.expectf(t, !ok && size == 0, "%s: admitted %d", c.id, size)

		counter := Count_Alloc{inner = context.temp_allocator}
		h := handle_for(c.system, c.frame_cap)
		req, err := build_request(&h, agent.Turn_Input{prompt = c.prompt}, count_allocator(&counter))
		testing.expectf(t, req == nil && err.kind == .InvalidParams, "%s: builder kind %v", c.id, err.kind)
		testing.expectf(t, err.message == "request exceeds the frame limit", "%s: builder message", c.id)
		testing.expectf(t, !err.unknown_outcome && !err.retryable, "%s: builder flags", c.id)
		testing.expectf(t, counter.allocs == 0, "%s: rejection allocated %d times", c.id, counter.allocs)
	}
}

@(test)
request_size_at_the_maximum_cap :: proc(t: ^testing.T) {
	// The longest prompt that fits without system text, plus one byte.
	longest := MAX_TURN_LIMIT - 80
	buf, merr := make([]u8, longest + 1)
	testing.expect(t, merr == nil)
	defer delete(buf)
	mem.set(raw_data(buf), 'a', len(buf))

	size, ok := request_bytes(string(buf[:longest]), "", MAX_TURN_LIMIT)
	testing.expectf(t, ok && size == MAX_TURN_LIMIT, "exact maximum gave %d", size)
	size, ok = request_bytes(string(buf), "", MAX_TURN_LIMIT)
	testing.expectf(t, !ok && size == 0, "maximum plus one admitted %d", size)

	// The system block adds 41 bytes to the fixed cost, then one byte of text.
	with_system := longest - 42
	size, ok = request_bytes(string(buf[:with_system]), "s", MAX_TURN_LIMIT)
	testing.expectf(t, ok && size == MAX_TURN_LIMIT, "exact maximum with system gave %d", size)
	size, ok = request_bytes(string(buf[:with_system + 1]), "s", MAX_TURN_LIMIT)
	testing.expectf(t, !ok && size == 0, "maximum plus one with system admitted %d", size)

	// The builder writes exactly the measured maximum.
	h := handle_for("s", MAX_TURN_LIMIT)
	req, err := build_request(&h, agent.Turn_Input{prompt = string(buf[:with_system])}, context.allocator)
	defer delete(req)
	testing.expectf(t, err.kind == .None && len(req) == MAX_TURN_LIMIT, "builder at maximum gave %d", len(req))
	testing.expect(t, strings.has_suffix(string(req), "a\"}]}}\n"), "builder suffix at maximum")
}
