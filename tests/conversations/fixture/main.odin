package main

// Offline peer. Each process reads its script from cwd and persists only within
// the home supplied by the driver. The request parser is independent of the drivers.
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "../../../wire"

scenario: string
input: [16384]u8
input_at, input_end: int
history_file: string

die :: proc() -> ! { os.exit(90) }

write_file :: proc(path, text: string) {
	if os.write_entire_file(path, transmute([]byte)text) != nil { die() }
}

read_file :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	return "" if err != nil else string(data)
}

read_request :: proc(required := true) -> (wire.Json, bool) {
	line: [16384]u8
	count := 0
	for {
		if input_at == input_end {
			n := posix.read(0, raw_data(input[:]), len(input))
			if n < 0 && posix.errno() == .EINTR { continue }
			if n <= 0 {
				if required || n < 0 || count != 0 { die() }
				return {}, false
			}
			input_at, input_end = 0, n
		}
		b := input[input_at]
		input_at += 1
		if count == len(line) { die() }
		line[count] = b
		count += 1
		if b == '\n' { break }
	}
	file, err := os.open("stdin", {.Write, .Create, .Append})
	if err != nil { die() }
	n, write_error := os.write(file, line[:count])
	close_error := os.close(file)
	if n != count || write_error != nil || close_error != nil { die() }
	// The parser can borrow lexemes. Give it process-owned storage.
	owned, alloc_err := strings.clone(string(line[:count - 1]))
	if alloc_err != nil { die() }
	req, parse := wire.json_parse(owned, context.allocator)
	if parse != .None || req.kind != .Object { die() }
	return req, true
}

get :: proc(v: wire.Json, key: string) -> wire.Json {
	item, _ := wire.json_get(v, key)
	return item
}

request :: proc(method: string) -> wire.Json {
	r, _ := read_request()
	if get(r, "method").text != method { die() }
	return get(r, "params")
}

drain :: proc() {
	for {
		_, ok := read_request(false)
		if !ok { return }
	}
}

send :: proc(parts: ..string) {
	text, err := strings.concatenate(parts)
	if err != nil { die() }
	data := transmute([]byte)text
	for len(data) != 0 {
		n := posix.write(1, raw_data(data), len(data))
		if n < 0 && posix.errno() == .EINTR { continue }
		if n <= 0 { die() }
		data = data[n:]
	}
	if posix.write(1, raw_data([]byte{'\n'}), 1) != 1 { die() }
}

codex_error :: proc(code: string, id := "2") {
	send(`{"id":`, id, `,"error":{"code":`, code, `,"message":"fixture refusal"}}`)
}

codex_usage :: proc(turn, usage: string) {
	send(`{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-1","turnId":"`, turn,
	     `","tokenUsage":{"total":`, usage, `,"modelContextWindow":4096}}}`)
}

codex_done :: proc(status: string) {
	send(`{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"`, status, `"}}}`)
}

codex_session :: proc() {
	request("initialize")
	send(`{"id":1,"result":{}}`)
	request("initialized")
	r, _ := read_request()
	method := get(r, "method").text
	params := get(r, "params")
	stored := read_file(history_file)
	if method == "thread/archive" || method == "thread/delete" {
		if scenario == "delete-lost" { return }
		if get(params, "threadId").text != "thread-1" || stored == "" || stored == "archived" {
			codex_error("-32000")
		} else {
			if method == "thread/archive" { write_file(history_file, "archived") }
			if method == "thread/delete" && os.remove(history_file) != nil { die() }
			send(`{"id":2,"result":{}}`)
		}
		drain()
		return
	}
	resume := method == "thread/resume"
	if !resume && method != "thread/start" { die() }
	ephemeral := get(params, "ephemeral").boolean
	if resume {
		if scenario == "lost-asking" { return }
		if scenario == "deadline" { drain(); return }
		code := ""
		switch scenario {
		case "damaged": code = "-32002"
		case "foreign": code = "-32003"
		case "old": code = "-32601"
		case "model": code = "-32602"
		}
		if stored == "archived" { code = "-32001" }
		if stored == "" || get(params, "threadId").text != "thread-1" { code = "-32000" }
		if code != "" { codex_error(code); drain(); return }
	} else if !ephemeral {
		write_file(history_file, "0")
	}

	id := "thread-1"
	if scenario == "other-id" { id = "other" }
	echo := get(params, "sandbox").text
	policy, model := "never", get(params, "model").text
	if model == "" { model = "fixture-model" }
	cwd := get(params, "cwd").text
	thread_cwd, status := cwd, "idle"
	sb_extra := ""
	switch scenario {
	case "wider": echo = "danger-full-access"
	case "network": sb_extra = `,"networkAccess":true`
	case "root-out": sb_extra = `,"writableRoots":["/elsewhere"]`
	case "root-in": sb_extra = fmt.aprintf(`,"writableRoots":["%s/inside"]`, cwd)
	case "approval": policy = "on-request"
	case "cwd": cwd = "/elsewhere"
	case "model-echo": model = "other"
	case "thread-cwd": thread_cwd = "/elsewhere"
	case "ephemeral-echo": ephemeral = true
	case "active": status = "active"
	case "system-error": status = "systemError"
	}
	sandbox := ""
	if scenario != "sandbox-missing" {
		value, err := strings.concatenate({`,"sandbox":{"type":"`, echo, `"`, sb_extra, `}`})
		if err != nil { die() }
		sandbox = value
	}
	send(`{"id":2,"result":{"thread":{"id":"`, id, `","ephemeral":`, "true" if ephemeral else "false",
	     `,"cwd":"`, thread_cwd, `","status":{"type":"`, status, `"}},"cwd":"`, cwd, `","model":"`,
	     model, `","approvalPolicy":"`, policy, `"`, sandbox, `}}`)

	prompt, got := read_request(false)
	if !got { return }
	if get(prompt, "method").text != "turn/start" { die() }
	if scenario == "rejected" { codex_error("-32004", "3"); drain(); return }
	if !ephemeral {
		count, ok := strconv.parse_int(read_file(history_file))
		if !ok { die() }
		write_file(history_file, fmt.aprintf("%d", count + 1))
	}
	if scenario == "usage" {
		codex_usage("old-turn", `{"inputTokens":100,"outputTokens":40,"cachedInputTokens":10,"totalTokens":140,"reasoningOutputTokens":5}`)
	}
	send(`{"id":3,"result":{"turn":{"id":"turn-1"}}}`)
	send(`{"method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"turn-1","delta":"done"}}`)
	switch scenario {
	case "interrupt":
		request("turn/interrupt")
		send(`{"id":4,"result":{}}`)
		codex_done("interrupted")
	case "steer":
		next, _ := read_request()
		if get(next, "method").text != "turn/steer" { die() }
		send(`{"id":`, get(next, "id").text, `,"result":{"turnId":"turn-1"}}`)
		codex_done("completed")
	case "usage", "no-base":
		codex_usage("turn-1", `{"inputTokens":107,"outputTokens":43,"cachedInputTokens":10,"totalTokens":150,"reasoningOutputTokens":6}`)
		codex_done("completed")
	case:
		codex_done("completed")
	}
	drain()
}

