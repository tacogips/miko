#+private
package cursor

// Standalone Cursor CLI driver (native local stream-json vendor, not Cursor ACP
// and not the paid API). Authority comes only from Options. Nothing is
// inherited from the process, a user setting or the caller's environment.

import "../agent"
import "../process"
import "../wire"

// Concrete limits. Every one is named by design.md.
FRAME_LIMIT :: 1024 * 1024 // one stdout line before LF, CR included
STDOUT_LIMIT :: 16 * 1024 * 1024 // raw stdout bytes including delimiters
RECORD_LIMIT :: 4096 // nonempty records retained as progress
// Larger bounds of a tool level: tool records carry arguments and output.
TOOL_FRAME_LIMIT :: 8 * 1024 * 1024
TOOL_STDOUT_LIMIT :: 64 * 1024 * 1024
TOOL_RECORD_LIMIT :: 65536
NAME_LIMIT :: 256 // model and session ID, also after resolution
CHUNK_BYTES :: 64 * 1024
TURN_MAX_MS :: 86_400_000
GRACE_MS :: 250 // TERM to KILL
REAP_MS :: 1000 // KILL to reap
READY_SLICE_MS :: 10 // longest readiness wait
NAME_PUNCT :: "._-"

unsupported :: proc(message: string) -> agent.Agent_Error {
	return {kind = .UnsupportedCapability, message = message}
}

invalid :: proc(message: string) -> agent.Agent_Error {
	return {kind = .InvalidParams, message = message}
}

// A model name or session ID: 1..256 ASCII, alphanumeric first, then
// alphanumeric or one of . _ -.
name_ok :: proc(s: string) -> bool {
	return process.restricted_arg(s, NAME_LIMIT, NAME_PUNCT)
}

path_ok :: proc(p: string) -> bool {
	return process.abs_clean(p) && len(p) < process.PATH_MAX_BYTES
}

// Equal or nested paths are not distinct directories.
related :: proc(x, y: string) -> bool {
	return process.under(x, y) || process.under(y, x)
}

// Pure, filesystem free part of the host authority check.
validate_options :: proc(o: ^Options) -> agent.Agent_Error {
	if o == nil {
		return invalid("missing cursor options")
	}
	if !path_ok(o.executable) || !path_ok(o.working_dir) || !path_ok(o.home) || !path_ok(o.tmp_dir) {
		return invalid("cursor requires clean absolute paths")
	}
	if related(o.working_dir, o.home) || related(o.working_dir, o.tmp_dir) || related(o.home, o.tmp_dir) {
		return invalid("cursor directories must be distinct")
	}
	if o.timeout_ms == 0 || o.timeout_ms > TURN_MAX_MS {
		return invalid("cursor requires a positive bounded timeout")
	}
	if o.effort_form > .Exact {
		return invalid("invalid cursor effort form")
	}
	return {}
}

// Session-level admission. Fails closed and never touches the filesystem.
validate_config :: proc(o: ^Options, c: agent.Session_Config) -> agent.Agent_Error {
	if e := validate_options(o); e.kind != .None {
		return e
	}
	if c.vendor != .Cursor {
		return invalid("not a Cursor session")
	}
	if c.protocol_version != agent.AGENT_PROTOCOL_VERSION {
		return {kind = .UnsupportedProtocolVersion}
	}
	if c.effort > .Max || c.tool_policy > .ShellReadonly || c.permissions > .Ask || c.access > .DangerFullAccess {
		return invalid("invalid cursor enumeration")
	}
	if c.executable != o.executable || c.working_dir != o.working_dir {
		return invalid("cursor paths must match the host authorization")
	}
	if len(c.arguments) != 0 || len(c.env) != 0 || len(c.extra_env) != 0 {
		return unsupported("cursor accepts no arguments or environment")
	}
	if c.base_url != "" || c.provider_name != "" || c.api_key_env != "" {
		return unsupported("cursor accepts no endpoint, provider or key")
	}
	if c.web_search || c.permissions != .None || c.tool_policy != .NoTools {
		return unsupported("cursor permits no tools, search or permissions")
	}
	// --force removes every confinement, and without it print mode grants no
	// edit: no switch expresses "edit the workspace but stay confined".
	if c.access == .WorkspaceWrite {
		return unsupported("cursor cannot confine writes to the workspace")
	}
	if c.session_reuse {
		return unsupported("cursor does not support legacy session_reuse")
	}
	if !process.valid_text(c.system_prompt) {
		return invalid("invalid cursor system prompt")
	}
	if c.model != "" && !agent.valid_model(c.model) {
		return invalid("invalid cursor model")
	}
	if c.vendor_session_id != "" && !name_ok(c.vendor_session_id) {
		return invalid("invalid cursor session ID")
	}
	return agent.limits_error({}, unproven_limits(c.access), c.accept_unproven_limits)
}

