package acp

import "core:mem"
import "core:c"
import "core:unicode/utf8"
import "../agent"
import "../process"
import "../wire"

// Stream belongs to one Launch. Returned frames remain valid until the next read.
Stream :: struct {
 owner: ^Launch,
 frame: [FRAME_LIMIT]u8,
 length: int,
 input: [STREAM_LIMIT]u8,
 early_end, stale_end: int,
 frame_early, frame_stale: bool,
 pos, end: int,
 read_bytes, written_bytes, frames: int,
 // Zero selects STREAM_LIMIT and FRAME_COUNT_LIMIT.
 read_limit, frame_limit: int,
 image_bytes, kept_bytes: int,
 elide: wire.Elide,
 eliding: bool,
 write_partial, prompt_complete: bool,
 over_limit, loading_history: bool,
 write_hook: proc(^process.Child, []u8) -> (int, process.Io_Status, c.int),
 drain_hook: proc(^Stream) -> agent.Agent_Error,
}

@(private)
stream_over_limit :: proc(s: ^Stream) -> bool {
 return s.over_limit
}

stream_cancelled :: proc(c: agent.Cancel) -> bool {
 return c.requested != nil && c.requested(c.ctx)
}

TIMEOUT_CODE :: i64(-1001)
timeout_error :: proc() -> agent.Agent_Error { return {kind = .Transport, code = TIMEOUT_CODE, message = "ACP deadline exceeded"} }

stream_read_limit :: proc(s: ^Stream) -> int { return s.read_limit != 0 ? s.read_limit : STREAM_LIMIT }
stream_frame_limit :: proc(s: ^Stream) -> int { return s.frame_limit != 0 ? s.frame_limit : FRAME_COUNT_LIMIT }

stream_raw_limit :: proc(s: ^Stream) -> int {
 return stream_read_limit(s) + (agent.IMAGE_ECHO_LIMIT if s.eliding else 0)
}

#assert(TOOL_STREAM_LIMIT + agent.IMAGE_ECHO_LIMIT + STREAM_LIMIT < max(i32))

// deadline is an absolute process.now_ms() deadline.
stream_wait :: proc(s: ^Stream, writing: bool, deadline: u64, cancel: agent.Cancel) -> agent.Agent_Error {
 if stream_cancelled(cancel) { return {kind = .Cancelled} }
 now := process.now_ms()
 if now >= deadline { return timeout_error() }
 ready := process.wait_ready(&s.owner.child, writing, true, min(deadline - now, u64(10)))
 if stream_cancelled(cancel) { return {kind = .Cancelled} }
 if ready.failed { return {kind = .Transport, code = i64(ready.err), message = "ACP readiness failed"} }
 return {}
}

// Buffer child output while a request is incomplete. Bytes observed here cannot
// contain a valid reply to that request, but notifications must be retained.
stream_drain :: proc(s: ^Stream, mark_early := true) -> agent.Agent_Error {
 if s.drain_hook != nil { return s.drain_hook(s) }
 if s.end == len(s.input) { s.over_limit = true; return {kind = .Protocol, message = "ACP input limit exceeded"} }
 n, status, err := process.read_some(&s.owner.child, s.input[s.end:])
 if n > 0 {
  s.end += n; s.read_bytes += n; if mark_early { s.early_end = s.end }
  if s.read_bytes > stream_raw_limit(s) { s.over_limit = true; return {kind = .Protocol, message = "ACP input limit exceeded"} }
 }
 #partial switch status {
 case .Progress, .Would_Block, .Interrupted:
 case .Eof: return {kind = .Protocol, message = "ACP stream ended during write"}
 case: return {kind = .Transport, code = i64(err), message = "ACP read failed"}
 }
 return {}
}

