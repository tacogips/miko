package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

import "../../../acp"
import "../../../agent"
import "../../../claude"
import "../../../codex"
import "../../../connect"
import "../../../cursor"
import "../../../pi_rpc"
import "../../../process"

programs, root, person: string
label: string
sequence: int

expect :: proc(ok: bool, loc := #caller_location) {
	if ok do return
	fmt.eprintfln("FAIL %s", label)
	fmt.eprintfln("  at %v", loc)
	os.exit(1)
}

path :: proc(a, b: string) -> string {
	p, err := strings.concatenate({a, "/", b}, context.temp_allocator)
	expect(err == nil)
	return p
}

cs :: proc(path: string) -> cstring {
	out, ok := process.to_cstr(path, context.temp_allocator)
	expect(ok)
	return out
}

mkdir :: proc(p: string) {
	expect(process.make_dir(cs(p)))
}

link :: proc(from, to: string) {
	expect(posix.symlink(cs(from), cs(to)) == .OK)
}

write :: proc(p, content: string) {
	expect(os.write_entire_file(p, transmute([]u8)content) == nil)
}

read :: proc(p: string) -> string {
	bytes, err := os.read_entire_file(p, context.temp_allocator)
	return "" if err != nil else string(bytes)
}

fresh :: proc() -> string {
	sequence += 1
	p := path(root, fmt.tprintf("case-%d", sequence))
	mkdir(p)
	return p
}

setup :: proc(cn: ^connect.Connection, vendor: agent.Vendor, folder: string) {
	connect.init(cn, context.allocator)
	folders := []string{programs}
	expect(connect.find(cn, vendor, {folders = folders}) == .None)
	expect(connect.prepare(cn, {folder = folder, person_home = person}) == .None)
}

script :: proc(cn: ^connect.Connection, value: string) {
	write(path(cn.prepared.home, "scenario"), value)
}

find_shim :: proc() {
	tree := fresh()
	shims, installs := path(tree, "shims"), path(tree, "installs")
	mkdir(shims)
	mkdir(installs)
	first, second := path(installs, "tool-a"), path(installs, "tool-b")
	mkdir(first)
	mkdir(second)
	for p in ([?]string{first, second}) {
		mkdir(path(p, "v1"))
		mkdir(path(p, "v1/bin"))
		link("v1", path(p, "latest"))
	}
	link(path(programs, "codex"), path(first, "v1/bin/codex"))
	link(path(programs, "claude"), path(second, "v1/bin/codex"))
	mise := path(tree, "mise")
	shim := path(shims, "codex")
	write(mise, "#!/bin/sh\nexit 90\n")
	expect(posix.chmod(cs(mise), transmute(posix.mode_t)u16(0o700)) == .OK)
	link(mise, shim)
	cn: connect.Connection
	connect.init(&cn, context.allocator)
	defer connect.destroy(&cn)
	expect(connect.find(&cn, .Codex, {chosen = shim}) == .Shim_Ambiguous)
	expect(os.remove(path(second, "v1/bin/codex")) == nil)
	expect(connect.find(&cn, .Codex, {folders = {shims}}) == .None)
	expect(cn.program.path == path(programs, "codex"))
	expect(os.remove(path(first, "v1/bin/codex")) == nil)
	expect(connect.find(&cn, .Codex, {chosen = shim}) == .Shim_Unresolved)
	// A name-matched install takes priority even if other tools have a hit.
	direct := path(installs, "codex")
	mkdir(direct)
	mkdir(path(direct, "latest"))
	link(path(programs, "claude"), path(direct, "latest/codex"))
	link(path(programs, "codex"), path(first, "v1/bin/codex"))
	expect(connect.find(&cn, .Codex, {chosen = shim}) == .None)
	expect(cn.program.path == path(programs, "claude"))
}

find_order :: proc() {
	first, second := fresh(), fresh()
	mkdir(path(first, "codex"))
	node := path(second, "codex")
	write(node, "#!/usr/bin/env node\n")
	expect(posix.chmod(cs(node), transmute(posix.mode_t)u16(0o700)) == .OK)
	cn: connect.Connection
	connect.init(&cn, context.allocator)
	defer connect.destroy(&cn)
	expect(connect.find(&cn, .Codex, {folders = {first, second, programs}}) == .None)
	expect(cn.program.path == path(programs, "codex"))
	expect(connect.find(&cn, .Codex, {chosen = path(first, "codex")}) == .Not_Executable)
	expect(connect.find(&cn, .Codex, {chosen = node}) == .Needs_Interpreter)
	expect(connect.find(&cn, .Codex, {folders = {first, second}}) == .Not_Executable)
	expect(connect.find(&cn, .Codex, {chosen = "codex", folders = {programs}}) == .Bad_Path)
	expect(connect.find(&cn, .OpenAi, {folders = {programs}}) == .No_Local_Program)
}

