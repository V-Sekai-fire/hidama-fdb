import Hidama.Types
import Hidama.Storage
import Hidama.RelEngine
import Hidama.WitnessDag
/-!
# hidama — FlowRV RV64 interpreter + ECALL host ABI (spec)

A faithful executable model of `fdbserver/workloads/FlowRVStore.cpp` (datasource-foundationdb
`main`): the Flow RISC-V interpreter's `step()` decode/execute over a flat byte arena, and the ECALL
host ABI that drives real FoundationDB storage. The guest runs RV64I; its ECALLs are the contract
with the host.

Decode: a faithful RV64I base (`step()`'s whole opcode switch — LUI/AUIPC/JAL/JALR, branches,
loads/stores, OP-IMM, OP, and the RV64 word forms OP-IMM-32/OP-32), with signed/unsigned and the
32-bit word truncation modelled explicitly over `UInt64` bit patterns. An out-of-arena access or an
undecodable opcode faults (HALT), as in the C++.

ECALL ABI (modelled completely — the correctness-bearing part), from the dispatch in `_run`:
`x17` = op; `x10..x13` = a0..a3; results in `x10`.
  20 set · 21 commit · 22 get · 30 byte set/clear (host pending) · 31 byte get (read-your-writes) ·
  32 guarded commit (the referee) · 40 query (-> RelEngine) · 41 next · 1 report · 93 exit.
The async FDB behaviour (retry/backoff, observed commit conflicts) is environment-driven and not
modelled; the deterministic allow/deny/apply contract is.
-/
namespace Hidama.FlowRV

open Hidama (Bytes Key Val)
open Hidama.Storage (Store)
open Hidama.Storage
open Hidama.RelEngine (queryBinary strBytes)

-- ── bit helpers ─────────────────────────────────────────────────────────────────────────────────
/-- A `width`-bit field at bit `lo` of a 32-bit instruction. -/
def fld (ins : UInt32) (lo width : Nat) : Nat := (ins.toNat >>> lo) % (2 ^ width)

/-- Sign-extend the low `bits` of `v` to a 64-bit two's-complement pattern (`UInt64` subtraction wraps). -/
def sext (v bits : Nat) : UInt64 :=
  let m := v % (2 ^ bits)
  if m ≥ 2 ^ (bits - 1) then UInt64.ofNat m - UInt64.ofNat (2 ^ bits) else UInt64.ofNat m

/-- Signed interpretation of a register. -/
def toS (u : UInt64) : Int := if u.toNat ≥ 2 ^ 63 then (u.toNat : Int) - (2 ^ 64 : Int) else (u.toNat : Int)

def b2u (c : Bool) : UInt64 := if c then 1 else 0

/-- Arithmetic shift right on the full 64-bit value. -/
def sra (a : UInt64) (sh : Nat) : UInt64 :=
  let s := sh % 64
  let logical := a >>> UInt64.ofNat s
  if a.toNat ≥ 2 ^ 63 then logical ||| UInt64.ofNat (2 ^ 64 - 2 ^ (64 - s)) else logical

/-- Sign-extend a 32-bit result to 64 bits (the RV64 word-op semantics). -/
def sext32 (v : UInt64) : UInt64 := sext (v.toNat % (2 ^ 32)) 32

/-- Arithmetic shift right of the low 32 bits, sign-extended to 64 (SRAW/SRAIW). -/
def sraw (a : UInt64) (sh : Nat) : UInt64 :=
  let v32 := a.toNat % (2 ^ 32)
  let logical := v32 >>> sh
  let res32 := if v32 ≥ 2 ^ 31 then (logical + (2 ^ 32 - 2 ^ (32 - sh))) % (2 ^ 32) else logical
  sext res32 32

-- ── machine state ─────────────────────────────────────────────────────────────────────────────────
abbrev Regs := List UInt64

def rget (r : Regs) (i : Nat) : UInt64 := (r[i]?).getD 0
/-- Writes to `x0` are discarded, pinning it to zero. -/
def rset (r : Regs) (i : Nat) (v : UInt64) : Regs := if i == 0 then r else r.set i v

