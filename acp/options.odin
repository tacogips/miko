package acp

import "core:mem"
import "core:strings"
import "../agent"
import "../process"

// Options and their referenced storage remain stable until close.
Options :: struct {
 allocator: mem.Allocator,
 wire_version: u32,
 turn_ms, grace_ms, reap_ms: u64,
 model_grant: string,
 scratch_root: string,
 handoff: ^Handoff,
}

Handoff_Status :: enum u8 { Available, Frozen, Delivered, TooLarge, Uncertain, Closed }
Handoff :: struct {
 text: string,
 status: Handoff_Status,
}

// A single open owns at most one prompt. Exposure latches after a positive write.
State :: struct {
 prompted, exposed, accepted, terminal, aborted, closed: bool,
}
start_prompt :: proc(s: ^State) -> bool {
 if s.closed || s.prompted { return false }
 s.prompted = true
 return true
}
record_write :: proc(s: ^State, count: int) {
 if count > 0 { s.exposed = true }
}
accept_prompt :: proc(s: ^State) -> bool {
 if !s.prompted || !s.exposed || s.accepted || s.terminal || s.aborted || s.closed { return false }
 s.accepted = true
 return true
}
finish_prompt :: proc(s: ^State, require_acceptance: bool) -> bool {
 if !s.prompted || !s.exposed || s.terminal || s.aborted || s.closed || (require_acceptance && !s.accepted) { return false }
 s.terminal = true
 return true
}
abort_prompt :: proc(s: ^State) -> bool {
 if !s.prompted || s.terminal || s.aborted || s.closed { return false }
 s.aborted = true
 return true
}
close_state :: proc(s: ^State) -> bool {
 if s.closed { return false }
 s.closed = true
 return true
}
unknown_outcome :: proc(s: State) -> bool { return s.exposed && !s.terminal }

supported_profile :: proc(v: agent.Vendor) -> bool {
 return v == .CursorAcp || v == .KiroAcp || v == .OpenCodeAcp || v == .MuseAcp
}

// Only a profile's own sentinel denotes its default model.
default_model :: proc(v: agent.Vendor, model: string) -> bool {
 return model == "" || (v == .OpenCodeAcp && model == "opencode") || (v == .MuseAcp && model == "muse")
}

// Validation is deliberately independent of process launch.
validate :: proc(o: ^Options, c: agent.Session_Config, input: agent.Turn_Input) -> agent.Agent_Error {
 if o == nil || !supported_profile(c.vendor) || (o.wire_version != 0 && o.wire_version != 1 && o.wire_version != 2) {
  return {kind = .InvalidParams, message = "invalid ACP options or profile"}
 }
 // Shutdown must remain bounded even when the child ignores termination.
 if o.grace_ms > 60_000 || o.reap_ms > 60_000 {
  return {kind = .InvalidParams, message = "ACP shutdown budget exceeds limit"}
 }
 // Bound host-controlled strings before JSON encoding or process setup.
 if len(c.executable) > 4096 || len(c.working_dir) > 4096 || len(c.model) > 4096 || len(input.model_override) > 4096 || len(o.scratch_root) > 4096 || len(o.model_grant) > 4096 {
  return {kind = .InvalidParams, message = "ACP path or model exceeds limit"}
 }
 if len(c.executable) == 0 || c.executable[0] != '/' || len(c.working_dir) == 0 || c.working_dir[0] != '/' || !process.valid_text(c.executable) || !process.valid_text(c.working_dir) {
  return {kind = .InvalidParams, message = "ACP requires absolute executable and working directory"}
 }
 if !process.valid_text(input.prompt) || !process.valid_text(input.model_override) || !process.valid_text(c.model) {
  return {kind = .InvalidParams, message = "invalid ACP prompt or model"}
 }
 if len(input.images) != 0 || input.output_schema_json != "" || input.effort_override != .Unset || c.effort != .Unset || c.permissions != .None || c.tool_policy != .NoTools || c.web_search || c.system_prompt != "" || c.base_url != "" || c.provider_name != "" || c.api_key_env != "" {
  return {kind = .UnsupportedCapability, message = "unsupported ACP configuration"}
 }
 if len(c.env) != 0 || len(c.extra_env) != 0 {
  return {kind = .UnsupportedCapability, message = "ACP does not accept caller environment"}
 }
 if len(c.arguments) != 0 {
  if c.vendor != .KiroAcp || len(c.arguments) != 2 || c.arguments[0] != "--agent" || !process.restricted_arg(c.arguments[1], 128, "._-") {
   return {kind = .UnsupportedCapability, message = "unsupported ACP arguments"}
  }
 }
 if c.vendor_session_id != "" && (!c.session_reuse || len(c.vendor_session_id) > 1024 || strings.trim_space(c.vendor_session_id) == "" || !process.valid_text(c.vendor_session_id)) {
  return {kind = .InvalidParams, message = "invalid or unauthorized ACP session ID"}
 }
 if input.model_override != "" && input.model_override != c.model {
  return {kind = .InvalidParams, message = "conflicting ACP model override"}
 }
 if (c.vendor == .OpenCodeAcp || c.vendor == .MuseAcp) && !default_model(c.vendor, c.model) && c.model != o.model_grant {
  return {kind = .UnsupportedCapability, message = "ACP model is not granted"}
 }
 return {}
}

HANDOFF_LIMIT :: 64 * 1024

// Freeze the caller-owned slot before any prompt bytes are submitted.
freeze_handoff :: proc(h: ^Handoff) -> bool {
 if h == nil { return true }
 if h.status != .Available { return false }
 if len(h.text) > HANDOFF_LIMIT {
  h.status = .TooLarge
 } else {
  h.status = .Frozen
 }
 return true
}

// A frozen handoff is consumed exactly once, including on an uncertain abort.
finish_handoff :: proc(h: ^Handoff, success, uncertain: bool) {
 if h == nil || h.status != .Frozen { return }
 if success {
  h.status = .Delivered
 } else if uncertain {
  h.status = .Uncertain
 } else {
  h.status = .Closed
 }
}
