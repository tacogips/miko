package codex

// Read-only view of a live session for the owner of the opaque handle that
// driver().open returned. See peer-observation.md for the reviewed contract.

// Peer_Observation is a copied value that exposes no session contents. It may
// outlive the handle.
Peer_Observation :: struct {
	has_denials:     bool, // at least one server request has been denied so far
	thread_id_bytes: int, // decoded UTF-8 length of the thread id
}

// observe_peer reads two facts from a session without changing it. A nil handle
// returns a zero value and false, which does not establish a clean session.
//
// The only other supported input is a live handle from this package's driver.
// The serialized owner may call this after a successful open, before prompt,
// inside a synchronous prompt event callback and after prompt returns, until
// close begins. Calls during open, after a failed open, concurrently, during or
// after close, or with a foreign or stale pointer are unsupported because the
// pointer is not validated.
observe_peer :: proc(handle: rawptr) -> (observation: Peer_Observation, available: bool) {
	h := (^Handle)(handle)
	if h == nil {
		return {}, false
	}
	return Peer_Observation{has_denials = h.core.denials > 0, thread_id_bytes = len(h.thread_id)}, true
}

// Interruption_Receipt describes the accepted terminal and evidence seen by
// the prompt. A separate successful close is required to establish cleanup.
Interruption_Receipt :: enum u8 {Unavailable, Interrupted_No_Tools}

// observe_interruption copies a receipt after prompt returns and before close
// begins. The serialized owner must pass the exact live handle from a
// successful driver open. Nil, pre-prompt and synchronous prompt callbacks
// yield Unavailable. Foreign, stale, concurrent and closing handles are
// unsupported. This reads the handle without polling or changing it.
observe_interruption :: proc(handle: rawptr) -> Interruption_Receipt {
	h := (^Handle)(handle)
	if h == nil || h.closed || h.busy {
		return .Unavailable
	}
	c := &h.core
	if !c.handle_out || c.closed || !c.prompted || !c.sent || !c.thread_bound || !c.turn_bound || !c.acked ||
	   h.thread_id == "" || h.turn_id == "" || c.phase != .Stopped || !c.sealed || !c.done || c.pending != 0 ||
	   c.terminal != .Interrupted || c.verdict != .Cancelled || c.reason != .Cancelled ||
	   c.rejected || c.unknown || c.retryable || c.granted {
		return .Unavailable
	}
	if h.sink_stopped || h.lost || h.reap_fault || h.reaped || h.overrun || h.eof || c.unconsumed ||
	   (c.exited && !c.clean) || h.fail_code != 0 || h.rejects != 0 {
		return .Unavailable
	}
	if h.receipt_tool_activity || c.tool_seen || c.denials != 0 || h.tools.counts != {} ||
	   h.steer.uncertain || h.steer.pending != 0 || h.steer.write != .None || h.steer.binding != 0 {
		return .Unavailable
	}
	return .Interrupted_No_Tools
}