structure Machine where
  x : Regs
  mem : Bytes
  memBase : UInt64
  pc : UInt64
  committed : Store := []
  txn : Store := []
  pending : List (Key × Option Val) := []
  queryResults : List Val := []
  queryCursor : Nat := 0
  report : UInt64 := 0
  faulted : Bool := false
  exited : Bool := false

-- ── arena access ─────────────────────────────────────────────────────────────────────────────────
def inArena (m : Machine) (addr : UInt64) (width : Nat) : Bool :=
  addr.toNat ≥ m.memBase.toNat && (addr.toNat - m.memBase.toNat) + width ≤ m.mem.length

def memByte (m : Machine) (o : Nat) : UInt8 := (m.mem[o]?).getD 0

def fetch (m : Machine) (a : UInt64) : UInt32 :=
  if ¬ inArena m a 4 then 0
  else
    let o := a.toNat - m.memBase.toNat
    UInt32.ofNat ((memByte m o).toNat + ((memByte m (o + 1)).toNat <<< 8)
      + ((memByte m (o + 2)).toNat <<< 16) + ((memByte m (o + 3)).toNat <<< 24))

def memRead (m : Machine) (a : UInt64) (w : Nat) : UInt64 :=
  let o := a.toNat - m.memBase.toNat
  (List.range w).foldl (fun acc i => acc + (UInt64.ofNat (memByte m (o + i)).toNat <<< UInt64.ofNat (8 * i))) 0

def writeBytes : Bytes → Nat → Bytes → Bytes
  | mem, _, [] => mem
  | mem, o, b :: bs => writeBytes (mem.set o b) (o + 1) bs

def memWriteN (m : Machine) (a : UInt64) (w : Nat) (v : UInt64) : Machine :=
  let o := a.toNat - m.memBase.toNat
  let bytes := (List.range w).map (fun i => UInt8.ofNat ((v >>> UInt64.ofNat (8 * i)).toNat % 256))
  { m with mem := writeBytes m.mem o bytes }

/-- Bounds-checked byte view into the arena; empty on zero length or out of range. -/
def arenaBytes (m : Machine) (ptr len : UInt64) : Bytes :=
  if len == 0 || ¬ inArena m ptr len.toNat then []
  else (m.mem.drop (ptr.toNat - m.memBase.toNat)).take len.toNat

def writeArena (m : Machine) (ptr : UInt64) (bs : Bytes) : Machine :=
  if inArena m ptr bs.length then { m with mem := writeBytes m.mem (ptr.toNat - m.memBase.toNat) bs } else m

