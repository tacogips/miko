-- Correlation and lifecycle obligations for the Codex app-server driver
-- (codex/machine.odin, codex/wire.odin).
--
-- Scope: an abstract transition model of request correlation, turn scoping,
-- terminal evidence, delivery uncertainty and single ownership. It is written
-- independently of the Odin source and of codex/driver.qnt and is cross-checked
-- against them only through the boundary vectors at the end (mirrored by
-- codex/boundary_test.odin) and the Quint replay. Nothing here speaks for
-- codecs, FFI, scheduling, the allocator or the Odin compiler.
-- No `sorry`, no admits, no added axioms; core Lean only.

namespace Codex

/-! ## Typed request IDs -/

/-- A decoded JSON-RPC ID keeps its type: `str n` is the string lookalike of
the integer `n` and is never coerced. -/
inductive Rid where
  | int : Nat → Rid
  | str : Nat → Rid
  deriving DecidableEq

/-- `admit p r`: a reply is admitted exactly when a request is pending
(`p ≠ 0`) and `r` is the integer ID equal to it. -/
def admit (p : Nat) (r : Rid) : Bool :=
  match r with
  | .int n => if p ≠ 0 ∧ n = p then true else false
  | .str _ => false

theorem admit_sound {p : Nat} {r : Rid} (h : admit p r = true) : p ≠ 0 ∧ r = Rid.int p := by
  cases r with
  | int n =>
    by_cases hc : p ≠ 0 ∧ n = p
    · exact ⟨hc.1, by rw [hc.2]⟩
    · have hf : admit p (Rid.int n) = false := ite_eq_right hc
      rw [hf] at h
      cases h
  | str n =>
    have hf : admit p (Rid.str n) = false := rfl
    rw [hf] at h
    cases h

theorem admit_complete {p : Nat} (hp : p ≠ 0) : admit p (Rid.int p) = true :=
  ite_eq_left ⟨hp, rfl⟩

theorem admit_iff (p : Nat) (r : Rid) : admit p r = true ↔ (p ≠ 0 ∧ r = Rid.int p) := by
  constructor
  · exact admit_sound
  · intro h
    obtain ⟨hp, hr⟩ := h
    rw [hr]
    exact admit_complete hp

/-- The reply consumes the pending request when admitted. -/
def accept (p : Nat) (r : Rid) : Nat :=
  if admit p r = true then 0 else p

/-- A mismatched reply preserves the pending request. -/
theorem mismatch_preserves (p : Nat) (r : Rid) (h : admit p r = false) : accept p r = p := by
  unfold accept
  rw [h]
  simp

/-- After consumption nothing is pending, so no reply is admitted twice. -/
theorem consumed_rejects (r : Rid) : admit 0 r = false := by
  cases r with
  | int n =>
    have hc : ¬ (0 ≠ 0 ∧ n = 0) := fun h => h.1 rfl
    exact ite_eq_right hc
  | str n => rfl

