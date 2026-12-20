-- Arithmetic obligations for the Claude Code driver (wire/bounds.odin, process/clock.odin, claude/bounds.odin).
--
-- Scope: natural-number arithmetic for the bounded stdout reader, the checked
-- three-term token sum and saturating time. Nothing here speaks for Odin
-- compilation, parser behaviour, the allocator, process delivery or scheduling.
-- No `sorry`, no admits, no added axioms. The 64-bit bound is the literal
-- 18446744073709551616 (2^64) throughout so `omega` sees plain numerals.

namespace Claude

/-- `accept_count` exactly as in `wire/bounds.odin`: the guard is
`used ≤ cap ∧ n ≤ cap - used`, so a counter already over its cap rejects even
a zero-size step. -/
def acceptCount (used n cap : Nat) : Option Nat :=
  if used ≤ cap ∧ n ≤ cap - used then some (used + n) else none

theorem accept_some (used n cap : Nat) (h : used ≤ cap ∧ n ≤ cap - used) :
    acceptCount used n cap = some (used + n) := by
  unfold acceptCount
  exact ite_eq_left h

theorem accept_none (used n cap : Nat) (h : ¬ (used ≤ cap ∧ n ≤ cap - used)) :
    acceptCount used n cap = none := by
  unfold acceptCount
  exact ite_eq_right h

/-- A counter already over its cap rejects every step, including size zero. -/
theorem accept_over_cap (used n cap : Nat) (h : cap < used) :
    acceptCount used n cap = none :=
  accept_none used n cap (fun hc => absurd hc.1 (by omega))

/-- Accepting never exceeds the cap (no precondition on `used`). -/
theorem accept_le {used n cap r : Nat}
    (h : acceptCount used n cap = some r) : r ≤ cap := by
  by_cases hc : used ≤ cap ∧ n ≤ cap - used
  · rw [accept_some used n cap hc] at h
    injection h with h1
    obtain ⟨h2, h3⟩ := hc
    omega
  · rw [accept_none used n cap hc] at h
    cases h

/-- Exactness: the accepted counter is `used + n`, within the cap, and (for a
cap that fits in 64 bits) it cannot wrap. -/
theorem accept_exact {used n cap r : Nat} (hcap : cap < 18446744073709551616)
    (h : acceptCount used n cap = some r) :
    r = used + n ∧ r ≤ cap ∧ r < 18446744073709551616 := by
  by_cases hc : used ≤ cap ∧ n ≤ cap - used
  · rw [accept_some used n cap hc] at h
    injection h with h1
    obtain ⟨h2, h3⟩ := hc
    omega
  · rw [accept_none used n cap hc] at h
    cases h

/-- Acceptance is exactly the guard. -/
theorem accept_iff (used n cap : Nat) :
    (acceptCount used n cap).isSome = true ↔ (used ≤ cap ∧ n ≤ cap - used) := by
  by_cases hc : used ≤ cap ∧ n ≤ cap - used
  · rw [accept_some used n cap hc]
    exact ⟨fun _ => hc, fun _ => rfl⟩
  · rw [accept_none used n cap hc]
    exact ⟨(fun h => by cases h), fun h => absurd h hc⟩

/-- Rejection returns no new counter, so the caller's counter and buffer are
untouched. -/
theorem reject_preserves (used n cap : Nat) (h : ¬ (used ≤ cap ∧ n ≤ cap - used)) :
    acceptCount used n cap = none := accept_none used n cap h

/-- The two-counter stdout step. `lf = true` adds the delimiter to the turn
counter only and resets the frame counter. -/
structure Counters where
  frame : Nat
  turn : Nat

def takeOk (c : Counters) (n fcap tcap : Nat) : Bool → Prop
  | true => n ≤ fcap - c.frame ∧ n + 1 ≤ tcap - c.turn
  | false => n ≤ fcap - c.frame ∧ n ≤ tcap - c.turn

def nextFrame (c : Counters) (n : Nat) : Bool → Nat
  | true => 0
  | false => c.frame + n

def nextTurn (c : Counters) (n : Nat) : Bool → Nat
  | true => c.turn + n + 1
  | false => c.turn + n

/-- An accepted step keeps both counters within their caps. -/
theorem take_bounds (c : Counters) (n fcap tcap : Nat) (lf : Bool)
    (hf : c.frame ≤ fcap) (ht : c.turn ≤ tcap) (h : takeOk c n fcap tcap lf) :
    nextFrame c n lf ≤ fcap ∧ nextTurn c n lf ≤ tcap := by
  cases lf
  · simp only [takeOk, nextFrame, nextTurn] at h ⊢
    omega
  · simp only [takeOk, nextFrame, nextTurn] at h ⊢
    omega

