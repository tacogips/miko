-- Settlement of one Cursor CLI turn (cursor/machine.odin).
--
-- The relation `Step` has one constructor for each decision the production
-- machine takes (a refused operation changes nothing and is not a step). The
-- theorems are proved by induction over the reachable states `Reach`:
--
--   * `publication`      a published success implies one valid terminal result,
--                        EOF, a clean exit, a clean joined release and no
--                        latched failure
--   * `no_second_launch` once a child exists no step launches another, so an
--                        ambiguous failure (spawned, not succeeded) can only be
--                        followed by a launch from a fresh initialization
--   * `failure_is_final` a latched failure is never followed by success
--
-- Scope: the transition structure only. Process behavior, the kernel, the
-- parser, the allocator and the live CLI are outside this file. The Odin
-- operations are tied to this model by the replay of cursor/driver.qnt traces
-- through machine.odin. Only core Lean is used and no axiom is added.

namespace CursorProof

inductive Phase where
  | fresh | admitted | streaming | staged | drained | done
  deriving DecidableEq

structure St where
  phase : Phase
  launches : Nat
  terminals : Nat
  spawned : Bool
  eof : Bool
  exited : Bool
  exitClean : Bool
  released : Bool
  releaseClean : Bool
  failed : Bool
  success : Bool

/-- A fresh machine, the only state from which a launch is enabled. -/
def init : St :=
  { phase := Phase.fresh, launches := 0, terminals := 0, spawned := false, eof := false,
    exited := false, exitClean := false, released := false, releaseClean := false,
    failed := false, success := false }

inductive Step : St → St → Prop where
  | accept (s : St) (h : s.phase = Phase.fresh) :
      Step s { s with phase := Phase.admitted }
  | rejectFresh (s : St) (h : s.phase = Phase.fresh) :
      Step s { s with phase := Phase.done, failed := true }
  | rejectAdmitted (s : St) (h : s.phase = Phase.admitted) :
      Step s { s with phase := Phase.done, failed := true }
  | launchFailed (s : St) (h : s.phase = Phase.admitted) (hl : s.launches = 0) :
      Step s { s with phase := Phase.done, failed := true }
  | spawn (s : St) (h : s.phase = Phase.admitted) (hl : s.launches = 0) (hs : s.spawned = false) :
      Step s { s with launches := 1, spawned := true, phase := Phase.streaming }
  | result (s : St) (h : s.phase = Phase.streaming) (ht : s.terminals = 0) :
      Step s { s with terminals := 1, phase := Phase.staged }
  | resultBlank (s : St) (h : s.phase = Phase.streaming) (ht : s.terminals = 0) :
      Step s { s with phase := Phase.done, failed := true }
  | failureStreaming (s : St) (h : s.phase = Phase.streaming) :
      Step s { s with phase := Phase.done, failed := true }
  | failureStaged (s : St) (h : s.phase = Phase.staged) :
      Step s { s with phase := Phase.done, failed := true }
  | eofStaged (s : St) (h : s.phase = Phase.staged) (he : s.eof = false) :
      Step s { s with eof := true }
  | eofStreaming (s : St) (h : s.phase = Phase.streaming) (he : s.eof = false) :
      Step s { s with eof := true, phase := Phase.done, failed := true }
  | exitClean (s : St) (h : s.phase = Phase.staged) (he : s.eof = true) (hx : s.exited = false) :
      Step s { s with exited := true, exitClean := true, phase := Phase.drained }
  | exitBad (s : St) (h : s.phase = Phase.staged) (he : s.eof = true) (hx : s.exited = false) :
      Step s { s with exited := true, exitClean := false, phase := Phase.done, failed := true }
  | fail (s : St) (h1 : s.phase ≠ Phase.fresh) (h2 : s.phase ≠ Phase.done) :
      Step s { s with phase := Phase.done, failed := true }
  | releaseClean (s : St) (hs : s.spawned = true) (hr : s.released = false) :
      Step s { s with released := true, releaseClean := true }
  | releaseBadLive (s : St) (hs : s.spawned = true) (hr : s.released = false)
      (hp : s.phase ≠ Phase.done) :
      Step s { s with released := true, releaseClean := false, phase := Phase.done, failed := true }
  | releaseBadDone (s : St) (hs : s.spawned = true) (hr : s.released = false)
      (hp : s.phase = Phase.done) :
      Step s { s with released := true, releaseClean := false }
  | commit (s : St) (h : s.phase = Phase.drained) (hs : s.spawned = true) (he : s.eof = true)
      (hx : s.exited = true) (hc : s.exitClean = true) (hr : s.released = true)
      (hrc : s.releaseClean = true) (ht : s.terminals = 1) (hf : s.failed = false) :
      Step s { s with phase := Phase.done, success := true }

