-- Settlement invariants of one HTTP turn (httpturn/settle.odin, settle_step).
--
-- Scope: the pure decision function over input traces. `step` mirrors
-- settle_step case for case. The Odin source is compared with these
-- definitions by httpturn/settle_test.odin (exhaustive depth bounded check)
-- and by the Quint replay in httpturn/replay. The Lean state omits nothing
-- that an invariant mentions. `retryable` is the constant false in Odin and
-- never assigned, so "no retry" is stated as the single send bound.
-- Assumptions: inputs are delivered one at a time to `step`, which the driver
-- guarantees by routing every admission, frame and host signal through it.
-- Nothing here speaks for parsing, I/O, scheduling or the allocator.
-- No `sorry`, no admits, no added axioms; core Lean only.

namespace HttpTurn

inductive Phase where
  | idle | sent | body | evidence | success | failed
  deriving DecidableEq

inductive Fault where
  | none | admission | status | protocol | late | duplicate | missing
  | provider | transport | cancelled | expired | revoked | sink
  deriving DecidableEq

inductive Inp where
  | admit | reject | head | badStatus | delta | usage | terminal | trailer
  | badFrame | providerError | eof | fail | cancel | expire | revoke | sinkStop
  deriving DecidableEq

structure S where
  phase : Phase
  fault : Fault
  sends : Nat
  head : Bool
  evidence : Bool
  trailer : Bool
  emits : Nat
  stopped : Bool
  unknown : Bool
  status : Nat

def init : S :=
  { phase := .idle, fault := .none, sends := 0, head := false, evidence := false,
    trailer := false, emits := 0, stopped := false, unknown := false, status := 0 }

def settled (s : S) : Bool :=
  match s.phase with
  | .success => true
  | .failed => true
  | _ => false

def fail (s : S) (f : Fault) (w : Bool) : S :=
  { s with phase := .failed, fault := f, stopped := true,
           unknown := decide (0 < s.sends) && (w || s.head) }

def core (s : S) (i : Inp) (w : Bool) (st : Nat) : S :=
  match i with
  | .admit =>
    match s.phase with
    | .idle => { s with phase := .sent, sends := 1 }
    | _ => fail s .protocol w
  | .reject =>
    match s.phase with
    | .idle => fail s .admission w
    | _ => fail s .protocol w
  | .head =>
    match s.phase with
    | .sent => { s with phase := .body, head := true, status := st }
    | _ => fail s .protocol w
  | .badStatus =>
    match s.phase with
    | .sent => { fail { s with head := true, status := st } .status false with unknown := false }
    | _ => fail s .protocol w
  | .delta =>
    match s.phase with
    | .body => { s with emits := s.emits + 1 }
    | .evidence => fail s .late w
    | _ => fail s .protocol w
  | .usage =>
    match s.phase with
    | .body => { s with emits := s.emits + 1 }
    | .evidence => if s.trailer then fail s .late w else { s with emits := s.emits + 1 }
    | _ => fail s .protocol w
  | .terminal =>
    match s.phase with
    | .body => { s with phase := .evidence, evidence := true }
    | .evidence => fail s .duplicate w
    | _ => fail s .protocol w
  | .trailer =>
    match s.phase with
    | .evidence => if s.trailer then fail s .duplicate w else { s with trailer := true }
    | _ => fail s .protocol w
  | .badFrame => fail s .protocol w
  | .providerError => fail s .provider w
  | .eof =>
    match s.phase with
    | .evidence => { s with phase := .success }
    | .body => fail s .missing w
    | .sent => fail s .missing w
    | _ => fail s .protocol w
  | .fail => fail s .transport w
  | .cancel => fail s .cancelled w
  | .expire => fail s .expired w
  | .revoke => fail s .revoked w
  | .sinkStop => fail s .sink w

/-- One settlement step. Settled states absorb every input. -/
def step (s : S) (i : Inp) (w : Bool) (st : Nat) : S :=
  if settled s = true then s else core s i w st

abbrev Ev := Inp × Bool × Nat

def run (s : S) : List Ev → S
  | [] => s
  | e :: es => run (step s e.1 e.2.1 e.2.2) es

/-- The reachable-state invariant. -/
def Inv (s : S) : Prop :=
  s.sends ≤ 1 ∧
  (s.phase = .idle → s.sends = 0) ∧
  (s.phase = .sent → s.sends = 1 ∧ s.head = false ∧ s.evidence = false) ∧
  (s.phase = .body → s.sends = 1 ∧ s.head = true ∧ s.evidence = false) ∧
  (s.phase = .evidence → s.sends = 1 ∧ s.head = true ∧ s.evidence = true) ∧
  (s.phase = .success → s.sends = 1 ∧ s.head = true ∧ s.evidence = true ∧
      s.fault = .none ∧ s.stopped = false ∧ s.unknown = false) ∧
  (s.phase = .failed → s.fault ≠ .none ∧ s.stopped = true) ∧
  (s.phase ≠ .failed → s.fault = .none ∧ s.stopped = false ∧ s.unknown = false) ∧
  (s.head = true → s.sends = 1) ∧
  (s.evidence = true → s.head = true) ∧
  (s.trailer = true → s.evidence = true) ∧
  (s.sends = 0 → s.unknown = false) ∧
  (s.fault = .status → s.unknown = false)

theorem inv_init : Inv init := by
  simp [Inv, init]

theorem inv_step (s : S) (h : Inv s) (i : Inp) (w : Bool) (st : Nat) :
    Inv (step s i w st) := by
  rcases s with ⟨ph, f, sd, hd, ev, tr, em, stp, unk, stt⟩
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13⟩ := h
  cases ph <;> cases i <;> cases tr <;> cases hd <;> cases ev <;>
    simp_all [step, core, fail, settled, Inv] <;> try omega

