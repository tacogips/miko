package acp

import "core:mem"
import "core:strings"
import "core:sync"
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
 // Set: only an empty model selects the profile default, and a model named like
 // the profile is an ordinary model that needs its grant.
 literal_model: bool,
 // lifetime: caller owns this slot for the lifetime of these options.
 image_seen: ^agent.Image_Answer,
 conversation: agent.Conversation_Options,
 // Caller-owned existing directory used as HOME for Create and Resume.
 conversation_home: string,
}

Handoff_Status :: enum u8 { Available, Frozen, Delivered, TooLarge, Uncertain, Closed }
Handoff :: struct {
 text: string,
 status: Handoff_Status,
}

// A single open owns at most one prompt. Exposure latches after a positive write.
State :: struct {
 prompted, exposed, accepted, terminal, aborted, closed: bool,
 // Explicit model selection (Antigravity): required, then acknowledged or refused.
 required, selected, refused: bool,
}

// A profile that requires selection latches that fact before any request.
require_selection :: proc(s: ^State) -> bool {
 if s.closed || s.prompted || s.required { return false }
 s.required = true
 return true
}
// Records the correlated outcome of the single selection request.
record_selection :: proc(s: ^State, acknowledged: bool) -> bool {
 if !s.required || s.exposed || s.selected || s.refused || s.closed { return false }
 if acknowledged { s.selected = true } else { s.refused = true }
 return true
}
// Prompt bytes may be written only for a profile that needs no selection or
// after its selection was acknowledged.
may_write_prompt :: proc(s: State) -> bool { return !s.required || (s.selected && !s.refused) }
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
 return v == .CursorAcp || v == .KiroAcp || v == .OpenCodeAcp || v == .MuseAcp || v == .Antigravity
}

// Only a profile's own sentinel denotes its default model. Antigravity has no
// default route: every turn needs an exactly granted, explicitly selected model.
default_model :: proc(v: agent.Vendor, model: string, literal := false) -> bool {
 if v == .Antigravity { return false }
 if literal { return model == "" }
 return model == "" || (v == .OpenCodeAcp && model == "opencode") || (v == .MuseAcp && model == "muse")
}

@(private)
session_id_ok :: proc(id: string) -> bool {
 return len(id) <= 1024 && strings.trim_space(id) != "" && process.valid_text(id)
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
 if len(c.executable) > 4096 || len(c.working_dir) > 4096 || len(c.model) > 4096 || len(input.model_override) > 4096 || len(o.scratch_root) > 4096 || len(o.conversation_home) > 4096 || len(o.model_grant) > 4096 {
  return {kind = .InvalidParams, message = "ACP path or model exceeds limit"}
 }
 if len(c.executable) == 0 || c.executable[0] != '/' || len(c.working_dir) == 0 || c.working_dir[0] != '/' || !process.valid_text(c.executable) || !process.valid_text(c.working_dir) {
  return {kind = .InvalidParams, message = "ACP requires absolute executable and working directory"}
 }
 if !process.valid_text(input.prompt) || !process.valid_text(input.model_override) || !process.valid_text(c.model) {
  return {kind = .InvalidParams, message = "invalid ACP prompt or model"}
 }
 // No ACP profile implements reasoning effort: never faked or forwarded.
 if input.effort_override != .Unset || c.effort != .Unset {
  return {kind = .UnsupportedCapability, message = "ACP does not implement reasoning effort"}
 }
 if c.access > .DangerFullAccess {
  return {kind = .InvalidParams, message = "unknown access level"}
 }
 // ACP has no field with which a client can confine an agent, and project
 // configuration merges over the injected rules: only full access is expressible.
 if c.access == .ReadOnly || c.access == .WorkspaceWrite {
  return {kind = .UnsupportedCapability, message = "ACP cannot confine an agent to this access level"}
 }
 if input.output_schema_json != "" || input.effort_override != .Unset || c.effort != .Unset || c.permissions != .None || c.tool_policy != .NoTools || c.web_search || c.system_prompt != "" || c.base_url != "" || c.provider_name != "" || c.api_key_env != "" {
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
 if !agent.valid_conversation(o.conversation, session_id_ok) {
  return {kind = .InvalidParams, message = "invalid ACP conversation options"}
 }
 home := o.conversation_home
 if o.conversation.mode == .Ephemeral {
  if home != "" { return {kind = .InvalidParams, message = "unexpected ACP conversation home"} }
 } else if !process.abs_clean(home) || process.under(home, c.working_dir) || process.under(c.working_dir, home) ||
           c.vendor_session_id != "" || c.session_reuse {
  return {kind = .InvalidParams, message = "invalid ACP conversation home or legacy session options"}
 }
 if c.vendor_session_id != "" && (!c.session_reuse || !session_id_ok(c.vendor_session_id)) {
  return {kind = .InvalidParams, message = "invalid or unauthorized ACP session ID"}
 }
 if input.model_override != "" && input.model_override != c.model {
  return {kind = .InvalidParams, message = "conflicting ACP model override"}
 }
 if c.vendor == .Antigravity {
  // Byte-exact, nonblank grant; no sentinel, normalization or default bypass.
  if o.model_grant == "" || strings.trim_space(o.model_grant) == "" || !process.valid_text(o.model_grant) || c.model != o.model_grant {
   return {kind = .UnsupportedCapability, message = "ACP model is not granted"}
  }
 }
 if (c.vendor == .OpenCodeAcp || c.vendor == .MuseAcp) && !default_model(c.vendor, c.model, o.literal_model) && c.model != o.model_grant {
  return {kind = .UnsupportedCapability, message = "ACP model is not granted"}
 }
 // After the grant, so an ungranted model keeps its own error.
 if c.model != "" && !agent.valid_model(c.model) {
  return {kind = .InvalidParams, message = "invalid ACP model"}
 }
 if c.access == .Locked {
  if e := agent.limits_error({}, {.Tools}, c.accept_unproven_limits); e.kind != .None { return e }
 }
 return agent.check_images(input.images, agent.default_image_limits(), c.working_dir)
}

IMAGE_REFUSAL :: "ACP agent does not accept images"

@(private)
image_support :: proc(ctx: rawptr, _: agent.Session_Config) -> agent.Image_Support {
 o := (^Options)(ctx)
 answer := agent.Image_Answer.Unknown
 if o != nil && o.image_seen != nil {
  answer = agent.Image_Answer(sync.atomic_load_explicit((^u8)(o.image_seen), .Acquire))
 }
 support := agent.Image_Support{answer = answer, limits = agent.default_image_limits()}
 switch answer {
 case .Unknown: support.reason = "the ACP agent states image support when it starts"
 case .No: support.reason = IMAGE_REFUSAL
 case .Yes:
 }
 return support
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
