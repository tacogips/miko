package main

// Offline peer for the access-level consumer. Its name (the last component of
// argv[0]) selects a dialect and the file "scenario" in the working directory a
// script. It records its argument vector, environment and stdin lines there. It
// has no provider, network or credential and imports no Miko package.
//
// A tool child ignores TERM, keeps stdout open and exits by itself after 20
// seconds, so a broken build leaves nothing behind.

import "core:c"
import "core:os"
import "core:strconv"
import "core:strings"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	_exit :: proc(code: c.int) -> ! ---
	sleep :: proc(seconds: c.uint) -> c.uint ---
	signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---
	fork :: proc() -> c.int ---
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	_NSGetEnviron :: proc() -> ^[^]cstring ---
}

SIGTERM :: 15

input: [65536]u8
input_at, input_end: int
scenario: string

put_file :: proc(path: cstring, mode: cstring, data: string) {
	file := fopen(path, mode)
	if file == nil {
		_exit(90)
	}
	if len(data) > 0 && fwrite(raw_data(data), 1, uint(len(data)), file) != uint(len(data)) {
		_exit(90)
	}
	if fclose(file) != 0 {
		_exit(90)
	}
}

// Returns false at EOF. Every complete line is recorded.
read_line :: proc() -> (string, bool) {
	b := make([dynamic]u8)
	for {
		if input_at == input_end {
			n := read(0, &input[0], uint(len(input)))
			input_at = 0
			input_end = max(n, 0)
			if n <= 0 {
				return string(b[:]), false
			}
		}
		x := input[input_at]
		input_at += 1
		if x == '\n' {
			put_file("stdin", "ab", strings.concatenate({string(b[:]), "\n"}))
			return string(b[:]), true
		}
		append(&b, x)
	}
}

expect_line :: proc() -> string {
	text, ok := read_line()
	if !ok {
		_exit(91)
	}
	return text
}

drain_input :: proc() {
	for {
		if _, ok := read_line(); !ok {
			return
		}
	}
}

send :: proc(parts: ..string) {
	text := strings.concatenate({strings.concatenate(parts), "\n"})
	bytes := transmute([]u8)text
	at := 0
	for at < len(bytes) {
		left: int = len(bytes) - at
		n := write(1, &bytes[at], uint(left))
		if n <= 0 {
			_exit(92)
		}
		at += n
	}
}

// The tool child inherits the ignored TERM, so there is no window in which the
// driver's TERM could end it.
tool_child :: proc() {
	previous := signal(SIGTERM, rawptr(uintptr(1)))
	pid := fork()
	if pid < 0 {
		_exit(93)
	}
	if pid == 0 {
		sleep(20)
		_exit(0)
	}
	_ = signal(SIGTERM, previous)
	buf: [16]u8
	put_file("tool.pid", "wb", strconv.write_int(buf[:], i64(pid), 10))
}

// The scripts every dialect shares, as a list of tool operations.
Op :: struct {
	id:      string,
	end, ok: bool,
	kind:    Kind,
}

Kind :: enum {
	Execute,
	Edit,
	Other,
}

COUNTS := [?]Op{
	{"A", false, false, .Execute},
	{"A", false, false, .Execute},
	{"B", false, false, .Edit},
	{"A", true, true, .Execute},
	{"A", true, true, .Execute},
	{"B", true, false, .Edit},
	{"C", true, true, .Other},
}

has_tool_child :: proc() -> bool {
	return scenario == "cancel" || scenario == "deadline" || scenario == "success_child"
}

// --- claude ------------------------------------------------------------------

claude_tool :: proc(op: Op) {
	names := [Kind]string{.Execute = "Bash", .Edit = "Edit", .Other = "Custom"}
	if op.end {
		send(`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"`, op.id, `","is_error":`, "false" if op.ok else "true", `}]}}`)
	} else {
		send(`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"`, op.id, `","name":"`, names[op.kind], `"}]}}`)
	}
}

