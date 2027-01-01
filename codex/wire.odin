package codex

// Request encoding and the pure helpers around it. Everything here is
// deterministic and I/O free. Encoded frames are single-line JSON objects
// terminated by LF. Sensitive buffers are wiped when superseded or released.

import "core:mem"
import "core:strconv"
import "core:unicode/utf8"

import "../agent"
import "../process"
import "../wire"

// Wbuf is an append-only byte buffer. Growth allocates a fresh block, copies,
// wipes the superseded block and frees it, so no stale copy of a prompt or
// frame survives a reallocation.
Wbuf :: struct {
	data: []u8,
	n:    int,
	a:    mem.Allocator,
	count_only: bool,
}

wb_init :: proc(b: ^Wbuf, a: mem.Allocator) {
	b.a = a
}

wb_reserve :: proc(b: ^Wbuf, extra: int) -> bool {
	need := b.n + extra
	if need <= len(b.data) {
		return true
	}
	size := max(need, max(len(b.data) * 2, 256))
	fresh, err := make([]u8, size, b.a)
	if err != nil {
		return false
	}
	copy(fresh, b.data[:b.n])
	wb_wipe_block(b)
	b.data = fresh
	return true
}

@(private = "file")
wb_wipe_block :: proc(b: ^Wbuf) {
	if len(b.data) > 0 {
		mem.zero_explicit(raw_data(b.data), len(b.data))
		delete(b.data, b.a)
		b.data = nil
	}
}

// wb_release wipes and frees the storage.
wb_release :: proc(b: ^Wbuf) {
	wb_wipe_block(b)
	b.n = 0
}

// wb_clear wipes the used bytes and keeps the capacity.
wb_clear :: proc(b: ^Wbuf) {
	if b.n > 0 {
		mem.zero_explicit(raw_data(b.data), b.n)
	}
	b.n = 0
}

// wb_truncate wipes the bytes at and after n and keeps the earlier frames, so a
// rejected request never disturbs a frame that is already queued and marked.
wb_truncate :: proc(b: ^Wbuf, n: int) {
	if n < 0 || n >= b.n {
		return
	}
	mem.zero_explicit(raw_data(b.data[n:b.n]), b.n - n)
	b.n = n
}

// wb_drop_front removes the first `off` bytes: the rest moves to the front and
// the vacated tail is wiped before it can be reused.
wb_drop_front :: proc(b: ^Wbuf, off: int) {
	if off <= 0 || off > b.n {
		return
	}
	keep := b.n - off
	if keep > 0 {
		copy(b.data[:keep], b.data[off:b.n])
	}
	mem.zero_explicit(raw_data(b.data[keep:b.n]), off)
	b.n = keep
}

wb_put :: proc(b: ^Wbuf, s: string) -> bool {
	if b.count_only {
		b.n += len(s)
		return true
	}
	if len(s) == 0 {
		return true
	}
	if !wb_reserve(b, len(s)) {
		return false
	}
	copy(b.data[b.n:], s)
	b.n += len(s)
	return true
}

wb_put_bytes :: proc(b: ^Wbuf, s: []u8) -> bool {
	if b.count_only {
		b.n += len(s)
		return true
	}
	if len(s) == 0 {
		return true
	}
	if !wb_reserve(b, len(s)) {
		return false
	}
	copy(b.data[b.n:], s)
	b.n += len(s)
	return true
}

wb_put_byte :: proc(b: ^Wbuf, c: u8) -> bool {
	if b.count_only {
		b.n += 1
		return true
	}
	if !wb_reserve(b, 1) {
		return false
	}
	b.data[b.n] = c
	b.n += 1
	return true
}

wb_string :: proc(b: ^Wbuf) -> string {
	return string(b.data[:b.n])
}

wb_put_int :: proc(b: ^Wbuf, v: i64) -> bool {
	tmp: [24]u8
	return wb_put(b, strconv.write_int(tmp[:], v, 10))
}

// wb_put_json writes s as a quoted JSON string. s must be valid UTF-8.
wb_put_json :: proc(b: ^Wbuf, s: string) -> bool {
	HEX := "0123456789abcdef"
	if !wb_put_byte(b, '"') {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		ok := true
		switch ch {
		case '"':
			ok = wb_put(b, "\\\"")
		case '\\':
			ok = wb_put(b, "\\\\")
		case '\n':
			ok = wb_put(b, "\\n")
		case '\r':
			ok = wb_put(b, "\\r")
		case '\t':
			ok = wb_put(b, "\\t")
		case 8:
			ok = wb_put(b, "\\b")
		case 12:
			ok = wb_put(b, "\\f")
		case:
			if ch < 0x20 {
				esc := [6]u8{'\\', 'u', '0', '0', HEX[ch >> 4], HEX[ch & 15]}
				ok = wb_put_bytes(b, esc[:])
			} else {
				ok = wb_put_byte(b, ch)
			}
		}
		if !ok {
			return false
		}
	}
	return wb_put_byte(b, '"')
}

