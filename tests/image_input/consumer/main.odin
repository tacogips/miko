package main

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../cursor"
import "../../../pi_rpc"
import "../../../process"

foreign import libc "system:c"
foreign libc {
	kill :: proc "c" (pid, sig: c.int) -> c.int ---
}

Driver_Name :: enum { claude, acp, pi, codex, cursor }
CLI_IMAGES := [4]Driver_Name{.claude, .acp, .pi, .codex}
SMALL := [3]agent.Image_Input{
	{mime_type = "image/png", data_base64 = "QUJD"},
	{mime_type = "image/jpeg", data_base64 = "REVG"},
	{mime_type = "image/webp", data_base64 = "R0hJ"},
}
PROMPT :: "synthetic image question"
ENCODED_5_MB :: 6_666_668
LARGE_ALLOWANCE :: 16 * 1024 * 1024

bin_dir, run_dir: string
case_number: int

expect :: proc(passed: bool, label: string, loc := #caller_location) {
	if passed { return }
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

path :: proc(parts: ..string) -> string {
	s, err := strings.concatenate(parts, context.temp_allocator)
	assert(err == nil)
	return s
}

slurp :: proc(name: string) -> string {
	data, err := os.read_entire_file(name, context.temp_allocator)
	return string(data) if err == nil else ""
}

write_string :: proc(name, value: string) {
	assert(os.write_entire_file(name, transmute([]u8)value) == nil)
}

make_dir :: proc(name: string) {
	assert(os.make_directory(name) == nil)
}

Probe :: struct {
	stall: string,
	secret: string,
	cancellation_at: u64,
	saw_secret: bool,
}

cancel_on_stall :: proc(ctx: rawptr) -> bool {
	p := (^Probe)(ctx)
	now := process.now_ms()
	if p.cancellation_at == 0 && os.exists(p.stall) {
		p.cancellation_at = now + 200
	}
	return p.cancellation_at != 0 && now >= p.cancellation_at
}

record_event :: proc(ctx: rawptr, event: agent.Event) -> bool {
	p := (^Probe)(ctx)
	p.saw_secret ||= strings.contains(event.text, PROMPT) || (p.secret != "" && strings.contains(event.text, p.secret))
	return true
}

Run :: struct {
	out: agent.Outcome,
	work: string,
	before, after: agent.Image_Answer,
	peak: i64,
	ms, cancel_ms: u64,
	secret: bool,
}

Fixture_Options :: struct {
	seen: ^agent.Image_Answer, // lifetime: consumer test owns the slot through execute
	handoff: ^acp.Handoff, // lifetime: consumer test owns the slot through execute
	path_image: bool,
	frame_cap: u64,
}

execute :: proc(name: Driver_Name, mode: string, input: agent.Turn_Input, settings: Fixture_Options = {}) -> Run {
	case_number += 1
	base := fmt.tprintf("%s/case-%d", run_dir, case_number)
	work := path(base, "/w")
	scratch := path(base, "/scratch")
	home := path(base, "/home")
	tmp := path(base, "/tmp")
	for dir in ([5]string{base, work, scratch, home, tmp}) { make_dir(dir) }
	write_string(path(work, "/mode"), mode)
	exe := path(bin_dir, "/", fmt.tprintf("%v", name))
	t := input
	local_image: [1]agent.Image_Input
	if settings.path_image {
		local_image[0] = {mime_type = "image/png", local_path = path(work, "/picture.png")}
		t.images = local_image[:]
	}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	a := mem.tracking_allocator(&tracker)

	// Timing cases exercise a short grace. Healthy peers get time to exit under load.
	grace_ms := u64(150) if mode == "stall" || mode == "cancel_after" || mode == "linger" else u64(5_000)
	// lifetime: execute owns all options, environment entries and callback
	// state until run_turn has closed the peer.
	cl := claude.Options{timeout_ms = 20_000, grace_ms = grace_ms, reap_ms = 1500, max_frame_bytes = settings.frame_cap}
	co := codex.Options{trusted_profile = true, turn_ms = 20_000, grace_ms = grace_ms, reap_ms = 1500, settle_ms = 150, max_frame_bytes = settings.frame_cap}
	cu := cursor.Options{executable = exe, working_dir = work, home = home, tmp_dir = tmp, timeout_ms = 20_000}
	ac := acp.Options{allocator = a, scratch_root = scratch, turn_ms = 20_000, grace_ms = grace_ms, reap_ms = 1500, image_seen = settings.seen, handoff = settings.handoff}
	pi := pi_rpc.Options{executable = exe, working_dir = work, scratch_root = scratch, turn_ms = 20_000, grace_ms = grace_ms, reap_ms = 1500}
	env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", scratch}}
	config: agent.Session_Config
	driver: agent.Driver
	switch name {
	case .claude:
		driver = claude.driver(&cl)
		config = agent.default_config(.ClaudeCode)
		config.accept_unproven_limits = true
		config.env = env[:1]
	case .codex:
		driver = codex.driver(&co)
		config = agent.default_config(.Codex)
		env = {{"HOME", path(work, "/home")}, {"CODEX_HOME", path(work, "/codex-home")}}
		make_dir(env[0].value)
		make_dir(env[1].value)
		config.env = env[:]
	case .cursor:
		driver = cursor.driver(&cu)
		config = agent.default_config(.Cursor)
		config.accept_unproven_limits = true
	case .acp:
		if mode == "v2_images" { ac.wire_version = 2 }
		driver = acp.driver(&ac)
		config = agent.default_config(.CursorAcp)
		config.accept_unproven_limits = true
	case .pi:
		driver = pi_rpc.driver(&pi)
		config = agent.default_config(.PiRpc)
		config.accept_unproven_limits = true
	}
	config.working_dir = work
	if name != .pi { config.executable = exe }
	config.retry = {max_attempts = 1 if name == .pi else 3}
	probe := Probe{stall = path(work, "/stalled")}
	for img in t.images {
		if len(img.data_base64) >= 16 {
			probe.secret = img.data_base64[:16]
			break
		}
	}
	cancel: agent.Cancel
	if mode == "stall" || mode == "cancel_after" { cancel = {ctx = &probe, requested = cancel_on_stall} }

	r := Run{work = work, before = agent.image_support(driver, config).answer}
	start := process.now_ms()
	out := agent.run_turn(driver, config, t, {ctx = &probe, emit = record_event}, cancel, a)
	end := process.now_ms()
	r.peak, r.ms = tracker.peak_memory_allocated, end - start
	if probe.cancellation_at != 0 { r.cancel_ms = end - min(end, probe.cancellation_at) }
	r.after = agent.image_support(driver, config).answer
	for message in ([2]string{out.err.message, out.close_error.message}) {
		probe.saw_secret ||= strings.contains(message, PROMPT) || (probe.secret != "" && strings.contains(message, probe.secret))
	}
	r.secret = probe.saw_secret
	// Clone only the outcome fields the consumer inspects before releasing the tracked allocations.
	r.out = out
	r.out.err.message = path(out.err.message)
	r.out.close_error.message = path(out.close_error.message)
	r.out.result = {}
	agent.free_outcome(&out, a)
	return r
}

label :: proc(name: Driver_Name, check: string) -> string { return fmt.tprintf("%v %s", name, check) }

ok :: proc(r: Run) -> bool {
	if r.out.err.kind != .None || r.out.close_error.kind != .None {
		fmt.eprintfln("  turn %v, %s; close %v, %s", r.out.err.kind, r.out.err.message, r.out.close_error.kind, r.out.close_error.message)
		return false
	}
	return true
}

launches :: proc(r: Run) -> string { return slurp(path(r.work, "/launch")) }

prompt_bytes :: proc(r: Run) -> string { return slurp(path(r.work, "/prompt")) }

expected :: proc(name: Driver_Name, text: string, images: []agent.Image_Input = nil) -> string {
	parts: [64]string
	n := 0
	prefix, ending: string
	switch name {
	case .claude:
		prefix, ending = `{"type":"user","message":{"role":"user","content":[`, "]}}\n"
	case .acp:
		prefix, ending = `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s","prompt":[`, "]}}\n"
	case .pi:
		prefix, ending = path(`{"type":"prompt","id":"noko-2","message":"`, text, `"`), "}\n"
	case .codex:
		prefix, ending = `{"id":3,"method":"turn/start","params":{"threadId":"thr-1","input":[`, "]}}\n"
	case .cursor:
		return text
	}
	parts[n] = prefix
	n += 1
	show_text := name == .codex || (name != .pi && (text != "" || len(images) == 0))
	if show_text {
		parts[n] = path(`{"type":"text","text":"`, text, `"}`)
		n += 1
	}
	if name == .pi && len(images) != 0 {
		parts[n] = `,"images":[`
		n += 1
		ending = "]}\n"
	}
	for img, i in images {
		if i > 0 || show_text { parts[n] = ","; n += 1 }
		switch name {
		case .claude:
			parts[n] = path(`{"type":"image","source":{"type":"base64","media_type":"`, img.mime_type, `","data":"`)
			parts[n+1], parts[n+2] = img.data_base64, `"}}`
		case .acp:
			parts[n] = path(`{"type":"image","mimeType":"`, img.mime_type, `","data":"`)
			parts[n+1], parts[n+2] = img.data_base64, `"}`
		case .pi:
			parts[n] = `{"type":"image","data":"`
			parts[n+1], parts[n+2] = img.data_base64, path(`","mimeType":"`, img.mime_type, `"}`)
		case .codex:
			parts[n] = path(`{"type":"image","url":"data:`, img.mime_type, `;base64,`)
			parts[n+1], parts[n+2] = img.data_base64, `"}`
		case .cursor:
		}
		n += 3
	}
	parts[n] = ending
	return path(..parts[:n+1])
}

small_checks :: proc() {
	slot: agent.Image_Answer
	denied := execute(.acp, "no_images", {prompt = "hi", images = SMALL[:]}, {seen = &slot})
	expect(denied.out.err.kind == .UnsupportedCapability && !denied.out.err.unknown_outcome &&
		denied.out.attempts == 1 && denied.after == .No && launches(denied) == "1\n" &&
		slurp(path(denied.work, "/control")) == "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}\n" &&
		!os.exists(path(denied.work, "/prompt")), "acp capability")
	known := execute(.acp, "normal", {prompt = "hi", images = SMALL[:]}, {seen = &slot})
	expect(known.out.err.kind == .UnsupportedCapability && known.out.attempts == 0 && launches(known) == "", "acp capability")

	fresh := execute(.acp, "normal", {prompt = "hi", images = SMALL[:]})
	expect(fresh.before == .Unknown && ok(fresh), "acp unknown")
	slot = .Unknown
	good := execute(.acp, "v2_images", {prompt = "hi", images = SMALL[:]}, {seen = &slot})
	expect(good.before == .Unknown && good.after == .Yes && ok(good), "acp unknown")

	cursor_refusal := execute(.cursor, "normal", {prompt = "hi", images = SMALL[:]})
	expect(cursor_refusal.out.err.kind == .UnsupportedCapability && cursor_refusal.out.attempts == 0 &&
		cursor_refusal.out.err.message == "the Cursor CLI has no documented way to attach an image" && launches(cursor_refusal) == "", "cursor message")
	cursor_text := execute(.cursor, "normal", {prompt = "hi"})
	expect(ok(cursor_text) && slurp(path(cursor_text.work, "/argv-prompt")) == "hi", "cursor text only")

	overlong, alloc_err := make([]u8, ENCODED_5_MB + 4_000_000, context.temp_allocator)
	assert(alloc_err == nil)
	for &b in overlong { b = 'A' }
	too_many: [21]agent.Image_Input
	for &img in too_many { img = SMALL[0] }
	for name in CLI_IMAGES {
		for text, index in ([3]string{"hi", "", "hi"}) {
			images := SMALL[:] if index != 2 else nil
			r := execute(name, "normal", {prompt = text, images = images})
			checks := [3]string{"bytes", "image only", "text only"}
			expect(ok(r) && prompt_bytes(r) == expected(name, text, images), label(name, checks[index]))
		}
		bad := [4]agent.Image_Input{
			{mime_type = "text/png", data_base64 = "QUJD"},
			{mime_type = "image/png", data_base64 = "QUI"},
			{mime_type = "image/png", data_base64 = string(overlong)},
			{mime_type = "image/png", local_path = "/outside/picture.png"},
		}
		for i in 0..<len(bad) {
			settings: Fixture_Options
			if name == .codex && i == 2 { settings.frame_cap = 1_048_576 }
			r := execute(name, "normal", {prompt = "hi", images = bad[i:i+1]}, settings)
			expect(r.out.err.kind == .InvalidParams && !r.out.err.unknown_outcome && r.out.attempts == 0 && launches(r) == "", label(name, "refused"))
		}
		r := execute(name, "normal", {prompt = "hi", images = too_many[:]})
		expect(r.out.err.kind == .InvalidParams && r.out.attempts == 0 && launches(r) == "", label(name, "refused"))
	}
	local := execute(.codex, "normal", {prompt = "hi"}, {path_image = true})
	expect(ok(local) && prompt_bytes(local) == path(`{"id":3,"method":"turn/start","params":{"threadId":"thr-1","input":[{"type":"text","text":"hi"},{"type":"localImage","path":"`, local.work, "/picture.png\"}]}}\n"), "codex local path")
	frame_over := execute(.codex, "normal", {prompt = "hi", images = SMALL[:1]}, {frame_cap = 120})
	expect(frame_over.out.err.kind == .InvalidParams && launches(frame_over) == "", "codex framing refused")

	handoff := acp.Handoff{text = "context before prompt"}
	with_handoff := execute(.acp, "normal", {prompt = "hi", images = SMALL[:1]}, {handoff = &handoff})
	expect(ok(with_handoff) && strings.contains(prompt_bytes(with_handoff), `"text":"hi"},{"type":"text","text":"context before prompt"},{"type":"image"`), "acp handoff")

	linger := execute(.claude, "linger", {prompt = "hi", images = SMALL[:1]})
	linger_pid, linger_pid_ok := strconv.parse_int(slurp(path(linger.work, "/pid")))
	expect(linger.out.err.kind == .Process && linger.out.err.message == "child did not exit after result" &&
		linger.out.attempts == 1 && launches(linger) == "1\n" &&
		linger_pid_ok && linger_pid > 0 && kill(c.int(linger_pid), 0) != 0, "claude linger")

	image := [1]agent.Image_Input{{mime_type = "image/png", data_base64 = string(overlong[:2_000_000])}}
	for name in CLI_IMAGES {
		if name != .claude {
			r := execute(name, "echo", {prompt = PROMPT, images = image[:]})
			expect(ok(r), label(name, "echo"))
			expect(!r.secret, label(name, "secret"))
		}
		r := execute(name, "close_stdin", {prompt = PROMPT, images = image[:]})
		if !r.out.err.unknown_outcome {
			fmt.eprintfln("  partial write returned %v with a known outcome", r.out.err.kind)
		}
		expect(r.out.err.kind != .None && r.out.err.unknown_outcome && !r.out.err.retryable &&
			r.out.attempts == 1 && launches(r) == "1\n", label(name, "replay"))
		expect(!r.secret, label(name, "secret"))
		stalled := execute(name, "stall", {prompt = PROMPT, images = image[:]})
		pid, parsed := strconv.parse_int(slurp(path(stalled.work, "/pid")))
		expect(parsed && pid > 0 && kill(c.int(pid), 0) != 0 &&
			stalled.out.err.kind == .Cancelled && stalled.out.err.unknown_outcome &&
			stalled.cancel_ms > 0 && stalled.cancel_ms <= 3_650, label(name, "cancel"))
		expect(!stalled.secret, label(name, "secret"))
	}
}

sha256 :: proc(s: string) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)s)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return digest
}