claude :: proc(args: []string) {
	expect_line()
	mode := ""
	for arg, i in args {
		if arg == "--permission-mode" && i + 1 < len(args) {
			mode = args[i + 1]
		}
	}
	init_line :: proc(mode: string) {
		if mode == "" {
			send(`{"type":"system","subtype":"init","session_id":"s"}`)
		} else {
			send(`{"type":"system","subtype":"init","session_id":"s","permissionMode":"`, mode, `"}`)
		}
	}
	OK :: `{"type":"result","subtype":"success","is_error":false,"result":"done"}`
	switch scenario {
	case "mode_absent":
		init_line("")
	case "mode_default":
		init_line("default")
	case "no_init":
	case:
		init_line(mode)
	}
	if has_tool_child() {
		tool_child()
	}
	switch scenario {
	case "counts":
		for op in COUNTS {
			claude_tool(op)
		}
		send(OK)
	case "denial":
		send(`{"type":"result","subtype":"success","is_error":false,"result":"done","permission_denials":[{"tool_name":"Bash"}]}`)
	case "outcome":
		claude_tool(COUNTS[0])
		send(`{"type":"result","subtype":"error_during_execution","is_error":true}`)
	case "cancel", "deadline":
		claude_tool(COUNTS[0])
		sleep(20)
	case "success_child":
		claude_tool(COUNTS[0])
		claude_tool(COUNTS[3])
		send(OK)
	case "secrecy", "secrecy_fail":
		send(`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"A","name":"CANARY_NAME","input":{"command":"CANARY_ARG","file_path":"/CANARY_PATH"}}]}}`)
		send(`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"A","content":"CANARY_OUTPUT"}]}}`)
		if scenario == "secrecy" {
			send(OK)
		} else {
			send(`{"type":"result","subtype":"error","is_error":true,"result":"CANARY_OUTPUT"}`)
		}
	case:
		send(OK)
	}
}

// --- codex -------------------------------------------------------------------

SCOPE :: `"threadId":"thr-1","turnId":"turn-1"`

codex_tool :: proc(op: Op) {
	types := [Kind]string{.Execute = "commandExecution", .Edit = "fileChange", .Other = "dynamicToolCall"}
	if op.end {
		send(`{"method":"item/completed","params":{`, SCOPE, `,"item":{"type":"`, types[op.kind], `","id":"`, op.id, `","status":"`, "completed" if op.ok else "failed", `"}}}`)
	} else {
		send(`{"method":"item/started","params":{`, SCOPE, `,"item":{"type":"`, types[op.kind], `","id":"`, op.id, `"}}}`)
	}
}

codex_text :: proc() {
	send(`{"method":"item/agentMessage/delta","params":{`, SCOPE, `,"itemId":"m","delta":"done"}}`)
}

codex_done :: proc(status: string) {
	send(`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"`, status, `"}}}`)
}

codex :: proc() {
	cwd, cwd_err := os.get_working_directory(context.allocator)
	if cwd_err != nil do _exit(95)
	expect_line()
	send(`{"id":1,"result":{}}`)
	expect_line() // initialized
	thread := expect_line()
	echo := "readOnly"
	if strings.contains(thread, `"sandbox":"workspace-write"`) {
		echo = "workspaceWrite"
	} else if strings.contains(thread, `"sandbox":"danger-full-access"`) {
		echo = "dangerFullAccess"
	}
	switch scenario {
	case "echo_readonly":
		echo = "readOnly"
	case "echo_external":
		echo = "externalSandbox"
	}
	if scenario == "echo_absent" {
		send(`{"id":2,"result":{"thread":{"id":"thr-1"}}}`)
	} else {
		send(`{"id":2,"result":{"thread":{"id":"thr-1"},"approvalPolicy":"never","cwd":"`, cwd, `","sandbox":{"type":"`, echo, `"}}}`)
	}
	if _, ok := read_line(); !ok {
		return
	}
	send(`{"id":3,"result":{"turn":{"id":"turn-1"}}}`)
	if has_tool_child() {
		tool_child()
	}
	switch scenario {
	case "counts":
		for op in COUNTS {
			codex_tool(op)
		}
		codex_text()
		codex_done("completed")
	case "denial":
		send(`{"id":7,"method":"item/commandExecution/requestApproval","params":{`, SCOPE, `}}`)
		expect_line()
		codex_text()
		codex_done("completed")
	case "empty":
		codex_tool(COUNTS[0])
		codex_tool(COUNTS[3])
		codex_done("completed")
	case "outcome":
		codex_tool(COUNTS[0])
		codex_done("failed")
	case "cancel", "deadline":
		codex_tool(COUNTS[0])
		sleep(20)
	case "success_child":
		codex_tool(COUNTS[0])
		codex_tool(COUNTS[3])
		codex_text()
		codex_done("completed")
	case "secrecy":
		send(`{"method":"item/started","params":{`, SCOPE, `,"item":{"type":"commandExecution","id":"A","command":"CANARY_ARG","cwd":"/CANARY_PATH"}}}`)
		send(`{"method":"item/commandExecution/outputDelta","params":{`, SCOPE, `,"itemId":"A","delta":"CANARY_OUTPUT"}}`)
		send(`{"method":"item/completed","params":{`, SCOPE, `,"item":{"type":"mcpToolCall","id":"A","tool":"CANARY_NAME","status":"completed","aggregatedOutput":"CANARY_OUTPUT"}}}`)
		codex_text()
		codex_done("completed")
	case:
		codex_text()
		codex_done("completed")
	}
	drain_input()
}

