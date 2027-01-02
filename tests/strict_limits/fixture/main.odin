package main

// A foreground offline peer. The executable name selects the wire dialect,
// and the scenario file selects a reply script.

import "core:c"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	_exit :: proc(code: c.int) -> ! ---
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
}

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
		if _, err := append(&b, x); err != nil do _exit(90)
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

SCOPE :: `"threadId":"t","turnId":"turn"`

codex :: proc() {
	expect_line()
	send(`{"id":1,"result":{}}`)
	expect_line()
	thread := expect_line()
	if scenario == "refused" {
		send(`{"id":2,"error":{"code":-32000,"message":"refused"}}`)
		return
	}
	folder, err := os.get_working_directory(context.allocator)
	if err != nil do _exit(90)
	if scenario == "profile" {
		send(`{"id":2,"result":{"thread":{"id":"t"}}}`)
	} else {
		ephemeral := "false" if scenario == "saved limit" || scenario == "strict kept" else "true"
		policy := "" if scenario == "strict policy" else `,"approvalPolicy":"never"`
		cwd := "" if scenario == "strict cwd" else strings.concatenate({`,"cwd":"`, folder, `"`})
		model := `,"model":"fixture"`
		if scenario == "strict model missing" do model = ""
		if scenario == "strict model" do model = `,"model":"other"`
		sandbox := `,"sandbox":{"type":"readOnly","networkAccess":false}`
		if scenario == "strict sandbox" do sandbox = ""
		if scenario == "contradicted limit" || scenario == "saved limit" {
			sandbox = `,"sandbox":{"type":"readOnly","networkAccess":true}`
		}
		if strings.contains(thread, `"ephemeral":true`) && strings.contains(thread, `"shell_tool":false`) &&
		   !strings.contains(thread, `"view_image":false`) { _exit(93) }
		send(`{"id":2,"result":{"thread":{"id":"t","ephemeral":`, ephemeral,
		     `,"status":{"type":"idle"}}`, policy, cwd, model, sandbox, "}}")
	}
	if _, ok := read_line(); !ok do return
	send(`{"id":3,"result":{"turn":{"id":"turn"}}}`)
	switch scenario {
	case "known tool":
		send(`{"method":"item/started","params":{`, SCOPE, `,"item":{"type":"imageView","id":"pic"}}}`)
	case "unknown item", "counted":
		send(`{"method":"item/started","params":{`, SCOPE, `,"item":{"type":"futureThing","id":"a"}}}`)
	case "request":
		send(`{"id":40,"method":"item/fileChange/requestApproval","params":{"threadId":"foreign","turnId":"other"}}`)
	case "strict reroute":
		send(`{"method":"model/rerouted","params":{`, SCOPE, `,"fromModel":"fixture","toModel":"other"}}`)
	}
	send(`{"method":"item/agentMessage/delta","params":{`, SCOPE, `,"delta":"done"}}`)
	send(`{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn","status":"completed"}}}`)
	drain_input()
}

claude :: proc() {
	expect_line()
	switch scenario {
	case "unproven refused":
		send(`{"type":"system","subtype":"init"}`)
	case "contradicted limit":
		send(`{"type":"system","subtype":"init","permissionMode":"dontAsk","tools":["Bash"]}`)
	case "counted":
		send(`{"type":"system","subtype":"init","permissionMode":"plan","tools":[]}`)
	case:
		send(`{"type":"system","subtype":"init","permissionMode":"dontAsk","tools":[],"mcp_servers":[]}`)
	}
	switch scenario {
	case "known tool":
		send(`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Bash"}]}}`)
	case "unknown item", "counted":
		send(`{"type":"assistant","message":{"content":[{"type":"future_block","id":"a"}]}}`)
	}
	send(`{"type":"result","subtype":"success","is_error":false,"result":"done"}`)
}

ACP_TOOL :: `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"a"}}}`
ACP_CALL :: `{"jsonrpc":"2.0","id":40,"method":"fs/read_text_file","params":{"sessionId":"s1","path":"fixture"}}`
ACP_OK :: `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}`

acp :: proc() {
	expect_line()
	send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}`)
	expect_line()
	if scenario == "refused" {
		send(`{"jsonrpc":"2.0","id":2,"error":{"code":1,"message":"refused"}}`)
		return
	}
	send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","models":{}}}`)
	expect_line()
	if scenario == "contradicted limit" {
		send(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s1","modelId":"other"}}`)
		drain_input()
		return
	}
	switch scenario {
	case "known tool": send(ACP_TOOL)
	case "unknown item":
		send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"future_update"}}}`)
	}
	send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}`)
	switch scenario {
	case "late tool": send(ACP_OK, "\n", ACP_TOOL)
	case "late call": send(ACP_OK, "\n", ACP_CALL)
	case: send(ACP_OK)
	}
	drain_input()
}

cursor :: proc() {
	mode := `{"type":"system","subtype":"init","permissionMode":"default"}`
	if scenario == "contradicted limit" do mode = `{"type":"system","subtype":"init","cwd":"/"}`
	send(mode)
	switch scenario {
	case "known tool":
		send(`{"type":"tool_call","subtype":"delta","text":"hidden"}`)
	case "unknown item":
		send(`{"type":"future_record"}`)
	case "counted":
		send(`{"type":"assistant","message":{"content":[{"type":"future_block","id":"a"}]}}`)
	}
	send(`{"type":"result","result":"done"}`)
}

pi :: proc() {
	pi_respond(expect_line(), "get_state", "{}")
	if scenario == "contradicted limit" {
		pi_respond(expect_line(), "set_model", `{"provider":"openrouter","id":"other"}`)
		drain_input()
		return
	}
	pi_respond(expect_line(), "prompt", `{"disposition":"started"}`)
	switch scenario {
	case "known tool":
		send(`{"type":"message_end","message":{"role":"assistant","content":[{"type":"toolCall","id":"t","name":"bash"}]}}`)
	case "unknown item":
		send(`{"type":"future_event"}`)
	case "counted":
		send(`{"type":"message_end","message":{"role":"assistant","content":[{"type":"future_block","id":"a"}]}}`)
	case "late tool":
		send(`{"type":"agent_end","messages":[{"role":"toolResult","content":[{"type":"text","text":"hidden"}]},{"role":"assistant","content":[]}]}`)
	}
	pi_finish()
	drain_input()
}

main :: proc() {
	name := os.args[0]
	if slash := strings.last_index_byte(name, '/'); slash >= 0 do name = name[slash + 1:]
	data, err := os.read_entire_file("scenario", context.allocator)
	if err != nil do _exit(95)
	scenario = string(data)
	buf: [24]u8
	put_file("leader.pid", "wb", strconv.write_int(buf[:], i64(posix.getpid()), 10))
	switch name {
	case "codex": codex()
	case "claude": claude()
	case "acp": acp()
	case "cursor": cursor()
	case "pi": pi()
	case: _exit(96)
	}
}
