import Hidama.Types
import Hidama.Storage
import Hidama.WitnessDag
/-!
# hidama — RelEngine relational-logic evaluator (spec)

A faithful executable model of `fdbserver/workloads/RelEngine.{h,cpp}` (datasource-foundationdb
`main`): the goal-directed, fuel-bounded, deterministic SLD evaluator that resolves a goal against
RULES (IDB) and FACTS (EDB) stored as data. Rules are data, so a new "method" is a stored rule, not
engine code — here the website content-type logic `ctype(P,T) :- ext_of(P,E), mime(E,T)`.

Modelled completely (the correctness-bearing part): the FDB string-tuple key codec
(`encodeElement`/`encodeTuple`), the TLV rule format + deserializer (`ByteReader`,
`deserializeRule`, `readTerm`/`readLiteral`), the `ext_of` builtin, and `evaluateGoal`/`continueBody`
over EDB + IDB. Determinism matches the C++: every container is key-ordered (the `Store` is a sorted
assoc list, scanned in order), never hash-iterated.

The C++ threads one `fuelRemaining` pointer decremented once per goal. The model threads a single
`Nat` fuel decremented on every evaluation edge (goal, body literal, rule row, sub-solution), which
is the termination measure and is strictly more conservative — equal for any derivation given fuel.
-/
namespace Hidama.RelEngine

open Hidama (Bytes Key Val)
open Hidama.Storage (Store)
open Hidama.Storage

/-- Bytes of an ASCII predicate/relation name or literal value. -/
def strBytes (s : String) : Bytes := s.toUTF8.toList

-- ── FDB string-tuple key codec (RelEngine.cpp encodeElement/encodeTuple) ──────────────────────────
-- Each element: 0x02, bytes (0x00 escaped as 0x00 0xff), 0x00 terminator. Distinct from the
-- order-preserving TupleCodec (0x00 0x01); this is the codec RelEngine and FlowRVStore share.
def encodeElement (e : Bytes) : Bytes :=
  0x02 :: (e.flatMap (fun b => if b == 0 then [0, 0xff] else [b])) ++ [0x00]

def encodeTuple (elems : List Bytes) : Key :=
  elems.flatMap encodeElement

/-- `a` is a prefix of `b` — the `[begin, strinc begin)` range membership, as a prefix test. -/
def isPrefix : Bytes → Bytes → Bool
  | [], _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => a == b && isPrefix as bs

-- ── Term / Literal / Rule ─────────────────────────────────────────────────────────────────────────
inductive Term where
  | var (idx : Nat)
  | const (c : Bytes)
  deriving Repr, Inhabited, DecidableEq

structure Literal where
  pred : Bytes
  args : List Term
  deriving Repr, Inhabited

structure Rule where
  head : Literal
  body : List Literal
  varCount : Nat
  deriving Repr, Inhabited

-- ── TLV deserializer (RelEngine.cpp ByteReader/readTerm/readLiteral/deserializeRule) ───────────────
/-- Reader over the remaining bytes; `ok` latches false on overrun, exactly as the C++ `ByteReader`. -/
structure Reader where
  bytes : Bytes
  ok : Bool := true

def Reader.readByte (r : Reader) : UInt8 × Reader :=
  match r.bytes with
  | [] => (0, { r with ok := false })
  | b :: rest => (b, { r with bytes := rest })

/-- u16 little-endian: `low | high << 8`. -/
def Reader.readUint16 (r : Reader) : Nat × Reader :=
  let (lo, r1) := r.readByte
  let (hi, r2) := r1.readByte
  (lo.toNat + hi.toNat * 256, r2)

def Reader.readBytes (r : Reader) (count : Nat) : Bytes × Reader :=
  if r.bytes.length < count then ([], { r with ok := false })
  else (r.bytes.take count, { r with bytes := r.bytes.drop count })

/-- Term := u8 kind; 0 => u8 variableIndex; 1 => u16 length, bytes. Bumps `variableCount`. -/
def readTerm (r : Reader) (variableCount : Nat) : Term × Nat × Reader :=
  let (kind, r1) := r.readByte
  if kind == 0 then
    let (idx, r2) := r1.readByte
    (Term.var idx.toNat, Nat.max variableCount (idx.toNat + 1), r2)
  else
    let (len, r2) := r1.readUint16
    let (bs, r3) := r2.readBytes len
    (Term.const bs, variableCount, r3)

