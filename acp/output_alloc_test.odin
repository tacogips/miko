package acp

import "core:mem"
import "core:testing"
import "../agent"

// Turn allocator with independent backing that can fail one chosen allocation.
Turn_Fault :: struct {
 arena: mem.Arena,
 calls, fail_at: int,
 fired: bool,
}

turn_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Turn_Fault)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  f.calls += 1
  if f.calls == f.fail_at { f.fired = true; return nil, .Out_Of_Memory }
 }
 return mem.arena_allocator_proc(&f.arena, mode, size, alignment, old, old_size, loc)
}

Event_Log :: struct {
 count, refuse_at: int,
 kinds: [64]agent.Event_Kind,
 texts: [64]string,
}

log_emit :: proc(ctx: rawptr, e: agent.Event) -> bool {
 l := (^Event_Log)(ctx)
 if l.count < len(l.kinds) { l.kinds[l.count] = e.kind; l.texts[l.count] = e.text }
 l.count += 1
 return l.refuse_at == 0 || l.count < l.refuse_at
}

Alloc_Fixture :: struct {
 fault: Turn_Fault,
 turn: mem.Allocator,
 track: mem.Tracking_Allocator,
 outer: mem.Allocator,
 backing: []byte,
}

fixture_begin :: proc(f: ^Alloc_Fixture) {
 f.outer = context.allocator
 f.backing, _ = make([]byte, 1 << 20, f.outer)
 mem.arena_init(&f.fault.arena, f.backing)
 f.turn = mem.Allocator{procedure = turn_fault_proc, data = &f.fault}
 mem.tracking_allocator_init(&f.track, f.outer)
}

// Ambient allocations (context.allocator inside the fixture) must be zero.
fixture_end :: proc(t: ^testing.T, f: ^Alloc_Fixture) {
 testing.expect_value(t, len(f.track.allocation_map), 0)
 testing.expect_value(t, f.track.total_allocation_count, i64(0))
 testing.expect_value(t, len(f.track.bad_free_array), 0)
 mem.tracking_allocator_destroy(&f.track)
 delete(f.backing, f.outer)
}

id_name :: proc(buf: []byte, i: int) -> string {
 buf[0] = 'm'; buf[1] = u8('a' + i / 26); buf[2] = u8('a' + i % 26)
 return string(buf[:3])
}

@(test)
output_table_uses_turn_allocator_through_growth :: proc(t: ^testing.T) {
 f: Alloc_Fixture
 fixture_begin(&f)
 log: Event_Log
 sink := agent.Event_Sink{ctx = &log, emit = log_emit}
 {
  context.allocator = mem.tracking_allocator(&f.track)
  s := Output_State{allocator = f.turn}
  name: [3]byte
  for i in 0..<20 {
   testing.expect_value(t, output_text(&s, id_name(name[:], i), "x", false, sink).kind, agent.Error_Kind.None)
   testing.expect(t, s.messages.allocator.procedure == turn_fault_proc)
   testing.expect(t, s.messages.allocator.data == rawptr(&f.fault))
  }
  testing.expect_value(t, cap(s.messages), 32)
  testing.expect_value(t, len(s.text), 20)
  testing.expect_value(t, log.count, 20)
  testing.expect_value(t, output_finish(&s, "end_turn").kind, agent.Error_Kind.None)
 }
 fixture_end(t, &f)
}

@(test)
output_sink_refusal_keeps_turn_ownership :: proc(t: ^testing.T) {
 for refuse_at in ([]int{1, 9}) {
  f: Alloc_Fixture
  fixture_begin(&f)
  log := Event_Log{refuse_at = refuse_at}
  sink := agent.Event_Sink{ctx = &log, emit = log_emit}
  {
   context.allocator = mem.tracking_allocator(&f.track)
   s := Output_State{allocator = f.turn}
   name: [3]byte
   stopped := agent.Error_Kind.None
   for i in 0..<10 {
    e := output_text(&s, id_name(name[:], i), "x", false, sink)
    if e.kind != .None { stopped = e.kind; break }
   }
   testing.expect_value(t, stopped, agent.Error_Kind.Cancelled)
   testing.expect_value(t, log.count, refuse_at)
   testing.expect_value(t, len(s.text), refuse_at)
   testing.expect(t, s.messages.allocator.data == rawptr(&f.fault))
   testing.expect(t, !s.terminal)
  }
  fixture_end(t, &f)
 }
}

@(test)
output_v2_replacement_uses_turn_allocator :: proc(t: ^testing.T) {
 f: Alloc_Fixture
 fixture_begin(&f)
 log: Event_Log
 sink := agent.Event_Sink{ctx = &log, emit = log_emit}
 {
  context.allocator = mem.tracking_allocator(&f.track)
  s := Output_State{allocator = f.turn}
  output_text(&s, "a", "one", false, sink)
  output_text(&s, "b", "two", false, sink)
  testing.expect_value(t, output_replace(&s, "final", sink).kind, agent.Error_Kind.None)
  testing.expect_value(t, s.text, "final")
  testing.expect_value(t, len(s.messages), 1)
  testing.expect(t, s.messages.allocator.data == rawptr(&f.fault))
  testing.expect_value(t, log.kinds[2], agent.Event_Kind.ResponseSnapshot)
  testing.expect_value(t, log.texts[2], "final")
  // Replacement from empty state allocates the table from the turn too.
  s2 := Output_State{allocator = f.turn}
  testing.expect_value(t, output_replace(&s2, "only", sink).kind, agent.Error_Kind.None)
  testing.expect(t, s2.messages.allocator.data == rawptr(&f.fault))
 }
 fixture_end(t, &f)
}

