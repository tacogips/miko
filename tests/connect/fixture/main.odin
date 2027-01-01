package main

// Scripted local peer. All records and mock sessions stay in the test folder.
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

die :: proc() -> ! { os.exit(90) }

path :: proc(a, b: string) -> string {
	result, err := strings.concatenate({a, "/", b})
	if err != nil do die()
	return result
}

read :: proc(file: string) -> string {
	bytes, err := os.read_entire_file(file, context.allocator)
	return "" if err != nil else string(bytes)
}

write :: proc(file, text: string) {
	if os.write_entire_file(file, transmute([]u8)text) != nil do die()
}

append_record :: proc(file, text: string) {
	f, err := os.open(file, {.Write, .Create, .Append})
	if err != nil || f == nil do die()
	n, werr := os.write(f, transmute([]u8)text)
	cerr := os.close(f)
	if n != len(text) || werr != nil || cerr != nil do die()
}

env :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return "" if value == nil else string(value)
}

ignore_term :: proc "c" (_: posix.Signal) {}

wait_forever :: proc() -> ! {
	for { _ = posix.pause() }
}

receive_line :: proc() -> bool {
	data: [1]u8
	for {
		n := posix.read(0, raw_data(data[:]), 1)
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		if data[0] == '\n' do return true
	}
}

codex_driver :: proc() {
	home := env("CODEX_HOME")
	if home == "" || !receive_line() do die()
	reply, err := strings.concatenate({`{"id":1,"result":{"codexHome":"`, home, `"}}`})
	if err != nil do die()
	fmt.println(reply)
	if !receive_line() || !receive_line() do die()
	fmt.println(`{"id":2,"result":{"thread":{"id":"fixture-thread"}}}`)
	for receive_line() {}
}

main :: proc() {
	executable := os.args[0]
	vendor := executable[strings.last_index(executable, "/") + 1:]
	args, err := strings.join(os.args[1:], " ")
	if err != nil do die()
	if args == "app-server" {
		codex_driver()
		return
	}

	home := env("HOME")
	// This cwd record also catches a launch with HOME missing.
	append_record("invocations", fmt.tprintfln("%s", args))
	if home == "" do os.exit(87)
	scenario := read(path(home, "scenario"))
	record := path(home, "argv")
	append_record(record, fmt.tprintfln("%s", args))
	write(path(home, "pid"), fmt.tprint(posix.getpid()))

	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	for value, i := posix.environ[0], 0; value != nil; value, i = posix.environ[i+1], i+1 {
		entry := string(value)
		eq := strings.index(entry, "=")
		if eq < 0 do die()
		n, e := strings.write_string(&builder, entry[:eq+1])
		if e != nil || n != eq + 1 do die()
		nl, newline_err := strings.write_byte(&builder, '\n')
		if newline_err != nil || nl != 1 do die()
	}
	write(path(home, "env"), strings.to_string(builder))
	write(path(home, "path"), env("PATH"))
	write(path(home, "tmp"), env("TMPDIR"))
	write(path(home, "codex-home"), env("CODEX_HOME"))

	session := path(home, "session")
	switch args {
	case "logout", "auth logout":
		if scenario == "failure" do os.exit(2)
		if os.exists(session) && os.remove(session) != nil do die()
	case "login status", "auth status --json", "login --status":
		// These commands must get EOF on stdin before answering.
		if receive_line() do die()
		switch scenario {
		case "signal":
			_ = posix.raise(.SIGKILL)
			die()
		case "exit-two": os.exit(2)
		case "garbage": fmt.println("unknown status"); return
		case "string": fmt.println(`{"loggedIn":"true"}`); return
		case "claude-exit-one": fmt.println(`{"loggedIn":false}`); os.exit(1)
		case "claude-yes-exit-one": fmt.println(`{"loggedIn":true}`); os.exit(1)
		case "codex-wrong-code": fmt.eprintln("Not logged in"); return
		case "codex-wrong-line": fmt.eprintln("Not logged in extra"); os.exit(1)
		case "codex-yes-exit-one": fmt.eprintln("Logged in using fixture"); os.exit(1)
		case "confirm-wait": wait_forever()
		}
		found := os.exists(session)
		switch vendor {
		case "codex":
			if found {
				fmt.eprintln("Logged in using fixture")
			} else {
				fmt.eprintln("Not logged in")
				os.exit(1)
			}
		case "claude":
			fmt.eprintln("stderr noise outside the JSON")
			fmt.println("{\n  \"loggedIn\": true\n}" if found else "{\n  \"loggedIn\": false\n}")
		case "agy":
			if !found do os.exit(1)
		case: die()
		}
	case "login", "login --device-auth", "auth login":
		switch scenario {
		case "failure":
			fmt.eprintln("Denied person@example.test sk-short ABCD-EFGH https://example.test/path 123456789012345678901234567890")
			os.exit(2)
		case "timeout":
			_ = posix.signal(.SIGTERM, ignore_term)
			wait_forever()
		case "flood":
			block: [4096]u8
			for &b in block do b = 'x'
			for _ in 0 ..< 67 {
				if posix.write(1, raw_data(block[:]), len(block)) != len(block) do die()
			}
			die()
		}
		fmt.eprintln("\x1b[31mhttps://example.test/login?fixture=1\x1b[0m")
		fmt.eprintln("https://example.test/login?fixture=1 http://localhost https://a@b")
		fmt.eprintln("ABCD-EFGH")
		if scenario == "cancel" do wait_forever()
		if scenario != "unconfirmed" do write(session, "")
	case: die()
	}
}
