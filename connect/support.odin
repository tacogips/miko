package connect

import "../agent"
import "../process"

Can :: enum u8 {No_Local_Program, Yes, Not_Documented}
Support :: struct {find, prepare, status, login, device_login, logout: Can}

@(private)
Provider :: struct {
	support: Support,
	status, login, device_login, logout: [3]cstring,
	status_stderr: process.Stderr_Mode,
}

@(private)
provider :: proc(v: agent.Vendor) -> Provider {
	switch v {
	case .Codex:
		return {{.Yes, .Yes, .Yes, .Yes, .Yes, .Yes},
			{"login", "status", nil}, {"login", nil, nil}, {"login", "--device-auth", nil}, {"logout", nil, nil}, .Merge}
	case .ClaudeCode:
		return {{.Yes, .Yes, .Yes, .Yes, .Not_Documented, .Yes},
			{"auth", "status", "--json"}, {"auth", "login", nil}, {}, {"auth", "logout", nil}, .Discard}
	case .Antigravity:
		return {{.Yes, .Yes, .Yes, .Yes, .Not_Documented, .Not_Documented},
			{"login", "--status", nil}, {"login", nil, nil}, {}, {}, .Discard}
	case .Cursor, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .PiRpc:
		return {support = {.Yes, .Yes, .Not_Documented, .Not_Documented, .Not_Documented, .Not_Documented}}
	case .CursorApi, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
		return {}
	}
	return {}
}

support :: proc(v: agent.Vendor) -> Support {
	return provider(v).support
}

@(private)
SAFE_PATH :: "/usr/bin:/bin:/usr/sbin:/sbin"
