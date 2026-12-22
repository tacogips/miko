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

-- Request sizing (claude/request.odin `out_body`, `out_record`, `request_bytes`).
-- Bytes are naturals and fragments are lists. Native tests check that the Odin
-- writer matches this model.

def hexDigit (n : Nat) : Nat := if n < 10 then 48 + n else 87 + n

def emitByte (b : Nat) : List Nat :=
  if b = 34 then [92, 34]
  else if b = 92 then [92, 92]
  else if b = 10 then [92, 110]
  else if b = 13 then [92, 114]
  else if b = 9 then [92, 116]
  else if b = 8 then [92, 98]
  else if b = 12 then [92, 102]
  else if b < 32 then [92, 117, 48, 48, hexDigit (b / 16), hexDigit (b % 16)]
  else [b]

def bodyEmit : List Nat → List Nat
  | [] => []
  | b :: s => emitByte b ++ bodyEmit s

/-- The count-mode cursor: advance by each emitted fragment, store nothing. -/
def bodyCount (n : Nat) : List Nat → Nat
  | [] => n
  | b :: s => bodyCount (n + (emitByte b).length) s

theorem emit_len_bounds (b : Nat) : 1 ≤ (emitByte b).length ∧ (emitByte b).length ≤ 6 := by
  unfold emitByte
  repeat' split
  all_goals simp

theorem body_count_exact (s : List Nat) (n : Nat) :
    bodyCount n s = n + (bodyEmit s).length := by
  induction s generalizing n with
  | nil => rfl
  | cons b s ih =>
    simp only [bodyCount, bodyEmit, ih, List.length_append]
    omega

theorem body_bounds (s : List Nat) :
    s.length ≤ (bodyEmit s).length ∧ (bodyEmit s).length ≤ 6 * s.length := by
  induction s with
  | nil => exact ⟨Nat.le_refl 0, Nat.le_refl 0⟩
  | cons b s ih =>
    have h := emit_len_bounds b
    simp only [bodyEmit, List.length_append, List.length_cons]
    omega

structure Frags where
  pre : List Nat
  opn : List Nat
  clo : List Nat
  suf : List Nat
  label : List Nat

/-- `none` is the layout without a system block. -/
def sysEmit (f : Frags) : Option (List Nat) → List Nat
  | none => []
  | some s => f.opn ++ bodyEmit f.label ++ bodyEmit s ++ f.clo ++ [44]

def sysCount (f : Frags) (n : Nat) : Option (List Nat) → Nat
  | none => n
  | some s => bodyCount (bodyCount (n + f.opn.length) f.label) s + f.clo.length + 1

/-- `suf` carries the single final LF. -/
def recordEmit (f : Frags) (sys : Option (List Nat)) (prompt : List Nat) : List Nat :=
  f.pre ++ sysEmit f sys ++ f.opn ++ bodyEmit prompt ++ f.clo ++ f.suf

def recordCount (f : Frags) (sys : Option (List Nat)) (prompt : List Nat) : Nat :=
  bodyCount (sysCount f f.pre.length sys + f.opn.length) prompt + f.clo.length + f.suf.length

theorem sys_count_exact (f : Frags) (n : Nat) (sys : Option (List Nat)) :
    sysCount f n sys = n + (sysEmit f sys).length := by
  cases sys with
  | none => rfl
  | some s =>
    simp only [sysCount, sysEmit, body_count_exact, List.length_append, List.length_cons,
      List.length_nil]
    omega

theorem record_count_exact (f : Frags) (sys : Option (List Nat)) (prompt : List Nat) :
    recordCount f sys prompt = (recordEmit f sys prompt).length := by
  unfold recordCount recordEmit
  simp only [body_count_exact, sys_count_exact, List.length_append]

def layoutOf : List Nat → Option (List Nat)
  | [] => none
  | b :: s => some (b :: s)

def blankSys : Option (List Nat) → Option (List Nat)
  | none => none
  | some _ => some []

def fixedCost (f : Frags) (sys : Option (List Nat)) : Nat := recordCount f (blankSys sys) []

def sysBodyLen : Option (List Nat) → Nat
  | none => 0
  | some s => (bodyEmit s).length

theorem record_decomposes (f : Frags) (sys : Option (List Nat)) (prompt : List Nat) :
    recordCount f sys prompt = fixedCost f sys + (bodyEmit prompt).length + sysBodyLen sys := by
  cases sys with
  | none =>
    simp only [fixedCost, blankSys, sysBodyLen, recordCount, sysCount, body_count_exact,
      bodyEmit, List.length_nil]
    omega
  | some s =>
    simp only [fixedCost, blankSys, sysBodyLen, recordCount, sysCount, body_count_exact,
      bodyEmit, List.length_nil]
    omega

