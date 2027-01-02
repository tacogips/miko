#+private
package cursor

// Cursor CLI driver. Authority comes from Options, exactly one child is
// launched per handle, the stream is read to EOF under one monotonic budget and
// the child, its pipes and every staged byte are released on every path.
//
//   open    validates authority without spawning and starts the turn budget
//   prompt  admits one first attempt, launches once, closes stdin, frames and
//           validates stdout, observes the exit, releases the child once and
//           only then commits the staged result
//   close   clears the handle and reports a deferred cleanup failure
//
// Settlement decisions are in machine.odin, record decoding in frames.odin and
// stream.odin, process ownership in launch.odin.

import "core:mem"
import "../agent"
import "../process"
import "../wire"

Handle :: struct {
	options:       ^Options,
	conversation: agent.Conversation_Options,
	explicit_conversation: bool,
	config:        agent.Session_Config,
	start:         u64,
	prompted:      bool,
	closed:        bool,
	cleanup_error: agent.Agent_Error,
}

Turn :: struct {
	h:        ^Handle,
	s:        Stream,
	owner:    Launch,
	work:     wire.Wipe_Arena,
	work_a:   mem.Allocator,
	chunk:    []u8,
	eof:      bool,
	known:    process.Exit_State,
	released: bool,
}

open_session :: proc(ctx: rawptr, config: agent.Session_Config, cancel: agent.Cancel, scratch: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	o := (^Options)(ctx)
	if stream_cancelled(cancel) {
		return nil, cancelled_error()
	}
	if e := validate_config(o, config); e.kind != .None {
		return nil, e
	}
	conversation, explicit, conversation_error := resolve_conversation(o, config)
	if conversation_error.kind != .None { return nil, conversation_error }
	if available, memory_ok := paths_available(o, scratch); !available {
		if !memory_ok {
			return nil, {kind = .OutOfMemory}
		}
		return nil, invalid("cursor launcher or directories unavailable")
	}
	h, err := new(Handle, scratch)
	if err != nil {
		return nil, {kind = .OutOfMemory}
	}
	h.options = o
	h.config = config
	h.conversation, h.explicit_conversation = conversation, explicit
	h.start = process.now_ms()
	return rawptr(h), {}
}

close_session :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	h := (^Handle)(handle)
	if h == nil || h.closed {
		return {kind = .Internal, message = "invalid cursor session"}
	}
	cleanup := h.cleanup_error
	h^ = {}
	h.closed = true
	return cleanup
}

fault_of :: proc(e: agent.Agent_Error) -> Fault {
	#partial switch e.kind {
	case .Cancelled:
		return .Cancelled
	case .OutOfMemory:
		return .Memory
	case .EmptyResponse:
		return .Empty
	case .CloseTimeout:
		return .Release
	case .Transport:
		if e.code == TIMEOUT_CODE {
			return .Timeout
		}
		return .Protocol
	case .Process:
		return .Exit
	case .InvalidParams, .UnsupportedCapability, .UnsupportedProtocolVersion:
		return .Invalid
	}
	return .Protocol
}

// Latches the first failure and states whether execution may have happened.
// Nothing is ever retryable.
settle_failure :: proc(m: ^Machine, e: agent.Agent_Error) -> agent.Agent_Error {
	out := e
	_ = machine_fail(m, fault_of(e))
	out.unknown_outcome = machine_unknown(m^)
	out.retryable = false
	return out
}

