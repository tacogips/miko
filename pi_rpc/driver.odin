package pi_rpc

// Pi RPC driver. Authority comes from Options, one request is issued, display
// and usage are bounded, one terminal decision is taken and the child, its
// pipes and the private scratch are released on every path.
//
//   open    validates authority and starts the monotonic turn deadline
//   prompt  latches once, encodes every command before spawning, launches one
//           child, exchanges get_state, optional set_model and one prompt, then
//           closes stdin and demands EOF and a clean exit
//   close   wipes the per-turn storage and reports a deferred cleanup failure
//
// Streaming and settlement logic is in machine.odin, frame decoding in
// frames.odin, byte framing in this file's feed.

import "core:mem"
import "core:os"
import "core:sys/posix"
import "../agent"
import "../process"
import "../wire"

CHUNK_BYTES :: 64 * 1024
ERROR_MESSAGE_BUF_BYTES :: 192
ID_BUF_BYTES :: 32
POLL_WAIT_MS :: 5 // readiness wait while waiting for the child to exit
READY_SLICE_MS :: 10 // longest single readiness wait inside the pump loop

Handle :: struct {
	options:       ^Options,
	config:        agent.Session_Config,
	deadline:      u64,
	arena:         wire.Wipe_Arena,
	alloc:         mem.Allocator,
	prompted:      bool,
	closed:        bool,
	cleanup_error: agent.Agent_Error,
	message:       [ERROR_MESSAGE_BUF_BYTES]u8, // sanitized provider error text, valid until the handle dies
}

Turn :: struct {
	h:                                       ^Handle,
	m:                                       Machine,
	owner:                                   Launch,
	frame, chunk:                            []u8,
	frame_len:                               int,
	counters:                                wire.Stream_Counters,
	frames:                                  int,
	eof, draining:                           bool,
	out:                                     []u8,
	out_at:                                  int,
	is_prompt:                               bool,
	command_bytes, command_limit:            u64,
	elide:                                   wire.Elide,
	seq:                                     u64, // sequence number of the prompt command
	id_buf:                                  [ID_BUF_BYTES]u8,
	await_id, await_cmd, expect_model:       string,
	await_active, resp_done:                 bool,
	state_frame, model_frame, prompt_frame:  []u8,
	text:                                    [dynamic]u8,
	tmp:                                     wire.Wipe_Arena,
	tmp_alloc:                               mem.Allocator,
	sink:                                    agent.Event_Sink,
	cancel:                                  agent.Cancel,
	tools:                                   ^agent.Tool_Ledger, // empty at .Locked
	deadline:                                u64,
	a:                                       mem.Allocator,
}

driver :: proc(options: ^Options) -> agent.Driver {
	return {ctx = rawptr(options), open = open_session, prompt = prompt_turn, close = close_session, images = image_support}
}

// A checked concatenation: a failed allocation is reported, never truncated.
join2 :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(a) + len(b), alloc)
	if err != nil {
		return "", false
	}
	copy(buf, a)
	copy(buf[len(a):], b)
	return string(buf), true
}

proto :: proc(message: string) -> agent.Agent_Error {
	return {kind = .Protocol, message = message}
}

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	o := (^Options)(ctx)
	if stream_cancelled(cancel) {
		return nil, {kind = .Cancelled}
	}
	if e := validate_config(o, config); e.kind != .None {
		return nil, e
	}
	h, alloc_err := new(Handle, scratch)
	if alloc_err != nil {
		return nil, {kind = .OutOfMemory}
	}
	h.options = o
	h.config = config
	budget := o.turn_ms
	if budget == 0 {
		budget = TURN_DEFAULT_MS
	}
	h.deadline = process.now_ms() + budget
	wire.wipe_arena_init(&h.arena, scratch)
	h.alloc = wire.wipe_arena_allocator(&h.arena)
	return rawptr(h), {}
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return {kind = .Internal, message = "invalid pi RPC session"}
	}
	h.closed = true
	cleanup := h.cleanup_error
	wire.wipe_arena_destroy(&h.arena)
	return cleanup
}

record_cleanup_error :: proc(h: ^Handle, turn_error: ^agent.Agent_Error, cleanup: agent.Agent_Error) {
	if cleanup.kind == .None {
		return
	}
	if turn_error.kind == .None {
		turn_error^ = cleanup
	} else {
		h.cleanup_error = cleanup
	}
}

