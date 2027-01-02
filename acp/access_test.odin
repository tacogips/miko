package acp

import "core:mem"
import "core:testing"
import "../agent"

@(test)
only_full_access_is_admitted :: proc(t: ^testing.T) {
 o := Options{}
 c := agent.Session_Config{accept_unproven_limits = true, vendor = .CursorAcp, protocol_version = agent.AGENT_PROTOCOL_VERSION, executable = "/x/agent", working_dir = "/w"}
 input := agent.Turn_Input{prompt = "p"}
 testing.expect_value(t, validate(&o, c, input).kind, agent.Error_Kind.None)
 c.access = .DangerFullAccess
 testing.expect_value(t, validate(&o, c, input).kind, agent.Error_Kind.None)
 for level in ([?]agent.Access_Level{.ReadOnly, .WorkspaceWrite}) {
  c.access = level
  testing.expect_value(t, validate(&o, c, input).kind, agent.Error_Kind.UnsupportedCapability)
 }
 c.access = agent.Access_Level(4)
 testing.expect_value(t, validate(&o, c, input).kind, agent.Error_Kind.InvalidParams)
}

@(test)
permission_is_granted_only_for_the_bound_live_call :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 Case :: struct { frame: string, stale, granted: bool, want: string }
 CANCELLED :: `{"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"cancelled"}}}` + "\n"
 cases := [?]Case{
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s","options":[{"optionId":"always","kind":"allow_always"},{"optionId":"once","kind":"allow_once"}]}}`, false, true,
   `{"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"selected","optionId":"once"}}}` + "\n"},
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s","options":[{"optionId":"no","kind":"reject_once"},{"optionId":"always","kind":"allow_always"}]}}`, false, true,
   `{"jsonrpc":"2.0","id":40,"result":{"outcome":{"outcome":"selected","optionId":"always"}}}` + "\n"},
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"other","options":[{"optionId":"once","kind":"allow_once"}]}}`, false, false, CANCELLED},
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s","options":[{"optionId":"once","kind":"allow_once"}]}}`, true, false, CANCELLED},
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s"}}`, false, false, CANCELLED},
  {`{"jsonrpc":"2.0","id":40,"method":"session/request_permission","params":{"sessionId":"s","options":[{"optionId":"","kind":"allow_once"},{"optionId":"always","kind":"allow_always"}]}}`, false, false, CANCELLED},
 }
 for c in cases {
  env, ok := parse_envelope(c.frame, 0, a)
  testing.expect(t, ok)
  reply, granted, good := permission_reply(env, "s", c.stale, a)
  testing.expect(t, good)
  testing.expect_value(t, granted, c.granted)
  testing.expect_value(t, reply, c.want)
 }
}
