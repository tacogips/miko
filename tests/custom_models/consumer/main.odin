package main

// Separate consumer of every driver through the public surface: custom model
// strings reach the peer byte for byte, against the offline fixture and a fake
// HTTP transport. Arguments: the directory holding the fixture under the names
// claude, codex, cursor, acp and pi, and an empty clean absolute run directory.
// Expected values are literals, never production constants or encoders. The
// first failure prints "FAIL <label>" and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../cursor"
import ht "../../../httpturn"
import "../../../pi_rpc"

// The bytes 0x21 to 0x7e in order, their JSON string and their path segment.
ALL :: "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
ALL_JSON :: "\"!\\\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\\\]^_`abcdefghijklmnopqrstuvwxyz{|}~\""
ALL_SEGMENT :: "%21%22%23%24%25%26%27%28%29%2A%2B%2C-.%2F0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~"

ARN :: "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0"
MODELS := [?]string{ALL, ARN, "vendor/name-9:free", "vendor/name@20250929[1m]"}
REFUSED := [?]string{"-x/y", "a/b c", "a/b\x7f", "a/é", "a/b\t"}

// A model holding a quote, backslashes, brackets and a substitution pattern.
CONFIG_MODEL :: "v/a\"b\\c{file:/x}[1m]"
CONFIG_ENV :: `{"share":"disabled","autoupdate":false,"permission":{"*":"ask","edit":"ask","bash":"ask","webfetch":"ask"},"model":"v/a\"b\\c\u007bfile:/x}[1m]","small_model":"v/a\"b\\c\u007bfile:/x}[1m]"}`

Driver_Name :: enum {
	Claude,
	Codex,
	Cursor,
	Cursor_Acp,
	Open_Code,
	Muse,
	Kiro,
	Pi,
}

Spec :: struct {
	driver:    Driver_Name,
	model:     string,
	override:  string,
	grant:     string, // acp model_grant and pi allowed model
	literal:   bool, // acp literal_model
	effort:    agent.Effort,
	form:      cursor.Effort_Form,
	session:   string,
	arguments: []string,
}

Run :: struct {
	out:  agent.Outcome,
	work: string, // the child's working directory
}

bin_dir, run_dir: string
counter: int

