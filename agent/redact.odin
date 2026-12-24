package agent

// Secret scrubbing, checked growth buffers and stream guards.
// Values are matched literally. Encoded variants are out of scope (design.md).

import "base:intrinsics"
import "core:mem"
import "core:strconv"

REDACTED_MARKER :: "[redacted]" // public diagnostics (Bukko marker)
REDACTED_DISPLAY :: "[REDACTED]" // secret fields in config descriptions (core/secret.rs)

wipe_bytes :: proc(data: []u8) {
	for i in 0 ..< len(data) {
		intrinsics.volatile_store(&data[i], 0)
	}
}

// --- checked growth buffer -------------------------------------------------------

Buf :: struct {
	data: []u8,
	n:    int,
	a:    mem.Allocator,
}

buf_init :: proc(b: ^Buf, a: mem.Allocator) {
	b^ = Buf {
		a = a,
	}
}

// Wipes and releases the storage. The buffer may be reused afterwards.
buf_release :: proc(b: ^Buf) {
	if b.data != nil {
		wipe_bytes(b.data)
		delete(b.data, b.a)
	}
	b.data = nil
	b.n = 0
}

buf_clear :: proc(b: ^Buf) {
	if b.n > 0 {
		wipe_bytes(b.data[:b.n])
	}
	b.n = 0
}

// Amortized doubling growth. The superseded block is wiped and freed.
buf_reserve :: proc(b: ^Buf, extra: int) -> bool {
	if extra < 0 || b.n > max(int) - extra {
		return false
	}
	need := b.n + extra
	if need <= len(b.data) {
		return true
	}
	newcap := max(64, len(b.data))
	for newcap < need {
		if newcap > max(int) / 2 {
			newcap = need
			break
		}
		newcap *= 2
	}
	fresh, err := make([]u8, newcap, b.a)
	if err != nil {
		return false
	}
	if b.n > 0 {
		copy(fresh, b.data[:b.n])
	}
	if b.data != nil {
		wipe_bytes(b.data)
		delete(b.data, b.a)
	}
	b.data = fresh
	return true
}

buf_append :: proc(b: ^Buf, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	if !buf_reserve(b, len(s)) {
		return false
	}
	copy(b.data[b.n:], s)
	b.n += len(s)
	return true
}

buf_append_byte :: proc(b: ^Buf, c: u8) -> bool {
	if !buf_reserve(b, 1) {
		return false
	}
	b.data[b.n] = c
	b.n += 1
	return true
}

buf_append_uint :: proc(b: ^Buf, v: u64) -> bool {
	tmp: [24]u8
	return buf_append(b, strconv.write_uint(tmp[:], v, 10))
}

buf_append_int :: proc(b: ^Buf, v: i64) -> bool {
	tmp: [24]u8
	return buf_append(b, strconv.write_int(tmp[:], v, 10))
}

// A view valid until the next mutation.
buf_string :: proc(b: ^Buf) -> string {
	if b.n == 0 {
		return ""
	}
	return string(b.data[:b.n])
}

// Removes the first k bytes, wiping the vacated tail.
buf_drop_front :: proc(b: ^Buf, k: int) {
	if k <= 0 {
		return
	}
	if k >= b.n {
		buf_clear(b)
		return
	}
	copy(b.data, b.data[k:b.n])
	wipe_bytes(b.data[b.n - k:b.n])
	b.n -= k
}

// --- secret set ------------------------------------------------------------------

Secrets :: struct {
	values: []string, // borrowed from the caller's config, longest first
	a:      mem.Allocator,
 owned: string,
}

ascii_upper :: proc(c: u8) -> u8 {
	if c >= 'a' && c <= 'z' {
		return c - 32
	}
	return c
}

