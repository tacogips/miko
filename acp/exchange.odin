package acp

import "core:mem"
import "base:runtime"
import "core:strings"
import "core:sync"
import "core:fmt"
import "core:encoding/json"
import "../agent"
import "../process"
import "../wire"

// Drain read-ahead before a request or terminal commit. A partial frame must be
// completed before crossing the boundary, since it may already be a reply.
validate_read_ahead :: proc(s: ^Stream, deadline: u64, cancel: agent.Cancel, a: mem.Allocator, complete_only := false, access := agent.Access_Level.DangerFullAccess, version: u32 = 1, session := "", sink := agent.Event_Sink{}, ledger: ^agent.Tool_Ledger = nil) -> agent.Agent_Error {
 for s.pos < s.end {
  if complete_only {
   complete := false
   for b in s.input[s.pos:s.end] { if b == '\n' { complete = true; break } }
   if !complete { break }
  }
  decoder: mem.Dynamic_Arena
  mem.dynamic_arena_init(&decoder, runtime.heap_allocator(), runtime.heap_allocator())
  defer mem.dynamic_arena_destroy(&decoder)
  decode_alloc := mem.dynamic_arena_allocator(&decoder)
  frame, err := stream_read_frame(s, deadline, cancel, a)
  if err.kind != .None { return err }
  env, valid := parse_envelope(frame, 0, decode_alloc)
  if !valid || env.kind == .Reply { return {kind = .Protocol, message = "premature or duplicate ACP reply"} }
  if complete_only && env.kind == .Notification && env.method == "session/update" && !s.frame_stale {
   _, _, update_err := inspect_update(env.body, session, version, access, sink, ledger)
   if update_err.kind != .None { return update_err }
  }
  if env.kind == .Call {
   if complete_only && access == .Locked && env.method != "session/request_permission" { return tool_stop() }
   reply, good := peer_reply(env, a)
   if !good { return {kind = .Protocol, message = "invalid ACP call"} }
   if e := stream_write_request(s, nil, reply, false, deadline, cancel, false); e.kind != .None { return e }
   if complete_only && access == .Locked {
    if sink.emit != nil && !sink.emit(sink.ctx, {kind = .PermissionDenied}) { return {kind = .Cancelled} }
    return tool_stop()
   }
  }
 }
 return {}
}

tool_kind_of :: proc(name: string) -> agent.Tool_Kind {
 switch name {
 case "read": return .Read
 case "search", "fetch": return .Search
 case "edit", "delete", "move": return .Edit
 case "execute": return .Execute
 }
 return .Other
}

// Accounts one tool_call or tool_call_update with exactly one ledger call: a
// terminal status is an end, anything else a start.
tool_update :: proc(ledger: ^agent.Tool_Ledger, update: wire.Json, sink: agent.Event_Sink, unknown := false) -> agent.Agent_Error {
 id, has_id, id_ok := wire.json_string(update, "toolCallId")
 status, _, status_ok := wire.json_string(update, "status")
 name, _, name_ok := wire.json_string(update, "kind")
 if !has_id || !id_ok || !status_ok || !name_ok { return {kind = .Protocol, message = "invalid ACP tool update"} }
 kind := .Other if unknown else tool_kind_of(name)
 change: agent.Tool_Change
 verdict: agent.Tool_Status
 if status == "completed" || status == "failed" {
  kind, change, verdict = agent.tool_ledger_end(ledger, id, kind, status == "completed")
 } else {
  change, verdict = agent.tool_ledger_start(ledger, id, kind)
 }
 switch verdict {
 case .Ok:
 case .Bad_Id: return {kind = .Protocol, message = "invalid ACP tool ID"}
 case .Limit: return {kind = .Protocol, message = "too many ACP tool records"}
 case .Memory: return {kind = .OutOfMemory}
 }
 if change != .None && sink.emit != nil && !sink.emit(sink.ctx, {kind = .Warning, text = agent.tool_text(kind, change)}) { return {kind = .Cancelled} }
 return {}
}

tool_stop :: proc() -> agent.Agent_Error {
 return {kind = .UnsupportedCapability, message = "ACP tool activity is not available"}
}