expect :: proc(condition: bool, label: string, loc := #caller_location) {
	if condition {
		return
	}
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

path :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

make_dir :: proc(dir: string) {
	assert(os.make_directory(dir) == nil)
}

slurp :: proc(name: string) -> string {
	data, err := os.read_entire_file(name, context.allocator)
	if err != nil {
		return ""
	}
	return string(data)
}

on_event :: proc(ctx: rawptr, event: agent.Event) -> bool {
	return true
}

execute :: proc(spec: Spec) -> ^Run {
	counter += 1
	base := fmt.aprintf("%s/case-%d", run_dir, counter)
	make_dir(base)
	work := path(base, "/w")
	make_dir(work)
	r := new(Run)
	r.work = work

	// Options live until run_turn returns.
	claude_options := claude.Options{timeout_ms = 8000, grace_ms = 150, reap_ms = 1500}
	codex_options := codex.Options{trusted_profile = true, turn_ms = 8000, grace_ms = 150, reap_ms = 1500}
	cursor_options: cursor.Options
	acp_options: acp.Options
	pi_options: pi_rpc.Options
	granted := [1]string{spec.grant}

	d: agent.Driver
	config: agent.Session_Config
	env: [2]agent.Env_Entry
	switch spec.driver {
	case .Claude:
		d = claude.driver(&claude_options)
		config = agent.default_config(.ClaudeCode)
		config.accept_unproven_limits = true
		config.executable = path(bin_dir, "/claude")
		env[0] = {"HOME", work}
		config.env = env[:1]
	case .Codex:
		make_dir(path(work, "/home"))
		make_dir(path(work, "/codex-home"))
		d = codex.driver(&codex_options)
		config = agent.default_config(.Codex)
		config.executable = path(bin_dir, "/codex")
		env = {{"HOME", path(work, "/home")}, {"CODEX_HOME", path(work, "/codex-home")}}
		config.env = env[:]
	case .Cursor:
		make_dir(path(base, "/h"))
		make_dir(path(base, "/t"))
		cursor_options = {executable = path(bin_dir, "/cursor"), working_dir = work, home = path(base, "/h"), tmp_dir = path(base, "/t"), timeout_ms = 8000, effort_form = spec.form}
		d = cursor.driver(&cursor_options)
		config = agent.default_config(.Cursor)
		config.accept_unproven_limits = true
		config.executable = cursor_options.executable
	case .Cursor_Acp, .Open_Code, .Muse, .Kiro:
		make_dir(path(base, "/scratch"))
		acp_options = {allocator = context.allocator, scratch_root = path(base, "/scratch"), turn_ms = 8000, grace_ms = 150, reap_ms = 1500, model_grant = spec.grant, literal_model = spec.literal}
		d = acp.driver(&acp_options)
		vendor: agent.Vendor = .CursorAcp
		#partial switch spec.driver {
		case .Open_Code:
			vendor = .OpenCodeAcp
		case .Muse:
			vendor = .MuseAcp
		case .Kiro:
			vendor = .KiroAcp
		}
		config = agent.default_config(vendor)
		config.accept_unproven_limits = true
		config.executable = path(bin_dir, "/acp")
	case .Pi:
		make_dir(path(base, "/scratch"))
		pi_options = {executable = path(bin_dir, "/pi"), working_dir = work, scratch_root = path(base, "/scratch"), allowed_models = granted[:], turn_ms = 8000, grace_ms = 150, reap_ms = 1500}
		d = pi_rpc.driver(&pi_options)
		config = agent.default_config(.PiRpc)
		config.accept_unproven_limits = true
		config.retry = {max_attempts = 1}
	}
	config.working_dir = work
	config.model = spec.model
	config.effort = spec.effort
	config.vendor_session_id = spec.session
	config.arguments = spec.arguments

	input := agent.Turn_Input{prompt = "hello", model_override = spec.override}
	r.out = agent.run_turn(d, config, input, {emit = on_event}, {}, context.allocator)
	return r
}

succeeded :: proc(r: ^Run) -> bool {
	return r.out.err.kind == .None && r.out.close_error.kind == .None
}

launched :: proc(r: ^Run) -> bool {
	return os.exists(path(r.work, "/argv"))
}

record :: proc(args: ..string) -> string {
	b := strings.builder_make()
	for arg in args {
		fmt.sbprintf(&b, "%d:%s\n", len(arg), arg)
	}
	return strings.to_string(b)
}

// One argument vector holds flag immediately followed by value.
argv_pair :: proc(r: ^Run, flag, value: string) -> bool {
	return strings.contains(path("\n", slurp(path(r.work, "/argv"))), path("\n", record(flag, value)))
}

stdin_line :: proc(r: ^Run, containing: string) -> string {
	for line in strings.split(slurp(path(r.work, "/stdin")), "\n") {
		if strings.contains(line, containing) {
			return line
		}
	}
	return ""
}

env_value :: proc(r: ^Run, name: string) -> string {
	for line in strings.split(slurp(path(r.work, "/env")), "\n") {
		if strings.has_prefix(line, name) && len(line) > len(name) && line[len(name)] == '=' {
			return line[len(name) + 1:]
		}
	}
	return ""
}

// The JSON string of a test model: only ALL needs escapes among them.
quoted :: proc(model: string) -> string {
	return ALL_JSON if model == ALL else path(`"`, model, `"`)
}

json_field :: proc(r: ^Run, method, key, model: string) -> bool {
	return strings.contains(stdin_line(r, method), path(`"`, key, `":`, quoted(model)))
}

