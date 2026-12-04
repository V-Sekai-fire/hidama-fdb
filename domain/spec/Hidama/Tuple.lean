import Hidama.Types
/-!
# hidama — order-preserving tuple-layer KEY codec (spec)

A tuple (positional list of attribute byte-strings) is encoded into one `Key` whose
byte-lexicographic order matches the tuple order. Self-delimiting: each element has its
`0x00` bytes stuffed to `0x00 0xFF` and is closed by the terminator `0x00 0x01`. Because the
terminator's second byte `0x01` is below the stuffing marker `0xFF`, a prefix element/tuple
sorts below a longer one — the property that makes range scans correct. The spec carries the
round trip (`decode ∘ encode = id`) and `decide` controls for order preservation.
-/
namespace Hidama.TupleCodec

/-- A tuple: positional attribute byte-strings (each an attribute's raw bytes). -/
abbrev Tuple := List (List UInt8)

/-- Stuff each `0x00` to `0x00 0xFF` so the lone terminator `0x00 _` stays unambiguous. -/
def escape : List UInt8 → List UInt8
  | [] => []
  | b :: rest => if b = 0 then 0 :: 0xFF :: escape rest else b :: escape rest

def encElem (e : List UInt8) : Key := escape e ++ [0, 1]

def encode : Tuple → Key
  | [] => []
  | e :: es => encElem e ++ encode es

/-- Parse one escaped element and its terminator, returning the element and the remaining bytes. -/
def parseElem : List UInt8 → Option (List UInt8 × List UInt8)
  | [] => none
  | b :: rest =>
      if b = 0 then
        match rest with
        | [] => none
        | c :: rest2 =>
            if c = 1 then some ([], rest2)
            else if c = 0xFF then (parseElem rest2).map (fun p => (0 :: p.1, p.2))
            else none
      else (parseElem rest).map (fun p => (b :: p.1, p.2))

/-- `fuel` bounds the element count so recursion is structural on `Nat`. -/
def decodeFuel : Nat → List UInt8 → Option Tuple
  | 0, _ => none
  | n + 1, input =>
      if input = [] then some []
      else (parseElem input).bind (fun p => (decodeFuel n p.2).map (fun es => p.1 :: es))

def decode (k : Key) : Option Tuple :=
  decodeFuel (k.length + 1) k

/-- A content byte (`≠ 0`) is consumed verbatim and prepended to the parse of the tail. -/
theorem parseElem_cons_ne (a : UInt8) (t : List UInt8) (ha : a ≠ 0) :
    parseElem (a :: t) = (parseElem t).map (fun p => (a :: p.1, p.2)) := by
  rw [parseElem.eq_def]; dsimp only; rw [ite_eq_right ha]

/-- Parsing an encoded element off the front recovers it and leaves the trailing bytes intact. -/
theorem parseElem_escape (e : List UInt8) :
    ∀ rest, parseElem (escape e ++ 0 :: 1 :: rest) = some (e, rest) := by
  induction e with
  | nil => intro rest; simp (config := { decide := true }) [escape, parseElem]
  | cons a e' ih =>
      intro rest
      by_cases ha : a = 0
      · subst ha
        simp (config := { decide := true }) [escape, parseElem, ih, Option.map]
      · have hW : escape (a :: e') ++ 0 :: 1 :: rest = a :: (escape e' ++ 0 :: 1 :: rest) := by
          simp [escape, ha]
        rw [hW, parseElem_cons_ne a _ ha, ih]
        simp [Option.map]

theorem length_le_encode (t : Tuple) : t.length ≤ (encode t).length := by
  induction t with
  | nil => simp [encode]
  | cons e es ih =>
      simp only [encode, encElem, List.length_append, List.length_cons, List.length_nil]
      omega

theorem decodeFuel_encode (t : Tuple) :
    ∀ n, t.length < n → decodeFuel n (encode t) = some t := by
  induction t with
  | nil =>
      intro n hn
      cases n with
      | zero => omega
      | succ m => simp [encode, decodeFuel]
  | cons e es ih =>
      intro n hn
      cases n with
      | zero => omega
      | succ m =>
          have hlt : es.length < m := by
            have : (e :: es).length = es.length + 1 := rfl
            omega
          have henc : encode (e :: es) = escape e ++ 0 :: 1 :: encode es := by
            simp [encode, encElem, List.append_assoc]
          have hne : escape e ++ 0 :: 1 :: encode es ≠ [] := by
            cases escape e with
            | nil => simp
            | cons x xs => simp
          rw [henc]
          simp only [decodeFuel]
          rw [ite_eq_right hne, parseElem_escape]
          simp [Option.bind, Option.map, ih m hlt]

/-- Round trip: decoding an encoded tuple returns exactly that tuple. -/
theorem decode_encode (t : Tuple) : decode (encode t) = some t := by
  have h := length_le_encode t
  exact decodeFuel_encode t ((encode t).length + 1) (by omega)

/-- Byte-lexicographic order on keys (unsigned). -/
def lexLt : List UInt8 → List UInt8 → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | x :: xs, y :: ys =>
      if x.toNat < y.toNat then true
      else if y.toNat < x.toNat then false
      else lexLt xs ys

/-- Tuple order: elementwise `lexLt`, a prefix tuple below a longer one. -/
def tupleLt : Tuple → Tuple → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | x :: xs, y :: ys =>
      if lexLt x y then true
      else if lexLt y x then false
      else tupleLt xs ys

-- Order-preservation controls: a prefix tuple sorts below a longer one, and the terminator
-- `0x01` sits below the stuffed `0xFF`, so `[A] < [A\x00]` is preserved under `encode`.
example : tupleLt [[0x41]] [[0x41, 0x00]] = true := by decide
example : lexLt (encode [[0x41]]) (encode [[0x41, 0x00]]) = true := by decide
example : tupleLt [[0x41]] [[0x42]] = true := by decide
example : lexLt (encode [[0x41]]) (encode [[0x42]]) = true := by decide

/-! ## Typed elements

The store's elements carry FDB tuple-layer types. This codec has no type codes, so `pack` reduces
each element to the bytes its callers write today and encodes those. -/

inductive Element where
  | bytes (value : List UInt8)
  | string (value : String)
  | nested (elements : List Element)
  | integer (value : Int)
  | double (bits : UInt64)
  | boolean (value : Bool)
  deriving Repr, BEq, Inhabited

mutual
def Element.payload : Element → List UInt8
  | .bytes value => value
  | .string value => value.toUTF8.toList
  | .nested elements => Element.payloads elements
  | .integer value =>
      (List.range 8).reverse.map fun index => UInt8.ofNat ((value % 2 ^ 64).toNat >>> (8 * index))
  | .double bits => (List.range 8).reverse.map fun index => UInt8.ofNat (bits.toNat >>> (8 * index))
  | .boolean value => [if value then 1 else 0]

def Element.payloads : List Element → List UInt8
  | [] => []
  | element :: rest => encElem (Element.payload element) ++ Element.payloads rest
end

def pack (elements : List Element) : Key := encode (elements.map Element.payload)

def unpack (key : Key) : Option (List Element) := (decode key).map (·.map Element.bytes)

end Hidama.TupleCodec