/-- Read `count` terms (stops early once the reader latches not-ok, like `i < count && reader.ok`). -/
def readArgs : Nat → Reader → Nat → List Term → List Term × Nat × Reader
  | 0, r, vc, acc => (acc.reverse, vc, r)
  | n + 1, r, vc, acc =>
    if r.ok then
      let (t, vc', r') := readTerm r vc
      readArgs n r' vc' (t :: acc)
    else (acc.reverse, vc, r)

/-- Literal := u8 predicateLength, predicate, u8 argumentCount, Term args. -/
def readLiteral (r : Reader) (variableCount : Nat) : Literal × Nat × Reader :=
  let (predLen, r1) := r.readByte
  let (predBytes, r2) := r1.readBytes predLen.toNat
  let (argCount, r3) := r2.readByte
  let (args, vc, r4) := readArgs argCount.toNat r3 variableCount []
  ({ pred := predBytes, args }, vc, r4)

def readLiterals : Nat → Reader → Nat → List Literal → List Literal × Nat × Reader
  | 0, r, vc, acc => (acc.reverse, vc, r)
  | n + 1, r, vc, acc =>
    if r.ok then
      let (lit, vc', r') := readLiteral r vc
      readLiterals n r' vc' (lit :: acc)
    else (acc.reverse, vc, r)

/-- Rule := u8 bodyCount, Literal head, Literal body[bodyCount]. `none` when the reader overran. -/
def deserializeRule (serialized : Bytes) : Option Rule :=
  let r : Reader := { bytes := serialized }
  let (bodyCount, r1) := r.readByte
  let (head, vc1, r2) := readLiteral r1 0
  let (body, vc2, r3) := readLiterals bodyCount.toNat r2 vc1 []
  if r3.ok then some { head, body, varCount := vc2 } else none

-- ── bindings + the `ext_of` builtin ────────────────────────────────────────────────────────────────
abbrev Bindings := List (Option Val)

def bget (b : Bindings) (i : Nat) : Option Val := (b[i]?).getD none
def bset (b : Bindings) (i : Nat) (v : Option Val) : Bindings := b.set i v

def resolveTerm (t : Term) (b : Bindings) : Option Val :=
  match t with
  | Term.var i => bget b i
  | Term.const c => some c

/-- Last index of a byte in `p`, or none. -/
def lastIndexOf (p : Bytes) (c : UInt8) : Option Nat :=
  (p.foldl (fun (st : Nat × Option Nat) b =>
    (st.1 + 1, if b == c then some st.1 else st.2)) (0, none)).2

/-- `extensionOf`: bytes after the last '.'; empty if no '.' or it is the final byte. -/
def extensionOf (p : Bytes) : Val :=
  match lastIndexOf p 46 with
  | none => []
  | some d => if d + 1 ≥ p.length then [] else p.drop (d + 1)

def extOfBytes : Bytes := strBytes "ext_of"

/-- Unify a literal's argument terms against a concrete tuple of values (relation-literal join). -/
def unifyArgs : List Term → List Val → Bindings → Option Bindings
  | [], [], b => some b
  | t :: ts, v :: vs, b =>
    match t with
    | Term.var i =>
      match bget b i with
      | some bound => if bound == v then unifyArgs ts vs b else none
      | none => unifyArgs ts vs (bset b i (some v))
    | Term.const c => if c == v then unifyArgs ts vs b else none
  | _, _, _ => none

/-- Unify the rule head against the bound positions of the goal pattern (absent = output). -/
def unifyHead : List Term → List (Option Val) → Bindings → Option Bindings
  | [], [], b => some b
  | t :: ts, p :: ps, b =>
    match p with
    | none => unifyHead ts ps b
    | some v =>
      match t with
      | Term.var i =>
        match bget b i with
        | some bound => if bound == v then unifyHead ts ps b else none
        | none => unifyHead ts ps (bset b i (some v))
      | Term.const c => if c == v then unifyHead ts ps b else none
  | _, _, _ => none

