namespace MikoLimits

inductive Access where
  | locked | readOnly | workspaceWrite | danger
  deriving DecidableEq

inductive Activity where
  | harmless | tool | unknown
  deriving DecidableEq

inductive Rule where
  | ignore | count | stop
  deriving DecidableEq

def activityRule (access : Access) (activity : Activity) (hasId : Bool) : Rule :=
  if activity = .harmless then .ignore
  else if access = .locked then .stop
  else if activity = .unknown ∧ hasId = false then .ignore
  else .count

theorem locked_stops (activity : Activity) (hasId : Bool)
    (h : activity ≠ .harmless) : activityRule .locked activity hasId = .stop := by
  simp [activityRule, h]

theorem harmless_ignored (access : Access) (hasId : Bool) :
    activityRule access .harmless hasId = .ignore := by
  simp [activityRule]

theorem known_tool_counted (access : Access) (hasId : Bool) (h : access ≠ .locked) :
    activityRule access .tool hasId = .count := by
  simp [activityRule, h]

inductive LimitError where
  | refused | unproven
  deriving DecidableEq

inductive Limit where
  | tools | sandbox | network | approval | folder

abbrev Limits := Limit → Bool

def empty (limits : Limits) : Bool :=
  !(limits .tools || limits .sandbox || limits .network || limits .approval || limits .folder)

-- The rule observes only whether each set is empty.
private def decideLimits (refusedEmpty unprovenEmpty accepted : Bool) : Option LimitError :=
  if !refusedEmpty then some .refused
  else if !unprovenEmpty && !accepted then some .unproven
  else none

def limitsError (refused unproven : Limits) (accepted : Bool) : Option LimitError :=
  decideLimits (empty refused) (empty unproven) accepted

theorem refused_never_accepted (refused unproven : Limits) (accepted : Bool)
    (h : empty refused = false) : limitsError refused unproven accepted = some .refused := by
  simp [limitsError, decideLimits, h]

private theorem decide_success (refusedEmpty unprovenEmpty accepted : Bool) :
    decideLimits refusedEmpty unprovenEmpty accepted = none ↔
    refusedEmpty = true ∧ (unprovenEmpty = true ∨ accepted = true) := by
  cases refusedEmpty <;> cases unprovenEmpty <;> cases accepted <;> decide

theorem success_iff (refused unproven : Limits) (accepted : Bool) :
    limitsError refused unproven accepted = none ↔
    empty refused = true ∧ (empty unproven = true ∨ accepted = true) :=
  decide_success (empty refused) (empty unproven) accepted

end MikoLimits
