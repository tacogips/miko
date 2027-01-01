#+build darwin
package process

import "core:mem"
import "core:sys/posix"

File_Id :: struct {
	dev, ino: u64,
	size, mtime_ns, ctime_ns: i64,
}

file_id :: proc(path: cstring) -> (File_Id, bool) {
	st: posix.stat_t
	if path == nil || posix.stat(path, &st) != {} {
		return {}, false
	}
	return {
		u64(st.st_dev), u64(st.st_ino), i64(st.st_size),
		file_time_ns(st.st_mtim), file_time_ns(st.st_ctim),
	}, true
}

@(private)
file_time_ns :: proc(t: posix.timespec) -> i64 {
	NS :: 1_000_000_000
	seconds, nanos := i64(t.tv_sec), i64(t.tv_nsec)
	if seconds < min(i64) / NS do return min(i64)
	if seconds > max(i64) / NS do return max(i64)
	base := seconds * NS
	if base > max(i64) - nanos do return max(i64)
	return base + nanos
}

@(private)
file_type :: proc(path: cstring) -> (u16, bool) {
	st: posix.stat_t
	if path == nil || posix.stat(path, &st) != {} do return 0, false
	return transmute(u16)st.st_mode & S_IFMT, true
}

real_path :: proc{resolve_path_copy, resolve_path_buffer}

// Returns a copy owned by the caller. Release with delete(path, a).
@(private)
resolve_path_copy :: proc(path: string, a: mem.Allocator) -> (string, bool) {
	buffer: [PATH_MAX_BYTES]u8
	resolved, ok := resolve_path_buffer(path, &buffer)
	if !ok do return "", false
	copy_buf, err := make([]u8, len(resolved), a)
	if err != nil do return "", false
	copy(copy_buf, resolved)
	return string(copy_buf), true
}

// lifetime: the returned string borrows the caller's buffer.
@(private)
resolve_path_buffer :: proc(path: string, buffer: ^[PATH_MAX_BYTES]u8) -> (string, bool) {
	if len(path) == 0 || len(path) >= PATH_MAX_BYTES || !valid_text(path) do return "", false
	input: [PATH_MAX_BYTES]u8
	copy(input[:], path)
	resolved := posix.realpath(cstring(raw_data(input[:])), raw_data(buffer[:]))
	if resolved == nil do return "", false
	value := string(resolved)
	return value, valid_text(value)
}

Dir_Fault :: enum u8 {None, Create_Failed, Not_Private}

// Checks the last component without following symlinks. Parents are supplied
// by the caller. Setting create to false checks an existing directory.
// This does not change the mode of an existing directory.
private_dir :: proc(path: cstring, create := true) -> Dir_Fault {
	if path == nil do return .Create_Failed
	st: posix.stat_t
	if posix.lstat(path, &st) != {} {
		if !create || sys_errno() != ENOENT do return .Create_Failed
		_ = posix.mkdir(path, transmute(posix.mode_t)u16(0o700))
		if posix.lstat(path, &st) != {} do return .Create_Failed
	}
	if transmute(u16)st.st_mode & S_IFMT != S_IFDIR || st.st_uid != posix.geteuid() ||
	   transmute(u16)st.st_mode & 0o077 != 0 || !is_searchable_dir(path) {
		return .Not_Private
	}
	return .None
}
