import Hidama.Storage
import Hidama.Tuple
import Hidama.EntityPacket
import Hidama.EntityEtnf
import Hidama.EntityOps
import Hidama.Hlc
/-!
# hidama — cross-cluster entity transfer: the border crossing (spike 5014)

`Zone.handoverTxn` moves an entity between zones of **one** FoundationDB cluster as a single
strict-serializable commit — fork-free for free, at 64 Hz, on the hot path. That only works inside a
cluster, because one commit cannot span two independent commit systems. Live, synchronous multi-DC
operation of the authoritative store (a per-tick cross-cluster commit) stays a non-goal: the WAN RTT
would both blow the frame budget and widen the OCC conflict window ~40×, collapsing the contended
hot path.

But a region crossing is not the hot path — it is a **border crossing**: rare (only at a region
seam), explicit, and latency-tolerant (the entity is "at customs" for ~1 WAN RTT, like a zone load).
So we *can* afford it, with a fenced baton-pass instead of a synchronous commit:

1. **Exit stamp** (`exitTxn`, a serializable commit in the **source** cluster) — read the entity,
   check the writer owns it, clear its relations, bump a per-gid monotonic **transfer-epoch** fence,
   and emit a durable **`Passport`** (gid, epoch, destination zone, full entity state). The source
   stops simulating it.
2. **In transit** — the `Passport` is the sole source of truth and is shipped over the WAN.
3. **Entry stamp** (`entryTxn`, a serializable commit in the **destination** cluster) — admit the
   entity iff the passport's epoch is **strictly above** this cluster's fence for that gid, then
   assert its relations and raise the fence. Idempotent: a replayed or stale passport is `fenced`.

**Fork-free by construction.** The entity's live authoritative state is in exactly one jurisdiction
at all times — source (before exit), the passport (in transit), or destination (after entry) — never
two. The monotonic epoch fences stale re-entry and a departed entity cannot be re-exited (its
relations are gone). A crash between exit and entry leaves the entity **parked in the passport**:
recoverable by re-running entry, never duplicated.

This is precisely fz's `STAGING → INCOMING → ACK` hand-off, **re-expanded** — correct and necessary
*across* clusters, where `handoverTxn` collapsed it *within* one. One commit at home; a fenced border
transfer at the seam. (Each of `exitTxn`/`entryTxn` is itself a single intra-cluster serializable
commit whose read-set is the owner + the fence, so concurrent same-gid exits conflict exactly as
`handoverTxn` shows; modelled here at the store level to foreground the *cross-cluster* fence.)
-/

namespace Hidama.Transfer

open Hidama.Storage (Store)
open Hidama.EntityEtnf (Rel key beBytes beToNat Ent read u32le)
open Hidama.EntityPacket (Class)

/-- The durable in-transit record ("passport"): what crosses the WAN between clusters. -/
structure Passport where
  gid    : UInt32
  epoch  : Nat
  toZone : UInt32
  ent    : Ent

/-- Per-gid monotonic transfer-epoch fence key (its own one-byte subspace, tag 20). -/
def fenceKey (gid : UInt32) : Key := TupleCodec.encode [[(20 : UInt8)], beBytes 4 gid.toNat]

/-- The highest transfer-epoch this cluster has committed for `gid` (0 if never). -/
def fenceOf (s : Store) (gid : UInt32) : Nat :=
  match Store.get s (fenceKey gid) with | some v => beToNat v | none => 0

/-- Is entity `gid` live (present) at `(zone, gid)` in this cluster? -/
def liveAt (s : Store) (zone gid : UInt32) : Bool := (read s zone gid).isSome

/-- Clear every relation + the positional index for `(zone, gid)` (the entity leaves this cluster). -/
def clearEnt (s : Store) (zone gid : UInt32) (code : Nat) : Store :=
  let s := Store.clear s (key .entity zone gid)
  let s := Store.clear s (key .owner zone gid)
  let s := Store.clear s (key .transform zone gid)
  let s := Store.clear s (key .motion zone gid)
  let s := Store.clear s (key .clock zone gid)
  let s := Store.clear s (key .subIndex zone gid)
  let s := Store.clear s (key .payload zone gid)
  Store.clear s (EntityOps.posIndexKey zone code gid.toNat)