// --- sanitized provider errors ------------------------------------------------------

provider_message :: proc(buf: []u8, s: Summary) -> string {
	w := Writer{buf = buf}
	put(&w, "pi RPC provider error")
	if s.status != 0 {
		put(&w, " status=")
		put_uint(&w, u64(s.status))
	}
	switch s.code {
	case .Tpm:
		put(&w, " provider_error_code=tpm_rate_limit_exceeded")
	case .Rate:
		put(&w, " provider_error_code=rate_limit_exceeded")
	case .None:
	}
	if s.status == 429 {
		put(&w, " rate-limited; retryable")
	}
	return string(buf[:w.at])
}

fault_error :: proc(t: ^Turn) -> agent.Agent_Error {
	e: agent.Agent_Error
	switch t.m.fault {
	case .None:
		e = {kind = .Internal, message = "pi RPC turn state"}
	case .Protocol:
		e = proto("invalid pi RPC protocol state")
	case .Provider:
		s := t.m.summary
		e = {kind = .Transport, code = i64(s.status), message = provider_message(t.h.message[:], s), retryable = s.status == 429}
	case .Process:
		e = {kind = .Process, message = "pi RPC process failed"}
	case .Dialog:
		e = unsupported("pi RPC dialog cancelled")
	case .Tool:
		e = unsupported("pi RPC tool activity rejected")
	case .Cancelled:
		e = {kind = .Cancelled}
	case .Timeout:
		e = timeout_error()
	case .Memory:
		e = {kind = .OutOfMemory}
	case .Empty:
		e = {kind = .EmptyResponse, message = "pi RPC returned no text"}
	}
	e.unknown_outcome = machine_unknown(t.m)
	return e
}

fault_for :: proc(e: agent.Agent_Error) -> Fault {
	#partial switch e.kind {
	case .Cancelled:
		return .Cancelled
	case .OutOfMemory:
		return .Memory
	case .Protocol:
		return .Protocol
	case .Transport:
		if e.code == TIMEOUT_CODE {
			return .Timeout
		}
	}
	return .Process
}

// --- writing --------------------------------------------------------------------------

// Starts one command: its bytes are written while the child's output is read,
// so a chatty child cannot deadlock a large prompt.
begin_send :: proc(t: ^Turn, frame: []u8, seq: u64, command: string, prompt: bool) -> agent.Agent_Error {
	total, ok := wire.accept_count(t.command_bytes, u64(len(frame)), t.command_limit)
	if !ok {
		return invalid("pi RPC command limit exceeded")
	}
	t.command_bytes = total
	t.out = frame
	t.out_at = 0
	t.is_prompt = prompt
	t.await_id = format_id(t.id_buf[:], seq)
	t.await_cmd = command
	t.await_active = true
	t.resp_done = false
	return {}
}

// A bounded best-effort write for abort and dialog responses, separate from
// the turn budget. Returns whether every byte was accepted.
quick_write :: proc(t: ^Turn, frame: []u8) -> bool {
	end := process.now_ms() + ABORT_MS
	at := 0
	for at < len(frame) {
		if process.now_ms() >= end {
			return false
		}
		n, status, _ := process.write_some(&t.owner.child, frame[at:])
		if n > 0 {
			at += n
			continue
		}
		#partial switch status {
		case .Would_Block, .Interrupted, .Progress:
			_ = process.wait_ready(&t.owner.child, true, false, POLL_WAIT_MS)
		case:
			return false
		}
	}
	return true
}

// The stream is intact when no command is half written and stdin is open.
stream_intact :: proc(t: ^Turn) -> bool {
	return t.out_at == len(t.out) && process.stdin_open(&t.owner.child)
}

respond_dialog :: proc(t: ^Turn, id: string) {
	if len(id) == 0 || len(id) > ID_LIMIT || !stream_intact(t) {
		return
	}
	frame, ok := encode_command(.Dialog_Response, 0, id, t.a)
	if !ok {
		return
	}
	total, within := wire.accept_count(t.command_bytes, u64(len(frame)), t.command_limit)
	if !within {
		return
	}
	t.command_bytes = total
	_ = quick_write(t, frame)
}

