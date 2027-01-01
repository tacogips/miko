package acp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:strconv"
import "core:unicode/utf8"
import "../agent"
import "../wire"

FRAME_LIMIT :: 1024 * 1024
STREAM_LIMIT :: 8 * 1024 * 1024
FRAME_COUNT_LIMIT :: 4096
// Larger totals of a full access turn, whose tool updates carry output.
TOOL_STREAM_LIMIT :: 64 * 1024 * 1024
TOOL_FRAME_COUNT_LIMIT :: 65536
OPTION_ID_LIMIT :: 256

Request_Kind :: enum { Initialize, New, Load, Set_Model, Prompt }

IMAGE_BLOCK_OPEN :: `{"type":"image","mimeType":"`
IMAGE_BLOCK_DATA :: `","data":"`
IMAGE_BLOCK_CLOSE :: `"}`

// Counts JSON string bytes without allocating, stopping at the frame limit.
json_string_size :: proc(s: string) -> int {
 if len(s) > FRAME_LIMIT { return FRAME_LIMIT + 1 }
 n := 2
 for width, rest := 0, s; len(rest) > 0; rest = rest[width:] {
  r := rune(rest[0]); width = 1
  if r >= utf8.RUNE_SELF { r, width = utf8.decode_rune_in_string(rest) }
  if width == 1 && r == utf8.RUNE_ERROR { n += 3
  } else if r == '"' || r == '\\' { n += 2
  } else if utf8.is_printable(r) { n += width
  } else if r < 32 && (r == '\b' || r == '\f' || r == '\n' || r == '\r' || r == '\t') { n += 2
  } else if r <= 0xffff { n += 6
  } else { n += 12 }
  if n > FRAME_LIMIT { return n }
 }
 return n
}

prompt_size :: proc(id: u64, session: string, blocks: []string) -> int {
 digits := 1
 for v := id; v >= 10; v /= 10 { digits += 1 }
 n := len(`{"jsonrpc":"2.0","id":`) + digits + len(`,"method":"session/prompt","params":{"sessionId":`) + json_string_size(session) + len(`,"prompt":[]}}`)
 for block, i in blocks {
  if i > 0 { n += 1 }
  n += len(`{"type":"text","text":}`) + json_string_size(block)
  if n > FRAME_LIMIT { return n }
 }
 return n
}

// Joins parts into one exact allocation; false only when it fails. fmt.aprintf
// is not used for frames: it reports no error and returns truncated text.
@(private="file")
join :: proc(a: mem.Allocator, parts: ..string) -> (string, bool) {
 s, err := strings.concatenate(parts, a)
 return s, err == nil
}

// Returned frame is allocated by a and includes its terminating LF. For kinds
// other than .Prompt, and for a .Prompt whose prompt_size fits, false means a
// failed allocation.
encode_request :: proc(kind: Request_Kind, id: u64, session, cwd, model: string, version: u32, blocks: []string, a: mem.Allocator, images: []agent.Image_Input = nil) -> (frame: string, ok: bool) {
 tmp: wire.Wipe_Arena
 wire.wipe_arena_init(&tmp, a)
 defer wire.wipe_arena_destroy(&tmp)
 scratch := wire.wipe_arena_allocator(&tmp)
 id_buf, version_buf: [32]u8
 id_s := strconv.write_uint(id_buf[:], id, 10)
 method, params: string
 switch kind {
 case .Initialize:
  method = "initialize"
  params = join(scratch, `{"protocolVersion":`, strconv.write_uint(version_buf[:], u64(version), 10), `,"clientCapabilities":{}}`) or_return
 case .New, .Load:
  method = kind == .New ? "session/new" : "session/load"
  cwd_json, e := json.marshal(cwd, {}, scratch); if e != nil { return "", false }
  if kind == .New { params = join(scratch, `{"cwd":`, string(cwd_json), `,"mcpServers":[]}`) or_return } else {
   sid, err := json.marshal(session, {}, scratch); if err != nil { return "", false }
   params = join(scratch, `{"sessionId":`, string(sid), `,"cwd":`, string(cwd_json), `,"mcpServers":[]}`) or_return
  }
 case .Set_Model:
  method = "session/set_model"
  sid, e := json.marshal(session, {}, scratch); if e != nil { return "", false }
  m, err := json.marshal(model, {}, scratch); if err != nil { return "", false }
  params = join(scratch, `{"sessionId":`, string(sid), `,"modelId":`, string(m), `}`) or_return
 case .Prompt:
  if prompt_size(id, session, blocks) > FRAME_LIMIT { return "", false }
  sid, e := json.marshal(session, {}, scratch); if e != nil { return "", false }
  // One list of borrowed parts, one exact copy of the image data.
  list, list_err := make([dynamic]string, 0, 7 + 4*len(blocks) + 6*len(images), scratch); if list_err != nil { return "", false }
  if _, err := append(&list, `{"jsonrpc":"2.0","id":`, id_s, `,"method":"session/prompt","params":{"sessionId":`, string(sid), `,"prompt":[`); err != nil { return "", false }
  first := true
  for block in blocks {
   if len(images) > 0 && agent.is_blank(block) { continue }
   b, err := json.marshal(block, {}, scratch); if err != nil { return "", false }
   if _, err := append(&list, first ? "" : ",", `{"type":"text","text":`, string(b), `}`); err != nil { return "", false }
   first = false
  }
  for img in images {
   if _, err := append(&list, first ? "" : ",", IMAGE_BLOCK_OPEN, img.mime_type, IMAGE_BLOCK_DATA, img.data_base64, IMAGE_BLOCK_CLOSE); err != nil { return "", false }
   first = false
  }
  if _, err := append(&list, "]}}\n"); err != nil { return "", false }
  return join(a, ..list[:])
 }
 return join(a, `{"jsonrpc":"2.0","id":`, id_s, `,"method":"`, method, `","params":`, params, "}\n")
}

