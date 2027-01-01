package connect

import "core:testing"

import "../agent"

@(test)
test_catalog_and_default_folders :: proc(t: ^testing.T) {
	for v in agent.vendor_all() {
		s := support(v)
		testing.expect(t, (s.find == .Yes) == agent.vendor_info(v).is_cli)
		testing.expect(t, s.find == s.prepare)
	}
	a := context.allocator
	mac, mac_ok := default_folders(.MacOS, "/example", a)
	linux, linux_ok := default_folders(.Linux, "/example", a)
	defer free_folders(mac, a)
	defer free_folders(linux, a)
	if !testing.expect(t, mac_ok && linux_ok) do return
	testing.expect_value(t, len(mac), 4)
	testing.expect_value(t, len(linux), 5)
	for want, i in ([?]string{"/example/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/example/.local/share/mise/shims"}) {
		testing.expect_value(t, mac[i], want)
	}
	for want, i in ([?]string{"/example/.local/bin", "/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin", "/usr/bin", "/example/.local/share/mise/shims"}) {
		testing.expect_value(t, linux[i], want)
	}
}
