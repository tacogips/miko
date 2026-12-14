package agent

// Offline scripted driver. It implements the same callbacks as a provider and
// never sleeps, spawns, reads files or touches the network. Delays advance a
// virtual clock with saturating arithmetic. A Script is consumed once, in order;
// the host serializes access to it.

import "core:mem"

scripted_driver :: proc(script: ^Script) -> Driver {
	return Driver {
		ctx = script,
		open = scripted_open,
		prompt = scripted_prompt,
		close = scripted_close,
		wait = scripted_wait,
	}
}

@(private = "file")
add_saturating :: proc(a, b: u64) -> u64 {
	if a > max(u64) - b {
		return max(u64)
	}
	return a + b
}

@(private = "file")
scripted_open :: proc(
	ctx: rawptr,
	config: Session_Config,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	handle: rawptr,
	err: Agent_Error,
) {
	s := (^Script)(ctx)
	s.opens += 1
	if s.opens > 1 {
		return nil, Agent_Error{kind = .Internal, message = "script already opened"}
	}
	if s.open_error.kind != .None {
		return nil, s.open_error
	}
	return s, {}
}

@(private = "file")
scripted_prompt :: proc(
	handle: rawptr,
	input: Turn_Input,
	attempt: u32,
	sink: Event_Sink,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	result: Turn_Result,
	err: Agent_Error,
) {
	s := (^Script)(handle)
	s.prompts += 1
	for s.cursor < len(s.steps) {
		step := s.steps[s.cursor]
		s.cursor += 1
		switch step.kind {
		case .Emit:
			if cancel.requested != nil && cancel.requested(cancel.ctx) {
				return {}, Agent_Error{kind = .Cancelled}
			}
			if sink.emit != nil && !sink.emit(sink.ctx, step.event) {
				return {}, Agent_Error{kind = .Cancelled}
			}
		case .Delay:
			s.elapsed_ms = add_saturating(s.elapsed_ms, step.delay_ms)
			if cancel.requested != nil && cancel.requested(cancel.ctx) {
				return {}, Agent_Error{kind = .Cancelled}
			}
		case .Fail:
			return {}, step.err
		case .Finish:
			return step.result, {}
		}
	}
	return {}, Agent_Error{kind = .Internal, message = "script exhausted"}
}

@(private = "file")
scripted_close :: proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error {
	s := (^Script)(handle)
	s.closes += 1
	return s.close_error
}

@(private = "file")
scripted_wait :: proc(ctx: rawptr, ms: u64, cancel: Cancel) -> bool {
	s := (^Script)(ctx)
	s.elapsed_ms = add_saturating(s.elapsed_ms, ms)
	return !(cancel.requested != nil && cancel.requested(cancel.ctx))
}