// Writes a complete request, latching exposure on the first positive prompt write.
stream_write_request :: proc(s: ^Stream, state: ^State, frame: string, prompt: bool, deadline: u64, cancel: agent.Cancel, client_request := true) -> agent.Agent_Error {
 if s == nil || s.owner == nil || (prompt && state == nil) { return {kind = .InvalidParams} }
 if len(frame) < 2 || len(frame) - 1 > FRAME_LIMIT + (s.image_bytes if prompt else 0) || frame[len(frame)-1] != '\n' || len(frame) > STREAM_LIMIT + s.image_bytes - s.written_bytes { return {kind = .Protocol, message = "invalid ACP request frame"} }
 if s.pos == s.end { s.pos = 0; s.end = 0; s.early_end = 0; s.stale_end = 0 }
 offset := 0
 for offset < len(frame) {
  if stream_cancelled(cancel) { return {kind = .Cancelled} }
  if process.now_ms() >= deadline { return timeout_error() }
  if e := stream_drain(s, client_request); e.kind != .None { return e }
  if prompt && offset == 0 { s.stale_end = s.end }
  write := process.write_some
  if s.write_hook != nil { write = s.write_hook }
  n, status, err := write(&s.owner.child, transmute([]u8)frame[offset:])
  if n > 0 { offset += n; s.write_partial = offset < len(frame); s.written_bytes += n; if prompt { record_write(state, n); if offset == len(frame) { s.prompt_complete = true } } }
  if stream_cancelled(cancel) { return {kind = .Cancelled} }
  #partial switch status {
  case .Progress:
   if n == 0 { if e := stream_wait(s, true, deadline, cancel); e.kind != .None { return e } }
  case .Would_Block, .Interrupted:
   if e := stream_wait(s, true, deadline, cancel); e.kind != .None { return e }
  case: return {kind = .Transport, code = i64(err), message = "ACP write failed"}
  }
 }
 if prompt { s.prompt_complete = true }
 return {}
}

// Reads one LF-delimited JSON object, preserving bytes from subsequent frames.
stream_read_frame :: proc(s: ^Stream, deadline: u64, cancel: agent.Cancel, a: mem.Allocator) -> (string, agent.Agent_Error) {
 if s == nil || s.owner == nil { return "", {kind = .InvalidParams} }
 s.length = 0
 s.frame_early = s.pos < s.early_end
 s.frame_stale = s.pos < s.stale_end
 for {
  if stream_cancelled(cancel) { return "", {kind = .Cancelled} }
  if process.now_ms() >= deadline { return "", timeout_error() }
  if s.pos < s.end {
   b := s.input[s.pos]; s.pos += 1
   if s.eliding {
    if !wire.elide_byte(&s.elide, b) {
     if s.elide.dropped > agent.IMAGE_ECHO_LIMIT {
      s.over_limit = true
      return "", {kind = .Protocol, message = "ACP input limit exceeded"}
     }
     continue
    }
    s.kept_bytes += 1
    if s.kept_bytes > stream_read_limit(s) {
     s.over_limit = true
     return "", {kind = .Protocol, message = "ACP input limit exceeded"}
    }
   }
   if b == '\n' {
    s.frames += 1
    if s.frames > stream_frame_limit(s) { s.over_limit = true }
    if s.length == 0 || s.over_limit { return "", {kind = .Protocol, message = "invalid ACP frame"} }
    frame := string(s.frame[:s.length])
    if !utf8.valid_string(frame) { return "", {kind = .Protocol, message = "invalid ACP UTF-8"} }
    return frame, {}
   }
   if s.length >= FRAME_LIMIT { s.over_limit = true; return "", {kind = .Protocol, message = "ACP frame too large"} }
   s.frame[s.length] = b; s.length += 1
   continue
  }
  n, status, err := process.read_some(&s.owner.child, s.input[:])
  if n > 0 { s.pos = 0; s.end = n; s.early_end = 0; s.stale_end = 0; s.read_bytes += n }
  if stream_cancelled(cancel) { return "", {kind = .Cancelled} }
  if s.read_bytes > stream_raw_limit(s) { s.over_limit = true; return "", {kind = .Protocol, message = "ACP input limit exceeded"} }
  #partial switch status {
  case .Progress:
  case .Would_Block, .Interrupted:
   if e := stream_wait(s, false, deadline, cancel); e.kind != .None { return "", e }
  case .Eof: return "", {kind = .Protocol, message = "ACP stream ended before frame"}
  case: return "", {kind = .Transport, code = i64(err), message = "ACP read failed"}
  }
 }
}
