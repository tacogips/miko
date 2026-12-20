namespace Acp

-- These definitions describe the scalar contract of record_write and
-- unknown_outcome. The production implementation is checked separately.
def writeExposure (exposed positive : Bool) : Bool := exposed || positive
def unknownOutcome (exposed terminal : Bool) : Bool := exposed && !terminal
def retryAllowed (unknown : Bool) : Bool := !unknown

theorem positive_write_exposes (exposed : Bool) :
    writeExposure exposed true = true := by
  cases exposed <;> decide

theorem exposure_latches (positive : Bool) :
    writeExposure true positive = true := by
  cases positive <;> decide

theorem unresolved_exposure_forbids_retry :
    retryAllowed (unknownOutcome true false) = false := by decide

theorem write_then_unresolved_forbids_retry (exposed : Bool) :
    retryAllowed (unknownOutcome (writeExposure exposed true) false) = false := by
  cases exposed <;> decide

theorem exposure_retry_cases (exposed positive terminal : Bool) :
    retryAllowed (unknownOutcome (writeExposure exposed positive) terminal) =
      (!(exposed || positive) || terminal) := by
  cases exposed <;> cases positive <;> cases terminal <;> decide

#print axioms positive_write_exposes
#print axioms exposure_latches
#print axioms unresolved_exposure_forbids_retry
#print axioms write_then_unresolved_forbids_retry
#print axioms exposure_retry_cases
end Acp

namespace Acp
-- An unresolved positive write forbids retry even if exposure was already set.
theorem unresolved_positive_write_no_retry (exposed : Bool) :
    retryAllowed (unknownOutcome (writeExposure exposed true) false) = false := by
  cases exposed <;> decide
#print axioms unresolved_positive_write_no_retry

-- Scalar contract of may_write_prompt and record_selection. A profile that
-- requires selection exposes prompt bytes only after an acknowledgement.
def mayWrite (required selected refused : Bool) : Bool := !required || (selected && !refused)
def exposureAfterWrite (required selected refused exposed positive : Bool) : Bool :=
  exposed || (positive && mayWrite required selected refused)
def selectionOutcome (ack : Bool) : Bool × Bool := (ack, !ack)  -- (selected, refused)

theorem no_exposure_before_selection (refused : Bool) :
    exposureAfterWrite true false refused false true = false := by
  cases refused <;> decide

theorem refusal_forbids_exposure (exposed : Bool) :
    exposed = false → exposureAfterWrite true false true exposed true = false := by
  intro h; subst h; decide

theorem acknowledged_selection_permits_write :
    mayWrite true (selectionOutcome true).1 (selectionOutcome true).2 = true := by decide

theorem refused_selection_forbids_write :
    mayWrite true (selectionOutcome false).1 (selectionOutcome false).2 = false := by decide

theorem selection_cases (required selected refused : Bool) :
    mayWrite required selected refused = (!required || (selected && !refused)) := rfl

#print axioms no_exposure_before_selection
#print axioms refusal_forbids_exposure
#print axioms acknowledged_selection_permits_write
#print axioms refused_selection_forbids_write
#print axioms selection_cases
end Acp