update_activity :: proc(typ: string, version: u32) -> agent.Activity {
 switch typ {
 case "agent_message", "agent_message_chunk", "agent_thought_chunk", "user_message_chunk",
      "plan", "plan_update", "plan_removed", "available_commands_update", "current_mode_update",
      "config_option_update", "session_info_update", "usage_update", "usageUpdate": return .Harmless
 case "state_update": return .Harmless if version == 2 else .Unknown
 case "tool_call", "tool_call_update": return .Tool
 }
 return .Unknown
}

// Returned update borrows the envelope's decoder storage.
inspect_update :: proc(body: wire.Json, session: string, version: u32, access: agent.Access_Level, sink: agent.Event_Sink, ledger: ^agent.Tool_Ledger) -> (wire.Json, string, agent.Agent_Error) {
 sid, present, good := wire.json_string(body, "sessionId")
 if !present || !good || sid != session { return {}, "", {kind = .Protocol, message = "ACP session mismatch"} }
 update, found := wire.json_get(body, "update")
 if !found || update.kind != .Object { return {}, "", {kind = .Protocol, message = "invalid ACP update"} }
 typ, has_type, valid_type := wire.json_string(update, "sessionUpdate")
 if !has_type || !valid_type { return {}, "", {kind = .Protocol, message = "invalid ACP update type"} }
 activity := update_activity(typ, version)
 id, _, id_ok := wire.json_string(update, "toolCallId")
 if !id_ok && activity != .Harmless { return {}, "", {kind = .Protocol, message = "invalid ACP tool ID"} }
 switch agent.activity_rule(access, activity, id != "") {
 case .Stop: return {}, "", tool_stop()
 case .Count:
  if ledger != nil {
   return update, typ, tool_update(ledger, update, sink, activity == .Unknown)
  }
 case .Ignore:
 }
 return update, typ, {}
}

// Exchange owns one ordered sequence of requests on an already launched stream.
@(private)
conversation_refusal :: proc(mode: agent.Conversation_Mode, e: agent.Agent_Error) -> agent.Agent_Error {
 err := e
 err.conversation_refused = mode != .Ephemeral
 return err
}

