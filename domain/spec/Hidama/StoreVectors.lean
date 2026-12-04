import Hidama.Tuple
import Hidama.EntityPacket
/-!
# hidama — known vectors of the relational store v1 format (`lake exe store-vectors`)

The gate the C++ codec and every FDB client meet: tuples and the bytes FDB's standard tuple layer
gives them.

* **Encodings.** Each tuple packs to its listed bytes, and those bytes unpack to the tuple. The
  vectors are the test cases of FDB's `design/tuple.md` and encodings computed with FDB's Python
  binding (`fdb.tuple`, Apache-2.0, which imports and packs without `libfdb_c`). At ±(2^64 − 1) the
  Python encoder writes the arbitrary-precision codes `0x1D`/`0x0B`; the vectors follow
  `design/tuple.md`, Java and Go (`0x1C`/`0x0C`), which the Python decoder also reads.
* **Order.** The tuples of `fdbOrder` are listed in FDB's tuple order (`fdb.tuple.compare`); their
  packed bytes must ascend.
* **Rejected.** Bytes no store key or value may hold must not unpack. Raw bytes typed `0x02`
  (Unicode string) are the planted control: the gate passes only while they are caught.
-/

namespace Hidama.StoreVectors

open Hidama.TupleCodec

structure Encoding where
  name : String
  tuple : List Element
  bytes : List UInt8

