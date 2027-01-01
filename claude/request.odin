package claude

// Request construction: validated turn input -> one stdin JSON line, and the
// fixed argument vector. Prompt and system text only ever travel on stdin.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../agent"
import "../process"

// The required executable profile at .Locked. Tools are disabled, permissions are never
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

MODEL_MAX_BYTES :: agent.MODEL_LIMIT

// The fixed part of a tool level: the same transport switches, then the
// permission mode. No --tools pair, so the CLI offers its own tools. The two
// confined levels load no settings, so ambient allow rules cannot widen them.
@(private = "file")
TOOL_HEAD :: [?]string{
	"-p",
	"--input-format", "stream-json",
	"--output-format", "stream-json",
	"--verbose",
	"--include-partial-messages",
}
@(private = "file")
TOOL_TAIL :: [?]string{
	"--disable-slash-commands",
	"--strict-mcp-config",
	"--mcp-config", "{\"mcpServers\":{}}",
	"--no-session-persistence",
}

ARGS_MAX :: 18
#assert(len(FIXED_ARGS)+1 <= ARGS_MAX)
#assert(len(TOOL_HEAD)+4+len(TOOL_TAIL)+1 <= ARGS_MAX)

// The permission mode a level requests, and that the init record must report.
// .Locked keeps the mode already in FIXED_ARGS.
permission_mode :: proc(access: agent.Access_Level) -> string {
	switch access {
	case .Locked:
		return "dontAsk"
	case .ReadOnly:
		return "plan"
	case .WorkspaceWrite:
		return "acceptEdits"
	case .DangerFullAccess:
		return "bypassPermissions"
	}
	return "dontAsk"
}

// fixed_args is the only source of the fixed part of the argument vector.
fixed_args :: proc(access: agent.Access_Level, out: ^[ARGS_MAX]string, conversation: Conversation_Options = {}) -> int {
	n := 0
	add :: proc(out: ^[ARGS_MAX]string, n: ^int, values: ..string) {
		assert(len(values) <= len(out^) - n^)
		for value in values {
			out[n^] = value
			n^ += 1
		}
	}
	if access == .Locked || access > .DangerFullAccess {
		locked := FIXED_ARGS
		add(out, &n, ..locked[:])
	} else {
		head := TOOL_HEAD
		tail := TOOL_TAIL
		add(out, &n, ..head[:])
		add(out, &n, "--permission-mode", permission_mode(access))
		if access != .DangerFullAccess {
			add(out, &n, "--setting-sources", "")
		}
		add(out, &n, ..tail[:])
	}
	if conversation.mode != .Ephemeral {
		n -= 1 // --no-session-persistence is the last argument of each profile
		if conversation.mode == .Resume {add(out, &n, "--resume", conversation.resume_id)}
	}
	return n
}

validate_input :: proc(input: agent.Turn_Input) -> agent.Agent_Error {
	if input.output_schema_json != "" || input.effort_override != .Unset {
		return make_error(.UnsupportedCapability, 0, "unsupported turn input")
	}
	if input.model_override != "" && !valid_model(input.model_override) {
		return make_error(.InvalidParams, 0, "invalid model")
	}
	if !utf8.valid_string(input.prompt) || (len(input.images) == 0 && len(strings.trim_space(input.prompt)) == 0) {
		return make_error(.InvalidParams, 0, "prompt must be nonblank UTF-8")
	}
	return agent.check_images(input.images, agent.default_image_limits(), "")
}

// --- JSON string encoding ------------------------------------------------------
// The request is sized exactly first, then written once into storage that
// never grows. A growing buffer would strand an unwiped copy of the prompt in
// scratch on every reallocation.

@(private = "file")
Out :: struct {
	buf: []u8, // nil counts bytes without storing them
	n:   int,
}

@(private = "file")
out_raw :: proc(o: ^Out, s: string) {
	if o.buf != nil {
		copy(o.buf[o.n:], s)
	}
	o.n += len(s)
}

@(private = "file")
out_byte :: proc(o: ^Out, b: u8) {
	if o.buf != nil {
		o.buf[o.n] = b
	}
	o.n += 1
}

// out_body writes or counts s as JSON string content (no quotes).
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
@(private = "file")
REQ_IMAGE_OPEN :: `{"type":"image","source":{"type":"base64","media_type":"`
@(private = "file")
REQ_IMAGE_DATA :: `","data":"`
@(private = "file")
REQ_IMAGE_CLOSE :: `"}}`

// Every byte expands at most six times, so no count of an admitted input can
// overflow, including where int has 32 bits.
@(private = "file")
REQ_FIXED_BOUND :: len(REQ_PREFIX) + 2 * (len(REQ_BLOCK_OPEN) + len(REQ_BLOCK_CLOSE)) +
	6 * len(REQ_INSTRUCTIONS) + len(",") + len(REQ_SUFFIX) + agent.IMAGE_TOTAL_LIMIT +
	agent.IMAGE_COUNT_LIMIT * (1 + 127 + len(REQ_IMAGE_OPEN) + len(REQ_IMAGE_DATA) + len(REQ_IMAGE_CLOSE))
#assert(REQ_FIXED_BOUND + 6 * MAX_TURN_LIMIT < max(i32))

