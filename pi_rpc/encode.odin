package pi_rpc

// Command encoding. Sizes are computed exactly before a byte is stored so every
// limit is checked before the child exists and a command is built with one
// allocation. U+2028 and U+2029 are escaped on output: LF is the only frame
// delimiter, and a reader that also splits on those separators must not see one.

import "core:mem"
import "../agent"

Command :: enum u8 {
	Get_State,
	Set_Model,
	Prompt,
	Abort,
	Dialog_Response,
}

HEX :: "0123456789abcdef"

// Matches the UTF-8 encoding of U+2028 or U+2029 at s[i]; returns the code point.
line_separator_rune :: proc(s: string, i: int) -> (r: u32, ok: bool) {
	if s[i] == 0xE2 && i + 2 < len(s) && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9) {
		return 0x2028 if s[i + 2] == 0xA8 else 0x2029, true
	}
	return 0, false
}

// Exact length of the JSON string body (no quotes) for s.
escaped_len :: proc(s: string) -> int {
	n := 0
	i := 0
	for i < len(s) {
		b := s[i]
		switch {
		case b == '"' || b == '\\' || b == '\b' || b == '\f' || b == '\n' || b == '\r' || b == '\t':
			n += 2
		case b < 0x20:
			n += 6
		case:
			if _, sep := line_separator_rune(s, i); sep {
				n += 6
				i += 2
			} else {
				n += 1
			}
		}
		i += 1
	}
	return n
}

Writer :: struct {
	buf: []u8,
	at:  int,
}

put :: proc(w: ^Writer, s: string) {
	copy(w.buf[w.at:], s)
	w.at += len(s)
}

put_byte :: proc(w: ^Writer, b: u8) {
	w.buf[w.at] = b
	w.at += 1
}

put_unicode :: proc(w: ^Writer, v: u32) {
	put(w, `\u`)
	digits := HEX
	put_byte(w, digits[(v >> 12) & 15])
	put_byte(w, digits[(v >> 8) & 15])
	put_byte(w, digits[(v >> 4) & 15])
	put_byte(w, digits[v & 15])
}

// Writes exactly escaped_len(s) bytes.
put_escaped :: proc(w: ^Writer, s: string) {
	i := 0
	for i < len(s) {
		b := s[i]
		switch {
		case b == '"':
			put(w, `\"`)
		case b == '\\':
			put(w, `\\`)
		case b == '\b':
			put(w, `\b`)
		case b == '\f':
			put(w, `\f`)
		case b == '\n':
			put(w, `\n`)
		case b == '\r':
			put(w, `\r`)
		case b == '\t':
			put(w, `\t`)
		case b < 0x20:
			put_unicode(w, u32(b))
		case:
			if r, sep := line_separator_rune(s, i); sep {
				put_unicode(w, r)
				i += 2
			} else {
				put_byte(w, b)
			}
		}
		i += 1
	}
}

uint_len :: proc(v: u64) -> int {
	n := 1
	for x := v; x >= 10; x /= 10 {
		n += 1
	}
	return n
}

put_uint :: proc(w: ^Writer, v: u64) {
	n := uint_len(v)
	x := v
	for k := n - 1; k >= 0; k -= 1 {
		w.buf[w.at + k] = u8('0' + x % 10)
		x /= 10
	}
	w.at += n
}

// Command IDs are the fixed string "noko-" and a sequence number.
ID_PREFIX :: "noko-"

id_len :: proc(seq: u64) -> int {
	return len(`"`) + len(ID_PREFIX) + uint_len(seq) + len(`"`)
}

put_id :: proc(w: ^Writer, seq: u64) {
	put(w, `"`)
	put(w, ID_PREFIX)
	put_uint(w, seq)
	put(w, `"`)
}

// The ID text of command seq, formatted into buf. Returns the used prefix.
format_id :: proc(buf: []u8, seq: u64) -> string {
	w := Writer{buf = buf}
	put(&w, ID_PREFIX)
	put_uint(&w, seq)
	return string(buf[:w.at])
}

// text is the prompt (Prompt), the model (Set_Model, already validated to need
// no escaping beyond the generic rule) or the peer's dialog ID (Dialog_Response).
command_size :: proc(kind: Command, seq: u64, text: string, images: []agent.Image_Input = nil) -> int {
	switch kind {
	case .Get_State:
		return len(`{"type":"get_state","id":}`) + id_len(seq) + 1
	case .Abort:
		return len(`{"type":"abort","id":}`) + id_len(seq) + 1
	case .Set_Model:
		return len(`{"type":"set_model","id":,"provider":"` + PROVIDER_NAME + `","modelId":""}`) + id_len(seq) + escaped_len(text) + 1
	case .Prompt:
		return len(`{"type":"prompt","id":,"message":""}`) + id_len(seq) + escaped_len(text) + 1 + image_member_bytes(images)
	case .Dialog_Response:
		return len(`{"type":"extension_ui_response","id":"","cancelled":true}`) + escaped_len(text) + 1
	}
	return 0
}

// Returns one LF-terminated frame owned by a. A failure allocates nothing that
// survives.
encode_command :: proc(kind: Command, seq: u64, text: string, a: mem.Allocator, images: []agent.Image_Input = nil) -> (frame: []u8, ok: bool) {
	size := command_size(kind, seq, text, images)
	buf, err := make([]u8, size, a)
	if err != nil {
		return nil, false
	}
	w := Writer{buf = buf}
	switch kind {
	case .Get_State:
		put(&w, `{"type":"get_state","id":`)
		put_id(&w, seq)
		put(&w, `}`)
	case .Abort:
		put(&w, `{"type":"abort","id":`)
		put_id(&w, seq)
		put(&w, `}`)
	case .Set_Model:
		put(&w, `{"type":"set_model","id":`)
		put_id(&w, seq)
		put(&w, `,"provider":"` + PROVIDER_NAME + `","modelId":"`)
		put_escaped(&w, text)
		put(&w, `"}`)
	case .Prompt:
		put(&w, `{"type":"prompt","id":`)
		put_id(&w, seq)
		put(&w, `,"message":"`)
		put_escaped(&w, text)
		put(&w, `"`)
		if len(images) != 0 {
			put(&w, IMAGE_MEMBER)
			for img, i in images {
				if i != 0 { put_byte(&w, ',') }
				put(&w, IMAGE_DATA)
				put(&w, img.data_base64)
				put(&w, IMAGE_MIME)
				put(&w, img.mime_type)
				put(&w, IMAGE_END)
			}
			put_byte(&w, ']')
		}
		put_byte(&w, '}')
	case .Dialog_Response:
		put(&w, `{"type":"extension_ui_response","id":"`)
		put_escaped(&w, text)
		put(&w, `","cancelled":true}`)
	}
	put_byte(&w, '\n')
	if w.at != size {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return nil, false
	}
	return buf, true
}

IMAGE_MEMBER :: `,"images":[`
IMAGE_DATA :: `{"type":"image","data":"`
IMAGE_MIME :: `","mimeType":"`
IMAGE_END :: `"}`

image_member_bytes :: proc(images: []agent.Image_Input) -> int {
 if len(images) == 0 { return 0 }
 n := len(IMAGE_MEMBER) + len(images)
 for img in images {
  n += len(IMAGE_DATA) + len(img.data_base64) + len(IMAGE_MIME) + len(img.mime_type) + len(IMAGE_END)
 }
 return n
}