def encodings : List Encoding := [
  ⟨"tuple.md byte string", [.bytes [0x66, 0x6F, 0x6F, 0x00, 0x62, 0x61, 0x72]],
    [0x01, 0x66, 0x6F, 0x6F, 0x00, 0xFF, 0x62, 0x61, 0x72, 0x00]⟩,
  ⟨"tuple.md unicode string", [.string "F\xd4O\x00bar"],
    [0x02, 0x46, 0xC3, 0x94, 0x4F, 0x00, 0xFF, 0x62, 0x61, 0x72, 0x00]⟩,
  ⟨"tuple.md nested tuple, without its null",
    [.nested [.bytes [0x66, 0x6F, 0x6F, 0x00, 0x62, 0x61, 0x72], .nested []]],
    [0x05, 0x01, 0x66, 0x6F, 0x6F, 0x00, 0xFF, 0x62, 0x61, 0x72, 0x00, 0x05, 0x00, 0x00]⟩,
  ⟨"tuple.md integer", [.integer (-5551212)], [0x11, 0xAB, 0x4B, 0x93]⟩,
  ⟨"('foo', 1)", [.string "foo", .integer 1], [0x02, 0x66, 0x6F, 0x6F, 0x00, 0x15, 0x01]⟩,
  ⟨"empty tuple", [], []⟩,
  ⟨"empty byte string", [.bytes []], [0x01, 0x00]⟩,
  ⟨"empty string", [.string ""], [0x02, 0x00]⟩,
  ⟨"empty nested tuple", [.nested []], [0x05, 0x00]⟩,
  ⟨"byte string of zeros", [.bytes [0x00, 0x00]], [0x01, 0x00, 0xFF, 0x00, 0xFF, 0x00]⟩,
  ⟨"byte string with 0xFF", [.bytes [0xFF, 0x00, 0xFF]], [0x01, 0xFF, 0x00, 0xFF, 0xFF, 0x00]⟩,
  ⟨"string beyond the BMP", [.string (String.singleton (Char.ofNat 0x10348))],
    [0x02, 0xF0, 0x90, 0x8D, 0x88, 0x00]⟩,
  ⟨"nested in nested", [.nested [.nested [.integer 1, .string "a"], .bytes [0x78]]],
    [0x05, 0x05, 0x15, 0x01, 0x02, 0x61, 0x00, 0x00, 0x01, 0x78, 0x00, 0x00]⟩,
  ⟨"zero", [.integer 0], [0x14]⟩,
  ⟨"one", [.integer 1], [0x15, 0x01]⟩,
  ⟨"minus one", [.integer (-1)], [0x13, 0xFE]⟩,
  ⟨"255", [.integer 255], [0x15, 0xFF]⟩,
  ⟨"256", [.integer 256], [0x16, 0x01, 0x00]⟩,
  ⟨"-255", [.integer (-255)], [0x13, 0x00]⟩,
  ⟨"-256", [.integer (-256)], [0x12, 0xFE, 0xFF]⟩,
  ⟨"2^32 - 1", [.integer 4294967295], [0x18, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"2^32", [.integer 4294967296], [0x19, 0x01, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"i64 max", [.integer 9223372036854775807],
    [0x1C, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"i64 min", [.integer (-9223372036854775808)],
    [0x0C, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"2^63", [.integer 9223372036854775808], [0x1C, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"u64 max - 1", [.integer 18446744073709551614],
    [0x1C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]⟩,
  ⟨"u64 max (Python encodes 1D 08 FF..)", [.integer 18446744073709551615],
    [0x1C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"minus u64 max (Python encodes 0B F7 00..)", [.integer (-18446744073709551615)],
    [0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"double 0.0", [.double 0x0000000000000000], [0x21, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"double -0.0", [.double 0x8000000000000000], [0x21, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"double 1.0", [.double 0x3FF0000000000000], [0x21, 0xBF, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"double -1.0", [.double 0xBFF0000000000000], [0x21, 0x40, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"double +inf", [.double 0x7FF0000000000000], [0x21, 0xFF, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"double -inf", [.double 0xFFF0000000000000], [0x21, 0x00, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"double NaN", [.double 0x7FF8000000000000], [0x21, 0xFF, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"double -NaN", [.double 0xFFF8000000000000], [0x21, 0x00, 0x07, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"double smallest subnormal", [.double 0x0000000000000001],
    [0x21, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]⟩,
  ⟨"false", [.boolean false], [0x26]⟩,
  ⟨"true", [.boolean true], [0x27]⟩,
  ⟨"space, relation, key columns", [.integer 0, .integer 7, .integer 42, .bytes [0x00, 0x01]],
    [0x14, 0x15, 0x07, 0x15, 0x2A, 0x01, 0x00, 0xFF, 0x01, 0x00]⟩
]

/-- Tuples in FDB's tuple order: each sorts strictly below the next. -/
def fdbOrder : List (List Element) := [
  [.bytes []], [.bytes [], .integer 0], [.bytes [0x00]], [.bytes [0x00, 0x00]], [.bytes [0x00, 0xFF]],
  [.bytes [0x01]], [.bytes [0xFF]],
  [.string ""], [.string "a"], [.string "a", .bytes []], [.string "a\x00"], [.string "b"],
  [.string "\xd4"], [.string (String.singleton (Char.ofNat 0x10348))],
  [.nested []], [.nested [.bytes []]], [.nested [.bytes [0x00]]], [.nested [.integer 0]],
  [.nested [.integer 0], .bytes []], [.nested [.integer 0, .integer 0]], [.nested [.integer 1]],
  [.integer (-18446744073709551615)], [.integer (-9223372036854775808)], [.integer (-256)],
  [.integer (-255)], [.integer (-1)], [.integer 0], [.integer 0, .bytes []], [.integer 1],
  [.integer 255], [.integer 256], [.integer 9223372036854775807], [.integer 9223372036854775808],
  [.integer 18446744073709551615],
  [.double 0xFFF8000000000000], [.double 0xFFF0000000000000], [.double 0xBFF0000000000000],
  [.double 0x8000000000000001], [.double 0x8000000000000000], [.double 0x0000000000000000],
  [.double 0x0000000000000001], [.double 0x3FF0000000000000], [.double 0x7FF0000000000000],
  [.double 0x7FF8000000000000],
  [.boolean false], [.boolean true]
]

structure Rejected where
  name : String
  bytes : List UInt8

def rejected : List Rejected := [
  ⟨"planted: raw bytes typed 0x02, not UTF-8", [0x02, 0xC3, 0x28, 0x00]⟩,
  ⟨"planted: raw bytes typed 0x02, high bytes", [0x02, 0xFF, 0xFE, 0x00]⟩,
  ⟨"null (no NULLs in the store)", [0x00]⟩,
  ⟨"null inside a nested tuple", [0x05, 0x00, 0xFF, 0x00]⟩,
  ⟨"tuple.md nested test case, with its null",
    [0x05, 0x01, 0x66, 0x6F, 0x6F, 0x00, 0xFF, 0x62, 0x61, 0x72, 0x00, 0x00, 0xFF, 0x05, 0x00, 0x00]⟩,
  ⟨"Python's u64 max: arbitrary-precision 0x1D", [0x1D, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]⟩,
  ⟨"Python's minus u64 max: arbitrary-precision 0x0B",
    [0x0B, 0xF7, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]⟩,
  ⟨"zero in one byte (not minimal)", [0x15, 0x00]⟩,
  ⟨"one in two bytes (not minimal)", [0x16, 0x00, 0x01]⟩,
  ⟨"negative zero in one byte (not minimal)", [0x13, 0xFF]⟩,
  ⟨"truncated integer", [0x1C, 0xFF]⟩,
  ⟨"truncated double", [0x21, 0x00, 0x00]⟩,
  ⟨"unterminated byte string", [0x01, 0x66, 0x6F, 0x6F]⟩,
  ⟨"escaped zero, then no terminator", [0x01, 0x61, 0x00, 0xFF]⟩,
  ⟨"unterminated nested tuple", [0x05, 0x01, 0x61, 0x00]⟩,
  ⟨"float32 (tuple.md -42f, not in the store's set)", [0x20, 0x3D, 0xD7, 0xFF, 0xFF]⟩,
  ⟨"UUID (not in the store's set)",
    [0x30, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F]⟩,
  ⟨"96-bit versionstamp (not in the store's set)",
    [0x33, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x03]⟩,
  ⟨"deprecated nested tuple 0x03", [0x03, 0x04]⟩,
  ⟨"escape byte as a type code", [0xFF]⟩
]

def hexOf (bytes : List UInt8) : String := EntityPacket.hex bytes.toArray

def run : IO UInt32 := do
  let mut failures := 0
  for vector in encodings do
    let packed := pack vector.tuple
    if packed != vector.bytes then
      IO.println s!"store-vectors FAIL pack {vector.name}: expected {hexOf vector.bytes}, packed {hexOf packed}"
      failures := failures + 1
    if !(unpack vector.bytes == some vector.tuple) then
      IO.println s!"store-vectors FAIL unpack {vector.name}: {hexOf vector.bytes} unpacks to {repr (unpack vector.bytes)}"
      failures := failures + 1
  for (lower, upper) in fdbOrder.zip fdbOrder.tail do
    if !lexLt (pack lower) (pack upper) then
      IO.println s!"store-vectors FAIL order: {repr lower} packs to {hexOf (pack lower)}, not below {repr upper} at {hexOf (pack upper)}"
      failures := failures + 1
  for vector in rejected do
    if let some tuple := unpack vector.bytes then
      IO.println s!"store-vectors FAIL reject {vector.name}: {hexOf vector.bytes} unpacks to {repr tuple}"
      failures := failures + 1
  if failures > 0 then
    IO.println s!"store-vectors: {failures} failures"
    return 1
  IO.println s!"store-vectors PASS: {encodings.length} encodings pack and unpack, {fdbOrder.length} tuples ascend in FDB order, {rejected.length} non-store encodings rejected (planted raw bytes typed 0x02 caught)"
  return 0

end Hidama.StoreVectors

def main : IO UInt32 := Hidama.StoreVectors.run
