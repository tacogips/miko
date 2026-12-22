# Claude request byte count

Design pending independent Neon review. Require approval before implementation.

## Public contract

In `claude/request.odin` expose only this new operation.

```odin
request_bytes :: proc(prompt, system_prompt: string, frame_cap: u64) -> (size: u64, ok: bool)
```

Noko can call `claude.request_bytes(prompt, "", 8 * 1024 * 1024)` with
the same explicit frame limit it configures for the driver. Borrow both
strings read-only for the call. Allocate nothing, retain nothing and emit
no events or logs. Require no handle, session, executable lookup or I/O.
Measure even empty, blank or malformed UTF-8 input. Success says only
that the record fits. Keep validation, model and effort rules, option
defaults and the `claude.driver` and `agent.run_turn` path unchanged.

Let E count bytes emitted by the existing JSON body writer. Quote,
backslash, BS, FF, LF, CR and TAB cost two each. Other bytes below 32
cost six. Every remaining byte costs one, including each UTF-8 byte.
The prompt block is always present. A nonempty system prompt adds a
preceding block containing escaped `REQ_INSTRUCTIONS` followed by the
escaped system text, then a comma. Count exactly one final LF.

Return `(N, true)` iff `1 ≤ frame_cap ≤ MAX_TURN_LIMIT` and
`N ≤ frame_cap`. Otherwise return `(0, false)`, including for cap zero.
Independent expectations for the current record are
`N = 80 + E(prompt)` without system text and
`N = 121 + E(system_prompt) + E(prompt)` with it.

## Checked construction

1. Reject invalid caps first. Select the layout by system length.
   Derive fixed cost F from the private fragment lengths, separator and
   encoded instruction label. Keep numeric expectations out of product code.
2. Before reading either input, subtract F, then the raw prompt length,
   from the cap, checking each fits first. Reject if raw system length
   exceeds the remainder. Never add unchecked input lengths.
3. Each body satisfies `len ≤ E ≤ 6 * len`. For admitted raw lengths
   p and s, `F + 6 * (p + s) ≤ 6 * MAX_TURN_LIMIT = 402653184 < 2^31`.
   Guard this worst-case bound at compile time against limit changes.
   It protects every intermediate count. Use the exact size for admission.
4. Run the existing body writer in count mode with a private output
   cursor that advances without storing bytes. Remove the parallel escape
   switch in `json_body_len`. Share the record traversal for counting
   and writing. Keep the preflight fixed cost consistent with that traversal.
   Reject an exact count above the cap before allocation.
5. Have `build_request` call `request_bytes` with the resolved cap.
   Preserve its signature and frame error, single exact scratch allocation,
   out-of-memory error, final cursor check, mismatch wipe and internal
   error, and caller wipe. Never copy rejected input or log prompt material.

## Proof and acceptance

Extend `claude/proofs/Claude.lean` in namespace `Claude` using pinned
Lean names. Prove by byte cases and induction that counted body length
equals emitted length and satisfies both bounds. Compose raw fragments,
encoded label, both bodies, separator and LF for each layout. Prove
the guarded calculation succeeds exactly for valid caps and fitting
records, returns their exact length and cannot underflow or overflow
on any evaluated step. Include rejection and equality. Retain all prior
proofs without placeholders, new axioms or warning suppressions. Native
tests check correspondence with Odin. No driver transition changes.
Preserve the full Quint model and replay coverage.

In `claude/request_size_test.odin` use synthetic inputs and independent
expected records and counts. Compare measurement, returned slice length
and actual builder bytes including block order and LF. Report only case
IDs and counts. Cover the following cases.

- Empty inputs, system only, blank text, invalid bytes, quotes, backslashes,
  all controls 0 through 31 in each block (172 encoded bytes per set)
  and long multibyte text. Check allocation-free measurement.
- Caps zero, one, N minus one, N, N plus one, 8 MiB, maximum, maximum
  plus one and maximum u64. Include raw lengths that cannot fit, expansion
  alone crossing the cap and an exact maximum record with one extra byte
  rejected. Check builder frame errors and no allocation on rejection.
- In `tests/process/main.odin` call the public API through the existing
  Claude import without a handle. Check the Noko case, exact fit and
  one byte short. Keep every existing fixture assertion and scenario.

Neon should check readability, hardcoding, Noko usability and agreement
with the existing wire bytes and failures. Limit implementation to those
four source and test files. Keep imports across packages, neutral APIs,
driver state, dependencies and tasks unchanged. Noko migration is separate.

The coordinator owns the pinned checks below, local driver fixture,
Lean, Quint and mutation evidence. After a clean baseline, require a
count missing the LF and a strict cap comparison to fail their intended
tests independently. An unrelated failure is inconclusive. Record final
exit status and complete log path for each run.

```
git diff --check HEAD
mise exec -- odin check claude -thread-count:1 -vet -no-entry-point
mise exec -- odin check tests/process -thread-count:1 -vet
mise run --jobs 1 test
```
