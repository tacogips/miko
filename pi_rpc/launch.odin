package pi_rpc

// Launch owns the child and the storage that built its invocation. The
// allocator must stay alive through shutdown. Argument and environment bytes
// are fixed by Options and the validated config: nothing is inherited.

import "core:mem"
import "../agent"
import "../process"

Launch :: struct {
	child:    process.Child,
	argv:     [ARGV_MAX + 1]cstring,
	envp:     [^]cstring,
	exe, cwd: cstring,
}

Launch_Guard :: struct {
	cancel:   agent.Cancel,
	deadline: u64,
}

stream_cancelled :: proc(c: agent.Cancel) -> bool {
	return c.requested != nil && c.requested(c.ctx)
}

launch_cancelled :: proc(ctx: rawptr) -> bool {
	g := (^Launch_Guard)(ctx)
	return stream_cancelled(g.cancel) || process.now_ms() >= g.deadline
}

TIMEOUT_CODE :: i64(-1001)

timeout_error :: proc() -> agent.Agent_Error {
	return {kind = .Transport, code = TIMEOUT_CODE, message = "pi RPC deadline exceeded"}
}

// home and tmp are private directories created by the caller, disjoint from the
// working directory.
launch :: proc(out: ^Launch, o: ^Options, model, credential: string, tools_csv, home, tmp: string, cancel: agent.Cancel, deadline: u64, a: mem.Allocator) -> agent.Agent_Error {
	if out == nil {
		return {kind = .InvalidParams, message = "missing launch owner"}
	}
	process.child_init(&out.child)
	if stream_cancelled(cancel) {
		return {kind = .Cancelled, message = "cancelled"}
	}
	if process.now_ms() >= deadline {
		return timeout_error()
	}
	if !process.abs_clean(home) || !process.abs_clean(tmp) || home == tmp || home == o.working_dir || tmp == o.working_dir {
		return invalid("invalid private paths")
	}
	words: [ARGV_MAX]string
	count := build_argv(&words, model, tools_csv)
	words[0] = o.executable
	bytes := 0
	for i in 0 ..< count {
		bytes += len(words[i]) + 1 + size_of(cstring)
	}
	for i in 0 ..< count {
		text, ok := process.to_cstr(words[i], a)
		if !ok {
			return {kind = .OutOfMemory}
		}
		out.argv[i] = text
	}
	out.argv[count] = nil
	out.exe = out.argv[0]
	cwd, cwd_ok := process.to_cstr(o.working_dir, a)
	if !cwd_ok {
		return {kind = .OutOfMemory}
	}
	out.cwd = cwd
	if !process.is_regular_executable(out.exe) || !process.is_searchable_dir(out.cwd) {
		return invalid("pi RPC launcher or working directory unavailable")
	}
	entries: [5]agent.Env_Entry
	names: [5]string
	entries[0] = {"HOME", home}
	entries[1] = {"TMP", tmp}
	entries[2] = {"TEMP", tmp}
	entries[3] = {"TMPDIR", tmp}
	names = {"HOME", "TMP", "TEMP", "TMPDIR", CREDENTIAL_NAME}
	selected := 4
	if credential != "" {
		entries[4] = {CREDENTIAL_NAME, credential}
		selected = 5
	}
	plan, plan_ok := process.plan_env(names[:selected], entries[:selected], entries[:0])
	if !plan_ok || plan.bytes + bytes > process.ARG_ENV_BYTES_LIMIT {
		return invalid("pi RPC invocation too large")
	}
	envp, envp_ok := process.build_envp(&plan, a)
	if !envp_ok {
		return {kind = .OutOfMemory}
	}
	out.envp = envp
	guard := Launch_Guard{cancel, deadline}
	result := process.launch(&out.child, {exe = out.exe, cwd = out.cwd, argv = raw_data(out.argv[:]), envp = out.envp}, launch_cancelled, &guard)
	switch result.stage {
	case .None:
		return {}
	case .Cancelled:
		process.wipe_envp(out.envp)
		out.envp = nil
		if stream_cancelled(cancel) {
			return {kind = .Cancelled, message = "cancelled"}
		}
		return timeout_error()
	case .Setup:
		process.wipe_envp(out.envp)
		out.envp = nil
		return {kind = .Transport, code = i64(result.err), message = "pipe setup failed"}
	case .Spawn:
		process.wipe_envp(out.envp)
		out.envp = nil
		return {kind = .Process, code = i64(result.err), message = "child spawn failed"}
	}
	return {kind = .Internal}
}

shutdown :: proc(owner: ^Launch, known: process.Exit_State, grace_ms, reap_ms: u64) -> agent.Agent_Error {
	if owner == nil {
		return {kind = .InvalidParams}
	}
	result := process.shutdown(&owner.child, known, {grace_ms = grace_ms, reap_ms = reap_ms}, {})
	process.wipe_envp(owner.envp)
	owner.envp = nil
	if result.overrun {
		return {kind = .CloseTimeout, message = "child reap exceeded its budget"}
	}
	if result.lost || result.reap_failed || !result.reaped {
		return {kind = .Transport, message = "child status unavailable"}
	}
	return {}
}
