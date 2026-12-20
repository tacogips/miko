package main
import "core:os"
import "core:c"
import "core:sys/posix"
foreign import libc "system:c"
@(default_calling_convention="c") foreign libc {
 setenv :: proc(name, value: cstring, overwrite: c.int) -> c.int ---
 waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
}
import "core:mem"
import "core:fmt"
import a "../../../agent"
import acp "../../../acp"

// Count open descriptors around public launches, including their error paths.
open_descriptors :: proc() -> int {
 count := 0
 for fd in 0..<1024 { if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(1)) >= 0 { count += 1 } }
 return count
}
assert_reaped :: proc(before: int) {
 assert(open_descriptors() == before)
 status: c.int
 // No fixture leader should remain waitable or running after run_turn returns.
 assert(waitpid(-1, &status, 1) == -1)
}

late_event :: proc(ctx: rawptr, event: a.Event) -> bool {
 if event.text == "late" { (^int)(ctx)^ += 1 }
 return true
}
foreign_event :: proc(ctx: rawptr, event: a.Event) -> bool {
 if event.text == "bad" { (^int)(ctx)^ += 1 }
 return true
}
cancel_now :: proc(ctx: rawptr) -> bool { return true }
Peer_Cancel :: struct { ready, proceed: string, requested: bool }
cancel_when_ready :: proc(ctx: rawptr) -> bool {
 state := (^Peer_Cancel)(ctx)
 if state.requested { return true }
 if !os.exists(state.ready) { return false }
 assert(os.write_entire_file(state.proceed, "") == nil)
 state.requested = true
 return true
}
count_denied :: proc(ctx: rawptr, event: a.Event) -> bool {
 if event.kind == .PermissionDenied { (^int)(ctx)^ += 1 }
 return true
}

Replacement_Events :: struct { snapshot, usage: bool }
record_replacement :: proc(ctx: rawptr, event: a.Event) -> bool {
 r := (^Replacement_Events)(ctx)
 if event.kind == .ResponseSnapshot && event.text == "new" { r.snapshot = true }
 if event.kind == .Usage && event.usage.input_tokens == 7 && event.usage.output_tokens == 3 && event.usage.context_used == 42 && event.usage.context_window == 100 { r.usage = true }
 return true
}

Terminal_Events :: struct { answer, usage: int }
record_terminal_only :: proc(ctx: rawptr, event: a.Event) -> bool {
 r := (^Terminal_Events)(ctx)
 if event.kind == .ResponseSnapshot && event.text == "Authoritative answer" { r.answer += 1 }
 if event.kind == .Usage && event.usage.input_tokens == 4 && event.usage.output_tokens == 2 { r.usage += 1 }
 return true
}

