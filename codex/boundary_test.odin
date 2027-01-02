package codex

// Offline unit tests of the pure core, the frame pipeline and the request
// encoders. No process is launched: frames are fed straight into the handle
// the pump uses, and the outbox is inspected as bytes. The boundary vectors
// mirror the examples at the end of proofs/Codex.lean.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

import "../agent"

// --- helpers -----------------------------------------------------------------------------------

Ev :: struct {
	kind:  agent.Event_Kind,
	text:  string,
	usage: agent.Usage,
}

Collector :: struct {
	events:  [dynamic]Ev,
	stop_at: int, // refuse the event that makes the count reach this value (0: never)
}

col_emit :: proc(ctx: rawptr, e: agent.Event) -> bool {
	c := (^Collector)(ctx)
	append(&c.events, Ev{e.kind, strings.clone(e.text, context.temp_allocator), e.usage})
	return !(c.stop_at > 0 && len(c.events) >= c.stop_at)
}

Rig :: struct {
	arena: mem.Dynamic_Arena,
	h:     ^Handle,
	col:   Collector,
}

rig_open :: proc(r: ^Rig, limits_edit: proc(l: ^Limits) = nil) -> bool {
	mem.dynamic_arena_init(&r.arena)
	a := mem.dynamic_arena_allocator(&r.arena)
	h, err := new(Handle, a)
	if err != nil {
		return false
	}
	limits, _ := resolve_options(nil)
	if limits_edit != nil {
		limits_edit(&limits)
	}
	h.trusted_profile = true
	if !init_handle(h, limits, a) {
		return false
	}
	// Match open_session ownership. release_handle wipes its owned strings.
	h.cwd_s = strings.clone("/w", a)
	h.codex_home = strings.clone("/w/codex-home", a)
	r.col.events = make([dynamic]Ev, context.temp_allocator)
	h.sink = agent.Event_Sink{ctx = &r.col, emit = col_emit}
	r.h = h
	return true
}

rig_close :: proc(r: ^Rig) {
	release_handle(r.h)
	mem.dynamic_arena_destroy(&r.arena)
}

feed_line :: proc(h: ^Handle, s: string) {
	text := strings.concatenate({s, "\n"}, context.temp_allocator)
	feed(h, transmute([]u8)text)
}

outbox_text :: proc(h: ^Handle) -> string {
	return string(h.outbox.data[:h.outbox.n])
}

REPLY1 :: `{"id":1,"result":{"codexHome":"/w/codex-home"}}`
REPLY2 :: `{"id":2,"result":{"thread":{"id":"thr-1"}}}`
REPLY3 :: `{"id":3,"result":{"turn":{"id":"turn-1"}}}`
SCOPE :: `"threadId":"thr-1","turnId":"turn-1"`
DELTA :: `{"method":"item/agentMessage/delta","params":{` + SCOPE + `,"delta":"Hel"}}`
DELTA2 :: `{"method":"item/agentMessage/delta","params":{` + SCOPE + `,"delta":"lo"}}`
DONE :: `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed"}}}`

// to_thread drives the handle to Ready (thread bound).
to_thread :: proc(h: ^Handle) {
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	feed_line(h, REPLY1)
	step(h, .Sent_Initialized)
	step(h, .Sent_Thread)
	feed_line(h, REPLY2)
}

// to_starting writes the turn: turn/start is fully sent and pending is 3.
to_starting :: proc(h: ^Handle) {
	to_thread(h)
	step(h, .Open_Done)
	step(h, .Prompt_Begin)
	step(h, .Sent_Turn)
}

to_active :: proc(h: ^Handle) {
	to_starting(h)
	feed_line(h, REPLY3)
}

events_text :: proc(r: ^Rig) -> string {
	b := strings.builder_make(context.temp_allocator)
	for e in r.col.events {
		if e.kind == .TextDelta {
			strings.write_string(&b, e.text)
		}
	}
	return strings.to_string(b)
}

// --- request correlation -------------------------------------------------------------------------

@(test)
test_reply_requires_typed_matching_id :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	testing.expect_value(t, h.core.pending, 1)

	feed_line(h, `{"id":"1","result":{"codexHome":"/w/codex-home"}}`) // string lookalike
	feed_line(h, `{"id":2,"result":{}}`) // future
	feed_line(h, `{"id":0,"result":{}}`)
	testing.expect_value(t, h.core.phase, Phase.Init)
	testing.expect_value(t, h.core.pending, 1)

	feed_line(h, REPLY1)
	testing.expect_value(t, h.core.phase, Phase.Negotiated)
	testing.expect_value(t, h.core.pending, 0)

	feed_line(h, REPLY1) // duplicate of a consumed reply
	testing.expect_value(t, h.core.phase, Phase.Negotiated)
	testing.expect_value(t, h.core.pending, 0)
	testing.expect_value(t, h.core.last_accept, 1)
}

@(test)
test_malformed_envelopes_fail_closed :: proc(t: ^testing.T) {
	lines := [?]string{
		`{"id":null,"result":{}}`,
		`{"result":{}}`,
		`{"id":1,"result":{},"error":{"code":1}}`,
		`{"id":1}`,
		`{"id":1,"error":{"code":"x"}}`,
		`{"id":1,"error":{}}`,
		`{"id":1.0,"result":{}}`,
		`{"id":1e0,"result":{}}`,
		`{"id":99999999999999999999,"result":{}}`,
		`{"id":true,"result":{}}`,
		`{"id":[1],"result":{}}`,
		`{"jsonrpc":"1.0","id":1,"result":{}}`,
		`{"method":"x","id":1,"result":{}}`,
		`{"method":"","params":{}}`,
		`{"method":5}`,
		`{"id":1,"id":1,"result":{}}`,
		`{"id":1,"result":{}} {}`,
		`[{"id":1,"result":{}}]`,
		`not json`,
		`{"id":1,"result":{`,
	}
	for line, i in lines {
		r: Rig
		testing.expect(t, rig_open(&r))
		h := r.h
		step(h, .Spawn)
		step(h, .Sent_Initialize)
		// Banner filtering applies only to non-JSON lines before initialization;
		// a line that starts a JSON object is always interpreted.
		feed_line(h, line)
		if line == `not json` {
			testing.expect_value(t, h.core.phase, Phase.Init) // plain startup banner
		} else {
			testing.expectf(t, h.core.phase == .Stopped, "line %d must fail closed", i)
			testing.expectf(t, h.core.reason == .Protocol, "line %d must be a protocol fault", i)
		}
		rig_close(&r)
	}
}

@(test)
test_error_reply_is_signed_and_consumed :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	feed_line(h, REPLY1)
	step(h, .Sent_Initialized)
	step(h, .Sent_Thread)
	feed_line(h, `{"id":2,"error":{"code":-32002,"message":"no"}}`)
	testing.expect_value(t, h.core.phase, Phase.Stopped)
	testing.expect_value(t, h.core.reason, Reason.Rpc)
	testing.expect_value(t, h.fail_code, i64(-32002))
}