prepare_private :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	for p in ([?]string{cn.prepared.work, cn.prepared.home, cn.prepared.codex_home, cn.prepared.tmp}) {
		st: posix.stat_t
		expect(posix.lstat(cs(p), &st) == .OK && transmute(u16)st.st_mode & 0o777 == 0o700)
	}
	expect(connect.prepare(&cn, {folder = person, person_home = person}) == .Persons_Own_Home)
	folder := fresh()
	confined := path(folder, "codex")
	mkdir(confined)
	mkdir(path(confined, "work"))
	home := path(confined, "work/home")
	link(person, home)
	expect(connect.prepare(&cn, {folder = folder, person_home = person}) == .Not_Private)
	st: posix.stat_t
	expect(posix.lstat(cs(home), &st) == .OK && transmute(u16)st.st_mode & 0o170000 == 0o120000)
	expect(os.remove(home) == nil)
	mkdir(home)
	expect(posix.chmod(cs(home), transmute(posix.mode_t)u16(0o755)) == .OK)
	expect(connect.prepare(&cn, {folder = folder, person_home = person}) == .Not_Private)
	expect(posix.lstat(cs(home), &st) == .OK && transmute(u16)st.st_mode & 0o777 == 0o755)
	expect(!os.exists(path(folder, "codex/work/tmp")))
}

codex_admits :: proc(cn: ^connect.Connection) {
	opts := codex.Options{trusted_profile = true, startup_ms = 3000, grace_ms = 20}
	cfg := agent.default_config(.Codex)
	expect(connect.fill_options(cn, &opts) == .None && connect.fill_session(cn, &cfg) == .None)
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	driver := codex.driver(&opts)
	h, err := driver.open(driver.ctx, cfg, {}, a)
	if err.kind != .None do fmt.eprintln("Fixture driver open:", err.kind, err.message)
	expect(err.kind == .None && h != nil)
	close := driver.close(h, a)
	expect(close.kind == .None)
}

prepare_real :: proc() {
	folder := fresh()
	alias := path(fresh(), "alias")
	link(folder, alias)
	cn: connect.Connection
	setup(&cn, .Codex, alias)
	defer connect.destroy(&cn)
	expect(cn.prepared.work == path(folder, "codex/work"))
	expect(cn.prepared.home == path(folder, "codex/work/home"))
	expect(cn.prepared.codex_home == path(folder, "codex/work/codex-home"))
	expect(cn.prepared.tmp == path(folder, "codex/work/tmp"))
	codex_admits(&cn)
}

prepare_work_dir :: proc() {
	work, beside := fresh(), fresh()
	folder := path(work, "connection")
	mkdir(folder)
	write(path(work, "sentinel"), "unchanged")
	cn: connect.Connection
	setup(&cn, .Codex, folder)
	defer connect.destroy(&cn)
	home, _ := agent.dup_string(cn.prepared.home, context.temp_allocator)
	codex_home, _ := agent.dup_string(cn.prepared.codex_home, context.temp_allocator)
	tmp, _ := agent.dup_string(cn.prepared.tmp, context.temp_allocator)
	expect(home != "" && codex_home != "" && tmp != "")
	alias := path(beside, "alias")
	link(work, alias)
	expect(connect.prepare(&cn, {folder, alias, person}) == .None)
	expect(cn.prepared.work == work && cn.prepared.home == home &&
	       cn.prepared.codex_home == codex_home && cn.prepared.tmp == tmp)
	entries, err := os.read_directory_by_path(work, 3, context.temp_allocator)
	expect(err == nil && len(entries) == 2 && read(path(work, "sentinel")) == "unchanged")
	expect(connect.prepare(&cn, {folder, beside, person}) == .Work_Folder_Conflict)
	codex_admits(&cn)
}

