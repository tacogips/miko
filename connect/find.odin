package connect

import "core:mem"
import "core:os"
import "core:strings"

import "../agent"
import "../process"

Os :: enum u8 {MacOS, Linux}
Find_Input :: struct {folders: []string, chosen: string}
Find_Reason :: enum u8 {
	None, Busy, No_Local_Program, Bad_Path, Not_Found, Not_Executable,
	Shim_Unresolved, Shim_Ambiguous, Needs_Interpreter, Out_Of_Memory,
}

// The caller releases the slice and its paths with free_folders.
default_folders :: proc(os: Os, home: string, a: mem.Allocator) -> ([]string, bool) {
	if !process.abs_clean(home) || len(home) >= process.PATH_MAX_BYTES do return nil, false
	mac := [?]string{"", "/opt/homebrew/bin", "/usr/local/bin", ""}
	linux := [?]string{"", "/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin", "/usr/bin", ""}
	defaults := mac[:] if os == .MacOS else linux[:]
	folders, err := make([]string, len(defaults), a)
	if err != nil do return nil, false
	for dir, i in defaults {
		buffer: Path_Buffer
		path := dir
		if i == 0 do path = join_path(home, ".local/bin", &buffer)
		if i == len(defaults) - 1 do path = join_path(home, ".local/share/mise/shims", &buffer)
		owned, ok := agent.dup_string(path, a)
		if !ok || path == "" {
			free_folders(folders, a)
			return nil, false
		}
		folders[i] = owned
	}
	return folders, true
}

free_folders :: proc(folders: []string, a: mem.Allocator) {
	for folder in folders do agent.free_string(folder, a)
	if folders != nil do delete(folders, a)
}

find :: proc(c: ^Connection, v: agent.Vendor, input: Find_Input) -> Find_Reason {
	if c.state.command != .None || c.state.verify do return .Busy
	if c.allocator.procedure == nil do return .Out_Of_Memory
	if support(v).find != .Yes {
		publish_program(c, {vendor = v}, .find_none)
		return .No_Local_Program
	}
	name := agent.vendor_info(v).default_executable
	resolved: Path_Buffer
	path: string
	fault := Find_Reason.Not_Found
	if input.chosen != "" {
		path, fault = candidate(input.chosen, name, &resolved, c.allocator)
	} else {
		for folder in input.folders {
			candidate_buffer: Path_Buffer
			entry := join_path(folder, name, &candidate_buffer)
			probe := Find_Reason.Bad_Path
			if process.abs_clean(folder) && len(folder) < process.PATH_MAX_BYTES {
				path, probe = candidate(entry, name, &resolved, c.allocator)
			}
			if probe == .None || probe == .Out_Of_Memory {
				fault = probe
				break
			}
			if fault == .Not_Found do fault = probe
		}
	}
	if fault == .Out_Of_Memory do return fault
	if fault != .None {
		publish_program(c, {vendor = v}, .find_none)
		return fault
	}
	buffer: Path_Buffer
	id, exists := process.file_id(as_cstr(path, &buffer))
	if !exists {
		publish_program(c, {vendor = v}, .find_none)
		return .Not_Found
	}
	owned, ok := agent.dup_string(path, c.allocator)
	if !ok do return .Out_Of_Memory
	publish_program(c, {v, owned, id}, .find_ok)
	return .None
}

@(private)
publish_program :: proc(c: ^Connection, program: Program, op: Operation) {
	if c.program.vendor != program.vendor do free_prepared(&c.prepared, c.allocator)
	agent.free_string(c.program.path, c.allocator)
	c.program = program
	_ = step(&c.state, op)
}

// lifetime: resolved path borrows out, owned by find.
@(private)
candidate :: proc(path, name: string, out: ^Path_Buffer, a: mem.Allocator) -> (string, Find_Reason) {
	if !process.abs_clean(path) || len(path) >= process.PATH_MAX_BYTES do return "", .Bad_Path
	real, exists := process.real_path(path, out)
	if !exists do return "", .Not_Found
	if strings.has_suffix(real, "/mise") && name != "mise" {
		installed, fault := resolve_shim(path, name, out, a)
		if fault != .None do return "", fault
		return installed, interpreter_fault(installed)
	}
	buffer: Path_Buffer
	if !process.is_regular_executable(as_cstr(real, &buffer)) do return "", .Not_Executable
	return real, interpreter_fault(real)
}