unproven_limits :: proc(access: agent.Access_Level) -> agent.Limits {
	switch access {
	case .Locked: return {.Tools, .Sandbox}
	case .ReadOnly: return {.Sandbox}
	case .WorkspaceWrite, .DangerFullAccess: return {}
	}
	return {}
}

@(private)
resolve_conversation :: proc(o: ^Options, c: agent.Session_Config) -> (agent.Conversation_Options, bool, agent.Agent_Error) {
	conversation, explicit := o.conversation.?
	if !explicit { return {.Resume, c.vendor_session_id}, false, {} }
	if !agent.valid_conversation(conversation, name_ok) {
		return {}, false, invalid("invalid cursor conversation options")
	}
	if conversation.mode == .Ephemeral {
		return {}, false, unsupported("cursor always stores chats in its home")
	}
	if c.vendor_session_id != "" {
		return {}, false, invalid("conflicting cursor session ID")
	}
	return conversation, true, {}
}

blank :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case ' ', '\t', '\n', '\r', '\v', '\f':
		case:
			return false
		}
	}
	return true
}

IMAGE_REFUSAL :: "the Cursor CLI has no documented way to attach an image"

validate_input :: proc(i: agent.Turn_Input) -> agent.Agent_Error {
	if len(i.images) != 0 {
		return unsupported(IMAGE_REFUSAL)
	}
	if i.output_schema_json != "" {
		return unsupported("unsupported cursor prompt options")
	}
	if i.effort_override > .Max {
		return invalid("invalid cursor effort")
	}
	if i.model_override != "" && !agent.valid_model(i.model_override) {
		return invalid("invalid cursor model")
	}
	if !process.valid_text(i.prompt) || blank(i.prompt) {
		return invalid("invalid cursor prompt")
	}
	return {}
}

// --- model and effort -------------------------------------------------------------

MODEL_BUF :: 320 // 256 plus "-extra-high" and "-fast" with room to spare

Model_Buf :: struct {
	data: [MODEL_BUF]u8,
	n:    int,
}

effort_word :: proc(e: agent.Effort) -> string {
	switch e {
	case .None:
		return "none"
	case .Low:
		return "low"
	case .Medium:
		return "medium"
	case .High:
		return "high"
	case .XHigh:
		return "xhigh"
	case .Max:
		return "max"
	case .Unset:
	}
	return ""
}

has_prefix :: proc(s, p: string) -> bool {
	return len(s) >= len(p) && s[:len(p)] == p
}

has_suffix :: proc(s, p: string) -> bool {
	return len(s) >= len(p) && s[len(s) - len(p):] == p
}

// The pinned Noko algorithm, applied once, case sensitive. The result lives in
// buf and is only returned when it satisfies the model grammar again.
resolve_effort :: proc(buf: ^Model_Buf, model: string, effort: agent.Effort, form := Effort_Form.Suffix) -> (string, bool) {
	keep :: proc(out: ^Model_Buf, name: string) -> (string, bool) {
		if !agent.valid_model(name) {
			return "", false
		}
		out.n = len(name)
		copy(out.data[:], name)
		return string(out.data[:out.n]), true
	}
	if effort == .Unset || form == .Exact || !name_ok(model) {
		return keep(buf, model)
	}
	hyphen := false
	for i in 0 ..< len(model) {
		if model[i] == '-' {
			hyphen = true
		}
	}
	if !hyphen {
		return keep(buf, model)
	}
	base, fast := model, ""
	if has_suffix(model, "-fast") {
		base = model[:len(model) - len("-fast")]
		fast = "-fast"
	}
	long := form == .Long_Suffix
	requested := effort_word(effort)
	if effort == .XHigh && long {
		requested = "extra-high"
	}
	stem := ""
	found := false
	if has_suffix(base, "-extra-high") {
		stem = base[:len(base) - len("-extra-high")]
		found = true
	} else {
		cut := -1
		for i := len(base) - 1; i >= 0; i -= 1 {
			if base[i] == '-' {
				cut = i
				break
			}
		}
		if cut >= 0 {
			switch base[cut + 1:] {
			case "none", "low", "medium", "high", "xhigh", "max":
				stem = base[:cut]
				found = true
			}
		}
	}
	if !found && effort == .Medium && !long {
		return keep(buf, model)
	}
	if !found {
		stem = base
	}
	total := len(stem) + 1 + len(requested) + len(fast)
	if total > agent.MODEL_LIMIT {
		return "", false
	}
	at := 0
	for part in ([?]string{stem, "-", requested, fast}) {
		copy(buf.data[at:], part)
		at += len(part)
	}
	buf.n = at
	return keep(buf, string(buf.data[:at]))
}

