package main

// Deterministic fake `claude` executable for the offline tests. It performs no
// network access, reads no credentials and never inspects the host beyond its
// own argv, environment, cwd and stdin. The scenario is the last component of
// its working directory. Failed self-checks exit with a fixed code:
//   97 argv mismatch, 96 environment mismatch, 95 stdin mismatch.
// Request content is never printed.

import "core:c"
import stdlib "core:c/libc"
import "core:os"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	close :: proc(fd: c.int) -> c.int ---
	getcwd :: proc(buf: [^]c.char, size: c.size_t) -> cstring ---
	_exit :: proc(code: c.int) -> ! ---
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	getpid :: proc() -> c.int ---
	fork :: proc() -> c.int ---
	usleep :: proc(us: c.uint) -> c.int ---
	_NSGetEnviron :: proc() -> ^[^]cstring ---
}

exit :: proc(code: int) -> ! {
	_exit(c.int(code))
}

FIXED :: [?]string{
	"-p", "--input-format", "stream-json", "--output-format", "stream-json",
	"--verbose", "--include-partial-messages", "--tools", "",
	"--permission-mode", "dontAsk", "--disable-slash-commands",
	"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
	"--no-session-persistence",
}

STDIN_HELLO :: `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}` + "\n"
STDIN_SYSTEM :: `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Instructions:\nsys \"x\""},{"type":"text","text":"é \"q\"\n$(touch x)"}]}}` + "\n"

F_INIT :: `{"type":"system","subtype":"init","session_id":"sess-1","model":"claude-test-1"}`
F_HEL :: `{"type":"stream_event","session_id":"sess-1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}}`
F_THINK :: `{"type":"stream_event","session_id":"sess-1","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hm"}}}`
F_LO :: `{"type":"stream_event","session_id":"sess-1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}}`
F_ASSISTANT :: `{"type":"assistant","session_id":"sess-1","message":{"role":"assistant","content":[{"type":"text","text":"Hello"}],"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2}}}`
F_RESULT :: `{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"Hello","stop_reason":"end_turn","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":200000}}}`
F_RESULT_ZERO :: `{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"Zero","usage":{"input_tokens":0,"output_tokens":0}}`
F_RESULT_BLANK :: `{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"  "}`
F_ASSISTANT_SNAP :: `{"type":"assistant","session_id":"sess-1","message":{"role":"assistant","content":[{"type":"text","text":"Snap"}]}}`
F_ERROR :: `{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"sess-1"}`
F_TOOL :: `{"type":"assistant","session_id":"sess-1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}`
F_CONTROL :: `{"type":"control_request","request_id":"1","request":{"subtype":"can_use_tool"}}`

write_all :: proc(fd: c.int, s: string) {
	data := transmute([]u8)s
	off := 0
	for off < len(data) {
		n := write(fd, &data[off], uint(int(len(data)) - off))
		if n <= 0 {
			return
		}
		off += n
	}
}

line :: proc(s: string) {
	write_all(1, s)
	write_all(1, "\n")
}

sleep_forever :: proc() {
	for {
		usleep(100_000)
	}
}