command_exact :: proc() {
	Case :: struct {vendor: agent.Vendor, commands, names: string, device, logout: bool}
	cases := [?]Case{
		{.Codex, "login status\nlogin --device-auth\nlogin status\nlogout\n", "HOME=\nTMPDIR=\nPATH=\nCODEX_HOME=\n", true, true},
		{.ClaudeCode, "auth status --json\nauth login\nauth status --json\nauth logout\n", "HOME=\nTMPDIR=\nPATH=\n", false, true},
		{.Antigravity, "login --status\nlogin\nlogin --status\n", "HOME=\nTMPDIR=\nPATH=\n", false, false},
	}
	for tc in cases {
		cn: connect.Connection
		setup(&cn, tc.vendor, fresh())
		defer connect.destroy(&cn)
		answer := connect.status(&cn)
		if answer.status != .Not_Connected do fmt.eprintln(tc.vendor, answer.status, answer.reason, answer.exit_code)
		expect(answer.status == .Not_Connected)
		expect(connect.login(&cn, {device = tc.device}).status == .Connected)
		result := connect.logout(&cn)
		expect(result.reason == (.None if tc.logout else .Unsupported))
		expect(read(path(cn.prepared.home, "argv")) == tc.commands)
		expect(read(path(cn.prepared.home, "env")) == tc.names)
		expect(read(path(cn.prepared.home, "path")) == "/usr/bin:/bin:/usr/sbin:/sbin")
		expect(read(path(cn.prepared.home, "tmp")) == cn.prepared.tmp)
		expect(read(path(cn.prepared.home, "codex-home")) == cn.prepared.codex_home)
		expect(os.exists(path(cn.prepared.home, "session")) != tc.logout)
	}
	cn: connect.Connection
	setup(&cn, .ClaudeCode, fresh())
	defer connect.destroy(&cn)
	expect(connect.login(&cn, {device = true}).reason == .Unsupported)
	expect(!os.exists(path(cn.prepared.work, "invocations")))
}

status_table :: proc() {
	for vendor in ([?]agent.Vendor{.Codex, .ClaudeCode, .Antigravity}) {
		cn: connect.Connection
		setup(&cn, vendor, fresh())
		defer connect.destroy(&cn)
		expect(connect.status(&cn).status == .Not_Connected)
		write(path(cn.prepared.home, "session"), "")
		expect(connect.status(&cn).status == .Connected)
		for scenario in ([?]string{"signal", "exit-two"}) {
			script(&cn, scenario)
			a := connect.status(&cn)
			expect(a.reason == .Not_Confirmed && a.status == .Unknown && a.message.len == 0)
		}
		if vendor == .Antigravity do continue
		for scenario in ([?]string{"garbage", "string"}) {
			script(&cn, scenario)
			expect(connect.status(&cn).reason == .Not_Confirmed)
		}
		if vendor == .ClaudeCode {
			script(&cn, "claude-exit-one")
			expect(connect.status(&cn).status == .Not_Connected)
			script(&cn, "claude-yes-exit-one")
			expect(connect.status(&cn).reason == .Not_Confirmed)
		} else {
			for scenario in ([?]string{"codex-wrong-code", "codex-wrong-line", "codex-yes-exit-one"}) {
				script(&cn, scenario)
				expect(connect.status(&cn).reason == .Not_Confirmed)
			}
		}
	}
}

login_confirm :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	script(&cn, "unconfirmed")
	answer := connect.login(&cn)
	expect(answer.status == .Not_Connected && answer.reason == .Not_Confirmed && cn.state.phase == .Found)
	script(&cn, "")
	answer = connect.login(&cn)
	expect(answer.status == .Connected && answer.reason == .None && cn.state.phase == .Connected)
}

Probe :: struct {cancelled, cancel_on_link, wrong: bool, links, codes: int}
notice :: proc(ctx: rawptr, seen: connect.Notice) {
	// lifetime: the probe is owned by the synchronous caller; text is borrowed.
	probe := (^Probe)(ctx)
	switch seen.kind {
	case .Link:
		probe.links += 1
		probe.wrong = probe.wrong || seen.text != "https://example.test/login?fixture=1"
		probe.cancelled = probe.cancelled || probe.cancel_on_link
	case .Code:
		probe.codes += 1
		probe.wrong = probe.wrong || seen.text != "ABCD-EFGH"
	}
}
cancelled :: proc(ctx: rawptr) -> bool {
	// lifetime: the probe is owned by the synchronous caller.
	return (^Probe)(ctx).cancelled
}

joined :: proc(cn: ^connect.Connection, before: int) {
	pid, ok := strconv.parse_int(read(path(cn.prepared.home, "pid")))
	expect(ok && pid > 1 && process.probe_open_descriptors() == before)
	expect(!process.probe_pid_alive(c.int(pid)) && !process.probe_group_alive(c.int(pid)))
}

