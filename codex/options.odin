package codex

// Codex app-server driver for the Miko agent core. See codex/design.md for the
// contract and codex/implementation.md for deviations. One call to
// agent.run_turn owns one child, one thread and at most one prompt. The child
// is launched directly (no shell, no PATH lookup) with an explicit environment
// and an isolated working directory. No host login data is read, staged or
// copied, and no network client exists in this package.

import "core:c"
import "core:mem"
import "core:unicode/utf8"

import "../agent"
import "../process"
import "../wire"

DEFAULT_STARTUP_MS :: 10_000
DEFAULT_TURN_MS :: 120_000
DEFAULT_SETTLE_MS :: 500
DEFAULT_GRACE_MS :: 500
DEFAULT_REAP_MS :: 2_000
DEFAULT_FRAME_BYTES :: 32 * 1024 * 1024
DEFAULT_SESSION_BYTES :: 64 * 1024 * 1024
MAX_TIME_MS :: 86_400_000
POLL_SLICE_MS :: 20

// Options bounds one driver. Zero fields select defaults. The caller keeps the
// value immutable for the synchronous run; open snapshots it.
Options :: struct {
	// trusted_profile is the embedding caller's assurance that the supplied
	// executable is a build or profile that disables shell and command
	// execution, patching, network tools, web search, MCP, apps, subagents and
	// dynamic tools. An ordinary program is not one: use
	// Session_Config.accept_unproven_limits.
	trusted_profile:   bool,
	startup_ms:        u64, // all of open (default 10000)
	turn_ms:           u64, // one prompt (default 120000)
	settle_ms:         u64, // interrupt settlement (default 500)
	grace_ms:          u64, // TERM to KILL (default 500)
	reap_ms:           u64, // KILL to exit observation (default 2000)
	max_frame_bytes:   u64, // one line or encoded request (default 32 MiB)
	max_session_bytes: u64, // cumulative stdout (default 64 MiB)
	// Test seam, nil in production: called once with the leader PID right
	// after a successful spawn.
	spawn_hook:        proc(ctx: rawptr, pid: c.int),
	hook_ctx:          rawptr,
	steer:             Steer_Hooks,
	conversation: agent.Conversation_Options,
	// Create only. id is borrowed for the call.
	conversation_opened: proc(ctx: rawptr, id: string),
	conversation_ctx: rawptr, // lifetime: owned by the caller until close
	require_limits: bool, // validate an ephemeral reply as strictly as a kept reply
}

LIMITS_REFUSED :: agent.LIMITS_REFUSED
MODEL_REFUSED :: agent.MODEL_REFUSED
LIMITS_UNPROVEN :: agent.LIMITS_UNPROVEN

Limits :: struct {
	startup_ms, turn_ms, settle_ms, grace_ms, reap_ms: u64,
	frame_bytes, session_bytes:                         u64,
}

Handle :: struct {
	ask: Thread_Ask,
	ask_id: string,
	thread_written: bool,
	require_limits, trusted_profile, accept_unproven, limit_reply: bool,
	unproven: agent.Limits,
	usage_base: agent.Usage,
	have_usage_base: bool,
	limits:                                  Limits,
	scratch:                                 mem.Allocator,
	exe, cwd:                                cstring,
	argv:                                    [3]cstring,
	envp:                                    [^]cstring,
	cwd_s, codex_home, model, system_prompt: string,
	effort:                                  agent.Effort,
	access:                                  agent.Access_Level, // fixed at open
	tools:                                   agent.Tool_Ledger, // empty at .Locked
	receipt_tool_activity:                   bool, // matched tool evidence before the emission gate
	child:                                   process.Child, // the single owner of pid and pipe ends
	lost:                                    bool, // leader ownership confirmed lost
	reap_fault:                              bool, // shutdown could not consume the status
	core:                                    Core,
	thread_id, turn_id:                      string,
	line, outbox:                            Wbuf,
	elide:                                   wire.Elide,
	out_off:                                 int,
	marks:                                   [dynamic]Mark,
	counters:                                wire.Stream_Counters,
	arena:                                   wire.Wipe_Arena,
	arena_alloc:                             mem.Allocator,
	early:                                   [dynamic]string,
	early_bytes:                             u64,
	draining:                                bool, // drain_early owns the wipe of early
	reasoned:                                [dynamic]string,
	q_init, q_thread, eof:                   bool,
	fail_code:                               i64,
	exit_code:                               i64,
	rejects:                                 int,
	sink:                                    agent.Event_Sink,
	cancel:                                  agent.Cancel,
	sink_stopped:                            bool,
	last_usage:                              agent.Usage,
	have_usage:                              bool,
	settle_end_ms:                           u64,
	busy, closed, reaped, overrun:           bool,
	reap_ok:                                 bool,
	spawn_hook:                              proc(ctx: rawptr, pid: c.int),
	hook_ctx:                                rawptr,
	// Test-only override of the settlement deadline. Real turn and teardown
	// clocks still bound the fixture even if its receipt never arrives.
	settle_limit_probe: proc(h: ^Handle) -> u64,
	steer_hooks:                             Steer_Hooks,
	steer:                                   Steer_State,
}

