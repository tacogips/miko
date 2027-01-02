package agent

import "core:testing"

@(test)
strict_activity_rule :: proc(t: ^testing.T) {
	for access in Access_Level {
		for activity in Activity {
			for has_id in ([?]bool{false, true}) {
				rule := activity_rule(access, activity, has_id)
				testing.expect(t, (rule == .Stop) == (access == .Locked && activity != .Harmless))
				testing.expect(t, (rule == .Count) == (access != .Locked && (activity == .Tool || (activity == .Unknown && has_id))))
			}
		}
	}
}

@(test)
strict_limit_rule :: proc(t: ^testing.T) {
	for refused in u8(0)..<32 {
		for unproven in u8(0)..<32 {
			for accepted in ([?]bool{false, true}) {
				e := limits_error(transmute(Limits)refused, transmute(Limits)unproven, accepted)
				testing.expect(t, (e.kind == .None) == (refused == 0 && (unproven == 0 || accepted)))
				testing.expect(t, (e.code == LIMITS_REFUSED) == (refused != 0))
				testing.expect(t, (e.code == LIMITS_UNPROVEN) == (refused == 0 && unproven != 0 && !accepted))
			}
		}
	}
}
