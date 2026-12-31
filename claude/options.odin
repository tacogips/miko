package claude

// Claude Code CLI driver for the Miko agent core. See claude/design.md for the
// contract. One fresh text turn per child process; tools only at the access
// level the caller states, no interactive permissions, no credential access,
// no shell.

import "core:c"
import "core:mem"
import "core:unicode/utf8"

import "../agent"
import "../process"
import "../wire"

Conversation_Mode :: enum u8 {Ephemeral, Create, Resume}

Conversation_Options :: struct {
	mode: Conversation_Mode,
	resume_id: string,
}

MAX_CONVERSATION_ID :: 256

valid_conversation_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_CONVERSATION_ID {return false}
	for c,i in transmute([]u8)id {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '_' && c != '-') {return false}
	}
	return true
}

@(private)
valid_conversation :: proc(options: Conversation_Options) -> bool {
	switch options.mode {
	case .Ephemeral, .Create: return options.resume_id == ""
	case .Resume: return valid_conversation_id(options.resume_id)
	}
	return false
}

// Options bounds one driver. Zero fields select defaults. The caller keeps the
// value immutable for the synchronous run; open snapshots it.
Options :: struct {
	timeout_ms:      u64, // per-attempt monotonic deadline (default 120000)
	grace_ms:        u64, // TERM-to-KILL and post-result exit budget (default 500)
	reap_ms:         u64, // KILL-to-reap budget before CloseTimeout (default 2000)
	max_frame_bytes: u64, // one stdout line or the stdin request (default 1 MiB)
	max_turn_bytes:  u64, // cumulative stdout and retained answer (default 16 MiB)
	conversation:    Conversation_Options,
}

DEFAULT_TIMEOUT_MS :: 120_000
DEFAULT_GRACE_MS :: 500
DEFAULT_REAP_MS :: 2_000
DEFAULT_FRAME_BYTES :: 1_048_576
DEFAULT_TURN_BYTES :: 16_777_216
MAX_TIME_MS :: 86_400_000
MAX_TURN_LIMIT :: 67_108_864

Limits :: struct {
	timeout_ms, grace_ms, reap_ms:       u64,
	max_frame_bytes, max_turn_bytes:     u64,
}

Clock_Proc :: #type proc(ctx: rawptr) -> u64
Setup_Hook :: #type proc(ctx: rawptr, attempt: u32) -> c.int
Spawn_Hook :: #type proc(ctx: rawptr, pid: c.int)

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
	effort:        agent.Effort, // Unset or Medium only; fixed at open
	system_prompt: string,
	access:        agent.Access_Level, // fixed at open
	conversation: Conversation_Mode,
	resume_id:    cstring, // owned by the session scratch arena
	observed_id:  string,  // successful event, live through the core copy
	closed, busy:  bool,
	scratch:       mem.Allocator, // the allocator given to open_session
	// lifetime: owned by the turn scratch arena behind `scratch`, never by
	// another allocator. A retry reuses it; prompt_turn wipes it after each
	// attempt and close_session drops it.
	request:       []u8,
	cleanup_fault: bool, // a reap budget expired (reported as CloseTimeout)
	reap_fault:    bool, // a leader was released without a consumed status
	// Test seams. Nil in production.
	clock:      Clock_Proc,
	clock_ctx:  rawptr,
	setup_hook: Setup_Hook,
	spawn_hook: Spawn_Hook, // runs right after a successful launch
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
		images = image_support,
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

// valid_model is the shared rule for a model string.
valid_model :: proc(s: string) -> bool {
	return agent.valid_model(s)
}

cancel_requested :: proc(c: agent.Cancel) -> bool {
	return c.requested != nil && c.requested(c.ctx)
}

