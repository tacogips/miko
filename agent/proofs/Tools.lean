namespace MikoTools

/-- One reported tool: its ID and whether its end was accounted. -/
structure Entry where
  id : Nat
  closed : Bool

structure Ledger where
  entries : List Entry := []
  started : Nat := 0
  finished : Nat := 0
  failed : Nat := 0

def limit : Nat := 4096

def known (l : Ledger) (id : Nat) : Bool := l.entries.any (fun e => e.id == id)

def openId (l : Ledger) (id : Nat) : Bool := l.entries.any (fun e => e.id == id && !e.closed)

def close (id : Nat) (es : List Entry) : List Entry :=
  es.map (fun e => if e.id == id then { e with closed := true } else e)

def start (l : Ledger) (id : Nat) : Ledger :=
  if known l id then l
  else if l.entries.length ≥ limit then l
  else { l with entries := ⟨id, false⟩ :: l.entries, started := l.started + 1 }

def count (l : Ledger) (ok : Bool) : Ledger :=
  if ok then { l with finished := l.finished + 1 } else { l with failed := l.failed + 1 }

def finish (l : Ledger) (id : Nat) (ok : Bool) : Ledger :=
  if known l id then
    if openId l id then count { l with entries := close id l.entries } ok else l
  else if l.entries.length ≥ limit then l
  else count { l with entries := ⟨id, true⟩ :: l.entries, started := l.started + 1 } ok

def closedCount (es : List Entry) : Nat := es.countP (fun e => e.closed)

/-- Counters are exactly the ledger contents, within the entry limit. -/
def Inv (l : Ledger) : Prop :=
  l.started = l.entries.length ∧ l.entries.length ≤ limit ∧
  l.finished + l.failed ≤ closedCount l.entries

theorem close_length (id : Nat) (es : List Entry) : (close id es).length = es.length := by
  simp [close]

theorem closedCount_cons (e : Entry) (es : List Entry) :
    closedCount (e :: es) = closedCount es + (if e.closed then 1 else 0) := by
  simp [closedCount, List.countP_cons]

theorem close_cons (id : Nat) (e : Entry) (es : List Entry) :
    close id (e :: es) =
      (if e.id == id then { e with closed := true } else e) :: close id es := rfl

theorem close_mono (id : Nat) (es : List Entry) :
    closedCount es ≤ closedCount (close id es) := by
  induction es with
  | nil => simp [close, closedCount]
  | cons e es ih =>
    rw [close_cons, closedCount_cons, closedCount_cons]
    cases hi : (e.id == id) <;> cases hc : e.closed <;> simp [hc] <;> omega

theorem close_strict (id : Nat) (es : List Entry)
    (h : es.any (fun e => e.id == id && !e.closed) = true) :
    closedCount es + 1 ≤ closedCount (close id es) := by
  induction es with
  | nil => simp at h
  | cons e es ih =>
    have m := close_mono id es
    rw [close_cons, closedCount_cons, closedCount_cons]
    rw [List.any_cons] at h
    cases hi : (e.id == id) <;> cases hc : e.closed <;> simp only [hi, hc] at h ⊢ <;>
      first
        | (have r := ih (by simpa using h); simp [hc]; omega)
        | (simp; omega)

theorem init_inv : Inv {} := by simp [Inv, closedCount]

theorem start_inv (l : Ledger) (id : Nat) (h : Inv l) : Inv (start l id) := by
  obtain ⟨a, b, c⟩ := h
  unfold start
  split
  · exact ⟨a, b, c⟩
  · split
    · exact ⟨a, b, c⟩
    · refine ⟨by simp [a], by simp; omega, ?_⟩
      simpa [closedCount, List.countP_cons] using c

theorem finish_inv (l : Ledger) (id : Nat) (ok : Bool) (h : Inv l) : Inv (finish l id ok) := by
  obtain ⟨a, b, c⟩ := h
  unfold finish
  split
  · split
    · rename_i ho
      have s := close_strict id l.entries ho
      have n := close_length id l.entries
      cases ok <;> simp only [count, Inv] <;>
        refine ⟨by simp [n, a], by simp [n, b], by simp; omega⟩
    · exact ⟨a, b, c⟩
  · split
    · exact ⟨a, b, c⟩
    · cases ok <;> simp only [count, Inv, closedCount] at * <;>
        refine ⟨by simp [a], by simp; omega, by simp; omega⟩

/-- finished and failed never exceed started, and no counter exceeds the limit. -/
theorem counts_bounded (l : Ledger) (h : Inv l) :
    l.finished + l.failed ≤ l.started ∧ l.started ≤ limit := by
  obtain ⟨a, b, c⟩ := h
  have : closedCount l.entries ≤ l.entries.length := List.countP_le_length
  omega

/-- A repeated start changes nothing. -/
theorem start_known (l : Ledger) (id : Nat) (h : known l id = true) : start l id = l := by
  simp [start, h]

/-- A repeated end changes nothing. -/
theorem finish_closed (l : Ledger) (id : Nat) (ok : Bool)
    (h : known l id = true) (c : openId l id = false) : finish l id ok = l := by
  simp [finish, h, c]

end MikoTools
