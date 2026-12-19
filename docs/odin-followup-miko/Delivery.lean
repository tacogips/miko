-- Abstract contract after scope checking and decoding. Each field of a
-- snapshot has its own presence bit. A missing snapshot differs from zero.
namespace Delivery

structure Usage where
  input : Option UInt64
  output : Option UInt64
  cached : Option UInt64
  total : Option UInt64
  reasoning : Option UInt64
  window : Option UInt64

inductive Notice where
  | report (u : Usage)
  | terminal (success : Bool)
  | ignored

structure Stream where
  latest : Option Usage
  ended : Option Bool

def accept (s : Stream) (n : Notice) : Stream :=
  match s.ended, n with
  | none, .report u => {s with latest := some u}
  | none, .terminal b => {s with ended := some b}
  | _, _ => s

theorem replacement (old : Option Usage) (a b : Usage) :
    accept (accept ⟨old, none⟩ (.report a)) (.report b) = ⟨some b, none⟩ := rfl

theorem duplicate_snapshot (s : Stream) (u : Usage) :
    accept (accept s (.report u)) (.report u) = accept s (.report u) := by
  cases s with
  | mk _ e => cases e <;> rfl

theorem late_suffix (old : Option Usage) (b : Bool) (xs : List Notice) :
    xs.foldl accept (accept ⟨old, none⟩ (.terminal b)) = ⟨old, some b⟩ := by
  induction xs with
  | nil => rfl
  | cons n ns ih => exact ih

-- The nonfatal host decision after flushing a nonblank result. None is
-- unpublished. A return contains a verdict and at most one usage snapshot.
inductive Result where
  | cancelled
  | failed
  | success (u : Option Usage)

def commit (sent : Option Result) (s : Stream) (latched finalPoll : Bool) : Option Result :=
  match sent with
  | some r => some r
  | none =>
    if latched || finalPoll then some .cancelled
    else if s.ended == some true then some (.success s.latest)
    else some .failed

theorem flush_cancel (s : Stream) (latched : Bool) :
    commit none s latched true = some .cancelled := by
  cases latched <;> rfl

theorem publish_once (s t : Stream) (a b c d : Bool) :
    ∃ r, commit none s a b = some r ∧ commit (commit none s a b) t c d = some r := by
  by_cases h : s.ended = some true <;> cases a <;> cases b <;> simp [commit, h]

theorem success_uses_latest (u : Option Usage) :
    commit none ⟨u, some true⟩ false false = some (.success u) := rfl

end Delivery
