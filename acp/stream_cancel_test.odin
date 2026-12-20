package acp

import "core:testing"
import "core:c"
import "../agent"
import "../process"

cancel_write_count: int
cancel_write_partial: bool
cancel_write_done: bool

cancel_test_write :: proc(child: ^process.Child, data: []u8) -> (int, process.Io_Status, c.int) {
 cancel_write_count += 1
 cancel_write_done = true
 if cancel_write_partial { return 1, .Progress, 0 }
 return len(data), .Progress, 0
}
cancel_test_drain :: proc(s: ^Stream) -> agent.Agent_Error { return {} }
cancel_test_requested :: proc(ctx: rawptr) -> bool { return cancel_write_done }

@(test)
stream_cancel_at_write_boundary :: proc(t: ^testing.T) {
 cases := [?]bool{false, true}
 for partial in cases {
  cancel_write_count = 0
  cancel_write_done = false
  cancel_write_partial = partial
  owner: Launch
  stream := new(Stream)
  defer free(stream)
  stream.owner = &owner
  stream.write_hook = cancel_test_write
  stream.drain_hook = cancel_test_drain
  state: State
  err := stream_write_request(stream, &state, "{}\n", true, process.now_ms() + 1000, {requested = cancel_test_requested})
  testing.expect(t, err.kind == .Cancelled)
  testing.expect(t, cancel_write_count == 1)
  testing.expect(t, stream.prompt_complete == !partial)
  testing.expect(t, stream.write_partial == partial)
  testing.expect(t, unknown_outcome(state))
 }
}