// --- cursor ------------------------------------------------------------------

cursor_tool :: proc(op: Op, denied := false) {
	keys := [Kind]string{.Execute = "shellToolCall", .Edit = "editToolCall", .Other = "customToolCall"}
	if op.end {
		result := `{"success":{}}` if op.ok else `{"error":{}}`
		if denied {
			result = `{"rejected":{}}`
		}
		send(`{"type":"tool_call","subtype":"completed","call_id":"`, op.id, `","tool_call":{"`, keys[op.kind], `":{"result":`, result, `}}}`)
	} else {
		send(`{"type":"tool_call","subtype":"started","call_id":"`, op.id, `","tool_call":{"`, keys[op.kind], `":{"args":{}}}}`)
	}
}

cursor :: proc() {
	OK :: `{"type":"result","result":"done"}`
	send(`{"type":"system","session_id":"s1"}`)
	if has_tool_child() {
		tool_child()
	}
	switch scenario {
	case "counts":
		for op in COUNTS {
			cursor_tool(op)
		}
		send(OK)
	case "denial":
		cursor_tool(COUNTS[0])
		cursor_tool({"A", true, false, .Execute}, true)
		send(OK)
	case "outcome":
		cursor_tool(COUNTS[0])
		send(`{"type":"result","subtype":"error","is_error":true}`)
	case "cancel", "deadline":
		cursor_tool(COUNTS[0])
		sleep(20)
	case "success_child":
		cursor_tool(COUNTS[0])
		cursor_tool(COUNTS[3])
		send(OK)
	case "secrecy":
		send(`{"type":"tool_call","subtype":"started","call_id":"A","tool_call":{"CANARY_NAMEToolCall":{"args":{"command":"CANARY_ARG","path":"/CANARY_PATH"}}}}`)
		send(`{"type":"tool_call","subtype":"completed","call_id":"A","tool_call":{"CANARY_NAMEToolCall":{"result":{"success":{"output":"CANARY_OUTPUT"}}}}}`)
		send(OK)
	case:
		send(OK)
	}
}

// --- acp ---------------------------------------------------------------------

acp_update :: proc(update: string) {
	send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":`, update, `}}`)
}

acp_tool :: proc(op: Op) {
	kinds := [Kind]string{.Execute = `,"kind":"execute"`, .Edit = `,"kind":"edit"`, .Other = ""}
	if op.end {
		acp_update(strings.concatenate({`{"sessionUpdate":"tool_call_update","toolCallId":"`, op.id, `","status":"`, "completed" if op.ok else "failed", `"`, kinds[op.kind], `}`}))
	} else {
		acp_update(strings.concatenate({`{"sessionUpdate":"tool_call","toolCallId":"`, op.id, `","status":"pending"`, kinds[op.kind], `}`}))
	}
}