@(test)
test_wrong_codex_home_and_unsafe_negotiation_are_rejected :: proc(t: ^testing.T) {
	bad := [?]string{
		`{"id":1,"result":{"codexHome":"/elsewhere"}}`,
		`{"id":1,"result":[]}`,
		`{"id":1,"result":{"codexHome":5}}`,
	}
	for line in bad {
		r: Rig
		testing.expect(t, rig_open(&r))
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		feed_line(r.h, line)
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		rig_close(&r)
	}
	bad_thread := [?]string{
		`{"id":2,"result":{}}`,
		`{"id":2,"result":{"thread":{"id":"  "}}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"threadId":"b"}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"approvalPolicy":"on-request"}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"sandbox":"workspace-write"}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"cwd":"/other"}}`,
	}
	for line in bad_thread {
		r: Rig
		testing.expect(t, rig_open(&r))
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		feed_line(r.h, REPLY1)
		step(r.h, .Sent_Initialized)
		step(r.h, .Sent_Thread)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Stopped, "must reject %s", line)
		rig_close(&r)
	}
	good := [?]string{
		`{"id":2,"result":{"threadId":"a"}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"threadId":"a","approvalPolicy":"never","sandbox":"read-only","cwd":"/w"}}`,
		`{"id":2,"result":{"thread":{"id":"a"},"sandbox":{"type":"readOnly"}}}`,
	}
	for line in good {
		r: Rig
		testing.expect(t, rig_open(&r))
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		feed_line(r.h, REPLY1)
		step(r.h, .Sent_Initialized)
		step(r.h, .Sent_Thread)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Ready, "must accept %s", line)
		testing.expect_value(t, r.h.thread_id, "a")
		rig_close(&r)
	}
}

@(test)
test_turn_reply_binds_identity_and_checks_echoes :: proc(t: ^testing.T) {
	bad := [?]string{
		`{"id":3,"result":{}}`,
		`{"id":3,"result":{"turn":{"id":"a"},"turnId":"b"}}`,
		`{"id":3,"result":{"turn":{"id":"a","threadId":"other"}}}`,
		`{"id":3,"result":{"turnId":"a","threadId":"other"}}`,
		`{"id":3,"result":{"turnId":""}}`,
	}
	for line in bad {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_starting(r.h)
		testing.expect_value(t, r.h.core.pending, 3)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Stopped, "must reject %s", line)
		testing.expect(t, !r.h.core.acked)
		rig_close(&r)
	}
	// Terminal-looking fields in the start result never complete the turn.
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_starting(r.h)
	feed_line(r.h, `{"id":3,"result":{"turn":{"id":"turn-1","status":"completed"},"turnId":"turn-1"}}`)
	testing.expect_value(t, r.h.core.phase, Phase.Active)
	testing.expect_value(t, r.h.core.terminal, Terminal.None)
	testing.expect_value(t, r.h.turn_id, "turn-1")
	testing.expect(t, r.h.core.acked)
	step(r.h, .Eof)
	step(r.h, .Decide)
	testing.expect_value(t, r.h.core.verdict, Verdict.Failed)
	testing.expect(t, r.h.core.unknown) // acknowledgement leaves uncertainty intact
}

// --- scope ---------------------------------------------------------------------------------------

@(test)
test_foreign_and_unscoped_notices_change_nothing :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_active(h)
	unrelated := [?]string{
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-X","delta":"F"}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-X","turnId":"turn-1","delta":"F"}}`,
		`{"method":"item/agentMessage/delta","params":{"turnId":"turn-1","delta":"F"}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","delta":"F"}}`,
		`{"method":"item/agentMessage/delta","params":{"delta":"F"}}`,
		`{"method":"item/agentMessage/delta"}`,
		`{"method":"turn/completed","params":{"threadId":"thr-X","turn":{"id":"turn-1","status":"completed"}}}`,
		`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-X","status":"failed"}}}`,
		`{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-X","turnId":"turn-1","tokenUsage":{"total":{"inputTokens":9}}}}`,
		`{"method":"item/reasoning/textDelta","params":{"threadId":"thr-1","turnId":"turn-X","itemId":"r1","delta":"F"}}`,
		`{"method":"error","params":{"threadId":"thr-X","turnId":"turn-1","willRetry":false}}`,
		`{"method":"item/started","params":{"threadId":"thr-1","turnId":"turn-X","item":{"type":"commandExecution"}}}`,
		`{"method":"unknown/notice","params":{}}`,
	}
	for line in unrelated {
		feed_line(h, line)
	}
	testing.expect_value(t, h.core.phase, Phase.Active)
	testing.expect_value(t, len(r.col.events), 0)
	testing.expect_value(t, h.core.events, 0)
	testing.expect(t, !h.have_usage)
	testing.expect(t, !h.core.tool_seen)
	// A foreign reasoning item ID must not suppress this turn's reasoning.
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r1","summary":["mine"]}}}`)
	testing.expect_value(t, len(r.col.events), 1)
	testing.expect_value(t, r.col.events[0].kind, agent.Event_Kind.ThinkingDelta)
	// Only the matching pair completes.
	feed_line(h, DELTA)
	feed_line(h, DONE)
	testing.expect_value(t, h.core.terminal, Terminal.Completed)
}

@(test)
test_conflicting_aliases_are_malformed :: proc(t: ^testing.T) {
	lines := [?]string{
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","thread":{"id":"thr-2"},"turnId":"turn-1","delta":"x"}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-1","turn":{"id":"turn-2"},"delta":"x"}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":5,"turnId":"turn-1","delta":"x"}}`,
		`{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turn":"turn-1","delta":"x"}}`,
	}
	for line in lines {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_active(r.h)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Stopped, "must fail: %s", line)
		testing.expect_value(t, r.h.core.reason, Reason.Protocol)
		testing.expect_value(t, len(r.col.events), 0)
		rig_close(&r)
	}
	// Agreeing aliases match.
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_active(r.h)
	feed_line(r.h, `{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","thread":{"id":"thr-1"},"turnId":"turn-1","turn":{"id":"turn-1"},"delta":"ok"}}`)
	testing.expect_value(t, events_text(&r), "ok")
}

// --- early delivery --------------------------------------------------------------------------------

@(test)
test_early_notices_are_replayed_once_in_order_after_binding :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	// Before turn/start is fully written nothing is retained.
	to_thread(h)
	feed_line(h, DELTA)
	testing.expect_value(t, len(h.early), 0)
	step(h, .Open_Done)
	step(h, .Prompt_Begin)
	step(h, .Sent_Turn)

	feed_line(h, DELTA)
	feed_line(h, `{"method":"item/agentMessage/delta","params":{"threadId":"thr-1","turnId":"turn-X","delta":"FOREIGN"}}`)
	feed_line(h, `{"method":"item/agentMessage/delta","params":{"threadId":"thr-X","turnId":"turn-1","delta":"FOREIGN"}}`)
	feed_line(h, DELTA2)
	feed_line(h, DONE)
	testing.expect_value(t, len(h.early), 4) // the other-thread notice is dropped at once
	testing.expect_value(t, len(r.col.events), 0)
	// A server request at ReadOnly is answered immediately and never queued.
	h.access = .ReadOnly
	feed_line(h, `{"id":3,"method":"item/commandExecution/requestApproval","params":{` + SCOPE + `}}`)
	testing.expect_value(t, outbox_text(h), "{\"id\":3,\"result\":{\"decision\":\"denied\"}}\n")
	testing.expect_value(t, len(r.col.events), 0)
	testing.expect_value(t, h.core.pending, 3) // the colliding ID did not touch the reply slot

	feed_line(h, REPLY3)
	testing.expect_value(t, events_text(&r), "Hello")
	testing.expect_value(t, h.core.terminal, Terminal.Completed)
	testing.expect_value(t, len(h.early), 0)
	testing.expect_value(t, h.core.early_pending, 0)
	feed_line(h, DELTA) // after the terminal nothing is delivered
	testing.expect_value(t, events_text(&r), "Hello")
	step(h, .Decide)
	testing.expect_value(t, h.core.verdict, Verdict.Success)
}

