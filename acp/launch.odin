package acp

import "core:fmt"
import "core:mem"
import "../agent"
import "../process"

// Launch owns the child and the storage used to construct its invocation.
// Its allocator must remain alive through shutdown.
Launch :: struct {
 child: process.Child,
 argv: [6]cstring,
 envp: [^]cstring,
 exe, cwd: cstring,
}

// config_string quotes a valid model for OPENCODE_CONFIG_CONTENT. '{' is written
// as \u007b, the same JSON value, so that a reader which substitutes {env:NAME}
// or {file:PATH} in the raw text finds nothing. Sized exactly, then written once.
config_string :: proc(s: string, a: mem.Allocator) -> (string, bool) {
 n := 2
 for i in 0..<len(s) { n += 6 if s[i] == '{' else 2 if s[i] == '"' || s[i] == '\\' else 1 }
 buf, err := make([]u8, n, a)
 if err != nil { return "", false }
 buf[0] = '"'
 at := 1
 for i in 0..<len(s) {
  switch s[i] {
  case '{': at += copy(buf[at:], `\u007b`)
  case '"', '\\': buf[at], buf[at + 1] = '\\', s[i]; at += 2
  case: buf[at] = s[i]; at += 1
  }
 }
 buf[at] = '"'
 return string(buf), at + 1 == n
}

Launch_Guard :: struct { cancel: agent.Cancel, deadline: u64 }
launch_cancelled :: proc(ctx: rawptr) -> bool {
 g := (^Launch_Guard)(ctx)
 return stream_cancelled(g.cancel) || process.now_ms() >= g.deadline
}

// home and tmp are caller-provisioned private directories beneath the workspace.
launch :: proc(out: ^Launch, o: ^Options, c: agent.Session_Config, input: agent.Turn_Input, home, tmp, tmpdir: string, cancel: agent.Cancel, deadline: u64, a: mem.Allocator) -> agent.Agent_Error {
 if out == nil { return {kind = .InvalidParams, message = "missing launch owner"} }
 process.child_init(&out.child)
 if cancel.requested != nil && cancel.requested(cancel.ctx) { return {kind = .Cancelled, message = "cancelled"} }
 if process.now_ms() >= deadline { return timeout_error() }
 if e := validate(o, c, input); e.kind != .None { return e }
 if !process.abs_clean(c.executable) || !process.abs_clean(c.working_dir) || !process.abs_clean(home) || !process.abs_clean(tmp) || !process.abs_clean(tmpdir) || home == tmp || home == tmpdir || tmp == tmpdir || home == c.working_dir || tmp == c.working_dir || tmpdir == c.working_dir {
  return {kind = .InvalidParams, message = "invalid private paths"}
 }
 out.exe, _ = process.to_cstr(c.executable, a)
 out.cwd, _ = process.to_cstr(c.working_dir, a)
 if out.exe == nil || out.cwd == nil { return {kind = .OutOfMemory} }
 if !process.is_regular_executable(out.exe) || !process.is_searchable_dir(out.cwd) { return {kind = .InvalidParams, message = "executable or working directory unavailable"} }
 if o.conversation.mode != .Ephemeral {
  home_c, ok := process.to_cstr(home, a)
  if !ok { return {kind = .OutOfMemory} }
  if !process.is_searchable_dir(home_c) { return {kind = .InvalidParams, message = "ACP conversation home unavailable"} }
 }
 out.argv[0] = out.exe
 out.argv[1] = "acp"
 n := 2
 concrete := !default_model(c.vendor, c.model, o.literal_model)
 if c.vendor == .KiroAcp && len(c.arguments) == 2 {
  out.argv[n] = "--agent"; n += 1
  out.argv[n], _ = process.to_cstr(c.arguments[1], a); n += 1
  if out.argv[n-1] == nil { return {kind = .OutOfMemory} }
 }
 if c.vendor == .MuseAcp && concrete {
  out.argv[n] = "--model"; n += 1
  out.argv[n], _ = process.to_cstr(c.model, a); n += 1
  if out.argv[n-1] == nil { return {kind = .OutOfMemory} }
 }
 entries := [4]agent.Env_Entry{{"HOME", home}, {"TMP", tmp}, {"TMPDIR", tmpdir}, {}}
 count := 3
 if c.vendor == .OpenCodeAcp {
  config := `{"share":"disabled","autoupdate":false,"permission":{"*":"ask","edit":"ask","bash":"ask","webfetch":"ask"}`
  if c.access == .DangerFullAccess { config = `{"share":"disabled","autoupdate":false,"permission":{"*":"allow"}` }
  if concrete {
   encoded, encoded_ok := config_string(c.model, a)
   if !encoded_ok { return {kind = .OutOfMemory} }
   config = fmt.aprintf(`%s,"model":%s,"small_model":%s`, config, encoded, encoded, allocator = a)
  }
  config = fmt.aprintf("%s}", config, allocator = a)
  entries[3] = {"OPENCODE_CONFIG_CONTENT", config}; count = 4
 }
 names := [4]string{"HOME", "TMP", "TMPDIR", "OPENCODE_CONFIG_CONTENT"}
 plan, ok := process.plan_env(names[:count], entries[:count], entries[:0])
 if !ok || plan.bytes > process.ARG_ENV_BYTES_LIMIT { return {kind = .InvalidParams, message = "environment too large"} }
 out.envp, ok = process.build_envp(&plan, a)
 if !ok { return {kind = .OutOfMemory} }
 guard := Launch_Guard{cancel, deadline}
 result := process.launch(&out.child, {exe = out.exe, cwd = out.cwd, argv = raw_data(out.argv[:]), envp = out.envp}, launch_cancelled, &guard)
 switch result.stage {
 case .None: return {}
 case .Cancelled: process.wipe_envp(out.envp); if stream_cancelled(cancel) { return {kind = .Cancelled, message = "cancelled"} }; return timeout_error()
 case .Setup: process.wipe_envp(out.envp); return {kind = .Transport, code = i64(result.err), message = "pipe setup failed"}
 case .Spawn: process.wipe_envp(out.envp); return {kind = .Process, code = i64(result.err), message = "child spawn failed"}
 }
 return {kind = .Internal}
}

shutdown :: proc(owner: ^Launch, known: process.Exit_State, grace_ms, reap_ms: u64) -> agent.Agent_Error {
 if owner == nil { return {kind = .InvalidParams} }
 result := process.shutdown(&owner.child, known, {grace_ms = grace_ms, reap_ms = reap_ms}, {})
 process.wipe_envp(owner.envp)
 owner.envp = nil
 if result.overrun { return {kind = .CloseTimeout, message = "child reap exceeded its budget"} }
 if result.lost || result.reap_failed || !result.reaped { return {kind = .Transport, message = "child status unavailable"} }
 return {}
}
