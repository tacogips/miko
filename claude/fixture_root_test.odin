package claude

import "core:os"
import "core:testing"

@(private)
fixture_root :: proc(t: ^testing.T) -> (string, bool) {
 root := os.get_env_alloc("RAVEN_RUN_DIR", context.temp_allocator)
 if root == "" {
  testing.expect(t, false, "RAVEN_RUN_DIR is not set: run this suite through raven builds run")
  return "", false
 }
 resolved, err := os.get_absolute_path(root, context.temp_allocator)
 if err != nil {
  testing.expectf(t, false, "cannot resolve fixture root: %v", err)
  return "", false
 }
 return resolved, true
}
