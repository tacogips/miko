package claude

// Strict bounded JSON reader for one stdout frame. The frame is already
// UTF-8 validated and length-capped by the caller. Limits: depth 64, 65536
// nodes, 1024 keys per object, duplicate keys rejected, no trailing bytes.
// Unescaped strings and number lexemes are views into the source frame.

import "core:mem"
import "core:strconv"
import "core:unicode/utf8"

JSON_MAX_DEPTH :: 64
JSON_MAX_NODES :: 65536
JSON_MAX_KEYS :: 1024

Json_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

Json :: struct {
	kind:     Json_Kind,
	boolean:  bool,
	is_uint:  bool, // Number: a non-negative integer lexeme that fits u64
	uint_val: u64,
	text:     string, // String value, or Number lexeme
	items:    []Json, // Array elements, or Object values
	keys:     []string, // Object keys, parallel to items
}

Json_Fail :: enum u8 {
	None,
	Syntax,
	Depth,
	Duplicate,
	Too_Large,
	Memory,
}

@(private = "file")
Parser :: struct {
	src:   string,
	pos:   int,
	nodes: int,
	fail:  Json_Fail,
	a:     mem.Allocator,
}

json_parse :: proc(src: string, a: mem.Allocator) -> (v: Json, fail: Json_Fail) {
	p := Parser{src = src, a = a}
	ok: bool
	v, ok = parse_value(&p, 0)
	if !ok {
		if p.fail == .None {
			p.fail = .Syntax
		}
		return Json{}, p.fail
	}
	skip_ws(&p)
	if p.pos != len(p.src) {
		return Json{}, .Syntax
	}
	return v, .None
}

@(private = "file")
fail_with :: proc(p: ^Parser, f: Json_Fail) -> bool {
	if p.fail == .None {
		p.fail = f
	}
	return false
}

@(private = "file")
skip_ws :: proc(p: ^Parser) {
	for p.pos < len(p.src) {
		switch p.src[p.pos] {
		case ' ', '\t', '\n', '\r':
			p.pos += 1
		case:
			return
		}
	}
}

@(private = "file")
parse_value :: proc(p: ^Parser, depth: int) -> (v: Json, ok: bool) {
	p.nodes += 1
	if p.nodes > JSON_MAX_NODES {
		return {}, fail_with(p, .Too_Large)
	}
	skip_ws(p)
	if p.pos >= len(p.src) {
		return {}, fail_with(p, .Syntax)
	}
	switch p.src[p.pos] {
	case '{':
		if depth >= JSON_MAX_DEPTH {
			return {}, fail_with(p, .Depth)
		}
		return parse_object(p, depth)
	case '[':
		if depth >= JSON_MAX_DEPTH {
			return {}, fail_with(p, .Depth)
		}
		return parse_array(p, depth)
	case '"':
		s, sok := parse_string(p)
		if !sok {
			return {}, false
		}
		return Json{kind = .String, text = s}, true
	case 't':
		if match_word(p, "true") {
			return Json{kind = .Bool, boolean = true}, true
		}
		return {}, fail_with(p, .Syntax)
	case 'f':
		if match_word(p, "false") {
			return Json{kind = .Bool}, true
		}
		return {}, fail_with(p, .Syntax)
	case 'n':
		if match_word(p, "null") {
			return Json{kind = .Null}, true
		}
		return {}, fail_with(p, .Syntax)
	case '-', '0' ..= '9':
		return parse_number(p)
	}
	return {}, fail_with(p, .Syntax)
}

@(private = "file")
match_word :: proc(p: ^Parser, word: string) -> bool {
	if len(p.src) - p.pos < len(word) || p.src[p.pos:p.pos + len(word)] != word {
		return false
	}
	p.pos += len(word)
	return true
}

