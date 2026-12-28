package wire

import "core:testing"

@(test)
image_echo_every_split :: proc(t: ^testing.T) {
	source :: `{"data":"a\"b\\c","data2":"kept","x":"data","a":["data",{"data":"picture"}],"data":{"foo":"bar"}}` + "\n"
	expected := `{"data":"","data2":"kept","x":"data","a":["data",{"data":""}],"data":{"foo":"bar"}}` + "\n"
	for i in 0..=len(source) {
		for j in i..=len(source) {
			variant: [len(source)]u8
			copy(variant[:], source)
			kept: [len(source)]u8
			n := 0
			state := Elide{key = "data"}
			for chunk in ([3][]u8{variant[:i], variant[i:j], variant[j:]}) {
				n += copy(kept[n:], elide(&state, chunk))
			}
			testing.expect_value(t, string(kept[:n]), expected)
			testing.expect_value(t, state.dropped, u64(len(source) - len(expected)))
		}
	}
}

@(test)
image_echo_lf_resets :: proc(t: ^testing.T) {
	state := Elide{key = "data"}
	src :: "{\"data\":\"secret\n{\"data\":\"hidden\"}\n"
	buf: [len(src)]u8
	copy(buf[:], src)
	testing.expect_value(t, string(elide(&state, buf[:])), "{\"data\":\"\n{\"data\":\"\"}\n")
	testing.expect_value(t, state.dropped, u64(12))
}
