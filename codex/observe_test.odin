package codex

// Feed the production frame pipeline and check the read-only projections.
// The separate consumer under tests/consumer covers real driver handles.

import "core:mem"
import "core:strings"
import "core:testing"

// expect_observation reads twice and requires the session to be byte for byte
// identical afterwards, including the queued output and retained identities.
@(private = "file")
expect_observation :: proc(t: ^testing.T, h: ^Handle, denied: bool, id_bytes: int, loc := #caller_location) {
	before, after: [size_of(Handle)]u8
	mem.copy(&before, h, size_of(Handle))
	outbox := strings.clone(outbox_text(h), context.temp_allocator)
	thread := strings.clone(h.thread_id, context.temp_allocator)
	turn := strings.clone(h.turn_id, context.temp_allocator)

	first, first_ok := observe_peer(h)
	want := Peer_Observation{has_denials = denied, thread_id_bytes = id_bytes}
	testing.expect(t, first_ok, loc = loc)
	testing.expect_value(t, first, want, loc = loc)
	testing.expect_value(t, first.has_denials, h.core.denials > 0, loc = loc)
	testing.expect_value(t, first.thread_id_bytes, len(h.thread_id), loc = loc)

	first.has_denials = !first.has_denials
	first.thread_id_bytes += 1
	second, second_ok := observe_peer(h)
	testing.expect(t, second_ok, loc = loc)
	testing.expect_value(t, second, want, loc = loc)

	mem.copy(&after, h, size_of(Handle))
	testing.expect(t, before == after, "observation changed the session", loc = loc)
	testing.expect_value(t, outbox_text(h), outbox, loc = loc)
	testing.expect_value(t, h.thread_id, thread, loc = loc)
	testing.expect_value(t, h.turn_id, turn, loc = loc)
}

@(private = "file")
to_thread_pending :: proc(h: ^Handle) {
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	feed_line(h, REPLY1)
	step(h, .Sent_Initialized)
	step(h, .Sent_Thread)
}

@(test)
test_observe_nil_is_unavailable :: proc(t: ^testing.T) {
	observation, available := observe_peer(nil)
	testing.expect(t, !available)
	testing.expect_value(t, observation, Peer_Observation{})
}

@(test)
test_observe_startup_denial_and_every_stage :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	expect_observation(t, h, false, 0)
	to_thread_pending(h)
	expect_observation(t, h, false, 0)

	feed_line(h, `{"id":"s","method":"item/commandExecution/requestApproval","params":{}}`)
	testing.expect_value(t, h.core.denials, 1)
	testing.expect_value(t, len(r.col.events), 0)
	expect_observation(t, h, true, 0)

	feed_line(h, REPLY2)
	testing.expect_value(t, h.core.phase, Phase.Ready)
	expect_observation(t, h, true, len("thr-1"))
	step(h, .Open_Done)
	step(h, .Prompt_Begin)
	h.busy = true
	expect_observation(t, h, true, len("thr-1"))
	step(h, .Sent_Turn)
	feed_line(h, REPLY3)
	feed_line(h, DONE)
	h.busy = false
	testing.expect_value(t, h.core.phase, Phase.Stopped)
	expect_observation(t, h, true, len("thr-1"))
	step(h, .Decide)
	expect_observation(t, h, true, len("thr-1"))
}

@(test)
test_observe_repeated_and_silent_denials :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_active(h)
	h.access = .ReadOnly
	expect_observation(t, h, false, len("thr-1"))

	// Unknown and foreign requests are counted without an event.
	feed_line(h, `{"id":1,"method":"some/unknown","params":{}}`)
	testing.expect_value(t, h.core.denials, 1)
	testing.expect_value(t, len(r.col.events), 0)
	expect_observation(t, h, true, len("thr-1"))
	feed_line(h, `{"id":2,"method":"item/fileChange/requestApproval","params":{"threadId":"thr-X","turnId":"turn-1"}}`)
	testing.expect_value(t, h.core.denials, 2)
	testing.expect_value(t, len(r.col.events), 0)
	expect_observation(t, h, true, len("thr-1"))

	feed_line(h, `{"id":3,"method":"item/fileChange/requestApproval","params":{` + SCOPE + `}}`)
	testing.expect_value(t, h.core.denials, 3)
	testing.expect_value(t, len(r.col.events), 1)
	expect_observation(t, h, true, len("thr-1"))
}

@(test)
test_observe_counts_decoded_thread_id_bytes :: proc(t: ^testing.T) {
	Case :: struct {
		encoded: string,
		bytes:   int,
	}
	cases := [?]Case{
		{"thr-ascii", 9},
		{`thr-\u00e9\u20ac`, 9},
		{`\ud83d\ude00`, 4},
		{"é€", 5},
		{strings.repeat("a", 4095, context.temp_allocator), 4095},
		{strings.repeat("a", 4096, context.temp_allocator), 4096},
		{strings.repeat("a", 4097, context.temp_allocator), 4097},
	}
	for c in cases {
		r: Rig
		testing.expect(t, rig_open(&r))
		h := r.h
		to_thread_pending(h)
		feed_line(h, strings.concatenate({`{"id":2,"result":{"thread":{"id":"`, c.encoded, `"}}}`}, context.temp_allocator))
		testing.expect_value(t, h.core.phase, Phase.Ready)
		expect_observation(t, h, false, c.bytes)
		rig_close(&r)
	}
}

@(test)
test_interruption_receipt_vetoes_conflicting_facts :: proc(t: ^testing.T) {
	r: Rig
	if !testing.expect(t, rig_open(&r)) {return}
	defer rig_close(&r)
	h := r.h
	to_active(h)
	feed_line(h, `{"method":"turn/completed","params":{` + SCOPE + `,"turn":{"id":"turn-1","status":"interrupted"}}}`)
	// A decoded terminal without a completed decision cannot issue a receipt.
	testing.expect_value(t, observe_interruption(h), Interruption_Receipt.Unavailable)
	step(h, .Decide)
	before, after: [size_of(Handle)]u8
	mem.copy(&before, h, size_of(Handle))
	for _ in 0 ..< 2 {
		testing.expect_value(t, observe_interruption(h), Interruption_Receipt.Interrupted_No_Tools)
	}
	mem.copy(&after, h, size_of(Handle))
	testing.expect(t, before == after)

	// Contradictions isolated here are unreachable in a normal clean prompt.
	vetoes := [?]^bool{&h.core.granted, &h.core.rejected, &h.core.retryable, &h.core.unknown,
	                  &h.core.tool_seen, &h.lost, &h.reap_fault, &h.overrun, &h.steer.uncertain}
	for veto in vetoes {
		veto^ = true
		testing.expect_value(t, observe_interruption(h), Interruption_Receipt.Unavailable)
		veto^ = false
	}
	counts := &h.tools.counts
	tool_counts := [?]^u32{&counts.started, &counts.finished, &counts.failed, &counts.denied}
	for count in tool_counts {
		count^ = 1
		testing.expect_value(t, observe_interruption(h), Interruption_Receipt.Unavailable)
		count^ = 0
	}
}
