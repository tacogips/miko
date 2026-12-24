package main

// Offline peer for the custom-model consumer. Its name (the last component of
// argv[0]) selects a dialect. It records its length-prefixed argument vector,
// its environment and every stdin line in its working directory, answers one
// successful turn and exits. It has no provider, network or credential and
// imports no Miko package.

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
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	_NSGetEnviron :: proc() -> ^[^]cstring ---
}

input: [65536]u8
input_at, input_end: int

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

claude :: proc() {
	expect_line()
	send(`{"type":"system","subtype":"init","session_id":"s"}`)
	send(`{"type":"result","subtype":"success","is_error":false,"result":"done"}`)
}

codex :: proc() {
	expect_line()
	send(`{"id":1,"result":{}}`)
	expect_line() // initialized
	expect_line() // thread/start
	send(`{"id":2,"result":{"thread":{"id":"thr-1"},"sandbox":{"type":"readOnly"}}}`)
	if _, ok := read_line(); !ok {
		return
	}
	send(`{"id":3,"result":{"turn":{"id":"turn-1"}}}`)
	send(`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-1","itemId":"m","delta":"done"}}`)
	send(`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed"}}}`)
	drain_input()
}

cursor :: proc() {
	send(`{"type":"system","session_id":"s1"}`)
	send(`{"type":"result","result":"done"}`)
}

acp :: proc() {
	expect_line()
	send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}`)
	expect_line()
	send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","models":{}}}`)
	id := "3"
	if strings.contains(expect_line(), `"session/set_model"`) {
		send(`{"jsonrpc":"2.0","id":3,"result":{}}`)
		expect_line()
		id = "4"
	}
	send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}`)
	send(`{"jsonrpc":"2.0","id":`, id, `,"result":{"stopReason":"end_turn"}}`)
	drain_input()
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

pi :: proc() {
	DONE :: `{"role":"assistant","stopReason":"stop"}`
	pi_respond(expect_line(), "get_state", "{}")
	request := expect_line()
	if strings.has_prefix(request, `{"type":"set_model"`) {
		pi_respond(request, "set_model", "{}")
		request = expect_line()
	}
	pi_respond(request, "prompt", `{"disposition":"started"}`)
	send(`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}`)
	send(`{"type":"message_end","message":`, DONE, `}`)
	send(`{"type":"agent_end","messages":[`, DONE, `]}`)
	send(`{"type":"agent_settled"}`)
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
	switch name {
	case "claude":
		claude()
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
