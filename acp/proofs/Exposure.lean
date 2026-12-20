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
end Acp
