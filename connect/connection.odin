package connect

import "core:mem"

import "../agent"
import "../process"

// One owner, one synchronous call at a time. Do not copy or move after
// prepare. Filled configuration borrows its strings and env until mutation
// or destroy. Callbacks may signal cancellation but must not reenter.
Connection :: struct {
	state: State,
	program: Program,
	prepared: Prepared,
	allocator: mem.Allocator,
}

Program :: struct {
	vendor: agent.Vendor,
	path: string,
	id: process.File_Id,
}

Prepared :: struct {
	ready: bool,
	work, home, tmp, codex_home: string,
	env: [4]agent.Env_Entry,
	env_count: int,
	// Owned paths used to recheck the layout. work can borrow built_work.
	root, built_work: string,
}

init :: proc(c: ^Connection, a: mem.Allocator) {
	c^ = {allocator = a}
}

destroy :: proc(c: ^Connection) {
	if c.state.command != .None do return
	agent.free_string(c.program.path, c.allocator)
	free_prepared(&c.prepared, c.allocator)
	c^ = {}
}

@(private)
Path_Buffer :: [process.PATH_MAX_BYTES]u8

// lifetime: borrows buffer from the caller. Used only with checked lengths.
@(private)
as_cstr :: proc(path: string, buffer: ^Path_Buffer) -> cstring {
	if len(path) == 0 || len(path) >= len(buffer) || !process.valid_text(path) do return nil
	copy(buffer[:], path)
	buffer[len(path)] = 0
	return cstring(raw_data(buffer[:]))
}

// lifetime: borrows buffer from the caller.
@(private)
join_path :: proc(parent, part: string, buffer: ^Path_Buffer) -> string {
	if len(parent) >= len(buffer) - 1 || len(part) >= len(buffer) - len(parent) - 1 do return ""
	n := copy(buffer[:], parent)
	buffer[n] = '/'
	n += 1
	n += copy(buffer[n:], part)
	buffer[n] = 0
	return string(buffer[:n])
}

@(private)
check_identity :: proc(c: ^Connection) -> bool {
	if c.state.phase == .Replaced do return false
	buffer: Path_Buffer
	path := as_cstr(c.program.path, &buffer)
	id, ok := process.file_id(path)
	if !ok || id != c.program.id || !process.is_regular_executable(path) {
		_ = step(&c.state, .replace)
		return false
	}
	return true
}

note_login_refused :: proc(c: ^Connection) -> bool {
	if c.state.command != .None || c.state.phase != .Connected || !check_identity(c) do return false
	return step(&c.state, .refuse)
}
