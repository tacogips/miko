package acp

import "core:mem"
import "core:testing"
import "../agent"
import "../wire"

@(private = "file")
ARGS_MODEL := [?]string{"--model", "grant"}

@(private = "file")
ARGS_AGENT := [?]string{"--agent", "x"}

@(private = "file")
ENV_AB := [?]agent.Env_Entry{{"A", "b"}}

@(private = "file")
parse :: proc(t: ^testing.T, text: string, a: mem.Allocator) -> wire.Json {
 v, fail := wire.json_parse(text, a)
 testing.expect_value(t, fail, wire.Json_Fail.None)
 return v
}

@(test)
selection_evidence_requires_an_exact_unambiguous_listing :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 cases := [?]struct { name, body: string, want: Selection }{
  {"listed", `{"sessionId":"s","models":{"availableModels":[{"modelId":"x"},{"modelId":"grant"}]}}`, .Authorized},
  {"listed with current", `{"models":{"currentModelId":"x","availableModels":[{"modelId":"grant"}]}}`, .Authorized},
  {"no models", `{"sessionId":"s"}`, .Unsupported},
  {"null result", `null`, .Unsupported},
  {"empty models", `{"models":{}}`, .Unsupported},
  {"current only", `{"models":{"currentModelId":"grant"}}`, .Unsupported},
  {"not listed", `{"models":{"availableModels":[{"modelId":"other"}]}}`, .Unsupported},
  {"empty list", `{"models":{"availableModels":[]}}`, .Unsupported},
  {"case differs", `{"models":{"availableModels":[{"modelId":"Grant"}]}}`, .Unsupported},
  {"suffix differs", `{"models":{"availableModels":[{"modelId":"grant "}]}}`, .Unsupported},
  {"models not object", `{"models":[]}`, .Malformed},
  {"models null", `{"models":null}`, .Malformed},
  {"list not array", `{"models":{"availableModels":{"modelId":"grant"}}}`, .Malformed},
  {"entry not object", `{"models":{"availableModels":["grant"]}}`, .Malformed},
  {"entry without id", `{"models":{"availableModels":[{"name":"grant"}]}}`, .Malformed},
  {"entry id not string", `{"models":{"availableModels":[{"modelId":1}]}}`, .Malformed},
  {"entry id empty", `{"models":{"availableModels":[{"modelId":""}]}}`, .Malformed},
  {"duplicate", `{"models":{"availableModels":[{"modelId":"grant"},{"modelId":"grant"}]}}`, .Malformed},
 }
 for tc in cases {
  testing.expectf(t, selection_evidence(parse(t, tc.body, a), "grant") == tc.want, "%s", tc.name)
 }
 testing.expect_value(t, selection_error(.Authorized).kind, agent.Error_Kind.None)
 testing.expect_value(t, selection_error(.Unsupported).kind, agent.Error_Kind.UnsupportedCapability)
 testing.expect_value(t, selection_error(.Malformed).kind, agent.Error_Kind.Protocol)
}

@(test)
selection_acknowledgement_rejects_contradictory_echoes :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 a := mem.dynamic_arena_allocator(&arena)
 cases := [?]struct { body: string, ok: bool }{
  {`{}`, true},
  {`null`, true},
  {`{"sessionId":"s","modelId":"grant"}`, true},
  {`{"sessionId":"s"}`, true},
  {`{"sessionId":"other"}`, false},
  {`{"modelId":"other"}`, false},
  {`{"sessionId":"s","modelId":"other"}`, false},
  {`{"sessionId":1}`, false},
  {`{"modelId":null}`, false},
  {`[]`, false},
  {`"ok"`, false},
 }
 for tc in cases {
  testing.expectf(t, selection_ack(parse(t, tc.body, a), "s", "grant") == tc.ok, "%s", tc.body)
 }
}