// The exact place each driver hands the model to its peer.
delivered :: proc(driver: Driver_Name, r: ^Run, model: string) -> bool {
	#partial switch driver {
	case .Claude, .Cursor:
		return argv_pair(r, "--model", model)
	case .Codex:
		return json_field(r, "thread/start", "model", model) && slurp(path(r.work, "/argv")) == record("app-server")
	case .Cursor_Acp:
		return json_field(r, "session/set_model", "modelId", model) && slurp(path(r.work, "/argv")) == record("acp")
	case .Muse:
		return slurp(path(r.work, "/argv")) == record("acp", "--model", model)
	case .Pi:
		return argv_pair(r, "--model", model) && json_field(r, "set_model", "modelId", model)
	}
	return false
}

granted_spec :: proc(driver: Driver_Name, model: string) -> Spec {
	return {driver = driver, model = model, grant = model if driver == .Muse || driver == .Open_Code || driver == .Pi else ""}
}

// 256 and 257 bytes, with the slash the Pi driver needs.
long_model :: proc(n: int) -> string {
	b := make([]u8, n)
	for &x in b {
		x = 'm'
	}
	b[0], b[1] = 'v', '/'
	return string(b)
}

check_model :: proc(driver: Driver_Name, label: string) {
	for model in MODELS {
		r := execute(granted_spec(driver, model))
		expect(succeeded(r) && delivered(driver, r, model), label)
	}
}

check_limit :: proc(driver: Driver_Name, label: string) {
	model := long_model(256)
	r := execute(granted_spec(driver, model))
	expect(succeeded(r) && delivered(driver, r, model), label)
	r = execute(granted_spec(driver, long_model(257)))
	expect(r.out.err.kind == .InvalidParams && !launched(r), label)
}

check_refused :: proc(driver: Driver_Name, label: string) {
	want: agent.Error_Kind = .UnsupportedCapability if driver == .Pi else .InvalidParams
	for model in REFUSED {
		r := execute(granted_spec(driver, model))
		expect(r.out.err.kind == want && !launched(r), label)
	}
}

check_absent :: proc(driver: Driver_Name, label: string) {
	r := execute({driver = driver})
	argv := slurp(path(r.work, "/argv"))
	stdin := slurp(path(r.work, "/stdin"))
	expect(succeeded(r) && launched(r), label)
	expect(!strings.contains(argv, "--model"), label)
	expect(!strings.contains(stdin, `"model`) && !strings.contains(stdin, "set_model"), label)
}

check_override :: proc(driver: Driver_Name, label: string) {
	r := execute({driver = driver, model = "v/base", override = ALL})
	if driver == .Codex {
		expect(succeeded(r) && json_field(r, "thread/start", "model", "v/base") && json_field(r, "turn/start", "model", ALL), label)
	} else {
		expect(succeeded(r) && argv_pair(r, "--model", ALL), label)
		expect(!strings.contains(slurp(path(r.work, "/argv")), "v/base"), label)
	}
}

check_cursor_effort :: proc() {
	Row :: struct {
		model, want: string,
		effort:      agent.Effort,
		form:        cursor.Effort_Form,
	}
	for row in ([?]Row{
		{"team-low", "team-low", .High, .Exact},
		{"team-x", "team-x-high", .High, .Suffix},
		{"v/team-x[1m]", "v/team-x[1m]", .High, .Suffix},
		{"team-x", "team-x-extra-high", .XHigh, .Long_Suffix},
	}) {
		r := execute({driver = .Cursor, model = row.model, effort = row.effort, form = row.form})
		expect(succeeded(r) && argv_pair(r, "--model", row.want), "cursor effort")
	}
}

check_opencode_config :: proc() {
	r := execute({driver = .Open_Code, model = CONFIG_MODEL, grant = CONFIG_MODEL})
	expect(succeeded(r) && env_value(r, "OPENCODE_CONFIG_CONTENT") == CONFIG_ENV, "opencode config")
}

