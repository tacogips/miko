# Codex peer observation

Approved in independent Neon design review. Implemented in [observe.odin](observe.odin).

## Public contract

Bukko’s pinned app adapter owns the opaque handle returned by the
`agent.Driver` from `codex.driver`. Replace its representation cast with
one Codex operation and a copied value. Keep existing imports and leave
`agent` provider neutral.

```odin
Peer_Observation :: struct {
    has_denials:     bool,
    thread_id_bytes: int,
}

observe_peer :: proc(handle: rawptr) -> (observation: Peer_Observation, available: bool)
```

* Nil returns a zero value and `false` without dereference. Unavailable
  cannot establish a clean session.
* For a live handle return `true` for availability and exactly
  `h.core.denials > 0` and `len(h.thread_id)` in the value. Only Codex
  interprets the pointer. Count decoded UTF-8 bytes without a terminator,
  truncation or normalization. Preserve the caller’s exact validation,
  including its 4096-byte limit. Add no provider limit.
* In [the core](machine.odin), an accepted `.Request` increments denials
  before conditional event emission. Include startup, unknown and
  out-of-scope requests counted there, even without an event. The flag
  records decisions so far. It guarantees neither response delivery nor
  absence of future denials. Neither events nor `agent.Turn_Result`
  reconstruct this history.

## Borrow and invariant

The serialized owner may read immediately after successful open, at any
point before prompt (including a path straight to close), inside each
synchronous prompt event callback while prompt is busy, and after prompt
returns on success, error or cancellation until close begins. Keep scratch
alive through close. Close exactly once even on rejection. Only the copied
value may outlive the borrow.

No other non-nil input is supported. Never probe during open, after failed
open, concurrently, during or after close, or with foreign or stale
pointers. Provenance belongs to the owner. No registry or validity probe.

For every permitted read, the entire session and pending effects are
identical before and after. Read only the counter and string length.
No allocation, retention, I/O, callbacks, pumping or transition. Expose
no references, ID contents, prompt, paths, model, executable or request.
Preserve the [reviewed invariants](design.md), ABI, defaults, existing
APIs, policy, validation, denial responses, prompt and event ordering,
process ownership and cleanup. Observation grants no acceptance path.

## Offline acceptance

1. In Codex tests check nil, fresh state, repeated and silent denials,
   and exact decoded lengths for ASCII, escaped multibyte text and IDs
   of 4095, 4096 and 4097 bytes within frame limits. Compare repeated
   reads against the two source facts. Check unchanged core, busy flag,
   identities, queues, output bytes and child ownership. Changing a copy
   must leave subsequent reads unchanged.
2. Run a separate importing package under `codex/tests` against the local
   fixture through public `driver`, `open`, `prompt`, `observe_peer` and
   `close` only for session access. No casts or internal fields. Have the
   fixture require the exact startup denial response before replying to
   thread/start. Expect true at open with no prompt event. Cover immediate
   close and persistence through prompt. In a clean run check false before
   prompt and in an initial callback, true in the matching denial callback
   and thereafter. Check byte counts at every stage including multibyte
   input. Cover success, failure and sink cancellation before close.
   Compare observed and unobserved runs for identical wire traffic,
   events, results and cleanup. Use only synthetic data and isolated
   directories. No shell peer, network, credentials or real provider.
3. Include the consumer in both `test:codex` modes (`-o:none` and
   `-o:speed`) with minimal gate wiring. Retain native memory checks,
   protocol and invariant tests, package isolation, Lean proofs and
   axiom audit, Quint safety checks, production replay and mutation
   controls. The projection adds no modeled transition. Native tests
   check its representation and lifetime contract.

The verification step owns these foreground gates. Record each final
exit status and complete log path. Require complete logs and zero exits.

```sh
git diff --check HEAD
mise exec -- odin check codex -thread-count:1 -no-entry-point -vet
mise run --jobs 1 test
```