@(private = "file")
is_digit :: proc(b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private = "file")
parse_number :: proc(p: ^Parser) -> (v: Json, ok: bool) {
	start := p.pos
	negative := false
	plain := true
	if p.src[p.pos] == '-' {
		negative = true
		p.pos += 1
	}
	if p.pos >= len(p.src) || !is_digit(p.src[p.pos]) {
		return {}, fail_with(p, .Syntax)
	}
	if p.src[p.pos] == '0' {
		p.pos += 1
	} else {
		for p.pos < len(p.src) && is_digit(p.src[p.pos]) {
			p.pos += 1
		}
	}
	int_end := p.pos
	if p.pos < len(p.src) && p.src[p.pos] == '.' {
		plain = false
		p.pos += 1
		if p.pos >= len(p.src) || !is_digit(p.src[p.pos]) {
			return {}, fail_with(p, .Syntax)
		}
		for p.pos < len(p.src) && is_digit(p.src[p.pos]) {
			p.pos += 1
		}
	}
	if p.pos < len(p.src) && (p.src[p.pos] == 'e' || p.src[p.pos] == 'E') {
		plain = false
		p.pos += 1
		if p.pos < len(p.src) && (p.src[p.pos] == '+' || p.src[p.pos] == '-') {
			p.pos += 1
		}
		if p.pos >= len(p.src) || !is_digit(p.src[p.pos]) {
			return {}, fail_with(p, .Syntax)
		}
		for p.pos < len(p.src) && is_digit(p.src[p.pos]) {
			p.pos += 1
		}
	}
	v = Json{kind = .Number, text = p.src[start:p.pos]}
	if plain && !negative {
		acc: u64 = 0
		fits := true
		for i in start ..< int_end {
			d := u64(p.src[i] - '0')
			if acc > (max(u64) - d) / 10 {
				fits = false
				break
			}
			acc = acc * 10 + d
		}
		if fits {
			v.is_uint = true
			v.uint_val = acc
		}
	}
	return v, true
}

@(private = "file")
hex_value :: proc(b: u8) -> int {
	switch b {
	case '0' ..= '9':
		return int(b - '0')
	case 'a' ..= 'f':
		return int(b - 'a') + 10
	case 'A' ..= 'F':
		return int(b - 'A') + 10
	}
	return -1
}

@(private = "file")
parse_hex4 :: proc(p: ^Parser) -> (r: int, ok: bool) {
	if len(p.src) - p.pos < 4 {
		return 0, false
	}
	for i in 0 ..< 4 {
		h := hex_value(p.src[p.pos + i])
		if h < 0 {
			return 0, false
		}
		r = r * 16 + h
	}
	p.pos += 4
	return r, true
}

// parse_string parses a quoted string starting at p.pos. Strings without
// escapes are returned as views into the source.
@(private = "file")
parse_string :: proc(p: ^Parser) -> (s: string, ok: bool) {
	p.pos += 1 // opening quote
	start := p.pos
	for p.pos < len(p.src) {
		b := p.src[p.pos]
		if b == '"' {
			s = p.src[start:p.pos]
			p.pos += 1
			return s, true
		}
		if b == '\\' {
			break
		}
		if b < 0x20 {
			return "", fail_with(p, .Syntax)
		}
		p.pos += 1
	}
	if p.pos >= len(p.src) {
		return "", fail_with(p, .Syntax)
	}
	// Slow path: decode escapes into arena storage.
	buf, buf_err := make([dynamic]u8, 0, (p.pos - start) + 16, p.a)
	if buf_err != nil {
		return "", fail_with(p, .Memory)
	}
	if _, err := append(&buf, ..transmute([]u8)p.src[start:p.pos]); err != nil {
		return "", fail_with(p, .Memory)
	}
	for p.pos < len(p.src) {
		b := p.src[p.pos]
		if b == '"' {
			p.pos += 1
			return string(buf[:]), true
		}
		if b < 0x20 {
			return "", fail_with(p, .Syntax)
		}
		if b != '\\' {
			if _, err := append(&buf, b); err != nil {
				return "", fail_with(p, .Memory)
			}
			p.pos += 1
			continue
		}
		p.pos += 1
		if p.pos >= len(p.src) {
			return "", fail_with(p, .Syntax)
		}
		esc := p.src[p.pos]
		p.pos += 1
		out: u8
		switch esc {
		case '"':  out = '"'
		case '\\': out = '\\'
		case '/':  out = '/'
		case 'b':  out = 8
		case 'f':  out = 12
		case 'n':  out = 10
		case 'r':  out = 13
		case 't':  out = 9
		case 'u':
			cp, hok := parse_hex4(p)
			if !hok {
				return "", fail_with(p, .Syntax)
			}
			if cp >= 0xD800 && cp <= 0xDBFF {
				if len(p.src) - p.pos < 2 || p.src[p.pos] != '\\' || p.src[p.pos + 1] != 'u' {
					return "", fail_with(p, .Syntax)
				}
				p.pos += 2
				lo, lok := parse_hex4(p)
				if !lok || lo < 0xDC00 || lo > 0xDFFF {
					return "", fail_with(p, .Syntax)
				}
				cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
			} else if cp >= 0xDC00 && cp <= 0xDFFF {
				return "", fail_with(p, .Syntax)
			}
			enc, n := utf8.encode_rune(rune(cp))
			for i in 0 ..< n {
				if _, err := append(&buf, enc[i]); err != nil {
					return "", fail_with(p, .Memory)
				}
			}
			continue
		case:
			return "", fail_with(p, .Syntax)
		}
		if _, err := append(&buf, out); err != nil {
			return "", fail_with(p, .Memory)
		}
	}
	return "", fail_with(p, .Syntax)
}

