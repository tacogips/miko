package claude

import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

import "../agent"
import "../wire"

@(private = "file")
Seen :: struct {
	kinds: [dynamic]agent.Event_Kind,
	texts: [dynamic]string,
}

@(private = "file")
seen_emit :: proc(ctx: rawptr, e: agent.Event) -> bool {
	s := (^Seen)(ctx)
	append(&s.kinds, e.kind)
	append(&s.texts, strings.clone(e.text))
	return true
}

@(private = "file")
Fed :: struct {
	arena: mem.Dynamic_Arena,
	run:   ^Run,
	h:     Handle,
	seen:  Seen,
}

@(private = "file")
fed_init :: proc(f: ^Fed, access: agent.Access_Level, input: string) {
	mem.dynamic_arena_init(&f.arena)
	a := mem.dynamic_arena_allocator(&f.arena)
	f.h.limits = Limits{1000, 100, 100, 4096, 65536}
	f.h.access = access
	r := new(Run, a)
	f.h.accept_unproven = true
	r.h = &f.h
	r.scratch = a
	r.sink = agent.Event_Sink{ctx = &f.seen, emit = seen_emit}
	r.frame = make([dynamic]u8, 0, 64, a)
	r.text = make([dynamic]u8, 0, 0, a)
	r.snap = make([dynamic]u8, 0, 0, a)
	wire.wipe_arena_init(&r.arena, a)
	r.arena_alloc = wire.wipe_arena_allocator(&r.arena)
	agent.tool_ledger_init(&r.tools, a)
	life_apply(r, .Init)
	life_apply(r, .Spawn)
	life_apply(r, .Write)
	life_apply(r, .Submit_Done)
	f.run = r
	feed(r, transmute([]u8)input)
}

@(private = "file")
fed_destroy :: proc(f: ^Fed) {
	for s in f.seen.texts {
		delete(s)
	}
	delete(f.seen.kinds)
	delete(f.seen.texts)
	mem.dynamic_arena_destroy(&f.arena)
}

@(private = "file")
INIT_DANGER :: `{"type":"system","subtype":"init","permissionMode":"bypassPermissions"}` + "\n"
@(private = "file")
RESULT_OK :: `{"type":"result","subtype":"success","is_error":false,"result":"done"}` + "\n"

@(test)
tool_level_argv_is_exact :: proc(t: ^testing.T) {
	want := [agent.Access_Level]string {
		.Locked           = `-p|--input-format|stream-json|--output-format|stream-json|--verbose|--include-partial-messages|--tools||--permission-mode|dontAsk|--disable-slash-commands|--strict-mcp-config|--mcp-config|{"mcpServers":{}}|--no-session-persistence`,
		.ReadOnly         = `-p|--input-format|stream-json|--output-format|stream-json|--verbose|--include-partial-messages|--permission-mode|plan|--setting-sources||--disable-slash-commands|--strict-mcp-config|--mcp-config|{"mcpServers":{}}|--no-session-persistence`,
		.WorkspaceWrite   = `-p|--input-format|stream-json|--output-format|stream-json|--verbose|--include-partial-messages|--permission-mode|acceptEdits|--setting-sources||--disable-slash-commands|--strict-mcp-config|--mcp-config|{"mcpServers":{}}|--no-session-persistence`,
		.DangerFullAccess = `-p|--input-format|stream-json|--output-format|stream-json|--verbose|--include-partial-messages|--permission-mode|bypassPermissions|--disable-slash-commands|--strict-mcp-config|--mcp-config|{"mcpServers":{}}|--no-session-persistence`,
	}
	for level in agent.Access_Level {
		out: [ARGS_MAX]string
		n := fixed_args(level, &out)
		got := strings.join(out[:n], "|", context.temp_allocator)
		testing.expect_value(t, got, want[level])
		testing.expect_value(t, argv_entries(false, false, level), n + 1)
	}
}

