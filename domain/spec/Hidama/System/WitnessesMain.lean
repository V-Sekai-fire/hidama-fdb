import Hidama.System.Witnesses
/-!
# hidama — the `system-witnesses` executable

Runs the witness DAG of `Hidama.System.Witnesses` at the fixed Plausible seed, prints the release-reset
counterexample as a block for the fork's `lease_differential.cpp`, and reports the peak memory. The
DAG is a module of its own, so another witness executable can import it.
-/

open Hidama.System in
def main : IO Unit := do
  IO.println s!"system witnesses (Plausible seed {plausibleSeed})"
  let fencelessVerdict ← checkSeeded scheduleInstances scheduleSize (safeUnder fencelessConfig)
  let resettingVerdict ← checkSeeded scheduleInstances scheduleSize (safeUnder resettingConfig)
  let countingVerdict ← checkSeeded scheduleInstances scheduleSize (safeUnder countingConfig)
  let replayVerdict ← checkSeeded scheduleInstances scheduleSize (safeUnder replayConfig)
  let todayVerdict ← checkSeeded scheduleInstances scheduleSize (safeUnder netphysdTodayConfig)
  let anyAttemptVerdict ← checkSeeded scheduleInstances scheduleSize fun (s : Sched) =>
    !(anyAttemptConfig.run s.steps).falseBelief
  let green ← runDag [guardedCommitNode, leaseGoldNode,
    atMostOneWriterNode fencelessVerdict resettingVerdict countingVerdict, noFalseFenceNode replayVerdict,
    appliedMatchesLogNode todayVerdict anyAttemptVerdict, pinnedNode]
  match resettingVerdict with
  | .counterexample shown _ =>
    match Sched.parse shown with
    | some found =>
      IO.println "release-reset counterexample as a lease_differential.cpp block:"
      IO.println (forkReplay found.steps)
    | none => pure ()
  | _ => pure ()
  IO.println s!"system witnesses peak memory {← peakMemory}"
  unless green do throw <| IO.userError "system witnesses are red"
  IO.println "all system witnesses resolved as asserted"
