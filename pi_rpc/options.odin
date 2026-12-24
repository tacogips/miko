package pi_rpc

// Explicit launch authority for one Pi RPC turn. Everything the child may see or
// do comes from Options (host-owned) or from fields validated here; nothing is
// inherited from the process, a user setting or the caller's environment.

import "core:mem"
import "core:unicode/utf8"
import "../agent"
import "../process"

FRAME_LIMIT :: 1024 * 1024 // payload before LF, optional CR included
STDOUT_LIMIT :: 16 * 1024 * 1024 // every byte read, skipped or not
TOOL_STDOUT_LIMIT :: 64 * 1024 * 1024 // the same at a tool level
FRAME_COUNT_LIMIT :: 65536
PROMPT_LIMIT :: 4 * 1024 * 1024
TEXT_LIMIT :: 4 * 1024 * 1024 // aggregate decoded display text
COMMAND_LIMIT :: 26 * 1024 * 1024 // every encoded command together
ID_LIMIT :: 256 // longest peer dialog ID that is echoed back
PATH_LIMIT :: 1024
MODEL_LIMIT :: 256
TOOL_NAME_LIMIT :: 64
TURN_DEFAULT_MS :: 120_000
TURN_MAX_MS :: 86_400_000
ABORT_MS :: 100 // separate cap for abort and dialog responses
GRACE_MAX_MS :: 500
REAP_MAX_MS :: 2000
// Reject unreasonable host input before applying the smaller execution caps.
@(private) MAX_CLEANUP_OPTION_MS :: 60_000
@(private) PROVIDER_NAME :: "openrouter"
CREDENTIAL_NAME :: "OPENROUTER_API_KEY"
CREDENTIAL_LIMIT :: 4096

// Options are host-owned and borrowed until the driver is closed.
Options :: struct {
	executable:      string, // host-pinned absolute launcher
	working_dir:     string, // host-pinned absolute working directory
	scratch_root:    string, // absolute parent of the private run directory; TMPDIR when empty
	allowed_models:  []string, // exact "vendor/model" grants
	allowed_tools:   []string, // grants for the pure tool admission only
	live_credential: bool, // independent grant for one OPENROUTER_API_KEY
	turn_ms:         u64, // 0 selects TURN_DEFAULT_MS
	grace_ms:        u64, // TERM to KILL, 0 selects GRACE_MAX_MS, capped
	reap_ms:         u64, // KILL to reap, 0 selects REAP_MAX_MS, capped
}

unsupported :: proc(message: string) -> agent.Agent_Error {
	return {kind = .UnsupportedCapability, message = message}
}

invalid :: proc(message: string) -> agent.Agent_Error {
	return {kind = .InvalidParams, message = message}
}

// vendor/model, one slash, ASCII alphanumerics and - _ . :, no leading dash.
model_syntax :: proc(m: string) -> bool {
	if len(m) == 0 || len(m) > MODEL_LIMIT || m[0] == '-' {
		return false
	}
	slash := -1
	for i in 0 ..< len(m) {
		if m[i] == '/' {
			slash = i
			break
		}
	}
	if slash <= 0 || slash == len(m) - 1 {
		return false
	}
	for i in 0 ..< len(m) {
		if i == slash {
			continue
		}
		b := m[i]
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' || b == ':'
		if !ok {
			return false
		}
	}
	return true
}

in_grant :: proc(grant: []string, value: string) -> bool {
	for g in grant {
		if g == value {
			return true
		}
	}
	return false
}

// "" and "pi" leave model selection to the child; anything else needs an exact
// grant and the vendor/model grammar. Returns the model to select or "".
model_choice :: proc(o: ^Options, model: string) -> (selected: string, err: agent.Agent_Error) {
	if model == "" || model == "pi" {
		return "", {}
	}
	if !in_grant(o.allowed_models, model) || !model_syntax(model) {
		return "", unsupported("pi RPC model is not granted")
	}
	return model, {}
}

tool_syntax :: proc(t: string) -> bool {
	if len(t) == 0 || len(t) > TOOL_NAME_LIMIT {
		return false
	}
	for i in 0 ..< len(t) {
		b := t[i]
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-') {
			return false
		}
	}
	return true
}

// Pure admission of a named tool subset (policy.rs): every name must be
// well-formed and granted. The canonical value is the sorted, de-duplicated
// comma list that --tools carries at a tool level; .Locked requests none.
admit_tools :: proc(grant, requested: []string, a: mem.Allocator) -> (csv: string, ok: bool) {
	if len(requested) == 0 {
		return "", true
	}
	names, err := make([]string, len(requested), a)
	if err != nil {
		return "", false
	}
	defer delete(names, a)
	for t, i in requested {
		if !tool_syntax(t) || !in_grant(grant, t) {
			return "", false
		}
		names[i] = t
	}
	for i in 1 ..< len(names) {
		v := names[i]
		j := i
		for j > 0 && names[j - 1] > v {
			names[j] = names[j - 1]
			j -= 1
		}
		names[j] = v
	}
	total := 0
	count := 0
	for t, i in names {
		if i > 0 && names[i - 1] == t {
			continue
		}
		total += len(t) + (1 if count > 0 else 0)
		count += 1
	}
	buf, berr := make([]u8, total, a)
	if berr != nil {
		return "", false
	}
	at := 0
	for t, i in names {
		if i > 0 && names[i - 1] == t {
			continue
		}
		if at > 0 {
			buf[at] = ','
			at += 1
		}
		copy(buf[at:], t)
		at += len(t)
	}
	return string(buf), true
}