check_acp_literal :: proc() {
	LABEL :: "acp literal"
	// Without the flag the profile's own name selects its default model.
	r := execute({driver = .Open_Code, model = "opencode"})
	expect(succeeded(r) && !strings.contains(env_value(r, "OPENCODE_CONFIG_CONTENT"), `"model"`), LABEL)
	r = execute({driver = .Muse, model = "muse"})
	expect(succeeded(r) && slurp(path(r.work, "/argv")) == record("acp"), LABEL)
	for driver in ([?]Driver_Name{.Open_Code, .Muse}) {
		name := "opencode" if driver == .Open_Code else "muse"
		r = execute({driver = driver, model = name, literal = true})
		expect(r.out.err.kind == .UnsupportedCapability && !launched(r), LABEL)
		r = execute({driver = driver, model = name, grant = name, literal = true})
		expect(succeeded(r), LABEL)
		if driver == .Muse {
			expect(slurp(path(r.work, "/argv")) == record("acp", "--model", "muse"), LABEL)
		} else {
			expect(strings.contains(env_value(r, "OPENCODE_CONFIG_CONTENT"), `"model":"opencode"`), LABEL)
		}
	}
}

// --- http ----------------------------------------------------------------------------

Seen :: struct {
	sends:        int,
	target, body: string,
}

send :: proc(ctx: rawptr, req: ht.Request, control: ht.Control, rx: ht.Receiver) -> ht.Send_Result {
	s := (^Seen)(ctx)
	s.sends += 1
	s.target = strings.clone(req.target)
	s.body = strings.clone(string(req.body))
	_ = rx.head(rx.ctx, 200)
	return {end = .Eof, possible_write = true}
}

never_revoked :: proc(ctx: rawptr) -> bool {
	return false
}

fixed_now :: proc(ctx: rawptr) -> u64 {
	return 1000
}

never_cancelled :: proc(ctx: rawptr) -> bool {
	return false
}

options :: proc(vendor: agent.Vendor, base: string, s: ^Seen) -> ht.Options {
	return {
		vendor = vendor,
		operation = .Turn,
		grant = {vendor = vendor, provider = agent.vendor_info(vendor).id, base = base, class = .Public, revoked = never_revoked},
		transport = {ctx = s, send = send},
		clock = {now_ms = fixed_now},
		deadline_ms = 5000,
	}
}

Http :: struct {
	vendor: agent.Vendor,
	name:   string,
	base:   string,
}

GEMINI_BASE :: "https://generativelanguage.googleapis.com/v1beta"
BODY_VENDORS := [?]Http{
	{.OpenAi, "openai", "https://api.openai.com/v1"},
	{.Anthropic, "anthropic", "https://api.anthropic.com/v1"},
	{.OpenRouter, "openrouter", "https://openrouter.ai/api/v1"},
	{.CursorApi, "cursorapi", "https://api.cursor.com/v0"},
}
GEMINI :: Http{.Gemini, "gemini", GEMINI_BASE}

// The response is empty, so the outcome is an error; only the request matters.
post :: proc(h: Http, model: string) -> (Seen, agent.Outcome) {
	s := new(Seen)
	opts := options(h.vendor, h.base, s)
	config := agent.default_config(h.vendor)
	config.accept_unproven_limits = config.vendor == .CursorApi
	config.model = model
	config.retry = {max_attempts = 1}
	out := agent.run_turn(ht.driver(&opts), config, {prompt = "hello"}, {emit = on_event}, {}, context.allocator)
	return s^, out
}

gemini_is :: proc(model, segment: string) -> bool {
	s, _ := post(GEMINI, model)
	return s.sends == 1 && s.target == path(GEMINI_BASE, "/models/", segment, ":streamGenerateContent?alt=sse")
}