// driver returns the Codex driver. options must outlive the run and may not be
// nil in practice: trusted_profile has no default.
driver :: proc(options: ^Options) -> agent.Driver {
	return agent.Driver{ctx = rawptr(options), open = open_session, prompt = prompt_turn, close = close_session, wait = nil, image_request_check = image_request_check, images = image_support}
}

resolve_options :: proc(o: ^Options) -> (l: Limits, ok: bool) {
	l = Limits{
		DEFAULT_STARTUP_MS, DEFAULT_TURN_MS, DEFAULT_SETTLE_MS, DEFAULT_GRACE_MS, DEFAULT_REAP_MS,
		DEFAULT_FRAME_BYTES, DEFAULT_SESSION_BYTES,
	}
	if o != nil {
		if !steer_hooks_valid(o.steer) {return l, false}
		if o.startup_ms != 0 { l.startup_ms = o.startup_ms }
		if o.turn_ms != 0 { l.turn_ms = o.turn_ms }
		if o.settle_ms != 0 { l.settle_ms = o.settle_ms }
		if o.grace_ms != 0 { l.grace_ms = o.grace_ms }
		if o.reap_ms != 0 { l.reap_ms = o.reap_ms }
		if o.max_frame_bytes != 0 { l.frame_bytes = o.max_frame_bytes }
		if o.max_session_bytes != 0 { l.session_bytes = o.max_session_bytes }
	}
	if l.startup_ms > MAX_TIME_MS || l.turn_ms > MAX_TIME_MS || l.settle_ms > MAX_TIME_MS ||
	   l.grace_ms > MAX_TIME_MS || l.reap_ms > MAX_TIME_MS {
		return l, false
	}
	if l.frame_bytes > DEFAULT_FRAME_BYTES || l.session_bytes > DEFAULT_SESSION_BYTES || l.frame_bytes > l.session_bytes {
		return l, false
	}
	return l, true
}

cancel_requested :: proc(cn: agent.Cancel) -> bool {
	return cn.requested != nil && cn.requested(cn.ctx)
}

make_error :: proc(kind: agent.Error_Kind, code: i64, message: string, unknown := false, retryable := false) -> agent.Agent_Error {
	return agent.Agent_Error{kind = kind, code = code, message = message, unknown_outcome = unknown, retryable = retryable}
}

// valid_model is the shared rule for a model string.
valid_model :: proc(s: string) -> bool {
	return agent.valid_model(s)
}

// env_fault_error maps the neutral environment verdict to Codex's errors.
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

ENV_SELECTED :: [?]string{"HOME", "CODEX_HOME", "TMPDIR", "LANG", "LC_ALL"}

env_selected :: proc(name: string) -> bool {
	for s in ENV_SELECTED {
		if s == name {
			return true
		}
	}
	return false
}

// --- admission ---------------------------------------------------------------------------