large_checks :: proc() {
	data, err := make([]u8, ENCODED_5_MB, context.allocator)
	assert(err == nil)
	defer delete(data)
	for &b in data { b = 'A' }
	data[len(data)-1] = '=' // 5,000,000 decoded bytes
	images: [8]agent.Image_Input
	for &img, i in images { img = {mime_type = SMALL[i % len(SMALL)].mime_type, data_base64 = string(data)} }

	for name in CLI_IMAGES {
		count := 4 if name == .codex else len(images)
		r := execute(name, "normal", {prompt = "hi", images = images[:count]})
		actual := prompt_bytes(r)
		want := expected(name, "hi", images[:count])
		fmt.printfln("%v: images=%d encoded=%d frame=%d peak=%d time_ms=%d", name, count, count*len(data), len(actual), r.peak, r.ms)
		expect(ok(r) && len(actual) == len(want) && sha256(actual) == sha256(want) &&
			r.peak <= i64(count*len(data) + LARGE_ALLOWANCE), label(name, "large"))
		if name == .codex {
			too_many := execute(name, "normal", {prompt = "hi", images = images[:]})
			expect(too_many.out.err.kind == .InvalidParams && too_many.out.attempts == 0 && launches(too_many) == "", "codex large")
		}
		if name == .acp {
			permission := execute(name, "permission", {prompt = "hi", images = images[:count]})
			prompt := prompt_bytes(permission)
			pid, parsed := strconv.parse_int(slurp(path(permission.work, "/pid")))
			expect(permission.out.err.kind == .UnsupportedCapability && permission.out.err.code == 0 &&
				permission.out.err.unknown_outcome && permission.out.attempts == 1 &&
				permission.out.result.result_text == "", "acp permission stop")
			expect(len(prompt) == len(want) && sha256(prompt) == sha256(want), "acp permission prompt")
			expect(slurp(path(permission.work, "/permission_reply")) == "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", "acp permission reply")
			expect(parsed && pid > 0 && kill(c.int(pid), 0) != 0, "acp permission process gone")
			with_cancel := execute(name, "cancel_after", {prompt = "hi", images = images[:2]})
			cancel := slurp(path(with_cancel.work, "/cancel_request"))
			expect(with_cancel.out.err.kind == .Cancelled && with_cancel.out.err.unknown_outcome &&
				cancel == "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\"}}\n", "acp cancel after prompt")
		}
		free_all(context.temp_allocator)
	}
	http_large(images[:])
}

main :: proc() {
	assert(len(os.args) == 4)
	bin_dir, run_dir = os.args[1], os.args[2]
	mode := os.args[3]
	assert(mode == "all" || mode == "small" || mode == "large")
	if mode != "large" { small_checks(); http_small() }
	free_all(context.temp_allocator)
	if mode != "small" { large_checks() }
}