// --- fixed protocol text -----------------------------------------------------------

ID_INITIALIZE :: 1
ID_THREAD :: 2
ID_TURN :: 3
ID_INTERRUPT :: 4

// The restricted thread configuration. It disables every tool surface this
// driver can name. A real executable must additionally be an assured
// restricted profile (Options.trusted_profile); no RPC capability exists that
// proves it, and this fixed text is only what the offline fixture asserts.
THREAD_CONFIG :: `{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,` +
	`"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,` +
	`"web_search_request":false,"apps":false,"collab":false,"dynamic_tools":false}}`

// The thread configuration of a tool level. The tool features of THREAD_CONFIG
// stay on; web search, MCP, apps and subagents stay off, because a subagent
// thread would be outside this turn's identity scope.
THREAD_CONFIG_TOOLS :: `{"web_search":"disabled","mcp_servers":{},` +
	`"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}`

DENIED_TEXT :: "permission request denied"
RETRY_TEXT :: "Codex reported a transient error and is retrying"

effort_string :: proc(e: agent.Effort) -> (s: string, set: bool) {
	switch e {
	case .Unset:  return "", false
	case .None:   return "none", true
	case .Low:    return "low", true
	case .Medium: return "medium", true
	case .High:   return "high", true
	case .XHigh:  return "xhigh", true
	case .Max:    return "max", true
	}
	return "", false
}

// --- text validation ---------------------------------------------------------------------
// Path confinement, clean absolute paths and NUL/UTF-8 checks live in process.

has_line_break :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == '\n' || s[i] == '\r' {
			return true
		}
	}
	return false
}

// --- identity scope ---------------------------------------------------------------------

// Ident is what a notice or request claims about its thread and turn.
Ident :: struct {
	thread, turn:           string,
	have_thread, have_turn: bool,
	conflict:               bool, // aliases disagree or are not nonblank strings
}

// scope_classify is the single place identities are compared. Match needs both
// identities present, nonblank, exactly equal to the bound pair and the turn
// bound. Nothing wildcard-matches.
scope_classify :: proc(thread_bound: bool, bound_thread: string, turn_bound: bool, bound_turn: string, id: Ident) -> Scope {
	if id.conflict {
		return .Conflict
	}
	if !id.have_thread || !id.have_turn || len(id.thread) == 0 || len(id.turn) == 0 {
		return .Missing
	}
	if !thread_bound || id.thread != bound_thread {
		return .Foreign
	}
	if !turn_bound {
		return .Candidate
	}
	if id.turn != bound_turn {
		return .Foreign
	}
	return .Match
}

// --- request builders -----------------------------------------------------------------

Req_Id :: struct {
	is_str: bool,
	i:      i64,
	s:      string,
}

put_req_id :: proc(b: ^Wbuf, id: Req_Id) -> bool {
	if id.is_str {
		return wb_put_json(b, id.s)
	}
	return wb_put_int(b, id.i)
}

build_initialize :: proc(b: ^Wbuf) -> bool {
	return wb_put(b, `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"miko","version":"1.0"}}}` + "\n")
}

build_initialized :: proc(b: ^Wbuf) -> bool {
	return wb_put(b, `{"method":"initialized","params":{}}` + "\n")
}

build_thread_start :: proc(b: ^Wbuf, cwd, model: string, access: agent.Access_Level = .Locked, ephemeral := true) -> bool {
	return wb_put(b, `{"id":2,"method":"thread/start","params":{"ephemeral":`) &&
	       wb_put(b, "true" if ephemeral else "false") && wb_put_byte(b, ',') &&
	       put_thread_limits(b, cwd, model, access) && wb_put(b, "}}\n")
}

build_thread_resume :: proc(b: ^Wbuf, id, cwd, model: string, access: agent.Access_Level) -> bool {
	return wb_put(b, `{"id":2,"method":"thread/resume","params":{"threadId":`) &&
	       wb_put_json(b, id) && wb_put(b, `,"excludeTurns":true,`) &&
	       put_thread_limits(b, cwd, model, access) && wb_put(b, "}}\n")
}

build_thread_end :: proc(b: ^Wbuf, id: string, how: Conversation_End) -> bool {
	method := "thread/delete" if how == .Delete else "thread/archive"
	return wb_put(b, `{"id":2,"method":"`) && wb_put(b, method) &&
	       wb_put(b, `","params":{"threadId":`) && wb_put_json(b, id) && wb_put(b, "}}\n")
}

