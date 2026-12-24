package agent

// Vendor catalog, mirrored from Noko core/vendor.rs. Literals are static.

import "core:mem"

@(private = "file")
CATALOG := [Vendor]Vendor_Info {
	.ClaudeCode   = {"claude-code", "claude", "", true, true, false, true, false},
	.Codex        = {"codex", "codex", "", true, true, false, true, false},
	.Cursor       = {"cursor", "cursor-agent", "", true, false, false, false, false},
	.CursorAcp    = {"cursor-acp", "agent", "", true, false, false, false, false},
	.KiroAcp      = {"kiro-acp", "kiro-cli", "", true, false, false, true, false},
	.OpenCodeAcp  = {"opencode-acp", "opencode", "", true, false, false, false, false},
	.MuseAcp      = {"muse-acp", "muse", "", true, false, false, true, false},
	.PiRpc        = {"pi-rpc", "pi", "", true, false, false, false, false},
	.Antigravity  = {"antigravity", "agy", "", true, false, false, true, false},
	.CursorApi    = {"cursor-api", "", "CURSOR_API_KEY", false, false, true, false, false},
	.OpenAi       = {"openai", "", "OPENAI_API_KEY", false, false, true, false, true},
	.Anthropic    = {"anthropic", "", "ANTHROPIC_API_KEY", false, false, true, false, false},
	.Gemini       = {"gemini", "", "GEMINI_API_KEY", false, false, true, true, true},
	.OpenRouter   = {"openrouter", "", "OPENROUTER_API_KEY", false, false, true, false, true},
}

vendor_valid :: proc(v: Vendor) -> bool {
	return int(v) >= 0 && int(v) < len(Vendor)
}

vendor_all :: proc() -> [14]Vendor {
	return [14]Vendor {
		.ClaudeCode,
		.Codex,
		.Cursor,
		.CursorAcp,
		.KiroAcp,
		.OpenCodeAcp,
		.MuseAcp,
		.PiRpc,
		.Antigravity,
		.CursorApi,
		.OpenAi,
		.Anthropic,
		.Gemini,
		.OpenRouter,
	}
}

// Invalid enum values yield the zero Vendor_Info.
vendor_info :: proc(v: Vendor) -> Vendor_Info {
	if !vendor_valid(v) {
		return {}
	}
	return CATALOG[v]
}

// Exact byte equality. On failure `v` is meaningless.
parse_vendor :: proc(id: string) -> (v: Vendor, ok: bool) {
	for candidate in vendor_all() {
		if CATALOG[candidate].id == id {
			return candidate, true
		}
	}
	return {}, false
}

@(private = "file")
ACCESS_IDS := [Access_Level]string {
	.Locked           = "no-tools",
	.ReadOnly         = "read-only",
	.WorkspaceWrite   = "workspace-write",
	.DangerFullAccess = "danger-full-access",
}

// "" for an invalid value.
access_level_id :: proc(level: Access_Level) -> string {
	if level > .DangerFullAccess {
		return ""
	}
	return ACCESS_IDS[level]
}

// Exact byte equality. An empty string never parses, so "unspecified" stays the
// caller's decision. On failure `level` is meaningless.
parse_access_level :: proc(id: string) -> (level: Access_Level, ok: bool) {
	for candidate in Access_Level {
		if ACCESS_IDS[candidate] == id {
			return candidate, true
		}
	}
	return {}, false
}

// Copies s into a. Empty input needs no allocation.
dup_string :: proc(s: string, a: mem.Allocator) -> (out: string, ok: bool) {
	if len(s) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(s), a)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

// Releases a string produced by dup_string (wiping is the caller's decision).
free_string :: proc(s: string, a: mem.Allocator) {
	if len(s) > 0 {
		delete(s, a)
	}
}

pricing_lookup_keys :: proc(v: Vendor, model: string, a: mem.Allocator) -> (keys: []string, ok: bool) {
	if !vendor_valid(v) {
		return nil, false
	}
	n := 2 if v == .Antigravity else 1
	out, err := make([]string, n, a)
	if err != nil {
		return nil, false
	}
	if v == .Antigravity {
		PREFIX :: "gemini/"
		if len(model) > max(int) - len(PREFIX) {
			delete(out, a)
			return nil, false
		}
		buf, berr := make([]u8, len(PREFIX) + len(model), a)
		if berr != nil {
			delete(out, a)
			return nil, false
		}
		copy(buf, PREFIX)
		copy(buf[len(PREFIX):], model)
		out[0] = string(buf)
		second, sok := dup_string(model, a)
		if !sok {
			free_string(out[0], a)
			delete(out, a)
			return nil, false
		}
		out[1] = second
	} else {
		first, fok := dup_string(model, a)
		if !fok {
			delete(out, a)
			return nil, false
		}
		out[0] = first
	}
	return out, true
}

free_pricing_keys :: proc(keys: []string, a: mem.Allocator) {
	if keys == nil {
		return
	}
	for k in keys {
		free_string(k, a)
	}
	delete(keys, a)
}

// The effective API key variable: explicit override or the catalog default.
effective_api_key_env :: proc(config: Session_Config) -> string {
	if len(config.api_key_env) > 0 {
		return config.api_key_env
	}
	return vendor_info(config.vendor).default_api_key_env
}

// Fresh-session defaults from noko_adapter.rs: protocol 1.0, retry {2, 500, 4000}.
default_config :: proc(v: Vendor) -> Session_Config {
	return Session_Config {
		vendor = v,
		protocol_version = AGENT_PROTOCOL_VERSION,
		retry = Retry_Policy{max_attempts = 2, initial_delay_ms = 500, max_delay_ms = 4000},
	}
}