// Reads stdout until EOF, then observes a clean exit. Stdin is closed at once.
run_stream :: proc(t: ^Turn) -> agent.Agent_Error {
	s := &t.s
	child := &t.owner.child
	process.close_stdin(child)
	for !t.eof {
		if e := check_live(s); e.kind != .None {
			return e
		}
		// At a tool level a tool child may hold stdout open after the leader
		// exited, hiding EOF. Everything the leader wrote was in the pipe before
		// this observation, so an empty pipe afterwards is the end of its output.
		gone := t.h.config.access != .Locked && process.inspect_exit(child).state != .Running
		n, status, rerr := process.read_some(child, t.chunk)
		#partial switch status {
		case .Progress:
			if e := stream_feed(s, t.chunk[:n]); e.kind != .None {
				return e
			}
		case .Would_Block, .Interrupted:
			if status == .Would_Block && gone {
				t.eof = true
				continue
			}
			wait := min(process.remaining_ms(s.deadline, process.now_ms()), u64(READY_SLICE_MS))
			ready := process.wait_ready(child, false, true, wait)
			if ready.failed {
				return {kind = .Transport, code = i64(ready.err), message = "cursor readiness failed"}
			}
		case .Eof:
			t.eof = true
		case:
			return {kind = .Transport, code = i64(rerr), message = "cursor read failed"}
		}
	}
	if e := stream_finish(s); e.kind != .None {
		return e
	}
	if !machine_eof(&s.m) {
		return {kind = .Internal, message = "cursor stream state"}
	}
	if s.m.phase == .Done {
		return proto("cursor stream ended without a terminal result")
	}
	for {
		if e := check_live(s); e.kind != .None {
			return e
		}
		info := process.inspect_exit(child)
		switch info.state {
		case .Exited:
			t.known = .Exited
			if !machine_exit(&s.m, info.clean) {
				return {kind = .Internal, message = "cursor exit state"}
			}
			if !info.clean {
				return {kind = .Process, code = info.code, message = "cursor exited with failure status"}
			}
			return {}
		case .Lost:
			t.known = .Lost
			return {kind = .Process, message = "cursor child status unavailable"}
		case .Running:
			process.sleep_ms(process.IDLE_SLEEP_MS)
		}
	}
}

// The one release of a spawned child.
release_turn :: proc(t: ^Turn) -> agent.Agent_Error {
	if t.released {
		return {}
	}
	t.released = true
	err, clean := shutdown(&t.owner, t.known)
	_ = machine_release(&t.s.m, clean)
	return err
}

copy_out :: proc(text: string, scratch: mem.Allocator) -> (string, bool) {
	if len(text) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(text), scratch)
	if err != nil {
		return "", false
	}
	copy(buf, text)
	return string(buf), true
}

// Model selection, prompt composition and every size check, before any launch.
@(private)
compose :: proc(t: ^Turn, input: agent.Turn_Input, r: ^Request) -> agent.Agent_Error {
	h := t.h
	c := h.config
	model_buf, merr := new(Model_Buf, t.work_a)
	if merr != nil {
		return {kind = .OutOfMemory}
	}
	model, model_ok := select_model(model_buf, c, input, h.options.effort_form)
	if !model_ok {
		return invalid("invalid resolved cursor model")
	}
	resume := h.conversation.resume_id
	build_request(r, h.options.executable, resume, model, "", c.access)
	if !request_fits(r^, prompt_length(c.system_prompt, input.prompt), h.options.home, h.options.tmp_dir) {
		return invalid("cursor request too large")
	}
	text := input.prompt
	if c.system_prompt != "" {
		total := len(c.system_prompt) + 2 + len(input.prompt)
		buf, err := make([]u8, total, t.work_a)
		if err != nil {
			return {kind = .OutOfMemory}
		}
		copy(buf, c.system_prompt)
		buf[len(c.system_prompt)] = '\n'
		buf[len(c.system_prompt) + 1] = '\n'
		copy(buf[len(c.system_prompt) + 2:], input.prompt)
		text = string(buf)
	}
	r.words[r.count - 1] = text
	return {}
}

// Every error of the attempt, cleanup errors included, is judged against the
// tools it started.
prompt_turn :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	ran: agent.Tool_Ledger // counts only, owns nothing
	result, err = prompt_once(handle, input, attempt, sink, cancel, scratch, &ran.counts)
	if err.kind != .None {
		return {}, agent.tool_ledger_error(&ran, err)
	}
	result.tools = ran.counts
	result.unproven = unproven_limits((^Handle)(handle).config.access)
	return result, {}
}

