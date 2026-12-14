package claude

// Token-sum arithmetic that only Claude's usage accounting needs. It is mirrored
// by add3 in proofs/Claude.lean and the vectors in bounds_test.odin. Neither
// procedure can wrap. Byte accounting and line segmentation live in wire, and
// the saturating clock arithmetic in process.

// add_checked adds two counts and fails instead of wrapping.
add_checked :: proc(a, b: u64) -> (sum: u64, ok: bool) {
	if b > max(u64) - a {
		return 0, false
	}
	return a + b, true
}

// add3_checked is the three-term token sum (fresh + cache creation + cache read).
add3_checked :: proc(a, b, c: u64) -> (sum: u64, ok: bool) {
	s1, ok1 := add_checked(a, b)
	if !ok1 {
		return 0, false
	}
	return add_checked(s1, c)
}
