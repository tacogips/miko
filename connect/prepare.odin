package connect

import "core:mem"

import "../agent"
import "../process"

Prepare_Input :: struct {folder, work_dir, person_home: string}
Prepare_Reason :: enum u8 {
	None, Busy, Not_Found_Yet, Bad_Path, Persons_Own_Home, Work_Folder_Conflict,
	Not_Private, Create_Failed, Out_Of_Memory, Replaced,
}

prepare :: proc(c: ^Connection, input: Prepare_Input) -> Prepare_Reason {
	if c.state.command != .None || c.state.verify do return .Busy
	if c.state.phase == .Absent do return .Not_Found_Yet
	if !check_identity(c) do return .Replaced
	folder_buf, person_buf, work_buf: Path_Buffer
	folder, folder_ok := existing_dir(input.folder, &folder_buf)
	person, person_ok := existing_dir(input.person_home, &person_buf)
	if !folder_ok || !person_ok do return .Bad_Path
	if !isolated(folder, person) do return .Persons_Own_Home

	vendor := c.program.vendor
	work: string
	if input.work_dir != "" {
		work_path, ok := existing_dir(input.work_dir, &work_buf)
		if !ok do return .Bad_Path
		if vendor == .Codex {
			if !process.under(folder, work_path) do return .Work_Folder_Conflict
		} else if process.under(work_path, folder) || process.under(folder, work_path) {
			return .Work_Folder_Conflict
		}
		work = work_path
	}

	root_buf, built_buf, home_buf, tmp_buf, codex_buf: Path_Buffer
	root := join_path(folder, agent.vendor_info(vendor).id, &root_buf)
	built := join_path(root, "work", &built_buf)
	base := built if vendor == .Codex else root
	home := "" if vendor == .PiRpc else join_path(base, "home", &home_buf)
	tmp := join_path(base, "tmp", &tmp_buf)
	codex_home := join_path(base, "codex-home", &codex_buf) if vendor == .Codex else ""
	if root == "" || built == "" || tmp == "" || (vendor != .PiRpc && home == "") ||
	   (vendor == .Codex && codex_home == "") {
		return .Bad_Path
	}
	if work == built do work = ""

	a := c.allocator
	p: Prepared
	published := false
	defer if !published do free_prepared(&p, a)
	source := [?]string{root, built, home, tmp, codex_home, work}
	// lifetime: these pointers refer only to the local Prepared being built.
	target := [?]^string{&p.root, &p.built_work, &p.home, &p.tmp, &p.codex_home, &p.work}
	for path, i in source {
		owned, ok := agent.dup_string(path, a)
		if !ok do return .Out_Of_Memory
		target[i]^ = owned
	}
	for path in source[:5] {
		if path == "" do continue
		buf: Path_Buffer
		switch process.private_dir(as_cstr(path, &buf)) {
		case .None:
		case .Create_Failed: return .Create_Failed
		case .Not_Private: return .Not_Private
		}
	}
	if p.work == "" do p.work = p.built_work
	if !prepared_dirs_valid(&p) do return .Not_Private
	#partial switch vendor {
	case .Codex:
		p.env = {{"HOME", p.home}, {"CODEX_HOME", p.codex_home}, {"TMPDIR", p.tmp}, {}}
		p.env_count = 3
	case .ClaudeCode:
		p.env = {{"PATH", SAFE_PATH}, {"HOME", p.home}, {"TMPDIR", p.tmp}, {}}
		p.env_count = 3
	case:
	}
	p.ready = true
	free_prepared(&c.prepared, a)
	c.prepared = p
	published = true
	_ = step(&c.state, .find_ok)
	return .None
}

// lifetime: result borrows out, owned by prepare.
@(private)
existing_dir :: proc(path: string, out: ^Path_Buffer) -> (string, bool) {
	if !process.abs_clean(path) do return "", false
	real, ok := process.real_path(path, out)
	if !ok || !process.abs_clean(real) || !process.is_searchable_dir(cstring(raw_data(out[:]))) do return "", false
	return real, true
}

@(private)
isolated :: proc(folder, person: string) -> bool {
	if process.under(person, folder) do return false
	names := [?]string{".codex", ".claude", ".gemini"}
	for name in names {
		path_buffer, real_buffer: Path_Buffer
		path := join_path(person, name, &path_buffer)
		if path == "" || process.under(folder, path) do return false
		real, exists := process.real_path(path, &real_buffer)
		if exists && process.under(folder, real) do return false
	}
	return true
}

@(private)
prepared_dirs_valid :: proc(p: ^Prepared) -> bool {
	paths := [?]string{p.root, p.built_work, p.home, p.tmp, p.codex_home, p.work}
	for path, i in paths {
		if path == "" do continue
		buf: Path_Buffer
		real, ok := existing_dir(path, &buf)
		if !ok || real != path do return false
		if i < 5 && process.private_dir(cstring(raw_data(buf[:])), false) != .None do return false
	}
	return true
}

@(private)
free_prepared :: proc(p: ^Prepared, a: mem.Allocator) {
	if p.work != p.built_work do agent.free_string(p.work, a)
	for path in ([?]string{p.root, p.built_work, p.home, p.tmp, p.codex_home}) {
		agent.free_string(path, a)
	}
	p^ = {}
}
