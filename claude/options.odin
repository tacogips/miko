package claude

// Claude Code CLI driver for the Miko agent core. See claude/design.md for the
// contract. One fresh text turn per child process; no tools, no interactive
// permissions, no credential access, no shell.

import "core:c"
import "core:mem"
import "core:unicode/utf8"

import "../agent"

// Options bounds one driver. Zero fields select defaults. The caller keeps the
// value immutable for the synchronous run; open snapshots it.
Options :: struct {
	timeout_ms:      u64, // per-attempt monotonic deadline (default 120000)
	grace_ms:        u64, // TERM-to-KILL and post-result exit budget (default 500)
	reap_ms:         u64, // KILL-to-reap budget before CloseTimeout (default 2000)
	max_frame_bytes: u64, // one stdout line or the stdin request (default 1 MiB)
	max_turn_bytes:  u64, // cumulative stdout and retained answer (default 16 MiB)
}

DEFAULT_TIMEOUT_MS :: 120_000
DEFAULT_GRACE_MS :: 500
DEFAULT_REAP_MS :: 2_000
DEFAULT_FRAME_BYTES :: 1_048_576
DEFAULT_TURN_BYTES :: 16_777_216
MAX_TIME_MS :: 86_400_000
MAX_TURN_LIMIT :: 67_108_864
ARG_ENV_BYTES_LIMIT :: 128 * 1024
ARG_ENV_ENTRY_LIMIT :: 256
PATH_MAX_BYTES :: 1024 // Darwin PATH_MAX including the terminator

Limits :: struct {
	timeout_ms, grace_ms, reap_ms:       u64,
	max_frame_bytes, max_turn_bytes:     u64,
}

Clock_Proc :: #type proc(ctx: rawptr) -> u64
Setup_Hook :: #type proc(ctx: rawptr, attempt: u32) -> c.int

// Handle is the private per-session state returned by open. It lives in the
// turn scratch arena; close invalidates it. All child resources are released
// before prompt returns, so close never has a live process to deal with.
Handle :: struct {
	limits:        Limits,
	exe, cwd:      cstring,
	envp:          [^]cstring,
	env_count:     int,
	env_bytes:     int,
	model:         string,
	system_prompt: string,
	closed, busy:  bool,
	cleanup_fault: bool,
	// Test seams. Nil in production.
	clock:      Clock_Proc,
	clock_ctx:  rawptr,
	setup_hook: Setup_Hook,
	hook_ctx:   rawptr,
}

// driver returns the Claude Code driver. options may be nil.
driver :: proc(options: ^Options) -> agent.Driver {
	return agent.Driver{
		ctx    = rawptr(options),
		open   = open_session,
		prompt = prompt_turn,
		close  = close_session,
		wait   = nil,
	}
}

resolve_options :: proc(o: ^Options) -> (l: Limits, ok: bool) {
	l = Limits{DEFAULT_TIMEOUT_MS, DEFAULT_GRACE_MS, DEFAULT_REAP_MS, DEFAULT_FRAME_BYTES, DEFAULT_TURN_BYTES}
	if o != nil {
		if o.timeout_ms != 0 { l.timeout_ms = o.timeout_ms }
		if o.grace_ms != 0 { l.grace_ms = o.grace_ms }
		if o.reap_ms != 0 { l.reap_ms = o.reap_ms }
		if o.max_frame_bytes != 0 { l.max_frame_bytes = o.max_frame_bytes }
		if o.max_turn_bytes != 0 { l.max_turn_bytes = o.max_turn_bytes }
	}
	if l.timeout_ms > MAX_TIME_MS || l.grace_ms > MAX_TIME_MS || l.reap_ms > MAX_TIME_MS {
		return l, false
	}
	if l.max_frame_bytes > l.max_turn_bytes || l.max_turn_bytes > MAX_TURN_LIMIT {
		return l, false
	}
	return l, true
}

// --- small helpers ---------------------------------------------------------

make_error :: proc(kind: agent.Error_Kind, code: i64, message: string, unknown := false, retryable := false) -> agent.Agent_Error {
	return agent.Agent_Error{kind = kind, code = code, message = message, unknown_outcome = unknown, retryable = retryable}
}

has_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

clone_str :: proc(s: string, a: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(s), a)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

to_cstr :: proc(s: string, a: mem.Allocator) -> (cstring, bool) {
	buf, err := make([]u8, len(s) + 1, a)
	if err != nil {
		return nil, false
	}
	copy(buf, s)
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

valid_model :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 128 {
		return false
	}
	for i in 0 ..< len(s) {
		ch := s[i]
		alnum := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		if i == 0 {
			if !alnum {
				return false
			}
		} else if !(alnum || ch == '.' || ch == '_' || ch == ':' || ch == '-') {
			return false
		}
	}
	return true
}

cancel_requested :: proc(c: agent.Cancel) -> bool {
	return c.requested != nil && c.requested(c.ctx)
}

