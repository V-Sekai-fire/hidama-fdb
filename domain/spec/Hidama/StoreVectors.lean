import Hidama.Tuple
import Hidama.RelationalStore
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

/-! ## Rows and the catalog

Bytes from Python's `fdb.tuple` (the fork's `bindings/python`), so the catalog root and the row layout
are pinned by a second implementation. -/

open Hidama.RelationalStore
open Hidama.Storage (keyLe keyLt)

def hexDigit (character : Char) : Nat :=
  if character.isDigit then character.toNat - '0'.toNat else character.toLower.toNat - 'a'.toNat + 10

def bytesOfHex (text : String) : List UInt8 :=
  ((text.splitOn " ").filter (· ≠ "")).map fun token =>
    UInt8.ofNat (token.foldl (fun value character => value * 16 + hexDigit character) 0)

def greeting (valueColumns : List Column) : Layout :=
  { name := "greeting", keyColumns := [⟨"id", .bytes⟩], valueColumns }

def greetingVersion0 : Entry :=
  { space := 7, relation := 1, version := 0, layout := greeting [⟨"count", .integer⟩] }

def greetingVersion1 : Entry :=
  { space := 7, relation := 1, version := 1,
    layout := greeting [⟨"count", .integer⟩, ⟨"label", .string⟩] }

def pinnedExample : Entry :=
  { space := 0, relation := -1, version := 0,
    layout := { name := "pinned_example", keyColumns := [⟨"island", .integer⟩],
                valueColumns := [⟨"epoch", .integer⟩] } }

def sameRow (decoded : Option Row) (expected : Row) : Bool :=
  match decoded with
  | some row => row.space == expected.space && row.relation == expected.relation &&
      row.version == expected.version && row.key == expected.key && row.value == expected.value
  | none => false

def sameEntry (decoded : Option Entry) (expected : Entry) : Bool :=
  match decoded with
  | some entry => entry.space == expected.space && entry.relation == expected.relation &&
      entry.version == expected.version && entry.layout == expected.layout
  | none => false

