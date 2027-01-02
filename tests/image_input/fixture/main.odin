package main

// Offline stdio peer. Each staged input line is recorded in fixed-size chunks.
import "core:c"
import "core:c/libc"
import "core:os"
import "core:strconv"
import "core:strings"

foreign import system_c "system:c"
@(default_calling_convention = "c")
foreign system_c {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	close :: proc(fd: c.int) -> c.int ---
	pause :: proc() -> c.int ---
	getpid :: proc() -> c.int ---
	_exit :: proc(code: c.int) -> ! ---
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fread :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	ferror :: proc(file: rawptr) -> c.int ---
}

input: [65536]u8
input_at, input_end: int
mode: string

file_write :: proc(file: rawptr, data: []u8) {
	if len(data) != 0 && fwrite(raw_data(data), 1, uint(len(data)), file) != uint(len(data)) { _exit(90) }
}

mark :: proc(path: cstring, data: string) {
	file := fopen(path, "ab")
	if file == nil { _exit(90) }
	file_write(file, transmute([]u8)data)
	if fclose(file) != 0 { _exit(90) }
}

read_line :: proc(path: cstring = "control", prompt := false) -> bool {
	file := fopen(path, "ab")
	if file == nil { _exit(91) }
	if prompt && mode == "stall" { _ = libc.signal(libc.SIGTERM, (proc "c" (i32))(libc.SIG_IGN)) } // SIG_IGN
	total := 0
	done := false
	for !done {
		if input_at == input_end {
			n := read(0, raw_data(input[:]), uint(len(input)))
			if n < 0 { _exit(91) }
			if n == 0 { break }
			input_at, input_end = 0, n
		}
		chunk := input[input_at:input_end]
		for b, i in chunk {
			if b == '\n' {
				chunk = chunk[:i+1]
				done = true
				break
			}
		}
		file_write(file, chunk)
		input_at += len(chunk)
		total += len(chunk)
		if prompt && total >= len(input) {
			if mode == "close_stdin" {
				if close(0) != 0 { _exit(92) }
				if fclose(file) != 0 { _exit(90) }
				return false
			}
			if mode == "stall" {
				if fclose(file) != 0 { _exit(90) }
				mark("stalled", "1")
				for { _ = pause() }
			}
		}
	}
	if fclose(file) != 0 { _exit(90) }
	return done
}

send :: proc(parts: ..string) {
	for part in parts {
		for at := 0; at < len(part); {
			left := len(part) - at
			n := write(1, raw_data(part[at:]), uint(left))
			if n <= 0 { _exit(93) }
			at += n
		}
	}
}

echo :: proc(prefix, suffix: string) {
	file := fopen("prompt", "rb")
	if file == nil { _exit(94) }
	send(prefix)
	buf: [65536]u8
	for {
		n := int(fread(raw_data(buf[:]), 1, uint(len(buf)), file))
		if n == 0 { break }
		// The recorded request's LF is its only literal newline.
		if buf[n - 1] == '\n' { n -= 1 }
		send(string(buf[:n]))
	}
	if ferror(file) != 0 || fclose(file) != 0 { _exit(94) }
	send(suffix, "\n")
}

claude :: proc() {
	if !read_line("prompt", true) { return }
	if mode == "linger" {
		_ = libc.signal(libc.SIGTERM, (proc "c" (i32))(libc.SIG_IGN))
	}
	send(`{"type":"system","subtype":"init","session_id":"s"}`, "\n")
	send(`{"type":"result","subtype":"success","is_error":false,"result":"done"}`, "\n")
	if mode == "linger" {
		for { _ = pause() }
	}
}

codex :: proc() {
	if !read_line() { return }
	send(`{"id":1,"result":{}}`, "\n")
	if !read_line() || !read_line() { return }
	send(`{"id":2,"result":{"thread":{"id":"thr-1"},"sandbox":{"type":"readOnly"}}}`, "\n")
	if !read_line("prompt", true) { return }
	send(`{"id":3,"result":{"turn":{"id":"turn-1"}}}`, "\n")
	if mode == "echo" {
		echo(`{"method":"item/started","params":{"threadId":"thr-1","turnId":"turn-1","item":{"id":"u","type":"userMessage","content":`, `}}}`)
		echo(`{"method":"item/completed","params":{"threadId":"thr-1","turnId":"turn-1","item":{"id":"u","type":"userMessage","content":`, `}}}`)
	}
	send(`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-1","itemId":"m","delta":"done"}}`, "\n")
	send(`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed"}}}`, "\n")
	for read_line() {}
}

cursor :: proc() {
	if len(os.args) > 1 { mark("argv-prompt", os.args[len(os.args)-1]) }
	send(`{"type":"system","session_id":"s1"}`, "\n")
	send(`{"type":"result","result":"done"}`, "\n")
}

acp :: proc() {
	if !read_line() { return }
	switch mode {
	case "no_images":
		send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":false}}}}`, "\n")
	case "v2_images":
		send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"capabilities":{"session":{"prompt":{"image":{}}}}}}`, "\n")
	case:
		send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}}}}`, "\n")
	}
	if !read_line() { return }
	send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}`, "\n")
	if !read_line("prompt", true) { return }
	if mode == "echo" {
		echo(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"user_message_chunk","content":`, `}}}`)
	}
	if mode == "permission" {
		_ = libc.signal(libc.SIGTERM, (proc "c" (i32))(libc.SIG_IGN))
		send(`{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s"}}`, "\n")
		if !read_line("permission_reply") { return }
	}
	send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}`, "\n")
	if mode == "cancel_after" {
		_ = libc.signal(libc.SIGTERM, (proc "c" (i32))(libc.SIG_IGN))
		mark("stalled", "1")
		_ = read_line("cancel_request")
		return
	}
	if mode == "v2_images" {
		send(`{"jsonrpc":"2.0","id":3,"result":{}}`, "\n")
		send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`, "\n")
	} else {
		send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}`, "\n")
	}
	for read_line() {}
}

pi :: proc() {
	DONE :: `{"role":"assistant","stopReason":"stop"}`
	if !read_line() { return }
	send(`{"type":"response","id":"noko-1","command":"get_state","success":true,"data":{}}`, "\n")
	if !read_line("prompt", true) { return }
	send(`{"type":"response","id":"noko-2","command":"prompt","success":true,"data":{"disposition":"started"}}`, "\n")
	if mode == "echo" {
		echo(`{"type":"message_start","message":{"role":"user","content":`, `}}`)
		echo(`{"type":"message_end","message":{"role":"user","content":`, `}}`)
	}
	send(`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}`, "\n")
	send(`{"type":"message_end","message":`, DONE, "}", "\n")
	if mode == "echo" {
		echo(`{"type":"agent_end","messages":[{"role":"user","content":`, `},` + DONE + `]}`)
	} else {
		send(`{"type":"agent_end","messages":[`, DONE, "]}", "\n")
	}
	send(`{"type":"agent_settled"}`, "\n")
	for read_line() {}
}

main :: proc() {
	name := os.args[0]
	if slash := strings.last_index_byte(name, '/'); slash >= 0 { name = name[slash + 1:] }
	data, err := os.read_entire_file("mode", context.allocator)
	if err != nil { _exit(95) }
	mode = string(data)
	buf: [24]u8
	mark("pid", strconv.write_int(buf[:], i64(getpid()), 10))
	mark("launch", "1\n")
	switch name {
	case "claude": claude()
	case "codex": codex()
	case "cursor": cursor()
	case "acp": acp()
	case "pi": pi()
	case: _exit(96)
	}
}
