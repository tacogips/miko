package codex

import "core:mem"
import "core:strings"
import "core:testing"
import "../agent"
import "../wire"

@(test)
kept_thread_confirmation :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	BASE :: `{"thread":{"id":"test","ephemeral":false,"cwd":"/work","status":{"type":"idle"}},"cwd":"/work","model":"fixture","approvalPolicy":"never","sandbox":{"type":"workspaceWrite","networkAccess":false,"writableRoots":["/work/inner"]}}`
	rows := [?]struct { name, from, to: string, valid: bool }{
		{"valid", `"test"`, `"test"`, true},
		{"anonymous", `"id":"test",`, "", false},
		{"mismatched", `"test"`, `"other"`, false},
		{"invalid id", `"test"`, `"-test"`, false},
		{"stored cwd absent", `,"cwd":"/work"`, "", true},
		{"stored cwd NULL", `"cwd":"/work"`, `"cwd":null`, false},
		{"stored cwd different", `"cwd":"/work"`, `"cwd":"/wrong"`, false},
		{"cwd unconfirmed", `},"cwd":"/work",`, "},", false},
		{"cwd different", `},"cwd":"/work",`, `},"cwd":"/wrong",`, false},
		{"ephemeral", `"ephemeral":false`, `"ephemeral":true`, false},
		{"ephemeral missing", `"ephemeral":false,`, "", false},
		{"model missing", `"model":"fixture",`, "", false},
		{"model blank", `"model":"fixture"`, `"model":" "`, false},
		{"wrong model", `"model":"fixture"`, `"model":"other"`, false},
		{"approval missing", `"approvalPolicy":"never",`, "", false},
		{"approval differs", `"never"`, `"on-request"`, false},
		{"sandbox missing", `,"sandbox":{"type":"workspaceWrite","networkAccess":false,"writableRoots":["/work/inner"]}`, "", false},
		{"sandbox string", `{"type":"workspaceWrite","networkAccess":false,"writableRoots":["/work/inner"]}`, `"workspaceWrite"`, false},
		{"sandbox wider", `"workspaceWrite"`, `"dangerFullAccess"`, false},
		{"network missing", `,"networkAccess":false`, "", true},
		{"network enabled", `"networkAccess":false`, `"networkAccess":true`, false},
		{"network invalid", `"networkAccess":false`, `"networkAccess":null`, false},
		{"roots missing", `,"writableRoots":["/work/inner"]`, "", true},
		{"roots unclean", `"/work/inner"`, `"/work/../outside"`, false},
		{"roots outside", `"/work/inner"`, `"/workspace/inner"`, false},
		{"roots relative", `"/work/inner"`, `"inner"`, false},
		{"roots wrong type", `["/work/inner"]`, `[42]`, false},
		{"active", `"idle"`, `"active"`, false},
		{"system error", `"idle"`, `"systemError"`, false},
		{"thread unloaded", `"idle"`, `"notLoaded"`, true},
		{"status missing", `,"status":{"type":"idle"}`, "", false},
	}
	h := Handle{ask = .Resume, ask_id = "test", cwd_s = "/work", model = "fixture", access = .WorkspaceWrite}
	for row in rows {
		text, replaced := strings.replace(BASE, row.from, row.to, 1, a)
		if !testing.expect(t, replaced || row.from == row.to, row.name) { continue }
		result, parse := wire.json_parse(text, a)
		if !testing.expect(t, parse == .None, row.name) { continue }
		identity, valid := check_result(&h, 2, result)
		testing.expectf(t, valid == row.valid && (!valid || identity == "test"), "%s", row.name)
	}
	base, parse := wire.json_parse(BASE, a)
	testing.expect(t, parse == .None)
	h.ask, h.ask_id, h.model = .Create, "", ""
	id, valid := check_result(&h, 2, base)
	testing.expect(t, valid && id == "test")
}

@(test)
kept_thread_request_bytes :: proc(t: ^testing.T) {
	base :: `"cwd":"/work","sandbox":"read-only","approvalPolicy":"never","config":{"web_search":"disabled","mcp_servers":{},"include_apply_patch_tool":false,"features":{"shell_tool":false,"unified_exec":false,"apply_patch_freeform":false,"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false,"view_image":false,"image_generation":false,"sleep_tool":false,"hooks":false}}`
	b: Wbuf
	wb_init(&b, context.allocator)
	defer wb_release(&b)
	testing.expect(t, build_thread_start(&b, "/work", "fixture"))
	testing.expect_value(t, wb_string(&b), `{"id":2,"method":"thread/start","params":{"ephemeral":true,` + base + `,"model":"fixture"}}` + "\n")
	wb_clear(&b)
	testing.expect(t, build_thread_start(&b, "/work", "", ephemeral = false))
	testing.expect_value(t, wb_string(&b), `{"id":2,"method":"thread/start","params":{"ephemeral":false,` + base + "}}\n")
	wb_clear(&b)
	testing.expect(t, build_thread_resume(&b, "thread-1", "/work", "fixture", .Locked))
	testing.expect_value(t, wb_string(&b), `{"id":2,"method":"thread/resume","params":{"threadId":"thread-1","excludeTurns":true,` + base + `,"model":"fixture"}}` + "\n")
	wb_clear(&b)
	testing.expect(t, build_thread_end(&b, "thread-1", .Archive))
	testing.expect_value(t, wb_string(&b), `{"id":2,"method":"thread/archive","params":{"threadId":"thread-1"}}` + "\n")
	wb_clear(&b)
	testing.expect(t, build_thread_end(&b, "thread-1", .Delete))
	testing.expect_value(t, wb_string(&b), `{"id":2,"method":"thread/delete","params":{"threadId":"thread-1"}}` + "\n")
}

@(test)
resumed_usage_only_counts_new_tokens :: proc(t: ^testing.T) {
	base := agent.Usage{
		present = {.Input, .Output, .Cached_Input, .Total},
		input_tokens = 100, output_tokens = 100, cached_input_tokens = 100, total_tokens = 120,
	}
	now := agent.Usage{
		present = {.Input, .Output, .Total, .Reasoning_Output, .Context_Window},
		input_tokens = 100, output_tokens = 90, total_tokens = 130, reasoning_output_tokens = 25, context_window = 4096,
	}
	got := usage_since(base, true, now)
	testing.expect(t, got.present == {.Input, .Total, .Context_Window})
	testing.expect(t, got.input_tokens == 0 && got.output_tokens == 0 && got.cached_input_tokens == 0 &&
	              got.reasoning_output_tokens == 0 && got.total_tokens == 10 && got.context_window == 4096)
	got = usage_since(base, false, now)
	testing.expect_value(t, got, agent.Usage{present = {.Context_Window}, context_window = 4096})
}