-- ── goal evaluation (RelEngine::query -> evaluateGoal / continueBody) ────────────────────────────────
-- A single fuel bounds and orders all four mutually-recursive helpers; each edge decrements it.
mutual
  /-- Evaluate one goal: expand matching rules, else resolve the functional binary EDB relation. -/
  def evaluateGoal (store : Store) (predicate : Bytes) (pattern : List (Option Val)) :
      Nat → List (List Val)
    | 0 => []
    | fuel + 1 =>
      let rangeBegin := encodeTuple [strBytes "rule", predicate]
      let ruleRows := store.filter (fun kv => isPrefix rangeBegin kv.1)
      if ruleRows.isEmpty then
        match pattern with
        | [some a0, none] =>
          match Store.get store (encodeTuple [strBytes "edb", predicate, a0]) with
          | some v => [[a0, v]]
          | none => []
        | _ => []
      else
        evalRules store ruleRows pattern fuel
  /-- Fold the key-ordered matching rules; per rule, deserialize, arity-check, unify head, run body. -/
  def evalRules (store : Store) (rows : List (Key × Val)) (pattern : List (Option Val)) :
      Nat → List (List Val)
    | 0 => []
    | fuel + 1 =>
      match rows with
      | [] => []
      | kv :: rest =>
        let here :=
          match deserializeRule kv.2 with
          | none => []
          | some rule =>
            if rule.head.args.length ≠ pattern.length then []
            else match unifyHead rule.head.args pattern (List.replicate rule.varCount none) with
              | none => []
              | some bindings => continueBody store rule 0 bindings fuel
        here ++ evalRules store rest pattern fuel
  /-- Solve the body from `litIndex`; at the end, snapshot the head arguments as one solution. -/
  def continueBody (store : Store) (rule : Rule) (litIndex : Nat) (bindings : Bindings) :
      Nat → List (List Val)
    | 0 => []
    | fuel + 1 =>
      if litIndex ≥ rule.body.length then
        [rule.head.args.map (fun t => (resolveTerm t bindings).getD [])]
      else
        match rule.body[litIndex]? with
        | none => []
        | some lit =>
          if lit.pred == extOfBytes && lit.args.length == 2 then
            match resolveTerm lit.args[0]! bindings with
            | none => []
            | some path =>
              let ext := extensionOf path
              match lit.args[1]! with
              | Term.var vi => continueBody store rule (litIndex + 1) (bset bindings vi (some ext)) fuel
              | Term.const c => if c == ext then continueBody store rule (litIndex + 1) bindings fuel else []
          else
            let subPattern := lit.args.map (fun t => resolveTerm t bindings)
            let subSols := evaluateGoal store lit.pred subPattern fuel
            evalSubSols store rule litIndex bindings subSols fuel
  /-- For each sub-solution, join it into the bindings and continue past this literal. -/
  def evalSubSols (store : Store) (rule : Rule) (litIndex : Nat) (bindings : Bindings)
      (subs : List (List Val)) : Nat → List (List Val)
    | 0 => []
    | fuel + 1 =>
      match subs with
      | [] => []
      | s :: rest =>
        let here :=
          match rule.body[litIndex]? with
          | none => []
          | some lit =>
            if s.length ≠ lit.args.length then []
            else match unifyArgs lit.args s bindings with
              | none => []
              | some extended => continueBody store rule (litIndex + 1) extended fuel
        here ++ evalSubSols store rule litIndex bindings rest fuel
end

/-- `RelEngine::query`: all solution tuples (full argument lists) for `predicate(pattern)`. -/
def query (store : Store) (predicate : Bytes) (pattern : List (Option Val)) (fuel : Nat := 10000) :
    List (List Val) :=
  evaluateGoal store predicate pattern fuel

/-- The op-40 `resolveQuery` shim: goal `rel(arg, ?Out)`, return the derived output column. -/
def queryBinary (store : Store) (rel : Bytes) (arg : Val) (fuel : Nat := 10000) : List Val :=
  (query store rel [some arg, none] fuel).filterMap
    (fun row => if row.length == 2 then some row[1]! else none)

-- ── the content-type fixture (FlowRVStore seedMimeTable + contentTypeRuleBytes) ──────────────────────
/-- Append one all-variable literal (predicate + variable-index arguments). -/
def appendVarLit (pred : String) (idxs : List UInt8) : Bytes :=
  [UInt8.ofNat pred.length] ++ strBytes pred ++ [UInt8.ofNat idxs.length] ++ idxs.flatMap (fun i => [0, i])

/-- `ctype(P0,T1) :- ext_of(P0,E2), mime(E2,T1)` serialized in the TLV format. -/
def contentTypeRuleBytes : Bytes :=
  [2] ++ appendVarLit "ctype" [0, 1] ++ appendVarLit "ext_of" [0, 2] ++ appendVarLit "mime" [2, 1]

