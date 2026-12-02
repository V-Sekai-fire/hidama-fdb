import Hidama.FlowRV
import Hidama.RelEngine
/-!
# hidama — runnable engine witness DAG

Drives every FlowRV + RelEngine correctness node through the real `plausible`-backed
`PlausibleWitnessDag.resolve` ladder (the deterministic `#guard`s in the modules prove the same
outcomes at build time). Each node asserts a `found`/`provablyNone` outcome; a mismatch fails.
-/
open Hidama.WitnessDag PlausibleWitnessDag

/-- Run one node through `resolve`, print its trace, and check it against the asserted outcome. -/
def check {α} [Inhabited α] [Repr α] (n : Node α) : IO Unit := do
  let (_, _, trace) ← n.run
  IO.println s!"  {repr trace.outcome}  <-  {n.query} (resolved L{trace.level})"
  unless (trace.outcome == n.expect) do
    throw <| IO.userError s!"witness '{n.query}' resolved to {repr trace.outcome}, expected {repr n.expect}"

def main : IO Unit := do
  IO.println "FlowRV witnesses:"
  check Hidama.FlowRV.nodeReport376
  check Hidama.FlowRV.nodeReportSum
  check Hidama.FlowRV.nodeReportWrong
  check Hidama.FlowRV.nodeFault
  check Hidama.FlowRV.nodeByteRT
  check Hidama.FlowRV.nodeClaim
  check Hidama.FlowRV.nodeDenied
  check Hidama.FlowRV.nodeQuery
  check Hidama.FlowRV.nodeOtherClaim
  IO.println "RelEngine witnesses:"
  check Hidama.RelEngine.nodeHtml
  check Hidama.RelEngine.nodeCss
  check Hidama.RelEngine.nodeMjs
  check Hidama.RelEngine.nodeNoExt
  check Hidama.RelEngine.nodeUnknown
  IO.println "all engine witnesses resolved as asserted"