@(private = "file")
parse_array :: proc(p: ^Parser, depth: int) -> (v: Json, ok: bool) {
	p.pos += 1
	items, items_err := make([dynamic]Json, 0, 4, p.a)
	if items_err != nil {
		return {}, fail_with(p, .Memory)
	}
	skip_ws(p)
	if p.pos < len(p.src) && p.src[p.pos] == ']' {
		p.pos += 1
		return Json{kind = .Array, items = items[:]}, true
	}
	for {
		item, iok := parse_value(p, depth + 1)
		if !iok {
			return {}, false
		}
		if _, err := append(&items, item); err != nil {
			return {}, fail_with(p, .Memory)
		}
		skip_ws(p)
		if p.pos >= len(p.src) {
			return {}, fail_with(p, .Syntax)
		}
		c := p.src[p.pos]
		p.pos += 1
		if c == ',' {
			continue
		}
		if c == ']' {
			return Json{kind = .Array, items = items[:]}, true
		}
		return {}, fail_with(p, .Syntax)
	}
}

@(private = "file")
parse_object :: proc(p: ^Parser, depth: int) -> (v: Json, ok: bool) {
	p.pos += 1
	items, items_err := make([dynamic]Json, 0, 4, p.a)
	keys, keys_err := make([dynamic]string, 0, 4, p.a)
	if items_err != nil || keys_err != nil {
		return {}, fail_with(p, .Memory)
	}
	skip_ws(p)
	if p.pos < len(p.src) && p.src[p.pos] == '}' {
		p.pos += 1
		return Json{kind = .Object, items = items[:], keys = keys[:]}, true
	}
	for {
		skip_ws(p)
		if p.pos >= len(p.src) || p.src[p.pos] != '"' {
			return {}, fail_with(p, .Syntax)
		}
		key, kok := parse_string(p)
		if !kok {
			return {}, false
		}
		if len(keys) >= JSON_MAX_KEYS {
			return {}, fail_with(p, .Too_Large)
		}
		for existing in keys {
			if existing == key {
				return {}, fail_with(p, .Duplicate)
			}
		}
		skip_ws(p)
		if p.pos >= len(p.src) || p.src[p.pos] != ':' {
			return {}, fail_with(p, .Syntax)
		}
		p.pos += 1
		item, iok := parse_value(p, depth + 1)
		if !iok {
			return {}, false
		}
		if _, err := append(&keys, key); err != nil {
			return {}, fail_with(p, .Memory)
		}
		if _, err := append(&items, item); err != nil {
			return {}, fail_with(p, .Memory)
		}
		skip_ws(p)
		if p.pos >= len(p.src) {
			return {}, fail_with(p, .Syntax)
		}
		c := p.src[p.pos]
		p.pos += 1
		if c == ',' {
			continue
		}
		if c == '}' {
			return Json{kind = .Object, items = items[:], keys = keys[:]}, true
		}
		return {}, fail_with(p, .Syntax)
	}
}

// --- accessors -----------------------------------------------------------

json_get :: proc(v: Json, key: string) -> (Json, bool) {
	if v.kind != .Object {
		return Json{}, false
	}
	for k, i in v.keys {
		if k == key {
			return v.items[i], true
		}
	}
	return Json{}, false
}

// json_string returns the string at key. present reports key existence with a
// non-null value; ok is false when a present value is not a string.
json_string :: proc(v: Json, key: string) -> (s: string, present: bool, ok: bool) {
	item, found := json_get(v, key)
	if !found || item.kind == .Null {
		return "", false, true
	}
	if item.kind != .String {
		return "", true, false
	}
	return item.text, true, true
}

// json_count reads an optional non-negative integer.
json_count :: proc(v: Json, key: string) -> (n: u64, present: bool, ok: bool) {
	item, found := json_get(v, key)
	if !found || item.kind == .Null {
		return 0, false, true
	}
	if item.kind != .Number || !item.is_uint {
		return 0, true, false
	}
	return item.uint_val, true, true
}

json_float :: proc(v: Json) -> (f: f64, ok: bool) {
	if v.kind != .Number {
		return 0, false
	}
	value, parsed := strconv.parse_f64(v.text)
	if !parsed || value - value != 0 {
		return 0, false
	}
	return value, true
}