image_block_bytes :: proc(images: []agent.Image_Input, blocks: []string) -> int {
 if len(images) == 0 { return 0 }
 size := 0
 for img in images {
  size += len(IMAGE_BLOCK_OPEN) + len(IMAGE_BLOCK_DATA) + len(IMAGE_BLOCK_CLOSE) + len(img.mime_type) + len(img.data_base64) + 1
 }
 for block in blocks {
  if !agent.is_blank(block) { return size }
 }
 return size - 1
}

image_prompts :: proc(body: wire.Json, version: u32) -> bool {
 if version == 2 {
  caps, _ := wire.json_get(body, "capabilities")
  session, _ := wire.json_get(caps, "session")
  prompt, _ := wire.json_get(session, "prompt")
  image, has := wire.json_get(prompt, "image")
  return has && image.kind == .Object
 }
 caps, _ := wire.json_get(body, "agentCapabilities")
 prompt, _ := wire.json_get(caps, "promptCapabilities")
 image, has := wire.json_get(prompt, "image")
 return has && image.kind == .Bool && image.boolean
}

Envelope_Kind :: enum { Invalid, Reply, Call, Notification }
Envelope :: struct { kind: Envelope_Kind, id: wire.Json, method: string, body: wire.Json, is_error: bool }

parse_envelope :: proc(frame: string, expected: u64, a: mem.Allocator) -> (out: Envelope, ok: bool) {
 if len(frame) > FRAME_LIMIT || !utf8.valid_string(frame) { return {}, false }
 root, fail := wire.json_parse(frame, a)
 if fail != .None || root.kind != .Object { return {}, false }
 version, present, valid := wire.json_string(root, "jsonrpc")
 if !present || !valid || version != "2.0" { return {}, false }
 id, has_id := wire.json_get(root, "id")
 method, has_method := wire.json_get(root, "method")
 result, has_result := wire.json_get(root, "result")
 err, has_error := wire.json_get(root, "error")
 if has_method {
  if method.kind != .String || method.text == "" || has_result || has_error { return {}, false }
  params, has_params := wire.json_get(root, "params")
  if has_params && params.kind != .Object && params.kind != .Array { return {}, false }
  if has_id && id.kind != .String && id.kind != .Number && id.kind != .Null { return {}, false }
  return {kind = has_id ? .Call : .Notification, id = id, method = method.text, body = params}, true
 }
 if !has_id || id.kind != .Number || !id.is_uint || id.uint_val != expected || has_result == has_error { return {}, false }
 if has_error && err.kind != .Object { return {}, false }
 return {kind = .Reply, id = id, body = has_error ? err : result, is_error = has_error}, true
}

// Peer IDs are re-encoded from their decoded value, preserving their JSON value.
peer_reply :: proc(call: Envelope, a: mem.Allocator) -> (string, bool) {
 if call.kind != .Call { return "", false }
 id := "null"
 #partial switch call.id.kind {
 case .String:
  encoded, err := json.marshal(call.id.text, {}, a); if err != nil { return "", false }; id = string(encoded)
 case .Number: id = call.id.text
 case .Null:
 case: return "", false
 }
 body := `"error":{"code":-32601,"message":"Method not found"}`
 if call.method == "session/request_permission" { body = `"result":{"outcome":{"outcome":"cancelled"}}` }
 frame := fmt.aprintf("%s%s%s%s%s", `{"jsonrpc":"2.0","id":`, id, ",", body, "}\n", allocator = a)
 return frame, len(frame)-1 <= FRAME_LIMIT
}

// The reply to a permission request of a full access prompt. It grants one use
// (or, lacking that option, the lasting one) only for the bound session and
// never for a stale call. Every other case is the cancelled reply.
permission_reply :: proc(call: Envelope, session: string, stale: bool, a: mem.Allocator, lasting := true) -> (frame: string, granted, ok: bool) {
 cancelled, good := peer_reply(call, a)
 if !good { return "", false, false }
 if stale || session == "" || call.method != "session/request_permission" { return cancelled, false, true }
 sid, present, valid := wire.json_string(call.body, "sessionId")
 if !present || !valid || sid != session { return cancelled, false, true }
 options, found := wire.json_get(call.body, "options")
 if !found || options.kind != .Array { return cancelled, false, true }
 chosen: wire.Json
 have := false
 for wanted in ([2]string{"allow_once", "allow_always"}) {
  if wanted == "allow_always" && !lasting { break }
  for option in options.items {
   kind, has, kind_ok := wire.json_string(option, "kind")
   if has && kind_ok && kind == wanted { chosen = option; have = true; break }
  }
  if have { break }
 }
 if !have { return cancelled, false, true }
 option_id, has_id, id_ok := wire.json_string(chosen, "optionId")
 if !has_id || !id_ok || len(option_id) == 0 || len(option_id) > OPTION_ID_LIMIT { return cancelled, false, true }
 encoded, err := json.marshal(option_id, {}, a)
 if err != nil { return "", false, false }
 id := "null"
 #partial switch call.id.kind {
 case .String:
  text, e := json.marshal(call.id.text, {}, a); if e != nil { return "", false, false }; id = string(text)
 case .Number: id = call.id.text
 }
 reply := fmt.aprintf("%s%s%s%s%s", `{"jsonrpc":"2.0","id":`, id, `,"result":{"outcome":{"outcome":"selected","optionId":`, string(encoded), "}}}\n", allocator = a)
 return reply, true, len(reply) - 1 <= FRAME_LIMIT
}