@(test)
test_early_overflow_and_failed_start_discard_the_queue :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_starting(h)
	h.core.early_max = 2
	feed_line(h, DELTA)
	feed_line(h, DELTA)
	testing.expect_value(t, h.core.phase, Phase.Starting)
	feed_line(h, DELTA)
	testing.expect_value(t, h.core.phase, Phase.Stopped)
	testing.expect_value(t, h.core.reason, Reason.Protocol)
	testing.expect_value(t, len(h.early), 0)

	r2: Rig
	testing.expect(t, rig_open(&r2))
	defer rig_close(&r2)
	to_starting(r2.h)
	feed_line(r2.h, DELTA)
	feed_line(r2.h, `{"id":3,"error":{"code":-32001,"message":"no"}}`)
	testing.expect_value(t, r2.h.core.phase, Phase.Stopped)
	testing.expect(t, r2.h.core.rejected)
	testing.expect_value(t, len(r2.h.early), 0)
	testing.expect_value(t, len(r2.col.events), 0)
	step(r2.h, .Decide)
	testing.expect(t, !r2.h.core.unknown) // a definitive rejection
}

// --- terminal evidence -------------------------------------------------------------------------------

@(test)
test_only_explicit_matching_completed_succeeds :: proc(t: ^testing.T) {
	Case :: struct {
		line:    string,
		verdict: Verdict,
		term:    Terminal,
		unknown: bool,
	}
	cases := [?]Case{
		{DONE, .Success, .Completed, false},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"failed"}}}`, .Failed, .Failed, false},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"interrupted"}}}`, .Cancelled, .Interrupted, false},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1"}}}`, .Failed, .Bad, true},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"weird"}}}`, .Failed, .Bad, true},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":7}}}`, .Failed, .Bad, true},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed","error":{"m":1}}}}`, .Failed, .Bad, true},
		{`{"method":"turn/completed","params":{"threadId":"thr-1","turnId":"turn-1"}}`, .Failed, .Bad, true},
	}
	for c, i in cases {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_active(r.h)
		feed_line(r.h, c.line)
		testing.expectf(t, r.h.core.phase == .Stopped, "case %d must stop", i)
		step(r.h, .Decide)
		testing.expectf(t, r.h.core.verdict == c.verdict, "case %d verdict", i)
		testing.expectf(t, r.h.core.terminal == c.term, "case %d terminal", i)
		testing.expectf(t, r.h.core.unknown == c.unknown, "case %d unknown", i)
		testing.expect(t, !r.h.core.retryable)
		// The first decision is final: a later conflicting terminal changes nothing.
		feed_line(r.h, `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"failed"}}}`)
		feed_line(r.h, DONE)
		testing.expectf(t, r.h.core.terminal == c.term, "case %d late terminal", i)
		rig_close(&r)
	}
}

@(test)
test_tool_activity_fails_closed :: proc(t: ^testing.T) {
	lines := [?]string{
		`{"method":"item/started","params":{` + SCOPE + `,"item":{"type":"commandExecution"}}}`,
		`{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"fileChange"}}}`,
		`{"method":"item/started","params":{` + SCOPE + `,"item":{"type":"mcpToolCall"}}}`,
		`{"method":"item/started","params":{` + SCOPE + `,"item":{"type":"webSearch"}}}`,
		`{"method":"item/commandExecution/outputDelta","params":{` + SCOPE + `,"delta":"x"}}`,
	}
	for line in lines {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_active(r.h)
		feed_line(r.h, line)
		feed_line(r.h, DONE)
		step(r.h, .Decide)
		testing.expectf(t, r.h.core.verdict == .Failed, "must fail: %s", line)
		testing.expect_value(t, r.h.core.reason, Reason.Unsupported)
		testing.expect(t, r.h.core.tool_seen)
		rig_close(&r)
	}
	// Plan and unrelated metadata are ignored.
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_active(r.h)
	feed_line(r.h, `{"method":"item/started","params":{` + SCOPE + `,"item":{"type":"plan"}}}`)
	feed_line(r.h, `{"method":"turn/started","params":{"threadId":"thr-1","turn":{"id":"turn-1"}}}`)
	testing.expect_value(t, r.h.core.phase, Phase.Active)
}

@(test)
test_locked_peer_requests_only_allow_harmless_error_replies :: proc(t: ^testing.T) {
	for req in ([?]struct {method: string, harmless: bool}{
		{"account/chatgptAuthTokens/refresh", true},
		{"attestation/generate", true},
		{"account/futureThing", false},
		{"some/unknown/request", false},
	}) {
		r: Rig
		if !testing.expect(t, rig_open(&r)) do return
		defer rig_close(&r)
		r.h.access = .Locked
		to_active(r.h)
		before := r.h.outbox.n
		line := strings.concatenate({`{"id":9,"method":"`, req.method, `","params":{}}`}, context.temp_allocator)
		feed_line(r.h, line)
		if req.harmless {
			testing.expect_value(t, r.h.core.phase, Phase.Active)
			testing.expect_value(t, outbox_text(r.h)[before:], `{"id":9,"error":{"code":-32601,"message":"method not supported"}}` + "\n")
		} else {
			testing.expect_value(t, r.h.core.phase, Phase.Stopped)
			testing.expect_value(t, r.h.core.reason, Reason.Unsupported)
			testing.expect_value(t, r.h.outbox.n, before)
		}
	}
}

// --- stream mapping ------------------------------------------------------------------------------------

@(test)
test_usage_is_exact_replaced_and_never_inferred :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_active(h)
	feed_line(h, `{"method":"thread/tokenUsage/updated","params":{` + SCOPE +
		`,"tokenUsage":{"total":{"inputTokens":7,"outputTokens":3,"cachedInputTokens":0,"totalTokens":42,"reasoningOutputTokens":1},"modelContextWindow":200000}}}`)
	testing.expect_value(t, len(r.col.events), 1)
	u := r.col.events[0].usage
	testing.expect_value(t, u.present, bit_set[agent.Usage_Field]{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window})
	testing.expect_value(t, u.input_tokens, u64(7))
	testing.expect_value(t, u.output_tokens, u64(3))
	testing.expect_value(t, u.cached_input_tokens, u64(0))
	testing.expect_value(t, u.total_tokens, u64(42)) // not input + output
	testing.expect_value(t, u.context_window, u64(200000))
	testing.expect_value(t, u.context_used, u64(0))
	testing.expect_value(t, u.cost_usd, f64(0))

	// A later report replaces; absent fields stay absent; zero is present.
	feed_line(h, `{"method":"thread/tokenUsage/updated","params":{` + SCOPE +
		`,"tokenUsage":{"total":{"inputTokens":0,"totalTokens":18446744073709551615},"modelContextWindow":null}}}`)
	testing.expect_value(t, h.last_usage.present, bit_set[agent.Usage_Field]{.Input, .Total})
	testing.expect_value(t, h.last_usage.input_tokens, u64(0))
	testing.expect_value(t, h.last_usage.total_tokens, max(u64))
	testing.expect_value(t, h.last_usage.output_tokens, u64(0))
	feed_line(h, `{"method":"thread/tokenUsage/updated","params":{` + SCOPE + `,"tokenUsage":{"total":{}}}}`)
	testing.expect_value(t, len(r.col.events), 2) // an empty report carries nothing to emit
}

@(test)
test_invalid_usage_counts_fail :: proc(t: ^testing.T) {
	bad := [?]string{
		`"inputTokens":18446744073709551616`,
		`"inputTokens":-1`,
		`"inputTokens":1.5`,
		`"inputTokens":"7"`,
		`"outputTokens":1e3`,
	}
	for field in bad {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_active(r.h)
		line := strings.concatenate({`{"method":"thread/tokenUsage/updated","params":{`, SCOPE, `,"tokenUsage":{"total":{`, field, `}}}}`}, context.temp_allocator)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Stopped, "must fail: %s", field)
		testing.expect(t, !r.h.have_usage)
		rig_close(&r)
	}
}