// Abort only an intact stream whose prompt was completely written.
try_abort :: proc(t: ^Turn) {
	if !t.is_prompt || t.seq == 0 || len(t.out) == 0 || !stream_intact(t) {
		return
	}
	frame, ok := encode_command(.Abort, t.seq + 1, "", t.a)
	if !ok {
		return
	}
	total, within := wire.accept_count(t.command_bytes, u64(len(frame)), t.command_limit)
	if !within {
		return
	}
	t.command_bytes = total
	_ = quick_write(t, frame)
}

warn :: proc(t: ^Turn, text: string) {
	if t.sink.emit != nil {
		_ = t.sink.emit(t.sink.ctx, {kind = .Warning, text = text})
	}
}

// --- frames --------------------------------------------------------------------------

on_dialog :: proc(t: ^Turn, f: Frame) -> agent.Agent_Error {
	warn(t, "pi RPC dialog cancelled")
	respond_dialog(t, f.id)
	_ = machine_fail(&t.m, .Dialog)
	return fault_error(t)
}

on_response :: proc(t: ^Turn, f: Frame) -> agent.Agent_Error {
	if !t.await_active || t.resp_done || !f.has_id || f.id != t.await_id || f.command != t.await_cmd {
		return proto("unexpected pi RPC response")
	}
	if t.out_at < len(t.out) {
		return proto("pi RPC response before its command was written")
	}
	t.await_active = false
	t.resp_done = true
	if !f.success {
		if t.await_cmd == "prompt" {
			_ = machine_fail(&t.m, .Process, true)
			return {kind = .Process, message = "pi RPC prompt rejected"}
		}
		return {kind = .Process, message = "pi RPC command rejected"}
	}
	switch t.await_cmd {
	case "prompt":
		switch f.disposition {
		case .Started:
			if !machine_started(&t.m) {
				return proto("unexpected pi RPC prompt state")
			}
		case .Handled:
			if !machine_handled(&t.m) {
				return proto("unexpected pi RPC prompt state")
			}
		case .None, .Other:
			return proto("invalid pi RPC prompt disposition")
		}
	case "set_model":
		if (f.has_provider && f.provider != PROVIDER_NAME) || (f.has_model && f.model_id != t.expect_model) || (f.has_alt && f.alt_id != t.expect_model) {
			return agent.model_error()
		}
	}
	return {}
}

tool_kind_of :: proc(name: string) -> agent.Tool_Kind {
	switch name {
	case "read", "ls":
		return .Read
	case "grep", "find":
		return .Search
	case "edit", "write":
		return .Edit
	case "bash":
		return .Execute
	}
	return .Other
}

// One tool frame of a tool level. The lifecycle machine does not change.
on_tool :: proc(t: ^Turn, f: Frame) -> agent.Agent_Error {
	if f.tool_event == .Ignored {
		return {}
	}
	if t.m.phase != .Streaming && t.m.phase != .Retrying && t.m.phase != .Fresh {
		return proto("unexpected pi RPC tool event")
	}
	if !f.tool_valid {
		return proto("invalid pi RPC tool event")
	}
	kind := tool_kind_of(f.tool_name)
	change: agent.Tool_Change
	status: agent.Tool_Status
	if f.tool_event == .Start {
		change, status = agent.tool_ledger_start(t.tools, f.tool_id, kind)
	} else {
		kind, change, status = agent.tool_ledger_end(t.tools, f.tool_id, kind, !f.tool_failed)
	}
	switch status {
	case .Ok:
	case .Bad_Id:
		return proto("invalid pi RPC tool ID")
	case .Limit:
		return proto("too many pi RPC tool records")
	case .Memory:
		return {kind = .OutOfMemory}
	}
	if change != .None && t.sink.emit != nil && !t.sink.emit(t.sink.ctx, {kind = .Warning, text = agent.tool_text(kind, change)}) {
		return {kind = .Cancelled, message = "sink refused"}
	}
	return {}
}

account_unknown_blocks :: proc(t: ^Turn, message: wire.Json) -> agent.Agent_Error {
	content, _ := wire.json_get(message, "content")
	for block in content.items {
		typ, _, _ := wire.json_string(block, "type")
		switch typ {
		case "text", "image", "thinking", "toolCall": continue
		}
		id, _, ok := wire.json_string(block, "id")
		if !ok do return proto("invalid pi RPC tool ID")
		if agent.activity_rule(t.h.config.access, .Unknown, id != "") == .Count {
			if e := on_tool(t, {tool_id = id, tool_event = .Start, tool_valid = true}); e.kind != .None do return e
		}
	}
	return {}
}

