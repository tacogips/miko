package acp

import "core:strings"
import "core:mem"
import "../agent"
import "../wire"

OUTPUT_LIMIT :: 1024 * 1024
MESSAGE_LIMIT :: 1024
MESSAGE_ID_LIMIT :: 1024
EVENT_LIMIT :: 8 * 1024 * 1024

Output_Message :: struct { id: string, size: int }
Output_State :: struct {
 allocator: mem.Allocator,
 messages: [dynamic]Output_Message,
 text: string,
 buffer: []byte,
 event_bytes: u64,
 allocation_bytes: u64,
 usage: agent.Usage,
 terminal, accepted: bool,
 reason: string,
}

// Allocations belong to the turn allocator and remain valid until its release.
output_text :: proc(s: ^Output_State, id, text: string, whole: bool, sink: agent.Event_Sink) -> agent.Agent_Error {
 return output_update(s, id, text, whole, false, sink)
}

// Replaces all accumulated output with one anonymous message. Prior output is
// kept intact if any preparation step fails.
output_replace :: proc(s: ^Output_State, text: string, sink: agent.Event_Sink) -> agent.Agent_Error {
 return output_update(s, "", text, true, true, sink)
}

// Moves the suffix after the replaced region of one message (offset, old_size)
// to its new position and writes text at insert, in place and without
// allocating a second snapshot. tail_end is the current text length.
@(private)
splice_output :: proc(buffer: []byte, offset, old_size, new_size, tail_end, insert: int, text: string) {
 tail_start := offset + old_size
 if offset + new_size > tail_start {
  for i := tail_end; i > tail_start; i -= 1 { buffer[offset+new_size+i-tail_start-1] = buffer[i-1] }
 } else {
  for i := tail_start; i < tail_end; i += 1 { buffer[offset+new_size+i-tail_start] = buffer[i] }
 }
 copy(buffer[insert:], transmute([]byte)text)
}

output_update :: proc(s: ^Output_State, id, text: string, whole, replace: bool, sink: agent.Event_Sink) -> agent.Agent_Error {
 if s.terminal { return {} }
 if len(id) > MESSAGE_ID_LIMIT { return {kind = .Protocol, message = "invalid message ID"} }
 live := s.messages[:]
 current := len(s.text)
 if replace { live = nil; current = 0 }
 index := -1
 for m, i in live { if m.id == id { index = i; break } }
 if index < 0 && len(live) >= MESSAGE_LIMIT { return {kind = .Transport, message = "message limit"} }
 old_size, offset := 0, 0
 for m, i in live {
  if i == index { old_size = m.size; break }
  offset += m.size
 }
 new_size := len(text)
 if !whole { new_size += old_size }
 size := current - old_size + new_size
 if size > OUTPUT_LIMIT { return {kind = .Transport, message = "answer limit"} }
 snapshot := whole || (index >= 0 && index != len(live)-1)
 payload_size := len(text)
 if snapshot { payload_size = size }
 charged, ok := wire.accept_count(s.event_bytes, u64(payload_size), EVENT_LIMIT)
 if !ok { return {kind = .Transport, code = 1, message = "event text limit"} }
 // Stage every allocation from the turn allocator before touching live state.
 // Abandoned staging memory expires with the turn arena.
 next_buffer: []byte
 if size > len(s.buffer) {
  capacity := max(256, len(s.buffer))
  for capacity < size { capacity = min(OUTPUT_LIMIT, capacity * 2) }
  err: mem.Allocator_Error
  next_buffer, err = make([]byte, capacity, s.allocator)
  if err != nil { return {kind = .OutOfMemory} }
  copy(next_buffer, s.buffer[:current])
 }
 id_copy: string
 if index < 0 {
  err: mem.Allocator_Error
  id_copy, err = strings.clone(id, s.allocator)
  if err != nil { return {kind = .OutOfMemory} }
 }
 // The table is always created with the turn allocator and never grows
 // implicitly: append below stays within its capacity.
 next_table: [dynamic]Output_Message
 new_table := false
 if index < 0 {
  have := cap(s.messages)
  if (replace && have == 0) || (!replace && len(s.messages) == have) {
   new_cap := 8
   if have > 0 { new_cap = min(MESSAGE_LIMIT, have * 2) }
   err: mem.Allocator_Error
   next_table, err = make([dynamic]Output_Message, 0, new_cap, s.allocator)
   if err != nil { return {kind = .OutOfMemory} }
   new_table = true
  }
 }
 // Commit.
 if next_buffer != nil {
  s.buffer = next_buffer
  s.allocation_bytes += u64(len(next_buffer))
 }
 if new_table {
  if !replace { append(&next_table, ..s.messages[:]) }
  s.messages = next_table
 } else if replace {
  clear(&s.messages)
 }
 if replace { s.text = "" }
 if index < 0 {
  append(&s.messages, Output_Message{id = id_copy})
  index = len(s.messages)-1
 }
 insert := offset
 if !whole { insert += old_size }
 splice_output(s.buffer, offset, old_size, new_size, len(s.text), insert, text)
 s.messages[index].size = new_size
 s.text = string(s.buffer[:size])
 s.event_bytes = charged
 payload := text
 kind := agent.Event_Kind.TextDelta
 if snapshot { payload = s.text; kind = .ResponseSnapshot }
 if sink.emit != nil && !sink.emit(sink.ctx, {kind = kind, text = payload}) { return {kind = .Cancelled, message = "sink refused"} }
 return {}
}