@(test)
test_reasoning_dedupe_and_snapshot_replacement :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_active(h)
	feed_line(h, DELTA)
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"agentMessage","text":"Replaced"}}}`)
	feed_line(h, `{"method":"item/reasoning/summaryTextDelta","params":{` + SCOPE + `,"itemId":"r1","delta":"a"}}`)
	feed_line(h, `{"method":"item/reasoning/textDelta","params":{` + SCOPE + `,"itemId":"r2","delta":"b"}}`)
	// r1 already streamed: its completed item is suppressed. r3 never streamed:
	// summary lines are joined once. r4 has no summary: content is the fallback.
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r1","summary":["dup"]}}}`)
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r3","summary":["s1","s2"]}}}`)
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r3","summary":["again"]}}}`)
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r4","summary":[],"content":["c1"]}}}`)
	feed_line(h, `{"method":"item/completed","params":{` + SCOPE + `,"item":{"type":"reasoning","id":"r5","summary":[],"content":[]}}}`)

	kinds := make([dynamic]agent.Event_Kind, context.temp_allocator)
	texts := make([dynamic]string, context.temp_allocator)
	for e in r.col.events {
		append(&kinds, e.kind)
		append(&texts, e.text)
	}
	want_kinds := [?]agent.Event_Kind{.TextDelta, .ResponseSnapshot, .ThinkingDelta, .ThinkingDelta, .ThinkingDelta, .ThinkingDelta}
	want_texts := [?]string{"Hel", "Replaced", "a", "b", "s1\ns2", "c1"}
	testing.expect_value(t, len(kinds), len(want_kinds))
	for i in 0 ..< min(len(kinds), len(want_kinds)) {
		testing.expect_value(t, kinds[i], want_kinds[i])
		testing.expect_value(t, texts[i], want_texts[i])
	}
}

@(test)
test_retry_notice_is_a_fixed_warning_and_error_is_fatal :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_active(r.h)
	feed_line(r.h, `{"method":"error","params":{` + SCOPE + `,"willRetry":true,"message":"SECRET detail"}}`)
	testing.expect_value(t, len(r.col.events), 1)
	testing.expect_value(t, r.col.events[0].kind, agent.Event_Kind.Warning)
	testing.expect_value(t, r.col.events[0].text, RETRY_TEXT)
	testing.expect_value(t, r.h.core.phase, Phase.Active)
	feed_line(r.h, `{"method":"error","params":{` + SCOPE + `,"willRetry":false,"message":"SECRET detail"}}`)
	testing.expect_value(t, r.h.core.phase, Phase.Stopped)
	testing.expect_value(t, r.h.core.reason, Reason.Rpc)
	step(r.h, .Decide)
	testing.expect_value(t, r.h.core.verdict, Verdict.Failed)
}

// --- denial ----------------------------------------------------------------------------------------------

@(test)
test_every_known_request_is_denied_deterministically :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_active(h)
	h.access = .ReadOnly
	Case :: struct {
		method, id, want: string,
	}
	cases := [?]Case{
		{"item/commandExecution/requestApproval", "1", `{"id":1,"result":{"decision":"denied"}}`},
		{"item/fileChange/requestApproval", "2", `{"id":2,"result":{"decision":"denied"}}`},
		{"execCommandApproval", `"s-3"`, `{"id":"s-3","result":{"decision":"denied"}}`},
		{"applyPatchApproval", "-4", `{"id":-4,"result":{"decision":"denied"}}`},
		{"item/permissions/requestApproval", "9223372036854775807", `{"id":9223372036854775807,"result":{"permissions":{},"strictAutoReview":true}}`},
		{"item/tool/requestUserInput", "-9223372036854775808", `{"id":-9223372036854775808,"result":{"answers":{}}}`},
		{"item/tool/call", "7", `{"id":7,"result":{"success":false,"contentItems":[]}}`},
		{"mcpServer/elicitation/request", "8", `{"id":8,"result":{"action":"decline"}}`},
		{"some/unknown/request", "9", `{"id":9,"error":{"code":-32601,"message":"method not supported"}}`},
	}
	for c in cases {
		wb_clear(&h.outbox)
		line := strings.concatenate({`{"id":`, c.id, `,"method":"`, c.method, `","params":{`, SCOPE, `,"command":"rm -rf SECRET"}}`}, context.temp_allocator)
		feed_line(h, line)
		want := strings.concatenate({c.want, "\n"}, context.temp_allocator)
		testing.expect_value(t, outbox_text(h), want)
	}
	testing.expect_value(t, h.core.phase, Phase.Active) // a denial does not complete a turn
	testing.expect(t, !h.core.granted)
	// Fixed scoped events for the eight known methods, none for the unknown one.
	denied := 0
	for e in r.col.events {
		if e.kind == .PermissionDenied {
			denied += 1
			testing.expect_value(t, e.text, DENIED_TEXT)
		}
	}
	testing.expect_value(t, denied, 8)
	// Unscoped and foreign requests are answered but produce no event.
	before := len(r.col.events)
	feed_line(h, `{"id":20,"method":"item/tool/call","params":{}}`)
	feed_line(h, `{"id":21,"method":"item/tool/call","params":{"threadId":"thr-X","turnId":"turn-1"}}`)
	testing.expect_value(t, len(r.col.events), before)
	testing.expect_value(t, h.core.denials, len(cases) + 2)
}

@(test)
test_requests_during_negotiation_are_denied :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	step(r.h, .Spawn)
	step(r.h, .Sent_Initialize)
	feed_line(r.h, `{"id":1,"method":"item/tool/requestUserInput","params":{}}`)
	testing.expect_value(t, outbox_text(r.h), "{\"id\":1,\"result\":{\"answers\":{}}}\n")
	testing.expect_value(t, r.h.core.pending, 1)
	testing.expect_value(t, r.h.core.phase, Phase.Init)
	testing.expect_value(t, len(r.col.events), 0)
}

@(test)
test_request_id_forms :: proc(t: ^testing.T) {
	bad := [?]string{`1.5`, `1e2`, `null`, `true`, `[]`, `{}`, `9223372036854775808`, `-9223372036854775809`}
	for id in bad {
		r: Rig
		testing.expect(t, rig_open(&r))
		to_active(r.h)
		line := strings.concatenate({`{"id":`, id, `,"method":"item/tool/call","params":{}}`}, context.temp_allocator)
		feed_line(r.h, line)
		testing.expectf(t, r.h.core.phase == .Stopped, "must reject id %s", id)
		testing.expect_value(t, outbox_text(r.h), "")
		rig_close(&r)
	}
}

// --- framing -----------------------------------------------------------------------------------------------

@(test)
test_framing_split_crlf_blank_and_banner :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	blank := "\n\r\n"
	feed(h, transmute([]u8)blank)
	feed_line(h, "starting codex app-server")
	testing.expect_value(t, h.core.phase, Phase.Init)
	text := strings.concatenate({REPLY1, "\r\n"}, context.temp_allocator)
	for i in 0 ..< len(text) { // byte at a time
		feed(h, transmute([]u8)text[i:i + 1])
	}
	testing.expect_value(t, h.core.phase, Phase.Negotiated)
	// After initialization a plain line is a protocol fault, not a banner.
	feed_line(h, "starting again")
	testing.expect_value(t, h.core.phase, Phase.Stopped)
	testing.expect_value(t, h.core.reason, Reason.Protocol)
}

