import Hidama.System.LeaseGold
import Hidama.System.Boundary
import Hidama.FlowRVSmp
import Std.Data.HashSet
/-!
# hidama — the island lease under a fault schedule

Nodes run the lease rules against one store through the guarded-commit write form. A run is a pure
function of the configuration (rules and seed data) and the schedule: a list of steps the scheduler
chose. The faults stay at the boundary — crash, partition (cut and heal), drop, and `commitUnknown` —
because FDB's serializable commit is trusted as the consensus. Reorder and delay are the scheduler's
choice of which pending event to deliver.

A node ticks its own clock, refreshes its view when it has none, and lets the node rules pick a
request: commit while it holds the lease, claim when the lease is free, expired or absent. `begin`
runs on the live store at the tick; the commit is a separate event, so other commits interleave and
the read set is validated for real. A reply that never arrives, or arrives after the node gave up
waiting, leaves the node to time out and act on a stale view — the stale writes the fence must stop.

Properties: `atMostOneWriter` (no two distinct nodes commit a tick under one island epoch),
`noUnknownCountedAsSuccess` (a node only believes commits that happened), and the history gold
(`historyAgrees`). `breadthFirst` explores a small scope exhaustively, deduplicated by state digest.
-/
namespace Hidama.System

open Hidama.Storage (Store Txn)
open Hidama.RelEngine (Fact Rule Db)
open Hidama.IslandLease (Record)
open Hidama.FlowRVSmp (fnvOff fnvB fnvW)

/-- A committed tick: who wrote it, under which stored epoch, and the tick it produced. -/
structure LogEntry where
  island : Nat
  writer : Nat
  epoch  : Nat
  tick   : Nat
  deriving Repr, DecidableEq

structure NodeState where
  id       : Nat
  up       : Bool := true
  cut      : Bool := false
  now      : Nat := 0
  view     : List Fact := []
  waiting  : Bool := false
  waited   : Nat := 0
  sequence : Nat := 0
  believed : List LogEntry := []

structure SimConfig where
  program       : Program
  decisionRules : List Rule := nodeRules
  nodeCount     : Nat := 2
  island        : Nat := 0
  ttl           : Nat := 2
  timeoutTicks  : Nat := 2

/-- Clocks stop where the seed's tick order ends, so `plus(now, ttl)` always has an answer. -/
def SimConfig.clockLimit (cfg : SimConfig) : Nat := leaseHorizon - cfg.ttl

structure SimState where
  store   : Store
  nodes   : List NodeState
  pending : List Event := []
  log     : List LogEntry := []
  history : List (List Fact × Bool) := []
  errors  : List String := []

inductive Step where
  | tick (node : Nat)
  | deliver (index : Nat)
  | drop (index : Nat)
  | crash (node : Nat)
  | recover (node : Nat)
  | cut (node : Nat)
  | heal (node : Nat)
  | unknown (index : Nat) (applied : Bool)
  | release (node : Nat)
  deriving Repr, DecidableEq, Inhabited

namespace SimState
def node (s : SimState) (index : Nat) : NodeState := s.nodes.getD index { id := index + 1 }
def setNode (s : SimState) (index : Nat) (updated : NodeState) : SimState :=
  { s with nodes := s.nodes.set index updated }
def addError (s : SimState) (query : String) : SimState := { s with errors := s.errors ++ [query] }
end SimState

def SimConfig.freeRecord (cfg : SimConfig) : Record :=
  { lease := { island := cfg.island, owner := 0, epoch := 0, expiry := 0 }, tick := 0 }

def SimConfig.initial (cfg : SimConfig) : SimState :=
  { store := storeOfFacts leaseSchema (freeIsland (toString cfg.island)),
    nodes := (List.range cfg.nodeCount).map fun index => { id := index + 1 } }

/-! ## Steps -/

/-- Not written yet: every step leaves the state unchanged. -/
def SimState.step (_cfg : SimConfig) (s : SimState) (_step : Step) : SimState := s

def SimConfig.run (cfg : SimConfig) (steps : List Step) : SimState :=
  steps.foldl (SimState.step cfg) cfg.initial

/-! ## Properties -/

def atMostOneWriter (log : List LogEntry) : Bool :=
  log.all fun a => log.all fun b => a.island != b.island || a.epoch != b.epoch || a.writer == b.writer

