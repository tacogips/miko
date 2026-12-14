package claude

// Request construction: validated turn input -> one stdin JSON line, and the
// fixed argument vector. Prompt and system text only ever travel on stdin.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../agent"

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

@(private = "file")
put :: proc(buf: ^[dynamic]u8, s: string) -> bool {
	_, err := append(buf, ..transmute([]u8)s)
	return err == nil
}

// put_json_string appends s as a quoted JSON string.
@(private = "file")
put_json_string :: proc(buf: ^[dynamic]u8, s: string) -> bool {
	HEX := "0123456789abcdef"
	if !put(buf, "\"") {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		ok := true
		switch ch {
		case '"':
			ok = put(buf, "\\\"")
		case '\\':
			ok = put(buf, "\\\\")
		case '\n':
			ok = put(buf, "\\n")
		case '\r':
			ok = put(buf, "\\r")
		case '\t':
			ok = put(buf, "\\t")
		case 8:
			ok = put(buf, "\\b")
		case 12:
			ok = put(buf, "\\f")
		case:
			if ch < 0x20 {
				esc := [6]u8{'\\', 'u', '0', '0', HEX[ch >> 4], HEX[ch & 15]}
				ok = put(buf, string(esc[:]))
			} else {
				_, err := append(buf, ch)
				ok = err == nil
			}
		}
		if !ok {
			return false
		}
	}
	return put(buf, "\"")
}

// build_request encodes the single stdin record plus LF. Returned storage is
// scratch-owned and wiped by the caller after the attempt.
build_request :: proc(h: ^Handle, input: agent.Turn_Input, a: mem.Allocator) -> (req: []u8, err: agent.Agent_Error) {
	frame_cap := h.limits.max_frame_bytes
	if u64(len(input.prompt)) + u64(len(h.system_prompt)) >= frame_cap {
		return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	buf, merr := make([dynamic]u8, 0, len(input.prompt) + len(h.system_prompt) + 256, a)
	if merr != nil {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	ok := put(&buf, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[")
	if ok && h.system_prompt != "" {
		// An allocation failure here must surface; an empty block would
		// silently drop the caller's instructions.
		instructions, ierr := strings.concatenate({"Instructions:\n", h.system_prompt}, a)
		if ierr != nil {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		ok = put(&buf, "{\"type\":\"text\",\"text\":") &&
		     put_json_string(&buf, instructions) &&
		     put(&buf, "},")
	}
	ok = ok && put(&buf, "{\"type\":\"text\",\"text\":") && put_json_string(&buf, input.prompt) && put(&buf, "}]}}\n")
	if !ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	if u64(len(buf)) > frame_cap {
		return nil, make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	return buf[:], agent.Agent_Error{}
}

// build_argv assembles argv (argv[0] is the executable path). The selected
// model is appended only when nonempty.
build_argv :: proc(h: ^Handle, model: string, a: mem.Allocator) -> (argv: [^]cstring, err: agent.Agent_Error) {
	entries := 1 + len(FIXED_ARGS)
	if model != "" {
		entries += 2
	}
	if entries + h.env_count > ARG_ENV_ENTRY_LIMIT {
		return nil, make_error(.InvalidParams, 0, "too many arguments")
	}
	bytes := len(string(h.exe)) + 1 + size_of(cstring)
	for arg in FIXED_ARGS {
		bytes += len(arg) + 1 + size_of(cstring)
	}
	if model != "" {
		bytes += len("--model") + 1 + len(model) + 1 + 2 * size_of(cstring)
	}
	bytes += size_of(cstring) // argv terminator
	if bytes + h.env_bytes > ARG_ENV_BYTES_LIMIT {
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
		cs, ok := to_cstr(arg, a)
		if !ok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		vec[n] = cs
		n += 1
	}
	if model != "" {
		flag, fok := to_cstr("--model", a)
		value, vok := to_cstr(model, a)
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