theorem no_double_accept (p : Nat) (r r' : Rid) (h : admit p r = true) :
    admit (accept p r) r' = false := by
  unfold accept
  rw [ite_eq_left h]
  exact consumed_rejects r'

/-- A string lookalike is never admitted. -/
theorem string_never_admitted (p n : Nat) : admit p (Rid.str n) = false := rfl

/-! ## Scope: both identities present, equal and bound -/

/-- Identities are `some n` for a nonblank identity numbered `n`. A missing
identity is `none`. `matchScope bt bu t u` compares a notice (`t`, `u`) with the
bound pair (`bt`, `bu`); nothing wildcard-matches. -/
def matchScope : Option Nat → Option Nat → Option Nat → Option Nat → Bool
  | some a, some b, some c, some d => a == c && b == d
  | _, _, _, _ => false

theorem match_sound {bt bu t u : Option Nat} (h : matchScope bt bu t u = true) :
    ∃ a b, bt = some a ∧ bu = some b ∧ t = some a ∧ u = some b := by
  cases bt with
  | none => simp [matchScope] at h
  | some a =>
    cases bu with
    | none => simp [matchScope] at h
    | some b =>
      cases t with
      | none => simp [matchScope] at h
      | some c =>
        cases u with
        | none => simp [matchScope] at h
        | some d =>
          simp [matchScope] at h
          obtain ⟨h1, h2⟩ := h
          exact ⟨a, b, rfl, rfl, by simp [h1], by simp [h2]⟩

theorem match_complete (a b : Nat) :
    matchScope (some a) (some b) (some a) (some b) = true := by
  simp [matchScope]

/-- Event admission requires two present identities. -/
theorem missing_thread_never_matches (bt bu u : Option Nat) : matchScope bt bu none u = false := by
  cases bt <;> cases bu <;> cases u <;> rfl

theorem missing_turn_never_matches (bt bu t : Option Nat) : matchScope bt bu t none = false := by
  cases bt <;> cases bu <;> cases t <;> rfl

/-! ## Turn lifecycle -/

/-- Abstract turn state. `terminal`: 0 none, 1 completed, 2 failed,
3 interrupted, 4 bad status. `pending` is 3 while turn/start awaits its reply. -/
structure S where
  kept : Bool
  pending : Nat
  started : Bool
  sent : Bool
  rejected : Bool
  turnBound : Bool
  acked : Bool
  terminal : Nat
  stopped : Bool
  cancelled : Bool
  failed : Bool
  tool : Bool
  done : Bool
  success : Bool
  unknown : Bool

def S0 (kept : Bool) : S :=
  { kept := kept, pending := 0, started := false, sent := false, rejected := false, turnBound := false,
    acked := false, terminal := 0, stopped := false, cancelled := false, failed := false,
    tool := false, done := false, success := false, unknown := false }

def okVerdict (s : S) : Bool :=
  decide (s.terminal = 1) && !s.failed && !s.tool && !s.cancelled

def definitive (s : S) : Bool :=
  (s.rejected && !s.kept) || decide (s.terminal = 1) || decide (s.terminal = 2) || decide (s.terminal = 3)

inductive Step : S → S → Prop where
  | writePart (s : S) : s.stopped = false → s.started = false →
      Step s { s with sent := true }
  | sendTurn (s : S) : s.stopped = false → s.started = false → s.pending = 0 →
      Step s { s with started := true, sent := true, pending := 3 }
  | accept (s : S) : s.pending = 3 → s.stopped = false →
      Step s { s with pending := 0, turnBound := true, acked := true }
  | reject (s : S) : s.pending = 3 → s.stopped = false →
      Step s { s with pending := 0, rejected := true, failed := true, stopped := true }
  | stale (s : S) : Step s s
  | complete (s : S) : s.stopped = false → s.turnBound = true →
      Step s { s with terminal := 1, stopped := true, pending := 0 }
  | other (s : S) (k : Nat) : s.stopped = false → s.turnBound = true → (k = 2 ∨ k = 3 ∨ k = 4) →
      Step s { s with terminal := k, failed := true, stopped := true, pending := 0 }
  | tool (s : S) : s.stopped = false →
      Step s { s with tool := true, failed := true, stopped := true, pending := 0 }
  | fault (s : S) : s.stopped = false →
      Step s { s with failed := true, stopped := true, pending := 0 }
  | cancel (s : S) : s.done = false → Step s { s with cancelled := true }
  | decide (s : S) : s.stopped = true → s.done = false →
      Step s { s with done := true, success := okVerdict s,
                      unknown := !(okVerdict s) && s.sent && !(definitive s) }

inductive Reach : S → Prop where
  | init (kept : Bool) : Reach (S0 kept)
  | step {s t : S} : Reach s → Step s t → Reach t

def Inv (s : S) : Prop :=
  (s.success = true → s.terminal = 1 ∧ s.turnBound = true ∧ s.acked = true ∧
      s.cancelled = false ∧ s.failed = false ∧ s.tool = false ∧ s.done = true) ∧
  (s.turnBound = true → s.acked = true ∧ s.sent = true ∧ s.started = true) ∧
  (s.pending = 3 → s.started = true ∧ s.turnBound = false ∧ s.stopped = false) ∧
  (s.terminal ≠ 0 → s.turnBound = true ∧ s.stopped = true) ∧
  (s.terminal = 1 → s.failed = false ∧ s.tool = false) ∧
  (s.started = true → s.sent = true) ∧
  (s.done = true → s.stopped = true) ∧
  (s.failed = true → s.stopped = true) ∧
  (s.tool = true → s.stopped = true) ∧
  (s.stopped = true → s.pending = 0) ∧
  (s.pending = 0 ∨ s.pending = 3) ∧
  (s.done = true → s.unknown = (!(s.success) && s.sent && !(definitive s))) ∧
  (s.done = true → s.success = okVerdict s) ∧
  (s.unknown = true → s.done = true)

theorem inv_init (kept : Bool) : Inv (S0 kept) := by
  simp [Inv, S0, definitive, okVerdict]

theorem inv_step {s t : S} (h : Inv s) (st : Step s t) : Inv t := by
  obtain ⟨i1, i2, i3, i4, i5, i6, i7, i8, i9, i10, i11, i12, i13, i14⟩ := h
  cases st <;> simp_all [Inv, okVerdict, definitive] <;> omega

theorem inv_reach {s : S} (h : Reach s) : Inv s := by
  induction h with
  | init kept => exact inv_init kept
  | step _ st ih => exact inv_step ih st

/-- Success implies an explicit matching completion on a bound, acknowledged,
uncancelled, tool-free turn. -/
theorem success_explicit {s : S} (h : Reach s) (hs : s.success = true) :
    s.terminal = 1 ∧ s.turnBound = true ∧ s.acked = true ∧ s.cancelled = false ∧
      s.failed = false ∧ s.tool = false := by
  obtain ⟨i1, _⟩ := inv_reach h
  obtain ⟨a, b, c, d, e, f, _⟩ := i1 hs
  exact ⟨a, b, c, d, e, f⟩

/-- An acknowledgement alone never yields success. -/
theorem ack_alone_not_success {s : S} (h : Reach s) (_ : s.acked = true) (ht : s.terminal = 0) :
    s.success = false := by
  by_cases hs : s.success = true
  · have e := (success_explicit h hs).1
    rw [ht] at e
    cases e
  · simpa using hs

/-- Sent without definitive evidence implies uncertainty on a decided failure. -/
theorem unknown_after_failure {s : S} (h : Reach s) (hd : s.done = true) (hs : s.success = false)
    (hsent : s.sent = true) (hrej : s.rejected = false) (ht : s.terminal = 0) :
    s.unknown = true := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, i12, _⟩ := inv_reach h
  rw [i12 hd]
  simp [definitive, hs, hsent, hrej, ht]

/-- In a kept conversation a rejected prompt is never reported as not delivered:
the vendor may have stored it. -/
theorem kept_rejection_unknown {s : S} (h : Reach s) (hd : s.done = true) (hs : s.success = false)
    (hsent : s.sent = true) (hk : s.kept = true) (ht : s.terminal = 0) :
    s.unknown = true := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, i12, _⟩ := inv_reach h
  rw [i12 hd]
  simp [definitive, hs, hsent, hk, ht]

/-- Uncertainty is never reported together with success. -/
theorem unknown_not_success {s : S} (h : Reach s) (hu : s.unknown = true) : s.success = false := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, i12, _, i14⟩ := inv_reach h
  have e := i12 (i14 hu)
  rw [hu] at e
  cases hs : s.success
  · rfl
  · rw [hs] at e
    simp at e

/-! ## Single ownership -/

structure O where
  acquired : Nat
  released : Nat

inductive OStep : O → O → Prop where
  | acquire (o : O) : o.acquired = 0 → OStep o { o with acquired := 1 }
  | release (o : O) : o.acquired = 1 → o.released = 0 → OStep o { o with released := 1 }

inductive OReach : O → Prop where
  | init : OReach { acquired := 0, released := 0 }
  | step {o p : O} : OReach o → OStep o p → OReach p

/-- Release happens at most once and only after acquisition. -/
theorem release_once {o : O} (h : OReach o) : o.released ≤ o.acquired ∧ o.acquired ≤ 1 := by
  induction h with
  | init => simp
  | step _ st ih =>
    cases st <;> simp_all

/-! ## Leader release without a status

`codex/machine.odin` counts `spawns`, `reaps`, `releases` and `unconsumed`. A
leader ends in exactly one of a reap (waitpid returned the status) or a release
(waitpid failed or ownership was lost, so nothing was consumed). A release is
never followed by a reap or a second release, and an unconsumed leader never
counts as a reap. -/

structure Leader where
  spawns : Nat
  reaps : Nat
  releases : Nat
  unconsumed : Bool

inductive LStep : Leader → Leader → Prop where
  | spawn (o : Leader) : o.spawns = o.reaps + o.releases → o.spawns = 0 →
      LStep o { o with spawns := o.spawns + 1 }
  | reap (o : Leader) : o.spawns = o.reaps + o.releases + 1 →
      LStep o { o with reaps := o.reaps + 1 }
  | release (o : Leader) : o.spawns = o.reaps + o.releases + 1 →
      LStep o { o with releases := o.releases + 1, unconsumed := true }

inductive LReach : Leader → Prop where
  | init : LReach { spawns := 0, reaps := 0, releases := 0, unconsumed := false }
  | step {o p : Leader} : LReach o → LStep o p → LReach p

def LInv (o : Leader) : Prop :=
  o.reaps + o.releases ≤ o.spawns ∧ o.spawns ≤ o.reaps + o.releases + 1 ∧ o.spawns ≤ 1 ∧
  (o.unconsumed = true → o.releases = 1 ∧ o.reaps = 0) ∧
  (o.unconsumed = false → o.releases = 0)

theorem l_inv_step {o p : Leader} (h : LInv o) (st : LStep o p) : LInv p := by
  obtain ⟨a, b, c, d, e⟩ := h
  cases st <;> cases hu : o.unconsumed <;> simp [LInv, hu] at d e ⊢ <;> omega

theorem l_inv_reach {o : Leader} (h : LReach o) : LInv o := by
  induction h with
  | init => simp [LInv]
  | step _ st ih => exact l_inv_step ih st

/-- At most one leader is live and it is released or reaped at most once. -/
theorem leader_released_or_reaped_once {o : Leader} (h : LReach o) :
    o.reaps + o.releases ≤ 1 := by
  obtain ⟨a, _, c, _, _⟩ := l_inv_reach h
  omega

/-- An unconsumed leader is never also counted as a reap. -/
theorem unconsumed_is_never_a_reap {o : Leader} (h : LReach o) (hu : o.unconsumed = true) :
    o.reaps = 0 ∧ o.releases = 1 := by
  obtain ⟨_, _, _, d, _⟩ := l_inv_reach h
  exact ⟨(d hu).2, (d hu).1⟩

/-- A reap or a release needs exactly one live leader: after a release no
further wait outcome is enabled. -/
theorem wait_outcome_needs_live {o p : Leader} (st : LStep o p)
    (hw : p.reaps ≠ o.reaps ∨ p.releases ≠ o.releases) :
    o.spawns = o.reaps + o.releases + 1 := by
  cases st <;> simp_all

-- Boundary vectors mirrored by codex/boundary_test.odin.
example : admit 3 (Rid.int 3) = true := by decide
example : admit 3 (Rid.int 2) = false := by decide
example : admit 3 (Rid.int 4) = false := by decide
example : admit 3 (Rid.str 3) = false := by decide
example : admit 0 (Rid.int 0) = false := by decide
example : accept 3 (Rid.int 3) = 0 := by decide
example : accept 3 (Rid.str 3) = 3 := by decide
example : matchScope (some 1) (some 2) (some 1) (some 2) = true := by decide
example : matchScope (some 1) (some 2) (some 1) (some 3) = false := by decide
example : matchScope (some 1) (some 2) (some 2) (some 2) = false := by decide
example : matchScope (some 1) none (some 1) (some 2) = false := by decide
example : matchScope (some 1) (some 2) (some 1) none = false := by decide

inductive SteerWrite where
  | none | queued | someBytes | sent
  deriving DecidableEq

def steerDelivered (write : SteerWrite) (matched accepted rejected : Bool) : Bool :=
  decide (write = .sent) && matched && accepted && !rejected

theorem steer_delivery_requires_full_matching_write (write : SteerWrite)
    (matched accepted rejected : Bool)
    (h : steerDelivered write matched accepted rejected = true) :
    write = .sent ∧ matched = true ∧ accepted = true ∧ rejected = false := by
  simpa [steerDelivered, and_assoc] using h

theorem steer_partial_cannot_deliver (matched accepted rejected : Bool) :
    steerDelivered .someBytes matched accepted rejected = false := by
  simp [steerDelivered]

end Codex
