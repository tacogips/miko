package codex

import "base:intrinsics"
import "core:unicode/utf8"

import "../process"

// Binding is assigned only on the pump after the matching turn/start reply.
// Hooks are synchronous on that pump. The context belongs to the embedding
// caller and must live through close.
Steer_Binding :: distinct u64

Steer_Command :: struct {
	binding: Steer_Binding,
	ordinal: u32,
	deadline_ms: u64, // absolute in the same monotonic clock as process.now_ms
	text: string, // borrowed through poll return and immediate frame encoding
}

Steer_Result :: enum u8 {None, Delivered, Failed, Unknown}

Steer_Hooks :: struct {
	ctx: rawptr,
	observe: proc(ctx: rawptr, binding: Steer_Binding), // zero invalidates
	poll: proc(ctx: rawptr, binding: Steer_Binding) -> (Steer_Command, bool),
	result: proc(ctx: rawptr, binding: Steer_Binding, ordinal: u32, result: Steer_Result),
}

STEER_MAX_ORDINAL :: 32
STEER_MAX_TEXT_BYTES :: 4096

@(private)
steer_hooks_valid :: proc(h: Steer_Hooks) -> bool {
	if h.observe == nil && h.poll == nil && h.result == nil {return h.ctx == nil}
	return h.observe != nil && h.poll != nil && h.result != nil
}

@(private)
steer_bindings: u64

@(private)
steer_binding_take :: proc() -> Steer_Binding {
	for {
		last := intrinsics.atomic_load_explicit(&steer_bindings, .Relaxed)
		if last == max(u64) {return 0}
		if _, ok := intrinsics.atomic_compare_exchange_strong_explicit(&steer_bindings, last, last + 1, .Relaxed, .Relaxed); ok {
			return Steer_Binding(last + 1)
		}
	}
}

@(private)
steer_publish :: proc(h: ^Handle) {
	if h.steer_hooks.observe == nil || h.steer.binding != 0 ||
	   !core_may_emit(&h.core) || cancel_requested(h.cancel) ||
	   !h.core.thread_bound || !h.core.turn_bound || h.thread_id == "" || h.turn_id == "" {
		return
	}
	h.steer.binding = steer_binding_take()
	if h.steer.binding != 0 {h.steer_hooks.observe(h.steer_hooks.ctx, h.steer.binding)}
}

@(private)
steer_report :: proc(h: ^Handle, result: Steer_Result) {
	ordinal := h.steer.pending
	if ordinal == 0 {return}
	h.steer.pending, h.steer.deadline_ms, h.steer.write = 0, 0, .None
	if result == .Unknown {h.steer.uncertain = true}
	h.steer_hooks.result(h.steer_hooks.ctx, h.steer.binding, ordinal, result)
}

@(private)
steer_revoke :: proc(h: ^Handle) {
	if h.steer.binding == 0 {return}
	outcome := steer_lost_result(h.steer.write)
	switch h.steer.write {
	case .None:
	case .Queued:
		// Steer is queued only when the outbox is empty, so its mark
		// remains first until its last byte is sent. Preserve any later
		// approval responses and adjust their marks.
		if len(h.marks) != 0 && h.marks[0].steer {
			after := h.marks[0].end
			n := copy(h.outbox.data[:h.outbox.n], h.outbox.data[after:h.outbox.n])
			wb_truncate(&h.outbox, n)
			ordered_remove(&h.marks, 0)
			for &mark in h.marks {
				mark.start -= after
				mark.end -= after
			}
			h.out_off = 0
		}
	case .Partial:
		// Interrupt cannot cross a partial JSON-RPC frame. Shut down
		// the writer and let the existing bounded teardown reap it.
		process.close_stdin(&h.child)
		wb_clear(&h.outbox)
		h.out_off = 0
		clear(&h.marks)
	case .Sent:
	}
	if outcome != .None {steer_report(h, outcome)}
	h.steer.binding = 0
	h.steer_hooks.observe(h.steer_hooks.ctx, 0)
}

@(private)
steer_text_valid :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > STEER_MAX_TEXT_BYTES || !utf8.valid_string(s) {return false}
	for b in transmute([]u8)s {
		if b == 0 {return false}
	}
	return true
}

@(private)
steer_poll :: proc(h: ^Handle, now, turn_deadline: u64) {
	if h.steer.binding == 0 || !core_may_emit(&h.core) || !process.stdin_open(&h.child) {return}
	if h.steer.pending != 0 {
		if now >= h.steer.deadline_ms {
			if h.steer.write == .Queued {
				// A timeout before any bytes is definite. Invalidate this
				// binding so a queued command cannot be resurrected.
				steer_revoke(h)
			} else {
				fault(h, .Transport, process.ETIMEDOUT)
			}
		}
		return
	}
	if h.outbox.n != 0 || len(h.marks) != 0 || cancel_requested(h.cancel) {return}
	command, present := h.steer_hooks.poll(h.steer_hooks.ctx, h.steer.binding)
	if !present || command.ordinal <= h.steer.last {return}
	if command.binding != h.steer.binding {
		h.steer_hooks.result(h.steer_hooks.ctx, command.binding, command.ordinal, .Failed)
		return
	}
	if command.ordinal > STEER_MAX_ORDINAL {
		h.steer_hooks.result(h.steer_hooks.ctx, command.binding, command.ordinal, .Failed)
		return
	}
	h.steer.last = command.ordinal
	if command.deadline_ms <= now || cancel_requested(h.cancel) || !steer_text_valid(command.text) {
		h.steer_hooks.result(h.steer_hooks.ctx, command.binding, command.ordinal, .Failed)
		return
	}
	if !build_steer(&h.outbox, ID_INTERRUPT + command.ordinal, h.thread_id, h.turn_id, command.text) ||
	   u64(h.outbox.n) > h.limits.frame_bytes {
		wb_clear(&h.outbox)
		h.steer_hooks.result(h.steer_hooks.ctx, command.binding, command.ordinal, .Failed)
		return
	}
	h.steer.pending = command.ordinal
	h.steer.deadline_ms = min(command.deadline_ms, turn_deadline)
	h.steer.write = .Queued
	if enqueue_frame(h, 0, .Init, false) {
		h.marks[0].steer = true
	}
}

@(private)
steer_reply :: proc(h: ^Handle, e: Env) -> bool {
	if h.steer_hooks.result == nil {return false}
	if e.id_kind != .Int && h.steer.pending != 0 {
		steer_report(h, .Unknown)
		fault(h, .Protocol, P_RESULT)
		return true
	}
	if e.id_kind != .Int || e.id.i <= ID_INTERRUPT {return false}
	id := e.id.i - ID_INTERRUPT
	pending := h.steer.pending
	if id < i64(pending) || (pending == 0 && id <= i64(h.steer.last)) {
		return true // a previously resolved ID carries no new authority
	}
	if pending == 0 {return false}
	if process.now_ms() >= h.steer.deadline_ms {
		fault(h, .Transport, process.ETIMEDOUT)
		return true
	}
	turn, found, valid := nonblank_string(e.result, "turnId")
	accepted := e.shape == .Result && e.result.kind == .Object && found && valid && turn == h.turn_id
	result := steer_reply_result(h.steer.write, id == i64(pending), accepted, e.shape == .Error)
	steer_report(h, result)
	if result == .Unknown {fault(h, .Protocol, P_RESULT)}
	return true
}
