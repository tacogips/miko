-- Bounded accumulation for the Pi RPC driver (wire.accept_count, used by
-- pi_rpc for the stdout, frame, display and command budgets).
--
-- Scope: the arithmetic only. A step adds n to a counter that must stay within
-- a cap; it succeeds exactly when the sum fits, nothing overflows a 64 bit
-- word, and a rejected step leaves the counter unchanged. The Odin source is
-- compared with these definitions at the vectors below, mirrored by
-- pi_rpc/boundary_test.odin (accept_count_vectors_match_the_proof). Nothing
-- here speaks for parsing, I/O, scheduling or the allocator.
-- No `sorry`, no admits, no added axioms; core Lean only.

namespace PiRpc

/-- `accept used n cap`: the new counter and whether the step was accepted. -/
def accept (used n cap : Nat) : Nat × Bool :=
  if used ≤ cap ∧ n ≤ cap - used then (used + n, true) else (used, false)

/-- The largest unsigned 64 bit value. -/
def max64 : Nat := 18446744073709551615

theorem accept_ok_iff (used n cap : Nat) (h : used ≤ cap) :
    (accept used n cap).2 = true ↔ used + n ≤ cap := by
  unfold accept
  split <;> simp <;> omega

/-- A rejected step leaves the counter unchanged. -/
theorem accept_reject_state (used n cap : Nat) :
    (accept used n cap).2 = false → (accept used n cap).1 = used := by
  unfold accept
  split <;> simp

/-- Whatever the step, a counter within its cap stays within it. -/
theorem accept_bounded (used n cap : Nat) (h : used ≤ cap) :
    (accept used n cap).1 ≤ cap := by
  unfold accept
  split <;> simp <;> omega

/-- With a cap that fits a 64 bit word the counter never wraps. -/
theorem accept_no_overflow (used n cap : Nat) (h : used ≤ cap) (hcap : cap ≤ max64) :
    (accept used n cap).1 ≤ max64 := by
  have := accept_bounded used n cap h
  omega

/-- An accepted step adds exactly n. -/
theorem accept_adds (used n cap : Nat) :
    (accept used n cap).2 = true → (accept used n cap).1 = used + n := by
  unfold accept
  split <;> simp

/-- Accepting a whole sequence of increments never passes the cap. -/
def acceptAll (cap : Nat) : Nat → List Nat → Nat
  | used, [] => used
  | used, n :: ns => acceptAll cap (accept used n cap).1 ns

theorem acceptAll_bounded (cap : Nat) :
    ∀ (used : Nat) (xs : List Nat), used ≤ cap → acceptAll cap used xs ≤ cap
  | used, [], h => by simpa [acceptAll] using h
  | used, n :: ns, h => by
      simp only [acceptAll]
      exact acceptAll_bounded cap _ ns (accept_bounded used n cap h)

-- Boundary vectors: zero, the limit, the limit plus one, the u64 maximum.
example : accept 0 0 100 = (0, true) := by decide
example : accept 0 100 100 = (100, true) := by decide
example : accept 0 101 100 = (0, false) := by decide
example : accept 100 0 100 = (100, true) := by decide
example : accept 100 1 100 = (100, false) := by decide
example : accept 18446744073709551615 1 18446744073709551615 = (18446744073709551615, false) := by decide
example : accept 18446744073709551614 1 18446744073709551615 = (18446744073709551615, true) := by decide
example : accept 5 18446744073709551615 18446744073709551615 = (5, false) := by decide
-- The driver's own budgets.
example : accept 1048575 1 1048576 = (1048576, true) := by decide
example : accept 1048576 1 1048576 = (1048576, false) := by decide
example : accept 4194303 1 4194304 = (4194304, true) := by decide
example : accept 4194304 1 4194304 = (4194304, false) := by decide
example : accept 16777215 1 16777216 = (16777216, true) := by decide
example : accept 16777216 1 16777216 = (16777216, false) := by decide

#print axioms accept_ok_iff
#print axioms accept_reject_state
#print axioms accept_bounded
#print axioms accept_no_overflow
#print axioms accept_adds
#print axioms acceptAll_bounded

end PiRpc