// The built-in tools of each tool level. There is no sandbox switch, so the
// list is the whole confinement and is never trimmed to fit the grant.
PI_READ_TOOLS := [?]string{"find", "grep", "ls", "read"}
PI_DANGER_TOOLS := [?]string{"bash", "edit", "find", "grep", "ls", "read", "write"}

level_tools :: proc(access: agent.Access_Level) -> (names: []string, ok: bool) {
	switch access {
	case .Locked: return nil, true
	case .ReadOnly: return PI_READ_TOOLS[:], true
	case .WorkspaceWrite: return nil, false
	case .DangerFullAccess: return PI_DANGER_TOOLS[:], true
	}
	return nil, false
}

ARGV_MAX :: 20

// Fixed argument vector (policy.rs order). Entry 0 is filled by the caller with
// the launcher. tools_csv is empty at .Locked; model is empty to let the child
// choose. Strings are borrowed.
build_argv :: proc(out: ^[ARGV_MAX]string, model, tools_csv: string) -> int {
	fixed := [?]string{
		"--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates",
		"--no-themes", "--no-context-files", "--no-mcp", "--no-approve",
	}
	n := 1
	for s in fixed {
		out[n] = s
		n += 1
	}
	if tools_csv == "" {
		out[n] = "--no-tools"
		n += 1
	} else {
		out[n] = "--tools"
		out[n + 1] = tools_csv
		n += 2
	}
	if model != "" {
		out[n] = "--provider"
		out[n + 1] = PROVIDER_NAME
		out[n + 2] = "--model"
		out[n + 3] = model
		n += 4
	}
	return n
}

// The only environment value that may carry a secret: one explicit, separately
// granted OPENROUTER_API_KEY. Returns "" when no credential is supplied.
credential_choice :: proc(o: ^Options, c: agent.Session_Config) -> (value: string, err: agent.Agent_Error) {
	if len(c.extra_env) == 0 {
		return "", {}
	}
	e := c.extra_env[0]
	if len(c.extra_env) != 1 || e.name != CREDENTIAL_NAME || e.value == "" || len(e.value) > CREDENTIAL_LIMIT || !o.live_credential || !process.valid_text(e.value) {
		return "", unsupported("pi RPC credential is not granted")
	}
	return e.value, {}
}

// Validation of host authority. Independent of launch and of the prompt.
validate_options :: proc(o: ^Options) -> agent.Agent_Error {
	if o == nil || !process.abs_clean(o.executable) || !process.abs_clean(o.working_dir) || len(o.executable) > PATH_LIMIT || len(o.working_dir) > PATH_LIMIT {
		return invalid("pi RPC requires an absolute launcher and working directory")
	}
	if o.scratch_root != "" && (!process.abs_clean(o.scratch_root) || len(o.scratch_root) > PATH_LIMIT) {
		return invalid("invalid pi RPC scratch root")
	}
	if o.grace_ms > MAX_CLEANUP_OPTION_MS || o.reap_ms > MAX_CLEANUP_OPTION_MS || o.turn_ms > TURN_MAX_MS {
		return invalid("pi RPC budget exceeds limit")
	}
	return {}
}

// Session-level validation: independent grants, no per-turn override of what the
// host pinned, no feature Pi RPC does not provide.
validate_config :: proc(o: ^Options, c: agent.Session_Config) -> agent.Agent_Error {
	if e := validate_options(o); e.kind != .None {
		return e
	}
	if c.vendor != .PiRpc {
		return invalid("not a Pi RPC session")
	}
	if c.protocol_version != agent.AGENT_PROTOCOL_VERSION {
		return {kind = .UnsupportedProtocolVersion}
	}
	if c.executable != "" || len(c.arguments) != 0 {
		return unsupported("pi RPC launch arguments are host-pinned")
	}
	if c.working_dir != "" && c.working_dir != o.working_dir {
		return invalid("pi RPC working directory is host-pinned")
	}
	if c.system_prompt != "" || c.base_url != "" || c.provider_name != "" || c.api_key_env != "" {
		return unsupported("unsupported pi RPC configuration")
	}
	if c.effort != .Unset || c.web_search || c.permissions != .None || c.tool_policy != .NoTools {
		return unsupported("unsupported pi RPC configuration")
	}
	if c.access > .DangerFullAccess {
		return invalid("unknown access level")
	}
	tools, expressible := level_tools(c.access)
	if !expressible {
		return unsupported("pi RPC cannot confine writes to the workspace")
	}
	for name in tools {
		if !in_grant(o.allowed_tools, name) {
			return unsupported("pi RPC tool is not granted")
		}
	}
	if len(c.env) != 0 {
		return unsupported("pi RPC does not accept caller environment")
	}
	if c.vendor_session_id != "" || c.session_reuse {
		return unsupported("pi RPC sessions are not reusable")
	}
	r := agent.clamp_retry(c.retry)
	if r.max_attempts != 1 || r.initial_delay_ms != 0 || r.max_delay_ms != 0 {
		return invalid("pi RPC allows one attempt without delay")
	}
	if len(c.model) > MODEL_LIMIT || !utf8.valid_string(c.model) {
		return invalid("invalid pi RPC model")
	}
	if _, e := model_choice(o, c.model); e.kind != .None {
		return e
	}
	if _, e := credential_choice(o, c); e.kind != .None {
		return e
	}
	return {}
}

validate_input :: proc(input: agent.Turn_Input) -> agent.Agent_Error {
	if len(input.images) != 0 || input.output_schema_json != "" || input.model_override != "" || input.effort_override != .Unset {
		return unsupported("unsupported pi RPC prompt options")
	}
	if len(input.prompt) > PROMPT_LIMIT || !utf8.valid_string(input.prompt) {
		return invalid("invalid pi RPC prompt")
	}
	return {}
}