handle_frame :: proc(t: ^Turn, f: Frame) -> agent.Agent_Error {
	m := &t.m
	if m.terminal {
		return proto("pi RPC output after the decision")
	}
	activity := f.activity
	if f.kind == .Tool do activity = .Tool
	if f.kind == .Unknown do activity = .Unknown
	rule := agent.activity_rule(t.h.config.access, activity, f.tool_id != "")
	if rule == .Stop {
		_ = machine_fail(m, .Tool)
		return fault_error(t)
	}
	if activity == .Unknown && rule == .Count {
		if f.kind == .Unknown || f.kind == .Inert do return on_tool(t, f)
	}
	if t.h.config.access != .Locked {
		if e := account_unknown_blocks(t, f.message); e.kind != .None do return e
		for message in f.messages {
			if e := account_unknown_blocks(t, message); e.kind != .None do return e
		}
	}
	accepted := true
	switch f.kind {
	case .Invalid, .Unknown:
		return proto("unknown pi RPC event")
	case .Inert:
		return {}
	case .Tool:
		return on_tool(t, f)
	case .Dialog:
		return on_dialog(t, f)
	case .Response:
		return on_response(t, f)
	case .Delta:
		if !machine_delta(m, u64(len(f.text))) {
			accepted = false
		} else if len(f.text) > 0 {
			if !wire.append_wiped(&t.text, transmute([]u8)f.text) {
				return {kind = .OutOfMemory}
			}
			if t.sink.emit != nil && !t.sink.emit(t.sink.ctx, {kind = .TextDelta, text = f.text}) {
				return {kind = .Cancelled, message = "sink refused"}
			}
		}
	case .Failure:
		accepted = machine_failure(m, f.summary)
	case .Snapshot:
		accepted = machine_snapshot(m, f.usage)
	case .Agent_End:
		accepted = machine_agent_end(m, f.has_assistant, f.usage)
	case .Retry_Start:
		accepted = machine_retry_start(m)
	case .Retry_End:
		accepted = machine_retry_end(m, f.ok)
	case .Settled:
		accepted = machine_settled(m)
	}
	if !accepted {
		return proto("unexpected pi RPC event")
	}
	if m.terminal && !m.success {
		return fault_error(t)
	}
	return {}
}

process_frame :: proc(t: ^Turn, text: string) -> agent.Agent_Error {
	wire.wipe_arena_reset(&t.tmp)
	f, st := classify(text, t.tmp_alloc)
	switch st {
	case .Memory:
		return {kind = .OutOfMemory}
	case .Invalid:
		return proto("invalid pi RPC frame")
	case .None:
	}
	// After a provisional success or a handled prompt nothing more may arrive.
	if t.draining || t.m.phase == .Settled || t.m.phase == .Handled {
		return proto("pi RPC output after settlement")
	}
	return handle_frame(t, f)
}

// Splits only at LF, counts every byte before parsing, and keeps one reusable
// frame buffer. A frame is complete only at its LF; a trailing CR is dropped.
feed :: proc(t: ^Turn, data: []u8) -> agent.Agent_Error {
	rest := data
	for len(rest) > 0 {
		seg, has_lf := wire.next_segment(rest)
		stdout_limit := u64(STDOUT_LIMIT) if t.h.config.access == .Locked else u64(TOOL_STDOUT_LIMIT)
		if !wire.take_bytes(&t.counters, u64(len(seg)), has_lf, FRAME_LIMIT, stdout_limit) {
			return proto("pi RPC output limit exceeded")
		}
		copy(t.frame[t.frame_len:], seg)
		t.frame_len += len(seg)
		consumed := len(seg)
		if has_lf {
			consumed += 1
		}
		rest = rest[consumed:]
		if !has_lf {
			continue
		}
		n := t.frame_len
		t.frame_len = 0
		t.frames += 1
		if t.frames > FRAME_COUNT_LIMIT {
			return proto("too many pi RPC frames")
		}
		if n > 0 && t.frame[n - 1] == '\r' {
			n -= 1
		}
		if e := process_frame(t, string(t.frame[:n])); e.kind != .None {
			return e
		}
		if stream_cancelled(t.cancel) {
			return {kind = .Cancelled}
		}
	}
	return {}
}

