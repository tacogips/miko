package httpturn

// Bounded JSON writer. Every string is validated as UTF-8 and escaped. Callers
// write object keys in sorted byte order. Embedded structures are parsed with
// wire.json_parse and re-emitted with sorted keys, so the same input always
// yields the same bytes. Failures latch and are reported once at the end.

import "core:mem"
import "core:strconv"
import "core:unicode/utf8"
import "../wire"

Out :: struct {
	b:   [dynamic]u8,
	cap: u64,
	oom: bool, // an allocation failed
	bad: bool, // invalid UTF-8 or an unusable value
	big: bool, // the cap was reached
}

out_init :: proc(o: ^Out, a: mem.Allocator, cap: u64) {
	o^ = Out {
		cap = cap,
	}
	o.b = make([dynamic]u8, 0, 0, a)
}

out_ok :: proc(o: ^Out) -> bool {
	return !o.oom && !o.bad && !o.big
}

out_bytes :: proc(o: ^Out) -> []u8 {
	return o.b[:]
}

@(private = "file")
out_room :: proc(o: ^Out, n: int) -> bool {
	if !out_ok(o) {
		return false
	}
	if u64(len(o.b)) + u64(n) > o.cap {
		o.big = true
		return false
	}
	return true
}

out_raw :: proc(o: ^Out, s: string) {
	if !out_room(o, len(s)) {
		return
	}
	if _, err := append_string(&o.b, s); err != nil {
		o.oom = true
	}
}

out_byte :: proc(o: ^Out, c: u8) {
	if !out_room(o, 1) {
		return
	}
	if _, err := append(&o.b, c); err != nil {
		o.oom = true
	}
}

@(private = "file")
hex_digit :: proc(n: u8) -> u8 {
	if n < 10 {
		return '0' + n
	}
	return 'a' + n - 10
}

@(private = "file")
needs_escape :: proc(c: u8) -> bool {
	return c < 0x20 || c == '"' || c == '\\'
}

// A quoted, escaped string. Invalid UTF-8 marks the writer bad.
out_str :: proc(o: ^Out, s: string) {
	if !out_ok(o) {
		return
	}
	if !utf8.valid_string(s) {
		o.bad = true
		return
	}
	out_byte(o, '"')
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if !needs_escape(c) {
			continue
		}
		if i > start {
			out_raw(o, s[start:i])
		}
		start = i + 1
		switch c {
		case '"':
			out_raw(o, "\\\"")
		case '\\':
			out_raw(o, "\\\\")
		case '\n':
			out_raw(o, "\\n")
		case '\r':
			out_raw(o, "\\r")
		case '\t':
			out_raw(o, "\\t")
		case 0x08:
			out_raw(o, "\\b")
		case 0x0c:
			out_raw(o, "\\f")
		case:
			out_raw(o, "\\u00")
			out_byte(o, hex_digit(c >> 4))
			out_byte(o, hex_digit(c & 15))
		}
	}
	if start < len(s) {
		out_raw(o, s[start:])
	}
	out_byte(o, '"')
}

out_key :: proc(o: ^Out, key: string) {
	out_str(o, key)
	out_byte(o, ':')
}

out_bool :: proc(o: ^Out, v: bool) {
	out_raw(o, "true" if v else "false")
}

out_u64 :: proc(o: ^Out, v: u64) {
	tmp: [24]u8
	out_raw(o, strconv.write_uint(tmp[:], v, 10))
}

// Re-emits a parsed value with object keys in byte order.
out_json :: proc(o: ^Out, v: wire.Json) {
	if !out_ok(o) {
		return
	}
	switch v.kind {
	case .Null:
		out_raw(o, "null")
	case .Bool:
		out_bool(o, v.boolean)
	case .Number:
		out_raw(o, v.text)
	case .String:
		out_str(o, v.text)
	case .Array:
		out_byte(o, '[')
		for item, i in v.items {
			if i > 0 {
				out_byte(o, ',')
			}
			out_json(o, item)
		}
		out_byte(o, ']')
	case .Object:
		order, err := make([]int, len(v.items), o.b.allocator)
		if err != nil {
			o.oom = true
			return
		}
		for i in 0 ..< len(order) {
			j := i
			for j > 0 && v.keys[order[j - 1]] > v.keys[i] {
				order[j] = order[j - 1]
				j -= 1
			}
			order[j] = i
		}
		out_byte(o, '{')
		for idx, i in order {
			if i > 0 {
				out_byte(o, ',')
			}
			out_key(o, v.keys[idx])
			out_json(o, v.items[idx])
		}
		out_byte(o, '}')
	}
}

// Parses text and re-emits it sorted. False when text is not one JSON value
// within the wire limits. The parse storage comes from tmp.
out_json_text :: proc(o: ^Out, text: string, tmp: mem.Allocator) -> bool {
	v, fail := wire.json_parse(text, tmp)
	if fail != .None {
		if fail == .Memory {
			o.oom = true
		} else {
			o.bad = true
		}
		return false
	}
	out_json(o, v)
	return out_ok(o)
}