put_thread_limits :: proc(b: ^Wbuf, cwd, model: string, access: agent.Access_Level) -> bool {
	sandbox, config := "read-only", THREAD_CONFIG
	if access != .Locked {
		sandbox, config = agent.access_level_id(access), THREAD_CONFIG_TOOLS
	}
	ok := wb_put(b, `"cwd":`) &&
	      wb_put_json(b, cwd) &&
	      wb_put(b, `,"sandbox":"`) && wb_put(b, sandbox) &&
	      wb_put(b, `","approvalPolicy":"never","config":`) && wb_put(b, config)
	if ok && model != "" {
		ok = wb_put(b, `,"model":`) && wb_put_json(b, model)
	}
	return ok
}

build_interrupt :: proc(b: ^Wbuf, thread, turn: string) -> bool {
	return wb_put(b, `{"id":4,"method":"turn/interrupt","params":{"threadId":`) &&
	       wb_put_json(b, thread) &&
	       wb_put(b, `,"turnId":`) &&
	       wb_put_json(b, turn) &&
	       wb_put(b, "}}\n")
}

build_steer :: proc(b: ^Wbuf, id: u32, thread, turn, text: string) -> bool {
	return wb_put(b, `{"jsonrpc":"2.0","id":`) &&
	       put_req_id(b, {i = i64(id)}) &&
	       wb_put(b, `,"method":"turn/steer","params":{"threadId":`) &&
	       wb_put_json(b, thread) &&
	       wb_put(b, `,"expectedTurnId":`) &&
	       wb_put_json(b, turn) &&
	       wb_put(b, `,"input":[{"type":"text","text":`) &&
	       wb_put_json(b, text) &&
	       wb_put(b, "}]}}\n")
}

// Denial responses. method must be one of the known approval methods.
known_request_result :: proc(method: string) -> (result: string, known: bool) {
	switch method {
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval":
		return `{"decision":"denied"}`, true
	case "item/permissions/requestApproval":
		return `{"permissions":{},"strictAutoReview":true}`, true
	case "item/tool/requestUserInput":
		return `{"answers":{}}`, true
	case "item/tool/call":
		return `{"success":false,"contentItems":[]}`, true
	case "mcpServer/elicitation/request":
		return `{"action":"decline"}`, true
	}
	return "", false
}

build_response :: proc(b: ^Wbuf, id: Req_Id, method: string) -> bool {
	result, known := known_request_result(method)
	if !wb_put(b, `{"id":`) || !put_req_id(b, id) {
		return false
	}
	if known {
		return wb_put(b, `,"result":`) && wb_put(b, result) && wb_put(b, "}\n")
	}
	return wb_put(b, `,"error":{"code":-32601,"message":"method not supported"}}` + "\n")
}

// Turn_Plan is the validated, resolved description of one turn/start.
Turn_Plan :: struct {
	model:   string,
	effort:  string,
	has_eff: bool,
}

// validate_turn checks everything that can be checked before any byte is
// written. Only the output-schema structure check allocates, in a wiping arena
// over scratch. root is the trusted workspace.
validate_turn :: proc(input: agent.Turn_Input, root: string, frame_cap: u64, scratch: mem.Allocator) -> agent.Agent_Error {
	if !utf8.valid_string(input.prompt) {
		return make_error(.InvalidParams, 0, "prompt must be valid UTF-8")
	}
	blank := true
	for i in 0 ..< len(input.prompt) {
		ch := input.prompt[i]
		if ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r' && ch != 0x0b && ch != 0x0c {
			blank = false
			break
		}
	}
	if blank && len(input.images) == 0 {
		return make_error(.InvalidParams, 0, "turn needs a prompt or an image")
	}
	if input.model_override != "" && !valid_model(input.model_override) {
		return make_error(.InvalidParams, 0, "invalid model")
	}
	if input.effort_override > .Max {
		return make_error(.InvalidParams, 0, "unknown effort level")
	}
	if input.output_schema_json != "" {
		s := input.output_schema_json
		if !process.valid_text(s) || has_line_break(s) || u64(len(s)) >= frame_cap {
			return make_error(.InvalidParams, 0, "invalid output schema")
		}
		// Structural check in a wiping arena over the supplied turn scratch, so
		// allocation failure is reported as such and no schema byte is left behind.
		arena: wire.Wipe_Arena
		wire.wipe_arena_init(&arena, scratch)
		defer wire.wipe_arena_destroy(&arena)
		v, fail := wire.json_parse(s, wire.wipe_arena_allocator(&arena))
		if fail == .Memory {
			return agent.Agent_Error{kind = .OutOfMemory}
		}
		if fail != .None || v.kind != .Object {
			return make_error(.InvalidParams, 0, "output schema must be one JSON object")
		}
	}
	if e := agent.check_images(input.images, image_limits(frame_cap), root); e.kind != .None {
		return e
	}
	if !turn_input_fits(input, frame_cap) {
		return make_error(.InvalidParams, 0, "request exceeds the frame limit")
	}
	return agent.Agent_Error{}
}

