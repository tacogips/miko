package claude

import "core:testing"

// Token-sum boundary vectors shared with proofs/Claude.lean. The byte counter
// and clock vectors moved with their code to wire/bounds_test.odin and
// process/clock_test.odin.

@(test)
token_sums :: proc(t: ^testing.T) {
	s, ok := add3_checked(1, 2, 3)
	testing.expect(t, ok && s == 6)
	_, ok = add3_checked(max(u64), 1, 0)
	testing.expect(t, !ok)
	_, ok = add3_checked(max(u64) - 1, 1, 1)
	testing.expect(t, !ok)
	s, ok = add3_checked(max(u64) - 2, 1, 1)
	testing.expect(t, ok && s == max(u64))
}
