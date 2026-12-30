// The state graph of driver.qnt is infinite: `events` and `denials` only count up.
// This harness keeps every action and stops a path after its third event or
// second denial, so Veil can visit every remaining state (raven.json).
module driver_bounded {
  import driver.* from "./driver"

  action step_bounded = all { s.events <= 2, s.denials <= 1, step }
}