acp_update :: proc(text: string) {
	send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"`, text, `"}}}}`)
}

acp_session :: proc() {
	request("initialize")
	send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":`,
	     "false" if scenario == "no-load" else "true", `}}}`)
	r, got := read_request(false)
	if !got { return }
	method := get(r, "method").text
	if method == "session/load" {
		if scenario == "load-error" || read_file(history_file) != "acp-1" ||
		   get(get(r, "params"), "sessionId").text != "acp-1" {
			send(`{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"missing session"}}`)
			drain()
			return
		}
		if scenario == "long-history" {
			for _ in 0..<4200 { acp_update("history") }
		} else { acp_update("history") }
	} else if method == "session/new" {
		write_file(history_file, "acp-1")
	} else { die() }
	id := "other" if scenario == "acp-other" else "acp-1"
	send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"`, id, `","models":{"availableModels":[{"modelId":"fixture-model"}],"currentModelId":"fixture-model"}}}`)
	r, got = read_request(false)
	if !got { return }
	if get(r, "method").text == "session/set_model" {
		send(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"acp-1","modelId":"fixture-model"}}`)
		r, got = read_request(false)
		if !got { return }
	}
	if get(r, "method").text != "session/prompt" { die() }
	prompt_id := get(r, "id").text
	if scenario == "lasting" {
		send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"acp-1","options":[{"optionId":"always","kind":"allow_always"}]}}`)
		reply, _ := read_request()
		if get(reply, "id").text != "40" { die() }
	}
	acp_update("done")
	send(`{"jsonrpc":"2.0","id":`, prompt_id, `,"result":{"stopReason":"end_turn"}}`)
	drain()
}

cursor_session :: proc() {
	resume := ""
	for arg, i in os.args {
		if arg == "--resume" && i + 1 < len(os.args) { resume = os.args[i + 1] }
	}
	if resume != "" && (resume != "cursor-1" || read_file(history_file) != "cursor-1") {
		send(`{"type":"result","subtype":"error","is_error":true}`)
		return
	}
	if resume == "" { write_file(history_file, "cursor-1") }
	id := "other" if scenario == "cursor-other" else "cursor-1"
	if scenario != "cursor-missing" { send(`{"type":"system","session_id":"`, id, `"}`) }
	send(`{"type":"result","result":"done"}`)
}

main :: proc() {
	scenario = read_file("scenario")
	if scenario == "" { die() }
	write_file("pid", fmt.aprintf("%d", posix.getpid()))
	builder := strings.builder_make()
	for arg in os.args[1:] {
		n, err := strings.write_string(&builder, fmt.aprintf("%d:%s\n", len(arg), arg))
		if err != nil || n == 0 { die() }
	}
	write_file("argv", strings.to_string(builder))
	name := os.args[0][strings.last_index_byte(os.args[0], '/') + 1:]
	home_key := "CODEX_HOME" if name == "codex" else "HOME"
	home := os.get_env(home_key, context.allocator)
	if home == "" { die() }
	write_file("child-home", home)
	write_file("tmp-dir", os.get_env("TMPDIR", context.allocator))
	history_file = fmt.aprintf("%s/conversation", home)
	switch name {
	case "codex": codex_session()
	case "acp": acp_session()
	case "cursor": cursor_session()
	case: die()
	}
}