// One bounded step: check authority, write, read, process, or wait.
pump :: proc(t: ^Turn) -> agent.Agent_Error {
	if stream_cancelled(t.cancel) {
		return {kind = .Cancelled}
	}
	now := process.now_ms()
	if now >= t.deadline {
		return timeout_error()
	}
	child := &t.owner.child
	progressed := false
	writing := t.out_at < len(t.out)
	if writing {
		n, status, werr := process.write_some(child, t.out[t.out_at:])
		if n > 0 {
			progressed = true
			if t.is_prompt && t.out_at == 0 {
				_ = machine_write(&t.m)
			}
			t.out_at += n
		}
		if stream_cancelled(t.cancel) {
			return {kind = .Cancelled}
		}
		#partial switch status {
		case .Progress, .Would_Block, .Interrupted:
		case .Broken_Pipe:
			return {kind = .Process, message = "pi RPC stdin closed"}
		case:
			return {kind = .Transport, code = i64(werr), message = "pi RPC write failed"}
		}
		writing = t.out_at < len(t.out)
	}
	if !t.eof {
		// At a tool level a tool child may hold stdout open after the leader
		// exited, hiding EOF. Everything the leader wrote was in the pipe before
		// this observation, so an empty pipe afterwards is the end of its output.
		gone := t.h.config.access != .Locked && process.inspect_exit(child).state != .Running
		n, status, rerr := process.read_some(child, t.chunk)
		if n > 0 {
			progressed = true
			chunk := t.chunk[:n]
			if t.elide.key != "" {
				chunk = wire.elide(&t.elide, chunk)
				if t.elide.dropped > agent.IMAGE_ECHO_LIMIT {
					return {kind = .Protocol, message = "pi RPC output limit exceeded"}
				}
			}
			if e := feed(t, chunk); e.kind != .None {
				return e
			}
		}
		#partial switch status {
		case .Progress, .Interrupted:
		case .Would_Block:
			if gone {
				t.eof = true
				progressed = true
			}
		case .Eof:
			t.eof = true
			progressed = true
		case:
			return {kind = .Transport, code = i64(rerr), message = "pi RPC read failed"}
		}
	}
	if !progressed {
		if t.eof && !writing {
			process.sleep_ms(POLL_WAIT_MS)
		} else {
			ready := process.wait_ready(child, writing, !t.eof, min(t.deadline - now, u64(READY_SLICE_MS)))
			if ready.failed {
				return {kind = .Transport, code = i64(ready.err), message = "pi RPC readiness failed"}
			}
		}
	}
	return {}
}

death_error :: proc(t: ^Turn) -> agent.Agent_Error {
	if t.frame_len > 0 {
		return proto("incomplete pi RPC frame")
	}
	return {kind = .Process, message = "pi RPC process exited unexpectedly"}
}

send_and_wait :: proc(t: ^Turn, frame: []u8, seq: u64, command: string, prompt := false) -> agent.Agent_Error {
	if e := begin_send(t, frame, seq, command, prompt); e.kind != .None {
		return e
	}
	for !t.resp_done {
		if e := pump(t); e.kind != .None {
			return e
		}
		if t.eof && !t.resp_done {
			return death_error(t)
		}
	}
	return {}
}

// Closes stdin and requires bounded EOF, no extra byte and a clean exit.
drain :: proc(t: ^Turn) -> agent.Agent_Error {
	t.draining = true
	t.out = nil
	t.out_at = 0
	process.close_stdin(&t.owner.child)
	for {
		if t.eof {
			if t.frame_len > 0 {
				return proto("incomplete pi RPC frame")
			}
			info := process.inspect_exit(&t.owner.child)
			switch info.state {
			case .Exited:
				if !info.clean {
					return {kind = .Process, code = info.code, message = "pi RPC process exited with failure status"}
				}
				return {}
			case .Lost:
				return {kind = .Transport, message = "child status unavailable"}
			case .Running:
			}
		}
		if e := pump(t); e.kind != .None {
			return e
		}
	}
}