@(test)
test_framing_blank_lines_after_initialization_are_protocol_faults :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	step(h, .Spawn)
	step(h, .Sent_Initialize)
	text := strings.concatenate({REPLY1, "\n"}, context.temp_allocator)
	feed(h, transmute([]u8)text)
	testing.expect_value(t, h.core.phase, Phase.Negotiated)
	blank := "\n"
	feed(h, transmute([]u8)blank)
	testing.expect_value(t, h.core.phase, Phase.Stopped)
	testing.expect_value(t, h.core.reason, Reason.Protocol)
	testing.expect_value(t, h.fail_code, i64(P_BLANK_LINE))
}

@(test)
test_framing_leading_blanks_do_not_hide_json_before_initialization :: proc(t: ^testing.T) {
	{
		// A padded valid reply is parsed, not dropped as a banner.
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		text := strings.concatenate({"  \t", REPLY1, "\n"}, context.temp_allocator)
		feed(r.h, transmute([]u8)text)
		testing.expect_value(t, r.h.core.phase, Phase.Negotiated)
	}
	{
		// A padded malformed object is rejected, not dropped as a banner.
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		feed_line(r.h, "  {malformed}")
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		testing.expect_value(t, r.h.fail_code, i64(P_MALFORMED))
	}
	{
		// A whitespace-only line is blank, tolerated before initialization.
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		feed_line(r.h, " \t ")
		testing.expect_value(t, r.h.core.phase, Phase.Init)
	}
}

@(test)
test_server_request_with_bad_params_or_conflicting_aliases_is_malformed :: proc(t: ^testing.T) {
	bad := [?]struct {
		name: string,
		line: string,
		code: i64,
	}{
		{"numeric params", `{"jsonrpc":"2.0","id":9,"method":"item/commandExecution/requestApproval","params":123}`, P_ENVELOPE},
		{"string params", `{"id":9,"method":"item/commandExecution/requestApproval","params":"x"}`, P_ENVELOPE},
		{"array params", `{"id":9,"method":"item/commandExecution/requestApproval","params":[]}`, P_ENVELOPE},
	}
	for c in bad {
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		h := r.h
		step(h, .Spawn)
		step(h, .Sent_Initialize)
		feed_line(h, REPLY1)
		feed_line(h, c.line)
		testing.expectf(t, h.core.phase == .Stopped && h.fail_code == c.code, "%s: phase %v code %d", c.name, h.core.phase, h.fail_code)
	}

	// Conflicting identity aliases on a request fail closed: no denial is
	// queued or displayed.
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_active(r.h)
	before := r.h.outbox.n
	feed_line(r.h, `{"id":9,"method":"item/commandExecution/requestApproval","params":{"threadId":"thr-1","thread":{"id":"other"},"turnId":"turn-1"}}`)
	testing.expect_value(t, r.h.core.phase, Phase.Stopped)
	testing.expect_value(t, r.h.core.reason, Reason.Protocol)
	testing.expect_value(t, r.h.fail_code, i64(P_ALIAS_CONFLICT))
	testing.expect_value(t, r.h.outbox.n, before)
	for e in r.col.events {
		testing.expect(t, e.kind != .PermissionDenied)
	}
}

@(test)
test_rejected_turn_request_keeps_an_earlier_queued_frame_and_its_marks :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r, proc(l: ^Limits) { l.frame_bytes = 512 }))
	defer rig_close(&r)
	h := r.h
	to_thread(h)
	step(h, .Open_Done)
	// A frame queued before the prompt (for example a denial reply).
	start := h.outbox.n
	testing.expect(t, wb_put(&h.outbox, `{"id":7,"result":{}}` + "\n"))
	testing.expect(t, enqueue_frame(h, start, .Init, false))
	queued := h.outbox.n
	marks := len(h.marks)

	big := strings.repeat("p", 2048, context.temp_allocator)
	_, err := prompt_turn(rawptr(h), agent.Turn_Input{prompt = big}, 1, h.sink, agent.Cancel{}, h.scratch)
	testing.expect_value(t, err.kind, agent.Error_Kind.InvalidParams)
	testing.expect_value(t, h.outbox.n, queued) // only the rejected request was removed
	testing.expect_value(t, len(h.marks), marks)
	testing.expect_value(t, string(h.outbox.data[:queued]), `{"id":7,"result":{}}` + "\n")
	testing.expect_value(t, h.core.phase, Phase.Ready)
	// The wiped tail holds no trace of the rejected request.
	for b in h.outbox.data[queued:queued + 64] {
		testing.expect_value(t, b, u8(0))
	}
}

@(test)
test_denial_is_not_displayed_when_its_reply_cannot_be_queued :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r, proc(l: ^Limits) { l.frame_bytes = 512 }))
	defer rig_close(&r)
	to_active(r.h)
	// Unsent bytes already beyond the bound: the reply cannot be queued.
	r.h.access = .ReadOnly
	testing.expect(t, wb_put(&r.h.outbox, strings.repeat("z", 1_048_576 + 1024, context.temp_allocator)))
	feed_line(r.h, `{"id":9,"method":"item/commandExecution/requestApproval","params":{"threadId":"thr-1","turnId":"turn-1"}}`)
	testing.expect_value(t, r.h.core.phase, Phase.Stopped)
	testing.expect_value(t, r.h.fail_code, i64(P_OUTBOX))
	for e in r.col.events {
		testing.expect(t, e.kind != .PermissionDenied) // nothing is displayed after the stop
	}
}

@(test)
test_cancellation_between_coalesced_frames_stops_delivery :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_active(r.h)
	// The token flips as soon as one event has been delivered.
	r.h.cancel = agent.Cancel{ctx = &r.col, requested = proc(ctx: rawptr) -> bool {
		return len((^Collector)(ctx).events) >= 1
	}}
	both := strings.concatenate({DELTA, "\n", DELTA2, "\n"}, context.temp_allocator)
	feed(r.h, transmute([]u8)both) // two frames in one read
	testing.expect_value(t, len(r.col.events), 1)
	testing.expect(t, r.h.core.cancelled)
	testing.expect(t, r.h.core.sealed)
}

@(test)
test_release_handle_wipes_every_owned_secret :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	h := r.h
	a := h.scratch
	h.system_prompt = strings.clone("SYSTEM-SECRET", a)
	h.thread_id = strings.clone("THREAD-SECRET", a)
	h.turn_id = strings.clone("TURN-SECRET", a)
	h.model = strings.clone("MODEL-SECRET", a)
	h.codex_home = strings.clone("/w/CODEXHOME-SECRET", a)
	rid, _ := agent.dup_string("REASON-SECRET", a)
	append(&h.reasoned, rid)
	ptrs := [?]struct {
		p: [^]u8,
		n: int,
		w: string,
	}{
		{raw_data(h.system_prompt), len(h.system_prompt), "system prompt"},
		{raw_data(h.thread_id), len(h.thread_id), "thread id"},
		{raw_data(h.turn_id), len(h.turn_id), "turn id"},
		{raw_data(h.model), len(h.model), "model"},
		{raw_data(h.codex_home), len(h.codex_home), "codex home"},
		{raw_data(rid), len(rid), "reasoned id"},
	}
	testing.expect(t, wb_put(&h.outbox, "OUTBOX-SECRET"))
	outbox := raw_data(h.outbox.data)
	release_handle(h)
	for p in ptrs {
		for i in 0 ..< p.n {
			testing.expectf(t, p.p[i] == 0, "%s byte %d survived release", p.w, i)
		}
	}
	for i in 0 ..< len("OUTBOX-SECRET") {
		testing.expectf(t, outbox[i] == 0, "outbox byte %d survived release", i)
	}
	mem.dynamic_arena_destroy(&r.arena)
}