def fixtureStore : Store :=
  [ (encodeTuple [strBytes "edb", strBytes "mime", strBytes "html"], strBytes "text/html"),
    (encodeTuple [strBytes "edb", strBytes "mime", strBytes "css"], strBytes "text/css"),
    (encodeTuple [strBytes "edb", strBytes "mime", strBytes "mjs"], strBytes "application/javascript"),
    (encodeTuple [strBytes "rule", strBytes "ctype", strBytes "0"], contentTypeRuleBytes) ].foldl
    (fun s kv => Store.set s kv.1 kv.2) []

-- ── witness DAG ──────────────────────────────────────────────────────────────────────────────────
open Hidama.WitnessDag
open PlausibleWitnessDag

/-- A two-rung ladder whose L0 fuel is too small for the depth-3 `ctype` derivation, so a resolvable
    query reports a budget hit at L0 and resolves at L1 — the deepening the framework certifies. -/
def ctypeLevels : Array Level := #[
  { idx := 0, walkSteps := 2,  finBound := 256, numInst := 200 },
  { idx := 1, walkSteps := 64, finBound := 256, numInst := 200 }]

/-- The resolved content type of a path, if the engine derives one. -/
def ctypeOf (path : String) (fuel : Nat) : Option Val :=
  (queryBinary fixtureStore (strBytes "ctype") (strBytes path) fuel).head?

/-- Walk: resolve `ctype(path)` at `budget` fuel. A missing answer is a real negative only when the
    full-fuel run also finds nothing; otherwise it is a budget hit (drive the ladder deeper). -/
def ctypeReadback (path : String) (expected : String) (code : Nat) (budget : Nat) : Readback Val :=
  match ctypeOf path budget with
  | some v => { value := v, found := v == strBytes expected, witnessIdx := code,
                budgetHit := v != strBytes expected }
  | none => { value := [], found := false, witnessIdx := 0, budgetHit := (ctypeOf path 10000).isSome }

def ctypeCandidate (path expected : String) (code : Nat) (lvl : Level) (candidate : Nat) : Bool :=
  candidate == code && (ctypeReadback path expected code lvl.walkSteps).found

/-- Node: `ctype(path)` resolves to `expected`. -/
def ctypeNode (path expected : String) (code : Nat) : Node Val :=
  { query := s!"ctype({path}) = {expected}", readback := ctypeReadback path expected code,
    candidate := ctypeCandidate path expected code, levels := ctypeLevels, expect := .found code }

/-- Planted-false node: a path the fixture cannot resolve (no extension, or unknown type) must
    resolve to `provablyNone`, not a wrong value. -/
def ctypeMissNode (path : String) : Node Val :=
  { query := s!"ctype({path}) has no solution", levels := ctypeLevels, expect := .provablyNone,
    readback := fun _ =>
      { value := [], found := false, witnessIdx := 0, budgetHit := (ctypeOf path 10000).isSome },
    candidate := fun _ _ => false }

def nodeHtml : Node Val := ctypeNode "/index.html" "text/html" 11
def nodeCss : Node Val := ctypeNode "/site/main.css" "text/css" 12
def nodeMjs : Node Val := ctypeNode "/app.mjs" "application/javascript" 13
def nodeNoExt : Node Val := ctypeMissNode "/README"
def nodeUnknown : Node Val := ctypeMissNode "/archive.zzz"

-- The deserializer recovers the fixture rule: a 2-literal body over 3 variables.
#guard (deserializeRule contentTypeRuleBytes).isSome
#guard (deserializeRule contentTypeRuleBytes |>.map (·.body.length)) == some 2
#guard (deserializeRule contentTypeRuleBytes |>.map (·.varCount)) == some 3

-- ext_of / mime steps resolve as the C++ fixture expects.
#guard extensionOf (strBytes "/index.html") == strBytes "html"
#guard extensionOf (strBytes "/README") == strBytes ""
#guard queryBinary fixtureStore (strBytes "mime") (strBytes "html") == [strBytes "text/html"]

-- The content-type witnesses resolve (ladder: L0 budget hit, L1 found); the miss controls do not.
#guard nodeHtml.holds
#guard nodeCss.holds
#guard nodeMjs.holds
#guard nodeNoExt.holds
#guard nodeUnknown.holds

-- Direct end-to-end check, mirroring the C++ FlowRVStore fixture (ctype("/index.html") = text/html).
#guard ctypeOf "/index.html" 10000 == some (strBytes "text/html")

end Hidama.RelEngine
