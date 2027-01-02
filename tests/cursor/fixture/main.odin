package main

// Synthetic Cursor CLI launcher. It speaks only a local stream-json dialect, has
// no provider, credential, network or user data and prints nothing it was not
// told to print by its scenario. The scenario is the text of the file
// "scenario" in its working directory. It records what it observed (argv,
// cwd, environment, stdin EOF, pid) in "launch.txt" there and appends one line
// per launch to "launches.log".

import "core:c"
import "core:os"
import "core:strings"

// Fixture-local oracle values, deliberately not taken from production packages.
SIGTERM :: 15
SIG_IGN :: 1
LINE_CAP :: 1024 * 1024

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	close :: proc(fd: c.int) -> c.int ---
	_exit :: proc(code: c.int) -> ! ---
	sleep :: proc(seconds: c.uint) -> c.uint ---
	usleep :: proc(microseconds: c.uint) -> c.int ---
	signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---
	fopen :: proc(path, mode: cstring) -> rawptr ---
	fclose :: proc(file: rawptr) -> c.int ---
	fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	getpid :: proc() -> c.int ---
	fork :: proc() -> c.int ---
	getcwd :: proc(buf: [^]c.char, size: c.size_t) -> cstring ---
	_NSGetEnviron :: proc() -> ^[^]cstring ---
}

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

send :: proc(s: string) {
	bytes := transmute([]u8)s
	at: int = 0
	total: int = len(bytes)
	for at < total {
		left: int = total - at
		k: int = write(1, &bytes[at], uint(left))
		if k <= 0 {
			_exit(92)
		}
		at += k
	}
}

line :: proc(s: string) {
	send(s)
	send("\n")
}

itoa :: proc(v: int) -> string {
	if v == 0 {
		return "0"
	}
	digits: [24]u8
	at := len(digits)
	x := v
	for x > 0 {
		at -= 1
		digits[at] = u8('0' + x % 10)
		x /= 10
	}
	return strings.clone(string(digits[at:]))
}

delta :: proc(escaped: string) -> string {
	return strings.concatenate({`{"type":"assistant","subtype":"delta","text":"`, escaped, `"}`})
}

RESULT_OK :: `{"type":"result","subtype":"success","session_id":"sess-1","result":"final answer"}`
RESULT_USAGE :: `{"type":"result","subtype":"success","session_id":"sess-1","result":"final answer","usage":{"input_tokens":3,"output_tokens":2,"cached_input_tokens":1,"total_tokens":5,"reasoning_output_tokens":0,"context_used":9,"context_window":200000,"cost_usd":0.5}}`
RESULT_ZERO :: `{"type":"result","subtype":"success","result":"final answer","usage":{"input_tokens":0,"output_tokens":0}}`
INIT :: `{"type":"system","subtype":"init","session_id":"sess-1"}`

scenario: string

record_launch :: proc() {
	b := strings.builder_make()
	for a in os.args[1:] {
		strings.write_string(&b, "arg:")
		strings.write_string(&b, itoa(len(a)))
		strings.write_string(&b, "\n")
		strings.write_string(&b, a)
		strings.write_string(&b, "\n")
	}
	buf: [4096]u8
	if getcwd(raw_data(buf[:]), len(buf)) != nil {
		strings.write_string(&b, "cwd:")
		strings.write_string(&b, string(cstring(raw_data(buf[:]))))
		strings.write_string(&b, "\n")
	}
	env := _NSGetEnviron()^
	for i := 0; env[i] != nil; i += 1 {
		strings.write_string(&b, "env:")
		strings.write_string(&b, string(env[i]))
		strings.write_string(&b, "\n")
	}
	probe: [16]u8
	n := read(0, &probe[0], uint(len(probe)))
	strings.write_string(&b, "stdin_eof:")
	strings.write_string(&b, "true" if n == 0 else "false")
	strings.write_string(&b, "\npid:")
	strings.write_string(&b, itoa(int(getpid())))
	strings.write_string(&b, "\n")
	put_file("launch.txt", "wb", strings.to_string(b))
	put_file("launches.log", "ab", "launch\n")
}