@(test)
test_reasoned_ids_are_bounded_and_the_outbox_compacts :: proc(t: ^testing.T) {
	// The distinct reasoning id list fails closed at its bound.
	{
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		to_active(r.h)
		for i in 0 ..< REASONED_MAX {
			m := Mapped{ev = .ThinkingDelta, text = "x", mark_item = true}
			id := fmt.tprintf("item-%d", i)
			m.item_id = id
			deliver(r.h, m)
		}
		testing.expect_value(t, len(r.h.reasoned), REASONED_MAX)
		testing.expect(t, r.h.core.phase != .Stopped)
		extra := Mapped{ev = .ThinkingDelta, text = "x", mark_item = true, item_id = "one-more"}
		deliver(r.h, extra)
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		testing.expect_value(t, r.h.fail_code, i64(P_REASONED_LIMIT))
		testing.expect_value(t, len(r.h.reasoned), REASONED_MAX)
	}
	// A partly drained outbox drops its written prefix; marks follow the bytes.
	{
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		h := r.h
		testing.expect(t, wb_put(&h.outbox, "AAAA"))
		testing.expect(t, wb_put(&h.outbox, "BBBBBB"))
		append(&h.marks, Mark{start = 0, end = 4, op = .Init, latched = true})
		append(&h.marks, Mark{start = 4, end = 10, op = .Init})
		h.out_off = 6 // all of the first frame and two bytes of the second
		compact_outbox(h)
		testing.expect_value(t, string(h.outbox.data[:h.outbox.n]), "BBBB")
		testing.expect_value(t, h.out_off, 0)
		testing.expect_value(t, h.marks[0].end, -2)
		testing.expect_value(t, h.marks[1].start, 0)
		testing.expect_value(t, h.marks[1].end, 4)
		// The vacated tail is wiped, not just forgotten.
		for b in h.outbox.data[h.outbox.n:10] {
			testing.expect_value(t, b, u8(0))
		}
	}
}

@(test)
test_framing_invalid_utf8_and_limits :: proc(t: ^testing.T) {
	{
		r: Rig
		testing.expect(t, rig_open(&r))
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		bytes := [?]u8{'{', '"', 'a', '"', ':', '"', 0xff, '"', '}', '\n'}
		feed(r.h, bytes[:])
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		testing.expect_value(t, r.h.fail_code, i64(P_UTF8))
		rig_close(&r)
	}
	edit := proc(l: ^Limits) {
		l.frame_bytes = 64
		l.session_bytes = 200
	}
	// A line of exactly frame_bytes is accepted; one more byte is not.
	pad :: proc(n: int) -> string {
		prefix := `{"method":"x","params":{"p":"`
		suffix := `"}}`
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, prefix)
		for _ in 0 ..< n - len(prefix) - len(suffix) {
			strings.write_byte(&b, 'a')
		}
		strings.write_string(&b, suffix)
		return strings.to_string(b)
	}
	{
		r: Rig
		testing.expect(t, rig_open(&r, edit))
		to_active(r.h) // negotiation lines are shorter than 64 bytes
		feed_line(r.h, pad(64))
		testing.expect_value(t, r.h.core.phase, Phase.Active)
		rig_close(&r)
	}
	{
		r: Rig
		testing.expect(t, rig_open(&r, edit))
		to_active(r.h)
		feed_line(r.h, pad(65))
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		testing.expect_value(t, r.h.fail_code, i64(P_FRAME_LIMIT))
		rig_close(&r)
	}
	{
		// Cumulative traffic including delimiters and ignored lines is bounded.
		r: Rig
		testing.expect(t, rig_open(&r, edit))
		step(r.h, .Spawn)
		step(r.h, .Sent_Initialize)
		for _ in 0 ..< 3 {
			feed_line(r.h, pad(60))
		}
		testing.expect_value(t, r.h.core.phase, Phase.Init) // 3 * 61 = 183 <= 200
		feed_line(r.h, pad(60))
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
		testing.expect_value(t, r.h.fail_code, i64(P_SESSION_LIMIT))
		rig_close(&r)
	}
}

// --- cancellation (unit) ------------------------------------------------------------------------------------

@(test)
test_cancel_issues_one_scoped_interrupt_and_settles_either_order :: proc(t: ^testing.T) {
	for terminal_first in 0 ..< 2 {
		r: Rig
		testing.expect(t, rig_open(&r))
		h := r.h
		to_active(h)
		request_cancel(h)
		request_cancel(h) // idempotent
		testing.expect_value(t, h.core.phase, Phase.Settling)
		testing.expect_value(t, outbox_text(h), "{\"id\":4,\"method\":\"turn/interrupt\",\"params\":{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\"}}\n")
		step(h, .Sent_Interrupt)
		feed_line(h, DELTA) // settling consumes without delivering
		testing.expect_value(t, len(r.col.events), 0)
		interrupted := `{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"interrupted"}}}`
		if terminal_first == 0 {
			feed_line(h, `{"id":4,"result":{}}`)
			testing.expect_value(t, h.core.phase, Phase.Settling)
			feed_line(h, interrupted)
		} else {
			feed_line(h, interrupted)
			feed_line(h, `{"id":4,"result":{}}`)
		}
		testing.expect_value(t, h.core.phase, Phase.Stopped)
		step(h, .Decide)
		testing.expect_value(t, h.core.verdict, Verdict.Cancelled)
		testing.expect(t, !h.core.unknown)
		testing.expect_value(t, h.core.interrupts, 1)
		rig_close(&r)
	}
}

@(test)
test_refused_sink_seals_the_stream :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	r.col.stop_at = 1
	to_active(r.h)
	feed_line(r.h, DELTA)
	testing.expect_value(t, r.h.core.phase, Phase.Settling)
	testing.expect(t, r.h.sink_stopped)
	feed_line(r.h, DELTA2)
	feed_line(r.h, DONE)
	testing.expect_value(t, len(r.col.events), 1) // nothing after the refusal
	step(r.h, .Decide)
	testing.expect_value(t, r.h.core.verdict, Verdict.Cancelled) // cancellation stays primary
}

@(test)
test_cancel_without_identity_goes_straight_to_teardown :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	to_starting(r.h)
	request_cancel(r.h)
	testing.expect_value(t, r.h.core.phase, Phase.Stopped)
	testing.expect_value(t, outbox_text(r.h), "")
	step(r.h, .Decide)
	testing.expect_value(t, r.h.core.verdict, Verdict.Cancelled)
	testing.expect(t, r.h.core.unknown) // turn/start was sent and nothing definitive arrived
}

// --- pure core ----------------------------------------------------------------------------------------------------

@(test)
test_core_reply_vectors_match_the_lean_examples :: proc(t: ^testing.T) {
	Vec :: struct {
		pending:  u8,
		kind:     Id_Kind,
		id:       i64,
		admitted: bool,
	}
	vecs := [?]Vec{
		{3, .Int, 3, true},
		{3, .Int, 2, false},
		{3, .Int, 4, false},
		{3, .Str, 3, false},
		{0, .Int, 0, false},
	}
	for v in vecs {
		c := core_init()
		c.phase = .Starting
		c.spawns = 1
		c.stdin_open = true
		c.sent = true
		c.pending = v.pending
		enabled, _ := core_step(&c, .Reply, Input{shape = .Result, id_kind = v.kind, id = v.id, valid = true})
		testing.expect(t, enabled)
		testing.expect_value(t, c.pending == 0 && v.pending != 0, v.admitted)
		if !v.admitted {
			testing.expect_value(t, c.pending, v.pending)
			testing.expect_value(t, c.phase, Phase.Starting)
		}
	}
}

