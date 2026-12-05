import Hidama.System.Takeover
/-!
# hidama — the `takeover-witnesses` executable

Runs the fenced-takeover witnesses and the takeover pin of `Hidama.System.Takeover` at the fixed
Plausible seed and reports the peak memory. It is a step of its own in CI, after `system-witnesses`, so the takeover search has
its own time budget.
-/
open Hidama.System in
def main : IO Unit := do
  IO.println s!"takeover witnesses (Plausible seed {plausibleSeed})"
  let keepsEpochVerdict ← checkSeeded scheduleInstances scheduleSize fun (s : Sched) =>
    !(keepsEpochConfig.run s.steps).splitBrain
  let green ← runDag [fencedTakeoverNode keepsEpochVerdict, takeoverPinsNode]
  IO.println s!"takeover witnesses peak memory {← peakMemory}"
  unless green do throw <| IO.userError "takeover witnesses are red"
  IO.println "all takeover witnesses resolved as asserted"