-- ── RV64I execute helpers (the arithmetic arms of step()'s switch) ───────────────────────────────
def opImm (f3 : Nat) (ins : UInt32) (a immI : UInt64) : UInt64 :=
  match f3 with
  | 0 => a + immI
  | 1 => a <<< UInt64.ofNat (immI.toNat % 64)
  | 2 => b2u (decide (toS a < toS immI))
  | 3 => b2u (a < immI)
  | 4 => a ^^^ immI
  | 5 => if fld ins 30 1 == 1 then sra a (immI.toNat % 64) else a >>> UInt64.ofNat (immI.toNat % 64)
  | 6 => a ||| immI
  | _ => a &&& immI

def opReg (f3 f7 : Nat) (a b : UInt64) : UInt64 :=
  match f3 with
  | 0 => if f7 == 0x20 then a - b else a + b
  | 1 => a <<< UInt64.ofNat (b.toNat % 64)
  | 2 => b2u (decide (toS a < toS b))
  | 3 => b2u (a < b)
  | 4 => a ^^^ b
  | 5 => if f7 == 0x20 then sra a (b.toNat % 64) else a >>> UInt64.ofNat (b.toNat % 64)
  | 6 => a ||| b
  | _ => a &&& b

def opImm32 (f3 : Nat) (ins : UInt32) (a immI : UInt64) : UInt64 :=
  match f3 with
  | 0 => sext32 (a + immI)
  | 1 => sext32 (UInt64.ofNat ((a.toNat % (2 ^ 32)) <<< (immI.toNat % 32)))
  | 5 => if fld ins 30 1 == 1 then sraw a (immI.toNat % 32)
         else sext32 (UInt64.ofNat ((a.toNat % (2 ^ 32)) >>> (immI.toNat % 32)))
  | _ => 0

def opReg32 (f3 f7 : Nat) (a b : UInt64) : UInt64 :=
  match f3 with
  | 0 => if f7 == 0x20 then sext32 (a - b) else sext32 (a + b)
  | 1 => sext32 (UInt64.ofNat ((a.toNat % (2 ^ 32)) <<< (b.toNat % 32)))
  | 5 => if f7 == 0x20 then sraw a (b.toNat % 32)
         else sext32 (UInt64.ofNat ((a.toNat % (2 ^ 32)) >>> (b.toNat % 32)))
  | _ => 0

inductive StepR | ok | ecall | halt
  deriving DecidableEq, Repr

/-- One fetch/decode/execute. Returns the step kind and the resulting machine (for OK/STORE the
    registers/pc/memory advance; ECALL and HALT leave the machine for the caller). -/
def step (m : Machine) : StepR × Machine :=
  let ins := fetch m m.pc
  let op := fld ins 0 7
  let rd := fld ins 7 5
  let f3 := fld ins 12 3
  let f7 := fld ins 25 7
  let a := rget m.x (fld ins 15 5)
  let b := rget m.x (fld ins 20 5)
  let immI := sext (fld ins 20 12) 12
  let immU := sext (ins.toNat &&& 0xfffff000) 32
  let immS := sext (fld ins 25 7 * 32 + fld ins 7 5) 12
  let immB := sext (fld ins 31 1 * 4096 + fld ins 7 1 * 2048 + fld ins 25 6 * 32 + fld ins 8 4 * 2) 13
  let immJ := sext (fld ins 31 1 * (2 ^ 20) + fld ins 12 8 * (2 ^ 12) + fld ins 20 1 * (2 ^ 11) + fld ins 21 10 * 2) 21
  let next := m.pc + 4
  let okx := fun (x' : Regs) (nx : UInt64) => (StepR.ok, { m with x := x', pc := nx })
  match op with
  | 0x37 => okx (rset m.x rd immU) next
  | 0x17 => okx (rset m.x rd (m.pc + immU)) next
  | 0x6f => okx (rset m.x rd (m.pc + 4)) (m.pc + immJ)
  | 0x67 => okx (rset m.x rd (m.pc + 4)) ((a + immI) &&& (~~~ (1 : UInt64)))
  | 0x63 =>
    let tk := match f3 with
      | 0 => a == b
      | 1 => a != b
      | 4 => decide (toS a < toS b)
      | 5 => decide (toS a ≥ toS b)
      | 6 => a < b
      | 7 => a ≥ b
      | _ => false
    okx m.x (if tk then m.pc + immB else next)
  | 0x03 =>
    let ad := a + immI
    let w := match f3 % 4 with | 0 => 1 | 1 => 2 | 2 => 4 | _ => 8
    if ¬ inArena m ad w then (StepR.halt, m)
    else okx (rset m.x rd (if f3 < 4 then sext (memRead m ad w).toNat (w * 8) else memRead m ad w)) next
  | 0x23 =>
    let ad := a + immS
    let w := match f3 with | 0 => 1 | 1 => 2 | 2 => 4 | _ => 8
    if ¬ inArena m ad w then (StepR.halt, m)
    else (StepR.ok, { (memWriteN m ad w b) with pc := next })
  | 0x13 => okx (rset m.x rd (opImm f3 ins a immI)) next
  | 0x1b => okx (rset m.x rd (opImm32 f3 ins a immI)) next
  | 0x33 => okx (rset m.x rd (opReg f3 f7 a b)) next
  | 0x3b => okx (rset m.x rd (opReg32 f3 f7 a b)) next
  | 0x73 => (StepR.ecall, m)
  | _ => (StepR.halt, m)