@(private = "file")
admit_config :: proc(config: agent.Session_Config, o: ^Options) -> agent.Agent_Error {
	if config.protocol_version != agent.AGENT_PROTOCOL_VERSION {
		return make_error(.UnsupportedProtocolVersion, 0, "unsupported protocol version")
	}
	if config.vendor != .Codex {
		return make_error(.InvalidParams, 0, "driver supports only codex")
	}
	if config.tool_policy != .NoTools || config.permissions != .None || config.web_search {
		return make_error(.UnsupportedCapability, 0, "unsupported session option")
	}
	if len(config.arguments) != 0 || config.provider_name != "" || config.base_url != "" ||
	   config.api_key_env != "" || config.vendor_session_id != "" || config.session_reuse {
		return make_error(.UnsupportedCapability, 0, "unsupported session option")
	}
	if config.effort > .Max {
		return make_error(.InvalidParams, 0, "unknown effort level")
	}
	if config.access > .DangerFullAccess {
		return make_error(.InvalidParams, 0, "unknown access level")
	}
	if o == nil {
		return make_error(.UnsupportedCapability, LIMITS_UNPROVEN, "restricted executable profile is not asserted")
	}
	// The profile asserts an executable that cannot run tools, so it contradicts
	// every tool level.
	if config.access != .Locked && o.trusted_profile {
		return make_error(.UnsupportedCapability, 0, "a restricted profile cannot run tools")
	}
	if o.trusted_profile && config.accept_unproven_limits {
		return make_error(.InvalidParams, 0, "choose either a restricted profile or accepted limits")
	}
	if config.access == .Locked && !o.trusted_profile {
		if err := agent.limits_error({}, {.Tools}, config.accept_unproven_limits); err.kind != .None {
			err.message = "restricted executable profile is not asserted"
			return err
		}
	}
	if config.model != "" && !valid_model(config.model) {
		return make_error(.InvalidParams, 0, "invalid model")
	}
	if !utf8.valid_string(config.system_prompt) {
		return make_error(.InvalidParams, 0, "invalid system prompt")
	}
	if !process.abs_clean(config.working_dir) {
		return make_error(.InvalidParams, 0, "working directory must be a clean absolute path")
	}
	if !process.abs_clean(config.executable) {
		return make_error(.InvalidParams, 0, "executable must be a clean absolute path")
	}
	if len(config.env) == 0 {
		return make_error(.EnvNotProvided, 0, "explicit environment required")
	}
	if e := env_fault_error(process.check_env(config.env)); e.kind != .None {
		return e
	}
	if e := env_fault_error(process.check_env(config.extra_env)); e.kind != .None {
		return e
	}
	for e in config.extra_env {
		if !env_selected(e.name) {
			return make_error(.EnvConflict, 0, "environment override not allowed")
		}
	}
	return agent.Agent_Error{}
}

// isolated_dir: a caller-provisioned directory under the workspace.
@(private = "file")
isolated_dir :: proc(value, root: string) -> bool {
	return process.abs_clean(value) && process.under(value, root)
}

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (handle: rawptr, err: agent.Agent_Error) {
	if cancel_requested(cancel) {
		return nil, make_error(.Cancelled, 0, "cancelled")
	}
	options := (^Options)(ctx)
	limits, limits_ok := resolve_options(options)
	if !limits_ok {
		return nil, make_error(.InvalidParams, 0, "invalid driver options")
	}
	if options == nil || !agent.valid_conversation(options.conversation) {
		if options != nil { return nil, make_error(.InvalidParams, 0, "invalid driver options") }
		return nil, admit_config(config, options)
	}
	conversation := options.conversation
	ask := Thread_Ask.Start
	switch conversation.mode {
	case .Ephemeral:
	case .Create: ask = .Create
	case .Resume: ask = .Resume
	}
	h, e := negotiate(options, limits, config, cancel, scratch, ask, conversation.resume_id)
	if e.kind != .None { return nil, e }
	if cancel_requested(cancel) {
		request_cancel(h)
	}
	if h.core.phase == .Ready && !h.core.cancelled {
		step(h, .Open_Done)
		h.cancel = {}
		if ask == .Create && options.conversation_opened != nil {
			options.conversation_opened(options.conversation_ctx, h.thread_id)
		}
		return rawptr(h), agent.Agent_Error{}
	}
	if h.core.phase != .Stopped {
		fault(h, .Internal, 0)
	}
	step(h, .Decide)
	oerr := outcome_error(h)
	oerr.conversation_refused = h.core.refused && h.core.verdict == .Failed
	teardown(h)
	release_handle(h)
	return nil, oerr
}

