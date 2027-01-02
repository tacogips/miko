package httpturn

// Synthetic callbacks only: a scripted transport, a clock, an event recorder and
// a failing allocator. No sockets, files, environment or provider.

import "core:mem"
import "core:strings"
import "core:testing"
import "../agent"

// --- scripted transport ----------------------------------------------------------------

Fake :: struct {
	status:        u16,
	heads:         int, // head calls made, 0 for none
	chunks:        []string, // response bytes, delivered in order
	end:           Termination,
	wrote:         bool, // possible_write reported
	copy_chunks:   bool, // deliver from a scratch buffer overwritten afterwards
	stop_first:    bool, // honor control.stop before the write
	sends:         int,
	// the request as the transport saw it
	target, body, version, provider, base: string,
	destination:   Destination,
	media_type:    string,
	vendor:        agent.Vendor,
	delivered:     int, // chunks accepted by the receiver
	refused:       bool, // the receiver refused a callback
	deadline_seen: u64,
}

fake_send :: proc(ctx: rawptr, request: Request, control: Control, receiver: Receiver) -> Send_Result {
	f := (^Fake)(ctx)
	f.sends += 1
	delete(f.target)
	delete(f.body)
	f.target = strings.clone(request.target)
	f.body = strings.clone(string(request.body))
	f.version = request.protocol_version
	f.provider = request.provider
	f.base = request.base
	f.destination = request.destination
	f.media_type = request.media_type
	f.vendor = request.vendor
	f.deadline_seen = control.deadline_ms
	if f.stop_first && control.stop != nil {
		switch control.stop(control.ctx) {
		case .None:
		case .Cancelled:
			return {end = .Cancelled, possible_write = false}
		case .Expired:
			return {end = .Expired, possible_write = false}
		case .Revoked:
			return {end = .Revoked, possible_write = false}
		}
	}
	for _ in 0 ..< f.heads {
		if !receiver.head(receiver.ctx, f.status) {
			f.refused = true
			return {end = .Failure, possible_write = true}
		}
	}
	scratch: [4096]u8
	for chunk in f.chunks {
		if f.copy_chunks && len(chunk) <= len(scratch) {
			copy(scratch[:], chunk)
			ok := receiver.bytes(receiver.ctx, scratch[:len(chunk)])
			for i in 0 ..< len(chunk) {
				scratch[i] = 'X'
			}
			if !ok {
				f.refused = true
				return {end = .Failure, possible_write = true}
			}
		} else if !receiver.bytes(receiver.ctx, transmute([]u8)chunk) {
			f.refused = true
			return {end = .Failure, possible_write = true}
		}
		f.delivered += 1
	}
	return {end = f.end, possible_write = f.wrote}
}

fake_free :: proc(f: ^Fake) {
	delete(f.target)
	delete(f.body)
	f.target, f.body = "", ""
}

// --- recorder, clock, cancellation ---------------------------------------------------------

Rec :: struct {
	kind:  agent.Event_Kind,
	text:  string,
	usage: agent.Usage,
}

Env :: struct {
	fake:       Fake,
	opts:       Options,
	events:     [dynamic]Rec,
	now:        u64,
	revoked:    bool,
	cancelled:  bool,
	stop_after: int, // refuse the sink after this many events, 0 never
	cancel_at:  int, // request cancellation after this many events, 0 never
	expire_at:  int, // advance the clock to the deadline after this many events
	revoke_at:  int, // revoke the grant after this many events
	halves:     [2]string, // owned slice storage for two-chunk responses, see env_init_halves
}

// env_init_halves serves a response in two chunks. The chunk slice header
// array lives in the environment so it outlives the caller's frame. The
// response text itself must outlive the environment. The environment must
// not move.
env_init_halves :: proc(e: ^Env, vendor: agent.Vendor, status: u16, response: string) {
	env_init(e, vendor, status, nil)
	mid := len(response) / 2
	e.halves = {response[:mid], response[mid:]}
	e.fake.chunks = e.halves[:]
}

env_clock :: proc(ctx: rawptr) -> u64 {
	return (^Env)(ctx).now
}