exchange :: proc(s: ^Stream, state: ^State, config: agent.Session_Config, options: ^Options, blocks: []string, deadline: u64, sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator, ledger: ^agent.Tool_Ledger = nil, images: []agent.Image_Input = nil) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
 version := options.wire_version
 if version == 0 { version = 1 }
 mode := options.conversation.mode
 session := config.vendor_session_id
 if mode == .Resume { session = options.conversation.resume_id }
 s.eliding = len(images) > 0 || session != ""
 s.elide.key = "data"
 defer {
  if err.kind != .None && s.prompt_complete && !s.write_partial && session != "" {
   encoded, json_err := json.marshal(session, {}, a)
   if json_err == nil {
    frame := fmt.aprintf("%s%s%s", `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":`, string(encoded), "}}\n", allocator = a)
    _ = stream_write_request(s, state, frame, false, process.now_ms() + 10, {})
   }
  }
 }
 output := Output_State{allocator = a}
 load_allowed := false
 models := false
 selection := Selection.Unsupported
 id: u64 = 0
 for phase in 0..<4 {
  kind: Request_Kind
  switch phase {
  case 0: kind = .Initialize
  case 1:
   kind = .New
   if session != "" {
    if (!config.session_reuse && mode != .Resume) || !load_allowed {
     return {}, {kind = .UnsupportedCapability, message = "ACP load not authorized"}
    }
    kind = .Load
    s.loading_history = mode == .Resume
   }
  case 2:
   if default_model(config.vendor, config.model, options.literal_model) { continue }
   if config.vendor == .Antigravity {
    // Only explicit new/load evidence authorizes selection; nothing is sent otherwise.
    if e := selection_error(selection); e.kind != .None { return {}, e }
    kind = .Set_Model
   } else if !models { if config.vendor == .OpenCodeAcp || config.vendor == .MuseAcp { continue }; return {}, {kind = .UnsupportedCapability, message = "ACP model selection unavailable"} }
   kind = .Set_Model
  case 3:
   kind = .Prompt
  }
  // Bytes already received before this request cannot be its reply.
  if e := validate_read_ahead(s, deadline, cancel, a); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
  if kind == .Prompt && !may_write_prompt(state^) { return {}, {kind = .Internal, message = "ACP prompt before model selection"} }
  id += 1
  prompt_blocks := blocks
  if kind == .Prompt {
   fitted, fits_ok := fit_handoff(blocks, options.handoff, id, session, a)
   if !fits_ok { return {}, {kind = .OutOfMemory} }
   prompt_blocks = fitted
   if prompt_size(id, session, prompt_blocks) > FRAME_LIMIT {
    return {}, {kind = .Protocol, message = "cannot encode ACP request"}
   }
   s.image_bytes = image_block_bytes(images, prompt_blocks)
  }
  request, ok := encode_request(kind, id, session, config.working_dir, config.model, version, prompt_blocks, a, images)
  if !ok { return {}, {kind = .OutOfMemory} }
  if e := stream_write_request(s, state, request, kind == .Prompt, deadline, cancel); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
  for {
   decoder: mem.Dynamic_Arena
   mem.dynamic_arena_init(&decoder, runtime.heap_allocator(), runtime.heap_allocator())
   defer mem.dynamic_arena_destroy(&decoder)
   decode_alloc := mem.dynamic_arena_allocator(&decoder)
   frame, read_err := stream_read_frame(s, deadline, cancel, a)
   if read_err.kind != .None { read_err.unknown_outcome = unknown_outcome(state^); return {}, read_err }
   env, valid := parse_envelope(frame, id, decode_alloc)
   if !valid || (s.frame_early && env.kind == .Reply) { return {}, {kind = .Protocol, message = "invalid or premature ACP envelope", unknown_outcome = unknown_outcome(state^)} }
   if env.kind == .Call {
    permission := env.method == "session/request_permission" && kind == .Prompt
    locked_call := kind == .Prompt && agent.activity_rule(config.access, .Tool, true) == .Stop
    if locked_call && !permission { return {}, tool_stop() }
    granting := permission && config.access == .DangerFullAccess
    reply: string
    granted, good: bool
    if granting { reply, granted, good = permission_reply(env, session, s.frame_stale, a, lasting = mode == .Ephemeral) } else { reply, good = peer_reply(env, a) }
    if !good { return {}, {kind = .Protocol, message = "invalid ACP call"} }
    if e := stream_write_request(s, state, reply, false, deadline, cancel, false); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
    if granted { continue }
    if granting && ledger != nil && agent.tool_ledger_deny(ledger) != .Ok { return {}, {kind = .Protocol, message = "too many ACP denials", unknown_outcome = unknown_outcome(state^)} }
    if permission && sink.emit != nil && !sink.emit(sink.ctx, {kind = .PermissionDenied}) { return {}, {kind = .Cancelled, unknown_outcome = unknown_outcome(state^)} }
    if locked_call { return {}, tool_stop() }
    continue
   }
   if env.kind == .Notification {
    if kind != .Prompt || s.frame_stale || env.method != "session/update" { continue }
    update, typ, update_err := inspect_update(env.body, session, version, config.access, sink, ledger)
    if update_err.kind != .None { update_err.unknown_outcome = unknown_outcome(state^); return {}, update_err }
    if typ == "state_update" && version == 2 {
     status, has_status, valid_status := wire.json_string(update, "state")
     if !has_status || !valid_status { return {}, {kind = .Protocol, message = "invalid ACP state", unknown_outcome = unknown_outcome(state^)} }
     if status == "idle" {
      if !state.accepted { return {}, {kind = .Protocol, message = "idle before acceptance", unknown_outcome = unknown_outcome(state^)} }
      reason, exists, reason_ok := wire.json_string(update, "stopReason")
      if !exists || !reason_ok { return {}, {kind = .Protocol, message = "missing ACP stop reason", unknown_outcome = unknown_outcome(state^)} }
      meta, has_meta := wire.json_get(update, "_meta")
      if has_meta {
       if meta.kind != .Object { return {}, {kind = .Protocol, message = "invalid terminal metadata", unknown_outcome = unknown_outcome(state^)} }
       gateway, has_gateway := wire.json_get(meta, "agentGatewayV2")
       if !has_gateway { gateway, has_gateway = wire.json_get(meta, "agentGateway") }
       if has_gateway {
        if gateway.kind != .Object { return {}, {kind = .Protocol, message = "invalid terminal metadata", unknown_outcome = unknown_outcome(state^)} }
        answer, has_answer, valid_answer := wire.json_string(gateway, "resultText")
        if !valid_answer { return {}, {kind = .Protocol, message = "invalid terminal answer", unknown_outcome = unknown_outcome(state^)} }
        if has_answer && answer != output.text {
         if e := output_replace(&output, answer, sink); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
        }
        usage, has_usage := wire.json_get(gateway, "usage")
        if has_usage { if e := output_decode_usage(&output, usage, sink); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e } }
       }
      }
      if e := output_finish(&output, reason); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
      if stream_cancelled(cancel) { return {}, {kind = .Cancelled, unknown_outcome = unknown_outcome(state^)} }
      if process.now_ms() >= deadline { return {}, {kind = .Transport, code = TIMEOUT_CODE, message = "ACP deadline exceeded", unknown_outcome = unknown_outcome(state^)} }
      if e := validate_read_ahead(s, deadline, cancel, a, true, config.access, version, session, sink, ledger); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
      if stream_cancelled(cancel) { return {}, {kind = .Cancelled, unknown_outcome = unknown_outcome(state^)} }
      if process.now_ms() >= deadline { e := timeout_error(); e.unknown_outcome = unknown_outcome(state^); return {}, e }
      if !finish_prompt(state, true) { return {}, {kind = .Protocol, message = "invalid ACP terminal", unknown_outcome = unknown_outcome(state^)} }
      return {result_text = output.text, vendor_session_id = session, stop_reason = output.reason, usage = output.usage, allow_empty_text = true}, {}
     }
     continue
    }
    if typ == "usage_update" || typ == "usageUpdate" {
     usage := update
     nested, has_nested := wire.json_get(update, "usage")
     if has_nested { usage = nested }
     if e := output_decode_usage(&output, usage, sink); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
    }
    if typ == "agent_message_chunk" || typ == "agent_thought_chunk" || typ == "agent_message" {
     content, exists := wire.json_get(update, "content")
     text := ""
     if exists && typ == "agent_message" && content.kind == .Array {
      size := 0
      for block in content.items {
       part, has, block_valid := wire.json_string(block, "text")
       ct, block_has_type, block_valid_type := wire.json_string(block, "type")
       if block.kind != .Object || !has || !block_valid || !block_has_type || !block_valid_type || ct != "text" { return {}, {kind = .Protocol, message = "invalid ACP content", unknown_outcome = unknown_outcome(state^)} }
       size += len(part)
       if size > OUTPUT_LIMIT { return {}, {kind = .Transport, message = "answer limit", unknown_outcome = unknown_outcome(state^)} }
      }
      bytes, alloc_err := make([]byte, size, a)
      if alloc_err != nil { return {}, {kind = .OutOfMemory, unknown_outcome = unknown_outcome(state^)} }
      offset := 0
      for block in content.items {
       part, _, _ := wire.json_string(block, "text")
       copy(bytes[offset:], transmute([]byte)part)
       offset += len(part)
      }
      text = string(bytes)
     } else {
      part, has, block_valid := wire.json_string(content, "text")
      ct, _, _ := wire.json_string(content, "type")
      if !exists || !has || !block_valid || ct != "text" { return {}, {kind = .Protocol, message = "invalid ACP content", unknown_outcome = unknown_outcome(state^)} }
      text = part
     }
     msg, has_msg, valid_msg := wire.json_string(update, "messageId")
     if !valid_msg || (has_msg && (len(msg) > MESSAGE_ID_LIMIT || strings.trim_space(msg) == "")) { return {}, {kind = .Protocol, message = "invalid message ID", unknown_outcome = unknown_outcome(state^)} }
     e: agent.Agent_Error
     if typ == "agent_thought_chunk" { e = output_thinking(&output, text, sink) } else { e = output_text(&output, msg, text, typ == "agent_message", sink) }
     if e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
    }
    continue
   }
   if env.is_error {
    e := agent.Agent_Error{kind = .Protocol, message = "ACP peer error", unknown_outcome = unknown_outcome(state^)}
    if kind == .New || kind == .Load || kind == .Set_Model { e = conversation_refusal(mode, e) }
    return {}, e
   }
   switch kind {
   case .Initialize:
    v, exists, good := wire.json_count(env.body, "protocolVersion")
    if !exists || !good || (v != u64(version) && !(version == 2 && v == 1)) { return {}, {kind = .UnsupportedProtocolVersion} }
    version = u32(v)
    caps, has := wire.json_get(env.body, "agentCapabilities")
    if has && caps.kind != .Object { return {}, {kind = .Protocol, message = "invalid ACP capabilities"} }
    load, has_load := wire.json_get(caps, "loadSession")
    if has_load && load.kind != .Bool { return {}, {kind = .Protocol, message = "invalid ACP load capability"} }
    load_allowed = has_load && load.boolean
    accepts_images := image_prompts(env.body, version)
    if options.image_seen != nil {
     sync.atomic_store_explicit((^u8)(options.image_seen), u8(agent.Image_Answer.Yes if accepts_images else agent.Image_Answer.No), .Release)
    }
    if len(images) != 0 && !accepts_images {
     return {}, {kind = .UnsupportedCapability, message = IMAGE_REFUSAL}
    }
   case .New:
    sid, exists, good := wire.json_string(env.body, "sessionId")
    if !exists || !good || len(sid) > 1024 || strings.trim_space(sid) == "" ||
       (mode != .Ephemeral && !session_id_ok(sid)) {
     return {}, {kind = .Protocol, message = "invalid ACP session"}
    }
    copied, copied_ok := agent.dup_string(sid, a)
    if !copied_ok { return {}, {kind = .OutOfMemory} }
    session = copied
    _, models = wire.json_get(env.body, "models")
    if config.vendor == .Antigravity { selection = selection_evidence(env.body, config.model) }
   case .Load:
    if env.body.kind != .Null && env.body.kind != .Object { return {}, {kind = .Protocol, message = "invalid ACP load result"} }
    sid, exists, good := wire.json_string(env.body, "sessionId")
    if !good || (exists && sid != session) { return {}, {kind = .Protocol, message = "ACP session mismatch"} }
    _, models = wire.json_get(env.body, "models")
    if config.vendor == .Antigravity { selection = selection_evidence(env.body, config.model) }
   case .Set_Model:
    if e := selection_ack_error(env.body, session, config.model); e.kind != .None { return {}, e }
    if config.vendor == .Antigravity {
     if !record_selection(state, true) { return {}, {kind = .Internal, message = "ACP selection state"} }
    }
   case .Prompt:
    usage, has_usage := wire.json_get(env.body, "usage")
    if has_usage { if e := output_decode_usage(&output, usage, sink); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e } }
    if version == 2 {
     if env.body.kind != .Object && env.body.kind != .Null { return {}, {kind = .Protocol, message = "invalid ACP acceptance", unknown_outcome = unknown_outcome(state^)} }
     if !accept_prompt(state) { return {}, {kind = .Protocol, message = "duplicate ACP acceptance", unknown_outcome = unknown_outcome(state^)} }
     continue
    }
    reason, exists, good := wire.json_string(env.body, "stopReason")
    if !exists || !good { return {}, {kind = .Protocol, message = "missing ACP stop reason", unknown_outcome = unknown_outcome(state^)} }
    if e := output_finish(&output, reason); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
    if stream_cancelled(cancel) { return {}, {kind = .Cancelled, unknown_outcome = unknown_outcome(state^)} }
    if process.now_ms() >= deadline { return {}, {kind = .Transport, code = TIMEOUT_CODE, message = "ACP deadline exceeded", unknown_outcome = unknown_outcome(state^)} }
    if e := validate_read_ahead(s, deadline, cancel, a, true, config.access, version, session, sink, ledger); e.kind != .None { e.unknown_outcome = unknown_outcome(state^); return {}, e }
    if stream_cancelled(cancel) { return {}, {kind = .Cancelled, unknown_outcome = unknown_outcome(state^)} }
    if process.now_ms() >= deadline { e := timeout_error(); e.unknown_outcome = unknown_outcome(state^); return {}, e }
    if !finish_prompt(state, false) { return {}, {kind = .Protocol, message = "invalid ACP terminal", unknown_outcome = unknown_outcome(state^)} }
    return {result_text = output.text, vendor_session_id = session, stop_reason = output.reason, usage = output.usage, allow_empty_text = true}, {}
   }
   break
  }
 }
 return {}, {kind = .Internal, message = "ACP exchange incomplete"}
}