Fail_Allocator :: struct { backing: mem.Allocator, fail: bool }
fail_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Fail_Allocator)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if f.fail { return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
fail_after_event :: proc(ctx: rawptr, event: a.Event) -> bool {
 (^Fail_Allocator)(ctx).fail = true
 return true
}

Held_Observer :: struct {
 in_prompt, returned: bool,
 during, thinking, count, bytes: int,
 prompt_err: a.Agent_Error,
}
held_observer: ^Held_Observer
held_real_prompt: a.Prompt_Proc
held_prompt :: proc(handle: rawptr, input: a.Turn_Input, attempt: u32, sink: a.Event_Sink, cancel: a.Cancel, scratch: mem.Allocator) -> (result: a.Turn_Result, err: a.Agent_Error) {
 held_observer.in_prompt = true
 result, err = held_real_prompt(handle, input, attempt, sink, cancel, scratch)
 held_observer.prompt_err = err
 held_observer.in_prompt = false
 held_observer.returned = true
 return
}
held_prefix_event :: proc(ctx: rawptr, event: a.Event) -> bool {
 o := (^Held_Observer)(ctx)
 if event.kind == .ThinkingDelta { o.thinking += 1 }
 if event.kind == .TextDelta || event.kind == .ResponseSnapshot {
  if o.in_prompt || !o.returned { o.during += 1 }
  if o.count == 0 {
   assert(event.kind == .TextDelta && len(event.text) == 900000)
   for c in event.text { assert(c == 'x') }
  } else {
   assert(event.kind == .ResponseSnapshot && len(event.text) == 900001)
   assert(o.count <= 8)
   for c in event.text[:900000] { assert(c == 'x') }
   assert(event.text[900000] == u8('0' + o.count - 1))
  }
  o.count += 1
  o.bytes += len(event.text)
 }
 return true
}

main :: proc() {
 assert(len(os.args) == 3)
 assert(setenv("RIELA_TEST_CANARY", "synthetic-parent-secret", 1) == 0)
 for vendor in ([]a.Vendor{.CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp}) {
  for version in ([]u32{1, 2}) {
   options := acp.Options{wire_version=version, turn_ms=3000}
   cfg := a.default_config(vendor)
   cfg.executable = os.args[1]
   cfg.working_dir = os.args[2]
   prompt := "hello"
   if vendor == .OpenCodeAcp { prompt = "opencode-default"; cfg.model = "opencode" }
   out := a.run_turn(acp.driver(&options), cfg, {prompt=prompt}, {}, {}, context.allocator)
   assert(out.err.kind == .None && out.close_error.kind == .None)
   assert(out.result.result_text == "Hello" && out.result.vendor_session_id == "fixture")
   a.free_outcome(&out, context.allocator)
  }
 }
 for model in ([]string{"", "opencode"}) {
  for version in ([]u32{1, 2}) {
   opts := acp.Options{wire_version=version, turn_ms=3000}
   config := a.default_config(.OpenCodeAcp)
   config.executable = os.args[1]; config.working_dir = os.args[2]; config.model = model
   result := a.run_turn(acp.driver(&opts), config, {prompt="opencode-default"}, {}, {}, context.allocator)
   assert(result.err.kind == .None && result.result.result_text == "Hello")
   a.free_outcome(&result, context.allocator)
  }
 }
 for peer in ([]string{"v1-only", "bad-version"}) {
  opts := acp.Options{wire_version=2, turn_ms=3000}
  config := a.default_config(.KiroAcp)
  config.executable = os.args[1]; config.working_dir = os.args[2]
  config.arguments = []string{"--agent", peer}
  fds := open_descriptors()
  result := a.run_turn(acp.driver(&opts), config, {prompt="hello"}, {}, {}, context.allocator)
  if peer == "v1-only" { assert(result.err.kind == .None && result.result.result_text == "Hello") } else { assert(result.err.kind == .UnsupportedProtocolVersion && !result.err.unknown_outcome) }
  assert(result.attempts == 1 && result.close_error.kind == .None)
  assert_reaped(fds)
  a.free_outcome(&result, context.allocator)
 }
 for vendor in ([]a.Vendor{.CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp}) {
  options := acp.Options{wire_version=1, turn_ms=3000, model_grant="test-model"}
  cfg := a.default_config(vendor)
  cfg.executable = os.args[1]
  cfg.working_dir = os.args[2]
  cfg.model = "test-model"
  prompt := "model-check"
  if vendor == .OpenCodeAcp { prompt = "model-check-opencode" }
  if vendor == .MuseAcp { prompt = "model-check-muse" }
  if vendor == .KiroAcp { prompt = "model-check-kiro"; cfg.arguments = []string{"--agent", "test-agent"} }
  selected := a.run_turn(acp.driver(&options), cfg, {prompt=prompt}, {}, {}, context.allocator)
  assert(selected.err.kind == .None && selected.result.result_text == "Hello")
  a.free_outcome(&selected, context.allocator)
 }
 reject_options := acp.Options{wire_version=1, turn_ms=3000, model_grant="rejected-model"}
 reject_cfg := a.default_config(.CursorAcp)
 reject_cfg.executable = os.args[1]
 reject_cfg.working_dir = os.args[2]
 reject_cfg.model = "rejected-model"
 model_denied := a.run_turn(acp.driver(&reject_options), reject_cfg, {prompt="model-check"}, {}, {}, context.allocator)
 assert(model_denied.err.kind != .None && !model_denied.err.unknown_outcome)
 a.free_outcome(&model_denied, context.allocator)
 // The held-prefix case deliberately processes several megabytes through the
 // redaction queue; leave time for the event limit to be the deciding boundary.
 options_v2 := acp.Options{wire_version=2, turn_ms=30000}
 cfg_v2 := a.default_config(.CursorAcp)
 cfg_v2.executable = os.args[1]
 cfg_v2.working_dir = os.args[2]
 observer: Held_Observer
 held_observer = &observer
 d := acp.driver(&options_v2)
 held_real_prompt = d.prompt
 d.prompt = held_prompt
 held_prefix_fds := open_descriptors()
 held_prefix := a.run_turn(d, cfg_v2, {prompt="held_prefix"}, {ctx=&observer, emit=held_prefix_event}, {}, context.allocator)
 assert(held_prefix.err.kind == .Transport)
 assert(held_prefix.err.code == 1)
 assert(held_prefix.err.unknown_outcome)
 assert(observer.returned && observer.during == 0 && observer.thinking == 0)
 assert(observer.prompt_err.kind == .Transport && observer.prompt_err.code == 1 && observer.prompt_err.unknown_outcome)
 assert(observer.count == 9 && observer.bytes == 900000 + 8*900001)
 assert(held_prefix.attempts == 1)
 assert(held_prefix.close_error.kind == .None)
 assert_reaped(held_prefix_fds)
 a.free_outcome(&held_prefix, context.allocator)
 events: Replacement_Events
 replacement := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="replace"}, {ctx=&events, emit=record_replacement}, {}, context.allocator)
 assert(replacement.err.kind == .None && replacement.result.result_text == "new")
 assert(events.snapshot && events.usage)
 assert(replacement.result.usage.input_tokens == 7 && replacement.result.usage.output_tokens == 3 && replacement.result.usage.context_used == 42 && replacement.result.usage.context_window == 100)
 a.free_outcome(&replacement, context.allocator)
 terminal_events: Terminal_Events
 terminal_only := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="terminal_only"}, {ctx=&terminal_events, emit=record_terminal_only}, {}, context.allocator)
 assert(terminal_only.err.kind == .None && terminal_only.result.result_text == "Authoritative answer")
 assert(terminal_only.result.usage.input_tokens == 4 && terminal_only.result.usage.output_tokens == 2)
 assert(terminal_events.answer == 1 && terminal_events.usage == 1)
 a.free_outcome(&terminal_only, context.allocator)
 for reason in ([]string{"end_turn", "refusal"}) {
  empty := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt=reason}, {}, {}, context.allocator)
  assert(empty.err.kind == .None && empty.result.result_text == "" && empty.result.vendor_session_id == "fixture")
  assert(empty.result.stop_reason == reason && empty.result.usage.input_tokens == 4 && empty.result.usage.output_tokens == 2)
  a.free_outcome(&empty, context.allocator)
 }
 for prompt in ([]string{"ack-eof", "idle-error"}) {
  failed := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt=prompt}, {}, {}, context.allocator)
  assert(failed.err.kind != .None && failed.err.unknown_outcome)
  a.free_outcome(&failed, context.allocator)
 }
 failing := Fail_Allocator{backing=context.allocator}
 failing_allocator := mem.Allocator{procedure=fail_allocate, data=&failing}
 oom_fds := open_descriptors()
 oom := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="sink-oom"}, {ctx=&failing, emit=fail_after_event}, {}, failing_allocator)
 assert(oom.err.kind == .OutOfMemory && oom.err.unknown_outcome)
 assert(oom.attempts == 1 && oom.close_error.kind == .None)
 assert_reaped(oom_fds)
 failing.fail = false
 a.free_outcome(&oom, failing_allocator)
 cfg_v2.vendor_session_id = "fixture"
 unauthorized := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="hello"}, {}, {}, context.allocator)
 assert(unauthorized.err.kind == .InvalidParams && !unauthorized.err.unknown_outcome)
 a.free_outcome(&unauthorized, context.allocator)
 cfg_v2.session_reuse = true
 loaded := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="load-check"}, {}, {}, context.allocator)
 assert(loaded.err.kind == .None && loaded.result.vendor_session_id == "fixture" && loaded.result.result_text == "Hello")
 a.free_outcome(&loaded, context.allocator)
 cfg_v2.vendor_session_id = "fixture-denied"
 peer_denied := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="load-check"}, {}, {}, context.allocator)
 assert(peer_denied.err.kind != .None && !peer_denied.err.unknown_outcome)
 a.free_outcome(&peer_denied, context.allocator)
 no_load_cfg := a.default_config(.KiroAcp)
 no_load_cfg.executable = os.args[1]
 no_load_cfg.working_dir = os.args[2]
 no_load_cfg.arguments = []string{"--agent", "no-load"}
 no_load_cfg.vendor_session_id = "fixture"
 no_load_cfg.session_reuse = true
 no_load_fds := open_descriptors()
 no_load := a.run_turn(acp.driver(&options_v2), no_load_cfg, {prompt="load-check"}, {}, {}, context.allocator)
 assert(no_load.err.kind == .UnsupportedCapability && !no_load.err.unknown_outcome)
 assert(no_load.attempts == 1 && no_load.close_error.kind == .None)
 assert_reaped(no_load_fds)
 a.free_outcome(&no_load, context.allocator)
 cfg_v2.vendor_session_id = "fixture"
 handoff := acp.Handoff{text="handoff-marker"}
 options_v2.handoff = &handoff
 handed := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt="handoff-case"}, {}, {}, context.allocator)
 assert(handed.err.kind == .None && handoff.status == .Delivered)
 a.free_outcome(&handed, context.allocator)
 overflow_base := make([]u8, 1024*1024-1000)
 for i in 0..<len(overflow_base) { overflow_base[i] = 'a' }
 overflow_prefix: string = "overflow-case:"
 copy(overflow_base[:], transmute([]u8)overflow_prefix)
 overflow_text := make([]u8, 2000)
 for i in 0..<len(overflow_text) { overflow_text[i] = 'b' }
 overflow_handoff := acp.Handoff{text=string(overflow_text)}
 options_v2.handoff = &overflow_handoff
 overflow_fds := open_descriptors()
 overflow := a.run_turn(acp.driver(&options_v2), cfg_v2, {prompt=string(overflow_base)}, {}, {}, context.allocator)
 assert(overflow.err.kind == .None && overflow_handoff.status == .TooLarge && overflow.result.result_text == "Hello")
 assert(overflow.attempts == 1 && overflow.close_error.kind == .None)
 assert_reaped(overflow_fds)
 a.free_outcome(&overflow, context.allocator)
 delete(overflow_base)
 delete(overflow_text)
 options := acp.Options{wire_version=1, turn_ms=3000}
 cfg := a.default_config(.CursorAcp)
 cfg.executable = os.args[1]
 cfg.working_dir = os.args[2]
 oversized_model := make([]u8, 4097)
 for i in 0..<len(oversized_model) { oversized_model[i] = 'm' }
 cfg.model = string(oversized_model)
 rejected_model := a.run_turn(acp.driver(&options), cfg, {prompt="hello"}, {}, {}, context.allocator)
 assert(rejected_model.err.kind == .InvalidParams && !rejected_model.err.unknown_outcome)
 a.free_outcome(&rejected_model, context.allocator)
 cfg.model = ""
 // An arena-backed ambient allocator must not retain decoded notification trees.
 {
  arena: mem.Dynamic_Arena
  mem.dynamic_arena_init(&arena)
  defer mem.dynamic_arena_destroy(&arena)
  context.allocator = mem.dynamic_arena_allocator(&arena)
  before := open_descriptors()
  flood := a.run_turn(acp.driver(&options), cfg, {prompt="structured-flood"}, {}, {}, context.allocator)
  assert(flood.err.kind == .None)
  assert_reaped(before)
  assert(len(arena.used_blocks) * arena.block_size < 16 * 1024 * 1024)
  assert(len(arena.out_band_allocations) < 20)
  a.free_outcome(&flood, context.allocator)
 }
 delete(oversized_model)
 large := make([]u8, 200000)
 for i in 0..<len(large) { large[i] = 'a' }
 prefix: string = "duplex-case:"
 copy(large[:], transmute([]u8)prefix)
 duplex := a.run_turn(acp.driver(&options), cfg, {prompt=string(large)}, {}, {}, context.allocator)
 assert(duplex.err.kind == .None && duplex.attempts == 1 && len(duplex.result.result_text) == 70005)
 a.free_outcome(&duplex, context.allocator)
 stall_prefix: string = "stall-writer:"
 copy(large[:], transmute([]u8)stall_prefix)
 stalled_write_options := acp.Options{wire_version=1, turn_ms=200, grace_ms=100, reap_ms=1000}
 stalled_write_fds := open_descriptors()
 stalled_write := a.run_turn(acp.driver(&stalled_write_options), cfg, {prompt=string(large)}, {}, {}, context.allocator)
 assert(stalled_write.err.kind == .Transport && stalled_write.err.code == acp.TIMEOUT_CODE)
 assert(stalled_write.err.unknown_outcome && stalled_write.attempts == 1 && stalled_write.close_error.kind == .None)
 assert_reaped(stalled_write_fds)
 a.free_outcome(&stalled_write, context.allocator)
 // The peer confirms the wire boundary before the cancellation is requested.
 cancel_options := acp.Options{wire_version=1, turn_ms=3000, grace_ms=1000, reap_ms=1000}
 cfg.retry.max_attempts = 3
 for name in ([]string{"partial", "complete"}) {
  ready := fmt.aprintf("%s/%s.ready", os.args[2], name)
  proceed := fmt.aprintf("%s/%s.proceed", os.args[2], name)
  observed := fmt.aprintf("%s/%s.observed", os.args[2], name)
  assert(!os.exists(ready) && !os.exists(proceed) && !os.exists(observed))
  state := Peer_Cancel{ready=ready, proceed=proceed}
  prompt := "cancel-complete:"
  if name == "partial" {
   partial_prefix: string = "cancel-partial:"
   copy(large[:], transmute([]u8)partial_prefix)
   prompt = string(large)
  }
  before := open_descriptors()
  result := a.run_turn(acp.driver(&cancel_options), cfg, {prompt=prompt}, {}, {ctx=&state, requested=cancel_when_ready}, context.allocator)
  assert(state.requested && result.err.kind == .Cancelled && result.err.unknown_outcome)
  assert(result.attempts == 1 && result.close_error.kind == .None)
  assert_reaped(before)
  proof, read_err := os.read_entire_file(observed, context.allocator)
  assert(read_err == nil && string(proof) == name)
  delete(proof)
  a.free_outcome(&result, context.allocator)
  delete(ready); delete(proceed); delete(observed)
 }
 delete(large)
 split_utf := a.run_turn(acp.driver(&options), cfg, {prompt="split-utf"}, {}, {}, context.allocator)
 assert(split_utf.err.kind == .None && split_utf.result.result_text == "€")
 a.free_outcome(&split_utf, context.allocator)
 mid_frame := a.run_turn(acp.driver(&options), cfg, {prompt="mid-frame-eof"}, {}, {}, context.allocator)
 assert(mid_frame.err.kind != .None && mid_frame.err.unknown_outcome)
 a.free_outcome(&mid_frame, context.allocator)
 late_count := 0
 late := a.run_turn(acp.driver(&options), cfg, {prompt="late-update"}, {ctx=&late_count, emit=late_event}, {}, context.allocator)
 assert(late.err.kind == .None && late.result.stop_reason == "end_turn" && late.result.result_text != "late" && late_count == 0)
 a.free_outcome(&late, context.allocator)
 tail := a.run_turn(acp.driver(&options), cfg, {prompt="tail-eof"}, {}, {}, context.allocator)
 assert(tail.err.kind == .None && tail.result.result_text == "")
 a.free_outcome(&tail, context.allocator)
 duplicate := a.run_turn(acp.driver(&options), cfg, {prompt="duplicate"}, {}, {}, context.allocator)
 assert(duplicate.err.kind == .Protocol && duplicate.err.unknown_outcome)
 a.free_outcome(&duplicate, context.allocator)
 combined_denied := 0
 combined := a.run_turn(acp.driver(&options), cfg, {prompt="permission-combined"}, {ctx=&combined_denied, emit=count_denied}, {}, context.allocator)
 assert(combined.err.kind == .None && combined.close_error.kind == .None && combined_denied == 1)
 a.free_outcome(&combined, context.allocator)
 interleaved_denied := 0
 interleaved := a.run_turn(acp.driver(&options), cfg, {prompt="permission-interleaved"}, {ctx=&interleaved_denied, emit=count_denied}, {}, context.allocator)
 assert(interleaved.err.kind == .None && interleaved.close_error.kind == .None && interleaved.result.vendor_session_id == "fixture")
 assert(interleaved_denied == 1)
 a.free_outcome(&interleaved, context.allocator)
 denied := 0
 calls := a.run_turn(acp.driver(&options), cfg, {prompt="peer-calls"}, {ctx=&denied, emit=count_denied}, {}, context.allocator)
 assert(calls.err.kind == .None && calls.close_error.kind == .None && calls.result.result_text == "Hello")
 assert(denied == 1)
 a.free_outcome(&calls, context.allocator)
 for prompt in ([]string{"wrong-id", "wrong-session", "peer-error"}) {
  foreign_count := 0
  out := a.run_turn(acp.driver(&options), cfg, {prompt=prompt}, {ctx=&foreign_count, emit=foreign_event}, {}, context.allocator)
  assert(out.err.kind == .Protocol && out.err.unknown_outcome)
  assert(foreign_count == 0 && out.result.result_text == "")
  assert(out.attempts == 1 && out.close_error.kind == .None)
  a.free_outcome(&out, context.allocator)
 }
 Timeout := acp.TIMEOUT_CODE
 stalled_options := acp.Options{wire_version=1, turn_ms=200, grace_ms=100, reap_ms=1000}
 stalled_fds := open_descriptors()
 stalled := a.run_turn(acp.driver(&stalled_options), cfg, {prompt="stall-reader"}, {}, {}, context.allocator)
 assert(stalled.err.kind == .Transport && stalled.err.code == Timeout)
 assert(stalled.err.unknown_outcome && stalled.attempts == 1 && stalled.close_error.kind == .None)
 assert_reaped(stalled_fds)
 a.free_outcome(&stalled, context.allocator)
 eof_fds := open_descriptors()
 eof := a.run_turn(acp.driver(&options), cfg, {prompt="eof"}, {}, {}, context.allocator)
 assert(eof.err.kind != .None && eof.err.unknown_outcome)
 assert(eof.attempts == 1 && eof.close_error.kind == .None)
 assert_reaped(eof_fds)
 a.free_outcome(&eof, context.allocator)
 unsupported := a.run_turn(acp.driver(&options), cfg, {prompt="unsupported-output"}, {}, {}, context.allocator)
 assert(unsupported.err.kind == .UnsupportedCapability && unsupported.err.unknown_outcome)
 assert(unsupported.attempts == 1 && unsupported.close_error.kind == .None)
 a.free_outcome(&unsupported, context.allocator)
 cancelled := a.run_turn(acp.driver(&options), cfg, {prompt="hello"}, {}, {requested=cancel_now}, context.allocator)
 assert(cancelled.err.kind == .Cancelled && !cancelled.err.unknown_outcome)
 a.free_outcome(&cancelled, context.allocator)
}