/-- Each check is a name and whether it holds. -/
def rowChecks : List (String × Bool) :=
  let root := metaSchemaEntry.row
  let catalog0 := Catalog.add [] greetingVersion0
  let catalog1 := catalog0.bind (Catalog.add · greetingVersion1)
  let catalogPinned := catalog1.bind (Catalog.add · pinnedExample)
  let greetingKey := bytesOfHex "15 07 15 01 01 00 FF 01 00"
  let greetingValue0 := bytesOfHex "14 15 2A"
  let greetingValue1 := bytesOfHex "15 01 15 2A 02 68 69 00"
  let greetingRow0 : Row :=
    { space := 7, relation := 1, version := 0, key := [.bytes [0x00, 0x01]], value := [.integer 42] }
  let greetingRow1 : Row := { greetingRow0 with version := 1, value := [.integer 42, .string "hi"] }
  let keyChange : Entry :=
    { greetingVersion1 with
      version := 2, layout := { greetingVersion1.layout with keyColumns := [⟨"id", .integer⟩] } }
  let decode := fun (catalog : Option Catalog) key value => catalog.bind (decodeRow · key value)
  [ ("meta-schema row key", root.keyBytes == bytesOfHex "14 14 14 14"),
    ("meta-schema row value", root.valueBytes == bytesOfHex ("14 02 73 63 68 65 6D 61 00 05 05 02 72 " ++
      "65 6C 61 74 69 6F 6E 00 15 14 00 05 02 76 65 72 73 69 6F 6E 00 15 14 00 00 05 05 02 6E 61 6D " ++
      "65 00 15 02 00 05 02 6B 65 79 5F 63 6F 6C 75 6D 6E 73 00 15 05 00 05 02 76 61 6C 75 65 5F 63 " ++
      "6F 6C 75 6D 6E 73 00 15 05 00 00")),
    ("meta-schema row describes itself", sameEntry
      ((decodeRow [] root.keyBytes root.valueBytes).bind Entry.ofRow) metaSchemaEntry),
    ("schema row key of a space relation", greetingVersion0.row.keyBytes == bytesOfHex "15 07 14 15 01 14"),
    ("schema row value of a space relation", greetingVersion0.row.valueBytes == bytesOfHex
      ("14 02 67 72 65 65 74 69 6E 67 00 05 05 02 69 64 00 15 01 00 00 05 05 02 63 6F 75 6E 74 00 " ++
       "15 14 00 00")),
    ("schema row key of a pinned relation", pinnedExample.row.keyBytes == bytesOfHex "14 14 13 FE 14"),
    ("a schema row reads back as its entry", sameEntry
      (decode catalog0 greetingVersion0.row.keyBytes greetingVersion0.row.valueBytes |>.bind Entry.ofRow)
      greetingVersion0),
    ("catalog grows by schema rows", catalogPinned.isSome),
    ("row key", greetingRow0.keyBytes == greetingKey),
    ("row value", greetingRow0.valueBytes == greetingValue0),
    ("row decodes", sameRow (decode catalog0 greetingKey greetingValue0) greetingRow0),
    ("old row decodes after a catalog change", sameRow (decode catalog1 greetingKey greetingValue0) greetingRow0),
    ("new row decodes", sameRow (decode catalog1 greetingKey greetingValue1) greetingRow1),
    ("a row of an unknown version is rejected", (decode catalog0 greetingKey greetingValue1).isNone),
    ("planted: raw bytes typed 0x02 in a bytes column are rejected",
      (decode catalog1 (bytesOfHex "15 07 15 01 02 61 62 00") greetingValue0).isNone),
    ("control: the planted key reads under a string id column",
      (decode (Catalog.add [] { greetingVersion0 with
        layout := { greetingVersion0.layout with keyColumns := [⟨"id", .string⟩] } })
        (bytesOfHex "15 07 15 01 02 61 62 00") greetingValue0).isSome),
    ("a version-1 row in version-0 shape is rejected",
      (decode catalog1 greetingKey (bytesOfHex "15 01 15 2A")).isNone),
    ("a new version that changes the key columns is refused",
      (catalog1.bind (Catalog.add · keyChange)).isNone),
    ("a version of schema that appends a value column is accepted",
      (Catalog.add [] { metaSchemaEntry with version := 1, layout := { metaSchema with
        valueColumns := metaSchema.valueColumns ++ [⟨"comment", .string⟩] } }).isSome),
    ("a version of schema that drops a root column is refused",
      (Catalog.add [] { metaSchemaEntry with version := 1, layout := { metaSchema with
        valueColumns := metaSchema.valueColumns.take 2 } }).isNone),
    ("a reused version is refused", (catalog1.bind (Catalog.add · greetingVersion1)).isNone),
    ("a pinned layout outside space 0 is refused",
      (catalog1.bind (Catalog.add · { pinnedExample with space := 7 })).isNone),
    ("a pinned row in a space decodes with space 0's layout", sameRow
      (decode catalogPinned (bytesOfHex "15 07 13 FE 15 03") (bytesOfHex "14 15 05"))
      { space := 7, relation := -1, version := 0, key := [.integer 3], value := [.integer 5] }),
    ("a row lies in its relation's range", keyLe (pack [.integer 7, .integer 1]) greetingKey &&
      keyLt greetingKey (pack [.integer 7, .integer 1] ++ [0xFF])),
    ("a row lies outside another relation's range",
      !(keyLe (pack [.integer 7, .integer 2]) greetingKey &&
        keyLt greetingKey (pack [.integer 7, .integer 2] ++ [0xFF]))) ]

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
  for (name, holds) in rowChecks do
    if !holds then
      IO.println s!"store-vectors FAIL row: {name}"
      failures := failures + 1
  if failures > 0 then
    IO.println s!"store-vectors: {failures} failures"
    return 1
  IO.println s!"store-vectors PASS: {encodings.length} encodings pack and unpack, {fdbOrder.length} tuples ascend in FDB order, {rejected.length} non-store encodings rejected (planted raw bytes typed 0x02 caught), {rowChecks.length} row and catalog checks hold (planted string in a bytes column caught)"
  return 0

end Hidama.StoreVectors

def main : IO UInt32 := Hidama.StoreVectors.run