-- ── ECALL host ABI ───────────────────────────────────────────────────────────────────────────────
def keyPrefix : Bytes := strBytes "flowrv/"

def decimalDigits (n : Nat) : Bytes := (toString n).toUTF8.toList

/-- `keyFor` / `valFor`: `"%s%08lld"` key, `"%llu"` decimal value (op 20/21/22). -/
def keyFor (i : UInt64) : Key :=
  let d := decimalDigits i.toNat
  keyPrefix ++ (List.replicate (8 - d.length) 0x30) ++ d
def valFor (v : UInt64) : Val := decimalDigits v.toNat

/-- Parse a leading run of decimal digits (`strtoull`). -/
def parseDec (bs : Bytes) : UInt64 :=
  bs.foldl (fun acc b => if b ≥ 0x30 && b ≤ 0x39 then acc * 10 + UInt64.ofNat (b.toNat - 0x30) else acc) 0

def beU32 (v : Val) : Nat :=
  if v.length < 4 then 0
  else (v[0]!.toNat <<< 24) + (v[1]!.toNat <<< 16) + (v[2]!.toNat <<< 8) + v[3]!.toNat
def beBytes32 (w : Nat) : Val :=
  [UInt8.ofNat ((w >>> 24) % 256), UInt8.ofNat ((w >>> 16) % 256), UInt8.ofNat ((w >>> 8) % 256), UInt8.ofNat (w % 256)]

/-- op 31: read a byte key with read-your-writes over the pending buffer (latest stage wins). -/
def byteGet (m : Machine) (a0 a1 a2 a3 : UInt64) : Machine :=
  let key := arenaBytes m a0 a1
  let v : Option Val :=
    match (m.pending.reverse.find? (fun p => p.1 == key)) with
    | some p => p.2
    | none => Store.get m.committed key
  match v with
  | none => { m with x := rset m.x 10 ((0 : UInt64) - 1) }
  | some bytes =>
    let n := Nat.min bytes.length a3.toNat
    let m2 := writeArena m a2 (bytes.take n)
    { m2 with x := rset m2.x 10 (UInt64.ofNat bytes.length) }

/-- op 32: the referee. Read the pre-existing authority, allow per mode, apply the staged
    non-authority writes iff allowed, write/clear authority. 0 committed / 1 denied in `x10`. -/
def guardedCommit (m : Machine) (a0 a1 a2 a3 : UInt64) : Machine :=
  let ak := arenaBytes m a0 a1
  let wr := a2.toNat % (2 ^ 32)
  let md := a3.toNat
  let holder := match Store.get m.committed ak with | some v => beU32 v | none => 0
  let allow := if md == 0 then holder == 0 || holder == wr else holder == wr
  if ¬ allow then { m with pending := [], x := rset m.x 10 1 }
  else
    let c1 := m.pending.foldl (fun s p => match p.2 with
      | some v => Store.set s p.1 v | none => Store.clear s p.1) m.committed
    let c2 := if md == 0 then Store.set c1 ak (beBytes32 wr) else if md == 2 then Store.clear c1 ak else c1
    { m with committed := c2, pending := [], x := rset m.x 10 0 }

/-- op 41: drain the result cursor; size to `x10`, or -1 when drained. -/
def queryNext (m : Machine) (a0 a1 : UInt64) : Machine :=
  if m.queryCursor < m.queryResults.length then
    let rv := m.queryResults[m.queryCursor]!
    let m2 := writeArena m a0 (rv.take (Nat.min rv.length a1.toNat))
    { m2 with x := rset m2.x 10 (UInt64.ofNat rv.length), queryCursor := m.queryCursor + 1 }
  else { m with x := rset m.x 10 ((0 : UInt64) - 1) }