// stage: 0 first insertion (buffer, id, table), 1 table growth, 2 buffer growth.
@(test)
output_allocation_failures_are_atomic :: proc(t: ^testing.T) {
 Case :: struct { stage, fail_at: int }
 cases := []Case{{0, 1}, {0, 2}, {0, 3}, {1, 1}, {1, 2}, {2, 1}}
 for c in cases {
  f: Alloc_Fixture
  fixture_begin(&f)
  log: Event_Log
  sink := agent.Event_Sink{ctx = &log, emit = log_emit}
  {
   context.allocator = mem.tracking_allocator(&f.track)
   s := Output_State{allocator = f.turn}
   ref := Output_State{allocator = f.turn}
   name: [3]byte
   next_id, next_text := "zz", "y"
   switch c.stage {
   case 1:
    for i in 0..<8 { output_text(&s, id_name(name[:], i), "x", false, {}); output_text(&ref, id_name(name[:], i), "x", false, {}) }
   case 2:
    big := string(make([]byte, 250, f.turn))
    output_text(&s, "a", big, false, {}); output_text(&ref, "a", big, false, {})
    next_id, next_text = "a", "0123456789"
   }
   before_text, before_len, before_events, before_alloc := s.text, len(s.messages), s.event_bytes, s.allocation_bytes
   f.fault.calls, f.fault.fail_at, f.fault.fired = 0, c.fail_at, false
   e := output_text(&s, next_id, next_text, false, sink)
   testing.expect(t, f.fault.fired)
   testing.expect_value(t, e.kind, agent.Error_Kind.OutOfMemory)
   testing.expect_value(t, log.count, 0)
   testing.expect_value(t, s.text, before_text)
   testing.expect_value(t, len(s.messages), before_len)
   testing.expect_value(t, s.event_bytes, before_events)
   testing.expect_value(t, s.allocation_bytes, before_alloc)
   // Retry in isolation and compare with the uninterrupted state.
   f.fault.fail_at = 0
   testing.expect_value(t, output_text(&s, next_id, next_text, false, sink).kind, agent.Error_Kind.None)
   testing.expect_value(t, output_text(&ref, next_id, next_text, false, {}).kind, agent.Error_Kind.None)
   testing.expect_value(t, s.text, ref.text)
   testing.expect_value(t, len(s.messages), len(ref.messages))
   testing.expect_value(t, log.count, 1)
  }
  fixture_end(t, &f)
 }
}

@(test)
output_failed_replacement_keeps_prior_output :: proc(t: ^testing.T) {
 f: Alloc_Fixture
 fixture_begin(&f)
 log: Event_Log
 sink := agent.Event_Sink{ctx = &log, emit = log_emit}
 {
  context.allocator = mem.tracking_allocator(&f.track)
  s := Output_State{allocator = f.turn}
  output_text(&s, "a", "one", false, {})
  output_text(&s, "b", "two", false, {})
  longer := string(make([]byte, 400, f.turn))
  events := s.event_bytes
  f.fault.calls, f.fault.fail_at, f.fault.fired = 0, 1, false
  testing.expect_value(t, output_replace(&s, longer, sink).kind, agent.Error_Kind.OutOfMemory)
  testing.expect(t, f.fault.fired)
  testing.expect_value(t, s.text, "onetwo")
  testing.expect_value(t, len(s.messages), 2)
  testing.expect_value(t, s.event_bytes, events)
  testing.expect_value(t, log.count, 0)
 }
 fixture_end(t, &f)
}

@(test)
output_message_limit_and_existing_ids :: proc(t: ^testing.T) {
 f: Alloc_Fixture
 fixture_begin(&f)
 {
  context.allocator = mem.tracking_allocator(&f.track)
  s := Output_State{allocator = f.turn}
  name: [3]byte
  for i in 0..<MESSAGE_LIMIT {
   b := [4]byte{'i', u8('a' + i / 676 % 26), u8('a' + i / 26 % 26), u8('a' + i % 26)}
   testing.expect_value(t, output_text(&s, string(b[:]), "x", false, {}).kind, agent.Error_Kind.None)
  }
  _ = name
  testing.expect_value(t, len(s.messages), MESSAGE_LIMIT)
  testing.expect_value(t, cap(s.messages), MESSAGE_LIMIT)
  testing.expect_value(t, output_text(&s, "iaaa", "y", false, {}).kind, agent.Error_Kind.None)
  before := s.text
  e := output_text(&s, "new", "z", false, {})
  testing.expect_value(t, e.kind, agent.Error_Kind.Transport)
  testing.expect_value(t, s.text, before)
 }
 fixture_end(t, &f)
}
