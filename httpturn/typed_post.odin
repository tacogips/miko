package httpturn

import "core:mem"
import "core:strings"
import "../agent"
import "../wire"

Typed_Operation :: enum u8 {
	None,
	SystemOne,
	Extractions,
}

// A grant authorizes exactly one typed operation at one base. Keep the
// binding and callback contexts valid and stable through the call.
Typed_Grant :: struct {
	operation: Typed_Operation,
	provider, base: string,
	class: Destination,
	ctx: rawptr,
	revoked: proc(ctx: rawptr) -> bool,
}

Typed_Options :: struct {
	grant: Typed_Grant,
	transport: Typed_Transport,
	clock: Clock,
	deadline_ms: u64,
	limits: Limits,
}

// The method is POST. The host sets typesafe-danger-zone-images: true only
// when image_header is true and applies authorization out of band. All
// borrowed data is valid only during send.
Typed_Request :: struct {
	operation: Typed_Operation,
	provider: string,
	destination: Destination,
	base, target, media_type: string,
	body: []u8,
	image_header: bool,
}

// Send is synchronous, serial and nonreentrant. Honor Control before writes
// and during waits, recheck the destination at connect, and forbid redirects
// and fallback. Control and Receiver expire on return.
Typed_Transport :: struct {
	ctx: rawptr,
	send: proc(ctx: rawptr, request: Typed_Request, control: Control, receiver: Receiver) -> Send_Result,
}

@(private)
Post_Route :: struct {
	provider, base_path, suffix: string,
}

@(private)
typed_route :: proc(o: ^Typed_Options, operation: Typed_Operation) -> (Post_Route, bool) {
	if o == nil || o.transport.send == nil || o.clock.now_ms == nil || o.deadline_ms == 0 {
		return {}, false
	}
	g := o.grant
	if g.operation != operation || g.revoked == nil || g.class == .None || classify_base(g.base) != g.class {
		return {}, false
	}
	route: Post_Route
	switch operation {
	case .SystemOne:
		route = {"typesafe", "/v1", "/systemone"}
	case .Extractions:
		route = {"openrouter", "/api", "/alpha/extractions"}
	case .None:
		return {}, false
	}
	// classify_base already validated scheme, authority and path syntax.
	scheme_end := strings.index(g.base, "://") + 3
	path_start := strings.index_byte(g.base[scheme_end:], '/')
	return route, g.provider == route.provider && path_start >= 0 &&
		g.base[scheme_end + path_start:] == route.base_path
}

@(private)
post_target :: proc(base, suffix: string, tmp: mem.Allocator) -> (string, bool) {
	// Both operands are validated. Base is at most 2048 bytes and suffix
	// is a constant path chosen by the operation.
	target, err := make([]u8, len(base) + len(suffix), tmp)
	if err != nil {
		return "", false
	}
	copy(target, base)
	copy(target[len(base):], suffix)
	return string(target), true
}

@(private)
post_body_init :: proc(body: ^Out, tmp: mem.Allocator, limits: Limits) {
	out_init(body, tmp, limit_or(limits.request_bytes, DECISION_REQUEST_LIMIT))
}

@(private)
post_body_error :: proc(body: Out) -> Decisions_Error {
	if body.oom {
		return {kind = .OutOfMemory}
	}
	if body.bad {
		return request_failure(.InvalidConfig)
	}
	return request_failure(.TooLarge)
}

@(private)
post_fail :: proc(r: ^Run, violation: Answer_Violation) -> Decisions_Error {
	e := Decisions_Error{
		fault = r.s.fault, status = r.s.status, unknown_outcome = r.s.unknown,
	}
	switch {
	case r.oom:
		e.kind = .OutOfMemory
	case r.s.fault == .Status:
		e.kind = .Status
	case r.s.fault == .Cancelled || r.s.fault == .Sink:
		e.kind = .Cancelled
	case violation != .None:
		e.kind, e.answer = .Protocol, violation
	case r.s.fault == .Protocol || r.s.fault == .Late || r.s.fault == .Duplicate || r.s.fault == .Missing:
		e.kind, e.answer = .Protocol, .Decode
	case:
		e.kind = .Transport
	}
	return e
}

// lifetime: user, options, body and the request arena belong to the public
// operation on the current stack. The synchronous send cannot retain them.
@(private)
typed_post :: proc(
	o: ^Typed_Options, route: Post_Route, body: ^Out, images: bool,
	cancel: agent.Cancel, a, tmp: mem.Allocator,
	finalize: Finalize_Proc, user: rawptr, violation: ^Answer_Violation,
) -> Decisions_Error {
	target, ok := post_target(o.grant.base, route.suffix, tmp)
	if !ok {
		return {kind = .OutOfMemory}
	}
	r: Run
	run_storage_init(&r, .Buffered, resolve_limits(o.limits), cancel, a)
	defer run_destroy(&r)
	r.body = make([dynamic]u8, 0, 0, tmp)
	r.body_cap = limit_or(o.limits.response_bytes, DECISION_RESPONSE_LIMIT)
	r.typed = true
	r.require_200 = o.grant.operation == .Extractions
	r.clock, r.deadline_ms = o.clock, o.deadline_ms
	r.grant_ctx, r.revoked = o.grant.ctx, o.grant.revoked
	r.finalize, r.user = finalize, user
	run_typed_send(&r, o.transport, Typed_Request{
		operation = o.grant.operation,
		provider = route.provider,
		destination = o.grant.class,
		base = o.grant.base,
		target = target,
		media_type = JSON_MEDIA_TYPE,
		body = out_bytes(body),
		image_header = images,
	})
	if r.s.phase != .Success {
		return post_fail(&r, violation^)
	}
	return {}
}

@(private)
typed_root :: proc(r: ^Run, violation: ^Answer_Violation) -> (wire.Json, bool) {
	src := string(r.body[:])
	if !valid_utf8(src) {
		violation^ = .Decode
		return {}, fail_frame(r)
	}
	root, fail := wire.json_parse(src, r.frame_alloc)
	if fail == .Memory {
		return {}, fail_memory(r)
	}
	if fail != .None || root.kind != .Object {
		violation^ = .Decode
		return {}, fail_frame(r)
	}
	if _, found := wire.json_get(root, "error"); found {
		step(r, .Provider_Error, true)
		return {}, false
	}
	return root, true
}

@(private)
typed_depth_ok :: proc(v: wire.Json, depth: int) -> bool {
	if v.kind != .Array && v.kind != .Object {
		return true
	}
	if depth >= wire.JSON_MAX_DEPTH {
		return false
	}
	for item in v.items {
		if !typed_depth_ok(item, depth + 1) {
			return false
		}
	}
	return true
}

@(private)
typed_blob :: proc(text: string, depth: int, a: mem.Allocator, bad: Request_Violation) -> (wire.Json, Decisions_Error) {
	if !valid_utf8(text) {
		return {}, request_failure(bad)
	}
	v, fail := wire.json_parse(text, a)
	switch fail {
	case .None:
		if !typed_depth_ok(v, depth) {
			return {}, request_failure(.Depth)
		}
		return v, {}
	case .Memory:
		return {}, {kind = .OutOfMemory}
	case .Depth:
		return {}, request_failure(.Depth)
	case .Syntax, .Duplicate, .Too_Large:
		return {}, request_failure(bad)
	}
	return {}, request_failure(bad)
}

@(private)
typed_blank :: proc(s: string) -> bool {
	return strings.trim_space(s) == ""
}