inductive Reach : St → Prop where
  | start : Reach init
  | step {s t : St} : Reach s → Step s t → Reach t

def Inv (s : St) : Prop :=
  s.launches ≤ 1 ∧ s.launches = (if s.spawned = true then 1 else 0) ∧ s.terminals ≤ 1 ∧
  (s.released = true → s.spawned = true) ∧
  (s.success = true → s.phase = Phase.done ∧ s.failed = false ∧ s.terminals = 1 ∧
    s.spawned = true ∧ s.eof = true ∧ s.exited = true ∧ s.exitClean = true ∧
    s.released = true ∧ s.releaseClean = true) ∧
  (s.failed = true → s.success = false) ∧
  (s.phase = Phase.fresh → s.failed = false ∧ s.spawned = false) ∧
  (s.phase = Phase.admitted → s.failed = false ∧ s.spawned = false) ∧
  (s.phase = Phase.streaming → s.failed = false ∧ s.spawned = true) ∧
  (s.phase = Phase.staged → s.failed = false ∧ s.spawned = true ∧ s.terminals = 1) ∧
  (s.phase = Phase.drained → s.failed = false ∧ s.spawned = true ∧ s.terminals = 1 ∧
    s.eof = true ∧ s.exited = true ∧ s.exitClean = true)

theorem inv_init : Inv init := by
  simp [Inv, init]

theorem inv_step {s t : St} (hi : Inv s) (hs : Step s t) : Inv t := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11⟩ := hi
  unfold Inv
  cases hs <;> simp_all <;> first | omega | (split <;> omega)

theorem reach_inv {s : St} (h : Reach s) : Inv s := by
  induction h with
  | start => exact inv_init
  | step _ hs ih => exact inv_step ih hs

/-- Publication implies the complete evidence and no latched failure. -/
theorem publication {s : St} (h : Reach s) (hs : s.success = true) :
    s.phase = Phase.done ∧ s.failed = false ∧ s.terminals = 1 ∧ s.spawned = true ∧
    s.eof = true ∧ s.exited = true ∧ s.exitClean = true ∧ s.released = true ∧
    s.releaseClean = true := by
  have hi := reach_inv h
  unfold Inv at hi
  obtain ⟨_, _, _, _, h5, _⟩ := hi
  exact h5 hs

/-- Never more than one launch, and a launch implies a child. -/
theorem launches_le_one {s : St} (h : Reach s) :
    s.launches ≤ 1 ∧ (s.spawned = true ↔ s.launches = 1) := by
  have hi := reach_inv h
  unfold Inv at hi
  obtain ⟨h1, h2, _⟩ := hi
  refine ⟨h1, ?_⟩
  rw [h2]
  by_cases hb : s.spawned = true <;> simp [hb]

/-- After a child exists no step adds a launch: an ambiguous failure forbids
another launch until a fresh initialization. -/
theorem no_second_launch {s : St} (h : Reach s) (hsp : s.spawned = true) :
    ∀ t, Step s t → t.launches = s.launches := by
  intro t hst
  have hi := reach_inv h
  unfold Inv at hi
  cases hst <;> simp_all

/-- A latched failure is never followed by success. -/
theorem failure_is_final {s : St} (h : Reach s) (hf : s.failed = true) :
    ∀ t, Step s t → t.success = false := by
  intro t hst
  have hi := reach_inv h
  unfold Inv at hi
  cases hst <;> simp_all

/-- The committed state is reachable and exactly the published one. -/
theorem commit_publishes {s t : St} (h : Reach s) (hst : Step s t) (ht : t.success = true) :
    t.phase = Phase.done ∧ t.failed = false ∧ t.released = true ∧ t.releaseClean = true := by
  have hr := Reach.step h hst
  have hp := publication hr ht
  exact ⟨hp.1, hp.2.1, hp.2.2.2.2.2.2.2.1, hp.2.2.2.2.2.2.2.2⟩

#print axioms publication
#print axioms no_second_launch
#print axioms failure_is_final
#print axioms launches_le_one

end CursorProof
