package acp

import "core:testing"
import "../agent"

@(test)
conversation_home_and_legacy_options :: proc(t: ^testing.T) {
	rows := [?]struct {
		conversation: agent.Conversation_Options,
		home, legacy: string,
		reuse, valid: bool,
	}{
		{{}, "", "", false, true},
		{{}, "", "legacy", true, true},
		{{}, "", "legacy", false, false},
		{{}, "/home/outside", "", false, false},
		{{.Create, ""}, "/home/outside", "", false, true},
		{{.Create, ""}, "", "", false, false},
		{{.Create, ""}, "/project", "", false, false},
		{{.Create, ""}, "/project/work/sub", "", false, false},
		{{.Create, ""}, "/home/../outside", "", false, false},
		{{.Resume, "vendor/id"}, "/home/outside", "", false, true},
		{{.Resume, "  "}, "/home/outside", "", false, false},
		{{.Resume, "vendor/id"}, "/home/outside", "legacy", true, false},
		{{.Resume, "vendor/id"}, "/home/outside", "", true, false},
	}
	for row in rows {
		o := Options{conversation = row.conversation, conversation_home = row.home}
		c := agent.Session_Config{accept_unproven_limits = true, vendor = .CursorAcp, executable = "/bin/fixture", working_dir = "/project/work",
		                          vendor_session_id = row.legacy, session_reuse = row.reuse}
		e := validate(&o, c, {})
		testing.expectf(t, (e.kind == .None) == row.valid, "%v: %v", row, e)
	}
}