env_revoked :: proc(ctx: rawptr) -> bool {
	return (^Env)(ctx).revoked
}

env_requested :: proc(ctx: rawptr) -> bool {
	return (^Env)(ctx).cancelled
}

env_emit :: proc(ctx: rawptr, ev: agent.Event) -> bool {
	e := (^Env)(ctx)
	append(&e.events, Rec{kind = ev.kind, text = strings.clone(ev.text), usage = ev.usage})
	if e.cancel_at > 0 && len(e.events) >= e.cancel_at {
		e.cancelled = true
	}
	if e.expire_at > 0 && len(e.events) >= e.expire_at {
		e.now = e.opts.deadline_ms
	}
	if e.revoke_at > 0 && len(e.events) >= e.revoke_at {
		e.revoked = true
	}
	return !(e.stop_after > 0 && len(e.events) >= e.stop_after)
}

env_free :: proc(e: ^Env) {
	for ev in e.events {
		delete(ev.text)
	}
	delete(e.events)
	fake_free(&e.fake)
}

DEFAULT_BASES := [agent.Vendor]string {
	.ClaudeCode  = "",
	.Codex       = "",
	.Cursor      = "",
	.CursorAcp   = "",
	.KiroAcp     = "",
	.OpenCodeAcp = "",
	.MuseAcp     = "",
	.PiRpc       = "",
	.Antigravity = "",
	.CursorApi   = "https://api.cursor.com/v0",
	.OpenAi      = "https://api.openai.com/v1",
	.Anthropic   = "https://api.anthropic.com/v1",
	.Gemini      = "https://generativelanguage.googleapis.com/v1beta",
	.OpenRouter  = "https://openrouter.ai/api/v1",
}

// env_init wires the options to the environment. The environment must not move.
env_init :: proc(e: ^Env, vendor: agent.Vendor, status: u16, chunks: []string) {
	e^ = Env {
		now = 1000,
	}
	e.fake = Fake {
		status = status,
		heads  = 1,
		chunks = chunks,
		end    = .Eof,
		wrote  = true,
	}
	e.opts = Options {
		vendor = vendor,
		operation = .Turn,
		grant = Grant {
			vendor = vendor,
			provider = agent.vendor_info(vendor).id,
			base = DEFAULT_BASES[vendor],
			class = .Public,
			ctx = e,
			revoked = env_revoked,
		},
		transport = Transport{ctx = &e.fake, send = fake_send},
		clock = Clock{ctx = e, now_ms = env_clock},
		deadline_ms = 5000,
	}
}

env_run :: proc(e: ^Env, config: agent.Session_Config, input: agent.Turn_Input, a: mem.Allocator = context.allocator) -> agent.Outcome {
	d := driver(&e.opts)
	sink := agent.Event_Sink {
		ctx  = e,
		emit = env_emit,
	}
	cancel := agent.Cancel {
		ctx       = e,
		requested = env_requested,
	}
	return agent.run_turn(d, config, input, sink, cancel, a)
}

// A default configuration for the environment's vendor with a model selected.
env_config :: proc(e: ^Env) -> agent.Session_Config {
	c := agent.default_config(e.opts.vendor)
	c.accept_unproven_limits = c.vendor == .CursorApi
	c.model = "model-a"
	return c
}

// --- failing allocator -------------------------------------------------------------------

Fail_Alloc :: struct {
	backing:   mem.Allocator,
	fail_from: int, // allocations after this many fail, -1 never
	count:     int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.fail_from >= 0 && f.count > f.fail_from {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

fail_allocator :: proc(fa: ^Fail_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = fail_alloc_proc, data = fa}
}

// --- shared fixtures -----------------------------------------------------------------------

event_texts :: proc(e: ^Env, kind: agent.Event_Kind) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for ev in e.events {
		if ev.kind == kind {
			strings.write_string(&b, ev.text)
		}
	}
	return strings.to_string(b)
}

expect_no_diagnostic_leak :: proc(t: ^testing.T, outcome: agent.Outcome, secrets: ..string) {
	for s in secrets {
		testing.expect(t, !strings.contains(outcome.err.message, s))
		testing.expect(t, !strings.contains(outcome.close_error.message, s))
	}
}
