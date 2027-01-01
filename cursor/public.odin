package cursor

// The published surface of the standalone Cursor CLI driver: Options and
// driver. Every other file in this package is private to it except the pure
// settlement core in machine.odin, which stays visible so that replay/ can
// drive the production transitions from a separate package.

import "../agent"

// Cursor has no effort switch: an effort is part of the model name. The caller
// states how the selected model spells it; no model name is recognized.
Effort_Form :: enum u8 {
	Suffix, // "-high"; Medium keeps a name without an effort suffix
	Long_Suffix, // the same, but XHigh is "-extra-high" and Medium is always written
	Exact, // the model is never changed and an effort is ignored
}

// Options are host-owned, immutable and borrowed until the driver is closed.
// All fields are required. The host provisions the directories privately and
// keeps credentials and project settings out of them.
Options :: struct {
	executable:  string, // authorized absolute launcher, regular and executable
	working_dir: string, // authorized private working directory
	home:        string, // private HOME, distinct from the other two
	tmp_dir:     string, // private TMPDIR, distinct from the other two
	timeout_ms:  u64, // positive turn budget in ms, started at open
	effort_form: Effort_Form, // how an effort is written into the model
	// A nil value selects the legacy behavior. The CLI stores chats in HOME.
	conversation: Maybe(agent.Conversation_Options),
}

// driver binds a synchronous agent.Driver to options. options must outlive
// the session and stay unchanged until close returns.
driver :: proc(options: ^Options) -> agent.Driver {
	return {ctx = rawptr(options), open = open_session, prompt = prompt_turn, close = close_session, images = image_support}
}

@(private)
image_support :: proc(_: rawptr, _: agent.Session_Config) -> agent.Image_Support {
 return {answer = .No, reason = IMAGE_REFUSAL}
}
