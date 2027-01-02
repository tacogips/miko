package main

// Separate consumer of the five CLI drivers through the public agent surface,
// against the offline fixture. Arguments: the directory holding the fixture
// under the names claude, codex, cursor, acp and pi, and an empty clean
// absolute run directory. Expected values are literals, never production
// constants. The first failure kills every recorded tool child, prints
// "FAIL <label>" and exits 1.

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../cursor"
import "../../../pi_rpc"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
}

Driver_Name :: enum {
	Claude,
	Codex,
	Cursor,
	Acp,
	Pi,
}

NAMES := [Driver_Name]string{.Claude = "claude", .Codex = "codex", .Cursor = "cursor", .Acp = "acp", .Pi = "pi"}

Spec :: struct {
	driver:         Driver_Name,
	level:          agent.Access_Level,
	scenario:       string,
	turn_ms:        u64, // 0 selects 8000
	cancel_on_tool: bool,
	opencode:       bool, // acp: the OpenCode profile
	profile:        bool, // codex: assert the restricted profile at a tool level too
	withhold_write: bool, // pi: grant every tool but write
}

Run :: struct {
	out:     agent.Outcome,
	kinds:   [dynamic]agent.Event_Kind,
	texts:   [dynamic]string,
	work:    string, // the child's working directory
	elapsed: time.Duration,
	cancel:  bool,
	spec:    Spec,
}

bin_dir, run_dir: string
counter: int
works: [dynamic]string

slurp :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return ""
	}
	return string(data)
}

path :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

tool_pid :: proc(work: string) -> c.int {
	value, ok := strconv.parse_int(slurp(path(work, "/tool.pid")))
	return c.int(value) if ok && value > 1 else 0
}

