package process

// Path, argument and executable validation for child launch. Lexical checks
// assume the named directories are trusted; they are not a sandbox. Nothing
// here inherits the caller's environment or working directory.

import "core:mem"
import "core:unicode/utf8"

// Size limits of the argument and environment storage handed to the kernel.
ARG_ENV_BYTES_LIMIT :: 128 * 1024
ARG_ENV_ENTRY_LIMIT :: 256
PATH_MAX_BYTES :: 1024 // Darwin PATH_MAX including the terminator

has_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// valid_text: NUL-free UTF-8, the form every OS-visible string must take.
valid_text :: proc(s: string) -> bool {
	return !has_nul(s) && utf8.valid_string(s)
}

// to_cstr copies s with a terminating NUL into a. Failure allocates nothing.
to_cstr :: proc(s: string, a: mem.Allocator) -> (cstring, bool) {
	buf, err := make([]u8, len(s) + 1, a)
	if err != nil {
		return nil, false
	}
	copy(buf, s)
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

// restricted_arg is the shared argument syntax: 1..max_len ASCII characters,
// alphanumeric first, then alphanumerics or one of the bytes in punct.
restricted_arg :: proc(s: string, max_len: int, punct: string) -> bool {
	if len(s) < 1 || len(s) > max_len {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if i == 0 {
			if !alnum {
				return false
			}
			continue
		}
		if alnum {
			continue
		}
		allowed := false
		for j in 0 ..< len(punct) {
			if punct[j] == ch {
				allowed = true
				break
			}
		}
		if !allowed {
			return false
		}
	}
	return true
}

// abs_clean: absolute, NUL-free UTF-8, no empty, "." or ".." component
// (a single trailing slash is not accepted either).
abs_clean :: proc(p: string) -> bool {
	if len(p) < 2 || p[0] != '/' || !valid_text(p) {
		return false
	}
	start := 1
	for i in 1 ..= len(p) {
		if i == len(p) || p[i] == '/' {
			comp := p[start:i]
			if comp == "" || comp == "." || comp == ".." {
				return false
			}
			start = i + 1
		}
	}
	return true
}

// under reports whether path equals root or lies strictly below it. The match
// is component-wise: "/a/bc" is not under "/a/b".
under :: proc(path, root: string) -> bool {
	if path == root {
		return true
	}
	return len(path) > len(root) + 1 && path[:len(root)] == root && path[len(root)] == '/'
}

// path_confined: a path must be clean and strictly below a clean root.
path_confined :: proc(path, root: string) -> bool {
	return abs_clean(path) && abs_clean(root) && len(path) > len(root) + 1 && under(path, root)
}

// is_regular_executable: a regular file the caller may execute (symlinks are
// followed, so a directory with that name never matches).
is_regular_executable :: proc(path: cstring) -> bool {
	kind, found := file_type(path)
	return found && kind == S_IFREG && c_access(path, X_OK) == 0
}

// is_searchable_dir: a directory the caller may enter.
is_searchable_dir :: proc(path: cstring) -> bool {
	kind, found := file_type(path)
	return found && kind == S_IFDIR && c_access(path, X_OK) == 0
}

// make_dir creates a directory; it exists for tests that need a private cwd.
make_dir :: proc(path: cstring) -> bool {
	return c_mkdir(path, 0o700) == 0
}

Path_Fault :: enum u8 {
	None,
	Bad_Component, // an empty or relative PATH component
	Too_Large, // a candidate cannot fit the argument and environment budget
	Out_Of_Memory,
	Not_Found,
}

@(private = "file")
next_path_component :: proc(rest: ^string) -> (dir: string, more: bool) {
	dir = rest^
	for i in 0 ..< len(rest^) {
		if rest^[i] == ':' {
			dir = rest^[:i]
			rest^ = rest^[i + 1:]
			return dir, true
		}
	}
	rest^ = ""
	return dir, false
}

// find_executable searches the ':'-separated absolute components of path in
// order for a regular executable named name. Every component is validated
// first, with no allocation: an empty or relative component, or one whose
// candidate cannot fit `limit` together with `overhead` (the argument and
// environment storage that does not depend on the executable path), rejects
// the whole PATH even behind a usable earlier hit. Each candidate is one exact
// allocation in a; a rejected candidate is freed immediately, so only the
// returned hit remains allocated and any allocator is acceptable.
find_executable :: proc(path, name: string, overhead, limit: int, a: mem.Allocator) -> (exe: cstring, fault: Path_Fault) {
	rest := path
	for {
		dir, more := next_path_component(&rest)
		if len(dir) == 0 || dir[0] != '/' {
			return nil, .Bad_Component
		}
		exe_len := len(dir) + 1 + len(name)
		if exe_len > limit || overhead > limit - exe_len {
			return nil, .Too_Large
		}
		if !more {
			break
		}
	}
	rest = path
	for {
		dir, more := next_path_component(&rest)
		buf, berr := make([]u8, len(dir) + 1 + len(name) + 1, a)
		if berr != nil {
			return nil, .Out_Of_Memory
		}
		copy(buf, dir)
		buf[len(dir)] = '/'
		copy(buf[len(dir) + 1:], name)
		cs := cstring(raw_data(buf))
		if is_regular_executable(cs) {
			return cs, .None
		}
		// A rejected candidate is released at once, so any allocator (not only
		// an arena) ends with exactly the returned hit outstanding.
		delete(buf, a)
		if !more {
			break
		}
	}
	return nil, .Not_Found
}
