package main

import "core:c"
import "core:os"
import "core:strings"

foreign import libc "system:c"
@(default_calling_convention="c") foreign libc {
 read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
 write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
 _exit :: proc(code: c.int) -> ! ---
 sleep :: proc(seconds: c.uint) -> c.uint ---
 signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---
 fopen :: proc(path, mode: cstring) -> rawptr ---
 fclose :: proc(file: rawptr) -> c.int ---
 fwrite :: proc(buf: rawptr, size, count: uint, file: rawptr) -> uint ---
 access :: proc(path: cstring, mode: c.int) -> c.int ---
 usleep :: proc(microseconds: c.uint) -> c.int ---
}
input_buffer: [4096]u8
input_at, input_end: int

mark :: proc(path: cstring, proof: string) {
 file := fopen(path, "wb")
 if file == nil { _exit(90) }
 // Write via the file descriptor-independent stdio interface.
 if len(proof) > 0 {
  if fwrite(raw_data(proof), 1, uint(len(proof)), file) != uint(len(proof)) { _exit(90) }
 }
 if fclose(file) != 0 { _exit(90) }
}

partial_observe :: proc(prefix: string) {
 signal(15, rawptr(uintptr(1)))
 mark("partial.ready", "")
 for access("partial.proceed", 0) != 0 { usleep(1000) }
 needle := "session/cancel"
 matched := 0
 count := len(prefix)
 for x in transmute([]u8)prefix {
  if x == 10 { _exit(89) }
  if x == needle[matched] { matched += 1 } else { matched = 0; if x == needle[0] { matched = 1 } }
  if matched == len(needle) { _exit(89) }
 }
 for {
  if input_at == input_end {
   input_end = read(0, &input_buffer[0], uint(len(input_buffer)))
   input_at = 0
   if input_end < 0 { _exit(89) }
   if input_end == 0 { break }
  }
  x := input_buffer[input_at]
  input_at += 1
  count += 1
  if count > 16*1024*1024 || x == 10 { _exit(89) }
  if x == needle[matched] { matched += 1 } else { matched = 0; if x == needle[0] { matched = 1 } }
  if matched == len(needle) { _exit(89) }
 }
 if count == 0 { _exit(89) }
 mark("partial.observed", "partial")
 _exit(0)
}

line :: proc(duplex := false) -> string {
 b := make([dynamic]u8)
 pending := duplex
 for {
  if input_at == input_end {
   input_end = read(0, &input_buffer[0], uint(len(input_buffer)))
   input_at = 0
   if input_end <= 0 { _exit(91) }
  }
  x := input_buffer[input_at]
  input_at += 1
  if x == 10 { break }
  append(&b, x)
  // The fixture markers are at the beginning of the prompt text. Stop
  // scanning once the request prefix has passed them, so large frames
  // remain linear-time and cannot consume the client turn deadline.
  if pending && len(b) > 512 { pending = false }
  if pending && strings.contains(string(b[:]), "cancel-partial:") { partial_observe(string(b[:])) }
  if pending && len(b) >= 12 && strings.contains(string(b[:]), "stall-writer:") { signal(15, rawptr(uintptr(1))); sleep(5); return string(b[:]) }
  if pending && len(b) >= 12 && strings.contains(string(b[:]), "duplex-case:") {
   send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"`)
   for _ in 0..<70000 { send("x") }
   send(`"}}}}` + "\n")
   pending = false
  }
 }
 return string(b[:])
}
// agy_mode reads the per-scenario file in the working directory; an empty
// result selects the legacy fixture behavior for every other profile.
agy_mode :: proc() -> string {
 data, err := os.read_entire_file("agy.mode", context.allocator)
 if err != nil { return "" }
 return string(data)
}

agy_line :: proc() -> (string, bool) {
 b := make([dynamic]u8)
 for {
  if input_at == input_end {
   input_end = read(0, &input_buffer[0], uint(len(input_buffer)))
   input_at = 0
   if input_end <= 0 { input_end = 0; return "", false }
  }
  x := input_buffer[input_at]
  input_at += 1
  if x == 10 { break }
  append(&b, x)
 }
 return string(b[:]), true
}

// After a scripted failure, any prompt the client still writes is recorded.
agy_drain :: proc() {
 for {
  text, ok := agy_line()
  if !ok { return }
  if strings.contains(text, `"method":"session/prompt"`) { mark("agy.prompt-seen", "") }
 }
}