@(private)
negotiate :: proc(options: ^Options, limits: Limits, config: agent.Session_Config, cancel: agent.Cancel,
	scratch: mem.Allocator, ask: Thread_Ask, id: string) -> (^Handle, agent.Agent_Error) {
	if e := admit_config(config, options); e.kind != .None {
		return nil, e
	}
	home, has_home := process.lookup_env(config.extra_env, config.env, "HOME")
	codex_home, has_codex_home := process.lookup_env(config.extra_env, config.env, "CODEX_HOME")
	if !has_home || !has_codex_home {
		return nil, make_error(.EnvNotProvided, 0, "HOME and CODEX_HOME are required")
	}
	if !isolated_dir(home, config.working_dir) || !isolated_dir(codex_home, config.working_dir) {
		return nil, make_error(.EnvConflict, 0, "HOME and CODEX_HOME must be isolated under the workspace")
	}
	if tmp, present := process.lookup_env(config.extra_env, config.env, "TMPDIR"); present && !isolated_dir(tmp, config.working_dir) {
		return nil, make_error(.EnvConflict, 0, "TMPDIR must be isolated under the workspace")
	}

	// Lengths are judged before any copy is made.
	if len(config.working_dir) >= process.PATH_MAX_BYTES || len(config.executable) >= process.PATH_MAX_BYTES {
		return nil, make_error(.InvalidParams, 0, "path exceeds the platform limit")
	}
	if u64(len(config.system_prompt)) >= limits.frame_bytes {
		return nil, make_error(.InvalidParams, 0, "system prompt exceeds the frame limit")
	}

	exe, exe_ok := process.to_cstr(config.executable, scratch)
	cwd, cwd_ok := process.to_cstr(config.working_dir, scratch)
	if !exe_ok || !cwd_ok {
		return nil, make_error(.OutOfMemory, 0, "")
	}
	if !process.is_regular_executable(exe) {
		return nil, make_error(.InvalidParams, 0, "executable unavailable")
	}
	if !process.is_searchable_dir(cwd) {
		return nil, make_error(.InvalidParams, 0, "working directory unavailable")
	}

	selected := ENV_SELECTED
	plan, plan_ok := process.plan_env(selected[:], config.extra_env, config.env)
	if !plan_ok || plan.bytes > process.ARG_ENV_BYTES_LIMIT {
		return nil, make_error(.InvalidParams, 0, "environment exceeds the size limit")
	}
	// One exact allocation per entry; a failed build wipes what it copied.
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
	wd, w_ok := agent.dup_string(config.working_dir, scratch)
	ch, c_ok := agent.dup_string(codex_home, scratch)
	arg1, a_ok := process.to_cstr("app-server", scratch)
	ask_id, id_ok := agent.dup_string(id, scratch)
	if !(m_ok && s_ok && w_ok && c_ok && a_ok && id_ok) {
		wire.wipe_string(ask_id)
		wire.wipe_string(model)
		wire.wipe_string(sys)
		wire.wipe_string(wd)
		wire.wipe_string(ch)
		process.wipe_envp(envp)
		return nil, make_error(.OutOfMemory, 0, "")
	}
	h.ask, h.ask_id = ask, ask_id
	h.exe, h.cwd = exe, cwd
	h.argv = [3]cstring{exe, arg1, nil}
	h.envp = envp
	h.model, h.system_prompt, h.cwd_s, h.codex_home = model, sys, wd, ch
	h.effort = config.effort
	h.access = config.access
	h.require_limits, h.trusted_profile = options.require_limits, options.trusted_profile
	h.accept_unproven = config.accept_unproven_limits
	h.cancel = cancel
	h.spawn_hook = options.spawn_hook
	h.hook_ctx = options.hook_ctx
	h.steer_hooks = options.steer
	if !init_handle(h, limits, scratch) {
		wire.wipe_string(ask_id)
		wire.wipe_string(model)
		wire.wipe_string(sys)
		wire.wipe_string(wd)
		wire.wipe_string(ch)
		process.wipe_envp(envp)
		return nil, make_error(.OutOfMemory, 0, "")
	}

	if serr := spawn_session(h); serr.kind != .None {
		step(h, .Decide)
		release_handle(h)
		return nil, serr
	}

	pump(h, process.now_ms() + limits.startup_ms, true)
	return h, {}
}

// init_handle prepares the in-memory state of a session: buffers, queues, the
// per-frame arena and the pure core. No descriptor or process is created.
init_handle :: proc(h: ^Handle, limits: Limits, scratch: mem.Allocator) -> bool {
	h.limits = limits
	h.scratch = scratch
	process.child_init(&h.child)
	h.core = core_init(EARLY_MAX_DEFAULT, ask_mode(h.ask))
	agent.tool_ledger_init(&h.tools, scratch)
	wb_init(&h.line, scratch)
	wb_init(&h.outbox, scratch)
	var_marks, mk_err := make([dynamic]Mark, 0, 8, scratch)
	var_early, ea_err := make([dynamic]string, 0, 4, scratch)
	var_reason, re_err := make([dynamic]string, 0, 4, scratch)
	if mk_err != nil || ea_err != nil || re_err != nil {
		return false
	}
	h.marks, h.early, h.reasoned = var_marks, var_early, var_reason
	wire.wipe_arena_init(&h.arena, scratch)
	h.arena_alloc = wire.wipe_arena_allocator(&h.arena)
	if !wb_reserve(&h.line, 4096) || !wb_reserve(&h.outbox, 4096) {
		release_handle(h)
		return false
	}
	return true
}