@(private = "file")
prompt_once :: proc(handle: rawptr, input: agent.Turn_Input, attempt: u32, sink: agent.Event_Sink, cancel: agent.Cancel, scratch: mem.Allocator, counts: ^agent.Tool_Counts) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.prompted {
		return {}, {kind = .Internal, message = "invalid cursor prompt state"}
	}
	h.prompted = true
	if attempt != 1 {
		return {}, {kind = .Internal, message = "cursor never relaunches"}
	}

	t: Turn
	t.h = h
	s := &t.s
	stream_init(s, scratch)
	defer stream_destroy(s)
	defer counts^ = s.tools.counts
	wire.wipe_arena_init(&t.work, scratch)
	t.work_a = wire.wipe_arena_allocator(&t.work)
	defer wire.wipe_arena_destroy(&t.work)
	s.sink = sink
	s.cancel = cancel
	s.resume = h.conversation.resume_id
	s.access, s.working_dir = h.config.access, h.config.working_dir
	if s.access != .Locked {
		s.line_limit, s.stdout_limit, s.record_limit = TOOL_FRAME_LIMIT, TOOL_STDOUT_LIMIT, TOOL_RECORD_LIMIT
	}
	elapsed := process.now_ms() - h.start
	s.deadline = process.now_ms() + process.remaining_ms(h.options.timeout_ms, elapsed)
	_ = machine_admit(&s.m)

	// Admission completes before any effect.
	if e := validate_config(h.options, h.config); e.kind != .None {
		_ = machine_reject(&s.m, .Invalid)
		return {}, e
	}
	if e := validate_input(input); e.kind != .None {
		_ = machine_reject(&s.m, .Invalid)
		return {}, e
	}
	if e := check_live(s); e.kind != .None {
		_ = machine_reject(&s.m, fault_of(e))
		return {}, e
	}
	req: Request
	if e := compose(&t, input, &req); e.kind != .None {
		_ = machine_reject(&s.m, fault_of(e))
		return {}, e
	}
	chunk_err, line_err: mem.Allocator_Error
	t.chunk, chunk_err = make([]u8, CHUNK_BYTES, t.work_a)
	s.line, line_err = make([]u8, int(s.line_limit) if s.line_limit != 0 else FRAME_LIMIT, t.work_a)
	if chunk_err != nil || line_err != nil {
		_ = machine_reject(&s.m, .Memory)
		return {}, {kind = .OutOfMemory}
	}

	if e := launch(&t.owner, h.options, req, cancel, s.deadline, t.work_a); e.kind != .None {
		if e.kind == .Process {
			_ = machine_launch_failed(&s.m)
		} else {
			_ = machine_reject(&s.m, fault_of(e))
		}
		return {}, e
	}
	if !machine_spawn(&s.m) {
		_ = release_turn(&t)
		return {}, {kind = .Internal, message = "cursor spawn state"}
	}

	err = run_stream(&t)
	if err.kind != .None {
		err = settle_failure(&s.m, err)
	}
	close_err := release_turn(&t)
	if close_err.kind != .None {
		if err.kind == .None {
			err = settle_failure(&s.m, close_err)
		} else {
			h.cleanup_error = close_err
		}
	}
	if err.kind != .None {
		return {}, err
	}

	// Release was clean. Publish only if still live, after the final evidence.
	if e := check_live(s); e.kind != .None {
		return {}, settle_failure(&s.m, e)
	}
	if h.explicit_conversation && (s.staged_id == "" ||
	   (h.conversation.mode == .Resume && s.staged_id != h.conversation.resume_id)) {
		return {}, settle_failure(&s.m, {kind = .Protocol, message = "cursor conversation ID missing or mismatched"})
	}
	if e := emit(s, {kind = .ResponseSnapshot, text = s.staged_text}); e.kind != .None {
		return {}, settle_failure(&s.m, e)
	}
	if s.usage.present != {} {
		if e := emit(s, {kind = .Usage, usage = s.usage}); e.kind != .None {
			return {}, settle_failure(&s.m, e)
		}
	}
	text, text_ok := copy_out(s.staged_text, scratch)
	id := s.staged_id if s.staged_id != "" else s.resume
	out_id, id_ok := copy_out(id, scratch)
	if !text_ok || !id_ok {
		return {}, settle_failure(&s.m, {kind = .OutOfMemory})
	}
	if !machine_commit(&s.m) {
		return {}, settle_failure(&s.m, {kind = .Internal, message = "cursor commit state"})
	}
	return {result_text = text, vendor_session_id = out_id, stop_reason = "end_turn", usage = s.usage}, {}
}
