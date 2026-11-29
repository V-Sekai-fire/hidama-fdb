/-
  CAbi.lean — the Lean side of the stable C ABI (`c/record_layer.h`, `librecordfdb`).

  Lean OUT to C via `@[export]` (the lean4-ffi-cross-release pattern), the mirror of
  FdbStorage's C-INTO-Lean `@[extern]` shim. Each `rl_lean_*` symbol is driven by the
  thin C wrapper in `c/record_layer.c`, which owns the opaque `rl_db`/`rl_txn` handles
  and marshals `rl_bytes` ⇄ `ByteArray`; the record-layer key construction and all FDB
  work live here, backed by `FdbStorage`.

  Key layout (a Record-Layer-style subspace; the production codec is the tuple layer):
    <db_prefix> ++ <relation> ++ 0x00 ++ <leaf> = <value>
  Each relation is a contiguous key range under the logical-database prefix, so an
  `fdbcli getrange` over the prefix shows every subspace in order. In M1 a secondary
  index IS a relation (RFD: "relationship tuples are relations"): the caller writes the
  index entry `rl_put(index_name, key, pk)` in the SAME txn as the tuple, so the two
  always agree, and `rl_get_by_index(index_name, key)` is the point read of that pk.
  Full index-key-expression maintenance inside `rl_put` is M2's planner work.
-/
import FdbStorage

namespace RecordLayer.Adapter.Fdb.CAbi

open RecordLayer.Adapter.Fdb

/-- 0x00 separates the relation name from the leaf key. -/
def sep : UInt8 := 0x00

/-- `prefix ++ relation ++ 0x00 ++ leaf`. Point get/put are exact, so the separator
    choice is layout-only (the tuple-layer escaping of embedded 0x00 is M2). -/
def mkKey (pfx relation leaf : ByteArray) : ByteArray :=
  let a := pfx ++ relation
  let a := a.push sep
  a ++ leaf

/-- Process-wide FDB client bring-up (network thread). Called once by the C wrapper. -/
@[export rl_lean_init]
def rlInit : IO UInt32 := fsInit

/-- `rl_open`: cluster file → `(fdbErr, dbHandle)`; the prefix is held C-side.

    Note on ownership: `@[export]` emits the boxed (owned) calling convention and
    ignores `@&`, so every object argument below is CONSUMED by the call — the C
    wrapper hands over a +1 reference and must not decref it afterwards. -/
@[export rl_lean_open]
def rlOpen (clusterFile : String) : IO (UInt32 × USize) := fsOpen clusterFile

@[export rl_lean_close]
def rlClose (dbh : USize) : IO Unit := fsClose dbh

@[export rl_lean_txn_begin]
def rlTxnBegin (dbh : USize) : IO (UInt32 × USize) := fsTxnBegin dbh

/-- Raw FDB commit code; the C wrapper maps 0/1020/1021 → RL_OK/CONFLICT/COMMIT_UNKNOWN. -/
@[export rl_lean_txn_commit]
def rlTxnCommit (txnh : USize) : IO UInt32 := fsTxnCommit txnh

@[export rl_lean_txn_reset]
def rlTxnReset (txnh : USize) : IO Unit := fsTxnReset txnh

@[export rl_lean_txn_destroy]
def rlTxnDestroy (txnh : USize) : IO Unit := fsTxnDestroy txnh

/-- Write a record under its primary key (prefix/relation/pk subspace). -/
@[export rl_lean_put]
def rlPut (txnh : USize) (pfx relation pk record : ByteArray) : IO UInt32 :=
  fsSet txnh (mkKey pfx relation pk) record

/-- Point read of a primary record → `(fdbErr, present, value)`. -/
@[export rl_lean_get]
def rlGet (txnh : USize) (pfx relation pk : ByteArray) :
    IO (UInt32 × UInt32 × ByteArray) :=
  fsGet txnh (mkKey pfx relation pk)

/-- Point read of a secondary-index entry → `(fdbErr, present, pk)`. -/
@[export rl_lean_get_by_index]
def rlGetByIndex (txnh : USize) (pfx index key : ByteArray) :
    IO (UInt32 × UInt32 × ByteArray) :=
  fsGet txnh (mkKey pfx index key)

end RecordLayer.Adapter.Fdb.CAbi
