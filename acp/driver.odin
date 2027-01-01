package acp

import "core:mem"
import "core:os"
import "core:fmt"
import "core:sys/posix"
import "../agent"
import "../process"
import "../wire"

Handle :: struct {
 options: ^Options,
 config: agent.Session_Config,
 state: State,
 deadline: u64,
 arena: wire.Wipe_Arena,
 alloc: mem.Allocator,
 cleanup_error: agent.Agent_Error,
}

// Called once the peer has supplied the actual session and request ID.
fit_handoff :: proc(blocks: []string, handoff: ^Handoff, id: u64, session: string, a: mem.Allocator) -> ([]string, bool) {
 if len(blocks) != 2 || handoff == nil || handoff.status != .Frozen { return blocks, true }
 if prompt_size(id, session, blocks[:1]) <= FRAME_LIMIT && prompt_size(id, session, blocks) > FRAME_LIMIT {
  handoff.status = .TooLarge
  return blocks[:1], true
 }
 return blocks, true
}

driver :: proc(options: ^Options) -> agent.Driver {
 return {ctx = rawptr(options), open = open_session, prompt = prompt_turn, close = close_session, images = image_support}
}

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (rawptr, agent.Agent_Error) {
 o := (^Options)(ctx)
 if cancel.requested != nil && cancel.requested(cancel.ctx) { return nil, {kind = .Cancelled} }
 if config.protocol_version != agent.AGENT_PROTOCOL_VERSION { return nil, {kind = .UnsupportedProtocolVersion} }
 if e := validate(o, config, {}); e.kind != .None { return nil, e }
 h, err := new(Handle, scratch)
 if err != nil { return nil, {kind = .OutOfMemory} }
 h.options = o
 h.config = config
 budget := o.turn_ms
 if budget == 0 { budget = 120_000 }
 if budget > 86_400_000 { return nil, {kind = .InvalidParams} }
 h.deadline = process.now_ms() + budget
 wire.wipe_arena_init(&h.arena, scratch)
 h.alloc = wire.wipe_arena_allocator(&h.arena)
 return rawptr(h), {}
}

// Every error of the attempt is judged against the tools it started. This is a
// wrapper because a deferred statement cannot change what is returned.
prompt_turn :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
 ledger: agent.Tool_Ledger
 agent.tool_ledger_init(&ledger, scratch)
 defer agent.tool_ledger_destroy(&ledger)
 result, err = prompt_once(handle, input, attempt, sink, cancel, scratch, &ledger)
 err = agent.tool_ledger_error(&ledger, err)
 if err.kind == .None {
  result.tools = ledger.counts
 }
 return
}