def noUnknownCountedAsSuccess (s : SimState) : Bool :=
  s.nodes.all fun node => node.believed.all s.log.contains

def SimState.safe (s : SimState) : Bool :=
  s.errors.isEmpty && atMostOneWriter s.log && noUnknownCountedAsSuccess s

/-- The planted-false controls must break the writer property itself, with no evaluation error. -/
def SimState.splitBrain (s : SimState) : Bool := s.errors.isEmpty && !atMostOneWriter s.log

def SimConfig.historyGold (cfg : SimConfig) (s : SimState) : Bool :=
  s.errors.isEmpty && historyAgrees cfg.freeRecord s.history s.store

def SimState.writers (s : SimState) : List Nat := (s.log.map (·.writer)).eraseDups

/-! ## Digest, harness, seeded schedules -/

def digestNat (acc : UInt64) (n : Nat) : UInt64 := fnvW acc n.toUInt64
def digestBool (acc : UInt64) (b : Bool) : UInt64 := fnvB acc (if b then 1 else 0)
def digestBytes (acc : UInt64) (bytes : List UInt8) : UInt64 := bytes.foldl fnvB (digestNat acc bytes.length)
def digestText (acc : UInt64) (text : String) : UInt64 := digestBytes acc text.toUTF8.toList
def digestFacts (acc : UInt64) (facts : List Fact) : UInt64 :=
  facts.foldl (fun a f => f.args.foldl digestText (digestText a f.rel)) (digestNat acc facts.length)
def digestStore (acc : UInt64) (store : Store) : UInt64 :=
  store.foldl (fun a kv => digestBytes (digestBytes a kv.1) kv.2) (digestNat acc store.length)
def digestLog (acc : UInt64) (entries : List LogEntry) : UInt64 :=
  entries.foldl (fun a e => digestNat (digestNat (digestNat (digestNat a e.island) e.writer) e.epoch) e.tick)
    (digestNat acc entries.length)
def digestNode (acc : UInt64) (n : NodeState) : UInt64 :=
  let a := digestBool (digestBool (digestBool (digestNat (digestNat acc n.id) n.now) n.up) n.cut) n.waiting
  digestLog (digestFacts (digestNat (digestNat a n.waited) n.sequence) n.view) n.believed
def digestEvent (acc : UInt64) : Event → UInt64
  | .completion source sequence request txn =>
    let a := digestFacts (digestNat (digestNat (fnvB acc 1) source) sequence) request
    let a := txn.overlay.foldl (fun b entry => match entry.2 with
      | some value => digestBytes (digestBytes (fnvB b 1) entry.1) value
      | none => digestBytes (fnvB b 0) entry.1) (digestStore a txn.base)
    txn.readSet.foldl digestBytes a
  | .reply destination sequence request outcome view =>
    let a := digestFacts (digestNat (digestNat (fnvB acc 2) destination) sequence) request
    let code : UInt8 := match outcome with
      | .committed => 0
      | .conflict => 1
      | .unknown => 2
    digestFacts (fnvB a code) view

def SimState.digest (s : SimState) : UInt64 :=
  let a := s.nodes.foldl digestNode (digestStore fnvOff s.store)
  digestNat (digestLog (s.pending.foldl digestEvent (digestNat a s.pending.length)) s.log) s.errors.length

/-- A configuration and the schedule it runs under (the `FlowRVSmp.Harness` pattern). -/
structure Harness where
  config   : SimConfig
  schedule : List Step

def Harness.run (h : Harness) : SimState := h.config.run h.schedule
def Harness.digest (h : Harness) : UInt64 := h.run.digest
/-- The run is a pure function of (configuration, schedule): two runs give one digest. -/
def Harness.deterministic (h : Harness) : Bool := h.run.digest == h.run.digest

/-- One weight table drives the Plausible generator and the seeded corpus alike. -/
def stepKinds : List (Nat × (Nat → Step)) := [
  (30, fun a => .tick (a % 2)),
  (40, fun a => .deliver (a % 4)),
  (4, fun a => .drop (a % 4)),
  (3, fun a => .crash (a % 2)),
  (3, fun a => .recover (a % 2)),
  (3, fun a => .cut (a % 2)),
  (3, fun a => .heal (a % 2)),
  (4, fun a => .unknown (a % 4) (a / 4 % 2 == 0)),
  (5, fun a => .release (a % 2)) ]

