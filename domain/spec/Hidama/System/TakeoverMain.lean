import Hidama.System.MissCount
/-!
# hidama — the `takeover-witnesses` executable

Runs the witnesses of the minimal cluster's mechanisms at the fixed Plausible seed: the fenced
takeover and its pin (`Hidama.System.Takeover`), the speculative chain and its pin
(`Hidama.System.Chain`), client inputs (`Hidama.System.Inputs`), then the miss count and its pin
(`Hidama.System.MissCount`), and reports the peak memory. It
is a step of its own in CI, after `system-witnesses`, so these searches have their own time budget.
-/
open Hidama.System in
def main : IO Unit := do
  IO.println s!"takeover witnesses (Plausible seed {plausibleSeed})"
  let keepsEpochVerdict ← checkSeeded scheduleInstances scheduleSize fun (s : Sched) =>
    !(keepsEpochConfig.run s.steps).splitBrain
  let restagedVerdict ← checkSeeded scheduleInstances scheduleSize fun (s : Sched) =>
    !(restagingConfig.run s.steps).restaged
  let countsFailedVerdict ← checkSeeded scheduleInstances scheduleSize fun (s : Sched) =>
    !(countsFailedReadsConfig.run s.steps).earlyTakeover
  let green ← runDag [fencedTakeoverNode keepsEpochVerdict, takeoverPinsNode, speculativeChainNode restagedVerdict,
    chainPinsNode, clientInputsNode, inputPinsNode, missCountNode countsFailedVerdict,
    missCountPinsNode]
  IO.println s!"takeover witnesses peak memory {← peakMemory}"
  unless green do throw <| IO.userError "takeover witnesses are red"
  IO.println "all takeover witnesses resolved as asserted"
