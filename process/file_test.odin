#+test
package process

import "core:strings"
import "core:testing"

@(test)
test_real_path_and_file_id :: proc(t: ^testing.T) {
	a := context.allocator
	canonical, ok := real_path("/bin/../bin/sh", a)
	if !testing.expect(t, ok) do return
	defer delete(canonical, a)
	testing.expect(t, abs_clean(canonical))
	allocated, err := strings.clone_to_cstring(canonical, a)
	if !testing.expect(t, err == nil) do return
	defer delete(allocated, a)
	from_name, exists := file_id("/bin/sh")
	from_real, resolved := file_id(allocated)
	testing.expect(t, exists && resolved && from_name == from_real && from_real.ino != 0)
	_, missing := file_id("/dev/null/no-such-file")
	testing.expect(t, !missing)
	_, invalid := real_path("/bin/sh\x00ignored", a)
	testing.expect(t, !invalid)
	testing.expect_value(t, private_dir("/dev/null"), Dir_Fault.Not_Private)
}