@(test)
tool_level_requires_the_applied_mode :: proc(t: ^testing.T) {
	inputs := [?]string {
		`{"type":"system","subtype":"init"}` + "\n",
		`{"type":"system","subtype":"init","permissionMode":"default"}` + "\n",
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"A","name":"Bash"}]}}` + "\n",
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"A"}]}}` + "\n",
		RESULT_OK,
	}
	for input, i in inputs {
		f: Fed
		fed_init(&f, .DangerFullAccess, input)
		testing.expect(t, f.run.failed)
		testing.expect_value(t, f.run.failure.kind, agent.Error_Kind.UnsupportedCapability)
		testing.expect_value(t, f.run.failure.code, agent.LIMITS_REFUSED if i == 1 else agent.LIMITS_UNPROVEN)
		fed_destroy(&f)
	}
	f: Fed
	fed_init(&f, .DangerFullAccess, `{"type":"result","subtype":"error","is_error":true}` + "\n")
	testing.expect_value(t, f.run.failure.kind, agent.Error_Kind.Process)
	fed_destroy(&f)
}

@(test)
tool_level_counts_and_ignores_tool_stream_records :: proc(t: ^testing.T) {
	input := INIT_DANGER +
		`{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"A","name":"Bash"}}}` + "\n" +
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"x"}}}` + "\n" +
		`{"type":"stream_event","parent_tool_use_id":"A","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"sub"}}}` + "\n" +
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"A","name":"Bash"}]}}` + "\n" +
		`{"type":"assistant","parent_tool_use_id":"A","message":{"content":[{"type":"tool_use","id":"B","name":"Read"}]}}` + "\n" +
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"A","name":"Bash"}]}}` + "\n" +
		`{"type":"tool_progress"}` + "\n" + `{"type":"tool_use_summary"}` + "\n" +
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"A"}]}}` + "\n" +
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"A"}]}}` + "\n" +
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"B","is_error":true}]}}` + "\n" +
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"C"}]}}` + "\n" +
		`{"type":"result","subtype":"success","is_error":false,"result":"done","permission_denials":[{"tool_name":"secret"}]}` + "\n"
	f: Fed
	fed_init(&f, .DangerFullAccess, input)
	defer fed_destroy(&f)
	testing.expect(t, !f.run.failed)
	testing.expect_value(t, f.run.tools.counts, agent.Tool_Counts{started = 3, finished = 2, failed = 1, denied = 1})
	want := []string{"tool started: execute", "tool started: read", "tool finished: execute", "tool failed: read", "tool finished: other", "tool or permission request denied"}
	testing.expectf(t, slice.equal(f.seen.texts[:], want), "texts %v", f.seen.texts)
	testing.expect_value(t, len(f.run.text), 0)
}

@(test)
tool_level_rejects_bad_tool_records :: proc(t: ^testing.T) {
	inputs := [?]string {
		`{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}` + "\n",
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":7,"name":"Bash"}]}}` + "\n",
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"A","is_error":"no"}]}}` + "\n",
		`{"type":"control_request"}` + "\n",
	}
	wants := [?]agent.Error_Kind{.Protocol, .Protocol, .Protocol, .UnsupportedCapability}
	for input, i in inputs {
		f: Fed
		fed_init(&f, .DangerFullAccess, strings.concatenate({INIT_DANGER, input}, context.temp_allocator))
		testing.expect_value(t, f.run.failure.kind, wants[i])
		fed_destroy(&f)
	}
	f: Fed
	fed_init(&f, .Locked, `{"type":"tool_progress"}` + "\n")
	testing.expect_value(t, f.run.failure.kind, agent.Error_Kind.UnsupportedCapability)
	testing.expect_value(t, f.run.failure.code, i64(0))
	fed_destroy(&f)
}

@(test)
conversation_argv_preserves_all_access_switches :: proc(t: ^testing.T) {
	for level in agent.Access_Level {
		base, create, resume: [ARGS_MAX]string
		n := fixed_args(level,&base)
		c := fixed_args(level,&create,{.Create,""})
		opts := Conversation_Options{.Resume,"opaque-1"}
		r := fixed_args(level,&resume,opts)
		testing.expect(t,c == n-1 && r == n+1)
		for i in 0..<c {
			testing.expect_value(t,create[i],base[i])
			testing.expect_value(t,resume[i],base[i])
		}
		testing.expect(t,resume[r-2] == "--resume" && resume[r-1] == opts.resume_id)
		layout := argv_layout(4,0,false,level,opts)
		bytes := 5 + 2*size_of(cstring)
		for arg in resume[:r] {bytes += len(arg)+1+size_of(cstring)}
		testing.expect(t,layout.entries == r+1 && layout.bytes == bytes)
	}
}