agy_models :: proc(mode: string) -> string {
 switch mode {
 case "no-models": return ""
 case "empty-models": return `,"models":{}`
 case "current-only": return `,"models":{"currentModelId":"agy-granted"}`
 case "not-listed": return `,"models":{"availableModels":[{"modelId":"agy-other"}]}`
 case "malformed-list": return `,"models":{"availableModels":{"modelId":"agy-granted"}}`
 case "duplicate-listing": return `,"models":{"availableModels":[{"modelId":"agy-granted"},{"modelId":"agy-granted"}]}`
 }
 return `,"models":{"currentModelId":"agy-other","availableModels":[{"modelId":"agy-other"},{"modelId":"agy-granted"}]}`
}

agy_update :: proc(session, text: string) -> string {
 return strings.concatenate({`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"`, session, `","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"`, text, `"}}}}`, "\n"}, context.allocator)
}

// Antigravity peer: new/load, explicit selection, then the prompt. Requests are
// numbered 1 initialize, 2 new/load, 3 set_model, 4 prompt.
agy_session :: proc(mode, version: string) {
 mark("agy.launched", "")
 request, ok := agy_line()
 if !ok { return }
 is_load := strings.contains(request, `"method":"session/load"`)
 if !is_load && !strings.contains(request, `"method":"session/new"`) { _exit(95) }
 if is_load && !strings.contains(request, `"sessionId":"agy-session"`) { _exit(95) }
 reply_id := "agy-session"
 if mode == "wrong-load-id" { reply_id = "agy-other-session" }
 ack :: `{"jsonrpc":"2.0","id":3,"result":{}}` + "\n"
 result := strings.concatenate({`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"`, reply_id, `"`, agy_models(mode), `}}`, "\n"}, context.allocator)
 if mode == "early-reply" {
  // The selection reply is already buffered before its request exists.
  send(strings.concatenate({result, ack}, context.allocator))
 } else if mode == "stale-updates" {
  send(strings.concatenate({agy_update("agy-old", "stale-text"), result, agy_update("agy-session", "stale-history")}, context.allocator))
 } else { send(result) }
 next, has_next := agy_line()
 if !has_next { return }
 if strings.contains(next, `"method":"session/prompt"`) { mark("agy.prompt-seen", ""); return }
 if !strings.contains(next, `"method":"session/set_model"`) { _exit(95) }
 mark("agy.set-model-seen", "")
 // Grant B selects the model the peer already reports as current.
 want := `"modelId":"agy-granted"`
 if mode == "ok-b" { want = `"modelId":"agy-other"` }
 if !strings.contains(next, `"sessionId":"agy-session"`) || !strings.contains(next, want) { _exit(95) }
 switch mode {
 case "reject": send(`{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"denied"}}` + "\n"); agy_drain(); return
 case "echo-model": send(`{"jsonrpc":"2.0","id":3,"result":{"modelId":"agy-other"}}` + "\n"); agy_drain(); return
 case "echo-session": send(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"agy-other-session"}}` + "\n"); agy_drain(); return
 case "wrong-ack-id": send(`{"jsonrpc":"2.0","id":99,"result":{}}` + "\n"); agy_drain(); return
 case "malformed-ack": send(`{"jsonrpc":"2.0","id":3,"result":"ok"}` + "\n"); agy_drain(); return
 case "duplicate-ack": send(ack + ack); agy_drain(); return
 case "eof": return
 case "stall": signal(15, rawptr(uintptr(1))); sleep(5); return
 case "cancel": mark("agy.ready", ""); sleep(5); return
 case "early-reply": agy_drain(); return
 }
 // An old-session update in the selection window cannot contribute anything.
 if mode == "stale-updates" { send(strings.concatenate({agy_update("agy-old", "stale-text"), ack}, context.allocator)) } else { send(ack) }
 prompt, has_prompt := agy_line()
 if !has_prompt { return }
 if !strings.contains(prompt, `"method":"session/prompt"`) || !strings.contains(prompt, `"sessionId":"agy-session"`) { _exit(95) }
 if !strings.contains(prompt, `"text":"agy-hello"`) { _exit(95) }
 if mode == "handoff" && !strings.contains(prompt, `"text":"agy-handoff-marker"`) { _exit(95) }
 mark("agy.prompted", "")
 if mode == "permission" {
  send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"agy-session","options":[]}}` + "\n")
  denial, has_denial := agy_line()
  if !has_denial || !strings.contains(denial, `"id":40`) || !strings.contains(denial, `"outcome":"cancelled"`) { _exit(93) }
 }
 if mode == "wrong-session" { send(agy_update("agy-old", "bad")) }
 send(agy_update("agy-session", "Hello"))
 if version == "2" {
  send(`{"jsonrpc":"2.0","id":4,"result":{}}` + "\n" + `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-session","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}` + "\n")
 } else { send(`{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}` + "\n") }
}