now_of :: proc(h: ^Handle) -> u64 {
	if h.clock != nil {
		return h.clock(h.clock_ctx)
	}
	return now_real_ms()
}

ENV_ALLOWED :: [?]string{"PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"}

env_allowed :: proc(name: string) -> bool {
	for allowed in ENV_ALLOWED {
		if allowed == name {
			return true
		}
	}
	return false
}

// check_env validates one slice: unique, nonempty, '='-free names, NUL-free
// UTF-8 values.
check_env :: proc(entries: []agent.Env_Entry) -> agent.Agent_Error {
	if len(entries) > ARG_ENV_ENTRY_LIMIT {
		return make_error(.InvalidParams, 0, "too many environment entries")
	}
	for e, i in entries {
		if len(e.name) == 0 || has_nul(e.name) || has_nul(e.value) ||
		   !utf8.valid_string(e.name) || !utf8.valid_string(e.value) {
			return make_error(.InvalidParams, 0, "invalid environment entry")
		}
		for j in 0 ..< len(e.name) {
			if e.name[j] == '=' {
				return make_error(.InvalidParams, 0, "invalid environment entry")
			}
		}
		for k in 0 ..< i {
			if entries[k].name == e.name {
				return make_error(.EnvConflict, 0, "duplicate environment name")
			}
		}
	}
	return agent.Agent_Error{}
}

// find_env looks up name, extra_env first.
find_env :: proc(config: agent.Session_Config, name: string) -> (string, bool) {
	for e in config.extra_env {
		if e.name == name {
			return e.value, true
		}
	}
	for e in config.env {
		if e.name == name {
			return e.value, true
		}
	}
	return "", false
}

// next_path_component splits the next ':'-separated component off rest.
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

CLAUDE_SUFFIX :: "/claude"