@(test)
test_scope_classify_vectors :: proc(t: ^testing.T) {
	id :: proc(th, tu: string) -> Ident {
		return Ident{thread = th, turn = tu, have_thread = true, have_turn = true}
	}
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("a", "b")), Scope.Match)
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("a", "c")), Scope.Foreign)
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("c", "b")), Scope.Foreign)
	testing.expect_value(t, scope_classify(true, "a", false, "", id("a", "b")), Scope.Candidate)
	testing.expect_value(t, scope_classify(false, "", false, "", id("a", "b")), Scope.Foreign)
	testing.expect_value(t, scope_classify(true, "a", true, "b", Ident{thread = "a", have_thread = true}), Scope.Missing)
	testing.expect_value(t, scope_classify(true, "a", true, "b", Ident{turn = "b", have_turn = true}), Scope.Missing)
	testing.expect_value(t, scope_classify(true, "a", true, "b", Ident{}), Scope.Missing)
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("", "")), Scope.Missing)
	testing.expect_value(t, scope_classify(true, "a", true, "b", Ident{conflict = true}), Scope.Conflict)
	// Exact bytes: case and trailing whitespace differ.
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("A", "b")), Scope.Foreign)
	testing.expect_value(t, scope_classify(true, "a", true, "b", id("a ", "b")), Scope.Foreign)
}

@(test)
test_core_never_succeeds_without_completion :: proc(t: ^testing.T) {
	// Enumerate every pair of operations after an acknowledged start: no
	// sequence that lacks the matching completed notice may yield success.
	ops := [?]Op{.Cancel, .Deadline, .Fault, .Eof, .Exit_Ok, .Exit_Bad, .Decide, .Reply, .Request}
	for first in ops {
		for second in ops {
			c := core_init()
			core_step(&c, .Spawn)
			core_step(&c, .Sent_Initialize)
			core_step(&c, .Reply, Input{shape = .Result, id_kind = .Int, id = 1, valid = true})
			core_step(&c, .Sent_Initialized)
			core_step(&c, .Sent_Thread)
			core_step(&c, .Reply, Input{shape = .Result, id_kind = .Int, id = 2, valid = true})
			core_step(&c, .Open_Done)
			core_step(&c, .Prompt_Begin)
			core_step(&c, .Sent_Turn)
			core_step(&c, .Reply, Input{shape = .Result, id_kind = .Int, id = 3, valid = true})
			core_step(&c, first)
			core_step(&c, second)
			core_step(&c, .Decide)
			testing.expect(t, core_safe(&c))
			testing.expect(t, c.verdict != .Success)
		}
	}
}

// --- request encoding ----------------------------------------------------------------------------------------------

encode :: proc(system, model: string, effort: agent.Effort, input: agent.Turn_Input) -> string {
	b: Wbuf
	wb_init(&b, context.temp_allocator)
	ok := build_turn_start(&b, "thr-1", system, model, effort, input)
	if !ok {
		return "<failed>"
	}
	return strings.clone(wb_string(&b), context.temp_allocator)
}

@(test)
test_turn_encoding_exact :: proc(t: ^testing.T) {
	P :: `{"id":3,"method":"turn/start","params":{"threadId":"thr-1","input":[{"type":"text","text":`
	in_ := agent.Turn_Input{prompt = "hello"}
	testing.expect_value(t, encode("", "", .Unset, in_), P + "\"hello\"}]}}\n")
	testing.expect_value(t, encode("", "m", .Unset, in_), P + "\"hello\"}],\"model\":\"m\"}}\n")
	efforts := [?]struct {
		e: agent.Effort,
		s: string,
	}{{.None, "none"}, {.Low, "low"}, {.Medium, "medium"}, {.High, "high"}, {.XHigh, "xhigh"}, {.Max, "max"}}
	for e in efforts {
		want := strings.concatenate({P, "\"hello\"}],\"effort\":\"", e.s, "\"}}\n"}, context.temp_allocator)
		testing.expect_value(t, encode("", "", e.e, in_), want)
	}
	// System text and escapes travel as data in one text block.
	sys := encode("sys \"x\"", "", .Unset, agent.Turn_Input{prompt = "é \"q\"\n$(touch x)\t\x01"})
	testing.expect_value(t, sys, P + "\"sys \\\"x\\\"\\n\\né \\\"q\\\"\\n$(touch x)\\t\\u0001\"}]}}\n")
	// Raw schema is embedded as JSON, never as a string.
	sch := encode("", "", .Unset, agent.Turn_Input{prompt = "p", output_schema_json = `{"type":"object"}`})
	testing.expect_value(t, sch, P + "\"p\"}],\"outputSchema\":{\"type\":\"object\"}}}\n")
	// Image-only turn, local path precedence over data, in order.
	imgs := [?]agent.Image_Input{
		{mime_type = "image/png", data_base64 = "QUJD"},
		{mime_type = "image/jpeg", data_base64 = "QUJD", local_path = "/w/img/a.jpg"},
	}
	out := encode("", "", .Unset, agent.Turn_Input{images = imgs[:]})
	testing.expect_value(t, out, P + "\"\"},{\"type\":\"image\",\"url\":\"data:image/png;base64,QUJD\"},{\"type\":\"localImage\",\"path\":\"/w/img/a.jpg\"}]}}\n")
}

@(test)
test_turn_validation_rejects_before_any_encoding :: proc(t: ^testing.T) {
	ok_png := agent.Image_Input{mime_type = "image/png", data_base64 = "QUJD"}
	Case :: struct {
		name:  string,
		input: agent.Turn_Input,
	}
	one := [?]agent.Image_Input{ok_png}
	bad_b64 := [?]agent.Image_Input{{mime_type = "image/png", data_base64 = "QUJ"}}
	bad_b64_ws := [?]agent.Image_Input{{mime_type = "image/png", data_base64 = "QU JD"}}
	bad_b64_pad := [?]agent.Image_Input{{mime_type = "image/png", data_base64 = "Q=JD"}}
	bad_mime := [?]agent.Image_Input{{mime_type = "image", data_base64 = "QUJD"}}
	bad_mime2 := [?]agent.Image_Input{{mime_type = "image/png;x", data_base64 = "QUJD"}}
	outside := [?]agent.Image_Input{{mime_type = "image/png", local_path = "/etc/passwd"}}
	traversal := [?]agent.Image_Input{{mime_type = "image/png", local_path = "/w/../etc/passwd"}}
	relative := [?]agent.Image_Input{{mime_type = "image/png", local_path = "img/a.png"}}
	root_itself := [?]agent.Image_Input{{mime_type = "image/png", local_path = "/w"}}
	sibling := [?]agent.Image_Input{{mime_type = "image/png", local_path = "/w2/a.png"}}
	cases := [?]Case{
		{"blank no image", agent.Turn_Input{prompt = " \n\t"}},
		{"bad utf8", agent.Turn_Input{prompt = "\xff"}},
		{"blank model", agent.Turn_Input{prompt = "p", model_override = "  "}},
		{"bad model", agent.Turn_Input{prompt = "p", model_override = "a b"}},
		{"effort", agent.Turn_Input{prompt = "p", effort_override = agent.Effort(99)}},
		{"schema array", agent.Turn_Input{prompt = "p", output_schema_json = `[1]`}},
		{"schema string", agent.Turn_Input{prompt = "p", output_schema_json = `"x"`}},
		{"schema newline", agent.Turn_Input{prompt = "p", output_schema_json = "{\n}"}},
		{"schema trailing", agent.Turn_Input{prompt = "p", output_schema_json = `{} {}`}},
		{"schema syntax", agent.Turn_Input{prompt = "p", output_schema_json = `{"a":}`}},
		{"b64 length", agent.Turn_Input{prompt = "p", images = bad_b64[:]}},
		{"b64 space", agent.Turn_Input{prompt = "p", images = bad_b64_ws[:]}},
		{"b64 pad", agent.Turn_Input{prompt = "p", images = bad_b64_pad[:]}},
		{"mime", agent.Turn_Input{prompt = "p", images = bad_mime[:]}},
		{"mime param", agent.Turn_Input{prompt = "p", images = bad_mime2[:]}},
		{"path outside", agent.Turn_Input{prompt = "p", images = outside[:]}},
		{"path traversal", agent.Turn_Input{prompt = "p", images = traversal[:]}},
		{"path relative", agent.Turn_Input{prompt = "p", images = relative[:]}},
		{"path root", agent.Turn_Input{prompt = "p", images = root_itself[:]}},
		{"path sibling prefix", agent.Turn_Input{prompt = "p", images = sibling[:]}},
	}
	for c in cases {
		e := validate_turn(c.input, "/w", 1 << 20, context.temp_allocator)
		testing.expectf(t, e.kind == .InvalidParams, "%s must be rejected", c.name)
	}
	good := agent.Turn_Input{prompt = "p", images = one[:], model_override = "gpt-5.1-codex", output_schema_json = `{"type":"object"}`}
	testing.expect_value(t, validate_turn(good, "/w", 1 << 20, context.temp_allocator).kind, agent.Error_Kind.None)
	// Image-only is valid; a request at or over the frame cap is not.
	testing.expect_value(t, validate_turn(agent.Turn_Input{images = one[:]}, "/w", 1 << 20, context.temp_allocator).kind, agent.Error_Kind.None)
	testing.expect_value(t, validate_turn(agent.Turn_Input{prompt = "abcd"}, "/w", 5, context.temp_allocator).kind, agent.Error_Kind.None)
	testing.expect_value(t, validate_turn(agent.Turn_Input{prompt = "abcde"}, "/w", 5, context.temp_allocator).kind, agent.Error_Kind.InvalidParams)
}