output_thinking :: proc(s: ^Output_State, text: string, sink: agent.Event_Sink) -> agent.Agent_Error {
 if s.terminal { return {} }
 charged, ok := wire.accept_count(s.event_bytes, u64(len(text)), EVENT_LIMIT)
 if !ok { return {kind = .Transport, code = 1, message = "event text limit"} }
 s.event_bytes = charged
 if sink.emit != nil && !sink.emit(sink.ctx, {kind = .ThinkingDelta, text = text}) { return {kind = .Cancelled, message = "sink refused"} }
 return {}
}

output_usage :: proc(s: ^Output_State, next: agent.Usage, sink: agent.Event_Sink) -> agent.Agent_Error {
 if s.terminal { return {} }
 u := s.usage
 if .Input in next.present { if .Input in u.present && next.input_tokens < u.input_tokens { return {kind = .Protocol, message = "decreasing usage"} }; u.input_tokens = next.input_tokens; u.present += {.Input} }
 if .Output in next.present { if .Output in u.present && next.output_tokens < u.output_tokens { return {kind = .Protocol, message = "decreasing usage"} }; u.output_tokens = next.output_tokens; u.present += {.Output} }
 if .Total in next.present { if .Total in u.present && next.total_tokens < u.total_tokens { return {kind = .Protocol, message = "decreasing usage"} }; u.total_tokens = next.total_tokens; u.present += {.Total} }
 if .Context_Used in next.present { u.context_used = next.context_used; u.present += {.Context_Used} }
 if .Context_Window in next.present { u.context_window = next.context_window; u.present += {.Context_Window} }
 if sink.emit != nil && !sink.emit(sink.ctx, {kind = .Usage, usage = u}) { return {kind = .Cancelled, message = "sink refused"} }
 s.usage = u
 return {}
}

output_finish :: proc(s: ^Output_State, reason: string) -> agent.Agent_Error {
 if s.terminal { return {kind = .Protocol, message = "duplicate terminal"} }
 switch reason {
 case "end_turn": s.reason = "end_turn"
 case "max_tokens": s.reason = "max_tokens"
 case "max_turn_requests": s.reason = "max_turn_requests"
 case "refusal": s.reason = "refusal"
 case "cancelled": return {kind = .Cancelled, message = "peer cancelled"}
 case: return {kind = .Protocol, message = "invalid stop reason"}
 }
 s.terminal = true
 return {}
}

// Whole agent_message blocks replace the accumulated message with the same ID.
output_agent_message :: proc(s: ^Output_State, id, text: string, sink: agent.Event_Sink) -> agent.Agent_Error {
 return output_text(s, id, text, true, sink)
}

output_decode_usage :: proc(s: ^Output_State, value: wire.Json, sink: agent.Event_Sink) -> agent.Agent_Error {
 if value.kind != .Object { return {kind = .Protocol, message = "invalid usage"} }
 u: agent.Usage
 used, has_used, ok_used := wire.json_count(value, "used")
 size, has_size, ok_size := wire.json_count(value, "size")
 if !ok_used || !ok_size { return {kind = .Protocol, message = "invalid usage"} }
 if has_used { u.present += {.Context_Used}; u.context_used = used }
 if has_size { u.present += {.Context_Window}; u.context_window = size }
 spend := value
 meta, has_meta := wire.json_get(value, "_meta")
 if has_meta {
  if meta.kind != .Object { return {kind = .Protocol, message = "invalid usage metadata"} }
  gateway, has_gateway := wire.json_get(meta, "agentGateway")
  if has_gateway {
   if gateway.kind != .Object { return {kind = .Protocol, message = "invalid usage metadata"} }
   spend = gateway
  }
 }
 input, has_input, ok_input := wire.json_count(spend, "inputTokens")
 output, has_output, ok_output := wire.json_count(spend, "outputTokens")
 total, has_total, ok_total := wire.json_count(spend, "totalTokens")
 if !ok_input || !ok_output || !ok_total { return {kind = .Protocol, message = "invalid usage"} }
 if has_input { u.present += {.Input}; u.input_tokens = input }
 if has_output { u.present += {.Output}; u.output_tokens = output }
 if has_total { u.present += {.Total}; u.total_tokens = total }
 if u.present == {} { return {kind = .Protocol, message = "empty usage"} }
 if u == s.usage { return {} }
 return output_usage(s, u, sink)
}