// release_handle wipes every sensitive buffer and the frame arena and closes
// any end still open. A child, if one exists, was already released by
// teardown: the Child record is the single owner and invalidates itself.
// The Handle itself lives in the turn scratch and goes away with it.
release_handle :: proc(h: ^Handle) {
	wb_release(&h.line)
	wb_release(&h.outbox)
	h.draining = false
	release_early(h)
	for id in h.reasoned {
		wire.wipe_string(id)
	}
	clear(&h.reasoned)
	wire.wipe_string(h.system_prompt)
	wire.wipe_string(h.model)
	wire.wipe_string(h.codex_home)
	wire.wipe_string(h.ask_id)
	wire.wipe_string(h.thread_id)
	wire.wipe_string(h.turn_id)
	process.wipe_envp(h.envp)
	process.close_stdin(&h.child)
	process.close_stdout(&h.child)
	agent.tool_ledger_destroy(&h.tools)
	wire.wipe_arena_destroy(&h.arena)
	h.arena_alloc = {}
}

@(private = "file")
launch_cancelled :: proc(ctx: rawptr) -> bool {
	h := (^Handle)(ctx)
	return cancel_requested(h.cancel)
}

// spawn_session launches the child through process. On failure no descriptor
// and no process remains; on success the Child record owns both until teardown,
// and ownership is armed (core Spawn applied) before the test hook runs.
@(private = "file")
spawn_session :: proc(h: ^Handle) -> agent.Agent_Error {
	spec := process.Launch_Spec{exe = h.exe, argv = raw_data(h.argv[:]), envp = h.envp, cwd = h.cwd}
	launched := process.launch(&h.child, spec, launch_cancelled, h)
	switch launched.stage {
	case .None:
	case .Setup:
		step(h, .Spawn_Fail)
		return make_error(.Transport, i64(launched.err), "pipe setup failed")
	case .Cancelled:
		// request_cancel already stopped the core; Spawn_Fail would be disabled.
		request_cancel(h)
		return make_error(.Cancelled, 0, "cancelled")
	case .Spawn:
		step(h, .Spawn_Fail)
		return make_error(.Process, i64(launched.err), "child spawn failed")
	}
	step(h, .Spawn)
	if h.spawn_hook != nil {
		h.spawn_hook(h.hook_ctx, process.leader_pid(&h.child))
	}
	return agent.Agent_Error{}
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.busy {
		return make_error(.Internal, 0, "invalid session handle")
	}
	h.cancel = {}
	h.sink = {}
	if h.core.phase != .Stopped {
		fault(h, .Internal, 0)
	}
	if !h.core.done {
		step(h, .Decide)
	}
	teardown(h)
	step(h, .Close)
	release_handle(h)
	h.closed = true
	return cleanup_error(h)
}

@(private)
cleanup_error :: proc(h: ^Handle) -> agent.Agent_Error {
	if h.overrun {
		return make_error(.CloseTimeout, 0, "child reap exceeded its budget")
	}
	if h.reap_fault {
		// The child's status could not be consumed: never report a successful reap.
		return make_error(.Transport, process.ECHILD, "child status unavailable")
	}
	return agent.Agent_Error{}
}

image_limits :: proc(frame_bytes: u64) -> agent.Image_Limits {
 limits := agent.default_image_limits()
 limits.other_types = true
 limits.each, limits.total = frame_bytes, frame_bytes
 limits.path_ok = process.path_confined
 return limits
}

@(private)
image_support :: proc(ctx: rawptr, _: agent.Session_Config) -> agent.Image_Support {
 limits, ok := resolve_options((^Options)(ctx))
 return {answer = .Yes, limits = image_limits(limits.frame_bytes if ok else DEFAULT_FRAME_BYTES)}
}

@(private)
image_request_check :: proc(ctx: rawptr, config: agent.Session_Config, input: agent.Turn_Input) -> agent.Agent_Error {
 limits, ok := resolve_options((^Options)(ctx))
 if !ok { return {} }
 model := input.model_override if input.model_override != "" else config.model
 effort := input.effort_override if input.effort_override != .Unset else config.effort
 // The peer assigns the thread ID during open. Count all known bytes here,
 // then include the actual ID before reserving or writing the frame.
 if _, fits := turn_frame_size("", config.system_prompt, model, effort, input, limits.frame_bytes); !fits {
  return make_error(.InvalidParams, 0, "request exceeds the frame limit")
 }
 return {}
}
