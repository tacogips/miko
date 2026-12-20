package claude

// Request construction: validated turn input -> one stdin JSON line, and the
// fixed argument vector. Prompt and system text only ever travel on stdin.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../agent"
import "../process"

// The required executable profile. Tools are disabled, permissions are never
// asked, MCP is empty and session persistence is off. Real CLI compatibility
// is unverified; this vector is what the offline fixture asserts.
FIXED_ARGS :: [?]string{
	"-p",
	"--input-format", "stream-json",
	"--output-format", "stream-json",
	"--verbose",
	"--include-partial-messages",
	"--tools", "",
	"--permission-mode", "dontAsk",
	"--disable-slash-commands",
	"--strict-mcp-config",
	"--mcp-config", "{\"mcpServers\":{}}",
	"--no-session-persistence",
}

MODEL_MAX_BYTES :: 128

validate_input :: proc(input: agent.Turn_Input) -> agent.Agent_Error {
	if len(input.images) != 0 || input.output_schema_json != "" || input.effort_override != .Unset {
		return make_error(.UnsupportedCapability, 0, "unsupported turn input")
	}
	if input.model_override != "" && !valid_model(input.model_override) {
		return make_error(.InvalidParams, 0, "invalid model")
	}
	if !utf8.valid_string(input.prompt) || len(strings.trim_space(input.prompt)) == 0 {
		return make_error(.InvalidParams, 0, "prompt must be nonblank UTF-8")
	}
	return agent.Agent_Error{}
}

// --- JSON string encoding ------------------------------------------------------
// The request is sized exactly first, then written once into storage that
// never grows. A growing buffer would strand an unwiped copy of the prompt in
// scratch on every reallocation.

// json_body_len is the encoded length of s between the quotes.
@(private = "file")
json_body_len :: proc(s: string) -> int {
	n := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"', '\\', '\n', '\r', '\t', 8, 12:
			n += 2
		case:
			n += 6 if ch < 0x20 else 1
		}
	}
	return n
}

@(private = "file")
Out :: struct {
	buf: []u8,
	n:   int,
}

@(private = "file")
out_raw :: proc(o: ^Out, s: string) {
	copy(o.buf[o.n:], s)
	o.n += len(s)
}

@(private = "file")
out_byte :: proc(o: ^Out, b: u8) {
	o.buf[o.n] = b
	o.n += 1
}

// out_body writes s as JSON string content (no quotes). Capacity was
// computed by json_body_len, so no write can run past buf.
@(private = "file")
out_body :: proc(o: ^Out, s: string) {
	hex := "0123456789abcdef"
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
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
		case 8:
			out_raw(o, "\\b")
		case 12:
			out_raw(o, "\\f")
		case:
			if ch < 0x20 {
				out_raw(o, "\\u00")
				out_byte(o, hex[ch >> 4])
				out_byte(o, hex[ch & 15])
			} else {
				out_byte(o, ch)
			}
		}
	}
}

@(private = "file")
REQ_PREFIX :: `{"type":"user","message":{"role":"user","content":[`
@(private = "file")
REQ_BLOCK_OPEN :: `{"type":"text","text":"`
@(private = "file")
REQ_BLOCK_CLOSE :: `"}`
@(private = "file")
REQ_SUFFIX :: "]}}\n"
@(private = "file")
REQ_INSTRUCTIONS :: "Instructions:\n"

