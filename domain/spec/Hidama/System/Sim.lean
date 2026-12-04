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

/-- How a node's transaction driver treats a `commitUnknown` reply. `reread` believes nothing and
    reads the island again before it acts. `countAsSuccess` is a planted-false control: it takes its
    own transaction as applied, as spike 5027's `transactV` does (`.commitUnknown => t.destroy; pure a`).
    `replay` is fork `main`'s `leaseCommitTick`, which begins the same request again through `onError`;
    a refused tick commit is a fence verdict, so a commit that landed reads as fenced (a planted-false
    control). `replayRecognizingOwnCommit` is the proposed fix: a refused replay is its own commit when
    the lease is still the node's under that epoch and the tick is one past the commit's. -/
inductive UnknownHandling where
  | reread
  | countAsSuccess
  | replay
  | replayRecognizingOwnCommit
  deriving Repr, DecidableEq

structure SimConfig where
  program         : Program
  decisionRules   : List Rule := nodeRules
  nodeCount       : Nat := 2
  island          : Nat := 0
  ttl             : Nat := 2
  timeoutTicks    : Nat := 2
  unknownHandling : UnknownHandling := .reread

/-- Clocks stop where the seed's tick order ends, so `plus(now, ttl)` always has an answer. -/
def SimConfig.clockLimit (cfg : SimConfig) : Nat := leaseHorizon - cfg.ttl

/-- What a replaying driver concluded about a tick commit that came back unknown: fenced out, or its
    own commit landed. `leaseHeld` is whether the stored lease was still the node's under the commit's
    epoch at that moment. -/
structure ReplayVerdict where
  node      : Nat
  island    : Nat
  epoch     : Nat
  fenced    : Bool
  leaseHeld : Bool
  deriving Repr, DecidableEq

structure SimState where
  store    : Store
  nodes    : List NodeState
  pending  : List Event := []
  log      : List LogEntry := []
  history  : List (List Fact × Bool) := []
  errors   : List String := []
  verdicts : List ReplayVerdict := []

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

/-! ## Node decisions (rules over the node's view) -/

inductive Decision where
  | idle
  | send (request : List Fact)
  | exhausted (query : String)

def decisionDb (cfg : SimConfig) (node : NodeState) : Db :=
  { facts := cfg.program.seed ++ node.view ++
      [fact "me" [toString node.id], fact "now" [toString node.now], fact "island" [toString cfg.island]],
    rules := cfg.decisionRules }

def chooseRequest (cfg : SimConfig) (node : NodeState) : Decision :=
  let db := decisionDb cfg node
  let me := toString node.id
  let now := toString node.now
  let ttl := toString cfg.ttl
  match queryAll db "send_commit" 3 with
  | none => .exhausted "send_commit"
  | some ([island, epoch, prevTick] :: _) =>
    .send [fact "req_island" [island], fact "req_commit" [me, island, epoch, prevTick, now, ttl]]
  | some _ =>
    match queryAll db "send_claim" 1 with
    | none => .exhausted "send_claim"
    | some ([island] :: _) => .send [fact "req_island" [island], fact "req_claim" [me, island, now, ttl]]
    | some _ => .idle

/-! ## Steps -/

/-- A request begun on the live store. A denial refreshes the view at once; a ready transaction
    becomes a completion event and the node waits for its reply. -/
def settleBegin (s : SimState) (index : Nat) (request : List Fact) : Begin → SimState
  | .denied snapshot =>
    let s := s.setNode index { s.node index with view := snapshot }
    { s with history := s.history ++ [(request, false)] }
  | .ready txn snapshot =>
    let node := s.node index
    let sequence := node.sequence + 1
    let s := s.setNode index { node with view := snapshot, waiting := true, waited := 0, sequence }
    { s with pending := s.pending ++ [.completion node.id sequence request txn] }
  | .exhausted query => s.addError query

def issue (cfg : SimConfig) (s : SimState) (index : Nat) (request : List Fact) : SimState :=
  settleBegin s index request (begin cfg.program request s.store)

def tickNode (cfg : SimConfig) (s : SimState) (index : Nat) : SimState :=
  let node := s.node index
  let clocked := { node with now := min (node.now + 1) cfg.clockLimit }
  match node.up, node.waiting, node.cut with
  | false, _, _ => s.setNode index clocked
  | true, true, _ =>
    if clocked.waited + 1 ≥ cfg.timeoutTicks then
      s.setNode index { clocked with waiting := false, waited := 0, view := [] }
    else s.setNode index { clocked with waited := clocked.waited + 1 }
  | true, false, true => s.setNode index clocked
  | true, false, false =>
    let viewed := if clocked.view.isEmpty
      then { clocked with view := islandFacts leaseSchema s.store (toString cfg.island) } else clocked
    let s := s.setNode index viewed
    match chooseRequest cfg viewed with
    | .idle => s
    | .send request => issue cfg s index request
    | .exhausted query => s.addError query

