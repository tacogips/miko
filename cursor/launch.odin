#+private
package cursor

// Launch owns the child and the storage that built its invocation. The
// allocator must stay alive through shutdown. The environment holds HOME and
// TMPDIR only. There is no PATH search, no shell and no inherited descriptor.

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

launch_cancelled :: proc(ctx: rawptr) -> bool {
	g := (^Launch_Guard)(ctx)
	return stream_cancelled(g.cancel) || process.now_ms() >= g.deadline
}

// The launcher is a regular executable file and the three directories are
// searchable. Directory checks cannot sandbox an arbitrary executable.
paths_available :: proc(o: ^Options, a: mem.Allocator) -> (available, memory_ok: bool) {
	names := [4]string{o.executable, o.working_dir, o.home, o.tmp_dir}
	for name, i in names {
		text, ok := process.to_cstr(name, a)
		if !ok {
			return false, false
		}
		defer mem.zero_explicit(rawptr(text), len(name) + 1)
		if i == 0 {
			if !process.is_regular_executable(text) {
				return false, true
			}
		} else if !process.is_searchable_dir(text) {
			return false, true
		}
	}
	return true, true
}

launch :: proc(out: ^Launch, o: ^Options, r: Request, cancel: agent.Cancel, deadline: u64, a: mem.Allocator) -> agent.Agent_Error {
	if out == nil {
		return invalid("missing launch owner")
	}
	process.child_init(&out.child)
	if stream_cancelled(cancel) {
		return cancelled_error()
	}
	if process.now_ms() >= deadline {
		return timeout_error()
	}
	for i in 0 ..< r.count {
		text, ok := process.to_cstr(r.words[i], a)
		if !ok {
			return {kind = .OutOfMemory}
		}
		out.argv[i] = text
	}
	out.argv[r.count] = nil
	out.exe = out.argv[0]
	cwd, cwd_ok := process.to_cstr(o.working_dir, a)
	if !cwd_ok {
		return {kind = .OutOfMemory}
	}
	out.cwd = cwd
	if available, memory_ok := paths_available(o, a); !available {
		if !memory_ok {
			return {kind = .OutOfMemory}
		}
		return invalid("cursor launcher or directories unavailable")
	}
	entries := [2]agent.Env_Entry{{"HOME", o.home}, {"TMPDIR", o.tmp_dir}}
	names := [2]string{"HOME", "TMPDIR"}
	plan, plan_ok := process.plan_env(names[:], entries[:], entries[:0])
	if !plan_ok {
		return invalid("cursor environment could not be planned")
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
			return cancelled_error()
		}
		return timeout_error()
	case .Setup:
		process.wipe_envp(out.envp)
		out.envp = nil
		return {kind = .Process, code = i64(result.err), message = "cursor pipe setup failed"}
	case .Spawn:
		process.wipe_envp(out.envp)
		out.envp = nil
		return {kind = .Process, code = i64(result.err), message = "cursor spawn failed"}
	}
	return {kind = .Internal}
}

// Exactly one release of a spawned child. clean means the leader was reaped
// within budget with no loss.
shutdown :: proc(owner: ^Launch, known: process.Exit_State) -> (err: agent.Agent_Error, clean: bool) {
	result := process.shutdown(&owner.child, known, {grace_ms = GRACE_MS, reap_ms = REAP_MS}, {})
	process.wipe_envp(owner.envp)
	owner.envp = nil
	if result.overrun {
		return {kind = .CloseTimeout, message = "cursor child reap exceeded its budget"}, false
	}
	if result.lost || result.reap_failed || !result.reaped {
		return {kind = .Process, message = "cursor child status unavailable"}, false
	}
	return {}, true
}