acp_permission :: proc(session, options: string) {
	send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"`, session, `"`, options, `}}`)
	expect_line()
}

acp :: proc() {
	TEXT :: `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}`
	OK :: `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}`
	OPTIONS :: `,"options":[{"optionId":"always","kind":"allow_always"},{"optionId":"once","kind":"allow_once"}]`
	expect_line()
	send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}`)
	expect_line()
	send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}`)
	expect_line()
	if has_tool_child() {
		tool_child()
	}
	switch scenario {
	case "permission":
		// Locked shuts down immediately after writing the cancellation. Keep
		// the fixture alive long enough to record the bytes already sent.
		previous := signal(SIGTERM, rawptr(uintptr(1)))
		acp_permission("s1", OPTIONS)
		_ = signal(SIGTERM, previous)
	case "denial", "foreign":
		acp_permission("other", OPTIONS)
	case "no_options":
		acp_permission("s1", "")
	case "counts":
		for op in COUNTS {
			acp_tool(op)
		}
	case "outcome":
		acp_tool(COUNTS[0])
		send(`{"jsonrpc":"2.0","id":3,"error":{"code":1,"message":"failed"}}`)
		drain_input()
		return
	case "cancel", "deadline":
		acp_tool(COUNTS[0])
		sleep(20)
	case "success_child":
		acp_tool(COUNTS[0])
		acp_tool(COUNTS[3])
	case "secrecy":
		acp_update(`{"sessionUpdate":"tool_call","toolCallId":"A","title":"CANARY_NAME","rawInput":{"command":"CANARY_ARG"},"locations":[{"path":"/CANARY_PATH"}]}`)
		acp_update(`{"sessionUpdate":"tool_call_update","toolCallId":"A","status":"completed","rawOutput":"CANARY_OUTPUT"}`)
	}
	acp_update(TEXT)
	send(OK)
	drain_input()
}

// --- pi ----------------------------------------------------------------------

pi_tool :: proc(op: Op) {
	names := [Kind]string{.Execute = "bash", .Edit = "edit", .Other = "custom"}
	if op.end {
		send(`{"type":"tool_execution_end","toolCallId":"`, op.id, `","toolName":"`, names[op.kind], `","isError":`, "false" if op.ok else "true", `}`)
	} else {
		send(`{"type":"tool_execution_start","toolCallId":"`, op.id, `","toolName":"`, names[op.kind], `","args":{}}`)
	}
}

pi_respond :: proc(request, command, data: string) {
	key := `"id":"`
	at := strings.index(request, key)
	if at < 0 {
		_exit(94)
	}
	rest := request[at + len(key):]
	id := rest[:max(strings.index_byte(rest, '"'), 0)]
	send(`{"type":"response","id":"`, id, `","command":"`, command, `","success":true,"data":`, data, `}`)
}

pi_finish :: proc() {
	DONE :: `{"role":"assistant","stopReason":"stop"}`
	send(`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}`)
	send(`{"type":"message_end","message":`, DONE, `}`)
	send(`{"type":"agent_end","messages":[`, DONE, `]}`)
	send(`{"type":"agent_settled"}`)
}

pi :: proc() {
	pi_respond(expect_line(), "get_state", "{}")
	pi_respond(expect_line(), "prompt", `{"disposition":"started"}`)
	if has_tool_child() {
		tool_child()
	}
	switch scenario {
	case "counts":
		for op in COUNTS {
			pi_tool(op)
		}
		pi_finish()
	case "outcome":
		FAILED :: `{"role":"assistant","stopReason":"error","errorMessage":"429 rate_limit_exceeded"}`
		pi_tool(COUNTS[0])
		send(`{"type":"message_end","message":`, FAILED, `}`)
		send(`{"type":"agent_end","messages":[`, FAILED, `]}`)
		send(`{"type":"agent_settled"}`)
	case "cancel", "deadline":
		pi_tool(COUNTS[0])
		sleep(20)
	case "success_child":
		pi_tool(COUNTS[0])
		pi_tool(COUNTS[3])
		pi_finish()
	case "secrecy":
		send(`{"type":"tool_execution_start","toolCallId":"A","toolName":"CANARY_NAME","args":{"command":"CANARY_ARG","path":"/CANARY_PATH"}}`)
		send(`{"type":"tool_execution_update","toolCallId":"A","partialResult":"CANARY_OUTPUT"}`)
		send(`{"type":"tool_execution_end","toolCallId":"A","toolName":"CANARY_NAME","isError":false,"result":"CANARY_OUTPUT"}`)
		pi_finish()
	case:
		pi_finish()
	}
	drain_input()
}

main :: proc() {
	name := os.args[0]
	if slash := strings.last_index_byte(name, '/'); slash >= 0 {
		name = name[slash + 1:]
	}
	record := strings.builder_make()
	for arg in os.args[1:] {
		buf: [24]u8
		strings.write_string(&record, strconv.write_int(buf[:], i64(len(arg)), 10))
		strings.write_byte(&record, ':')
		strings.write_string(&record, arg)
		strings.write_byte(&record, '\n')
	}
	put_file("argv", "wb", strings.to_string(record))
	env := strings.builder_make()
	entries := _NSGetEnviron()^
	for i := 0; entries[i] != nil; i += 1 {
		strings.write_string(&env, string(entries[i]))
		strings.write_byte(&env, '\n')
	}
	put_file("env", "wb", strings.to_string(env))
	data, err := os.read_entire_file("scenario", context.allocator)
	if err != nil {
		_exit(95)
	}
	scenario = string(data)
	switch name {
	case "claude":
		claude(os.args[1:])
	case "codex":
		codex()
	case "cursor":
		cursor()
	case "acp":
		acp()
	case "pi":
		pi()
	case:
		_exit(96)
	}
}
