package agent

// The one rule for a model string. Drivers pass an accepted model byte for byte;
// only the caller chooses it and no name has a meaning here.
MODEL_LIMIT :: 256

// valid_model: 1..MODEL_LIMIT bytes of visible ASCII (0x21 to 0x7e), no leading
// '-'. An empty model means "no model" and is the caller's case, not a valid one.
valid_model :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MODEL_LIMIT || s[0] == '-' {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x21 || s[i] > 0x7e {
			return false
		}
	}
	return true
}
