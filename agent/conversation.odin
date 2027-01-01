package agent

Conversation_Mode :: enum u8 {Ephemeral, Create, Resume}

Conversation_Options :: struct {
	mode: Conversation_Mode,
	resume_id: string,
}

MAX_CONVERSATION_ID :: 256

valid_conversation_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_CONVERSATION_ID {return false}
	for c,i in transmute([]u8)id {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '_' && c != '-') {return false}
	}
	return true
}

valid_conversation :: proc(options: Conversation_Options, id_ok: proc(id: string) -> bool = valid_conversation_id) -> bool {
	switch options.mode {
	case .Ephemeral, .Create: return options.resume_id == ""
	case .Resume: return id_ok(options.resume_id)
	}
	return false
}
