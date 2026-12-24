package agent

import "core:testing"

@(test)
every_byte_in_first_and_later_position :: proc(t: ^testing.T) {
	first, later := 0, 0
	for b in 0 ..< 256 {
		one := [1]u8{u8(b)}
		two := [2]u8{'a', u8(b)}
		visible := b >= 0x21 && b <= 0x7e
		testing.expectf(t, valid_model(string(one[:])) == (visible && b != '-'), "first byte %d", b)
		testing.expectf(t, valid_model(string(two[:])) == visible, "later byte %d", b)
		first += 1 if valid_model(string(one[:])) else 0
		later += 1 if valid_model(string(two[:])) else 0
	}
	testing.expect_value(t, first, 93)
	testing.expect_value(t, later, 94)
}

@(test)
length_bounds :: proc(t: ^testing.T) {
	long: [257]u8
	for &b in long {
		b = 'a'
	}
	testing.expect(t, !valid_model(""))
	testing.expect(t, valid_model(string(long[:1])))
	testing.expect(t, valid_model(string(long[:256])))
	testing.expect(t, !valid_model(string(long[:257])))
}

@(test)
real_identifiers_are_accepted :: proc(t: ^testing.T) {
	for model in ([?]string{
		"arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0",
		"arn:aws-us-gov:bedrock:us-gov-west-1:123456789012:inference-profile/us-gov.anthropic.claude-sonnet-4-5-20250929-v1:0[1m]",
		"arn:aws-us-gov:sagemaker:us-gov-west-1:123456789012:endpoint/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		"projects/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/locations/northamerica-northeast1/publishers/anthropic/models/claude-sonnet-4-5@20250929[1m]",
		"x[1m]",
		"name@20250929",
		"vendor/name:free",
	}) {
		testing.expectf(t, valid_model(model), "rejected %s", model)
	}
}
