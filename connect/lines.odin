package connect

import "core:mem"
import "core:strings"

import "../agent"

@(private)
LINE_LIMIT :: 8 * 1024
@(private)
OUTPUT_LIMIT :: 256 * 1024

@(private)
Escape :: enum {Text, Start, Csi, Control_String, String_End, Intermediate}

// Consume ANSI sequences across reads, including OSC hyperlinks and titles.
@(private)
strip_byte :: proc(escape: ^Escape, b: u8) -> bool {
	switch escape^ {
	case .Text:
		if b == 27 {
			escape^ = .Start
			return false
		}
		return b == '\t' || b >= 32 && b != 127
	case .Start:
		switch b {
		case '[': escape^ = .Csi
		case ']', 'P', 'X', '^', '_': escape^ = .Control_String
		case: escape^ = .Intermediate if 32 <= b && b <= 47 else .Text
		}
	case .Csi:
		if 64 <= b && b <= 126 do escape^ = .Text
	case .Control_String:
		if b == 7 do escape^ = .Text
		if b == 27 do escape^ = .String_End
	case .String_End:
		escape^ = .Text if b == '\\' || b == 7 else .Control_String
	case .Intermediate:
		if b >= 48 do escape^ = .Text
	}
	return false
}

@(private)
code_word :: proc(word: string) -> bool {
	dash := strings.index(word, "-")
	if dash < 4 || dash > 5 || len(word) - dash - 1 < 4 || len(word) - dash - 1 > 5 do return false
	for b, i in transmute([]u8)word {
		if i != dash && !(b >= 'A' && b <= 'Z') && !(b >= '0' && b <= '9') do return false
	}
	return true
}

@(private)
link_word :: proc(word: string) -> bool {
	PREFIX :: "https://"
	if !strings.has_prefix(word, PREFIX) || len(word) > 4096 || strings.contains(word, "@") do return false
	host := word[len(PREFIX):]
	end := strings.index_any(host, "/?#")
	if end >= 0 do host = host[:end]
	if host == "" do return false
	for b in transmute([]u8)word {
		if b < 33 || b > 126 || b == '\\' do return false
	}
	return true
}

// lifetime: returns the first word of the caller's line and consumes it.
@(private)
next_word :: proc(line: ^string) -> string {
	line^ = strings.trim_left_space(line^)
	i := strings.index_any(line^, " \t")
	if i < 0 {
		word := line^
		line^ = ""
		return word
	}
	word := line^[:i]
	line^ = line^[i + 1:]
	return word
}

@(private)
filtered_message :: proc(line: string) -> Message {
	message: Message
	rest := line
	for {
		word := next_word(&rest)
		if word == "" do break
		switch {
		case strings.has_prefix(word, "https://"), strings.has_prefix(word, "http://"): word = "[link]"
		case strings.contains(word, "@"): word = "[address]"
		case len(word) > 24, strings.has_prefix(word, "sk-"), code_word(word): word = "[removed]"
		}
		space := 1 if message.len > 0 else 0
		if message.len + space + len(word) > len(message.data) do break
		if space != 0 {
			message.data[message.len] = ' '
			message.len += 1
		}
		message.len += copy(message.data[message.len:], word)
	}
	return message
}

@(private)
Output :: struct {
	line: [LINE_LIMIT]u8,
	line_len, line_bytes: int,
	escape: Escape,
	json: [OUTPUT_LIMIT]u8,
	json_len: int,
	truncated, yes, no: bool,
	last: Message,
	links: [4][4096]u8,
	link_lengths: [4]int,
	link_count: int,
}

@(private)
output_line :: proc(out: ^Output, vendor: agent.Vendor, cmd: Command, o: Call_Options) {
	line := string(out.line[:out.line_len])
	defer {
		mem.zero_explicit(raw_data(out.line[:]), out.line_len)
		out.line_len, out.line_bytes = 0, 0
	}
	if out.line_bytes > LINE_LIMIT {
		out.truncated = true
		return
	}
	if cmd == .Status {
		if vendor == .Codex {
			out.yes = out.yes || strings.has_prefix(line, "Logged in using ")
			out.no = out.no || line == "Not logged in"
		} else if vendor == .ClaudeCode {
			if out.json_len + len(line) + 1 > len(out.json) {
				out.truncated = true
				return
			}
			out.json_len += copy(out.json[out.json_len:], line)
			out.json[out.json_len] = '\n'
			out.json_len += 1
		}
		return
	}
	line = strings.trim_space(line)
	if line == "" do return
	out.last = filtered_message(line)
	if cmd != .Login || o.notice == nil do return
	if o.device && code_word(line) do o.notice(o.notice_ctx, {.Code, line})
	rest := line
	for out.link_count < len(out.links) {
		word := next_word(&rest)
		if word == "" do break
		if !link_word(word) do continue
		seen := false
		for i in 0 ..< out.link_count {
			if word == string(out.links[i][:out.link_lengths[i]]) {
				seen = true
				break
			}
		}
		if seen do continue
		i := out.link_count
		out.link_lengths[i] = copy(out.links[i][:], word)
		out.link_count += 1
		o.notice(o.notice_ctx, {.Link, word})
	}
}

@(private)
output_bytes :: proc(out: ^Output, bytes: []u8, vendor: agent.Vendor, cmd: Command, o: Call_Options) {
	for b in bytes {
		if b == '\n' && out.escape == .Text {
			output_line(out, vendor, cmd, o)
			continue
		}
		out.line_bytes += 1
		if strip_byte(&out.escape, b) && out.line_bytes <= LINE_LIMIT {
			out.line[out.line_len] = b
			out.line_len += 1
		}
	}
}
