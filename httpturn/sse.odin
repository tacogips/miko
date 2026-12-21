package httpturn

// Incremental server-sent event framing over borrowed byte slices. A chunk may
// end anywhere, including inside a multibyte character or between CR and LF.
// Lines end at LF with one optional CR before it. Data lines are joined with LF,
// comments and other fields are ignored and a blank line dispatches. Every cap
// is checked before the buffers grow. Bad UTF-8 and a frame unfinished at EOF
// are rejected.

import "core:mem"
import "core:unicode/utf8"
import "../wire"

Sse_Status :: enum u8 {
	Ok,
	Stop, // the event callback refused
	Malformed,
	Overflow,
	Memory,
}

Sse_Callback :: #type proc(ctx: rawptr, data: string) -> bool

Sse :: struct {
	line:                           [dynamic]u8,
	data:                           [dynamic]u8,
	has_data:                       bool,
	counters:                       wire.Stream_Counters,
	events:                         u64,
	line_cap, total_cap, event_cap: u64,
}

sse_init :: proc(p: ^Sse, a: mem.Allocator, line_cap, total_cap, event_cap: u64) {
	p^ = Sse {
		line_cap  = line_cap,
		total_cap = total_cap,
		event_cap = event_cap,
	}
	p.line = make([dynamic]u8, 0, 0, a)
	p.data = make([dynamic]u8, 0, 0, a)
}

@(private = "file")
sse_line :: proc(p: ^Sse, ctx: rawptr, cb: Sse_Callback) -> Sse_Status {
	line := p.line[:]
	if len(line) > 0 && line[len(line) - 1] == '\r' {
		line = line[:len(line) - 1]
	}
	if !utf8.valid_string(string(line)) {
		return .Malformed
	}
	if len(line) == 0 {
		if !p.has_data {
			return .Ok
		}
		p.events += 1
		if p.events > p.event_cap {
			return .Overflow
		}
		ok := cb(ctx, string(p.data[:]))
		clear(&p.data)
		p.has_data = false
		if !ok {
			return .Stop
		}
		return .Ok
	}
	if line[0] == ':' {
		return .Ok
	}
	colon := -1
	for b, i in line {
		if b == ':' {
			colon = i
			break
		}
	}
	field := line
	value := line[len(line):]
	if colon >= 0 {
		field = line[:colon]
		value = line[colon + 1:]
		if len(value) > 0 && value[0] == ' ' {
			value = value[1:]
		}
	}
	if string(field) != "data" {
		return .Ok
	}
	extra := len(value)
	if p.has_data {
		extra += 1
	}
	if u64(len(p.data)) + u64(extra) > p.line_cap {
		return .Overflow
	}
	if p.has_data {
		if _, err := append(&p.data, u8('\n')); err != nil {
			return .Memory
		}
	}
	if _, err := append(&p.data, ..value); err != nil {
		return .Memory
	}
	p.has_data = true
	return .Ok
}

// Consumes one chunk. After any status but Ok the stream is finished.
sse_feed :: proc(p: ^Sse, chunk: []u8, ctx: rawptr, cb: Sse_Callback) -> Sse_Status {
	rest := chunk
	for len(rest) > 0 {
		seg, has_lf := wire.next_segment(rest)
		if !wire.take_bytes(&p.counters, u64(len(seg)), has_lf, p.line_cap, p.total_cap) {
			return .Overflow
		}
		if len(seg) > 0 {
			if _, err := append(&p.line, ..seg); err != nil {
				return .Memory
			}
		}
		adv := len(seg)
		if has_lf {
			adv += 1
		}
		rest = rest[adv:]
		if has_lf {
			st := sse_line(p, ctx, cb)
			clear(&p.line)
			if st != .Ok {
				return st
			}
		}
	}
	return .Ok
}

// True when no partial line and no undispatched frame remain.
sse_finish :: proc(p: ^Sse) -> bool {
	return len(p.line) == 0 && !p.has_data
}