// Model selection for one turn. Override and configured model are independent
// of the effort override and configured effort. Empty means: omit the pair.
select_model :: proc(buf: ^Model_Buf, c: agent.Session_Config, i: agent.Turn_Input, form := Effort_Form.Suffix) -> (string, bool) {
	model := i.model_override if i.model_override != "" else c.model
	if model == "" {
		return "", true
	}
	effort := i.effort_override if i.effort_override != .Unset else c.effort
	return resolve_effort(buf, model, effort, form)
}

// --- request ----------------------------------------------------------------------

ARGV_MAX :: 15

Request :: struct {
	words: [ARGV_MAX]string,
	count: int,
}

// argv after the executable: --print --output-format stream-json, the switches
// of the access level, optional
// --resume ID, optional --model MODEL, then -- and one literal prompt.
build_request :: proc(r: ^Request, exe, resume, model, prompt: string, access: agent.Access_Level = .Locked) {
	n := 0
	put :: proc(into: ^Request, at: ^int, word: string) {
		into.words[at^] = word
		at^ += 1
	}
	put(r, &n, exe)
	put(r, &n, "--print")
	put(r, &n, "--output-format")
	put(r, &n, "stream-json")
	#partial switch access {
	case .Locked, .ReadOnly:
		put(r, &n, "--mode")
		put(r, &n, "ask")
		put(r, &n, "--sandbox")
		put(r, &n, "enabled")
		if access == .ReadOnly do put(r, &n, "--trust")
	case .DangerFullAccess:
		put(r, &n, "--force")
		put(r, &n, "--sandbox")
		put(r, &n, "disabled")
		put(r, &n, "--trust")
	}
	if resume != "" {
		put(r, &n, "--resume")
		put(r, &n, resume)
	}
	if model != "" {
		put(r, &n, "--model")
		put(r, &n, model)
	}
	put(r, &n, "--")
	put(r, &n, prompt)
	r.count = n
}

// Aggregate argv and envp storage in bytes (text, NUL and pointer per entry,
// plus both terminators) and entries. Every addition is checked and nothing is
// allocated first.
// extra counts prompt bytes that r does not hold yet, so a prompt can be
// checked before it is composed.
request_fits :: proc(r: Request, extra: u64, home, tmp: string) -> bool {
	total, within := wire.accept_count(2 * size_of(cstring), extra, process.ARG_ENV_BYTES_LIMIT)
	if !within {
		return false
	}
	entries: u64 = 2
	for i in 0 ..< r.count {
		ok: bool
		total, ok = wire.accept_count(total, u64(len(r.words[i])) + 1 + size_of(cstring), process.ARG_ENV_BYTES_LIMIT)
		if !ok {
			return false
		}
		entries += 1
	}
	env := [2]u64{u64(len("HOME=") + len(home)), u64(len("TMPDIR=") + len(tmp))}
	for e in env {
		ok: bool
		total, ok = wire.accept_count(total, e + 1 + size_of(cstring), process.ARG_ENV_BYTES_LIMIT)
		if !ok {
			return false
		}
		entries += 1
	}
	return entries <= process.ARG_ENV_ENTRY_LIMIT
}

// Prompt text, optionally prefixed by the system prompt and two LF bytes.
prompt_length :: proc(system, prompt: string) -> u64 {
	if system == "" {
		return u64(len(prompt))
	}
	return u64(len(system)) + 2 + u64(len(prompt))
}