/-- The scheduler asks a node to give its island back; it does if its view says it holds it. -/
def releaseNode (cfg : SimConfig) (s : SimState) (index : Nat) : SimState :=
  let node := s.node index
  match node.up && !node.cut && !node.waiting with
  | false => s
  | true =>
    match queryAll (decisionDb cfg node) "send_release" 2 with
    | none => s.addError "send_release"
    | some ([island, epoch] :: _) =>
      issue cfg s index [fact "req_island" [island], fact "req_release" [toString node.id, island, epoch]]
    | some _ => s

def isTickCommit (request : List Fact) : Bool := request.any (·.rel == "req_commit")

/-- Apply a commit to the store: history in store order, and the tick log with the epoch the write
    landed under (the stored epoch the transaction read, unchanged since by read-set validation). -/
def applyCommit (cfg : SimConfig) (s : SimState) (source : Nat) (request : List Fact) (after : Store) :
    SimState :=
  let history := s.history ++ [(request, true)]
  match isTickCommit request, recordOfStore s.store cfg.island, recordOfStore after cfg.island with
  | true, some before, some later =>
    { s with store := after, history,
             log := s.log ++ [{ island := cfg.island, writer := source, epoch := before.lease.epoch,
                                tick := later.tick }] }
  | true, _, _ => { s.addError "tick log decode" with store := after, history }
  | false, _, _ => { s with store := after, history }

/-- A completion reaches the store. A partitioned source loses it. `injected` is a `commitUnknown`
    fault: the commit happens or not as it says, and the node only learns `unknown`. -/
def complete (cfg : SimConfig) (s : SimState) (source sequence : Nat) (request : List Fact) (txn : Txn)
    (injected : Option Bool) : SimState :=
  let answer (state : SimState) (outcome : ReplyOutcome) (view : List Fact) : SimState :=
    { state with pending := state.pending ++ [.reply source sequence request outcome view] }
  match (s.node (source - 1)).cut, injected with
  | true, _ => s
  | false, some false => answer s .unknown []
  | false, _ =>
    match txn.commit s.store with
    | (.ok, after) =>
      answer (applyCommit cfg s source request after) (if injected.isSome then .unknown else .committed)
        (islandFacts leaseSchema after (toString cfg.island))
    | _ => answer s (if injected.isSome then .unknown else .conflict) []

/-- What a driver that takes its transaction as applied expects: the snapshot it read, with its own
    writes over it. -/
def expectedView (cfg : SimConfig) (snapshot request : List Fact) : List Fact :=
  match begin cfg.program request (storeOfFacts leaseSchema snapshot) with
  | .ready txn _ => islandFacts leaseSchema txn.view (toString cfg.island)
  | _ => snapshot

/-- The replaying drivers after a `commitUnknown` reply begin the same request again on the live store.
    A refused tick commit is a fence verdict, unless the recognizing driver finds its own commit
    landed: the lease still the node's under the commit's epoch, and the tick one past the commit's. -/
def replayRequest (cfg : SimConfig) (s : SimState) (index : Nat) (request : List Fact) : SimState :=
  let begun := begin cfg.program request s.store
  match begun, opOfRequest request with
  | .denied _, some (.commit _ epoch prevTick _ _) =>
    let node := s.node index
    let stored := recordOfStore s.store cfg.island
    let leaseHeld := stored.any fun r => r.lease.owner == node.id && r.lease.epoch == epoch
    let landed := leaseHeld && stored.any (·.tick == prevTick + 1)
    let ownCommit := landed && cfg.unknownHandling == .replayRecognizingOwnCommit
    let s := settleBegin s index request begun
    let s := match ownCommit with
      | true =>
        let refreshed := s.node index
        s.setNode index { refreshed with believed := refreshed.believed ++
          [({ island := cfg.island, writer := node.id, epoch, tick := prevTick + 1 } : LogEntry)] }
      | false => s
    { s with verdicts := s.verdicts ++
      [({ node := node.id, island := cfg.island, epoch, fenced := !ownCommit, leaseHeld } : ReplayVerdict)] }
  | _, _ => settleBegin s index request begun

/-- A reply reaches its node. A down, cut or no-longer-waiting node never sees it. While it waits, a
    node's view is the snapshot its transaction read. -/
