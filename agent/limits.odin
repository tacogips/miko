package agent

// Public codes for UnsupportedCapability errors about negotiated limits.
LIMITS_REFUSED  :: i64(7001)
MODEL_REFUSED   :: i64(7002)
LIMITS_UNPROVEN :: i64(7003)

Limit :: enum u8 {Tools, Sandbox, Network, Approval, Folder}
Limits :: distinct bit_set[Limit; u8]

Activity :: enum u8 {Harmless, Tool, Unknown}
Activity_Rule :: enum u8 {Ignore, Count, Stop}

activity_rule :: proc(access: Access_Level, what: Activity, has_id: bool) -> Activity_Rule {
	if what == .Harmless do return .Ignore
	if access == .Locked do return .Stop
	if what == .Unknown && !has_id do return .Ignore
	return .Count
}

limits_error :: proc(refused, unproven: Limits, accepted: bool) -> Agent_Error {
	if refused != {} do return {kind = .UnsupportedCapability, code = LIMITS_REFUSED, message = "the provider did not apply the requested limits"}
	if unproven != {} && !accepted do return {kind = .UnsupportedCapability, code = LIMITS_UNPROVEN, message = "the provider does not confirm the requested limits"}
	return {}
}

model_error :: proc() -> Agent_Error {
	return {kind = .UnsupportedCapability, code = MODEL_REFUSED, message = "the provider did not apply the requested model"}
}