login_cancel :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	script(&cn, "cancel")
	probe := Probe{cancel_on_link = true}
	before := process.probe_open_descriptors()
	// lifetime: the probe lives until the synchronous login returns.
	a := connect.login(&cn, {cancel = {&probe, cancelled}, notice = notice, notice_ctx = &probe})
	expect(a.reason == .Cancelled && a.status == .Unknown && cn.state.phase == .Cancelled && probe.links == 1)
	joined(&cn, before)
}

login_timeout :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	before := process.probe_open_descriptors()
	script(&cn, "timeout")
	a := connect.login(&cn, {timeout_ms = 500})
	expect(a.reason == .Timed_Out && a.exit_code == -9 && cn.state.phase == .Found)
	joined(&cn, before)
	script(&cn, "flood")
	a = connect.login(&cn)
	expect(a.reason == .Too_Much_Output && a.message.len == 0)
	joined(&cn, before)
}

login_link :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	probe: Probe
	// lifetime: the probe lives until the synchronous login returns.
	a := connect.login(&cn, {device = true, notice = notice, notice_ctx = &probe})
	expect(a.status == .Connected && probe.links == 1 && probe.codes == 1 && !probe.wrong)
}

message_filter :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	script(&cn, "failure")
	answer := connect.login(&cn)
	expect(answer.reason == .Program_Failed && answer.message.len <= 400)
	expect(string(answer.message.data[:answer.message.len]) == "Denied [address] [removed] [removed] [link] [removed]")
}

replaced :: proc() {
	folder := fresh()
	program := path(fresh(), "codex")
	write(program, "#!/bin/sh\nexit 0\n")
	expect(posix.chmod(cs(program), transmute(posix.mode_t)u16(0o700)) == .OK)
	cn: connect.Connection
	connect.init(&cn, context.allocator)
	defer connect.destroy(&cn)
	expect(connect.find(&cn, .Codex, {chosen = program}) == .None)
	expect(connect.prepare(&cn, {folder, "", person}) == .None)
	work := cn.prepared.work
	write(program, "#!/bin/sh\nprintf 'started' > invocation\n")
	expect(connect.status(&cn).reason == .Replaced && cn.state.phase == .Replaced)
	expect(!os.exists(path(work, "invocation")))
	expect(connect.find(&cn, .Codex, {chosen = program}) == .None)
	expect(cn.prepared.ready && cn.prepared.work == work)
}

expired_stays :: proc() {
	cn: connect.Connection
	setup(&cn, .Codex, fresh())
	defer connect.destroy(&cn)
	expect(connect.login(&cn).status == .Connected)
	expect(connect.note_login_refused(&cn))
	expect(connect.status(&cn).status == .Expired)
	script(&cn, "failure")
	expect(connect.logout(&cn).reason == .Program_Failed && cn.state.phase == .Expired)
	script(&cn, "")
	expect(connect.login(&cn).status == .Connected)
	expect(connect.prepare(&cn, {fresh(), "", person}) == .None && cn.state.phase == .Found)
}