expect :: proc(condition: bool, label: string, loc := #caller_location) {
	if condition {
		return
	}
	for work in works {
		if pid := tool_pid(work); pid != 0 {
			kill(pid, 9)
		}
	}
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

make_dir :: proc(dir: string) {
	assert(os.make_directory(dir) == nil)
}

on_event :: proc(ctx: rawptr, event: agent.Event) -> bool {
	r := (^Run)(ctx)
	append(&r.kinds, event.kind)
	append(&r.texts, strings.clone(event.text))
	if r.spec.cancel_on_tool && strings.has_prefix(event.text, "tool started") {
		r.cancel = true
	}
	return true
}

cancel_requested :: proc(ctx: rawptr) -> bool {
	return (^Run)(ctx).cancel
}

ALL_TOOLS := [?]string{"bash", "edit", "find", "grep", "ls", "read", "write"}
BUT_WRITE := [?]string{"bash", "edit", "find", "grep", "ls", "read"}

execute :: proc(spec: Spec) -> ^Run {
	counter += 1
	base := fmt.aprintf("%s/case-%d", run_dir, counter)
	make_dir(base)
	work := path(base, "/w")
	make_dir(work)
	assert(os.write_entire_file(path(work, "/scenario"), spec.scenario) == nil)
	append(&works, work)

	r := new(Run)
	r.spec = spec
	r.work = work
	turn_ms := spec.turn_ms if spec.turn_ms != 0 else 8000
	executable := path(bin_dir, "/", NAMES[spec.driver])
	input := agent.Turn_Input{prompt = "hello"}
	sink := agent.Event_Sink{ctx = r, emit = on_event}
	stop := agent.Cancel{ctx = r, requested = cancel_requested}

	// Options live until run_turn returns.
	claude_options := claude.Options{timeout_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
	codex_options := codex.Options{trusted_profile = spec.level == .Locked || spec.profile, turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
	cursor_options: cursor.Options
	acp_options: acp.Options
	pi_options: pi_rpc.Options

	d: agent.Driver
	config: agent.Session_Config
	env: [2]agent.Env_Entry
	switch spec.driver {
	case .Claude:
		d = claude.driver(&claude_options)
		config = agent.default_config(.ClaudeCode)
		config.accept_unproven_limits = true
		config.executable = executable
		config.working_dir = work
		env[0] = {"HOME", work}
		config.env = env[:1]
	case .Codex:
		make_dir(path(work, "/home"))
		make_dir(path(work, "/codex-home"))
		d = codex.driver(&codex_options)
		config = agent.default_config(.Codex)
		config.executable = executable
		config.working_dir = work
		env = {{"HOME", path(work, "/home")}, {"CODEX_HOME", path(work, "/codex-home")}}
		config.env = env[:]
	case .Cursor:
		make_dir(path(base, "/h"))
		make_dir(path(base, "/t"))
		cursor_options = {executable = executable, working_dir = work, home = path(base, "/h"), tmp_dir = path(base, "/t"), timeout_ms = turn_ms}
		d = cursor.driver(&cursor_options)
		config = agent.default_config(.Cursor)
		config.accept_unproven_limits = true
		config.executable = executable
		config.working_dir = work
	case .Acp:
		make_dir(path(base, "/scratch"))
		acp_options = {allocator = context.allocator, scratch_root = path(base, "/scratch"), turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
		d = acp.driver(&acp_options)
		config = agent.default_config(.OpenCodeAcp if spec.opencode else .CursorAcp)
		config.accept_unproven_limits = true
		config.executable = executable
		config.working_dir = work
	case .Pi:
		make_dir(path(base, "/scratch"))
		pi_options = {executable = executable, working_dir = work, scratch_root = path(base, "/scratch"), allowed_tools = ALL_TOOLS[:], turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
		if spec.withhold_write {
			pi_options.allowed_tools = BUT_WRITE[:]
		}
		d = pi_rpc.driver(&pi_options)
		config = agent.default_config(.PiRpc)
		config.accept_unproven_limits = true
		config.retry = {max_attempts = 1}
	}
	config.access = spec.level

	start := time.tick_now()
	r.out = agent.run_turn(d, config, input, sink, stop, context.allocator)
	r.elapsed = time.tick_since(start)
	return r
}

launched :: proc(r: ^Run) -> bool {
	return os.exists(path(r.work, "/argv"))
}

// The fixture's record of an argument vector: length-prefixed, one per line.
argv_is :: proc(r: ^Run, args: []string) -> bool {
	b := strings.builder_make()
	for arg in args {
		fmt.sbprintf(&b, "%d:%s\n", len(arg), arg)
	}
	return slurp(path(r.work, "/argv")) == strings.to_string(b)
}

stdin_line :: proc(r: ^Run, index: int) -> string {
	lines := strings.split(slurp(path(r.work, "/stdin")), "\n")
	if index >= len(lines) {
		return ""
	}
	return lines[index]
}

env_value :: proc(r: ^Run, name: string) -> string {
	for line in strings.split(slurp(path(r.work, "/env")), "\n") {
		if strings.has_prefix(line, name) && len(line) > len(name) && line[len(name)] == '=' {
			return line[len(name) + 1:]
		}
	}
	return ""
}

succeeded :: proc(r: ^Run) -> bool {
	return r.out.err.kind == .None && r.out.close_error.kind == .None
}

// --- argv and wire literals ----------------------------------------------------------

claude_argv :: proc(mode: []string) -> []string {
	out := make([dynamic]string)
	append(&out, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages")
	append(&out, ..mode)
	append(&out, "--disable-slash-commands", "--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`, "--no-session-persistence")
	return out[:]
}

thread_line :: proc(cwd, sandbox, config: string) -> string {
	return path(`{"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"`, cwd, `","sandbox":"`, sandbox, `","approvalPolicy":"never","config":`, config, `}}`)
}

LOCKED_CONFIG :: `{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false,"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}`
TOOL_CONFIG :: `{"web_search":"disabled","mcp_servers":{},"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}`

PI_FIXED := [?]string{"--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-context-files", "--no-mcp", "--no-approve"}

pi_argv :: proc(tail: []string) -> []string {
	out := make([dynamic]string)
	append(&out, ..PI_FIXED[:])
	append(&out, ..tail)
	return out[:]
}

OPENCODE_LOCKED :: `{"share":"disabled","autoupdate":false,"permission":{"*":"ask","edit":"ask","bash":"ask","webfetch":"ask"}}`
OPENCODE_DANGER :: `{"share":"disabled","autoupdate":false,"permission":{"*":"allow"}}`
CANCELLED_REPLY :: `{"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"cancelled"}}}`
GRANTED_REPLY :: `{"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"selected","optionId":"once"}}}`

check_argv :: proc(driver: Driver_Name) {
	switch driver {
	case .Claude:
		levels := [?]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}
		words := [?]string{"read", "workspace", "danger"}
		modes := [?][]string{
			{"--permission-mode", "plan", "--setting-sources", ""},
			{"--permission-mode", "acceptEdits", "--setting-sources", ""},
			{"--permission-mode", "bypassPermissions"},
		}
		for level, i in levels {
			r := execute({driver = driver, level = level, scenario = "ok"})
			label := fmt.aprintf("claude %s argv", words[i])
			expect(argv_is(r, claude_argv(modes[i])), label)
			expect(succeeded(r), label)
		}
	case .Codex:
		levels := [?]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}
		words := [?]string{"read", "workspace", "danger"}
		sandboxes := [?]string{"read-only", "workspace-write", "danger-full-access"}
		for level, i in levels {
			r := execute({driver = driver, level = level, scenario = "ok"})
			label := fmt.aprintf("codex %s wire", words[i])
			expect(stdin_line(r, 2) == thread_line(r.work, sandboxes[i], TOOL_CONFIG), label)
			expect(argv_is(r, {"app-server"}), label)
			expect(succeeded(r), label)
		}
	case .Cursor:
		r := execute({driver = driver, level = .ReadOnly, scenario = "ok"})
		expect(argv_is(r, {"--print", "--output-format", "stream-json", "--mode", "ask", "--sandbox", "enabled", "--trust", "--", "hello"}), "cursor read argv")
		expect(succeeded(r), "cursor read argv")
		r = execute({driver = driver, level = .DangerFullAccess, scenario = "ok"})
		expect(argv_is(r, {"--print", "--output-format", "stream-json", "--force", "--sandbox", "disabled", "--trust", "--", "hello"}), "cursor danger argv")
		expect(succeeded(r), "cursor danger argv")
	case .Acp:
		r := execute({driver = driver, level = .DangerFullAccess, scenario = "permission", opencode = true})
		expect(argv_is(r, {"acp"}), "acp danger argv")
		expect(env_value(r, "OPENCODE_CONFIG_CONTENT") == OPENCODE_DANGER, "acp danger argv")
		expect(stdin_line(r, 3) == GRANTED_REPLY, "acp danger wire")
		expect(succeeded(r), "acp danger wire")
	case .Pi:
		r := execute({driver = driver, level = .ReadOnly, scenario = "ok"})
		expect(argv_is(r, pi_argv({"--tools", "find,grep,ls,read"})), "pi read argv")
		expect(succeeded(r), "pi read argv")
		r = execute({driver = driver, level = .DangerFullAccess, scenario = "ok"})
		expect(argv_is(r, pi_argv({"--tools", "bash,edit,find,grep,ls,read,write"})), "pi danger argv")
		expect(succeeded(r), "pi danger argv")
	}
}

check_golden :: proc(driver: Driver_Name) {
	label := fmt.aprintf("%s locked golden", NAMES[driver])
	switch driver {
	case .Claude:
		r := execute({driver = driver, scenario = "ok"})
		expect(argv_is(r, claude_argv({"--tools", "", "--permission-mode", "dontAsk"})), label)
		expect(succeeded(r), label)
	case .Codex:
		r := execute({driver = driver, scenario = "ok"})
		expect(stdin_line(r, 2) == thread_line(r.work, "read-only", LOCKED_CONFIG), label)
		expect(succeeded(r), label)
	case .Cursor:
		r := execute({driver = driver, scenario = "ok"})
		expect(argv_is(r, {"--print", "--output-format", "stream-json", "--mode", "ask", "--sandbox", "enabled", "--", "hello"}), label)
		expect(succeeded(r), label)
	case .Acp:
		r := execute({driver = driver, scenario = "permission", opencode = true})
		expect(argv_is(r, {"acp"}), label)
		expect(env_value(r, "OPENCODE_CONFIG_CONTENT") == OPENCODE_LOCKED, label)
		expect(stdin_line(r, 3) == CANCELLED_REPLY, label)
		expect(r.out.err.kind == .UnsupportedCapability && r.out.err.unknown_outcome && denials(r) == 1, label)
	case .Pi:
		r := execute({driver = driver, scenario = "ok"})
		expect(argv_is(r, pi_argv({"--no-tools"})), label)
		expect(succeeded(r), label)
	}
}

refused :: proc(spec: Spec, label: string) {
	r := execute(spec)
	expect(r.out.err.kind == .UnsupportedCapability && !launched(r), label)
}

check_refused :: proc(driver: Driver_Name) {
	#partial switch driver {
	case .Cursor:
		refused({driver = driver, level = .WorkspaceWrite, scenario = "ok"}, "cursor workspace refused")
	case .Acp:
		refused({driver = driver, level = .ReadOnly, scenario = "ok"}, "acp read refused")
		refused({driver = driver, level = .WorkspaceWrite, scenario = "ok"}, "acp workspace refused")
	case .Pi:
		refused({driver = driver, level = .WorkspaceWrite, scenario = "ok"}, "pi workspace refused")
		refused({driver = driver, level = .DangerFullAccess, scenario = "ok", withhold_write = true}, "pi grant")
	case .Codex:
		refused({driver = driver, level = .DangerFullAccess, scenario = "ok", profile = true}, "codex profile")
	}
}

tool_warnings :: proc(r: ^Run) -> []string {
	out := make([dynamic]string)
	for kind, i in r.kinds {
		if kind == .Warning && strings.has_prefix(r.texts[i], "tool ") {
			append(&out, r.texts[i])
		}
	}
	return out[:]
}

denials :: proc(r: ^Run) -> (n: int) {
	for kind in r.kinds {
		if kind == .PermissionDenied {
			n += 1
		}
	}
	return n
}

check_counts :: proc(driver: Driver_Name) {
	label := fmt.aprintf("%s counts", NAMES[driver])
	r := execute({driver = driver, level = .DangerFullAccess, scenario = "counts"})
	expect(succeeded(r), label)
	expect(r.out.result.tools == agent.Tool_Counts{started = 3, finished = 2, failed = 1}, label)
	want := [?]string{"tool started: execute", "tool started: edit", "tool finished: execute", "tool failed: edit", "tool finished: other"}
	got := tool_warnings(r)
	expect(len(got) == len(want), label)
	for text, i in want {
		expect(got[i] == text, label)
	}
}

check_denial :: proc(driver: Driver_Name) {
	if driver == .Pi {
		return
	}
	label := fmt.aprintf("%s denial", NAMES[driver])
	r := execute({driver = driver, level = .DangerFullAccess, scenario = "denial"})
	expect(succeeded(r), label)
	want := agent.Tool_Counts{denied = 1}
	if driver == .Cursor {
		want = {started = 1, failed = 1, denied = 1}
	}
	expect(r.out.result.tools == want, label)
	expect(denials(r) == 1, label)
}

check_grant :: proc() {
	r := execute({driver = .Acp, level = .DangerFullAccess, scenario = "permission"})
	expect(succeeded(r) && stdin_line(r, 3) == GRANTED_REPLY && r.out.result.tools.denied == 0 && denials(r) == 0, "acp grant")
	for scenario in ([?]string{"foreign", "no_options"}) {
		r = execute({driver = .Acp, level = .DangerFullAccess, scenario = scenario})
		expect(succeeded(r) && stdin_line(r, 3) == CANCELLED_REPLY && r.out.result.tools.denied == 1, "acp grant")
	}
	refused({driver = .Acp, level = .ReadOnly, scenario = "permission", opencode = true}, "acp grant")
}

check_echo :: proc() {
	for scenario in ([?]string{"echo_absent", "echo_readonly", "echo_external"}) {
		r := execute({driver = .Codex, level = .DangerFullAccess, scenario = scenario})
		expect(r.out.err.kind == .UnsupportedCapability && r.out.attempts == 0 &&
		       r.out.err.code == (agent.LIMITS_UNPROVEN if scenario == "echo_absent" else agent.LIMITS_REFUSED), "codex echo")
		expect(!strings.contains(slurp(path(r.work, "/stdin")), "turn/start"), "codex echo")
	}
}

check_mode :: proc() {
	for scenario in ([?]string{"mode_absent", "mode_default", "no_init"}) {
		r := execute({driver = .Claude, level = .DangerFullAccess, scenario = scenario})
		expect(r.out.err.kind == .UnsupportedCapability &&
		       r.out.err.code == (agent.LIMITS_REFUSED if scenario == "mode_default" else agent.LIMITS_UNPROVEN), "claude mode")
	}
}

check_empty :: proc() {
	r := execute({driver = .Codex, level = .DangerFullAccess, scenario = "empty"})
	e := r.out.err
	expect(e.kind == .EmptyResponse && e.unknown_outcome && !e.retryable && r.out.attempts == 1, "codex empty")
}

check_outcome :: proc(driver: Driver_Name) {
	kinds := [Driver_Name]agent.Error_Kind{.Claude = .Process, .Codex = .Codex, .Cursor = .Protocol, .Acp = .Protocol, .Pi = .Transport}
	label := fmt.aprintf("%s outcome", NAMES[driver])
	r := execute({driver = driver, level = .DangerFullAccess, scenario = "outcome"})
	e := r.out.err
	expect(e.kind == kinds[driver], label)
	expect(e.unknown_outcome && !e.retryable && r.out.attempts == 1, label)
}

gone_within_two_seconds :: proc(pid: c.int) -> bool {
	start := time.tick_now()
	for kill(pid, 0) == 0 {
		if time.tick_since(start) > 2 * time.Second {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
	return true
}

check_child :: proc(driver: Driver_Name) {
	name := NAMES[driver]

	label := fmt.aprintf("%s cancel", name)
	r := execute({driver = driver, level = .DangerFullAccess, scenario = "cancel", cancel_on_tool = true})
	pid := tool_pid(r.work)
	expect(r.out.err.kind == .Cancelled && r.out.err.unknown_outcome && !r.out.err.retryable, label)
	expect(pid != 0 && gone_within_two_seconds(pid), label)

	label = fmt.aprintf("%s deadline", name)
	r = execute({driver = driver, level = .DangerFullAccess, scenario = "deadline", turn_ms = 1500})
	pid = tool_pid(r.work)
	expect(r.out.err.kind == .Transport && r.out.err.unknown_outcome && !r.out.err.retryable, label)
	expect(pid != 0 && gone_within_two_seconds(pid), label)

	label = fmt.aprintf("%s success child", name)
	r = execute({driver = driver, level = .DangerFullAccess, scenario = "success_child", turn_ms = 30000})
	pid = tool_pid(r.work)
	expect(succeeded(r), label)
	expect(r.elapsed < 5 * time.Second, label)
	expect(r.out.result.tools == agent.Tool_Counts{started = 1, finished = 1}, label)
	expect(pid != 0 && gone_within_two_seconds(pid), label)
}

clean :: proc(r: ^Run) -> bool {
	for text in r.texts {
		if strings.contains(text, "CANARY") {
			return false
		}
	}
	for text in ([?]string{r.out.err.message, r.out.close_error.message, r.out.result.result_text, r.out.result.stop_reason, r.out.result.vendor_session_id}) {
		if strings.contains(text, "CANARY") {
			return false
		}
	}
	return true
}

check_secrecy :: proc(driver: Driver_Name) {
	label := fmt.aprintf("%s secrecy", NAMES[driver])
	r := execute({driver = driver, level = .DangerFullAccess, scenario = "secrecy"})
	expect(succeeded(r) && len(tool_warnings(r)) == 2 && clean(r), label)
	if driver == .Claude {
		r = execute({driver = driver, level = .DangerFullAccess, scenario = "secrecy_fail"})
		expect(r.out.err.kind == .Process && clean(r), label)
	}
}

main :: proc() {
	assert(len(os.args) == 3)
	bin_dir, run_dir = os.args[1], os.args[2]
	for driver in Driver_Name {
		check_argv(driver)
		check_golden(driver)
		check_refused(driver)
		check_counts(driver)
		check_denial(driver)
		if driver == .Acp {
			check_grant()
		}
		if driver == .Codex {
			check_echo()
		}
		if driver == .Claude {
			check_mode()
		}
		if driver == .Codex {
			check_empty()
		}
		check_outcome(driver)
		check_child(driver)
		check_secrecy(driver)
	}
	fmt.println("full access ok")
}
