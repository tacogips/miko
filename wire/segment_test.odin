package wire

import "core:testing"

// Independent differential tests: the segmenter plus take_bytes, driven with
// every chunking of a stream, must agree with a byte-at-a-time model.

@(private = "file")
model_accepts :: proc(stream: []u8, frame_cap, total_cap: u64) -> (ok: bool, frame, total: u64) {
	for b in stream {
		if b == '\n' {
			if total + 1 > total_cap {
				return false, frame, total
			}
			total += 1
			frame = 0
			continue
		}
		if frame + 1 > frame_cap || total + 1 > total_cap {
			return false, frame, total
		}
		frame += 1
		total += 1
	}
	return true, frame, total
}

@(private = "file")
feed_chunked :: proc(stream: []u8, chunk: int, frame_cap, total_cap: u64) -> (ok: bool, c: Stream_Counters) {
	pos := 0
	for pos < len(stream) {
		end := min(pos + chunk, len(stream))
		rest := stream[pos:end]
		for len(rest) > 0 {
			seg, lf := next_segment(rest)
			if !take_bytes(&c, u64(len(seg)), lf, frame_cap, total_cap) {
				return false, c
			}
			rest = rest[len(seg):]
			if lf {
				rest = rest[1:]
			}
		}
		pos = end
	}
	return true, c
}

@(test)
chunking_matches_byte_model :: proc(t: ^testing.T) {
	alphabet := [3]u8{'a', '\r', '\n'}
	// every stream of length <= 7 over {a, CR, LF}
	for length in 0 ..= 7 {
		count := 1
		for _ in 0 ..< length {
			count *= 3
		}
		for code in 0 ..< count {
			stream: [7]u8
			x := code
			for i in 0 ..< length {
				stream[i] = alphabet[x % 3]
				x /= 3
			}
			s := stream[:length]
			for frame_cap in u64(0) ..= 4 {
				for total_cap in u64(0) ..= 8 {
					want_ok, want_frame, want_total := model_accepts(s, frame_cap, total_cap)
					for chunk in 1 ..= 8 {
						got_ok, c := feed_chunked(s, chunk, frame_cap, total_cap)
						testing.expectf(t, got_ok == want_ok, "accept mismatch len=%d code=%d fc=%d tc=%d chunk=%d", length, code, frame_cap, total_cap, chunk)
						if want_ok && got_ok {
							testing.expectf(t, c.frame == want_frame && c.total == want_total, "counter mismatch len=%d code=%d chunk=%d", length, code, chunk)
						}
					}
				}
			}
		}
	}
}

@(test)
next_segment_reassembles_input :: proc(t: ^testing.T) {
	cases := [?]string{"", "\n", "a", "a\n", "\n\n", "ab\ncd", "a\r\nb\r\n", "\x00\n\xff"}
	for text in cases {
		rest := transmute([]u8)text
		total := 0
		for len(rest) > 0 {
			seg, lf := next_segment(rest)
			total += len(seg)
			rest = rest[len(seg):]
			if lf {
				testing.expect(t, len(rest) > 0 && rest[0] == '\n')
				rest = rest[1:]
				total += 1
			}
		}
		testing.expectf(t, total == len(text), "lost bytes in %q", text)
	}
}
