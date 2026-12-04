import PlausibleWitnessDag
/-!
# hidama — witness-DAG glue over `plausible-witness-dag`

The engine specs (`Hidama.FlowRV`, `Hidama.RelEngine`) state each correctness-bearing
behaviour as a node in a witness DAG: a deterministic walk at an escalating budget, a
`plausible`-facing candidate predicate, and the `Outcome` the node must resolve to. The
vendored driver owns the ladder, the `Fin`-bounded `plausible` certification, and the
trace; this module adds the two things the hidama CI build needs on top of it.

`resolveDet` is a kernel-reducible twin of `PlausibleWitnessDag.resolve`: `resolve`
discards its `certify` result (resolution is driven entirely by the deterministic
`Readback`), so dropping the IO `plausible` step leaves the outcome unchanged. That lets a
`#guard` certify a node's outcome at elaboration time, which `resolve` (being `IO` and
random-seeded) cannot. The `engine-witnesses` executable runs the real `resolve`, so the
`plausible` ladder is genuinely exercised when run; both agree by construction.
-/
namespace Hidama.WitnessDag

open PlausibleWitnessDag

/-- Structural equality on the driver's `Outcome` (it derives `DecidableEq`, not `BEq`). -/
instance : BEq Outcome where
  beq
    | .found a, .found b => a == b
    | .provablyNone, .provablyNone => true
    | .budgetHit, .budgetHit => true
    | _, _ => false

/-- A witness-DAG node: a named behaviour, its deterministic walk, the candidate predicate
    handed to `plausible`, and the outcome the node asserts (a `found k`, or `provablyNone`
    for a planted-false control). -/
structure Node (α : Type) [Inhabited α] where
  query     : String
  readback  : Nat → Readback α
  candidate : Level → Nat → Bool
  levels    : Array Level := ladder
  expect    : Outcome

/-- Deterministic twin of `resolve`: escalate the ladder until the walk resolves. Identical
    to `resolve` modulo the discarded IO `certify`. -/
def resolveDet {α : Type} [Inhabited α] (readback : Nat → Readback α)
    (levels : Array Level) : Outcome := Id.run do
  let mut outcome : Outcome := .provablyNone
  let mut resolved := false
  for lvl in levels do
    if ¬ resolved then
      let rb := readback lvl.walkSteps
      if rb.found then outcome := .found rb.witnessIdx; resolved := true
      else if ¬ rb.budgetHit then outcome := .provablyNone; resolved := true
      else outcome := .budgetHit
  pure outcome

/-- A node holds iff its deterministic resolution matches the asserted outcome. -/
def Node.holds {α} [Inhabited α] (n : Node α) : Bool :=
  resolveDet n.readback n.levels == n.expect

/-- Run a node through the real `plausible`-backed driver (used by the executable). -/
def Node.run {α} [Inhabited α] (n : Node α) : IO (α × Nat × TraceEntry) :=
  resolve n.query n.candidate n.readback n.levels

/-- Planted-false controls for the candidate check: in each, the candidate predicate contradicts the
    readback. A runner that accepts either one checks nothing beyond the readback. -/
def plantedNoneWithCandidate : Node Nat :=
  { query := "planted: readback finds none, candidate admits 3",
    readback := fun _ => { value := 0, found := false, budgetHit := false },
    candidate := fun _ index => index == 3, expect := .provablyNone }

def plantedWitnessRejected : Node Nat :=
  { query := "planted: readback finds 5, candidate rejects it",
    readback := fun _ => { value := 5, found := true, witnessIdx := 5, budgetHit := false },
    candidate := fun _ _ => false, expect := .found 5 }

def plantedControls : List (Node Nat) := [plantedNoneWithCandidate, plantedWitnessRejected]

/-- Fails unless `Node.run` rejects every planted control. -/
def checkPlantedControls : IO Unit := do
  for node in plantedControls do
    match ← node.run.toBaseIO with
    | .error _ => IO.println s!"  rejected  <-  {node.query}"
    | .ok _ => throw <| IO.userError s!"planted control '{node.query}' was accepted"

end Hidama.WitnessDag