now_of :: proc(h: ^Handle) -> u64 {
	if h.clock != nil {
		return h.clock(h.clock_ctx)
	}
	return process.now_ms()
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

// env_fault_error maps the neutral environment verdict to Claude's errors.
env_fault_error :: proc(fault: process.Env_Fault) -> agent.Agent_Error {
	switch fault {
	case .None:
		return agent.Agent_Error{}
	case .Too_Many:
		return make_error(.InvalidParams, 0, "too many environment entries")
	case .Invalid:
		return make_error(.InvalidParams, 0, "invalid environment entry")
	case .Duplicate:
		return make_error(.EnvConflict, 0, "duplicate environment name")
	}
	return make_error(.Internal, 0, "invalid environment entry")
}

// check_env validates one layer: unique, nonempty, '='-free names, NUL-free
// UTF-8 text.
check_env :: proc(entries: []agent.Env_Entry) -> agent.Agent_Error {
	return env_fault_error(process.check_env(entries))
}

// find_env looks up name, extra_env first.
find_env :: proc(config: agent.Session_Config, name: string) -> (string, bool) {
	return process.lookup_env(config.extra_env, config.env, name)
}

CLAUDE_NAME :: "claude"

// resolve_claude searches PATH for the claude executable. The argument vector
// with the longest permitted model and env_bytes of environment storage must
// fit the shared budget for every component, validated before the first hit.
// Only regular, executable files match, so a directory named claude is skipped.
resolve_claude :: proc(path: string, a: mem.Allocator, env_bytes := 0, model_len := MODEL_MAX_BYTES, medium := false, access: agent.Access_Level = .Locked, conversation: Conversation_Options = {}) -> (exe: cstring, err: agent.Agent_Error) {
	overhead := argv_storage_bytes(0, model_len, medium, access, conversation) + env_bytes
	found, fault := process.find_executable(path, CLAUDE_NAME, overhead, process.ARG_ENV_BYTES_LIMIT, a)
	switch fault {
	case .None:
		return found, agent.Agent_Error{}
	case .Bad_Component:
		return nil, make_error(.InvalidParams, 0, "PATH has an empty or relative component")
	case .Too_Large:
		return nil, make_error(.InvalidParams, 0, "PATH component exceeds the size limit")
	case .Out_Of_Memory:
		return nil, make_error(.OutOfMemory, 0, "")
	case .Not_Found:
		return nil, make_error(.Process, process.ENOENT, "claude executable not found")
	}
	return nil, make_error(.Internal, 0, "PATH search failed")
}

// --- driver callbacks ----------------------------------------------------

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: agent.Agent_Error) {
	if cancel_requested(cancel) {
		return nil, make_error(.Cancelled, 0, "cancelled")
	}
	options := (^Options)(ctx)
	conversation: Conversation_Options
	if options != nil {conversation = options.conversation}
	limits, limits_ok := resolve_options(options)
	if !limits_ok || !valid_conversation(conversation) {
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
	   config.web_search || config.tool_policy != .NoTools || config.permissions != .None {
		return nil, make_error(.UnsupportedCapability, 0, "unsupported session option")
	}
	if config.access > .DangerFullAccess {
		return nil, make_error(.InvalidParams, 0, "unknown access level")
	}
	// Explicit whitelist: Unset and Medium. .None, every other level and any
	// invalid enum byte are rejected before anything is allocated.
	if config.effort != .Unset && config.effort != .Medium {
		return nil, make_error(.UnsupportedCapability, 0, "unsupported effort")
	}
	medium := config.effort == .Medium
	if config.model != "" && !valid_model(config.model) {
		return nil, make_error(.InvalidParams, 0, "invalid model")
	}
	if medium && config.model == "" {
		return nil, make_error(.InvalidParams, 0, "medium effort requires a configured model")
	}
	// Unset budgets the largest permitted model, since a turn override may
	// select it. Medium forbids a differing override, so its model is fixed.
	model_budget := len(config.model) if medium else MODEL_MAX_BYTES
	if !utf8.valid_string(config.system_prompt) {
		return nil, make_error(.InvalidParams, 0, "invalid system prompt")
	}
	if len(config.working_dir) == 0 || config.working_dir[0] != '/' || !process.valid_text(config.working_dir) {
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
	if len(config.working_dir) >= process.PATH_MAX_BYTES {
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
	allowed := ENV_ALLOWED
	plan, plan_ok := process.plan_env(allowed[:], config.extra_env, config.env)
	if !plan_ok {
		return nil, make_error(.Internal, 0, "environment selection failed")
	}
	count := plan.count
	env_total := plan.bytes
	if argv_entries(true, medium, config.access, conversation) + count >process.ARG_ENV_ENTRY_LIMIT {
		return nil, make_error(.InvalidParams, 0, "too many arguments")
	}
	if env_total > process.ARG_ENV_BYTES_LIMIT {
		return nil, make_error(.InvalidParams, 0, "environment exceeds the size limit")
	}

	// Executable.
	exe: cstring
	if config.executable == "" || config.executable == CLAUDE_NAME {
		path, found := find_env(config, "PATH")
		if !found {
			return nil, make_error(.EnvNotProvided, 0, "PATH required to resolve claude")
		}
		resolved, rerr := resolve_claude(path, scratch, env_total, model_budget, medium, config.access, conversation)
		if rerr.kind != .None {
			return nil, rerr
		}
		exe = resolved
	} else {
		if config.executable[0] != '/' || !process.valid_text(config.executable) {
			return nil, make_error(.InvalidParams, 0, "executable must be absolute or claude")
		}
		if argv_storage_bytes(len(config.executable), model_budget, medium, config.access, conversation) + env_total > process.ARG_ENV_BYTES_LIMIT {
			return nil, make_error(.InvalidParams, 0, "executable exceeds the size limit")
		}
		cs, ok := process.to_cstr(config.executable, scratch)
		if !ok {
			return nil, make_error(.OutOfMemory, 0, "")
		}
		exe = cs
	}
	cwd, cwd_ok := process.to_cstr(config.working_dir, scratch)
	if !cwd_ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	if !process.is_searchable_dir(cwd) {
		return nil, make_error(.InvalidParams, 0, "working directory unavailable")
	}

	// Child environment: one exact allocation per name=value entry. A failed
	// build wipes what it copied.
	envp, envp_ok := process.build_envp(&plan, scratch)
	if !envp_ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}

	h, h_err := new(Handle, scratch)
	if h_err != nil {
		process.wipe_envp(envp)
		return nil, make_error(.OutOfMemory, 0, "")
	}
	model, m_ok := agent.dup_string(config.model, scratch)
	sys, s_ok := agent.dup_string(config.system_prompt, scratch)
	if !m_ok || !s_ok {
		wire.wipe_string(model)
		wire.wipe_string(sys)
		process.wipe_envp(envp)
		return nil, make_error(.OutOfMemory, 0, "")
	}
	if conversation.mode == .Resume {
		resume_id, copied := process.to_cstr(conversation.resume_id, scratch)
		if !copied {
			wire.wipe_string(model)
			wire.wipe_string(sys)
			process.wipe_envp(envp)
			return nil, make_error(.OutOfMemory, 0, "")
		}
		h.resume_id = resume_id
	}
	h.conversation = conversation.mode
	h.scratch = scratch
	h.limits = limits
	h.exe = exe
	h.cwd = cwd
	h.envp = envp
	h.env_count = count
	h.env_bytes = env_total
	h.model = model
	h.effort = config.effort
	h.system_prompt = sys
	h.access = config.access
	return rawptr(h), agent.Agent_Error{}
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return make_error(.Internal, 0, "invalid session handle")
	}
	h.closed = true
	wire.wipe_string(h.observed_id)
	h.observed_id = ""
	wire.wipe_string(string(h.resume_id))
	h.resume_id = nil
	// The instructions block is caller data: wipe it, and drop the reference
	// so a stale handle can never encode it again.
	wire.wipe_string(h.system_prompt)
	h.system_prompt = ""
	process.wipe_envp(h.envp)
	h.envp = nil
	h.request = nil
	h.scratch = {}
	if h.cleanup_fault {
		return make_error(.CloseTimeout, 0, "child reap exceeded its budget")
	}
	if h.reap_fault {
		// The status was lost or could not be consumed: never a clean close.
		return make_error(.Transport, process.ECHILD, "child status unavailable")
	}
	return agent.Agent_Error{}
}

@(private)
image_support :: proc(_: rawptr, _: agent.Session_Config) -> agent.Image_Support {
	return {answer = .Yes, limits = agent.default_image_limits()}
}
