package process

import "core:strings"
import "core:testing"

// Independent oracle tests for the pure path predicates: every string of
// length <= 6 over a four-symbol alphabet is compared with a split-based model.

@(private = "file")
oracle_abs_clean :: proc(p: string) -> bool {
	if len(p) < 2 || p[0] != '/' {
		return false
	}
	parts, err := strings.split(p[1:], "/", context.temp_allocator)
	if err != nil {
		return false
	}
	for part in parts {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	return true
}

@(test)
abs_clean_matches_oracle :: proc(t: ^testing.T) {
	alphabet := "/.ab"
	buf: [8]u8
	for length in 0 ..= 6 {
		count := 1
		for _ in 0 ..< length {
			count *= 4
		}
		for code in 0 ..< count {
			x := code
			for i in 0 ..< length {
				buf[i] = alphabet[x % 4]
				x /= 4
			}
			s := string(buf[:length])
			testing.expectf(t, abs_clean(s) == oracle_abs_clean(s), "abs_clean(%q) disagrees with oracle", s)
		}
	}
	free_all(context.temp_allocator)
}

@(test)
under_is_component_wise :: proc(t: ^testing.T) {
	testing.expect(t, under("/a/b", "/a/b"))
	testing.expect(t, under("/a/b/c", "/a/b"))
	testing.expect(t, !under("/a/bc", "/a/b"))
	testing.expect(t, !under("/a", "/a/b"))
	testing.expect(t, path_confined("/a/b/c", "/a/b"))
	testing.expect(t, !path_confined("/a/b", "/a/b")) // equal is not confined
	testing.expect(t, !path_confined("/a/b/../c", "/a/b"))
	testing.expect(t, !path_confined("/a/b/c", "/a/b/"))
}

@(test)
restricted_arg_edges :: proc(t: ^testing.T) {
	testing.expect(t, restricted_arg("a", 1, ""))
	testing.expect(t, !restricted_arg("ab", 1, ""))
	testing.expect(t, !restricted_arg("", 4, "."))
	testing.expect(t, !restricted_arg(".a", 4, ".")) // punctuation never first
	testing.expect(t, restricted_arg("a.b", 4, "."))
	testing.expect(t, !restricted_arg("a-b", 4, ".")) // not in the allowed set
	testing.expect(t, !restricted_arg("a b", 4, "."))
	testing.expect(t, !restricted_arg("é", 4, "."))
}

@(test)
remaining_ms_saturates :: proc(t: ^testing.T) {
	testing.expect(t, remaining_ms(0, 0) == 0)
	testing.expect(t, remaining_ms(5, 4) == 1)
	testing.expect(t, remaining_ms(5, 5) == 0)
	testing.expect(t, remaining_ms(5, max(u64)) == 0)
	testing.expect(t, remaining_ms(max(u64), 0) == max(u64))
}
