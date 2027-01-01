package agent

import "core:testing"

@(test)
conversation_options_validate :: proc(t: ^testing.T) {
	testing.expect(t, valid_conversation({}))
	testing.expect(t, valid_conversation({.Create, ""}))
	testing.expect(t, valid_conversation({.Resume, "A_b-9"}))
	testing.expect(t, !valid_conversation({.Create, "id"}))
	testing.expect(t, !valid_conversation({.Ephemeral, "id"}))
	testing.expect(t, !valid_conversation({Conversation_Mode(3), ""}))
	bad_ids := [?]string{"", "-id", "a b", "a\x00b"}
	for bad in bad_ids {
		testing.expect(t, !valid_conversation({.Resume, bad}))
	}
	boundary: [MAX_CONVERSATION_ID + 1]u8
	for &ch in boundary { ch = 'a' }
	testing.expect(t, valid_conversation_id(string(boundary[:MAX_CONVERSATION_ID])))
	testing.expect(t, !valid_conversation_id(string(boundary[:])))
	custom :: proc(id: string) -> bool { return id == "/id" }
	testing.expect(t, valid_conversation({.Resume, "/id"}, custom))
}
