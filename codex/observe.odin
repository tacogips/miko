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
