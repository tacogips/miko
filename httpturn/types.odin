package httpturn

// Public declarations of the HTTP turn driver. The host supplies a bounded,
// synchronous streaming transport and an explicit endpoint grant. This package
// opens no sockets, reads no environment or files and never sees a credential.
// See design.md for the contract.

import "../agent"

// Hard maxima. A zero Limits field selects the maximum, a smaller value lowers it.
REQUEST_LIMIT :: 64 * 1024 * 1024 // encoded request body
RESPONSE_LIMIT :: 64 * 1024 * 1024 // cumulative response bytes
LINE_LIMIT :: 16 * 1024 * 1024 // one SSE line and one joined frame
EVENT_LIMIT :: 65536 // dispatched SSE events
OUTPUT_LIMIT :: 16 * 1024 * 1024 // accumulated answer text
CURSOR_RESPONSE_LIMIT :: 65536
IMAGE_LIMIT :: 20 * 1024 * 1024 // OpenAI encoded image
IDLE_MS :: 60_000 // host enforced silence limit while streaming
ANTHROPIC_VERSION :: "2023-06-01"
ANTHROPIC_MAX_TOKENS :: 4096
JSON_MEDIA_TYPE :: "application/json"

DECISION_REQUEST_LIMIT :: 32 * 1024 * 1024
DECISION_PROVIDER_LIMIT :: 1024 * 1024
DECISION_RESPONSE_LIMIT :: 8 * 1024 * 1024
DECISION_PATH :: "/alpha/decisions"

Operation :: enum u8 {
	Turn,
	Decisions,
}

// Where the granted base lives. None is the zero value so a missing grant fails.
Destination :: enum u8 {
	None,
	Public,
	Loopback,
}

Stop :: enum u8 {
	None,
	Cancelled,
	Expired,
	Revoked,
}

// How send ended. Only Eof is a clean end of the response.
Termination :: enum u8 {
	Eof,
	Failure,
	Cancelled,
	Expired,
	Revoked,
}

Tri :: enum u8 {
	Unset,
	False,
	True,
}

// Revocation is polled by the driver and by the host during waits.
Grant :: struct {
	vendor:   agent.Vendor,
	provider: string, // the vendor identifier the caller authorizes
	base:     string, // exact approved base, no trailing slash
	class:    Destination, // what the host verified the base to be
	ctx:      rawptr,
	revoked:  proc(ctx: rawptr) -> bool,
}

// Monotonic milliseconds. The driver never reads a clock of its own.
Clock :: struct {
	ctx:    rawptr,
	now_ms: proc(ctx: rawptr) -> u64,
}

Limits :: struct {
	request_bytes, response_bytes, line_bytes, events, output_bytes: u64,
}

Cursor_Settings :: struct {
	repository_url, starting_ref:          string,
	work_on_current_branch, auto_create_pr: Tri,
}

// Options are host owned and must stay valid until the driver is closed.
Options :: struct {
	vendor:       agent.Vendor,
	operation:    Operation,
	grant:        Grant,
	transport:    Transport,
	clock:        Clock,
	deadline_ms:  u64, // absolute, on the clock above, required
	limits:       Limits,
	web_search:   bool, // the only search switch, rejected for CursorApi and Decisions
	cursor:       Cursor_Settings,
}

// Borrowed for the duration of Transport.send only.
Request :: struct {
	vendor:           agent.Vendor,
	provider:         string,
	destination:      Destination,
	base:             string, // the approved base
	target:           string, // base plus generated path, POST
	media_type:       string, // always JSON_MEDIA_TYPE
	protocol_version: string, // anthropic only, else empty
	body:             []u8,
}

// The host enforces the deadline and polls stop during waits and before writes.
Control :: struct {
	ctx:         rawptr,
	deadline_ms: u64,
	idle_ms:     u64,
	stop:        proc(ctx: rawptr) -> Stop,
}

// head precedes every bytes call and occurs exactly once. Returning false stops
// delivery at once. The chunk expires when the callback returns.
Receiver :: struct {
	ctx:   rawptr,
	head:  proc(ctx: rawptr, status: u16) -> bool,
	bytes: proc(ctx: rawptr, chunk: []u8) -> bool,
}

// possible_write is true unless the host verified that no request byte was
// written. It carries no provider or host text.
Send_Result :: struct {
	end:            Termination,
	possible_write: bool,
}

// Send runs synchronously and at most once per turn. Callbacks are serial,
// inline and not reentrant. Request and receiver expire when send returns.
Transport :: struct {
	ctx:  rawptr,
	send: proc(ctx: rawptr, request: Request, control: Control, receiver: Receiver) -> Send_Result,
}

limit_or :: proc(value, maximum: u64) -> u64 {
	if value == 0 || value > maximum {
		return maximum
	}
	return value
}

resolve_limits :: proc(l: Limits) -> Limits {
	return Limits {
		request_bytes = limit_or(l.request_bytes, REQUEST_LIMIT),
		response_bytes = limit_or(l.response_bytes, RESPONSE_LIMIT),
		line_bytes = limit_or(l.line_bytes, LINE_LIMIT),
		events = limit_or(l.events, EVENT_LIMIT),
		output_bytes = limit_or(l.output_bytes, OUTPUT_LIMIT),
	}
}
