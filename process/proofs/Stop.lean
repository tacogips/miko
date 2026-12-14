-- Obligations for the child shutdown machine (process/stop.odin).
--
-- Scope: the abstract guard/effect relation of `stop_step`. Every constructor
-- is one physical action of `shutdown`: a signal (term, escalate, residualKill),
-- the one waitpid (reapOk / reapFail), a release with no syscall (releaseLost)
-- or an observation. It proves that the release happens at most once, that a
-- group signal needs a leader that is not lost and not released, that the
-- overrun step sends nothing, that a lost leader or a failed waitpid is never
-- reported as consumed and that a lost leader never has a waitpid, and that
-- the signal count is exactly the number of distinct signal flags. Nothing
-- here speaks for Odin compilation, the kernel, wait semantics or scheduling.
-- No `sorry`, no admits, no added axioms.

namespace Stop

def bn (b : Bool) : Nat := if b then 1 else 0

structure S where
  exited : Bool
  lost : Bool
  termed : Bool
  escalated : Bool
  overrun : Bool
  pipesClosed : Bool
  residual : Bool
  released : Bool
  reaped : Bool
  reapFailed : Bool
  signals : Nat

def S0 : S :=
  { exited := false, lost := false, termed := false, escalated := false,
    overrun := false, pipesClosed := false, residual := false, released := false,
    reaped := false, reapFailed := false, signals := 0 }

/-- One constructor per enabled operation of `stop_step`; every guard starts
with `released = false`, matching the early `released && op != Init` rejection. -/
inductive Step : S → S → Prop where
  | exitSeen (s : S) : s.released = false → s.exited = false → s.lost = false →
      Step s { s with exited := true }
  | exitLost (s : S) : s.released = false → s.exited = false → s.lost = false →
      Step s { s with lost := true }
  | term (s : S) : s.released = false → s.exited = false → s.lost = false →
      s.termed = false →
      Step s { s with termed := true, signals := s.signals + 1 }
  | escalate (s : S) : s.released = false → s.exited = false → s.lost = false →
      s.termed = true → s.escalated = false →
      Step s { s with escalated := true, signals := s.signals + 1 }
  | overrun (s : S) : s.released = false → s.exited = false → s.lost = false →
      s.escalated = true → s.overrun = false →
      Step s { s with overrun := true }
  | closePipes (s : S) : s.released = false → (s.exited = true ∨ s.lost = true) →
      s.pipesClosed = false →
      Step s { s with pipesClosed := true }
  | residualKill (s : S) : s.released = false → s.exited = true → s.lost = false →
      s.pipesClosed = true → s.residual = false →
      Step s { s with residual := true, signals := s.signals + 1 }
  | reapOk (s : S) : s.released = false → s.exited = true → s.lost = false →
      s.pipesClosed = true →
      Step s { s with released := true, reaped := true }
  | reapFail (s : S) : s.released = false → s.exited = true → s.lost = false →
      s.pipesClosed = true →
      Step s { s with released := true, reapFailed := true }
  | releaseLost (s : S) : s.released = false → s.lost = true → s.pipesClosed = true →
      Step s { s with released := true }

inductive Reach : S → Prop where
  | init : Reach S0
  | step {s t : S} : Reach s → Step s t → Reach t

def Inv (s : S) : Prop :=
  (s.exited = true → s.lost = false) ∧
  (s.released = true → s.pipesClosed = true ∧ (s.exited = true ∨ s.lost = true)) ∧
  (s.reaped = true → s.released = true ∧ s.lost = false ∧ s.reapFailed = false) ∧
  (s.reapFailed = true → s.released = true ∧ s.lost = false ∧ s.exited = true ∧ s.reaped = false) ∧
  (s.released = true → (s.reaped = true ↔ (s.lost = false ∧ s.reapFailed = false))) ∧
  (s.residual = true → s.exited = true ∧ s.lost = false ∧ s.pipesClosed = true) ∧
  (s.escalated = true → s.termed = true) ∧
  (s.overrun = true → s.escalated = true) ∧
  (s.lost = true → s.exited = false) ∧
  s.signals = bn s.termed + bn s.escalated + bn s.residual