main :: proc() {
	record_launch()
	data, err := os.read_entire_file("scenario", context.allocator)
	if err == nil {
		scenario = strings.trim_space(string(data))
	}
	switch scenario {
	case "ignore_term", "held_pipe":
		signal(SIGTERM, rawptr(uintptr(SIG_IGN)))
	}
	switch scenario {
	case "silent":
		sleep(30)
	case "ignore_term":
		sleep(30)
	case "no_output":
		_exit(0)
	case "trickle":
		for {
			line(delta("x"))
			usleep(2000)
		}
	case "flood_lines":
		pad := strings.repeat("p", 1000)
		for {
			line(strings.concatenate({`{"type":"system","pad":"`, pad, `"}`}))
		}
	case "flood_empty":
		for {
			send("\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n")
		}
	case "oversize":
		big := make([]u8, LINE_CAP + 1)
		for &b in big {
			b = 'x'
		}
		send(string(big))
		send("\n")
	case "malformed":
		line("{bad")
	case "unterminated":
		line(delta("a"))
		send(`{"type":"result","result":"cut`)
	case "no_terminal":
		line(INIT)
		line(delta("partial"))
	case "blank":
		line(`{"type":"result","subtype":"success","result":"   "}`)
	case "error_result":
		line(delta("before"))
		line(`{"type":"result","subtype":"error_during_execution","is_error":true,"result":"SENTINEL-PAYLOAD"}`)
	case "error_record":
		line(`{"type":"error","message":"SENTINEL-PAYLOAD","path":"/Users/someone/secret"}`)
	case "duplicate_result":
		line(RESULT_OK)
		line(RESULT_OK)
	case "late_record":
		line(RESULT_OK)
		line(delta("late"))
	case "conflict_id":
		line(INIT)
		line(`{"type":"result","session_id":"sess-2","result":"x"}`)
	case "exit_after_result":
		line(RESULT_OK)
		_exit(3)
	case "signal_after_result":
		line(RESULT_OK)
		kill(getpid(), 9)
	case "cancel":
		line(delta("first"))
		sleep(30)
	case "tool":
		line(`{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"readToolCall":{"args":{"path":"SENTINEL-PAYLOAD"}}}}`)
		line(RESULT_OK)
	case "held_pipe":
		line(RESULT_OK)
		pid := fork()
		if pid == 0 {
			signal(SIGTERM, rawptr(uintptr(SIG_IGN)))
			sleep(30)
			_exit(0)
		}
		put_file("grandchild.pid", "wb", itoa(int(pid)))
	case "eof_then_exit":
		line(RESULT_OK)
		close(1)
		usleep(300_000)
	case "usage":
		line(INIT)
		line(RESULT_USAGE)
	case "zero_usage":
		line(RESULT_ZERO)
	case "bad_usage":
		line(`{"type":"result","result":"x","usage":{"input_tokens":"3"}}`)
	case "crlf_coalesced":
		send(strings.concatenate({INIT, "\r\n", delta("a"), "\n\n", delta("b"), "\r\n", RESULT_OK, "\r\n"}))
	case "no_lf_final":
		send(RESULT_OK)
	case:
		// normal: fragmented output with a UTF-8 sequence split across writes
		line(INIT)
		send(`{"type":"assistant","subtype":"delta","text":"hel`)
		usleep(20000)
		send("lo\xe2")
		usleep(20000)
		send("\x80")
		usleep(20000)
		send("\xa8 world\"}\n")
		if scenario == "stream_tool" {
			line(`{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"shellToolCall":{"args":{"text":"SENTINEL"}}}}`)
		}
		line(`{"type":"text","text":"partial"}`)
		line(RESULT_OK)
	}
}
