package main

// The CLI programs and HTTP transport are scripted. Every scenario checks
// the public outcome, and every launched fixture must have been reaped.

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../cursor"
import ht "../../../httpturn"
import "../../../pi_rpc"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	kill :: proc(pid: c.int, sig: c.int) -> c.int ---
}

Driver_Name :: enum {Codex, Claude, Acp, Cursor, Pi}
NAMES := [Driver_Name]string{.Codex = "codex", .Claude = "claude", .Acp = "acp", .Cursor = "cursor", .Pi = "pi"}

bin_dir, run_dir: string
counter: int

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

expect :: proc(condition: bool, label: string, loc := #caller_location) {
	if condition do return
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

make_dir :: proc(dir: string) {
	assert(os.make_directory(dir) == nil)
}

ALL_TOOLS := [?]string{"bash", "edit", "find", "grep", "ls", "read", "write"}
MODELS := [?]string{"vendor/fixture"}

Spec :: struct {
	driver: Driver_Name,
	scenario: string,
	accept, strict, profile, saved, readonly: bool,
}

Run :: struct {
	out: agent.Outcome,
	work: string,
}

execute :: proc(spec: Spec) -> Run {
	counter += 1
	base := fmt.aprintf("%s/case-%d", run_dir, counter)
	make_dir(base)
	work := path(base, "/w")
	make_dir(work)
	assert(os.write_entire_file(path(work, "/scenario"), spec.scenario) == nil)
	turn_ms :: 5000
	executable := path(bin_dir, "/", NAMES[spec.driver])
	input := agent.Turn_Input{prompt = "hello"}

	// Options live until run_turn returns.
	claude_options := claude.Options{timeout_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
	codex_options := codex.Options{trusted_profile = spec.profile, require_limits = spec.strict, turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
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
		if spec.strict || spec.saved do config.model = "fixture"
		if spec.saved do codex_options.conversation = {.Resume, "t"}
	case .Cursor:
		make_dir(path(base, "/h"))
		make_dir(path(base, "/t"))
		cursor_options = {executable = executable, working_dir = work, home = path(base, "/h"), tmp_dir = path(base, "/t"), timeout_ms = turn_ms}
		d = cursor.driver(&cursor_options)
		config = agent.default_config(.Cursor)
		config.executable = executable
		config.working_dir = work
	case .Acp:
		make_dir(path(base, "/scratch"))
		acp_options = {allocator = context.allocator, scratch_root = path(base, "/scratch"), turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
		d = acp.driver(&acp_options)
		config = agent.default_config(.CursorAcp)
		if spec.saved {
			home := path(base, "/acp-home")
			make_dir(home)
			acp_options.conversation = {.Resume, "s1"}
			acp_options.conversation_home = home
		}
		if spec.scenario == "contradicted limit" do config.model = "fixture"
		config.executable = executable
		config.working_dir = work
	case .Pi:
		make_dir(path(base, "/scratch"))
		pi_options = {executable = executable, working_dir = work, scratch_root = path(base, "/scratch"), allowed_tools = ALL_TOOLS[:], turn_ms = turn_ms, grace_ms = 150, reap_ms = 1500}
		pi_options.allowed_models = MODELS[:]
		d = pi_rpc.driver(&pi_options)
		config = agent.default_config(.PiRpc)
		config.retry = {max_attempts = 1}
		if spec.scenario == "contradicted limit" do config.model = MODELS[0]
	}
	config.access = .ReadOnly if spec.readonly else .Locked
	config.accept_unproven_limits = spec.accept
	return {agent.run_turn(d, config, input, {}, {}, context.allocator), work}
}

check_reaped :: proc(run: Run, label: string, launched: bool) {
	pid, ok := strconv.parse_int(slurp(path(run.work, "/leader.pid")))
	if !launched {
		expect(!ok && !os.exists(path(run.work, "/leader.pid")), label)
		return
	}
	expect(ok && pid > 1, label)
	expect(kill(c.int(pid), 0) == -1 && posix.errno() == .ESRCH, label)
	expect(kill(c.int(-pid), 0) == -1 && posix.errno() == .ESRCH, label)
}

check :: proc(spec: Spec, label: string, code: i64, unproven: agent.Limits = {}, kind := agent.Error_Kind.UnsupportedCapability) {
	run := execute(spec)
	defer agent.free_outcome(&run.out, context.allocator)
	err := run.out.err
	want_kind := agent.Error_Kind.None if code == -1 else kind
	if err.kind != want_kind || (code != -1 && err.code != code) {
		fmt.eprintfln("%s: got %v %d %s", label, err.kind, err.code, err.message)
	}
	expect(err.kind == want_kind && (code == -1 || err.code == code), label)
	expect(err.conversation_refused == (spec.scenario == "refused"), label)
	if want_kind == .None {
		expect(run.out.result.result_text == "done" && run.out.result.unproven == unproven, label)
		if spec.scenario == "counted" do expect(run.out.result.tools.started == 1, label)
	} else {
		expect(run.out.result.result_text == "", label)
		if kind == .UnsupportedCapability && code == 0 do expect(err.unknown_outcome, label)
		if spec.strict && spec.scenario != "strict reroute" {
			expect(!strings.contains(slurp(path(run.work, "/stdin")), `"method":"turn/start"`), label)
		}
	}
	launched := spec.scenario != "profile both" && (spec.scenario != "unproven refused" || spec.driver == .Claude)
	check_reaped(run, label, launched)
}

Http_Script :: struct {
	body: string,
	sends: int,
}

send_http :: proc(ctx: rawptr, _: ht.Request, _: ht.Control, receiver: ht.Receiver) -> ht.Send_Result {
	script := (^Http_Script)(ctx)
	script.sends += 1
	if !receiver.head(receiver.ctx, 200) || !receiver.bytes(receiver.ctx, transmute([]u8)script.body) {
		return {end = .Failure, possible_write = true}
	}
	return {end = .Eof, possible_write = true}
}

now :: proc(_: rawptr) -> u64 { return 1 }
revoked :: proc(_: rawptr) -> bool { return false }

http :: proc(vendor: agent.Vendor, base, body, label: string, code: i64 = 0, web := false) {
	script := Http_Script{body = body}
	// lifetime: the transport context is owned by this call through run_turn.
	options := ht.Options{
		vendor = vendor,
		operation = .Turn,
		grant = {vendor = vendor, provider = agent.vendor_info(vendor).id, base = base, class = .Public, revoked = revoked},
		transport = {ctx = &script, send = send_http},
		clock = {now_ms = now},
		deadline_ms = 10000,
		web_search = web,
	}
	config := agent.default_config(vendor)
	config.model = "fixture"
	out := agent.run_turn(ht.driver(&options), config, {prompt = "hello"}, {}, {}, context.allocator)
	defer agent.free_outcome(&out, context.allocator)
	expect(script.sends == (0 if vendor == .CursorApi else 1), label)
	if code < 0 {
		expect(out.err.kind == .None && out.result.result_text == "done", label)
	} else {
		expect(out.err.kind == .UnsupportedCapability && out.err.code == code && out.result.result_text == "", label)
		if vendor != .CursorApi do expect(out.err.unknown_outcome, label)
	}
}

frame :: proc(body: string) -> string {
	return path("data: ", body, "\n\n")
}

check_http :: proc() {
	openai :: "https://api.openai.com/v1"
	anthropic :: "https://api.anthropic.com/v1"
	gemini :: "https://generativelanguage.googleapis.com/v1beta"
	openrouter :: "https://openrouter.ai/api/v1"
	for row in ([?]struct {
		vendor: agent.Vendor,
		base, name, tool, unknown, stop: string,
	}{
		{.OpenAi, openai, "openai",
		 `{"type":"response.output_item.added","item":{"type":"function_call"}}`,
		 `{"type":"response.completed","response":{"output":[{"type":"future"}]}}`,
		 `{"type":"response.completed","response":{"status":"tool_calls"}}`},
		{.Anthropic, anthropic, "anthropic",
		 `{"type":"content_block_start","content_block":{"type":"tool_use"}}`,
		 `{"type":"content_block_delta","delta":{"type":"future"}}`,
		 `{"type":"message_delta","delta":{"stop_reason":"tool_use"}}`},
		{.Gemini, gemini, "gemini",
		 `{"candidates":[{"content":{"parts":[{"functionCall":{"name":"tool"}}]}}]}`,
		 `{"candidates":[{"content":{"parts":[{"future":true}]}}]}`,
		 `{"candidates":[{"finishReason":"UNEXPECTED_TOOL_CALL"}]}`},
		{.OpenRouter, openrouter, "openrouter",
		 `{"choices":[{"delta":{"tool_calls":[{"id":"tool"}]}}]}`,
		 `{"choices":[{"delta":{"future":true}}]}`,
		 `{"choices":[{"finish_reason":"tool_calls"}]}`},
	}) {
		http(row.vendor, row.base, frame(row.tool), path("http ", row.name, " tool"))
		http(row.vendor, row.base, frame(row.unknown), path("http ", row.name, " unknown item"))
		http(row.vendor, row.base, frame(row.stop), path("http ", row.name, " tool stop"))
	}
	http(.OpenAi, openai, frame(`{"type":"response.created","response":{"tools":[{"type":"function"}]}}`), "http openai contradicted limit", 7001)
	http(.OpenAi, openai, path(
	     frame(`{"type":"response.output_item.added","item":{"type":"web_search_call"}}`),
	     frame(`{"type":"response.output_text.delta","delta":"done"}`),
	     frame(`{"type":"response.completed","response":{"status":"completed"}}`)), "http openai web search", -1, true)
	http(.Anthropic, anthropic, path(
	     frame(`{"type":"content_block_start","content_block":{"type":"server_tool_use","name":"web_search"}}`),
	     frame(`{"type":"content_block_delta","delta":{"type":"input_json_delta"}}`),
	     frame(`{"type":"content_block_start","content_block":{"type":"web_search_tool_result"}}`),
	     frame(`{"type":"content_block_delta","delta":{"type":"citations_delta"}}`),
	     frame(`{"type":"content_block_delta","delta":{"type":"signature_delta"}}`),
	     frame(`{"type":"content_block_delta","delta":{"type":"text_delta","text":"done"}}`),
	     frame(`{"type":"message_delta","delta":{"stop_reason":"end_turn"}}`)), "http anthropic web search", -1, true)
	http(.CursorApi, "https://api.cursor.com/v0", "", "http cursor unproven refused", 7003)
}

main :: proc() {
	assert(len(os.args) == 3)
	bin_dir, run_dir = os.args[1], os.args[2]
	limits := [Driver_Name]agent.Limits{
		.Codex = {.Tools}, .Claude = {}, .Acp = {.Tools}, .Cursor = {.Tools, .Sandbox}, .Pi = {.Tools},
	}
	for driver in Driver_Name {
		name := NAMES[driver]
		check({driver = driver, scenario = "clean", accept = true}, path(name, " clean"), -1, limits[driver])
		check({driver = driver, scenario = "known tool", accept = true}, path(name, " known tool"), 0)
		check({driver = driver, scenario = "unknown item", accept = true}, path(name, " unknown item"), 0)
		code := i64(7002 if driver == .Acp || driver == .Pi else 7001)
		check({driver = driver, scenario = "contradicted limit", accept = true, saved = driver == .Acp}, path(name, " contradicted limit"), code)
		check({driver = driver, scenario = "unproven refused"}, path(name, " unproven refused"), 7003)
	}
	check({driver = .Codex, scenario = "request", accept = true}, "codex request", 0)
	check({driver = .Codex, scenario = "strict clean", accept = true, strict = true}, "codex strict clean", -1, {.Tools})
	for row in ([?]struct {name: string, code: i64}{
		{"strict sandbox", 7003}, {"strict policy", 7003}, {"strict cwd", 7003},
		{"strict model missing", 7003}, {"strict model", 7002}, {"strict kept", 7001}, {"strict reroute", 7002},
	}) {
		check({driver = .Codex, scenario = row.name, accept = true, strict = true}, path("codex ", row.name), row.code)
	}
	check({driver = .Codex, scenario = "profile", profile = true}, "codex profile", -1)
	check({driver = .Codex, scenario = "profile both", profile = true, accept = true}, "codex profile both", 0, {}, .InvalidParams)
	check({driver = .Codex, scenario = "refused", accept = true, saved = true}, "codex refused", -32000, {}, .Codex)
	check({driver = .Codex, scenario = "saved limit", accept = true, saved = true}, "codex saved limit", 7001)
	check({driver = .Acp, scenario = "refused", accept = true, saved = true}, "acp refused", 0, {}, .Protocol)
	check({driver = .Acp, scenario = "late tool", accept = true}, "acp late tool", 0)
	check({driver = .Acp, scenario = "late call", accept = true}, "acp late call", 0)
	check({driver = .Pi, scenario = "late tool", accept = true}, "pi late tool", 0)
	for driver in ([?]Driver_Name{.Codex, .Claude}) {
		check({driver = driver, scenario = "counted", readonly = true}, path(NAMES[driver], " counted"), -1)
	}
	check({driver = .Cursor, scenario = "counted", accept = true, readonly = true}, "cursor counted", -1, {.Sandbox})
	check({driver = .Pi, scenario = "counted", accept = true, readonly = true}, "pi counted", -1, {.Tools})
	check_http()
	fmt.println("Strict limits fixtures passed")
}