fill_drivers :: proc() {
	cn: connect.Connection
	setup(&cn, .ClaudeCode, fresh())
	defer connect.destroy(&cn)
	cfg := agent.default_config(.ClaudeCode)
	cfg.accept_unproven_limits = true
	co: claude.Options
	expect(connect.fill_options(&cn, &co) == .None && connect.fill_session(&cn, &cfg) == .None)
	expect(cfg.executable == path(programs, "claude") && cfg.working_dir == cn.prepared.work && len(cfg.env) == 3)
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	driver := claude.driver(&co)
	h, err := driver.open(driver.ctx, cfg, {}, a)
	if err.kind != .None do fmt.eprintln("Fixture driver open:", err.kind, err.message)
	expect(err.kind == .None && h != nil)
	expect(driver.close(h, a).kind == .None)

	folder := fresh()
	for vendor in ([?]agent.Vendor{.Antigravity, .Cursor, .PiRpc}) {
		exe := path(programs, agent.vendor_info(vendor).default_executable)
		expect(connect.find(&cn, vendor, {chosen = exe}) == .None)
		expect(!cn.prepared.ready)
		expect(connect.prepare(&cn, {folder, "", person}) == .None)
		cfg = agent.default_config(vendor)
		cfg.accept_unproven_limits = true
		expect(connect.fill_session(&cn, &cfg) == .None && len(cfg.env) == 0)
		#partial switch vendor {
		case .Antigravity:
			opts: acp.Options
			expect(connect.fill_options(&cn, &opts) == .Needs_Kept_Conversation)
			opts.conversation.mode = .Create
			expect(connect.fill_options(&cn, &opts) == .None)
			expect(opts.conversation_home == path(folder, "antigravity/home") && opts.scratch_root == path(folder, "antigravity/tmp"))
		case .Cursor:
			opts: cursor.Options
			expect(connect.fill_options(&cn, &opts) == .None)
			expect(opts.executable == exe && opts.working_dir == path(folder, "cursor/work") &&
			       opts.home == path(folder, "cursor/home") && opts.tmp_dir == path(folder, "cursor/tmp"))
		case .PiRpc:
			opts: pi_rpc.Options
			expect(connect.fill_options(&cn, &opts) == .None && cfg.executable == "")
			expect(opts.executable == exe && opts.working_dir == path(folder, "pi-rpc/work") &&
			       opts.scratch_root == path(folder, "pi-rpc/tmp") && cn.prepared.home == "")
			cfg.retry = {max_attempts = 1}

			expect(pi_rpc.validate_config(&opts, cfg).kind == .None)
		}
	}
	bad: struct {executable: int}
	expect(connect.fill_options(&cn, &bad) == .Wrong_Options)
}

Fail_Alloc :: struct {backing: mem.Allocator, remain: int}
fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	// lifetime: the loop owns the failure state until the connection is destroyed.
	state := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if state.remain == 0 do return nil, .Out_Of_Memory
		if state.remain > 0 do state.remain -= 1
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

allocation :: proc() {
	folder := fresh()
	for kind in 0 ..< 4 {
		for fail_at := 0; ; fail_at += 1 {
			expect(fail_at < 64)
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			fault := Fail_Alloc{mem.tracking_allocator(&track), -1}
			a := mem.Allocator{fail_alloc, &fault}
			cn: connect.Connection
			connect.init(&cn, a)
			exe := path(programs, "claude")
			if kind >= 2 do expect(connect.find(&cn, .ClaudeCode, {chosen = exe}) == .None)
			if kind == 3 {
				expect(connect.prepare(&cn, {folder, "", person}) == .None)
				write(path(cn.prepared.home, "session"), "")
			}
			old := cn.state
			fault.remain = fail_at
			ok := false
			switch kind {
			case 0:
				folders, made := connect.default_folders(.MacOS, person, a)
				ok = made
				expect(made || folders == nil)
				connect.free_folders(folders, a)
			case 1:
				reason := connect.find(&cn, .ClaudeCode, {chosen = exe})
				ok = reason == .None
				expect(ok || reason == .Out_Of_Memory && cn.state == old)
			case 2:
				reason := connect.prepare(&cn, {folder, "", person})
				ok = reason == .None
				expect(ok || reason == .Out_Of_Memory && cn.state == old && !cn.prepared.ready)
			case 3:
				answer := connect.status(&cn)
				ok = answer.status == .Connected && answer.reason == .None
				expect(ok || answer.reason == .Out_Of_Memory && cn.state.open_runs == 0)
			}
			connect.destroy(&cn)
			expect(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0)
			if ok do break
		}
	}
}

Check :: struct {name: string, run: proc()}
checks := [?]Check{
	{"find shim", find_shim}, {"find order", find_order}, {"prepare private", prepare_private},
	{"prepare real", prepare_real}, {"prepare work_dir", prepare_work_dir}, {"command exact", command_exact},
	{"status table", status_table}, {"login confirm", login_confirm}, {"login cancel", login_cancel},
	{"login timeout", login_timeout}, {"login link", login_link}, {"message filter", message_filter},
	{"replaced", replaced}, {"expired stays", expired_stays}, {"fill drivers", fill_drivers}, {"allocation", allocation},
}

main :: proc() {
	label = "arguments"
	expect(len(os.args) == 3 || len(os.args) == 4)
	programs, root = os.args[1], os.args[2]
	person = path(root, "person")
	mkdir(person)
	executed := 0
	for check in checks {
		if len(os.args) == 4 && check.name != os.args[3] do continue
		label = check.name
		check.run()
		executed += 1
		fmt.println("PASS", label)
	}
	expect(executed > 0)
	fmt.println("Connection acceptance cases passed:", executed)
}
