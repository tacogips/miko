/-!
Retry arithmetic of package `agent` (agent/retry.odin, agent/machine.odin).

Everything is stated over `Nat`, so every theorem holds for every value of the
unsigned input domain (u32 attempts, u64 delays: they are naturals below
2^32 and 2^64). The Odin constants appear as literals: attempts cap 10,
delay cap 60000.

Scope: these theorems cover the Lean definitions below. They say nothing about
Odin compilation, memory safety, the session state machine or transport
behavior. The Odin code is compared to this model only through the shared
boundary vectors (`CLAMP_VECTORS` in agent/retry_test.odin and the `example`
statements at the end of this file).
-/

namespace Agent

/-- Closes arithmetic goals about `min`/`max` over `Nat`. -/
macro "agent_arith" : tactic =>
  `(tactic| first
    | omega
    | (simp only [Nat.min_def, Nat.max_def]; (repeat' split) <;> omega))

structure Policy where
  attempts : Nat
  initial : Nat
  maximum : Nat
  deriving DecidableEq, Repr

/-- A = min(10, max(1, requested)). -/
def clampAttempts (a : Nat) : Nat := min 10 (max 1 a)

/-- I = min(60000, initial). -/
def clampInitial (i : Nat) : Nat := min 60000 i

/-- M = max(I, min(60000, maximum)). -/
def clampMaximum (i m : Nat) : Nat := max (clampInitial i) (min 60000 m)

def clamp (p : Policy) : Policy :=
  { attempts := clampAttempts p.attempts
    initial := clampInitial p.initial
    maximum := clampMaximum p.initial p.maximum }

/-- Production `next_delay`: clamp the previous delay to M, then double and cap. -/
def next (prev maximum : Nat) : Nat := min maximum (2 * min prev maximum)

/-- Delay before retry number `n` (1-based); retry 0 does not exist. -/
def delay (p : Policy) : Nat → Nat
  | 0 => 0
  | 1 => p.initial
  | n + 2 => next (delay p (n + 1)) p.maximum

/-- Prompts still allowed after `used` have started. Truncated subtraction: never underflows. -/
def remaining (p : Policy) (used : Nat) : Nat := p.attempts - used

/-! ### Clamp equations and ordered bounds -/

theorem clampAttempts_bounds (a : Nat) : 1 ≤ clampAttempts a ∧ clampAttempts a ≤ 10 := by
  unfold clampAttempts
  agent_arith

theorem clampInitial_le (i : Nat) : clampInitial i ≤ 60000 := by
  unfold clampInitial
  agent_arith

theorem clamp_ordered (i m : Nat) :
    clampInitial i ≤ clampMaximum i m ∧ clampMaximum i m ≤ 60000 := by
  unfold clampMaximum clampInitial
  agent_arith

/-- Inputs already inside the range are kept. -/
theorem clamp_identity_in_range (a i m : Nat)
    (ha : 1 ≤ a ∧ a ≤ 10) (hi : i ≤ 60000) (hm : i ≤ m ∧ m ≤ 60000) :
    clampAttempts a = a ∧ clampInitial i = i ∧ clampMaximum i m = m := by
  unfold clampAttempts clampMaximum clampInitial
  agent_arith

/-! ### Idempotence -/

theorem clampAttempts_idem (a : Nat) : clampAttempts (clampAttempts a) = clampAttempts a := by
  unfold clampAttempts
  agent_arith

theorem clampInitial_idem (i : Nat) : clampInitial (clampInitial i) = clampInitial i := by
  unfold clampInitial
  agent_arith

theorem clampMaximum_idem (i m : Nat) :
    clampMaximum (clampInitial i) (clampMaximum i m) = clampMaximum i m := by
  unfold clampMaximum clampInitial
  agent_arith

theorem clamp_idempotent (p : Policy) : clamp (clamp p) = clamp p := by
  cases p with
  | mk a i m =>
    have h1 := clampAttempts_idem a
    have h2 := clampInitial_idem i
    have h3 := clampMaximum_idem i m
    simp [clamp, h1, h2, h3]

/-! ### Capped doubling -/

theorem next_eq (prev m : Nat) : next prev m = min m (2 * prev) := by
  unfold next
  agent_arith

theorem next_le_maximum (prev m : Nat) : next prev m ≤ m := by
  unfold next
  agent_arith

/-- The intermediate product never exceeds 120000 once the maximum is clamped. -/
theorem double_intermediate_bound (prev m : Nat) (hm : m ≤ 60000) :
    2 * min prev m ≤ 120000 := by
  agent_arith

theorem delay_one (p : Policy) : delay p 1 = p.initial := by
  rfl

theorem delay_double (p : Policy) (n : Nat) :
    delay p (n + 2) = min p.maximum (2 * min (delay p (n + 1)) p.maximum) := by
  first
    | rfl
    | simp [delay, next]

theorem delay_succ_le (p : Policy) (h : p.initial ≤ p.maximum) :
    ∀ n, delay p (n + 1) ≤ p.maximum := by
  intro n
  induction n with
  | zero => simpa [delay] using h
  | succ k _ih =>
    have e : delay p (k + 1 + 1) = next (delay p (k + 1)) p.maximum := by
      first
        | rfl
        | simp [delay]
    rw [e]
    exact next_le_maximum _ _

/-- Every scheduled delay stays at or below the clamped maximum. -/
theorem delay_le_maximum (p : Policy) (h : p.initial ≤ p.maximum) (n : Nat) :
    delay p n ≤ p.maximum := by
  cases n with
  | zero => simp [delay]
  | succ k => exact delay_succ_le p h k

/-- For a clamped policy the production start value `min(initial, maximum)` is `initial`. -/
theorem start_value_clamped (i m : Nat) : min (clampInitial i) (clampMaximum i m) = clampInitial i := by
  unfold clampMaximum clampInitial
  agent_arith

/-- Every delay of a clamped policy is at most 60000. -/
theorem delay_le_cap (i m n : Nat) :
    delay (clamp ⟨10, i, m⟩) n ≤ 60000 := by
  have hp : (clamp ⟨10, i, m⟩).initial ≤ (clamp ⟨10, i, m⟩).maximum := (clamp_ordered i m).1
  have h := delay_le_maximum _ hp n
  have hb := (clamp_ordered i m).2
  exact Nat.le_trans h hb

/-! ### Attempt budget -/

theorem remaining_decreases (p : Policy) (used : Nat) (h : used < p.attempts) :
    remaining p (used + 1) < remaining p used := by
  unfold remaining
  omega

/-- Exhausted: no advancement, and the budget stays zero. -/
theorem remaining_exhausted (p : Policy) (used : Nat) (h : p.attempts ≤ used) :
    remaining p used = 0 ∧ remaining p (used + 1) = 0 := by
  unfold remaining
  omega

theorem remaining_at_start (p : Policy) : remaining p 0 = p.attempts := by
  unfold remaining
  omega

/-- A retry is allowed exactly while attempts < A, so at most A prompts and A - 1 waits happen. -/
theorem retry_allowed_iff (p : Policy) (attempts : Nat) :
    attempts < p.attempts ↔ 0 < remaining p attempts := by
  unfold remaining
  omega

/-- Total scheduled wait is at most 9 × 60000. -/
theorem wait_budget (a i m : Nat) : (clampAttempts a - 1) * clampMaximum i m ≤ 540000 := by
  have h1 : clampAttempts a - 1 ≤ 9 := by
    have := clampAttempts_bounds a
    omega
  have h2 : clampMaximum i m ≤ 60000 := (clamp_ordered i m).2
  have h3 := Nat.mul_le_mul h1 h2
  exact Nat.le_trans h3 (by decide)

/-! ### Stream ordering counters

Model of agent/redact.odin `Guard` and agent/session.odin `Slot`. Per channel a
guard has `base` (raw bytes that have left the pending tail: released, replaced,
flushed or discarded) and `fed` (raw bytes ever appended); pending = fed - base.
A queued entry records `mark` = `fed` of every channel when it arrived and is
deliverable once `mark ≤ base` on every channel. Everything below is arithmetic over
these counters. That a cut never separates a secret, and the byte-exact output, are
covered by the tests in agent/stream_order_test.odin, not by these theorems.
-/

/-- Appending bytes keeps `base ≤ fed` (guard_feed). -/
theorem guard_feed_inv (base fed n : Nat) (h : base ≤ fed) : base ≤ fed + n := by omega

/-- Releasing at most the pending bytes keeps `base ≤ fed` (guard_commit). -/
theorem guard_commit_inv (base fed k : Nat) (h : base ≤ fed) (hk : k ≤ fed - base) :
    base + k ≤ fed := by omega

/-- Releasing everything pending leaves nothing pending (guard_discard, flush). -/
theorem guard_discard_empty (base fed : Nat) (h : base ≤ fed) :
    base + (fed - base) = fed ∧ fed - (base + (fed - base)) = 0 := by
  omega

/-- `base` never decreases, so a deliverable entry stays deliverable. -/
theorem ready_stable (base base' mark : Nat) (ready : mark ≤ base) (mono : base ≤ base') :
    mark ≤ base' := by omega

/-- An entry arriving while nothing is held is deliverable at once; one arriving
behind a held tail is not. This is the empty-queue fast path of the session. -/
theorem arrival_ready_iff_nothing_held (base fed : Nat) (h : base ≤ fed) :
    fed ≤ base ↔ base = fed := by omega

/-- Marks only grow: a later arrival never has a smaller mark than an earlier one. -/
theorem marks_monotone (mark fed fed' : Nat) (recorded : mark ≤ fed) (grows : fed ≤ fed') :
    mark ≤ fed' := by omega

/-- Flushing or discarding every channel makes every queued entry deliverable. -/
theorem flush_readies_all (base fed mark : Nat) (h : base ≤ fed) (recorded : mark ≤ fed) :
    mark ≤ base + (fed - base) := by
  rw [(guard_discard_empty base fed h).1]
  exact recorded

/-- A byte at raw index `x` arrived before an entry exactly when `x < mark`; a
fragment is therefore placed before the first entry with `x < mark`. -/
theorem byte_before_entry (x mark fed : Nat) (recorded : mark ≤ fed) (fedByte : x < mark) :
    x < fed := by omega

/-- Splitting a released range [pos, h) at an interior cut `e` partitions it exactly. -/
theorem split_partitions (pos e h : Nat) (h1 : pos ≤ e) (h2 : e ≤ h) :
    (e - pos) + (h - e) = h - pos := by omega

/-- Every split strictly shrinks what remains, so the release loop terminates. -/
theorem split_progress (pos e h : Nat) (hp : pos < h) (h1 : pos < e) (h2 : e ≤ h) :
    h - e < h - pos := by omega

/-- A cut at a mark inside the range or beyond it makes progress: the next cut is
min(h, mark) and the straddle extension only moves it right, never past h. -/
theorem cut_progress (pos mark h e : Nat) (hp : pos < h) (hm : pos < mark)
    (extended : min h mark ≤ e) (bound : e ≤ h) : pos < e ∧ e ≤ h := by omega

/-! ### Boundary vectors shared with agent/retry_test.odin -/

example : clamp ⟨0, 0, 0⟩ = ⟨1, 0, 0⟩ := by decide
example : clamp ⟨1, 500, 4000⟩ = ⟨1, 500, 4000⟩ := by decide
example : clamp ⟨2, 500, 4000⟩ = ⟨2, 500, 4000⟩ := by decide
example : clamp ⟨10, 1, 2⟩ = ⟨10, 1, 2⟩ := by decide
example : clamp ⟨11, 1, 2⟩ = ⟨10, 1, 2⟩ := by decide
example :
    clamp ⟨4294967295, 18446744073709551615, 18446744073709551615⟩ = ⟨10, 60000, 60000⟩ := by
  decide
example : clamp ⟨3, 5000, 100⟩ = ⟨3, 5000, 5000⟩ := by decide
example : clamp ⟨3, 60000, 0⟩ = ⟨3, 60000, 60000⟩ := by decide
example : clamp ⟨3, 60001, 60001⟩ = ⟨3, 60000, 60000⟩ := by decide
example : clamp ⟨3, 0, 18446744073709551615⟩ = ⟨3, 0, 60000⟩ := by decide

example : delay ⟨10, 500, 4000⟩ 1 = 500 := by decide
example : delay ⟨10, 500, 4000⟩ 2 = 1000 := by decide
example : delay ⟨10, 500, 4000⟩ 3 = 2000 := by decide
example : delay ⟨10, 500, 4000⟩ 4 = 4000 := by decide
example : delay ⟨10, 500, 4000⟩ 5 = 4000 := by decide
example : delay ⟨10, 500, 4000⟩ 6 = 4000 := by decide
example : next 18446744073709551615 18446744073709551615 = 18446744073709551615 := by decide
example : next 18446744073709551615 10 = 10 := by decide
example : next 60000 60000 = 60000 := by decide
example : next 0 0 = 0 := by decide

end Agent

#print axioms Agent.clamp_idempotent
#print axioms Agent.delay_le_maximum
#print axioms Agent.wait_budget
#print axioms Agent.split_partitions
#print axioms Agent.cut_progress