check_http :: proc() {
	expect(gemini_is(ALL, ALL_SEGMENT), "gemini target")
	expect(gemini_is("a%2fb", "a%252fb"), "gemini target")
	for model in ([?]string{".", ".."}) {
		s, out := post(GEMINI, model)
		expect(s.sends == 0 && out.err.kind == .InvalidParams, "gemini target")
	}
	for h in BODY_VENDORS {
		for model in MODELS {
			s, _ := post(h, model)
			expect(s.sends == 1 && strings.contains(s.body, path(`"model":`, quoted(model))), path(h.name, " body"))
		}
	}
	all := [?]Http{BODY_VENDORS[0], BODY_VENDORS[1], BODY_VENDORS[2], BODY_VENDORS[3], GEMINI}
	for h in all {
		label := path(h.name, " limit")
		model := long_model(256)
		s, out := post(h, model)
		expect(s.sends == 1, label)
		if h.vendor == .Gemini {
			expect(strings.contains(s.target, path("/models/v%2F", model[2:], ":")), label)
		} else {
			expect(strings.contains(s.body, path(`"model":"`, model, `"`)), label)
		}
		s, out = post(h, long_model(257))
		expect(s.sends == 0 && out.err.kind == .InvalidParams, label)
		for refused in REFUSED {
			s, out = post(h, refused)
			expect(s.sends == 0 && out.err.kind == .InvalidParams, path(h.name, " refused"))
		}
	}
	// Only the Cursor API may omit the model.
	s, _ := post(BODY_VENDORS[3], "")
	expect(s.sends == 1 && !strings.contains(s.body, `"model"`), "cursorapi absent")
}

decide :: proc(family: ht.Model_Family) -> (Seen, ht.Decisions_Error) {
	s := new(Seen)
	opts := options(.OpenRouter, "https://openrouter.ai/api", s)
	opts.operation = .Decisions
	questions := []ht.Question{{key = "q", kind = .Box, instructions = `"find it"`}}
	request := ht.Decisions_Request{model = "team/any-model", state = `"a text"`, questions = questions, family = family}
	d, err := ht.decide(&opts, request, agent.Cancel{requested = never_cancelled}, context.allocator)
	ht.free_decision(&d, context.allocator)
	return s^, err
}

check_decisions :: proc() {
	s, _ := decide(.Other)
	expect(s.sends == 1 && strings.contains(s.body, `"model":"team/any-model"`), "decisions family")
	refused, err := decide(.Perplexity)
	expect(refused.sends == 0 && err.kind == .InvalidRequest && err.request == .UnsupportedQuestion, "decisions family")
}

main :: proc() {
	assert(len(os.args) == 3)
	bin_dir, run_dir = os.args[1], os.args[2]

	check_model(.Claude, "claude model")
	check_limit(.Claude, "claude limit")
	check_refused(.Claude, "claude refused")
	check_absent(.Claude, "claude absent")
	check_override(.Claude, "claude override")

	check_model(.Codex, "codex model")
	check_limit(.Codex, "codex limit")
	check_refused(.Codex, "codex refused")
	check_absent(.Codex, "codex absent")
	check_override(.Codex, "codex override")

	check_model(.Cursor, "cursor model")
	check_limit(.Cursor, "cursor limit")
	check_refused(.Cursor, "cursor refused")
	check_absent(.Cursor, "cursor absent")
	check_override(.Cursor, "cursor override")
	check_cursor_effort()
	r := execute({driver = .Cursor, session = "a/b"})
	expect(r.out.err.kind == .InvalidParams && !launched(r), "cursor session")

	check_model(.Cursor_Acp, "acp model")
	check_model(.Muse, "acp model")
	check_opencode_config()
	for driver in ([?]Driver_Name{.Cursor_Acp, .Muse, .Open_Code}) {
		if driver != .Open_Code {
			check_limit(driver, "acp limit")
		}
		check_refused(driver, "acp refused")
	}
	check_absent(.Cursor_Acp, "acp absent")
	check_absent(.Muse, "acp absent")
	check_absent(.Open_Code, "acp absent")
	check_acp_literal()
	agent_args := [?]string{"--agent", "a/b"}
	r = execute({driver = .Kiro, arguments = agent_args[:]})
	expect(r.out.err.kind == .UnsupportedCapability && !launched(r), "kiro agent")

	check_model(.Pi, "pi model")
	check_limit(.Pi, "pi limit")
	check_refused(.Pi, "pi refused")
	check_absent(.Pi, "pi absent")

	check_http()
	check_decisions()
	fmt.println("custom models ok")
}