contains_fold :: proc(hay, needle_upper: string) -> bool {
	if len(needle_upper) == 0 || len(hay) < len(needle_upper) {
		return false
	}
	for i in 0 ..= len(hay) - len(needle_upper) {
		matched := true
		for j in 0 ..< len(needle_upper) {
			if ascii_upper(hay[i + j]) != needle_upper[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

name_is_sensitive :: proc(name: string) -> bool {
	if contains_fold(name, "KEY") || contains_fold(name, "TOKEN") {
		return true
	}
	return contains_fold(name, "SECRET") || contains_fold(name, "PASSWORD")
}

@(private = "file")
env_value_is_secret :: proc(e: Env_Entry, api_var: string, from_extra: bool) -> bool {
	if len(e.value) == 0 {
		return false
	}
	if from_extra {
		return true
	}
	if len(api_var) > 0 && e.name == api_var {
		return true
	}
	return len(e.value) >= 8 && name_is_sensitive(e.name)
}

// Collects the values to scrub from a config. Values stay borrowed.
secrets_collect :: proc(config: Session_Config, a: mem.Allocator) -> (s: Secrets, ok: bool) {
	api := effective_api_key_env(config)
	count := 0
	for e in config.env {
		if env_value_is_secret(e, api, false) {
			count += 1
		}
	}
	for e in config.extra_env {
		if env_value_is_secret(e, api, true) {
			count += 1
		}
	}
	s.a = a
	if count == 0 {
		return s, true
	}
	values, err := make([]string, count, a)
	if err != nil {
		return {}, false
	}
	k := 0
	for e in config.env {
		if env_value_is_secret(e, api, false) {
			values[k] = e.value
			k += 1
		}
	}
	for e in config.extra_env {
		if env_value_is_secret(e, api, true) {
			values[k] = e.value
			k += 1
		}
	}
	// Insertion sort, longest first, so the longest match is preferred.
	for i in 1 ..< len(values) {
		v := values[i]
		j := i
		for j > 0 && len(values[j - 1]) < len(v) {
			values[j] = values[j - 1]
			j -= 1
		}
		values[j] = v
	}
	s.values = values
	return s, true
}

secrets_release :: proc(s: ^Secrets) {
 free_string(s.owned, s.a)
 s.owned = ""
	if s.values != nil {
		delete(s.values, s.a)
	}
	s.values = nil
}

@(private = "file")
match_at :: proc(v: string, text: string, i: int) -> bool {
	return len(v) <= len(text) - i && text[i:i + len(v)] == v
}

// Replaces every covered byte range (overlaps merged) with one marker per run.
scrub_into :: proc(s: ^Secrets, text: string, out: ^Buf) -> bool {
	if len(s.values) == 0 {
		return buf_append(out, text)
	}
	run_end := 0
	in_run := false
	for i in 0 ..< len(text) {
		for v in s.values {
			if match_at(v, text, i) && i + len(v) > run_end {
				run_end = i + len(v)
			}
		}
		if i < run_end {
			if !in_run {
				if !buf_append(out, REDACTED_MARKER) {
					return false
				}
				in_run = true
			}
		} else {
			in_run = false
			if !buf_append_byte(out, text[i]) {
				return false
			}
		}
	}
	return true
}

// Scrubbed exact-size copy owned by `a`. Release with free_string.
scrub_string :: proc(s: ^Secrets, text: string, a: mem.Allocator) -> (out: string, ok: bool) {
	if len(text) == 0 {
		return "", true
	}
	if len(s.values) == 0 {
		return dup_string(text, a)
	}
	tmp: Buf
	buf_init(&tmp, a)
	defer buf_release(&tmp)
	if !scrub_into(s, text, &tmp) {
		return "", false
	}
	return dup_string(buf_string(&tmp), a)
}

// Start of the covered run that contains `pos` (pos < len(data)), else pos.
@(private = "file")
covered_run_start :: proc(s: ^Secrets, data: string, pos: int) -> int {
	run_end := 0
	run_start := 0
	covered_prev := false
	for i in 0 ..= pos {
		for v in s.values {
			if match_at(v, data, i) && i + len(v) > run_end {
				run_end = i + len(v)
			}
		}
		if i < run_end {
			if !covered_prev {
				run_start = i
			}
			covered_prev = true
		} else {
			covered_prev = false
		}
	}
	if pos < run_end {
		return run_start
	}
	return pos
}

// Index where the unresolved tail starts (len(data) when nothing must be held).
// The tail is the earliest suffix that is a proper prefix of a secret, extended
// back to the start of any complete match it touches.
hold_start :: proc(s: ^Secrets, data: string) -> int {
	n := len(data)
	if len(s.values) == 0 || n == 0 {
		return n
	}
	maxlen := len(s.values[0])
	first := 0
	if n > maxlen - 1 {
		first = n - (maxlen - 1)
	}
	h := n
	search: for j in first ..< n {
		rest := data[j:]
		for v in s.values {
			if len(v) > len(rest) && v[:len(rest)] == rest {
				h = j
				break search
			}
		}
	}
	if h == n {
		return n
	}
	return covered_run_start(s, data, h)
}

// --- stream guard (one per channel) ------------------------------------------------

// `fed` counts every raw byte ever appended and `base` every raw byte that has left
// the pending tail (released, replaced, flushed or discarded), so fed - base is
// always pending.n. The session expresses its ordering marks in these coordinates.
Guard :: struct {
	pending: Buf,
	base:    int,
	fed:     int,
}

guard_init :: proc(g: ^Guard, a: mem.Allocator) {
	buf_init(&g.pending, a)
	g.base = 0
	g.fed = 0
}

guard_release :: proc(g: ^Guard) {
	buf_release(&g.pending)
}

guard_holding :: proc(g: ^Guard) -> bool {
	return g.pending.n > 0
}

// Appends raw bytes to the pending tail without releasing anything.
guard_feed :: proc(g: ^Guard, chunk: string) -> bool {
	if !buf_append(&g.pending, chunk) {
		return false
	}
	g.fed += len(chunk)
	return true
}

// Length of the pending prefix that is safe to release.
guard_safe_len :: proc(g: ^Guard, s: ^Secrets) -> int {
	return hold_start(s, buf_string(&g.pending))
}

// Drops the first k pending bytes once the caller has scrubbed and delivered them.
guard_commit :: proc(g: ^Guard, k: int) {
	n := min(max(k, 0), g.pending.n)
	buf_drop_front(&g.pending, n)
	g.base += n
}

// Discards the whole pending tail (snapshot replacement, failure).
guard_discard :: proc(g: ^Guard) {
	g.base += g.pending.n
	buf_clear(&g.pending)
}

// Appends chunk; safe scrubbed text is appended to out and the tail stays pending.
guard_push :: proc(g: ^Guard, s: ^Secrets, chunk: string, out: ^Buf) -> bool {
	if !guard_feed(g, chunk) {
		return false
	}
	h := guard_safe_len(g, s)
	if h > 0 {
		if !scrub_into(s, buf_string(&g.pending)[:h], out) {
			return false
		}
		guard_commit(g, h)
	}
	return true
}

// A snapshot replaces the pending tail, then protects its own suffix.
guard_replace :: proc(g: ^Guard, s: ^Secrets, text: string, out: ^Buf) -> bool {
	guard_discard(g)
	return guard_push(g, s, text, out)
}

guard_flush :: proc(g: ^Guard, s: ^Secrets, out: ^Buf) -> bool {
	ok := scrub_into(s, buf_string(&g.pending), out)
	guard_discard(g)
	return ok
}

// Smallest e >= pos such that no secret match straddles the cut at e. A cut inside
// a covered run moves to the run's end, so a split never separates a secret.
straddle_end :: proc(s: ^Secrets, data: string, pos: int) -> int {
	e := pos
	for {
		moved := false
		for i in 0 ..< min(e, len(data)) {
			for v in s.values {
				if match_at(v, data, i) && i + len(v) > e {
					e = i + len(v)
					moved = true
				}
			}
		}
		if !moved {
			return e
		}
	}
}

// --- diagnostics ---------------------------------------------------------------------

// Error with a scrubbed copy of the message in `a`. Allocation failure yields a
// message-free OutOfMemory error.
sanitize_error :: proc(s: ^Secrets, e: Agent_Error, a: mem.Allocator) -> Agent_Error {
	out := e
	msg, ok := scrub_string(s, e.message, a)
	if !ok {
		// A lost message must not turn an unknown outcome into a known one.
		return Agent_Error{kind = .OutOfMemory, unknown_outcome = e.unknown_outcome}
	}
	out.message = msg
	return out
}

// Redacted description for logs. Never prints env values, arguments, system
// prompt, session ids or the API key. Release with free_string.
describe_config :: proc(config: Session_Config, a: mem.Allocator) -> (text: string, ok: bool) {
	b: Buf
	buf_init(&b, a)
	defer buf_release(&b)
	put :: proc(target: ^Buf, s: string) -> bool {return buf_append(target, s)}
	ok = put(&b, "Session_Config{vendor=") && put(&b, vendor_info(config.vendor).id)
	ok = ok && put(&b, " protocol=") && put(&b, config.protocol_version)
	ok = ok && put(&b, " model=") && put(&b, config.model)
	ok = ok && put(&b, " executable=") && put(&b, config.executable)
	ok = ok && put(&b, " api_key_env=") && put(&b, config.api_key_env)
	ok = ok && put(&b, " arguments=") && buf_append_uint(&b, u64(len(config.arguments)))
	ok = ok && put(&b, " env=[")
	for e, i in config.env {
		ok = ok && (i == 0 || put(&b, ",")) && put(&b, e.name) && put(&b, "=" + REDACTED_DISPLAY)
	}
	ok = ok && put(&b, "] extra_env=[")
	for e, i in config.extra_env {
		ok = ok && (i == 0 || put(&b, ",")) && put(&b, e.name) && put(&b, "=" + REDACTED_DISPLAY)
	}
	ok = ok && put(&b, "] tools=") && buf_append_uint(&b, u64(config.tool_policy))
	ok = ok && put(&b, " permissions=") && buf_append_uint(&b, u64(config.permissions))
	ok = ok && put(&b, " web_search=") && put(&b, "true" if config.web_search else "false")
	if config.access != .Locked {
		ok = ok && put(&b, " access=") && put(&b, access_level_id(config.access))
	}
	ok = ok && put(&b, " retry=") && buf_append_uint(&b, u64(config.retry.max_attempts))
	ok = ok && put(&b, "}")
	if !ok {
		return "", false
	}
	return dup_string(buf_string(&b), a)
}