def stepWeightTotal : Nat := (stepKinds.map (·.1)).sum

def pickStep (roll argument : Nat) : List (Nat × (Nat → Step)) → Step
  | [] => .tick 0
  | (weight, make) :: rest => if roll < weight then make argument else pickStep (roll - weight) argument rest

/-- Draws from the `FlowRV` LCG, high bits only: the low bits of a power-of-two LCG have short
    periods (bit 0 alternates). -/
def lcgDraws (count : Nat) (seed : UInt64) : List Nat :=
  (Hidama.FlowRV.lcgStream count seed).map fun (word : UInt64) => (word >>> (24 : UInt64)).toNat

def seededSchedule (length : Nat) (seed : UInt64) : List Step :=
  (lcgDraws length seed).map fun draw => pickStep (draw / 16 % stepWeightTotal) (draw % 16) stepKinds

/-! ## Small-scope exhaustive search -/

structure Budget where
  ticks    : Nat
  drops    : Nat
  crashes  : Nat
  cuts     : Nat
  unknowns : Nat
  releases : Nat
  deriving Repr, DecidableEq

def Budget.digestInto (b : Budget) (acc : UInt64) : UInt64 :=
  [b.ticks, b.drops, b.crashes, b.cuts, b.unknowns, b.releases].foldl digestNat acc

/-- The steps worth taking from a state, each with the budget left after it. -/
def enabledSteps (cfg : SimConfig) (s : SimState) (b : Budget) : List (Step × Budget) :=
  let nodes := List.range cfg.nodeCount
  let events := List.range s.pending.length
  let completions := events.filter fun k => (s.pending[k]?.map Event.isCompletion).getD false
  (if b.ticks > 0 then nodes.map fun n => (Step.tick n, { b with ticks := b.ticks - 1 }) else []) ++
  events.map (fun k => (Step.deliver k, b)) ++
  (if b.drops > 0 then events.map fun k => (Step.drop k, { b with drops := b.drops - 1 }) else []) ++
  (if b.unknowns > 0 then
    completions.flatMap fun k => [true, false].map fun applied =>
      (Step.unknown k applied, { b with unknowns := b.unknowns - 1 }) else []) ++
  nodes.flatMap (fun n =>
    let node := s.node n
    (if node.up && b.crashes > 0 then [(Step.crash n, { b with crashes := b.crashes - 1 })] else []) ++
    (if !node.up then [(Step.recover n, b)] else []) ++
    (if !node.cut && b.cuts > 0 then [(Step.cut n, { b with cuts := b.cuts - 1 })] else []) ++
    (if node.cut then [(Step.heal n, b)] else []) ++
    (if b.releases > 0 then [(Step.release n, { b with releases := b.releases - 1 })] else []))

structure SearchResult where
  found      : Option (List Step)
  explored   : Nat
  exhaustive : Bool

/-- Breadth-first over the schedules the budget allows, deduplicated by (state, budget) digest: the
    first hit is a shortest violating schedule. `exhaustive` means the frontier ran empty. -/
def breadthFirst (cfg : SimConfig) (bad : SimState → Bool) (budget : Budget) (stateLimit : Nat) :
    SearchResult := Id.run do
  let start := cfg.initial
  let mut seen : Std.HashSet UInt64 := ({} : Std.HashSet UInt64).insert (budget.digestInto start.digest)
  let mut frontier : Array (SimState × Budget × List Step) := #[(start, budget, [])]
  let mut explored := 1
  while !frontier.isEmpty do
    let mut next : Array (SimState × Budget × List Step) := #[]
    for (state, left, path) in frontier do
      for (step, remaining) in enabledSteps cfg state left do
        let after := state.step cfg step
        let key := remaining.digestInto after.digest
        if !seen.contains key then
          seen := seen.insert key
          explored := explored + 1
          if bad after then
            return { found := some (step :: path).reverse, explored, exhaustive := false }
          if explored ≥ stateLimit then
            return { found := none, explored, exhaustive := false }
          next := next.push (after, remaining, step :: path)
    frontier := next
  return { found := none, explored, exhaustive := true }

end Hidama.System