theorem sys_len_bounds (sys : List Nat) :
    sys.length ≤ sysBodyLen (layoutOf sys) ∧ sysBodyLen (layoutOf sys) ≤ 6 * sys.length := by
  cases sys with
  | nil => exact ⟨Nat.le_refl 0, Nat.le_refl 0⟩
  | cons b s => exact body_bounds (b :: s)

/-- The guards in evaluation order. Each subtraction follows its own check. -/
def requestBytes (f : Frags) (sys prompt : List Nat) (cap maxCap : Nat) : Option Nat :=
  if 1 ≤ cap ∧ cap ≤ maxCap then
    if fixedCost f (layoutOf sys) ≤ cap then
      if prompt.length ≤ cap - fixedCost f (layoutOf sys) then
        if sys.length ≤ cap - fixedCost f (layoutOf sys) - prompt.length then
          if recordCount f (layoutOf sys) prompt ≤ cap then
            some (recordCount f (layoutOf sys) prompt)
          else none
        else none
      else none
    else none
  else none

/-- Success is exactly a valid cap and a fitting record, with its exact length. -/
theorem request_some_iff (f : Frags) (sys prompt : List Nat) (cap maxCap n : Nat) :
    requestBytes f sys prompt cap maxCap = some n ↔
      (1 ≤ cap ∧ cap ≤ maxCap ∧ recordCount f (layoutOf sys) prompt = n ∧ n ≤ cap) := by
  have hd := record_decomposes f (layoutOf sys) prompt
  have hs := sys_len_bounds sys
  have hp := body_bounds prompt
  by_cases hc : 1 ≤ cap ∧ cap ≤ maxCap
  · by_cases hn : recordCount f (layoutOf sys) prompt ≤ cap
    · have h1 : fixedCost f (layoutOf sys) ≤ cap := by omega
      have h2 : prompt.length ≤ cap - fixedCost f (layoutOf sys) := by omega
      have h3 : sys.length ≤ cap - fixedCost f (layoutOf sys) - prompt.length := by omega
      unfold requestBytes
      rw [ite_eq_left hc, ite_eq_left h1, ite_eq_left h2, ite_eq_left h3, ite_eq_left hn]
      constructor
      · intro h
        injection h with h
        exact ⟨hc.1, hc.2, h, by omega⟩
      · intro h
        rw [h.2.2.1]
    · have hnone : requestBytes f sys prompt cap maxCap = none := by
        unfold requestBytes
        rw [ite_eq_left hc]
        split
        · split
          · split
            · rfl
            · rfl
          · rfl
        · rfl
      rw [hnone]
      constructor
      · intro h
        cases h
      · intro h
        exact absurd (Nat.le_trans (Nat.le_of_eq h.2.2.1) h.2.2.2) hn
  · unfold requestBytes
    rw [ite_eq_right hc]
    constructor
    · intro h
      cases h
    · intro h
      exact absurd ⟨h.1, h.2.1⟩ hc

theorem preflight_no_underflow (fixed p s cap : Nat) (h1 : fixed ≤ cap)
    (h2 : p ≤ cap - fixed) (h3 : s ≤ cap - fixed - p) : fixed + p + s ≤ cap := by
  omega

/-- Once the raw lengths are admitted the final count, and so every earlier
cursor value, fits a signed 32-bit integer. -/
theorem record_count_bounded (f : Frags) (sys prompt : List Nat) (cap : Nat)
    (hcap : cap ≤ 67108864)
    (h : fixedCost f (layoutOf sys) + prompt.length + sys.length ≤ cap) :
    recordCount f (layoutOf sys) prompt < 2147483648 := by
  have hd := record_decomposes f (layoutOf sys) prompt
  have hs := sys_len_bounds sys
  have hp := body_bounds prompt
  omega

/-- Fragment lengths of the current record. Only the label and suffix bytes matter. -/
def reqFrags : Frags :=
  { pre := List.replicate 51 0, opn := List.replicate 23 0, clo := List.replicate 2 0,
    suf := [93, 125, 125, 10],
    label := [73, 110, 115, 116, 114, 117, 99, 116, 105, 111, 110, 115, 58, 10] }

example : fixedCost reqFrags none = 80 := by decide
example : fixedCost reqFrags (some []) = 121 := by decide
set_option maxRecDepth 4096 in
example : (bodyEmit (List.range 32)).length = 172 := by decide
example : requestBytes reqFrags [] [] 80 67108864 = some 80 := by decide
example : requestBytes reqFrags [] [] 79 67108864 = none := by decide
example : requestBytes reqFrags [] [] 0 67108864 = none := by decide
example : requestBytes reqFrags [] [] 67108865 67108864 = none := by decide
example : requestBytes reqFrags [34] [1] 129 67108864 = some 129 := by decide
example : requestBytes reqFrags [34] [1] 128 67108864 = none := by decide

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
