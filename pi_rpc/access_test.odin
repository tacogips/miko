package pi_rpc

import "core:testing"

import "../agent"

@(test)
tool_levels_need_every_tool_granted :: proc(t: ^testing.T) {
	all := []string{"bash", "edit", "find", "grep", "ls", "read", "write"}
	o := Options{executable = "/x/pi", working_dir = "/w", allowed_tools = all}
	c := pi_config()
	for level in ([?]agent.Access_Level{.ReadOnly, .DangerFullAccess}) {
		c.access = level
		testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.None)
	}
	c.access = .WorkspaceWrite
	testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.UnsupportedCapability)
	c.access = agent.Access_Level(4)
	testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.InvalidParams)
	o.allowed_tools = []string{"bash", "edit", "find", "grep", "ls", "read"}
	c.access = .DangerFullAccess
	testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.UnsupportedCapability)
	c.access = .ReadOnly
	testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.None)
	o.allowed_tools = nil
	c.access = .Locked
	testing.expect_value(t, validate_config(&o, c).kind, agent.Error_Kind.None)
}

@(test)
tool_level_csv_is_exact :: proc(t: ^testing.T) {
	levels := [?]agent.Access_Level{.ReadOnly, .DangerFullAccess}
	wants := [?]string{"find,grep,ls,read", "bash,edit,find,grep,ls,read,write"}
	for level, i in levels {
		names, ok := level_tools(level)
		testing.expect(t, ok)
		csv, csv_ok := admit_tools(names, names, context.allocator)
		testing.expect(t, csv_ok)
		testing.expect_value(t, csv, wants[i])
		delete(csv)
	}
}

@(test)
tool_frames_are_classified_without_rejecting :: proc(t: ^testing.T) {
	start, st := classify(`{"type":"tool_execution_start","toolCallId":"A","toolName":"bash","args":{}}`, context.temp_allocator)
	testing.expect_value(t, st, Parse_Status.None)
	testing.expect(t, start.kind == .Tool && start.tool_event == .Start && start.tool_valid)
	end, _ := classify(`{"type":"tool_execution_end","toolCallId":"A","toolName":"bash"}`, context.temp_allocator)
	testing.expect(t, end.kind == .Tool && end.tool_event == .End && !end.tool_valid)
	bare, bare_st := classify(`{"type":"tool_execution_start"}`, context.temp_allocator)
	testing.expect_value(t, bare_st, Parse_Status.None)
	testing.expect(t, bare.kind == .Tool && !bare.tool_valid)
	update, _ := classify(`{"type":"tool_execution_update"}`, context.temp_allocator)
	testing.expect(t, update.tool_event == .Ignored)
}