// build_turn_start encodes turn/start. The prompt travels verbatim as one text
// block (system prompt first, separated by a blank line). Image paths and data
// are never opened or decoded.
build_turn_start :: proc(b: ^Wbuf, thread, system_prompt, model: string, effort: agent.Effort, input: agent.Turn_Input) -> bool {
	ok := wb_put(b, `{"id":3,"method":"turn/start","params":{"threadId":`) &&
	      wb_put_json(b, thread) &&
	      wb_put(b, `,"input":[{"type":"text","text":`)
	if !ok {
		return false
	}
	// The text block is assembled piecewise so the system prompt and the
	// prompt are never concatenated into a separate allocation.
	ok = wb_put_byte(b, '"')
	if ok && system_prompt != "" {
		ok = put_escaped(b, system_prompt) && wb_put(b, "\\n\\n")
	}
	ok = ok && put_escaped(b, input.prompt) && wb_put_byte(b, '"') && wb_put_byte(b, '}')
	for img in input.images {
		if !ok {
			return false
		}
		if img.local_path != "" {
			ok = wb_put(b, `,{"type":"localImage","path":`) && wb_put_json(b, img.local_path) && wb_put_byte(b, '}')
		} else {
			ok = wb_put(b, `,{"type":"image","url":"data:`) && put_escaped(b, img.mime_type) &&
			     wb_put(b, ";base64,") && wb_put(b, img.data_base64) && wb_put(b, `"}`)
		}
	}
	ok = ok && wb_put_byte(b, ']')
	if ok && model != "" {
		ok = wb_put(b, `,"model":`) && wb_put_json(b, model)
	}
	if ok {
		if es, set := effort_string(effort); set {
			ok = wb_put(b, `,"effort":`) && wb_put_json(b, es)
		}
	}
	if ok && input.output_schema_json != "" {
		ok = wb_put(b, `,"outputSchema":`) && wb_put(b, input.output_schema_json)
	}
	return ok && wb_put(b, "}}\n")
}

// put_escaped writes the JSON escape of s without surrounding quotes.
@(private = "file")
put_escaped :: proc(b: ^Wbuf, s: string) -> bool {
	HEX := "0123456789abcdef"
	for i in 0 ..< len(s) {
		ch := s[i]
		ok := true
		switch ch {
		case '"':
			ok = wb_put(b, "\\\"")
		case '\\':
			ok = wb_put(b, "\\\\")
		case '\n':
			ok = wb_put(b, "\\n")
		case '\r':
			ok = wb_put(b, "\\r")
		case '\t':
			ok = wb_put(b, "\\t")
		case 8:
			ok = wb_put(b, "\\b")
		case 12:
			ok = wb_put(b, "\\f")
		case:
			if ch < 0x20 {
				esc := [6]u8{'\\', 'u', '0', '0', HEX[ch >> 4], HEX[ch & 15]}
				ok = wb_put_bytes(b, esc[:])
			} else {
				ok = wb_put_byte(b, ch)
			}
		}
		if !ok {
			return false
		}
	}
	return true
}

turn_input_fits :: proc(input: agent.Turn_Input, frame_cap: u64) -> bool {
 total := u64(len(input.prompt))
 for img in input.images {
  total += u64(len(img.local_path) if img.local_path != "" else len(img.data_base64))
 }
 return total < frame_cap
}

#assert(6 * (3 * DEFAULT_FRAME_BYTES) + 8192 < max(i32))

// Count the real frame with the same encoder used for writing. The cheap
// minimum bounds keep the count within int even before peer negotiation.
turn_frame_size :: proc(thread, system, model: string, effort: agent.Effort, input: agent.Turn_Input, cap: u64) -> (int, bool) {
 if !turn_input_fits(input, cap) || u64(len(system)) >= cap || u64(len(input.output_schema_json)) >= cap || len(model) > agent.MODEL_LIMIT {
  return 0, false
 }
 count := Wbuf{count_only = true}
 _ = build_turn_start(&count, thread, system, model, effort, input)
 return count.n, u64(count.n) <= cap
}