/-- After a delimiter the frame counter is zero and the turn counter grew by
the payload plus one. -/
theorem take_lf_resets (c : Counters) (n : Nat) :
    nextFrame c n true = 0 ∧ nextTurn c n true = c.turn + n + 1 := by
  exact ⟨rfl, rfl⟩

/-- Without a delimiter both counters grow by exactly the payload. -/
theorem take_plain (c : Counters) (n : Nat) :
    nextFrame c n false = c.frame + n ∧ nextTurn c n false = c.turn + n := by
  exact ⟨rfl, rfl⟩

/-- Saturating remaining time: `max 0 (budget - elapsed)`. Natural-number
subtraction already truncates at zero. -/
def remaining (budget elapsed : Nat) : Nat := budget - elapsed

theorem remaining_le (budget elapsed : Nat) : remaining budget elapsed ≤ budget := by
  unfold remaining
  omega

theorem remaining_zero (budget elapsed : Nat) (h : budget ≤ elapsed) :
    remaining budget elapsed = 0 := by
  unfold remaining
  omega

theorem remaining_add (budget elapsed : Nat) (h : elapsed ≤ budget) :
    remaining budget elapsed + elapsed = budget := by
  unfold remaining
  omega

/-- Checked addition below 2^64 and the three-term token sum. -/
def addChecked (a b : Nat) : Option Nat :=
  if a + b < 18446744073709551616 then some (a + b) else none

def add3 (a b c : Nat) : Option Nat :=
  match addChecked a b with
  | none => none
  | some s => addChecked s c

theorem add3_some (a b c : Nat) (h : a + b + c < 18446744073709551616) :
    add3 a b c = some (a + b + c) := by
  have h1 : a + b < 18446744073709551616 := by omega
  unfold add3 addChecked
  simp [h1, h]

theorem add3_none (a b c : Nat) (h : ¬ a + b + c < 18446744073709551616) :
    add3 a b c = none := by
  by_cases h1 : a + b < 18446744073709551616
  · unfold add3 addChecked
    simp [h1, h]
  · unfold add3 addChecked
    simp [h1]

-- Child ownership of the lifecycle (claude/life.odin `spawns`, `reaps`,
-- `releases`, `unconsumed`, `success`). A leader ends in exactly one of: a reap
-- (waitpid returned the status) or a release (waitpid failed or ownership was
-- lost, so no status was consumed). A release is never a success and is never
-- followed by a reap, so a lost or failed wait cannot be reported as clean.

structure Own where
  spawns : Nat
  reaps : Nat
  releases : Nat
  unconsumed : Bool
  success : Bool

def ownLive (o : Own) : Nat := o.spawns - o.reaps - o.releases

inductive OStep : Own → Own → Prop where
  | spawn (o : Own) : o.spawns = o.reaps + o.releases → o.success = false →
      OStep o { o with spawns := o.spawns + 1 }
  | reap (o : Own) : o.spawns = o.reaps + o.releases + 1 → o.success = false →
      OStep o { o with reaps := o.reaps + 1 }
  | release (o : Own) : o.spawns = o.reaps + o.releases + 1 → o.success = false →
      OStep o { o with releases := o.releases + 1, unconsumed := true }
  | finish (o : Own) : o.success = false →
      OStep o { o with success := !o.unconsumed }

inductive OReach : Own → Prop where
  | init : OReach { spawns := 0, reaps := 0, releases := 0, unconsumed := false, success := false }
  | step {o p : Own} : OReach o → OStep o p → OReach p

def OInv (o : Own) : Prop :=
  o.reaps + o.releases ≤ o.spawns ∧ o.spawns ≤ o.reaps + o.releases + 1 ∧
  (o.unconsumed = true → 1 ≤ o.releases) ∧ (o.success = true → o.unconsumed = false)

theorem o_inv_step {o p : Own} (h : OInv o) (st : OStep o p) : OInv p := by
  obtain ⟨a, b, c, d⟩ := h
  cases st <;> simp_all [OInv] <;> omega

theorem o_inv_reach {o : Own} (h : OReach o) : OInv o := by
  induction h with
  | init => simp [OInv]
  | step _ st ih => exact o_inv_step ih st

/-- At most one live child, and a release or reap never exceeds the spawns. -/
theorem own_live_le_one {o : Own} (h : OReach o) : ownLive o ≤ 1 := by
  obtain ⟨a, b, _, _⟩ := o_inv_reach h
  unfold ownLive
  omega