// lifetime: resolved path borrows out, owned by find.
@(private)
resolve_shim :: proc(shim, name: string, out: ^Path_Buffer, a: mem.Allocator) -> (string, Find_Reason) {
	folder := shim[:strings.last_index(shim, "/")]
	path_buffer, installs_buffer: Path_Buffer
	installs_path := join_path(folder, "../installs", &path_buffer)
	installs, exists := process.real_path(installs_path, &installs_buffer)
	if !exists do return "", .Shim_Unresolved
	direct_buffer: Path_Buffer
	direct := join_path(installs, name, &direct_buffer)
	if _, found := process.file_id(as_cstr(direct, &direct_buffer)); found {
		return shim_tool(direct, name, out)
	}
	entries, err := os.read_directory_by_path(installs, 1025, a)
	if err == .Out_Of_Memory do return "", .Out_Of_Memory
	defer os.file_info_slice_delete(entries, a)
	if len(entries) > 1024 do return "", .Shim_Ambiguous
	if err != nil && err != .EOF do return "", .Shim_Unresolved
	result: string
	for entry in entries {
		tool_buffer, found_buffer: Path_Buffer
		tool := join_path(installs, entry.name, &tool_buffer)
		path, fault := shim_tool(tool, name, &found_buffer)
		if fault == .Shim_Ambiguous do return "", fault
		if fault != .None do continue
		if result != "" && result != path do return "", .Shim_Ambiguous
		copy(out[:], path)
		out[len(path)] = 0
		result = string(out[:len(path)])
	}
	if result == "" do return "", .Shim_Unresolved
	return result, .None
}

// lifetime: resolved path borrows out, owned by resolve_shim.
@(private)
shim_tool :: proc(tool, name: string, out: ^Path_Buffer) -> (string, Find_Reason) {
	if tool == "" do return "", .Shim_Unresolved
	result: string
	for suffix in ([?]string{"latest", "latest/bin"}) {
		folder_buffer, candidate_buffer, real_buffer: Path_Buffer
		folder := join_path(tool, suffix, &folder_buffer)
		if folder == "" do continue
		path := join_path(folder, name, &candidate_buffer)
		real, ok := process.real_path(path, &real_buffer)
		if !ok || !process.is_regular_executable(cstring(raw_data(real_buffer[:]))) do continue
		if result != "" && result != real do return "", .Shim_Ambiguous
		copy(out[:], real)
		out[len(real)] = 0
		result = string(out[:len(real)])
	}
	if result == "" do return "", .Shim_Unresolved
	return result, .None
}

@(private)
interpreter_fault :: proc(path: string) -> Find_Reason {
	f, err := os.open(path)
	if err != nil || f == nil do return .Not_Executable
	buffer: [256]u8
	n, read_err := os.read_full(f, buffer[:])
	close_err := os.close(f)
	if (read_err != nil && read_err != .EOF) || close_err != nil do return .Not_Executable
	if n < 2 || buffer[0] != '#' || buffer[1] != '!' do return .None
	line := string(buffer[2:n])
	newline := strings.index(line, "\n")
	if newline >= 0 {
		line = line[:newline]
	} else if n == len(buffer) {
		return .Needs_Interpreter
	}
	line = strings.trim_space(line)
	end := strings.index_any(line, " \t")
	interp, argument := line, ""
	if end >= 0 do interp, argument = line[:end], strings.trim_space(line[end:])
	buf: Path_Buffer
	if !process.abs_clean(interp) || !process.is_regular_executable(as_cstr(interp, &buf)) do return .Needs_Interpreter
	if interp == "/usr/bin/env" {
		if !process.restricted_arg(argument, 255, "_.-") do return .Needs_Interpreter
		for folder in ([?]string{"/usr/bin", "/bin"}) {
			entry := join_path(folder, argument, &buf)
			if entry != "" && process.is_regular_executable(cstring(raw_data(buf[:]))) do return .None
		}
		return .Needs_Interpreter
	}
	return .None
}