inductive ExitOutcome
  | exited (src' : Store) (p : Passport)  -- committed: gid cleared here, fence bumped, passport emitted
  | denied                                -- entity absent here, or writer is not its owner

inductive EntryOutcome
  | entered (dst' : Store)  -- committed: gid admitted here, fence raised
  | fenced                  -- passport epoch ≤ this cluster's fence: stale or already admitted (no-op)

/-- **Exit stamp** — the source cluster's serializable commit that departs `gid` to `toZone`. -/
def exitTxn (src : Store) (zone gid writer toZone : UInt32) : ExitOutcome :=
  match read src zone gid with
  | none => .denied
  | some e =>
    if e.owner != writer then .denied
    else
      let epoch := fenceOf src gid + 1
      let s1 := clearEnt src zone gid (EntityOps.codeOfPos e.posUm)
      let s2 := Store.set s1 (fenceKey gid) (beBytes 8 epoch)
      .exited s2 { gid := gid, epoch := epoch, toZone := toZone, ent := e }

/-- **Entry stamp** — the destination cluster's serializable commit that admits a passport. -/
def entryTxn (dst : Store) (p : Passport) : EntryOutcome :=
  if p.epoch ≤ fenceOf dst p.gid then .fenced
  else
    let s1 := EntityOps.assertEntity dst p.toZone p.gid p.ent
    .entered (Store.set s1 (fenceKey p.gid) (beBytes 8 p.epoch))

-- ── controls: one jurisdiction at a time, fenced, crash-recoverable ──────────────────────────────

private def mkEnt (owner : UInt32) (p : Int64 × Int64 × Int64) : Ent :=
  { cls := .avatar, owner := owner, posUm := p, rot := (0,0,0), vel := (0,0,0), accel := (0,0,0),
    hlc := Hlc.pack ⟨1000, 0⟩, subIndex := 0, payload := List.replicate EntityPacket.PAYLOAD_LEN 0 }
/-- Cluster A holds gid 5 (owner 7) in zone 1; cluster B is empty. -/
private def a0 : Store := EntityOps.assertEntity [] 1 5 (mkEnt 7 (100, 100, 100))
private def b0 : Store := []

-- Exit departs the entity from the source and emits a passport carrying it, at epoch 1.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 p => (!liveAt a1 1 5) && p.gid == 5 && p.epoch == 1 && p.toZone == 2 && p.ent.owner == 7
        | _ => false)
-- In transit: the entity is live in neither cluster — it is parked in the passport.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 _ => (!liveAt a1 1 5) && (!liveAt b0 2 5)
        | _ => false)
-- A full crossing lands the entity in the destination only (owner preserved), gone from the source.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 p => (match entryTxn b0 p with
            | .entered b1 => liveAt b1 2 5 && (!liveAt a1 1 5)
                && (match read b1 2 5 with | some e => e.owner == 7 | none => false)
            | .fenced => false)
        | _ => false)
-- Crash between exit and entry is recoverable and never forks: parked in neither live store, then
-- entry (replayed from the durable passport) lands it in the destination only.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 p =>
            (!liveAt a1 1 5) && (!liveAt b0 2 5) &&
            (match entryTxn b0 p with | .entered b1 => liveAt b1 2 5 && !liveAt a1 1 5 | .fenced => false)
        | _ => false)
-- A replayed passport is fenced — idempotent, so no second copy is ever admitted.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited _ p => (match entryTxn b0 p with
            | .entered b1 => (match entryTxn b1 p with | .fenced => true | .entered _ => false)
            | .fenced => false)
        | _ => false)
-- A stale (lower-epoch) passport is fenced even if it forges a different owner.
private def bAt2 : Store := Store.set (EntityOps.assertEntity [] 2 5 (mkEnt 7 (0,0,0))) (fenceKey 5) (beBytes 8 2)
#guard (match entryTxn bAt2 { gid := 5, epoch := 1, toZone := 2, ent := mkEnt 9 (0,0,0) } with
        | .fenced => true | .entered _ => false)
-- A non-owner cannot exit the entity; a departed entity cannot be re-exited (its relations are gone).
#guard (match exitTxn a0 1 5 99 2 with | .denied => true | _ => false)
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 _ => (match exitTxn a1 1 5 7 3 with | .denied => true | _ => false)
        | _ => false)
-- Round trip A→B→A: epochs rise monotonically, the entity ends in A only, B's copy is gone.
#guard (match exitTxn a0 1 5 7 2 with
        | .exited a1 p1 => (match entryTxn b0 p1 with
          | .entered b1 => (match exitTxn b1 2 5 7 1 with
            | .exited b2 p2 => p2.epoch == 2 && (match entryTxn a1 p2 with
              | .entered a2 => liveAt a2 1 5 && !liveAt b2 2 5 && fenceOf a2 5 == 2
              | .fenced => false)
            | .denied => false)
          | .fenced => false)
        | _ => false)

end Hidama.Transfer