def receive (cfg : SimConfig) (s : SimState) (destination sequence : Nat) (request : List Fact)
    (outcome : ReplyOutcome) (view : List Fact) : SimState :=
  let index := destination - 1
  let node := s.node index
  match node.up && !node.cut && node.waiting && node.sequence == sequence with
  | false => s
  | true =>
    let settled := { node with waiting := false, waited := 0 }
    let believe (view : List Fact) : SimState :=
      let believed := match isTickCommit request, recordOfFacts view with
        | true, some r =>
          settled.believed ++ [{ island := r.lease.island, writer := node.id, epoch := r.lease.epoch,
                                 tick := r.tick }]
        | _, _ => settled.believed
      s.setNode index { settled with view, believed }
    match outcome, cfg.unknownHandling with
    | .committed, _ => believe view
    | .unknown, .countAsSuccess => believe (expectedView cfg node.view request)
    | .unknown, .reread => s.setNode index { settled with view := [] }
    | .unknown, .replay => replayRequest cfg (s.setNode index settled) index request
    | .unknown, .replayRecognizingOwnCommit => replayRequest cfg (s.setNode index settled) index request
    | .conflict, _ => s.setNode index { settled with view := [] }

def deliver (cfg : SimConfig) (s : SimState) (index : Nat) (injected : Option Bool) : SimState :=
  match takeAt s.pending index with
  | none => s
  | some (event, rest) =>
    match event, injected with
    | .completion source sequence request txn, _ =>
      complete cfg { s with pending := rest } source sequence request txn injected
    | .reply destination sequence request outcome view, none =>
      receive cfg { s with pending := rest } destination sequence request outcome view
    | .reply .., some _ => s

def updateNode (cfg : SimConfig) (s : SimState) (node : Nat) (change : NodeState → NodeState) : SimState :=
  let index := node % cfg.nodeCount
  s.setNode index (change (s.node index))

def SimState.step (cfg : SimConfig) (s : SimState) : Step → SimState
  | .tick node => tickNode cfg s (node % cfg.nodeCount)
  | .deliver index => deliver cfg s index none
  | .drop index =>
    match takeAt s.pending index with
    | some (_, rest) => { s with pending := rest }
    | none => s
  | .crash node => updateNode cfg s node fun n => { n with up := false, view := [], waiting := false, waited := 0 }
  | .recover node => updateNode cfg s node fun n => { n with up := true }
  | .cut node => updateNode cfg s node fun n => { n with cut := true }
  | .heal node => updateNode cfg s node fun n => { n with cut := false }
  | .unknown index applied => deliver cfg s index (some applied)
  | .release node => releaseNode cfg s (node % cfg.nodeCount)

def SimConfig.run (cfg : SimConfig) (steps : List Step) : SimState := steps.foldl (SimState.step cfg) cfg.initial

/-! ## Properties -/

def atMostOneWriter (log : List LogEntry) : Bool :=
  log.all fun a => log.all fun b => a.island != b.island || a.epoch != b.epoch || a.writer == b.writer

def noUnknownCountedAsSuccess (s : SimState) : Bool :=
  s.nodes.all fun node => node.believed.all s.log.contains

/-- A fence verdict needs the lease to have moved: no node is told it is fenced out of an island it
    still holds. -/
def noFalseFence (s : SimState) : Bool := s.verdicts.all fun v => !v.fenced || !v.leaseHeld

def SimState.safe (s : SimState) : Bool :=
  s.errors.isEmpty && atMostOneWriter s.log && noUnknownCountedAsSuccess s && noFalseFence s

/-- The planted-false controls must break the writer property itself, with no evaluation error. -/
def SimState.splitBrain (s : SimState) : Bool := s.errors.isEmpty && !atMostOneWriter s.log

/-- A node believes a commit that is not in the log, with no evaluation error. -/
def SimState.falseBelief (s : SimState) : Bool := s.errors.isEmpty && !noUnknownCountedAsSuccess s

/-- A node is told it is fenced out of an island it still holds, with no evaluation error. -/
def SimState.falseFence (s : SimState) : Bool := s.errors.isEmpty && !noFalseFence s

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

def digestVerdicts (acc : UInt64) (verdicts : List ReplayVerdict) : UInt64 :=
  verdicts.foldl (fun a v =>
    digestBool (digestBool (digestNat (digestNat (digestNat a v.node) v.island) v.epoch) v.fenced) v.leaseHeld)
    (digestNat acc verdicts.length)

def SimState.digest (s : SimState) : UInt64 :=
  let a := s.nodes.foldl digestNode (digestStore fnvOff s.store)
  let a := digestNat (digestLog (s.pending.foldl digestEvent (digestNat a s.pending.length)) s.log) s.errors.length
  digestVerdicts a s.verdicts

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
