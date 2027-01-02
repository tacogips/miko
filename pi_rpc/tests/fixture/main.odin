package main

// Synthetic Pi RPC peer. It implements only the line-framed protocol the driver
// speaks; it has no provider, credential, network or user data. The scenario is
// the text of the file "scenario" in its working directory, and it records what
// it observed in "launch.txt" and "commands.log" there. Exit code 97 means the
// driver launched it with unexpected arguments, 96 with an unexpected
// environment.

import "core:c"
import "core:os"
import "core:strings"

// Fixture-local oracle values, deliberately not taken from production packages.
SIGKILL :: 9
SIGTERM :: 15
SIG_IGN :: 1
FRAME_CAP_BYTES :: 1024 * 1024
TEXT_CAP_BYTES :: 4 * 1024 * 1024

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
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

// Returns false at EOF.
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
			return string(b[:]), true
		}
		append(&b, x)
	}
}

send :: proc(s: string) {
	bytes := transmute([]u8)s
	at: int = 0
	total: int = len(bytes)
	for at < total {
		left: int = total - at
		k := write(1, &bytes[at], uint(left))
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

delta_frame :: proc(escaped: string) -> string {
	return strings.concatenate({`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"`, escaped, `"}}`})
}

field :: proc(text, key: string) -> string {
	at := strings.index(text, key)
	if at < 0 {
		return ""
	}
	rest := text[at + len(key):]
	end := strings.index_byte(rest, '"')
	if end < 0 {
		return ""
	}
	return rest[:end]
}

respond :: proc(id, command, data: string, success := true) {
	flag := "true" if success else "false"
	line(strings.concatenate({`{"type":"response","id":"`, id, `","command":"`, command, `","success":`, flag, `,"data":`, data, `}`}))
}

scenario: string

FAILED :: `{"role":"assistant","stopReason":"error","errorMessage":"429: raw secret-token provider_error_code tpm_rate_limit_exceeded"}`
RECOVERED :: `{"role":"assistant","stopReason":"stop","usage":{"input":456,"output":4,"cost":{"total":0.125,"totalFromProvider":true}}}`

failure_events :: proc() {
	line(`{"type":"message_update","assistantMessageEvent":{"type":"error"}}`)
	line(`{"type":"message_end","message":` + FAILED + `}`)
	line(`{"type":"agent_end","messages":[` + FAILED + `]}`)
}

env_present :: proc(name: string) -> bool {
	return os.get_env(name, context.allocator) != ""
}

on_prompt :: proc(id: string) -> bool {
	switch scenario {
	case "malformed":
		line("{bad")
		return true
	case "oversized":
		big := make([]u8, FRAME_CAP_BYTES + 1)
		for &b in big {
			b = 'x'
		}
		send(string(big))
		send("\n")
		return true
	case "exit":
		_exit(4)
	case "die":
		kill(getpid(), SIGKILL)
	case "stale_reply":
		respond("noko-1", "get_state", "{}")
		return true
	case "prompt_failed":
		respond(id, "prompt", "{}", false)
		return true
	case "bad_disposition":
		respond(id, "prompt", `{"disposition":"queued"}`)
		return true
	case "handled":
		respond(id, "prompt", `{"disposition":"handled"}`)
		return true
	case "handled_then_text":
		respond(id, "prompt", `{"disposition":"handled"}`)
		line(delta_frame("late"))
		return true
	}
	respond(id, "prompt", `{"disposition":"started"}`)
	switch scenario {
	case "dialog", "unknown_dialog":
		method := "confirm" if scenario == "dialog" else "unrecognized_method"
		line(strings.concatenate({`{"type":"extension_ui_request","id":"dialog-1","method":"`, method, `"}`}))
	case "notify":
		line(`{"type":"extension_ui_request","id":"n-1","method":"notify"}`)
		line(delta_frame("quiet"))
		line(`{"type":"agent_settled"}`)
	case "tool":
		line(`{"type":"tool_execution_start"}`)
	case "unknown_event":
		line(`{"type":"mystery"}`)
	case "retry_success", "retry_failure", "error":
		failure_events()
		if scenario != "error" {
			line(`{"type":"auto_retry_start"}`)
			if scenario == "retry_failure" {
				line(`{"type":"auto_retry_end","success":false}`)
				line(`{"type":"agent_settled"}`)
				return true
			}
			line(delta_frame("pong"))
			line(`{"type":"message_end","message":{"role":"assistant","stopReason":"stop"}}`)
			line(`{"type":"auto_retry_end","success":true}`)
			line(`{"type":"agent_end","messages":[` + RECOVERED + `]}`)
		}
		line(`{"type":"agent_settled"}`)
	case "retry_reordered":
		failure_events()
		line(`{"type":"auto_retry_start"}`)
		line(`{"type":"auto_retry_end","success":true}`)
		line(delta_frame("pong"))
		line(`{"type":"agent_settled"}`)
	case "retry_partial":
		failure_events()
		line(`{"type":"auto_retry_start"}`)
		line(delta_frame("pong"))
		line(`{"type":"agent_settled"}`)
	case "retry_repeated":
		failure_events()
		line(`{"type":"auto_retry_start"}`)
		line(`{"type":"auto_retry_start"}`)
		line(delta_frame("pong"))
		line(`{"type":"agent_settled"}`)
	case "retry_conflict":
		failure_events()
		line(`{"type":"auto_retry_start"}`)
		line(`{"type":"message_update","assistantMessageEvent":{"type":"error"}}`)
		line(`{"type":"message_end","message":` + RECOVERED + `}`)
		line(`{"type":"auto_retry_end","success":true}`)
		line(`{"type":"agent_end","messages":[` + RECOVERED + `]}`)
		line(`{"type":"agent_settled"}`)
	case "retry_mixed":
		line(delta_frame("bad"))
		failure_events()
		line(`{"type":"auto_retry_start"}`)
		line(delta_frame("pong"))
		line(`{"type":"message_end","message":` + RECOVERED + `}`)
		line(`{"type":"auto_retry_end","success":true}`)
		line(`{"type":"agent_end","messages":[` + RECOVERED + `]}`)
		line(`{"type":"agent_settled"}`)
	case "conflict_summary":
		line(delta_frame("x"))
		line(`{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"429 rate_limit_exceeded"}}`)
		line(`{"type":"agent_end","messages":[{"role":"assistant","stopReason":"error","errorMessage":"500 boom"}]}`)
		line(`{"type":"agent_settled"}`)
	case "cancel":
		line(delta_frame("hello"))
	case "usage":
		line(delta_frame("ok"))
		line(`{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"input":7,"output":3,"totalTokens":42}}}`)
		line(`{"type":"agent_settled"}`)
	case "usage_zero":
		line(delta_frame("ok"))
		line(`{"type":"agent_end","messages":[{"role":"assistant","usage":{"input":0,"cost":{"total":0}}}]}`)
		line(`{"type":"agent_settled"}`)
	case "usage_bad":
		line(delta_frame("ok"))
		line(`{"type":"message_end","message":{"role":"assistant","usage":{"input":-1}}}`)
		line(`{"type":"agent_settled"}`)
	case "drop_settled":
		line(delta_frame("partial"))
		_exit(0)
	case "empty":
		line(`{"type":"agent_settled"}`)
	case "duplicate_settled":
		line(delta_frame("ok"))
		line(`{"type":"agent_settled"}`)
		line(`{"type":"agent_settled"}`)
	case "conflicting_reply":
		respond(id, "prompt", `{"disposition":"started"}`)
		line(delta_frame("ok"))
		line(`{"type":"agent_settled"}`)
	case "secret_delta":
		key := os.get_env("OPENROUTER_API_KEY", context.allocator)
		home := os.get_env("HOME", context.allocator)
		half := len(key) / 2
		line(delta_frame(key[:half]))
		line(delta_frame(strings.concatenate({key[half:], " ", home})))
		line(`{"type":"agent_settled"}`)
	case "cap_text", "cap_text_over":
		chunk := make([]u8, 1_000_000)
		for &b in chunk {
			b = 'a'
		}
		for _ in 0 ..< 4 {
			line(delta_frame(string(chunk)))
		}
		remainder := TEXT_CAP_BYTES - 4_000_000
		if scenario == "cap_text_over" {
			remainder += 1
		}
		line(delta_frame(string(chunk[:remainder])))
		line(`{"type":"agent_settled"}`)
	case "skip_flood", "frame_flood":
		pad := strings.repeat("p", 150)
		count := 60000 if scenario == "skip_flood" else 70000
		for _ in 0 ..< count {
			if scenario == "skip_flood" {
				line(strings.concatenate({`{"type":"agent_start","pad":"`, pad, `"}`}))
			} else {
				line(`{"type":"agent_start"}`)
			}
		}
		line(delta_frame("done"))
		line(`{"type":"agent_settled"}`)
	case "byte_flood":
		pad := strings.repeat("p", 100_000)
		for _ in 0 ..< 200 {
			line(strings.concatenate({`{"type":"agent_start","pad":"`, pad, `"}`}))
		}
		line(delta_frame("done"))
		line(`{"type":"agent_settled"}`)
	case:
		// normal, late_output, late_flood, trailing_partial, nonzero_exit, held_pipe
		send(`{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"hel`)
		usleep(20000)
		send("lo\xe2")
		usleep(20000)
		send("\x80")
		usleep(20000)
		send("\xa8world\"}}\n")
		line(`{"type":"agent_settled"}`)
	}
	return true
}

after_eof :: proc() {
	switch scenario {
	case "late_output":
		line(`{"type":"agent_start"}`)
	case "late_flood":
		pad := strings.repeat("p", 100_000)
		for _ in 0 ..< 200 {
			line(strings.concatenate({`{"type":"agent_start","pad":"`, pad, `"}`}))
		}
	case "trailing_partial":
		send(`{"type":"agent_start"`)
	case "nonzero_exit":
		_exit(3)
	case "held_pipe":
		pid := fork()
		if pid == 0 {
			signal(SIGTERM, rawptr(uintptr(SIG_IGN)))
			sleep(30)
			_exit(0)
		}
		put_file("grandchild.pid", "wb", itoa(int(pid)))
		put_file("ready", "wb", "")
	}
}

itoa :: proc(v: int) -> string {
	digits: [24]u8
	at := len(digits)
	x := v
	if x == 0 {
		return "0"
	}
	for x > 0 {
		at -= 1
		digits[at] = u8('0' + x % 10)
		x /= 10
	}
	return strings.clone(string(digits[at:]))
}

main :: proc() {
	expected := [?]string{"--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-context-files", "--no-mcp", "--no-approve", "--no-tools"}
	args := os.args[1:]
	if len(args) != len(expected) && len(args) != len(expected) + 4 {
		_exit(97)
	}
	for want, i in expected {
		if args[i] != want {
			_exit(97)
		}
	}
	if len(args) > len(expected) && (args[len(expected)] != "--provider" || args[len(expected) + 1] != "openrouter" || args[len(expected) + 2] != "--model") {
		_exit(97)
	}
	if env_present("PI_TEST_CANARY") || env_present("PATH") || env_present("USER") || env_present("SHELL") {
		_exit(96)
	}
	if !env_present("HOME") || !env_present("TMP") || !env_present("TEMP") || !env_present("TMPDIR") {
		_exit(96)
	}
	record := strings.builder_make()
	for a in args {
		strings.write_string(&record, "arg:")
		strings.write_string(&record, a)
		strings.write_string(&record, "\n")
	}
	for name in ([?]string{"HOME", "TMP", "TEMP", "TMPDIR", "OPENROUTER_API_KEY"}) {
		if env_present(name) {
			strings.write_string(&record, "env:")
			strings.write_string(&record, name)
			strings.write_string(&record, "\n")
		}
	}
	strings.write_string(&record, "home:")
	strings.write_string(&record, os.get_env("HOME", context.allocator))
	strings.write_string(&record, "\npid:")
	strings.write_string(&record, itoa(int(getpid())))
	strings.write_string(&record, "\n")
	put_file("launch.txt", "wb", strings.to_string(record))
	data, err := os.read_entire_file("scenario", context.allocator)
	if err == nil {
		scenario = strings.trim_space(string(data))
	}
	switch scenario {
	case "cancel", "stall", "dialog", "unknown_dialog":
		// Dialog scenarios ignore TERM so bytes already in the pipe (the
		// cancel response) are read and logged before EOF ends the child.
		signal(SIGTERM, rawptr(uintptr(SIG_IGN)))
	}
	for {
		text, ok := read_line()
		if !ok {
			break
		}
		head := text[:min(len(text), 400)]
		put_file("commands.log", "ab", strings.concatenate({itoa(len(text)), "\t", head, "\n"}))
		kind := field(text, `"type":"`)
		id := field(text, `"id":"`)
		switch kind {
		case "get_state":
			if scenario == "silent" {
				put_file("ready", "wb", "")
				sleep(30)
			}
			if scenario == "state_fail" {
				respond(id, "get_state", "{}", false)
			} else {
				respond(id, "get_state", "{}")
			}
			if scenario == "stall" {
				// One byte proves delivery began. Leave the rest stuck in the pipe.
				if read(0, &input[0], 1) != 1 {
					_exit(93)
				}
				put_file("ready", "wb", "")
				sleep(30)
			}
		case "set_model":
			model := field(text, `"modelId":"`)
			switch scenario {
			case "model_conflict":
				model = "other/model"
			case "model_reject":
				respond(id, "set_model", "{}", false)
				continue
			}
			respond(id, "set_model", strings.concatenate({`{"provider":"openrouter","modelId":"`, model, `"}`}))
		case "prompt":
			_ = on_prompt(id)
		case "abort":
			sleep(30)
		}
	}
	after_eof()
}