theorem inv_init : Inv S0 := by
  simp [Inv, S0, bn]

theorem inv_step {s t : S} (h : Inv s) (st : Step s t) : Inv t := by
  obtain ⟨i1, i2, i3, i3b, i4, i5, i6, i7, i8, i9⟩ := h
  cases st <;> simp_all [Inv, bn] <;> omega

theorem inv_reach {s : S} (h : Reach s) : Inv s := by
  induction h with
  | init => exact inv_init
  | step _ st ih => exact inv_step ih st

/-- Release is final: no operation is enabled afterwards, so the status is
consumed at most once. -/
theorem released_absorbing {s : S} (hr : s.released = true) {t : S} (st : Step s t) :
    False := by
  cases st <;> simp_all

/-- A step that sends a signal needs a leader that is neither lost nor
released. -/
theorem signal_guard {s t : S} (st : Step s t) (hs : t.signals ≠ s.signals) :
    s.released = false ∧ s.lost = false := by
  cases st <;> simp_all

theorem no_signal_after_loss {s t : S} (hl : s.lost = true) (st : Step s t) :
    t.signals = s.signals := by
  cases st <;> simp_all

theorem no_signal_after_release {s t : S} (hr : s.released = true) (st : Step s t) :
    t.signals = s.signals := by
  cases st <;> simp_all

/-- A lost leader is never reported as consumed. -/
theorem lost_never_reaped {s : S} (h : Reach s) (hl : s.lost = true) :
    s.reaped = false := by
  obtain ⟨_, _, i3, _⟩ := inv_reach h
  cases hr : s.reaped
  · rfl
  · have := i3 hr
    simp_all

/-- Every reachable state sent at most three group signals. -/
theorem signals_le_three {s : S} (h : Reach s) : s.signals ≤ 3 := by
  obtain ⟨_, _, _, _, _, _, _, _, _, i9⟩ := inv_reach h
  rw [i9]
  unfold bn
  split <;> split <;> split <;> omega

/-- The overrun step, and every observation, sends no signal: only the three
signal constructors change the count. -/
theorem overrun_sends_nothing {s t : S} (st : Step s t) (ho : t.overrun = true)
    (hn : s.overrun = false) : t.signals = s.signals := by
  cases st <;> simp_all

/-- A failed waitpid is never reported as a consumed status, and a consumed
status never follows a failure or a loss. -/
theorem failed_wait_not_consumed {s : S} (h : Reach s) (hf : s.reapFailed = true) :
    s.reaped = false := by
  obtain ⟨_, _, _, i3b, _⟩ := inv_reach h
  exact (i3b hf).2.2.2

/-- A lost leader has no waitpid: neither wait outcome is enabled. -/
theorem lost_has_no_wait {s t : S} (hl : s.lost = true) (st : Step s t) :
    t.reaped = s.reaped ∧ t.reapFailed = s.reapFailed := by
  cases st <;> simp_all

/-- A release without a wait (loss) and a wait that was attempted are exclusive:
only a not-lost, exited leader can reach either wait outcome. -/
theorem wait_needs_confirmed_exit {s t : S} (st : Step s t)
    (hw : t.reaped ≠ s.reaped ∨ t.reapFailed ≠ s.reapFailed) :
    s.exited = true ∧ s.lost = false ∧ s.pipesClosed = true := by
  cases st <;> simp_all

/-- Release is reached only with both pipes closed. -/
theorem release_needs_pipes {s : S} (h : Reach s) (hr : s.released = true) :
    s.pipesClosed = true := by
  obtain ⟨_, i2, _⟩ := inv_reach h
  exact (i2 hr).1

end Stop