def doEcall (m : Machine) : Machine :=
  let opn := (rget m.x 17).toNat
  let a0 := rget m.x 10
  let a1 := rget m.x 11
  let a2 := rget m.x 12
  let a3 := rget m.x 13
  let m' :=
    if opn == 20 then { m with txn := Store.set m.txn (keyFor a0) (valFor a1) }
    else if opn == 21 then { m with committed := m.txn.foldl (fun s kv => Store.set s kv.1 kv.2) m.committed, txn := [] }
    else if opn == 22 then
      { m with x := rset m.x 10 (parseDec (((Store.get m.txn (keyFor a0)).orElse (fun _ => Store.get m.committed (keyFor a0))).getD [])) }
    else if opn == 30 then
      { m with pending := m.pending ++ [(arenaBytes m a0 a1, if a3 == 0 then none else some (arenaBytes m a2 a3))],
               x := rset m.x 10 0 }
    else if opn == 31 then byteGet m a0 a1 a2 a3
    else if opn == 32 then guardedCommit m a0 a1 a2 a3
    else if opn == 40 then { m with queryResults := queryBinary m.committed (arenaBytes m a0 a1) (arenaBytes m a2 a3), queryCursor := 0 }
    else if opn == 41 then queryNext m a0 a1
    else if opn == 1 then { m with report := a0 }
    else if opn == 93 then { m with exited := true }
    else m
  if opn == 93 then m' else { m' with pc := m'.pc + 4 }

