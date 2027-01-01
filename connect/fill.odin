package connect

import "base:intrinsics"

import "../agent"

Fill_Reason :: enum u8 {None, Not_Ready, Replaced, Wrong_Options, Needs_Kept_Conversation}

@(private)
can_fill :: proc(c: ^Connection) -> Fill_Reason {
	if c.state.command != .None || c.state.verify || c.state.phase == .Absent do return .Not_Ready
	if !check_identity(c) do return .Replaced
	if !c.prepared.ready || !prepared_dirs_valid(&c.prepared) do return .Not_Ready
	return .None
}

// lifetime: returned strings and any supplied env borrow c until mutation or destroy.
fill_session :: proc(c: ^Connection, s: ^agent.Session_Config) -> Fill_Reason {
	if reason := can_fill(c); reason != .None do return reason
	s.vendor = c.program.vendor
	s.working_dir = c.prepared.work
	s.executable = "" if s.vendor == .PiRpc else c.program.path
	if c.prepared.env_count > 0 do s.env = c.prepared.env[:c.prepared.env_count]
	return .None
}

// lifetime: written option strings borrow c until mutation or destroy.
fill_options :: proc(c: ^Connection, o: ^$T) -> Fill_Reason {
	if reason := can_fill(c); reason != .None do return reason
	when !intrinsics.type_is_struct(T) {
		return .Wrong_Options
	} else {
		switch c.program.vendor {
		case .Codex, .ClaudeCode:
			// These two drivers take the launch fields from Session_Config.
			return .None
		case .Cursor:
			when intrinsics.type_has_field(T, "executable") && intrinsics.type_has_field(T, "working_dir") &&
			     intrinsics.type_has_field(T, "home") && intrinsics.type_has_field(T, "tmp_dir") {
				when type_of(o.executable) == string && type_of(o.working_dir) == string &&
				     type_of(o.home) == string && type_of(o.tmp_dir) == string {
					o.executable, o.working_dir = c.program.path, c.prepared.work
					o.home, o.tmp_dir = c.prepared.home, c.prepared.tmp
					return .None
				}
			}
		case .PiRpc:
			when intrinsics.type_has_field(T, "executable") && intrinsics.type_has_field(T, "working_dir") &&
			     intrinsics.type_has_field(T, "scratch_root") {
				when type_of(o.executable) == string && type_of(o.working_dir) == string &&
				     type_of(o.scratch_root) == string {
					o.executable, o.working_dir = c.program.path, c.prepared.work
					o.scratch_root = c.prepared.tmp
					return .None
				}
			}
		case .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .Antigravity:
			when intrinsics.type_has_field(T, "scratch_root") && intrinsics.type_has_field(T, "conversation_home") &&
			     intrinsics.type_has_field(T, "conversation") {
				when type_of(o.scratch_root) == string && type_of(o.conversation_home) == string &&
				     type_of(o.conversation) == agent.Conversation_Options {
					if o.conversation.mode == .Ephemeral do return .Needs_Kept_Conversation
					o.scratch_root, o.conversation_home = c.prepared.tmp, c.prepared.home
					return .None
				}
			}
		case .CursorApi, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
		}
		return .Wrong_Options
	}
}