// build_request encodes the single stdin record plus LF. Returned storage is
// exactly sized, scratch-owned, and wiped by the caller after the attempt.
// Every rejection happens before any byte of prompt data is copied.
build_request :: proc(h: ^Handle, input: agent.Turn_Input, a: mem.Allocator) -> (req: []u8, err: agent.Agent_Error) {
	frame_cap := h.limits.max_frame_bytes
	if u64(len(input.prompt)) + u64(len(h.system_prompt)) >= frame_cap {
		return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	total := len(REQ_PREFIX) + len(REQ_BLOCK_OPEN) + json_body_len(input.prompt) +
	         len(REQ_BLOCK_CLOSE) + len(REQ_SUFFIX)
	if h.system_prompt != "" {
		// A separate user-role block, then a comma.
		total += len(REQ_BLOCK_OPEN) + json_body_len(REQ_INSTRUCTIONS) + json_body_len(h.system_prompt) +
		         len(REQ_BLOCK_CLOSE) + 1
	}
	if u64(total) > frame_cap {
		return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	buf, merr := make([]u8, total, a)
	if merr != nil {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	o := Out{buf = buf}
	out_raw(&o, REQ_PREFIX)
	if h.system_prompt != "" {
		out_raw(&o, REQ_BLOCK_OPEN)
		out_body(&o, REQ_INSTRUCTIONS)
		out_body(&o, h.system_prompt)
		out_raw(&o, REQ_BLOCK_CLOSE)
		out_byte(&o, ',')
	}
	out_raw(&o, REQ_BLOCK_OPEN)
	out_body(&o, input.prompt)
	out_raw(&o, REQ_BLOCK_CLOSE)
	out_raw(&o, REQ_SUFFIX)
	if o.n != total {
		// Unreachable by construction; fail closed and wipe rather than send.
		mem.zero_explicit(raw_data(buf), len(buf))
		return nil, make_error(.Internal, 0, "request sizing mismatch")
	}
	return buf, agent.Agent_Error{}
}

// --- argument vector -----------------------------------------------------------

// EFFORT_FLAG and EFFORT_MEDIUM are the only effort switch this driver can
// emit: one pair, after the optional model pair, for Effort.Medium only.
EFFORT_FLAG :: "--effort"
EFFORT_MEDIUM :: "medium"

// Layout is the single layout calculation behind open-time preflight, PATH
// component checks, absolute executable checks and argv construction.
Layout :: struct {
	entries: int, // argv entries, excluding the terminator
	bytes:   int, // argv storage: strings with NULs, pointers and terminator
}

// argv_layout sizes the argument vector. model_len 0 omits the --model pair;
// medium adds exactly the --effort medium pair.
argv_layout :: proc(exe_len, model_len: int, medium: bool) -> Layout {
	l := Layout{entries = 1 + len(FIXED_ARGS), bytes = exe_len + 1 + size_of(cstring)}
	for arg in FIXED_ARGS {
		l.bytes += len(arg) + 1 + size_of(cstring)
	}
	if model_len > 0 {
		l.entries += 2
		l.bytes += len("--model") + 1 + model_len + 1 + 2 * size_of(cstring)
	}
	if medium {
		l.entries += 2
		l.bytes += len(EFFORT_FLAG) + 1 + len(EFFORT_MEDIUM) + 1 + 2 * size_of(cstring)
	}
	l.bytes += size_of(cstring) // argv terminator
	return l
}

// argv_entries is the number of argv entries (excluding the terminator).
argv_entries :: proc(with_model: bool, medium := false) -> int {
	return argv_layout(0, 1 if with_model else 0, medium).entries
}

// argv_storage_bytes is the storage of the argument vector. model_len 0 omits
// the --model pair.
argv_storage_bytes :: proc(exe_len, model_len: int, medium := false) -> int {
	return argv_layout(exe_len, model_len, medium).bytes
}

// build_argv assembles argv (argv[0] is the executable path). The selected
// model is appended only when nonempty; --effort medium only for Medium.
build_argv :: proc(h: ^Handle, model: string, a: mem.Allocator) -> (argv: [^]cstring, err: agent.Agent_Error) {
	medium := h.effort == .Medium
	if h.effort != .Unset && !medium {
		return nil, make_error(.UnsupportedCapability, 0, "unsupported effort")
	}
	if medium && (model == "" || model != h.model) {
		return nil, make_error(.InvalidParams, 0, "medium effort requires the configured model")
	}
	layout := argv_layout(len(string(h.exe)), len(model), medium)
	entries := layout.entries
	if entries + h.env_count > process.ARG_ENV_ENTRY_LIMIT {
		return nil, make_error(.InvalidParams, 0, "too many arguments")
	}
	if layout.bytes + h.env_bytes > process.ARG_ENV_BYTES_LIMIT {
		return nil, make_error(.InvalidParams, 0, "arguments exceed the size limit")
	}
	vec, verr := make([]cstring, entries + 1, a)
	if verr != nil {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	n := 0
	vec[n] = h.exe
	n += 1
	for arg in FIXED_ARGS {
		cs, ok := process.to_cstr(arg, a)
		if !ok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		vec[n] = cs
		n += 1
	}
	if model != "" {
		flag, fok := process.to_cstr("--model", a)
		value, vok := process.to_cstr(model, a)
		if !fok || !vok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		vec[n] = flag
		vec[n + 1] = value
		n += 2
	}
	if medium {
		flag, fok := process.to_cstr(EFFORT_FLAG, a)
		value, vok := process.to_cstr(EFFORT_MEDIUM, a)
		if !fok || !vok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		vec[n] = flag
		vec[n + 1] = value
		n += 2
	}
	vec[n] = nil
	return raw_data(vec), agent.Agent_Error{}
}