/-- Fuel-bounded run: step until exit, fault, or fuel exhaustion. -/
def run : Machine → Nat → Machine
  | m, 0 => m
  | m, fuel + 1 =>
    if m.exited || m.faulted then m
    else match step m with
      | (StepR.halt, m') => { m' with faulted := true }
      | (StepR.ok, m') => run m' fuel
      | (StepR.ecall, m') => run (doEcall m') fuel

-- ── assembler for the witness guests ───────────────────────────────────────────────────────────────
def imm2u (imm : Int) (bits : Nat) : Nat := (imm % (2 ^ bits : Int) + (2 ^ bits : Int)).toNat % (2 ^ bits)

def encI (op f3 rd rs1 : Nat) (imm : Int) : UInt32 :=
  UInt32.ofNat ((imm2u imm 12 <<< 20) ||| (rs1 <<< 15) ||| (f3 <<< 12) ||| (rd <<< 7) ||| op)
def encR (op f3 f7 rd rs1 rs2 : Nat) : UInt32 :=
  UInt32.ofNat ((f7 <<< 25) ||| (rs2 <<< 20) ||| (rs1 <<< 15) ||| (f3 <<< 12) ||| (rd <<< 7) ||| op)
def encB (op f3 rs1 rs2 : Nat) (imm : Int) : UInt32 :=
  let b := imm2u imm 13
  UInt32.ofNat ((((b >>> 12) % 2) <<< 31) ||| (((b >>> 5) % 64) <<< 25) ||| (rs2 <<< 20) ||| (rs1 <<< 15)
    ||| (f3 <<< 12) ||| (((b >>> 1) % 16) <<< 8) ||| (((b >>> 11) % 2) <<< 7) ||| op)

def leBytes32 (w : UInt32) : Bytes :=
  [UInt8.ofNat (w.toNat % 256), UInt8.ofNat ((w.toNat >>> 8) % 256),
   UInt8.ofNat ((w.toNat >>> 16) % 256), UInt8.ofNat ((w.toNat >>> 24) % 256)]

def mkMachine (prog : List UInt32) (extra : Nat := 512) (committed : Store := []) : Machine :=
  let mem := prog.flatMap leBytes32 ++ List.replicate extra 0
  { x := (List.replicate 32 0).set 2 (UInt64.ofNat (0x1000 + mem.length - 16)), mem,
    memBase := 0x1000, pc := 0x1000, committed }

/-- `addi x10,x0,376; addi x17,x0,1; ecall(report); addi x17,x0,93; ecall(exit)` — real RV64I words
    (anchors the decode independently of the assembler). Reports 376, FlowRVStore's default pass. -/
def progReport376 : List UInt32 := [0x17800513, 0x00100893, 0x00000073, 0x05d00893, 0x00000073]

/-- Down-counted sum 3+2+1 = 6 via a backward `bne` loop; exercises ADDI (±), ADD and BRANCH. -/
def progSumLoop : List UInt32 :=
  [ encI 0x13 0 5 0 0, encI 0x13 0 6 0 3,
    encR 0x33 0 0 5 5 6, encI 0x13 0 6 6 (-1), encB 0x63 1 6 0 (-8),
    encI 0x13 0 10 5 0, encI 0x13 0 17 0 1, 0x00000073, encI 0x13 0 17 0 93, 0x00000073 ]

-- ── ECALL-ABI harness ────────────────────────────────────────────────────────────────────────────
def ecallWith (m : Machine) (opn a0 a1 a2 a3 : UInt64) : Machine :=
  doEcall { m with x := ((((m.x.set 17 opn).set 10 a0).set 11 a1).set 12 a2).set 13 a3 }

def kptr : UInt64 := 0x1000
def vptr : UInt64 := 0x1010
def optr : UInt64 := 0x1020

/-- op 30 set then op 31 get recovers the staged bytes. -/
def byteRoundTrip : Option Bytes :=
  let kb := strBytes "k1"; let vb := strBytes "hello"
  let m0 := writeArena (writeArena (mkMachine []) kptr kb) vptr vb
  let m1 := ecallWith m0 30 kptr (UInt64.ofNat kb.length) vptr (UInt64.ofNat vb.length)
  let m2 := ecallWith m1 31 kptr (UInt64.ofNat kb.length) optr 64
  let n := (rget m2.x 10).toNat
  if (rget m2.x 10) == (0 : UInt64) - 1 then none else some (arenaBytes m2 optr (UInt64.ofNat n))

/-- op 32 claim of an unowned authority: committed (status 0) and the writer recorded. -/
def guardedClaim : UInt64 × Option Val :=
  let ak := strBytes "A"
  let m0 := writeArena (mkMachine []) kptr ak
  let m1 := ecallWith m0 32 kptr (UInt64.ofNat ak.length) 7 0
  (rget m1.x 10, Store.get m1.committed ak)

/-- op 32 keep by a non-holder is denied (status 1); a claim by another on an owned key is denied. -/
def guardedDeniedStatus : UInt64 :=
  let ak := strBytes "A"
  let m0 := writeArena (mkMachine []) kptr ak
  let owned := ecallWith m0 32 kptr (UInt64.ofNat ak.length) 7 0      -- 7 owns it
  rget (ecallWith owned 32 kptr (UInt64.ofNat ak.length) 9 1).x 10    -- 9 keeps -> denied
def guardedOtherClaimStatus : UInt64 :=
  let ak := strBytes "A"
  let m0 := writeArena (mkMachine []) kptr ak
  let owned := ecallWith m0 32 kptr (UInt64.ofNat ak.length) 7 0
  rget (ecallWith owned 32 kptr (UInt64.ofNat ak.length) 9 0).x 10    -- 9 claims owned -> denied

/-- op 40 query then op 41 next over the RelEngine fixture: `ctype("/index.html")` = text/html. -/
def flowQueryCtype : Option Bytes :=
  let rel := strBytes "ctype"; let arg := strBytes "/index.html"
  let m0 := writeArena (writeArena (mkMachine [] 512 RelEngine.fixtureStore) kptr rel) vptr arg
  let m1 := ecallWith m0 40 kptr (UInt64.ofNat rel.length) vptr (UInt64.ofNat arg.length)
  let m2 := ecallWith m1 41 optr 64 0 0
  if (rget m2.x 10) == (0 : UInt64) - 1 then none else some (arenaBytes m2 optr (rget m2.x 10))

-- ── witness DAG ──────────────────────────────────────────────────────────────────────────────────
open Hidama.WitnessDag
open PlausibleWitnessDag

/-- A ladder whose L0 fuel cannot run the guest to `exit`, so a program that does halt reports a
    budget hit at L0 and resolves at L1 — the deepening the framework certifies. -/
def flowLevels : Array Level := #[
  { idx := 0, walkSteps := 3,   finBound := 256, numInst := 200 },
  { idx := 1, walkSteps := 400, finBound := 256, numInst := 200 }]