@(test)
antigravity_grant_and_capability_validation :: proc(t: ^testing.T) {
 testing.expect(t, supported_profile(.Antigravity))
 testing.expect(t, !default_model(.Antigravity, ""))
 testing.expect(t, !default_model(.Antigravity, "opencode"))
 base := agent.Session_Config{accept_unproven_limits = true, vendor = .Antigravity, executable = "/bin/agy", working_dir = "/work", model = "grant"}
 o := Options{model_grant = "grant"}
 testing.expect_value(t, validate(&o, base, {}).kind, agent.Error_Kind.None)
 testing.expect_value(t, validate(&o, base, {model_override = "grant"}).kind, agent.Error_Kind.None)
 testing.expect_value(t, validate(&o, base, {model_override = "other"}).kind, agent.Error_Kind.InvalidParams)

 // No default route: blank, sentinel, differing, normalized or ungranted models.
 for model in ([?]string{"", " ", "opencode", "muse", "Grant", "grant ", "other"}) {
  c := base
  c.model = model
  testing.expectf(t, validate(&o, c, {}).kind == .UnsupportedCapability, "model %q", model)
 }
 for grant in ([?]string{"", " ", "\t", "other", "Grant"}) {
  g := Options{model_grant = grant}
  testing.expectf(t, validate(&g, base, {}).kind == .UnsupportedCapability, "grant %q", grant)
  blank := base
  blank.model = grant
  // A model equal to a non-blank grant is authorized; blank grants never authorize.
  if grant == "" || grant == " " || grant == "\t" {
   testing.expectf(t, validate(&g, blank, {}).kind == .UnsupportedCapability, "blank model %q", grant)
  }
 }

 // Reasoning effort is unimplemented: every request is rejected, never faked.
 for effort in ([?]agent.Effort{.None, .Low, .Medium, .High, .XHigh, .Max, agent.Effort(77)}) {
  c := base
  c.effort = effort
  e := validate(&o, c, {})
  testing.expectf(t, e.kind == .UnsupportedCapability && e.message == "ACP does not implement reasoning effort", "effort %v", effort)
  e = validate(&o, base, {effort_override = effort})
  testing.expectf(t, e.kind == .UnsupportedCapability, "override %v", effort)
 }

 // Explicit noninteractive permissions and no extra launch syntax.
 mutations := [?]proc(c: ^agent.Session_Config){
  proc(c: ^agent.Session_Config) { c.permissions = .Ask },
  proc(c: ^agent.Session_Config) { c.tool_policy = .ShellReadonly },
  proc(c: ^agent.Session_Config) { c.web_search = true },
  proc(c: ^agent.Session_Config) { c.arguments = ARGS_MODEL[:] },
  proc(c: ^agent.Session_Config) { c.arguments = ARGS_AGENT[:] },
  proc(c: ^agent.Session_Config) { c.env = ENV_AB[:] },
  proc(c: ^agent.Session_Config) { c.extra_env = ENV_AB[:] },
  proc(c: ^agent.Session_Config) { c.system_prompt = "x" },
  proc(c: ^agent.Session_Config) { c.base_url = "http://x" },
  proc(c: ^agent.Session_Config) { c.api_key_env = "K" },
 }
 for mutate, i in mutations {
  c := base
  mutate(&c)
  testing.expectf(t, validate(&o, c, {}).kind == .UnsupportedCapability, "mutation %d", i)
 }
 // Session reuse needs a valid ID and the explicit flag.
 c := base
 c.vendor_session_id = "s"
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.InvalidParams)
 c.session_reuse = true
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.None)
 // Other profiles never see the Antigravity rules.
 cursor := agent.Session_Config{accept_unproven_limits = true, vendor = .CursorAcp, executable = "/bin/c", working_dir = "/work"}
 none: Options
 testing.expect_value(t, validate(&none, cursor, {}).kind, agent.Error_Kind.None)
}

@(test)
selection_state_gates_prompt_exposure :: proc(t: ^testing.T) {
 // Profiles without a requirement are unaffected.
 plain: State
 testing.expect(t, may_write_prompt(plain))
 // Acknowledged selection permits the write.
 granted: State
 testing.expect(t, require_selection(&granted))
 testing.expect(t, !require_selection(&granted))
 testing.expect(t, !may_write_prompt(granted))
 testing.expect(t, start_prompt(&granted))
 testing.expect(t, record_selection(&granted, true))
 testing.expect(t, !record_selection(&granted, true))
 testing.expect(t, !record_selection(&granted, false))
 testing.expect(t, may_write_prompt(granted))
 // A refusal latches and forbids any write.
 refused: State
 testing.expect(t, require_selection(&refused))
 testing.expect(t, record_selection(&refused, false))
 testing.expect(t, !may_write_prompt(refused))
 testing.expect(t, !record_selection(&refused, true))
 testing.expect(t, !refused.selected && refused.refused && !unknown_outcome(refused))
 // Selection is impossible without a requirement, after exposure, or after close.
 unneeded: State
 testing.expect(t, !record_selection(&unneeded, true))
 late := State{required = true, prompted = true, exposed = true}
 testing.expect(t, !record_selection(&late, true))
 closed := State{closed = true}
 testing.expect(t, !require_selection(&closed))
}