run_exchange :: proc(t: ^Turn, model: string) -> (handled: bool, err: agent.Agent_Error) {
	if e := send_and_wait(t, t.state_frame, 1, "get_state"); e.kind != .None {
		return false, e
	}
	seq: u64 = 2
	if model != "" {
		t.expect_model = model
		if e := send_and_wait(t, t.model_frame, seq, "set_model"); e.kind != .None {
			return false, e
		}
		seq += 1
	}
	if !machine_setup_done(&t.m) {
		return false, {kind = .Internal, message = "pi RPC setup state"}
	}
	t.seq = seq
	if e := send_and_wait(t, t.prompt_frame, seq, "prompt", true); e.kind != .None {
		return false, e
	}
	for t.m.phase != .Settled && t.m.phase != .Handled {
		if e := pump(t); e.kind != .None {
			return false, e
		}
		if t.eof && t.m.phase != .Settled && t.m.phase != .Handled {
			return false, death_error(t)
		}
	}
	handled = t.m.phase == .Handled
	if e := drain(t); e.kind != .None {
		return false, e
	}
	if !machine_drained(&t.m) {
		return false, {kind = .Internal, message = "pi RPC terminal state"}
	}
	return handled, {}
}

// --- one turn ---------------------------------------------------------------------------

// Checks every encoded size before anything is allocated or spawned, then
// encodes the commands and allocates the frame, chunk and text buffers.
@(private)
prepare_turn_frames :: proc(t: ^Turn, model, prompt: string, images: []agent.Image_Input = nil) -> agent.Agent_Error {
	h := t.h
	prompt_seq: u64 = 2
	if model != "" {
		prompt_seq = 3
	}
	size_state := command_size(.Get_State, 1, "")
	size_model := 0
	if model != "" {
		size_model = command_size(.Set_Model, 2, model)
	}
	size_prompt := command_size(.Prompt, prompt_seq, prompt, images)
	t.command_limit = COMMAND_LIMIT + u64(image_member_bytes(images))
	if len(images) != 0 { t.elide.key = "data" }
	if u64(size_state) + u64(size_model) + u64(size_prompt) > t.command_limit {
		return invalid("pi RPC request too large")
	}
	ok: bool
	t.state_frame, ok = encode_command(.Get_State, 1, "", h.alloc)
	if !ok {
		return {kind = .OutOfMemory}
	}
	if model != "" {
		t.model_frame, ok = encode_command(.Set_Model, 2, model, h.alloc)
		if !ok {
			return {kind = .OutOfMemory}
		}
	}
	t.prompt_frame, ok = encode_command(.Prompt, prompt_seq, prompt, h.alloc, images)
	if !ok {
		return {kind = .OutOfMemory}
	}
	frame_err, chunk_err: mem.Allocator_Error
	t.frame, frame_err = make([]u8, FRAME_LIMIT, h.alloc)
	t.chunk, chunk_err = make([]u8, CHUNK_BYTES, h.alloc)
	if frame_err != nil || chunk_err != nil {
		return {kind = .OutOfMemory}
	}
	text_err: mem.Allocator_Error
	t.text, text_err = make([dynamic]u8, 0, 0, h.alloc)
	if text_err != nil {
		return {kind = .OutOfMemory}
	}
	return {}
}

// Resolves the scratch root and creates the private run directory with its
// home and tmp children. On success the caller owns removal of private_dir; on
// failure after mkdtemp this removes it before returning.
@(private)
create_private_dir :: proc(h: ^Handle, sink: agent.Event_Sink) -> (private_dir, home, tmp: string, err: agent.Agent_Error) {
	root := h.options.scratch_root
	if root == "" {
		root = os.get_env("TMPDIR", h.alloc)
	}
	if len(root) > 1 && root[len(root) - 1] == '/' {
		root = root[:len(root) - 1]
	}
	wd := h.options.working_dir
	if !process.abs_clean(root) || process.under(root, wd) || process.under(wd, root) {
		return "", "", "", invalid("invalid scratch root")
	}
	template, joined := join2(root, "/pi-XXXXXX", h.alloc)
	template_c, template_ok := process.to_cstr(template, h.alloc)
	if !joined || !template_ok {
		return "", "", "", {kind = .OutOfMemory}
	}
	if posix.mkdtemp(([^]byte)(template_c)) == nil {
		return "", "", "", {kind = .Transport, message = "private directory unavailable"}
	}
	dir := string(template_c)
	home_path, home_ok := join2(dir, "/home", h.alloc)
	tmp_path, tmp_ok := join2(dir, "/tmp", h.alloc)
	if !home_ok || !tmp_ok {
		_ = os.remove_all(dir)
		return "", "", "", {kind = .OutOfMemory}
	}
	if sink.protect != nil && !sink.protect(sink.ctx, dir) {
		_ = os.remove_all(dir)
		return "", "", "", {kind = .OutOfMemory}
	}
	if os.make_directory(home_path) != nil || os.make_directory(tmp_path) != nil {
		_ = os.remove_all(dir)
		return "", "", "", {kind = .Transport, message = "private directory setup failed"}
	}
	return dir, home_path, tmp_path, {}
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
		access := (^Handle)(handle).config.access
		if access == .Locked || access == .ReadOnly do result.unproven = {.Tools}
	}
	return
}