held_wire_bytes: int
held_wire_bounded: bool
send :: proc(s: string) {
 if held_wire_bounded {
  held_wire_bytes += len(s)
  if held_wire_bytes >= 1024*1024 { _exit(89) }
 }
 b := transmute([]u8)s
 n := 0
 for n < len(b) {
  k := write(1, &b[n], uint(int(len(b))-n))
  if k <= 0 { _exit(92) }
  n += k
 }
}
main :: proc() {
 if (len(os.args) != 2 && len(os.args) != 4) || os.args[1] != "acp" { _exit(97) }
 if len(os.args) == 4 && !((os.args[2] == "--model" && os.args[3] == "test-model") || (os.args[2] == "--agent" && (os.args[3] == "test-agent" || os.args[3] == "no-load" || os.args[3] == "v1-only" || os.args[3] == "bad-version"))) { _exit(97) }
 if os.get_env("RIELA_TEST_CANARY", context.allocator) != "" || os.get_env("RIELA_TEST_SECRET", context.allocator) != "" { _exit(96) }
 if os.get_env("HOME", context.allocator) == "" || os.get_env("TMP", context.allocator) == "" || os.get_env("TMPDIR", context.allocator) == "" { _exit(96) }
 config := os.get_env("OPENCODE_CONFIG_CONTENT", context.allocator)
 if config != "" && (!strings.contains(config, `"share":"disabled"`) || !strings.contains(config, `"autoupdate":false`) || !strings.contains(config, `"*":"ask"`) || !strings.contains(config, `"edit":"ask"`) || !strings.contains(config, `"bash":"ask"`) || !strings.contains(config, `"webfetch":"ask"`)) { _exit(96) }
 init := line()
 if !strings.contains(init, `"method":"initialize"`) { _exit(95) }
 version := "1"
 if strings.contains(init, `"protocolVersion":2`) { version = "2" }
 if len(os.args) == 4 && os.args[3] == "v1-only" { if version != "2" { _exit(95) }; version = "1" }
 if len(os.args) == 4 && os.args[3] == "bad-version" { version = "99" }
 send(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":`)
 send(version)
 if len(os.args) == 4 && os.args[3] == "no-load" {
  send(`,"agentCapabilities":{}}}` + "\n")
 } else {
  send(`,"agentCapabilities":{"loadSession":true}}}` + "\n")
 }
 if version == "99" { if read(0, &input_buffer[0], 1) > 0 { _exit(95) }; return }
 // A scenario file in the working directory selects the Antigravity peer.
 if mode := agy_mode(); mode != "" { agy_session(mode, version); return }
 session := line()
 if !strings.contains(session, `"method":"session/new"`) && !strings.contains(session, `"method":"session/load"`) { _exit(95) }
 if strings.contains(session, `"method":"session/load"`) {
  if strings.contains(session, `"sessionId":"fixture-denied"`) {
   send(`{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"load denied"}}` + "\n")
   return
  }
  if !strings.contains(session, `"sessionId":"fixture"`) { _exit(95) }
  send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fixture"}}` + "\n" + `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"history"}}}}` + "\n")
 } else { send(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fixture","models":{}}}` + "\n") }
 prompt := line(true)
 if strings.contains(prompt, `"method":"session/set_model"`) {
  if !strings.contains(prompt, `"sessionId":"fixture"`) { _exit(95) }
  if strings.contains(prompt, `"modelId":"rejected-model"`) {
   send(`{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"model denied"}}` + "\n")
   return
  }
  if !strings.contains(prompt, `"modelId":"test-model"`) { _exit(95) }
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  prompt = line()
  if !strings.contains(prompt, `"method":"session/prompt"`) || !strings.contains(prompt, `"text":"model-check`) { _exit(95) }
  if strings.contains(prompt, `"text":"model-check-muse"`) && (len(os.args) != 4 || os.args[2] != "--model" || os.args[3] != "test-model") { _exit(97) }
  if strings.contains(prompt, `"text":"model-check-kiro"`) && (len(os.args) != 4 || os.args[2] != "--agent" || os.args[3] != "test-agent") { _exit(97) }
  if strings.contains(prompt, `"text":"model-check-opencode"`) && (!strings.contains(config, `"model":"test-model"`) || !strings.contains(config, `"small_model":"test-model"`) || !strings.contains(config, `"share":"disabled"`) || !strings.contains(config, `"autoupdate":false`) || !strings.contains(config, `"*":"ask"`) || !strings.contains(config, `"edit":"ask"`) || !strings.contains(config, `"bash":"ask"`) || !strings.contains(config, `"webfetch":"ask"`)) { _exit(96) }
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello"}}}}` + "\n")
  if version == "2" { send(`{"jsonrpc":"2.0","id":4,"result":{}}` + "\n" + `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}` + "\n") } else { send(`{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}` + "\n") }
  return
 }
 if !strings.contains(prompt, `"method":"session/prompt"`) || strings.contains(prompt, `"text":"model-check"`) { _exit(95) }
 if strings.contains(prompt, "cancel-complete:") {
  signal(15, rawptr(uintptr(1)))
  mark("complete.ready", "")
  cancel := line()
  if cancel != `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"fixture"}}` { _exit(89) }
  if input_at != input_end { _exit(89) }
  n := read(0, &input_buffer[0], uint(len(input_buffer)))
  if n != 0 { _exit(89) }
  mark("complete.observed", "complete")
  return
 }
 if strings.contains(prompt, `"text":"opencode-default"`) && (!strings.contains(config, `"share":"disabled"`) || !strings.contains(config, `"autoupdate":false`) || !strings.contains(config, `"*":"ask"`) || !strings.contains(config, `"edit":"ask"`) || !strings.contains(config, `"bash":"ask"`) || !strings.contains(config, `"webfetch":"ask"`) || strings.contains(config, `"model":`) || strings.contains(config, `"small_model":`)) { _exit(96) }
 if strings.contains(prompt, `"text":"load-check"`) && !strings.contains(session, `"method":"session/load"`) { _exit(95) }
 if strings.contains(prompt, `"text":"hello"`) && !strings.contains(session, `"method":"session/new"`) { _exit(95) }
 if strings.contains(prompt, `"text":"stall-reader"`) {
  // Ignore SIGTERM so shutdown must escalate and reap the leader.
  signal(15, rawptr(uintptr(1)))
  sleep(5)
  return
 }
 if strings.contains(prompt, `"text":"eof"`) { return }
 if strings.contains(prompt, `"text":"structured-flood"`) {
  objects: [2999]u8
  for i in 0..<1000 {
   objects[i*3] = '{'; objects[i*3+1] = '}'
   if i < 999 { objects[i*3+2] = ',' }
  }
  for _ in 0..<400 {
   send(`{"jsonrpc":"2.0","method":"ignored","params":[`)
   send(string(objects[:]))
   send("]}\n")
  }
  send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"mid-frame-eof"`) {
  send(`{"jsonrpc":"2.0","method":"session/update"`)
  return
 }
 if strings.contains(prompt, `"text":"split-utf"`) {
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"` + "\xe2")
  sleep(1)
  send("\x82\xac" + `"}}}}` + "\n" + `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"late-update"`) {
  send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n" + `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"late"}}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"tail-eof"`) {
  send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n" + `{"jsonrpc":"2.0","method":`)
  return
 }
 if strings.contains(prompt, `"text":"duplicate"`) {
  send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n" + `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"unsupported-output"`) {
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_audio"}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"handoff-case"`) && !strings.contains(prompt, `"prompt":[{"type":"text","text":"handoff-case"},{"type":"text","text":"handoff-marker"}]`) { _exit(89) }
 if strings.contains(prompt, "overflow-case:") {
  prefix := `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"fixture","prompt":[{"type":"text","text":"overflow-case:`
  suffix := `"}]}}`
  if len(prompt) != len(prefix) + (1024*1024-1000-len("overflow-case:")) + len(suffix) || !strings.has_prefix(prompt, prefix) || !strings.has_suffix(prompt, suffix) { _exit(89) }
  for i in len(prefix)..<len(prompt)-len(suffix) { if prompt[i] != 'a' { _exit(89) } }
 }
 if strings.contains(prompt, `"text":"held_prefix"`) {
  held_wire_bounded = true
  home := os.get_env("HOME", context.allocator)
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"`)
  send(home[:len(home)-1])
  send(`"}}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"`)
  block: [10000]u8
  for &c in block { c = 'x' }
  for _ in 0..<90 { send(string(block[:])) }
  send(`"}}}}` + "\n")
  for i in 0..<9 {
   send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message","messageId":"b","content":[{"type":"text","text":"`)
   digit := [1]u8{u8('0' + i)}
   send(string(digit[:]))
   send(`"}]}}}` + "\n")
  }
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"sink-oom"`) {
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"first"}}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"`)
  block: [10000]u8
  for &c in block { c = 'x' }
  for _ in 0..<10 { send(string(block[:])) }
  send(`"}}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"end_turn"`) || strings.contains(prompt, `"text":"refusal"`) {
  reason := "end_turn"
  if strings.contains(prompt, `"text":"refusal"`) { reason = "refusal" }
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"`)
  send(reason)
  send(`","_meta":{"agentGatewayV2":{"usage":{"inputTokens":4,"outputTokens":2}}}}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"terminal_only"`) {
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn","_meta":{"agentGatewayV2":{"resultText":"Authoritative answer","usage":{"inputTokens":4,"outputTokens":2}}}}}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"ack-eof"`) { send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n"); return }
 if strings.contains(prompt, `"text":"replace"`) {
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"old"}}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message","messageId":"a","content":[{"type":"text","text":"ne"},{"type":"text","text":"w"}]}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"usage_update","used":40,"size":100}}}` + "\n")
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"usage_update","used":42,"size":100,"_meta":{"agentGateway":{"inputTokens":7,"outputTokens":3}}}}}` + "\n")
 }
 if strings.contains(prompt, `"text":"permission-combined"`) {
  send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"fixture","options":[]}}` + "\n" + `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  denial := line()
  if !strings.contains(denial, `"id":40`) || !strings.contains(denial, `"outcome":"cancelled"`) { _exit(93) }
  return
 }
 if strings.contains(prompt, `"text":"permission-interleaved"`) {
  send(`{"jsonrpc":"2.0","id":"`)
  for _ in 0..<100000 { send("p") }
  send(`","method":"session/request_permission","params":{"sessionId":"fixture","options":[]}}` + "\n")
  send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  denial := line()
  if len(denial) < 100000 || !strings.contains(denial, `"outcome":"cancelled"`) { _exit(93) }
  for i in 0..<100000 { if denial[len(`{"jsonrpc":"2.0","id":"`)+i] != 'p' { _exit(93) } }
  return
 }
 if strings.contains(prompt, `"text":"peer-calls"`) {
  send(`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"fixture","options":[]}}` + "\n" + `{"jsonrpc":"2.0","id":41,"method":"fs/read_text_file","params":{}}` + "\n")
  permission := line()
  unsupported := line()
  if !strings.contains(permission, `"id":40`) || !strings.contains(permission, `"outcome":"cancelled"`) { _exit(93) }
  if !strings.contains(unsupported, `"id":41`) || !strings.contains(unsupported, `-32601`) { _exit(94) }
 }
 if strings.contains(prompt, `"text":"wrong-id"`) {
  send(`{"jsonrpc":"2.0","id":99,"result":{"stopReason":"end_turn"}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"wrong-session"`) {
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"bad"}}}}` + "\n" + `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n")
  return
 }
 if strings.contains(prompt, `"text":"peer-error"`) {
  send(`{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"failure"}}` + "\n")
  return
 }
 if !strings.contains(prompt, `"text":"replace"`) && !strings.contains(prompt, `"text":"textless"`) {
  send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello"}}}}` + "\n")
 }
 if version == "2" {
  send(`{"jsonrpc":"2.0","id":3,"result":{}}` + "\n")
  if strings.contains(prompt, `"text":"idle-error"`) {
   send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"invalid"}}}` + "\n")
  } else {
   send(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}` + "\n")
  }
 } else { send(`{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}` + "\n") }
}
