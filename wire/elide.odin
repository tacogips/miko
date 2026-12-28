package wire

// Some agents send the user's message back, pictures included. Elide drops the
// content of every JSON string that is the value of the object key `key`, byte by
// byte, so such a line is never stored. The quotes stay: the line is the same JSON
// with that string empty. Only a driver that never reads the key may use it.

Elide :: struct {
	key:     string, // plain ASCII without '"' and '\\'
	dropped: u64, // bytes removed so far; the driver bounds it
	matched: int, // key bytes matched in the current string, -1 after a mismatch
	state:   Elide_State,
	after:   Elide_After,
}

@(private = "file")
Elide_State :: enum u8 {
	Plain,
	Text,
	Text_Escape,
	Drop,
	Drop_Escape,
}

@(private = "file")
Elide_After :: enum u8 {
	Other,
	Key, // the string just closed equals key
	Colon, // and a colon followed
}

// elide_byte reports whether b stays. LF always stays and starts a new line.
elide_byte :: proc(e: ^Elide, b: u8) -> (keep: bool) {
	if b == '\n' {
		e.state, e.after = .Plain, .Other
		return true
	}
	switch e.state {
	case .Plain:
		switch b {
		case ' ', '\t', '\r':
		case '"':
			e.state = .Drop if e.after == .Colon else .Text
			e.matched, e.after = 0, .Other
		case ':':
			e.after = .Colon if e.after == .Key else .Other
		case:
			e.after = .Other
		}
	case .Text:
		switch {
		case b == '"':
			e.state = .Plain
			e.after = .Key if e.matched == len(e.key) else .Other
		case b == '\\':
			e.state, e.matched = .Text_Escape, -1
		case e.matched >= 0 && e.matched < len(e.key) && e.key[e.matched] == b:
			e.matched += 1
		case:
			e.matched = -1
		}
	case .Text_Escape:
		e.state = .Text
	case .Drop:
		if b == '"' {
			e.state = .Plain
			return true
		}
		if b == '\\' {
			e.state = .Drop_Escape
		}
		e.dropped += 1
		return false
	case .Drop_Escape:
		e.state = .Drop
		e.dropped += 1
		return false
	}
	return true
}

// elide compacts chunk in place and returns the bytes that stay.
elide :: proc(e: ^Elide, chunk: []u8) -> []u8 {
	n, i := 0, 0
	for i < len(chunk) {
		if e.state == .Drop {
			// Consume each byte once even in strings full of escape sequences.
			start := i
			for i < len(chunk) && chunk[i] != '"' && chunk[i] != '\\' && chunk[i] != '\n' {
				i += 1
			}
			e.dropped += u64(i - start)
			if i == len(chunk) {
				break
			}
		}
		b := chunk[i]
		i += 1
		if elide_byte(e, b) {
			chunk[n] = b
			n += 1
		}
	}
	return chunk[:n]
}
