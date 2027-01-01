package connect

import "core:mem"
import "core:testing"

@(test)
test_code_and_link_grammar :: proc(t: ^testing.T) {
	testing.expect(t, code_word("ABCD-12345"))
	for s in ([?]string{"aBCD-1234", "ABCD-1-34", "ABCD-123", "ABCDEF-1234", "ABCD-1234 extra"}) {
		testing.expect(t, !code_word(s))
	}
	testing.expect(t, link_word("https://example.test:8443/login?x=1"))
	for s in ([?]string{"http://example.test", "https:///login", "https://a@b", "https://example.test/has space", "https://example.test\\x"}) {
		testing.expect(t, !link_word(s))
	}
}

@(test)
test_bounded_message_filters_before_truncation :: proc(t: ^testing.T) {
	data: [LINE_LIMIT]u8
	for &b, i in data do b = ' ' if i % 23 == 22 else 'x'
	msg := filtered_message(string(data[:]))
	testing.expect(t, msg.len > 380 && msg.len <= len(msg.data))
	redacted := filtered_message("abcd@x.test 1234567890123456789012345 ABCD-1234 sk-a https://example.test/path")
	testing.expect_value(t, string(redacted.data[:redacted.len]), "[address] [removed] [removed] [removed] [link]")
}

@(test)
test_status_ansi_and_truncation :: proc(t: ^testing.T) {
	a := context.allocator
	out, err := new(Output, a)
	if !testing.expect(t, err == nil) do return
	defer {
		mem.zero_explicit(out, size_of(Output))
		free(out, a)
	}
	for chunk in ([?]string{"\x1b[32", "mLogged in using fixture\x1b[0m\r\n"}) {
		output_bytes(out, transmute([]u8)chunk, .Codex, .Status, {})
	}
	status, reason := read_status(.Codex, 0, out, a)
	testing.expect(t, status == .Connected && reason == .None)

	for _ in 0 ..< LINE_LIMIT + 1 {
		output_bytes(out, transmute([]u8)string("x"), .ClaudeCode, .Status, {})
	}
	output_bytes(out, transmute([]u8)string("\n{\"loggedIn\":true}\n"), .ClaudeCode, .Status, {})
	status, reason = read_status(.ClaudeCode, 0, out, a)
	testing.expect(t, status == .Unknown && reason == .Not_Confirmed)
}