@(private = "file")
prompt_once :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator, ledger: ^agent.Tool_Ledger) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.prompted {
		return {}, {kind = .Internal, message = "invalid pi RPC prompt state"}
	}
	h.prompted = true
	if attempt != 1 {
		return {}, invalid("pi RPC allows one attempt")
	}
	if e := validate_config(h.options, h.config); e.kind != .None {
		return {}, e
	}
	if e := validate_input(input); e.kind != .None {
		return {}, e
	}
	if stream_cancelled(cancel) {
		return {}, {kind = .Cancelled}
	}
	if process.now_ms() >= h.deadline {
		return {}, timeout_error()
	}
	model, model_err := model_choice(h.options, h.config.model)
	if model_err.kind != .None {
		return {}, model_err
	}
	credential, credential_err := credential_choice(h.options, h.config)
	if credential_err.kind != .None {
		return {}, credential_err
	}

	t: Turn
	t.h = h
	t.tools = ledger
	t.a = h.alloc
	t.sink = sink
	t.cancel = cancel
	t.deadline = h.deadline
	if e := prepare_turn_frames(&t, model, input.prompt, input.images); e.kind != .None {
		return {}, e
	}
	wire.wipe_arena_init(&t.tmp, scratch)
	t.tmp_alloc = wire.wipe_arena_allocator(&t.tmp)
	defer wire.wipe_arena_destroy(&t.tmp)

	// Private scratch: HOME and temp paths for the child, removed with the turn.
	private_dir, home, tmp, dir_err := create_private_dir(h, sink)
	if dir_err.kind != .None {
		return {}, dir_err
	}
	defer {
		_ = os.remove_all(private_dir)
	}

	tools_csv := ""
	if names, _ := level_tools(h.config.access); len(names) > 0 {
		csv, csv_ok := admit_tools(h.options.allowed_tools, names, h.alloc)
		if !csv_ok {
			return {}, {kind = .OutOfMemory}
		}
		tools_csv = csv
	}
	if e := launch(&t.owner, h.options, model, credential, tools_csv, home, tmp, cancel, h.deadline, h.alloc); e.kind != .None {
		return {}, e
	}
	grace := h.options.grace_ms
	reap := h.options.reap_ms
	if grace == 0 {
		grace = GRACE_MAX_MS
	}
	if reap == 0 {
		reap = REAP_MAX_MS
	}
	grace = min(grace, u64(GRACE_MAX_MS))
	reap = min(reap, u64(REAP_MAX_MS))
	defer {
		close_err := shutdown(&t.owner, {}, grace, reap)
		_ = machine_release(&t.m)
		record_cleanup_error(h, &err, close_err)
	}

	handled: bool
	handled, err = run_exchange(&t, model)
	if err.kind != .None {
		if err.kind == .Cancelled || (err.kind == .Transport && err.code == TIMEOUT_CODE) {
			try_abort(&t)
		}
		if !t.m.terminal {
			_ = machine_fail(&t.m, fault_for(err))
		}
		err.unknown_outcome = machine_unknown(t.m)
		return {}, err
	}
	stop := "end_turn"
	if handled {
		stop = "handled"
	}
	return {result_text = string(t.text[:]), stop_reason = stop, usage = t.m.usage, allow_empty_text = handled}, {}
}

@(private)
image_support :: proc(_: rawptr, _: agent.Session_Config) -> agent.Image_Support {
 return {answer = .Yes, limits = agent.default_image_limits()}
}
