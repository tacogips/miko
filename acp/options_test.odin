package acp

import "core:testing"
import "../agent"

@(test)
cleanup_error_preserves_failed_turn :: proc(t: ^testing.T) {
 h: Handle
 primary := agent.Agent_Error{kind = .Transport, code = TIMEOUT_CODE, unknown_outcome = true}
 record_cleanup_error(&h, &primary, {kind = .CloseTimeout})
 testing.expect_value(t, primary.kind, agent.Error_Kind.Transport)
 testing.expect(t, primary.code == TIMEOUT_CODE && primary.unknown_outcome)
 testing.expect_value(t, h.cleanup_error.kind, agent.Error_Kind.CloseTimeout)
 success: agent.Agent_Error
 h2: Handle
 record_cleanup_error(&h2, &success, {kind = .Transport})
 testing.expect_value(t, success.kind, agent.Error_Kind.Transport)
 testing.expect_value(t, h2.cleanup_error.kind, agent.Error_Kind.None)
}

@(test)
state_and_profile_test :: proc(t: ^testing.T) {
 s: State
 testing.expect(t, start_prompt(&s))
 testing.expect(t, !start_prompt(&s))
 record_write(&s, 0)
 testing.expect(t, !unknown_outcome(s))
 record_write(&s, 1)
 testing.expect(t, unknown_outcome(s))
 s.terminal = true
 testing.expect(t, !unknown_outcome(s))
 testing.expect(t, supported_profile(.OpenCodeAcp))
 testing.expect(t, !supported_profile(.Codex))
 o: Options
 c := agent.Session_Config{accept_unproven_limits = true, vendor = .MuseAcp, executable = "/bin/muse", working_dir = "/work", model = "model"}
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.UnsupportedCapability)
 o.model_grant = "model"
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.None)
}

@(test)
shutdown_budgets_are_bounded :: proc(t: ^testing.T) {
 c := agent.Session_Config{accept_unproven_limits = true, vendor = .CursorAcp, executable = "/fixture", working_dir = "/work"}
 o := Options{grace_ms = 60_000, reap_ms = 60_000}
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.None)
 o.grace_ms = 60_001
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.InvalidParams)
 o.grace_ms = 0
 o.reap_ms = 60_001
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.InvalidParams)
}

@(test)
exposure_boolean_cases :: proc(t: ^testing.T) {
 values := [2]bool{false, true}
 for exposed in values {
  for positive in values {
   for terminal in values {
    s := State{exposed = exposed, terminal = terminal}
    count := 0
    if positive { count = 1 }
    record_write(&s, count)
    testing.expect(t, s.exposed == (exposed || positive))
    testing.expect(t, unknown_outcome(s) == ((exposed || positive) && !terminal))
    m := agent.machine_init(agent.Retry_Policy{2, 1, 1})
    agent.machine_start_open(&m)
    agent.machine_open_done(&m, true)
    agent.machine_start_prompt(&m)
    decision := agent.machine_prompt_done(&m, agent.Prompt_Report{
     kind = .Transport, retryable = true, unknown_outcome = unknown_outcome(s),
    })
    expected := agent.Decision.Retry
    if (exposed || positive) && !terminal { expected = .Failed }
    testing.expect_value(t, decision, expected)
   }
  }
 }
}

@(test)
profile_model_defaults :: proc(t: ^testing.T) {
 testing.expect(t, default_model(.OpenCodeAcp, "opencode"))
 testing.expect(t, default_model(.MuseAcp, "muse"))
 testing.expect(t, !default_model(.OpenCodeAcp, "muse"))
 testing.expect(t, !default_model(.MuseAcp, "opencode"))
 testing.expect(t, !default_model(.CursorAcp, "muse"))
 o: Options
 c := agent.Session_Config{accept_unproven_limits = true, vendor = .OpenCodeAcp, executable = "/bin/opencode", working_dir = "/work", model = "muse"}
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.UnsupportedCapability)
 o.model_grant = "muse"
 testing.expect_value(t, validate(&o, c, {}).kind, agent.Error_Kind.None)
}

@(test)
acceptance_requires_terminal :: proc(t: ^testing.T) {
 s: State
 testing.expect(t, start_prompt(&s))
 testing.expect(t, !accept_prompt(&s))
 record_write(&s, 1)
 testing.expect(t, !finish_prompt(&s, true))
 testing.expect(t, accept_prompt(&s))
 testing.expect(t, !accept_prompt(&s))
 testing.expect(t, unknown_outcome(s))
 testing.expect(t, finish_prompt(&s, true))
 testing.expect(t, !finish_prompt(&s, true))
 testing.expect(t, !unknown_outcome(s))
 testing.expect(t, close_state(&s))
 testing.expect(t, !close_state(&s))
 b: State
 testing.expect(t, start_prompt(&b))
 record_write(&b, 1)
 testing.expect(t, accept_prompt(&b))
 testing.expect(t, abort_prompt(&b))
 testing.expect(t, unknown_outcome(b))
 testing.expect(t, !finish_prompt(&b, true))
}
