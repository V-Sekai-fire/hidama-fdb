import Hidama.System.GuardedCommit
/-!
# hidama — the island lease as rules over facts

The island lease of `IslandLease.lean` written in the logic language: claim, renew, transfer, the
per-tick commit and release, each a guard plus a fact delta for the guarded-commit write form. The
fence `owner == me ∧ epoch == e` is a join: the request's owner and epoch must match the stored
lease. The claim follows the fork's `leaseClaim`: it is refused while another owner's lease is live,
and the expiry is checked against the claimant's tick. Tick order (`succ`, `lt`, `num`) and node
inequality (`neq`) are seed facts, because the engine has no arithmetic builtin.

Two planted-false variants exist for the controls: `Fence.removed` drops the fence from every owner
write, and `ReleaseMode.resetsToOne` clears the lease on release as fork `main`'s `leaseRelease`
does, so the next claim restarts at epoch 1.

The node decision rules are data too: which request a node sends from its view of the island.
-/
namespace Hidama.System

open Hidama.RelEngine (Fact Rule)

inductive Fence where
  | ownerAndEpoch
  | removed
  deriving Repr, DecidableEq

inductive ReleaseMode where
  | monotone
  | resetsToOne
  deriving Repr, DecidableEq

/-- `lease(island, owner, epoch, expiry)` and `state(island, tick)`; owner 0 is nobody. -/
def leaseSchema : List Schema := [{ rel := "lease", arity := 4 }, { rel := "state", arity := 2 }]

/-- `succ`, `num` and `lt` over `0 … horizon`. -/
def tickOrder (horizon : Nat) : List Fact :=
  (List.range horizon).map (fun n => fact "succ" [toString n, toString (n + 1)]) ++
  (List.range (horizon + 1)).map (fun n => fact "num" [toString n]) ++
  (List.range (horizon + 1)).flatMap (fun a =>
    ((List.range (horizon + 1)).filter (a < ·)).map (fun b => fact "lt" [toString a, toString b]))

/-- `neq` over the node ids `0 … count` (0 is nobody). -/
def nodeInequality (count : Nat) : List Fact :=
  (List.range (count + 1)).flatMap (fun a =>
    ((List.range (count + 1)).filter (· != a)).map (fun b => fact "neq" [toString a, toString b]))

/-- Not written yet. -/
def transactionRules (_fence : Fence) (_release : ReleaseMode) : List Rule := []

/-- The largest tick the seed facts order. Node clocks stop below it (`SimConfig.clockLimit`). -/
def leaseHorizon : Nat := 24

/-- The highest node id the seed facts know (`neq`). -/
def leaseNodeLimit : Nat := 3

def leaseSeed : List Fact := tickOrder leaseHorizon ++ nodeInequality leaseNodeLimit

def leaseProgram (fence : Fence := .ownerAndEpoch) (release : ReleaseMode := .monotone) : Program :=
  { schema := leaseSchema, rules := transactionRules fence release, seed := leaseSeed }

/-- Not written yet. -/
def nodeRules : List Rule := []

/-- The free island: owner 0, epoch 0, expiry 0, tick 0 (the fold's free record). -/
def freeIsland (island : String) : List Fact :=
  [fact "lease" [island, "0", "0", "0"], fact "state" [island, "0"]]

end Hidama.System
