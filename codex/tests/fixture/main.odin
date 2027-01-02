package main

// Deterministic synthetic `codex app-server` for the offline tests. It speaks
// only newline-delimited JSON on stdin/stdout, performs no network access,
// reads no credentials and never inspects the host beyond its own argv,
// environment, cwd and stdin. The scenario is the last component of its
// working directory. Self-check failures exit with a fixed code:
//   97 argv mismatch, 96 environment mismatch, 95 stdin mismatch, 93 unknown
// scenario. Request content is never printed. It parses stdin independently of
// the driver and asserts exact ordering, IDs, params, environment and cwd.

import "core:c"
import stdlib "core:c/libc"
import "core:os"
import "core:sys/posix"
import "core:strings"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	getcwd :: proc(buf: [^]c.char, size: c.size_t) -> cstring ---
	_exit :: proc(code: c.int) -> ! ---
	fork :: proc() -> c.int ---
	usleep :: proc(us: c.uint) -> c.int ---
	_NSGetEnviron :: proc() -> ^[^]cstring ---
}

exit :: proc(code: int) -> ! {
	_exit(c.int(code))
}

write_all :: proc(fd: c.int, s: string) {
	data := transmute([]u8)s
	off := 0
	for off < len(data) {
		n := write(fd, &data[off], len(data) - uint(off))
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

// --- stdin line reader -----------------------------------------------------------

pending: [dynamic]u8

// next_line blocks for one LF-terminated line. Returns false at EOF.
next_line :: proc() -> (string, bool) {
	for {
		for b, i in pending {
			if b == '\n' {
				out := strings.clone(string(pending[:i]))
				remaining := len(pending) - i - 1
				copy(pending[:remaining], pending[i + 1:])
				resize(&pending, remaining)
				return out, true
			}
		}
		buf: [8192]u8
		n := read(0, raw_data(buf[:]), len(buf))
		if n <= 0 {
			return "", false
		}
		append(&pending, ..buf[:n])
	}
}

expect_line :: proc(want: string) {
	got, ok := next_line()
	if !ok || got != want {
		exit(95)
	}
}

expect_prefix :: proc(prefix: string) -> string {
	got, ok := next_line()
	if !ok || !strings.has_prefix(got, prefix) {
		exit(95)
	}
	return got
}

// --- environment and argv -------------------------------------------------------------

cwd_path :: proc() -> string {
	buf: [4096]u8
	if getcwd(raw_data(buf[:]), len(buf)) == nil {
		exit(94)
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	return strings.clone(string(buf[:n]))
}

scenario_name :: proc(path: string) -> string {
	start := 0
	for i in 0 ..< len(path) {
		if path[i] == '/' {
			start = i + 1
		}
	}
	return path[start:]
}

codex_home: string

check_env :: proc(cwd: string) {
	env := _NSGetEnviron()^
	seen_home, seen_codex := false, false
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
		key, value := entry[:eq], entry[eq + 1:]
		switch key {
		case "HOME":
			seen_home = true
			if !strings.has_prefix(value, cwd) {
				exit(96)
			}
		case "CODEX_HOME":
			seen_codex = true
			codex_home = strings.clone(value)
			if !strings.has_prefix(value, cwd) {
				exit(96)
			}
		case "TMPDIR":
			if !strings.has_prefix(value, cwd) {
				exit(96)
			}
		case "LANG", "LC_ALL":
		case:
			exit(96) // nothing ambient may leak in
		}
	}
	if !seen_home || !seen_codex {
		exit(96)
	}
}

check_argv :: proc(name: string) {
	args := os.args
	if len(args) != 2 || len(args[0]) == 0 || args[0][0] != '/' || args[1] != "app-server" {
		exit(97)
	}
}

// --- protocol fragments ---------------------------------------------------------------

INIT_LINE :: `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"miko","version":"1.0"}}}`
INITIALIZED_LINE :: `{"method":"initialized","params":{}}`
THREAD_PREFIX :: `{"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"`
THREAD_MID :: `","sandbox":"read-only","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{}`
TURN_PREFIX :: `{"id":3,"method":"turn/start","params":{"threadId":"thr-1","input":[{"type":"text","text":`
INTERRUPT_LINE :: `{"id":4,"method":"turn/interrupt","params":{"threadId":"thr-1","turnId":"turn-1"}}`

T :: `"threadId":"thr-1","turnId":"turn-1"`

REPLY3 :: `{"id":3,"result":{"turn":{"id":"turn-1","status":"inProgress"}}}`
DELTA_HEL :: `{"method":"item/agentMessage/delta","params":{` + T + `,"itemId":"m1","delta":"Hel"}}`
DELTA_LO :: `{"method":"item/agentMessage/delta","params":{` + T + `,"itemId":"m1","delta":"lo"}}`
SNAP_HELLO :: `{"method":"item/completed","params":{` + T + `,"item":{"type":"agentMessage","id":"m1","text":"Hello"}}}`
USAGE :: `{"method":"thread/tokenUsage/updated","params":{` + T + `,"tokenUsage":{"total":{"inputTokens":7,"outputTokens":3,"cachedInputTokens":0,"totalTokens":42,"reasoningOutputTokens":1},"modelContextWindow":200000}}}`
DONE :: `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed"}}}`
FAILED :: `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"failed"}}}`
INTERRUPTED :: `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"interrupted"}}}`
NOSTATUS :: `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1"}}}`
TOOL :: `{"method":"item/started","params":{` + T + `,"item":{"type":"commandExecution","id":"c1"}}}`
FOREIGN_DELTA :: `{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-X","delta":"FOREIGN"}}`
OTHER_THREAD_DELTA :: `{"method":"item/agentMessage/delta","params":{"threadId":"thr-X","turnId":"turn-1","delta":"FOREIGN"}}`
MISSING_DELTA :: `{"method":"item/agentMessage/delta","params":{"delta":"FOREIGN"}}`
FOREIGN_DONE :: `{"method":"turn/completed","params":{"threadId":"thr-X","turn":{"id":"turn-1","status":"completed"}}}`
THINK_A :: `{"method":"item/reasoning/summaryTextDelta","params":{` + T + `,"itemId":"r1","delta":"think-a"}}`
THINK_B :: `{"method":"item/reasoning/textDelta","params":{` + T + `,"itemId":"r2","delta":"think-b"}}`
REASON_DONE_1 :: `{"method":"item/completed","params":{` + T + `,"item":{"type":"reasoning","id":"r1","summary":["dup"],"content":[]}}}`
REASON_DONE_3 :: `{"method":"item/completed","params":{` + T + `,"item":{"type":"reasoning","id":"r3","summary":["s1","s2"],"content":[]}}}`

// handshake performs the exact negotiation and returns after thread/start.
handshake :: proc(cwd: string, model: string = "", read_only := false) {
	expect_line(INIT_LINE)
	line(strings.concatenate({`{"id":1,"result":{"codexHome":"`, codex_home, `","userAgent":"fixture"}}`}))
	expect_line(INITIALIZED_LINE)
	got := expect_prefix(strings.concatenate({THREAD_PREFIX, cwd, THREAD_MID}))
	if read_only {
		if strings.contains(got, `"shell_tool":false`) do exit(95)
		line(strings.concatenate({`{"id":2,"result":{"thread":{"id":"thr-1"},"sandbox":{"type":"readOnly"},"approvalPolicy":"never","cwd":"`, cwd, `"}}`}))
		return
	}
	if !strings.contains(got, `"features":{"shell_tool":false`) {
		exit(95)
	}
	tail := `"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}}}`
	if model != "" {
		tail = strings.concatenate({`"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}},"model":"`, model, `"}}`})
	}
	if !strings.has_suffix(got, tail) {
		exit(95)
	}
	line(`{"id":2,"result":{"thread":{"id":"thr-1"}}}`)
}

expect_response :: proc(want: string) {
	expect_line(want)
}

// --- peer observation -------------------------------------------------------------------

// The observation scenarios use a multibyte thread id (9 decoded bytes) and keep
// a transcript of every line received so a consumer can compare wire traffic.
PEER_T :: `"threadId":"thr-é€","turnId":"turn-1"`

transcript: [dynamic]u8

peer_receive :: proc() -> (string, bool) {
	got, ok := next_line()
	if ok {
		append(&transcript, ..transmute([]u8)got)
		append(&transcript, u8('\n'))
		if os.write_entire_file("transcript", transcript[:]) != nil {
			exit(98)
		}
	}
	return got, ok
}

peer_expect :: proc(want: string) {
	got, ok := peer_receive()
	if !ok || got != want {
		exit(95)
	}
}

peer_finish :: proc() {
	for {
		if _, ok := peer_receive(); !ok {
			break
		}
	}
	sleep_forever()
}

// peer_session requires the exact startup denial responses before it answers
// thread/start in the denied startup scenario.
peer_session :: proc(cwd, name: string) {
	peer_expect(INIT_LINE)
	line(strings.concatenate({`{"id":1,"result":{"codexHome":"`, codex_home, `"}}`}))
	peer_expect(INITIALIZED_LINE)
	got, ok := peer_receive()
	if !ok || !strings.has_prefix(got, strings.concatenate({THREAD_PREFIX, cwd, THREAD_MID})) {
		exit(95)
	}
	if name == "peer_startup" {
		line(`{"id":"s1","method":"item/commandExecution/requestApproval","params":{}}`)
		peer_expect(`{"id":"s1","result":{"decision":"denied"}}`)
		line(`{"id":"s2","method":"some/unknown","params":{}}`)
		peer_expect(`{"id":"s2","error":{"code":-32601,"message":"method not supported"}}`)
	}
	if name == "peer_startup" {
		if !strings.contains(got, `"view_image":false`) do exit(95)
		line(`{"id":2,"result":{"thread":{"id":"thr-\u00e9\u20ac"}}}`)
	} else {
		if !strings.contains(got, `"multi_agent":false,"dynamic_tools":false`) || strings.contains(got, `"shell_tool":false`) do exit(95)
		line(strings.concatenate({`{"id":2,"result":{"thread":{"id":"thr-\u00e9\u20ac"},"approvalPolicy":"never","cwd":"`,
		                          cwd, `","sandbox":{"type":"readOnly"}}}`}))
	}
	peer_expect(`{"id":3,"method":"turn/start","params":{"threadId":"thr-é€","input":[{"type":"text","text":"hello"}]}}`)
	line(REPLY3)
	line(`{"method":"item/agentMessage/delta","params":{` + PEER_T + `,"itemId":"m1","delta":"Hel"}}`)
	if name != "peer_startup" {
		line(`{"id":20,"method":"item/fileChange/requestApproval","params":{` + PEER_T + `}}`)
		peer_expect(`{"id":20,"result":{"decision":"denied"}}`)
	}
	if name == "peer_cancel" {
		peer_expect(`{"id":4,"method":"turn/interrupt","params":{"threadId":"thr-é€","turnId":"turn-1"}}`)
		line(`{"id":4,"result":{}}`)
		line(`{"method":"turn/completed","params":{"threadId":"thr-é€","turn":{"id":"turn-1","status":"interrupted"}}}`)
		peer_finish()
	}
	line(`{"method":"item/agentMessage/delta","params":{` + PEER_T + `,"itemId":"m1","delta":"lo"}}`)
	status := "failed" if name == "peer_failed" else "completed"
	line(strings.concatenate({`{"method":"turn/completed","params":{"threadId":"thr-é€","turn":{"id":"turn-1","status":"`, status, `"}}}`}))
	peer_finish()
}

main :: proc() {
	cwd := cwd_path()
	name := scenario_name(cwd)
	check_argv(name)
	check_env(cwd)

	if strings.has_prefix(name, "receipt_") {
		receipt_session(cwd, name)
		exit(0)
	}

	switch name {
	case "peer_startup", "peer_clean", "peer_failed", "peer_cancel":
		peer_session(cwd, name)
	}

	switch name {
	case "exit_early":
		expect_line(INIT_LINE)
		exit(0)
	case "bad_home":
		expect_line(INIT_LINE)
		line(`{"id":1,"result":{"codexHome":"/somewhere/else"}}`)
		sleep_forever()
	case "thread_fail":
		expect_line(INIT_LINE)
		line(strings.concatenate({`{"id":1,"result":{"codexHome":"`, codex_home, `"}}`}))
		expect_line(INITIALIZED_LINE)
		expect_prefix(THREAD_PREFIX)
		line(`{"id":2,"error":{"code":-32002,"message":"no thread"}}`)
		sleep_forever()
	case "open_stall":
		expect_line(INIT_LINE)
		sleep_forever()
	case "banner":
		write_all(1, "\n")
		line("starting codex app-server")
		handshake(cwd)
		expect_prefix(TURN_PREFIX)
		line(REPLY3)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	}

	switch name {
	case "steer_ok", "steer_wrong_turn", "steer_cross_reply", "steer_rejected", "steer_terminal":
		handshake(cwd)
		expect_prefix(TURN_PREFIX)
		line(REPLY3)
		expect_line(`{"jsonrpc":"2.0","id":5,"method":"turn/steer","params":{"threadId":"thr-1","expectedTurnId":"turn-1","input":[{"type":"text","text":"keep \"going\""}]}}`)
		switch name {
		case "steer_ok":
			line(`{"id":5,"result":{"turnId":"turn-1"}}`)
			line(`{"id":5,"result":{"turnId":"duplicate"}}`)
		case "steer_wrong_turn":
			line(`{"id":5,"result":{"turnId":"wrong"}}`)
		case "steer_cross_reply":
			line(`{"id":6,"result":{"turnId":"turn-1"}}`)
		case "steer_rejected":
			line(`{"id":5,"error":{"code":-32001,"message":"refused"}}`)
		}
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	}

	switch name {
	case "model", "encode_override":
		handshake(cwd, "gpt-test-1")
	case "settle_ack", "settle_done", "stale", "deny":
		handshake(cwd, read_only = true)
	case:
		handshake(cwd)
	}
	turn := expect_prefix(TURN_PREFIX)
	want := ""
	switch name {
	case "ok":
		want = TURN_PREFIX + `"hello"}]}}`
	case "model":
		want = TURN_PREFIX + `"hello"}],"model":"gpt-test-1","effort":"high"}}`
	case "system":
		want = TURN_PREFIX + `"sys \"x\"\n\né \"q\"\n$(touch x)"}]}}`
	case "encode_override":
		want = TURN_PREFIX + `"hello"}],"model":"ov-2","effort":"low"}}`
	case "encode_schema":
		want = TURN_PREFIX + `"hello"}],"outputSchema":{"type":"object","properties":{}}}}`
	case "encode_images":
		want = strings.concatenate({TURN_PREFIX, `"hello"},{"type":"localImage","path":"`, cwd,
			`/img/a.png"},{"type":"image","url":"data:image/png;base64,QUJD"}]}}`})
	case "encode_imageonly":
		want = TURN_PREFIX + `""},{"type":"image","url":"data:image/png;base64,QUJD"}]}}`
	case "encode_efforts":
		// Each effort string appears exactly once and in the documented place.
		if !strings.has_suffix(turn, `"effort":"xhigh"}}`) {
			exit(95)
		}
	}
	if want != "" && turn != want {
		exit(95)
	}
	switch name {
	case "ok", "model", "system", "encode_override", "encode_schema", "encode_images", "encode_imageonly", "encode_efforts":
		line(REPLY3)
		line(`{"method":"turn/started","params":{"threadId":"thr-1","turn":{"id":"turn-1"}}}`)
		line(DELTA_HEL)
		line(DELTA_LO)
		line(USAGE)
		line(SNAP_HELLO)
		line(DONE)
		sleep_forever()
	case "split":
		text := strings.concatenate({REPLY3, "\n", DELTA_HEL, "\n", DELTA_LO, "\n", DONE, "\n"})
		data := transmute([]u8)text
		for i in 0 ..< len(data) {
			write(1, &data[i], 1)
			if i % 32 == 0 {
				usleep(200)
			}
		}
		sleep_forever()
	case "tail":
        write_all(1, REPLY3+"\n"+DELTA_HEL+"\n"+DONE+"\n")
        sleep_forever()
    case "dup", "early_dup", "failure_first", "flush":
        zero :: `{"method":"thread/tokenUsage/updated","params":{` + T + `,"tokenUsage":{"total":{"totalTokens":0}}}}`
        if name=="early_dup" {
            write_all(1, DELTA_HEL+"\n"+USAGE+"\n"+DONE+"\n"+zero+"\n"+FAILED+"\n"+REPLY3+"\n")
        } else if name=="dup" {
            write_all(1, REPLY3+"\n"+REPLY3+"\n"+DELTA_HEL+"\n"+USAGE+"\n"+USAGE+"\n"+zero+"\n"+DONE+"\n"+DONE+"\n"+FAILED+"\n"+DELTA_LO+"\n"+USAGE+"\n")
        } else if name=="failure_first" {
            write_all(1, REPLY3+"\n"+DELTA_HEL+"\n"+USAGE+"\n"+FAILED+"\n"+DONE+"\n"+zero+"\n")
        } else {
            write_all(1, REPLY3+"\n"+DELTA_HEL+"\n"+USAGE+"\n"+DONE+"\n")
        }
        sleep_forever()
    case "settle_ack", "settle_done":
        line(REPLY3)
        line(USAGE)
        expect_line(INTERRUPT_LINE)
        line(`{"id":4,"result":{}}`)
        line(`{"id":4,"result":{}}`)
        line(DELTA_HEL)
        line(USAGE)
        line(FOREIGN_DONE)
        line(`{"id":7,"method":"item/commandExecution/requestApproval","params":{` + T + `}}`)
        expect_response(`{"id":7,"result":{"decision":"denied"}}`)
        if posix.mkdir("denied.ok", {.IRUSR,.IWUSR,.IXUSR}) != {} { _exit(96) }
        if name=="settle_done" {
            write_all(1, DONE+"\n"+INTERRUPTED+"\n"+USAGE+"\n")
        }
        sleep_forever()
    case "coalesced":
		write_all(1, strings.concatenate({REPLY3, "\r\n", DELTA_HEL, "\r\n", DELTA_LO, "\r\n", DONE, "\r\n"}))
		sleep_forever()
	case "early":
		// Notices for the thread arrive before the turn/start reply.
		line(DELTA_HEL)
		line(FOREIGN_DELTA)
		line(DELTA_LO)
		line(DONE)
		line(REPLY3)
		sleep_forever()
	case "stale":
		line(`{"id":"3","result":{"turn":{"id":"turn-bad"}}}`)
		line(`{"id":9,"result":{}}`)
		line(`{"id":3,"method":"item/commandExecution/requestApproval","params":{` + T + `}}`)
		expect_response(`{"id":3,"result":{"decision":"denied"}}`)
		line(REPLY3)
		line(REPLY3)
		line(`{"id":3,"result":{"turn":{"id":"turn-other"}}}`)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "foreign":
		line(REPLY3)
		line(FOREIGN_DELTA)
		line(OTHER_THREAD_DELTA)
		line(MISSING_DELTA)
		line(FOREIGN_DONE)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "deny":
		line(`{"id":"a","method":"item/commandExecution/requestApproval","params":{"threadId":"thr-9"}}`)
		expect_response(`{"id":"a","result":{"decision":"denied"}}`)
		line(REPLY3)
		line(`{"id":10,"method":"item/fileChange/requestApproval","params":{` + T + `}}`)
		expect_response(`{"id":10,"result":{"decision":"denied"}}`)
		line(`{"id":-11,"method":"item/permissions/requestApproval","params":{` + T + `}}`)
		expect_response(`{"id":-11,"result":{"permissions":{},"strictAutoReview":true}}`)
		line(`{"id":12,"method":"item/tool/requestUserInput","params":{` + T + `}}`)
		expect_response(`{"id":12,"result":{"answers":{}}}`)
		line(`{"id":13,"method":"item/tool/call","params":{` + T + `}}`)
		expect_response(`{"id":13,"result":{"success":false,"contentItems":[]}}`)
		line(`{"id":14,"method":"mcpServer/elicitation/request","params":{` + T + `}}`)
		expect_response(`{"id":14,"result":{"action":"decline"}}`)
		line(`{"id":15,"method":"execCommandApproval","params":{` + T + `}}`)
		expect_response(`{"id":15,"result":{"decision":"denied"}}`)
		line(`{"id":16,"method":"applyPatchApproval","params":{` + T + `}}`)
		expect_response(`{"id":16,"result":{"decision":"denied"}}`)
		line(`{"id":17,"method":"some/unknown","params":{}}`)
		expect_response(`{"id":17,"error":{"code":-32601,"message":"method not supported"}}`)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "ack_eof":
		line(REPLY3)
		exit(0)
	case "silent":
		line(REPLY3)
		sleep_forever()
	case "reject":
		line(`{"id":3,"error":{"code":-32001,"message":"rejected"}}`)
		sleep_forever()
	case "failed":
		line(REPLY3)
		line(DELTA_HEL)
		line(FAILED)
		sleep_forever()
	case "interrupted":
		line(REPLY3)
		line(INTERRUPTED)
		sleep_forever()
	case "nostatus":
		line(REPLY3)
		line(NOSTATUS)
		sleep_forever()
	case "dup_terminal":
		line(REPLY3)
		line(DELTA_HEL)
		line(DONE)
		line(DELTA_LO)
		line(FAILED)
		sleep_forever()
	case "tool":
		line(REPLY3)
		line(TOOL)
		sleep_forever()
	case "reasoning":
		line(REPLY3)
		line(THINK_A)
		line(THINK_B)
		line(REASON_DONE_1)
		line(REASON_DONE_3)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "blank":
		line(REPLY3)
		line(DONE)
		sleep_forever()
	case "cancel":
		line(REPLY3)
		line(DELTA_HEL)
		expect_line(INTERRUPT_LINE)
		line(`{"id":4,"result":{}}`)
		line(INTERRUPTED)
		sleep_forever()
	case "cancel_terminal_first":
		line(REPLY3)
		line(DELTA_HEL)
		expect_line(INTERRUPT_LINE)
		line(INTERRUPTED)
		sleep_forever()
	case "cancel_ignored":
		stdlib.signal(15, transmute(proc "c" (c.int))uintptr(1)) // SIG_IGN
		line(REPLY3)
		line(DELTA_HEL)
		sleep_forever()
	case "term_ignored":
		stdlib.signal(15, transmute(proc "c" (c.int))uintptr(1))
		line(REPLY3)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "group_holder":
		pid := fork()
		if pid < 0 {
			exit(71)
		}
		if pid == 0 {
			for _ in 0 ..< 300 {
				usleep(100_000) // holds inherited stdout for 30 s unless killed
			}
			exit(0)
		}
		line(REPLY3)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "holder_tail":
		// A descendant keeps stdout open while the leader ends mid-line: no
		// EOF ever exposes the unterminated tail.
		pid := fork()
		if pid < 0 {
			exit(71)
		}
		if pid == 0 {
			for _ in 0 ..< 300 {
				usleep(100_000)
			}
			exit(0)
		}
		line(REPLY3)
		line(DELTA_HEL)
		write_all(1, `{"method":"item/agentMessage/del`)
		exit(0)
	case "stderr_flood":
		chunk: [4096]u8
		for i in 0 ..< len(chunk) {
			chunk[i] = 'e'
		}
		for _ in 0 ..< 256 {
			write(2, raw_data(chunk[:]), len(chunk))
		}
		line(REPLY3)
		line(DELTA_HEL)
		line(DONE)
		sleep_forever()
	case "oversize":
		line(REPLY3)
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
	case "bad_json":
		line(REPLY3)
		write_all(1, "{oops}\n")
		sleep_forever()
	case "early_overflow":
		for _ in 0 ..< 5 {
			line(DELTA_HEL)
		}
		line(REPLY3)
		sleep_forever()
	case:
		exit(93)
	}
	// Silence unused-variable checks for scenarios that do not inspect the turn.
	_ = turn
	exit(0)
}
