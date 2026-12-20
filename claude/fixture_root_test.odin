package claude

import "core:os"
import "core:testing"

@(private)
fixture_root :: proc(t: ^testing.T) -> (string, bool) {
 root := os.get_env_alloc("RAVEN_RUN_DIR", context.temp_allocator)
 if root == "" {
  _ = os.make_directory(".raven")
  root = ".raven"
 }
 resolved, err := os.get_absolute_path(root, context.temp_allocator)
 if err != nil {
  testing.expectf(t, false, "cannot resolve fixture root: %v", err)
  return "", false
 }
 return resolved, true
}
