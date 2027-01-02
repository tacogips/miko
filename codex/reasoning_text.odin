package codex

import "core:mem"
import "core:strings"
import "../wire"

reasoned_has :: proc(h: ^Handle, id: string) -> bool {
	for r in h.reasoned {
		if r == id {
			return true
		}
	}
	return false
}

Join_Status :: enum u8 {
	Ok,
	Malformed, // not an array of strings
	Memory, // allocation failed: never a malformed-input verdict
}

// join_strings joins the string elements of an array with LF.
join_strings :: proc(arr: wire.Json, a: mem.Allocator) -> (s: string, status: Join_Status) {
	if arr.kind != .Array {
		return "", .Malformed
	}
	for it in arr.items {
		if it.kind != .String {
			return "", .Malformed
		}
	}
	parts, perr := make([]string, len(arr.items), a)
	if perr != nil {
		return "", .Memory
	}
	for it, i in arr.items {
		parts[i] = it.text
	}
	joined, err := strings.join(parts, "\n", a)
	if err != nil {
		return "", .Memory
	}
	return joined, .Ok
}