/-- A leader released without a status is never reported as a success. -/
theorem release_never_success {o : Own} (h : OReach o) (hu : o.unconsumed = true) :
    o.success = false := by
  obtain ⟨_, _, _, d⟩ := o_inv_reach h
  cases hs : o.success
  · rfl
  · have := d hs
    simp_all

/-- A reap or a release needs exactly one live leader, so after a release no
reap can follow for the same child. -/
theorem reap_or_release_needs_live {o p : Own} (st : OStep o p)
    (hw : p.reaps ≠ o.reaps ∨ p.releases ≠ o.releases) : ownLive o = 1 := by
  unfold ownLive
  cases st <;> simp_all <;> omega

-- Authorized effort and argument-vector layout (claude/options.odin,
-- claude/request.odin `argv_layout`). Scope: natural-number layout arithmetic and
-- the effort whitelist only; the byte-exact argv is asserted by the Odin tests.

inductive Effort where
  | unset | none | low | medium | high | xhigh | max

/-- Only Unset and Medium are authorized. -/
def authorizedEffort : Effort → Bool
  | .unset => true
  | .medium => true
  | _ => false

theorem authorized_effort_iff (e : Effort) :
    authorizedEffort e = true ↔ (e = .unset ∨ e = .medium) := by
  cases e <;> simp [authorizedEffort]

/-- Layout: entries and bytes of argv for a fixed prefix, an optional model pair
and an optional effort pair. `ptr` is the pointer width; the effort pair adds
`--effort` (8) and `medium` (6) with their NULs plus two pointers. -/
def pairEntries : Bool → Nat
  | true => 2
  | false => 0
def effortBytes (ptr : Nat) : Bool → Nat
  | true => 8 + 1 + 6 + 1 + 2 * ptr
  | false => 0
def layoutEntries (base : Nat) (model medium : Bool) : Nat :=
  base + pairEntries model + pairEntries medium
def layoutBytes (base modelBytes ptr : Nat) (medium : Bool) : Nat :=
  base + modelBytes + effortBytes ptr medium

theorem medium_adds_two_entries (base : Nat) (model : Bool) :
    layoutEntries base model true = layoutEntries base model false + 2 := by
  have h1 : layoutEntries base model true = base + pairEntries model + 2 := rfl
  have h2 : layoutEntries base model false = base + pairEntries model + 0 := rfl
  omega

theorem medium_adds_sixteen_string_bytes_and_two_pointers (base m ptr : Nat) :
    layoutBytes base m ptr true = layoutBytes base m ptr false + 16 + 2 * ptr := by
  have h1 : layoutBytes base m ptr true = base + m + (8 + 1 + 6 + 1 + 2 * ptr) := rfl
  have h2 : layoutBytes base m ptr false = base + m + 0 := rfl
  omega

/-- Unset is byte-identical to the legacy layout (no effort contribution). -/
theorem unset_layout_unchanged (base m ptr : Nat) :
    layoutBytes base m ptr false = base + m := rfl

/-- A fixed model's layout is monotone in the model length, so the exact
configured model length used at open bounds every launch with that model. -/
theorem layout_monotone_in_model (base m n ptr : Nat) (medium : Bool) (h : m ≤ n) :
    layoutBytes base m ptr medium ≤ layoutBytes base n ptr medium := by
  unfold layoutBytes
  omega

-- Boundary vectors mirrored by wire/bounds_test.odin and claude/bounds_test.odin.
example : authorizedEffort .medium = true := by decide
example : authorizedEffort .none = false := by decide
example : authorizedEffort .max = false := by decide
example : layoutEntries 14 true true = 18 := by decide
example : layoutBytes 100 10 8 true = 142 := by decide
example : acceptCount 0 0 0 = some 0 := by decide
example : acceptCount 3 2 5 = some 5 := by decide
example : acceptCount 3 3 5 = none := by decide
example : acceptCount 0 18446744073709551615 18446744073709551615 = some 18446744073709551615 := by decide
example : acceptCount 1 18446744073709551615 18446744073709551615 = none := by decide
example : acceptCount 6 0 5 = none := by decide -- over-cap counter rejects a zero step
example : remaining 10 3 = 7 := by decide
example : remaining 10 10 = 0 := by decide
example : remaining 10 18446744073709551615 = 0 := by decide
example : add3 1 2 3 = some 6 := by decide
example : add3 18446744073709551615 1 0 = none := by decide
example : add3 18446744073709551614 1 1 = none := by decide
example : add3 18446744073709551613 1 1 = some 18446744073709551615 := by decide

end Claude