// out_record is the single record layout behind sizing and writing.
@(private = "file")
out_record :: proc(o: ^Out, prompt, system_prompt: string, with_system: bool, images: []agent.Image_Input = nil) {
	out_raw(o, REQ_PREFIX)
	if with_system {
		// A separate user-role block, then a comma.
		out_raw(o, REQ_BLOCK_OPEN)
		out_body(o, REQ_INSTRUCTIONS)
		out_body(o, system_prompt)
		out_raw(o, REQ_BLOCK_CLOSE)
		out_byte(o, ',')
	}
	with_text := len(images) == 0 || !agent.is_blank(prompt)
	if with_text {
		out_raw(o, REQ_BLOCK_OPEN)
		out_body(o, prompt)
		out_raw(o, REQ_BLOCK_CLOSE)
	}
	for img, i in images {
		if with_text || i > 0 {
			out_byte(o, ',')
		}
		out_raw(o, REQ_IMAGE_OPEN)
		out_raw(o, img.mime_type)
		out_raw(o, REQ_IMAGE_DATA)
		out_raw(o, img.data_base64)
		out_raw(o, REQ_IMAGE_CLOSE)
	}
	out_raw(o, REQ_SUFFIX)
}

// request_bytes measures the stdin record, including its final LF, that the
// driver would write for these strings. An empty system_prompt adds no block.
// It returns (size, true) when 1 <= frame_cap <= MAX_TURN_LIMIT and the record
// fits, otherwise (0, false). Pass the max_frame_bytes given to the driver.
// A zero driver option selects DEFAULT_FRAME_BYTES, but zero is rejected here.
// Success says nothing about input validity. The strings are only read, and
// nothing is allocated, retained or logged.
request_bytes :: proc(prompt, system_prompt: string, frame_cap: u64) -> (size: u64, ok: bool) {
	if frame_cap < 1 || frame_cap > MAX_TURN_LIMIT {
		return 0, false
	}
	with_system := system_prompt != ""
	fixed: Out
	out_record(&fixed, "", "", with_system)
	// Reject raw lengths that cannot fit before reading either string.
	left := frame_cap
	if u64(fixed.n) > left {
		return 0, false
	}
	left -= u64(fixed.n)
	if u64(len(prompt)) > left {
		return 0, false
	}
	left -= u64(len(prompt))
	if u64(len(system_prompt)) > left {
		return 0, false
	}
	count: Out
	out_record(&count, prompt, system_prompt, with_system)
	if u64(count.n) > frame_cap {
		return 0, false
	}
	return u64(count.n), true
}

// build_request encodes the single stdin record plus LF. Returned storage is
// exactly sized, scratch-owned, and wiped by the caller after the attempt.
// Every rejection happens before any byte of prompt data is copied.
build_request :: proc(h: ^Handle, input: agent.Turn_Input, a: mem.Allocator) -> (req: []u8, err: agent.Agent_Error) {
	total, fits := request_bytes(input.prompt, h.system_prompt, h.limits.max_frame_bytes)
	if !fits {
		return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	if len(input.images) > 0 {
		// The text fits its own budget; the whole record has the hard one.
		count: Out
		out_record(&count, input.prompt, h.system_prompt, h.system_prompt != "", input.images)
		if u64(count.n) > MAX_TURN_LIMIT {
			return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
		}
		total = u64(count.n)
	}
	// Only storage of the session's own scratch outlives this call.
	cached := h.scratch.procedure != nil && a == h.scratch
	buf: []u8
	if cached && u64(len(h.request)) >= total {
		buf = h.request[:int(total)]
	} else {
		fresh, merr := make([]u8, int(total), a)
		if merr != nil {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		if cached {
			h.request = fresh
		}
		buf = fresh
	}
	o := Out{buf = buf}
	out_record(&o, input.prompt, h.system_prompt, h.system_prompt != "", input.images)
	if o.n != int(total) {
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
argv_layout :: proc(exe_len, model_len: int, medium: bool, access: agent.Access_Level = .Locked, conversation: Conversation_Options = {}) -> Layout {
	fixed: [ARGS_MAX]string
	count := fixed_args(access, &fixed, conversation)
	l := Layout{entries = 1 + count, bytes = exe_len + 1 + size_of(cstring)}
	for arg in fixed[:count] {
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
argv_entries :: proc(with_model: bool, medium := false, access: agent.Access_Level = .Locked, conversation: Conversation_Options = {}) -> int {
	return argv_layout(0, 1 if with_model else 0, medium, access, conversation).entries
}

// argv_storage_bytes is the storage of the argument vector. model_len 0 omits
// the --model pair.
argv_storage_bytes :: proc(exe_len, model_len: int, medium := false, access: agent.Access_Level = .Locked, conversation: Conversation_Options = {}) -> int {
	return argv_layout(exe_len, model_len, medium, access, conversation).bytes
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
	conversation := Conversation_Options{h.conversation, string(h.resume_id)}
	if !agent.valid_conversation(conversation) {
		return nil, make_error(.InvalidParams, 0, "invalid driver options")
	}
	layout := argv_layout(len(string(h.exe)), len(model), medium, h.access, conversation)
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
	fixed: [ARGS_MAX]string
	count := fixed_args(h.access, &fixed, conversation)
	for arg,i in fixed[:count] {
		if conversation.mode == .Resume && i == count-1 {
			vec[n] = h.resume_id
			n += 1
			continue
		}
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