// A failed allocation while checking the schema is OutOfMemory, never a
// malformed-input verdict, and nothing is left allocated.
@(test)
test_schema_check_distinguishes_allocation_failure :: proc(t: ^testing.T) {
	input := agent.Turn_Input{prompt = "p", output_schema_json = `{"type":"object"}`}
	e := validate_turn(input, "/w", 1 << 20, mem.Allocator{procedure = fail_all_proc})
	testing.expect_value(t, e.kind, agent.Error_Kind.OutOfMemory)
}

@(private = "file")
fail_all_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
test_thread_start_encoding :: proc(t: ^testing.T) {
	b: Wbuf
	wb_init(&b, context.temp_allocator)
	testing.expect(t, build_thread_start(&b, "/w", ""))
	got := wb_string(&b)
	testing.expect(t, strings.has_prefix(got, `{"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"/w","sandbox":"read-only","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{}`))
	testing.expect(t, strings.has_suffix(got, `"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}}}` + "\n"))
	wb_clear(&b)
	testing.expect(t, build_thread_start(&b, "/w", "gpt-x"))
	testing.expect(t, strings.has_suffix(wb_string(&b), "false}},\"model\":\"gpt-x\"}}\n"))
	// Never a resume or an ID of a previous thread.
	testing.expect(t, !strings.contains(got, "resume"))
}

@(test)
test_wbuf_wipes_superseded_storage :: proc(t: ^testing.T) {
	// A growing buffer must not leave a stale copy: the superseded block is
	// observed (an arena keeps it addressable) and must already be zeroed.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	b: Wbuf
	wb_init(&b, mem.dynamic_arena_allocator(&arena))
	testing.expect(t, wb_put(&b, "SECRET-FIRST-BLOCK"))
	old := raw_data(b.data)
	oldlen := len(b.data)
	testing.expect(t, wb_put(&b, strings.repeat("x", oldlen + 1, context.temp_allocator))) // forces growth
	testing.expect(t, raw_data(b.data) != old)
	for i in 0 ..< len("SECRET-FIRST-BLOCK") {
		testing.expectf(t, old[i] == 0, "superseded byte %d survived", i)
	}
	wb_release(&b)
	b = Wbuf{}
	wb_init(&b, context.temp_allocator)
	for i in 0 ..< 5000 {
		testing.expect(t, wb_put_byte(&b, u8('a' + i % 26)))
	}
	testing.expect_value(t, b.n, 5000)
	for i in 0 ..< 5000 {
		if b.data[i] != u8('a' + i % 26) {
			testing.expectf(t, false, "byte %d corrupted by growth", i)
			break
		}
	}
	wb_clear(&b)
	testing.expect_value(t, b.n, 0)
	for i in 0 ..< 100 {
		testing.expect_value(t, b.data[i], u8(0))
	}
}

@(test)
image_request_reserve_fails_closed :: proc(t: ^testing.T) {
	h := Handle{limits = Limits{frame_bytes = DEFAULT_FRAME_BYTES}, thread_id = "s"}
	h.core.phase = .Ready
	// An existing queued frame survives a failed reservation.
	prior := [1]u8{'X'}
	h.outbox = {data = prior[:], n = len(prior), a = {procedure = fail_all_proc}}
	input := agent.Turn_Input{prompt = "hi", images = {{mime_type = "image/png", data_base64 = "QUJD"}}}
	_, e := prompt_turn(&h, input, 1, {}, {}, context.allocator)
	testing.expect_value(t, e.kind, agent.Error_Kind.OutOfMemory)
	testing.expect(t, !e.unknown_outcome && h.outbox.n == len(prior) && prior[0] == 'X' && !h.core.prompted)

	count, fits := turn_frame_size("s", "", "", .Unset, input, DEFAULT_FRAME_BYTES)
	b := Wbuf{a = context.allocator}
	defer wb_release(&b)
	testing.expect(t, fits && wb_reserve(&b, count) && build_turn_start(&b, "s", "", "", .Unset, input))
	testing.expect_value(t, count, b.n)
	testing.expect_value(t, wb_string(&b), `{"id":3,"method":"turn/start","params":{"threadId":"s","input":[{"type":"text","text":"hi"},{"type":"image","url":"data:image/png;base64,QUJD"}]}}` + "\n")
}

@(test)
locked_items_stop_even_if_unknown :: proc(t: ^testing.T) {
	for typ in ([?]string{"imageView", "futureThing"}) {
		r: Rig
		testing.expect(t, rig_open(&r))
		defer rig_close(&r)
		to_active(r.h)
		feed_line(r.h, strings.concatenate({`{"method":"item/started","params":{`, SCOPE, `,"item":{"type":"`, typ, `","id":"x"}}}`}, context.temp_allocator))
		feed_line(r.h, DONE)
		step(r.h, .Decide)
		e := outcome_error(r.h)
		testing.expect(t, e.kind == .UnsupportedCapability && e.code == 0 && e.unknown_outcome)
		testing.expect_value(t, r.h.core.phase, Phase.Stopped)
	}
}

@(test)
locked_request_stops_after_partial_turn_write :: proc(t: ^testing.T) {
	r: Rig
	testing.expect(t, rig_open(&r))
	defer rig_close(&r)
	h := r.h
	to_thread(h)
	step(h, .Open_Done)
	step(h, .Prompt_Begin)
	step(h, .Write_Turn_Part)
	feed_line(h, `{"id":9,"method":"item/fileChange/requestApproval","params":{"threadId":"foreign"}}`)
	testing.expect(t, h.core.tool_seen && h.core.denials == 1)
	testing.expect_value(t, outbox_text(h), "")
	testing.expect_value(t, len(r.col.events), 0)
	step(h, .Decide)
	testing.expect_value(t, outcome_error(h).kind, agent.Error_Kind.UnsupportedCapability)
}