/-- Walk: run `prog` at `budget` fuel. Found iff it exited with `expected`; a non-exit is a budget
    hit only when the full-fuel run would succeed (so a faulting/wrong guest is `provablyNone`). -/
def reportReadback (prog : List UInt32) (expected : UInt64) (code budget : Nat) : Readback UInt64 :=
  let m := run (mkMachine prog) budget
  if m.exited then { value := m.report, found := m.report == expected, witnessIdx := code, budgetHit := false }
  else
    let mf := run (mkMachine prog) 10000
    { value := m.report, found := false, witnessIdx := 0, budgetHit := mf.exited && mf.report == expected }

def reportNode (name : String) (prog : List UInt32) (expected : UInt64) (code : Nat) : Node UInt64 :=
  { query := name, levels := flowLevels, expect := .found code,
    readback := fun budget => reportReadback prog expected code budget,
    candidate := fun lvl n => n == code && (reportReadback prog expected code lvl.walkSteps).found }

def reportMissNode (name : String) (prog : List UInt32) (wrong : UInt64) : Node UInt64 :=
  { query := name, levels := flowLevels, expect := .provablyNone,
    readback := fun budget => reportReadback prog wrong 0 budget, candidate := fun _ _ => false }

/-- A non-laddered node for a single ECALL transition (the deepening is on the report nodes). -/
def abiNode (name : String) (ok : Bool) (code : Nat) : Node Nat :=
  { query := name, expect := if ok then .found code else .provablyNone,
    readback := fun _ => { value := code, found := ok, witnessIdx := code, budgetHit := false },
    candidate := fun _ n => ok && n == code }

def nodeReport376 : Node UInt64 := reportNode "guest reports 376" progReport376 376 1
def nodeReportSum : Node UInt64 := reportNode "sum-loop guest reports 6" progSumLoop 6 2
def nodeReportWrong : Node UInt64 := reportMissNode "guest never reports 999" progReport376 999
def nodeFault : Node UInt64 := reportMissNode "faulting guest never reports" [0x00000000, 0x00000073] 376
def nodeByteRT : Node Nat := abiNode "byte set/get round-trips" (byteRoundTrip == some (strBytes "hello")) 3
def nodeClaim : Node Nat := abiNode "guarded claim commits + records writer"
  (guardedClaim == (0, some (beBytes32 7))) 4
def nodeDenied : Node Nat := abiNode "guarded keep by non-holder is denied" (guardedDeniedStatus == 1) 5
def nodeQuery : Node Nat := abiNode "op40/op41 ctype = text/html" (flowQueryCtype == some (strBytes "text/html")) 6
def nodeOtherClaim : Node Nat := abiNode "claim of an owned authority is NOT committed" (guardedOtherClaimStatus == 0) 7

-- Decode anchor (real RV64I word, independent of the assembler): ADDI x10,x0,376.
#guard rget (run (mkMachine [0x17800513, 0x00000073]) 1).x 10 == 376

-- The guests run to their known reports, exactly as the C++ host + a guest ELF do.
#guard (run (mkMachine progReport376) 100).exited
#guard (run (mkMachine progReport376) 100).report == 376
#guard (run (mkMachine progSumLoop) 1000).report == 6

-- ECALL ABI fixtures.
#guard byteRoundTrip == some (strBytes "hello")
#guard guardedClaim == (0, some (beBytes32 7))
#guard guardedDeniedStatus == 1
#guard guardedOtherClaimStatus == 1
#guard flowQueryCtype == some (strBytes "text/html")

-- The witness DAG: the behaviours resolve (report nodes via L0 budget-hit -> L1), the controls do not.
#guard nodeReport376.holds
#guard nodeReportSum.holds
#guard nodeReportWrong.holds
#guard nodeFault.holds
#guard nodeByteRT.holds
#guard nodeClaim.holds
#guard nodeDenied.holds
#guard nodeQuery.holds
#guard nodeOtherClaim.holds

end Hidama.FlowRV