scenario_name :: proc() -> string {
	buf: [4096]u8
	if getcwd(raw_data(buf[:]), len(buf)) == nil {
		exit(94)
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	path := string(buf[:n])
	start := 0
	for i in 0 ..< len(path) {
		if path[i] == '/' {
			start = i + 1
		}
	}
	// The slice points into a stack buffer; copy it to the heap.
	name := make([]u8, n - start)
	copy(name, path[start:])
	return string(name)
}

check_argv :: proc(name: string) {
	args := os.args
	expected_model := ""
	if name == "model" {
		expected_model = "claude-test-1"
	} else if name == "model_override" {
		expected_model = "override-2"
	}
	// Effort scenarios fix the model and require exactly one trailing
	// "--effort medium" pair after the model pair.
	medium := name == "effort_medium" || name == "effort_medium_same_override"
	if medium {
		expected_model = "claude-test-1"
	}
	create := name == "conversation_create" || name == "conversation_missing" || name == "conversation_conflict"
	resume := name == "conversation_resume" || name == "conversation_wrong"
	want := len(FIXED) + 1
	if create {want -= 1}
	if resume {want += 1}
	if expected_model != "" {
		want += 2
	}
	if medium {
		want += 2
	}
	if len(args) != want || len(args[0]) == 0 || args[0][0] != '/' {
		exit(97)
	}
	fixed := FIXED
	count := len(fixed) - int(create || resume)
	for item, i in fixed[:count] {
		if args[i + 1] != item {
			exit(97)
		}
	}
	if resume && (args[count+1] != "--resume" || args[count+2] != "sess-1") {exit(97)}
	if expected_model != "" {
		at := want - 2
		if medium {
			at = want - 4
			if args[want - 2] != "--effort" || args[want - 1] != "medium" {
				exit(97)
			}
		}
		if args[at] != "--model" || args[at + 1] != expected_model {
			exit(97)
		}
	}
	// No other effort switch may appear anywhere, in any scenario.
	for arg, i in args {
		if i > 0 && arg == "--effort" && !(medium && i == want - 2) {
			exit(97)
		}
	}
}

check_env :: proc() {
	env := _NSGetEnviron()^
	seen_path := false
	for i := 0; env[i] != nil; i += 1 {
		entry := string(env[i])
		eq := -1
		for j in 0 ..< len(entry) {
			if entry[j] == '=' {
				eq = j
				break
			}
		}
		if eq < 0 {
			exit(96)
		}
		key := entry[:eq]
		switch key {
		case "PATH":
			if entry[eq + 1:] != "/usr/bin:/bin" {
				exit(96)
			}
			seen_path = true
		case "HOME", "TMPDIR", "LANG", "LC_ALL":
		case:
			exit(96)
		}
	}
	if !seen_path {
		exit(96)
	}
}

read_stdin :: proc() -> []u8 {
	data := make([dynamic]u8)
	buf: [8192]u8
	for {
		n := read(0, raw_data(buf[:]), len(buf))
		if n <= 0 {
			break
		}
		append(&data, ..buf[:n])
	}
	return data[:]
}

check_stdin :: proc(name: string) {
	data := read_stdin()
	want := STDIN_HELLO
	if name == "system_unicode" {
		want = STDIN_SYSTEM
	}
	if string(data) != want {
		exit(95)
	}
}

normal_flow :: proc() {
	line(F_INIT)
	line(F_THINK)
	line(F_HEL)
	line(F_LO)
	line(F_ASSISTANT)
	line(F_RESULT)
}

main :: proc() {
	name := scenario_name()
	check_argv(name)
	check_env()

	switch name {
	case "early_close":
		close(0)
		normal_flow()
		exit(0)
	case "flood_stdout":
		check_stdin(name)
		chunk: [4096]u8
		for i in 0 ..< len(chunk) {
			chunk[i] = 'x'
		}
		for {
			n := write(1, raw_data(chunk[:]), len(chunk))
			if n <= 0 {
				exit(0)
			}
		}
	}

	check_stdin(name)

	switch name {
	case "ok", "model", "model_override", "system_unicode", "effort_medium", "effort_medium_same_override":
		normal_flow()
	case "conversation_create", "conversation_resume":
		normal_flow()
	case "conversation_missing":
		line(F_INIT)
		line(`{"type":"result","subtype":"success","result":"missing ID"}`)
	case "conversation_conflict":
		line(F_INIT)
		line(`{"type":"result","subtype":"success","session_id":"different","result":"conflicting ID"}`)
	case "conversation_wrong":
		line(`{"type":"result","subtype":"success","session_id":"different","result":"wrong ID"}`)
	case "chunky":
		text := F_INIT + "\n" + F_THINK + "\n" + F_HEL + "\n" + F_LO + "\n" + F_ASSISTANT + "\n" + F_RESULT + "\n"
		data := transmute([]u8)string(text)
		for i in 0 ..< len(data) {
			write(1, &data[i], 1)
			if i % 64 == 0 {
				usleep(100)
			}
		}
	case "crlf":
		write_all(1, F_INIT + "\r\n" + F_HEL + "\r\n" + F_LO + "\r\n" + F_RESULT + "\r\n")
	case "error_result":
		line(F_INIT)
		line(F_HEL)
		line(F_ERROR)
	case "bad_json":
		write_all(1, "{oops}\n")
	case "partial_exit":
		line(F_INIT)
		line(F_HEL)
		exit(0)
	case "exit7":
		exit(7)
	case "kill_self":
		kill(getpid(), 9)
		sleep_forever()
	case "deny_tool":
		line(F_INIT)
		line(F_TOOL)
		sleep_forever()
	case "control_request":
		line(F_INIT)
		line(F_CONTROL)
		sleep_forever()
	case "ignore_term":
		stdlib.signal(15, transmute(proc "c" (c.int))uintptr(1)) // SIG_IGN
		line(F_INIT)
		line(F_HEL)
		sleep_forever()
	case "stall":
		sleep_forever()
	case "stderr_flood":
		chunk: [4096]u8
		for i in 0 ..< len(chunk) {
			chunk[i] = 'e'
		}
		for _ in 0 ..< 256 {
			write(2, raw_data(chunk[:]), len(chunk))
		}
		normal_flow()
	case "group_holder":
		pid := fork()
		if pid == 0 {
			for _ in 0 ..< 300 {
				usleep(100_000) // holds inherited stdout for 30 s unless killed
			}
			exit(0)
		}
		normal_flow()
	case "holder_tail":
		// A descendant keeps stdout open while the leader ends mid-line right
		// after a valid result: there is never an EOF to expose the tail.
		pid := fork()
		if pid == 0 {
			for _ in 0 ..< 300 {
				usleep(100_000)
			}
			exit(0)
		}
		normal_flow()
		write_all(1, `{"type":"result"`)
	case "dup_result":
		normal_flow()
		line(F_RESULT)
	case "exit3_after_result":
		normal_flow()
		exit(3)
	case "usage_zero":
		line(F_INIT)
		line(F_RESULT_ZERO)
	case "blank_fallback":
		line(F_INIT)
		line(F_HEL)
		line(F_ASSISTANT_SNAP)
		line(F_RESULT_BLANK)
	case "empty":
		line(F_INIT)
		line(F_RESULT_BLANK)
	case:
		exit(93)
	}
	exit(0)
}
