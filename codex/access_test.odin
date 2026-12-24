package codex

import "core:strings"
import "core:testing"

import "../agent"
import "../wire"

@(test)
tool_level_thread_start_is_exact :: proc(t: ^testing.T) {
	levels := [?]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}
	words := [?]string{"read-only", "workspace-write", "danger-full-access"}
	for level, i in levels {
		b: Wbuf
		wb_init(&b, context.allocator)
		defer wb_release(&b)
		testing.expect(t, build_thread_start(&b, "/w", "", level))
		want := strings.concatenate({
			`{"id":2,"method":"thread/start","params":{"ephemeral":true,"cwd":"/w","sandbox":"`, words[i],
			`","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{},"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}}}`,
			"\n",
		}, context.temp_allocator)
		testing.expect_value(t, string(b.data[:b.n]), want)
	}
}

@(test)
tool_level_requires_the_exact_sandbox_echo :: proc(t: ^testing.T) {
	Case :: struct {
		level: agent.Access_Level,
		json:  string,
		ok:    bool,
	}
	cases := [?]Case {
		{.Locked, `{}`, true},
		{.Locked, `{"sandbox":null}`, true},
		{.Locked, `{"sandbox":{"type":"readOnly"}}`, true},
		{.Locked, `{"sandbox":"danger-full-access"}`, false},
		{.ReadOnly, `{}`, false},
		{.ReadOnly, `{"sandbox":"read-only"}`, true},
		{.ReadOnly, `{"sandbox":{"type":"readOnly"}}`, true},
		{.WorkspaceWrite, `{"sandbox":{"type":"workspaceWrite"}}`, true},
		{.WorkspaceWrite, `{"sandbox":"read-only"}`, false},
		{.DangerFullAccess, `{"sandbox":"danger-full-access"}`, true},
		{.DangerFullAccess, `{"sandbox":{"type":"dangerFullAccess"}}`, true},
		{.DangerFullAccess, `{"sandbox":{"type":"readOnly"}}`, false},
		{.DangerFullAccess, `{"sandbox":{"type":"externalSandbox"}}`, false},
		{.DangerFullAccess, `{"sandbox":null}`, false},
		{.DangerFullAccess, `{"sandbox":7}`, false},
	}
	for c in cases {
		v, fail := wire.json_parse(c.json, context.temp_allocator)
		testing.expect_value(t, fail, wire.Json_Fail.None)
		testing.expectf(t, sandbox_echo_ok(c.level, v) == c.ok, "%v %s", c.level, c.json)
	}
}

@(test)
tool_items_are_accounted_only_at_a_tool_level :: proc(t: ^testing.T) {
	h: Handle
	v, _ := wire.json_parse(`{"item":{"type":"commandExecution","id":"A","status":"failed"}}`, context.temp_allocator)
	m, ok := map_note(&h, "item/completed", v)
	testing.expect(t, ok)
	testing.expect_value(t, m.note, Note_Kind.Tool)
	h.access = .DangerFullAccess
	m, ok = map_note(&h, "item/completed", v)
	testing.expect(t, ok)
	testing.expect_value(t, m.note, Note_Kind.Display)
	testing.expect_value(t, m.tool_change, agent.Tool_Change.Failed)
	testing.expect_value(t, m.tool_kind, agent.Tool_Kind.Execute)
	m, ok = map_note(&h, "item/started", v)
	testing.expect_value(t, m.tool_change, agent.Tool_Change.Started)
	o, _ := wire.json_parse(`{"delta":"secret"}`, context.temp_allocator)
	m, ok = map_note(&h, "item/commandExecution/outputDelta", o)
	testing.expect_value(t, m.note, Note_Kind.Other)
}