theorem inv_run (s : S) (h : Inv s) (es : List Ev) : Inv (run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (inv_step s h e.1 e.2.1 e.2.2)

theorem inv_reachable (es : List Ev) : Inv (run init es) :=
  inv_run init inv_init es

/-- Settled states absorb every later input unchanged. -/
theorem absorb (s : S) (h : settled s = true) (i : Inp) (w : Bool) (st : Nat) :
    step s i w st = s := by
  simp [step, h]

theorem absorb_run (s : S) (h : settled s = true) (es : List Ev) : run s es = s := by
  induction es with
  | nil => rfl
  | cons e es ih => simp [run, absorb s h, ih]

/-- No later input changes a settled turn, so the first failure is latched and
no event is delivered after settlement. -/
theorem failure_latched (es : List Ev) (h : (run init es).phase = .failed)
    (more : List Ev) : run init (es ++ more) = run init es := by
  have hs : settled (run init es) = true := by simp [settled, h]
  have : ∀ (s : S) (a b : List Ev), run s (a ++ b) = run (run s a) b := by
    intro s a
    induction a generalizing s with
    | nil => intro b; rfl
    | cons e a ih => intro b; exact ih _ b
  rw [this, absorb_run _ hs]

theorem success_latched (es : List Ev) (h : (run init es).phase = .success)
    (more : List Ev) : run init (es ++ more) = run init es := by
  have hs : settled (run init es) = true := by simp [settled, h]
  have : ∀ (s : S) (a b : List Ev), run s (a ++ b) = run (run s a) b := by
    intro s a
    induction a generalizing s with
    | nil => intro b; rfl
    | cons e a ih => intro b; exact ih _ b
  rw [this, absorb_run _ hs]

/-- At most one send in any trace, so nothing is ever retried. -/
theorem single_send (es : List Ev) : (run init es).sends ≤ 1 :=
  (inv_reachable es).1

/-- Success needs one send, an accepted head, terminal evidence, no fault and
no uncertainty. -/
theorem success_implies (es : List Ev) (h : (run init es).phase = .success) :
    (run init es).sends = 1 ∧ (run init es).head = true ∧ (run init es).evidence = true ∧
    (run init es).fault = .none ∧ (run init es).stopped = false ∧
    (run init es).unknown = false :=
  (inv_reachable es).2.2.2.2.2.1 h

/-- A failed turn carries a fault and stops delivery. -/
theorem failed_implies (es : List Ev) (h : (run init es).phase = .failed) :
    (run init es).fault ≠ .none ∧ (run init es).stopped = true :=
  (inv_reachable es).2.2.2.2.2.2.1 h

/-- A turn that has not failed has no fault, no stop and no uncertainty. -/
theorem live_implies (es : List Ev) (h : (run init es).phase ≠ .failed) :
    (run init es).fault = .none ∧ (run init es).stopped = false ∧
    (run init es).unknown = false :=
  (inv_reachable es).2.2.2.2.2.2.2.1 h

/-- Nothing sent means nothing uncertain. -/
theorem unsent_is_known (es : List Ev) (h : (run init es).sends = 0) :
    (run init es).unknown = false :=
  (inv_reachable es).2.2.2.2.2.2.2.2.2.2.2.1 h

/-- A refused status is a known refusal. -/
theorem status_is_known (es : List Ev) (h : (run init es).fault = .status) :
    (run init es).unknown = false :=
  (inv_reachable es).2.2.2.2.2.2.2.2.2.2.2.2 h

/-- Evidence needs an accepted head and a trailer needs evidence. -/
theorem evidence_needs_head (es : List Ev) (h : (run init es).evidence = true) :
    (run init es).head = true :=
  (inv_reachable es).2.2.2.2.2.2.2.2.2.1 h

theorem trailer_needs_evidence (es : List Ev) (h : (run init es).trailer = true) :
    (run init es).evidence = true :=
  (inv_reachable es).2.2.2.2.2.2.2.2.2.2.1 h

/-- Content never arrives after settlement. -/
theorem no_events_after_settle (es : List Ev) (h : settled (run init es) = true)
    (i : Inp) (w : Bool) (st : Nat) :
    (step (run init es) i w st).emits = (run init es).emits := by
  rw [absorb _ h]

-- Reachability witnesses.

def ev (i : Inp) : Ev := (i, false, 0)

example : (run init [ev .admit, ev .head, ev .delta, ev .terminal, ev .eof]).phase = .success := by
  decide

example : (run init [ev .admit, ev .head, ev .terminal, ev .trailer, ev .usage, ev .eof]).fault = .late := by
  decide

example : (run init [ev .admit, ev .head, ev .terminal, ev .trailer, ev .trailer]).fault = .duplicate := by
  decide

example : (run init [ev .admit, ev .head, ev .terminal, ev .terminal]).fault = .duplicate := by
  decide

example : (run init [ev .admit, ev .head, ev .eof]).fault = .missing := by
  decide

example : (run init [ev .reject]).fault = .admission := by
  decide

example : (run init [ev .reject]).unknown = false := by
  decide

example : (run init [ev .admit, (.badStatus, true, 429)]).unknown = false := by
  decide

example : (run init [ev .admit, (.badStatus, true, 429)]).status = 429 := by
  decide

example : (run init [ev .admit, (.fail, true, 0)]).unknown = true := by
  decide

example : (run init [ev .admit, (.fail, false, 0)]).unknown = false := by
  decide

-- A stop after terminal evidence still fails the turn, with the head known.
example : (run init [ev .admit, ev .head, ev .terminal, ev .cancel]).unknown = true := by
  decide

example : (run init [ev .admit, ev .admit]).fault = .protocol := by
  decide

end HttpTurn
