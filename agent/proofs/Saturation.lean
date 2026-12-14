namespace MikoDelay

def nextDelay (previous cap : Nat) : Nat :=
  if previous ≥ cap - min previous cap then cap else previous * 2

theorem safeSubtraction (previous cap : Nat) :
    min previous cap ≤ cap := by omega

theorem doublingFits (previous cap : Nat) (bound : cap ≤ 18446744073709551615)
    (branch : previous < cap - min previous cap) :
    previous * 2 ≤ 18446744073709551615 := by omega

theorem saturates (previous cap : Nat) :
    nextDelay previous cap = min cap (previous * 2) := by
  unfold nextDelay
  split <;> omega

theorem fixedPoint (previous cap : Nat) (stop : previous = 0 ∨ previous = cap) :
    nextDelay previous cap = previous := by
  rw [saturates]
  omega

end MikoDelay