@(private = "file")
prompt_once :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator, ledger: ^agent.Tool_Ledger) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
 h := (^Handle)(handle)
 if h == nil { return {}, {kind = .Internal, message = "invalid ACP prompt state"} }
 // The selection requirement latches before the prompt is marked started.
 if h.config.vendor == .Antigravity && !require_selection(&h.state) { return {}, {kind = .Internal, message = "invalid ACP selection state"} }
 if !start_prompt(&h.state) { return {}, {kind = .Internal, message = "invalid ACP prompt state"} }
 if e := validate(h.options, h.config, input); e.kind != .None { return {}, e }
 if !freeze_handoff(h.options.handoff) { return {}, {kind = .InvalidParams, message = "handoff unavailable"} }
 defer finish_handoff(h.options.handoff, err.kind == .None, unknown_outcome(h.state))
 blocks: [2]string
 blocks[0] = input.prompt
 count := 1
 if h.options.handoff != nil && h.options.handoff.status == .Frozen {
  blocks[1] = h.options.handoff.text
  count = 2
 }
 if stream_cancelled(cancel) { return {}, {kind = .Cancelled} }
 if process.now_ms() >= h.deadline { return {}, timeout_error() }
 root := h.options.scratch_root
 if root == "" { root = os.get_env("TMPDIR", h.alloc) }
 // macOS ends TMPDIR with a slash.
 if len(root) > 1 && root[len(root) - 1] == '/' { root = root[:len(root) - 1] }
 if !process.abs_clean(root) || process.under(root, h.config.working_dir) || process.under(h.config.working_dir, root) { return {}, {kind = .InvalidParams, message = "invalid scratch root"} }
 template := fmt.aprintf("%s/acp-XXXXXX", root, allocator = h.alloc)
 if template == "" { return {}, {kind = .OutOfMemory} }
 template_c, ok := process.to_cstr(template, h.alloc)
 if !ok { return {}, {kind = .OutOfMemory} }
 if posix.mkdtemp(([^]byte)(template_c)) == nil { return {}, {kind = .Transport, message = "private directory unavailable"} }
 private_dir := string(template_c)
 defer {
  if os.remove_all(private_dir) != nil && h.cleanup_error.kind == .None {
   h.cleanup_error = {kind = .Transport, message = "ACP private directory removal failed"}
  }
 }
 home := h.options.conversation_home
 if h.options.conversation.mode == .Ephemeral {
  home = fmt.aprintf("%s/home", private_dir, allocator = h.alloc)
  if home == "" { return {}, {kind = .OutOfMemory} }
  if os.make_directory(home) != nil { return {}, {kind = .Transport, message = "private home setup failed"} }
 }
 if sink.protect != nil && !sink.protect(sink.ctx, home) { return {}, {kind = .OutOfMemory} }
 tmp := fmt.aprintf("%s/tmp", private_dir, allocator = h.alloc)
 tmpdir := fmt.aprintf("%s/tmpdir", private_dir, allocator = h.alloc)
 if tmp == "" || tmpdir == "" { return {}, {kind = .OutOfMemory} }
 if os.make_directory(tmp) != nil || os.make_directory(tmpdir) != nil { return {}, {kind = .Transport, message = "private directory setup failed"} }
 owner: Launch
 if e := launch(&owner, h.options, h.config, input, home, tmp, tmpdir, cancel, h.deadline, h.alloc); e.kind != .None { return {}, e }
 grace := h.options.grace_ms
 reap := h.options.reap_ms
 if grace == 0 { grace = 500 }
 if reap == 0 { reap = 2000 }
 grace = min(grace, u64(500))
 reap = min(reap, u64(2000))
 stream, alloc_err := new(Stream, h.alloc)
 if alloc_err != nil {
  primary := agent.Agent_Error{kind = .OutOfMemory}
  record_cleanup_error(h, &primary, shutdown(&owner, {}, grace, reap))
  return {}, primary
 }
 // lifetime: owner is local and remains live through exchange and shutdown.
 stream.owner = &owner
 if h.config.access != .Locked { stream.read_limit, stream.frame_limit = TOOL_STREAM_LIMIT, TOOL_FRAME_COUNT_LIMIT }
 result, err = exchange(stream, &h.state, h.config, h.options, blocks[:count], h.deadline, sink, cancel, h.alloc, ledger, input.images)
 if err.kind != .None {
  if h.state.required && !h.state.selected { _ = record_selection(&h.state, false) }
  if stream.loading_history && !h.state.exposed && err.kind == .Protocol && stream_over_limit(stream) {
   err = conversation_refusal(.Resume, err)
  }
  err.unknown_outcome = unknown_outcome(h.state)
  _ = abort_prompt(&h.state)
 }
 cleanup := shutdown(&owner, {}, grace, reap)
 record_cleanup_error(h, &err, cleanup)
 if err.kind != .None { return {}, err }
 return result, err
}

record_cleanup_error :: proc(h: ^Handle, turn_error: ^agent.Agent_Error, cleanup: agent.Agent_Error) {
 if cleanup.kind == .None { return }
 if turn_error.kind == .None { turn_error^ = cleanup } else { h.cleanup_error = cleanup }
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
 h := (^Handle)(handle)
 if h == nil || h.state.closed { return {kind = .Internal, message = "invalid ACP session"} }
 _ = close_state(&h.state)
 cleanup := h.cleanup_error
 wire.wipe_arena_destroy(&h.arena)
 return cleanup
}