// resolve_claude searches PATH components in order. Every component is
// validated first, with no allocation: an empty or relative component, or one
// whose candidate could not fit the argument and environment storage budget
// together with env_bytes, rejects the whole PATH with .InvalidParams, even
// behind a usable earlier hit. Only regular, executable files match, so a
// directory named claude is skipped. Each candidate is one exact allocation.
resolve_claude :: proc(path: string, a: mem.Allocator, env_bytes := 0) -> (exe: cstring, err: agent.Agent_Error) {
	rest := path
	for {
		dir, more := next_path_component(&rest)
		if len(dir) == 0 || dir[0] != '/' {
			return nil, make_error(.InvalidParams, 0, "PATH has an empty or relative component")
		}
		if argv_storage_bytes(len(dir) + len(CLAUDE_SUFFIX), MODEL_MAX_BYTES) + env_bytes > ARG_ENV_BYTES_LIMIT {
			return nil, make_error(.InvalidParams, 0, "PATH component exceeds the size limit")
		}
		if !more {
			break
		}
	}
	rest = path
	for {
		dir, more := next_path_component(&rest)
		buf, berr := make([]u8, len(dir) + len(CLAUDE_SUFFIX) + 1, a)
		if berr != nil {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		copy(buf, dir)
		copy(buf[len(dir):], CLAUDE_SUFFIX)
		cs := cstring(raw_data(buf))
		if kind, found := file_type(cs); found && kind == S_IFREG && c_access(cs, X_OK) == 0 {
			return cs, agent.Agent_Error{}
		}
		if !more {
			break
		}
	}
	return nil, make_error(.Process, ENOENT, "claude executable not found")
}

// --- driver callbacks ----------------------------------------------------

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: agent.Agent_Error) {
	if cancel_requested(cancel) {
		return nil, make_error(.Cancelled, 0, "cancelled")
	}
	limits, limits_ok := resolve_options((^Options)(ctx))
	if !limits_ok {
		return nil, make_error(.InvalidParams, 0, "invalid driver options")
	}
	if config.protocol_version != agent.AGENT_PROTOCOL_VERSION {
		return nil, make_error(.UnsupportedProtocolVersion, 0, "unsupported protocol version")
	}
	if config.vendor != .ClaudeCode {
		return nil, make_error(.InvalidParams, 0, "driver supports only claude-code")
	}
	if len(config.arguments) != 0 || config.provider_name != "" || config.base_url != "" ||
	   config.api_key_env != "" || config.vendor_session_id != "" || config.session_reuse ||
	   config.web_search || config.tool_policy != .NoTools || config.permissions != .None ||
	   config.effort != .Unset {
		return nil, make_error(.UnsupportedCapability, 0, "unsupported session option")
	}
	if config.model != "" && !valid_model(config.model) {
		return nil, make_error(.InvalidParams, 0, "invalid model")
	}
	if !utf8.valid_string(config.system_prompt) {
		return nil, make_error(.InvalidParams, 0, "invalid system prompt")
	}
	if len(config.working_dir) == 0 || config.working_dir[0] != '/' || has_nul(config.working_dir) ||
	   !utf8.valid_string(config.working_dir) {
		return nil, make_error(.InvalidParams, 0, "working directory must be absolute")
	}
	if len(config.env) == 0 {
		return nil, make_error(.EnvNotProvided, 0, "explicit environment required")
	}
	if e := check_env(config.env); e.kind != .None {
		return nil, e
	}
	if e := check_env(config.extra_env); e.kind != .None {
		return nil, e
	}
	for e in config.extra_env {
		if !env_allowed(e.name) {
			return nil, make_error(.UnsupportedCapability, 0, "environment override not allowed")
		}
	}

	// Lengths that no later stage could accept are refused before anything is
	// copied: a path beyond PATH_MAX cannot be a directory, and instructions
	// of at least the frame limit can never fit a request.
	if len(config.working_dir) >= PATH_MAX_BYTES {
		return nil, make_error(.InvalidParams, 0, "working directory path too long")
	}
	if u64(len(config.system_prompt)) >= limits.max_frame_bytes {
		return nil, make_error(.InvalidParams, 0, "system prompt exceeds the frame limit")
	}

	// Preflight: size every OS-visible string from lengths alone, before any
	// copy is allocated. Only the allowed names reach the child; extra_env
	// wins. The environment storage includes its NULL terminator, and the
	// argument vector is budgeted with the longest permitted model so a later
	// per-turn model override can never push the session over the limit.
	names: [len(ENV_ALLOWED)]string
	values: [len(ENV_ALLOWED)]string
	count := 0
	env_total := size_of(cstring) // envp terminator
	for name in ENV_ALLOWED {
		value, present := find_env(config, name)
		if present {
			names[count] = name
			values[count] = value
			count += 1
			env_total += len(name) + 1 + len(value) + 1 + size_of(cstring)
		}
	}
	if argv_entries(true) + count > ARG_ENV_ENTRY_LIMIT {
		return nil, make_error(.InvalidParams, 0, "too many arguments")
	}
	if env_total > ARG_ENV_BYTES_LIMIT {
		return nil, make_error(.InvalidParams, 0, "environment exceeds the size limit")
	}

	// Executable.
	exe: cstring
	if config.executable == "" || config.executable == "claude" {
		path, found := find_env(config, "PATH")
		if !found {
			return nil, make_error(.EnvNotProvided, 0, "PATH required to resolve claude")
		}
		resolved, rerr := resolve_claude(path, scratch, env_total)
		if rerr.kind != .None {
			return nil, rerr
		}
		exe = resolved
	} else {
		if config.executable[0] != '/' || has_nul(config.executable) || !utf8.valid_string(config.executable) {
			return nil, make_error(.InvalidParams, 0, "executable must be absolute or claude")
		}
		if argv_storage_bytes(len(config.executable), MODEL_MAX_BYTES) + env_total > ARG_ENV_BYTES_LIMIT {
			return nil, make_error(.InvalidParams, 0, "executable exceeds the size limit")
		}
		cs, ok := to_cstr(config.executable, scratch)
		if !ok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		exe = cs
	}
	cwd, cwd_ok := to_cstr(config.working_dir, scratch)
	if !cwd_ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	if kind, found := file_type(cwd); !found || kind != S_IFDIR || c_access(cwd, X_OK) != 0 {
		return nil, make_error(.InvalidParams, 0, "working directory unavailable")
	}

	// Child environment: one exact allocation per name=value entry.
	envp_buf, env_alloc_err := make([]cstring, count + 1, scratch)
	if env_alloc_err != nil {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	for i in 0 ..< count {
		entry, entry_err := make([]u8, len(names[i]) + 1 + len(values[i]) + 1, scratch)
		if entry_err != nil {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		copy(entry, names[i])
		entry[len(names[i])] = '='
		copy(entry[len(names[i]) + 1:], values[i])
		envp_buf[i] = cstring(raw_data(entry))
	}

	h, h_err := new(Handle, scratch)
	if h_err != nil {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	model, m_ok := clone_str(config.model, scratch)
	sys, s_ok := clone_str(config.system_prompt, scratch)
	if !m_ok || !s_ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	h.limits = limits
	h.exe = exe
	h.cwd = cwd
	h.envp = raw_data(envp_buf)
	h.env_count = count
	h.env_bytes = env_total
	h.model = model
	h.system_prompt = sys
	return rawptr(h), agent.Agent_Error{}
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return make_error(.Internal, 0, "invalid session handle")
	}
	h.closed = true
	// The instructions block is caller data: wipe it, and drop the reference
	// so a stale handle can never encode it again.
	wipe_string(h.system_prompt)
	h.system_prompt = ""
	if h.cleanup_fault {
		return make_error(.CloseTimeout, 0, "child reap exceeded its budget")
	}
	return agent.Agent_Error{}
}
