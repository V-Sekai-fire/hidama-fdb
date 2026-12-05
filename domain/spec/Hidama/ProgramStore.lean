import Hidama.RelationalStore
import Hidama.Sha256
/-!
# hidama — programs as `program` rows over content-addressed blobs (spec)

Programs are facts (`docs/design/one-engine.md`, tier 0). A `program` row names one program by an
integer id and gives its kind, its program version and the SHA-256 of a blob. A blob is a
`blob_size` row (total length, chunk count) and `blob` rows (one chunk each), all keyed by the
SHA-256 of the whole content. These are catalogued relations: their ids and layouts come from
`schema` rows, so this spec fixes only the headings a loader recognizes, by relation name. The ids in
the cases are fixtures; step 3b assigns the real ones.

- **Kind**: 1 is the resolved program. Every other kind is reserved, so a loader refuses it.
- **Program version**: a value column, separate from the row's catalog version. The loader watches
  one key per program, and a new version rewrites that key.
- **Chunks**: a converted guest is megabytes, and FDB refuses a value over 100,000 bytes. So the
  content splits into chunks of `chunkSize` bytes, the last one shorter, and each chunk is one value.
  The split is canonical, so one content has one set of rows. The casync chunks of
  `Hidama/Asset.lean` are not this convention: they are keyed by SHA-512/256 under raw tags outside
  the catalog.
- **Size row**: a separate relation, because a column holds one type family, so chunk 0 cannot also
  hold integers. Without the count a lost last chunk would be invisible.
- **Empty blob**: allowed. Its size row says length 0 and 0 chunks, and it has no `blob` rows.
- **Blob space**: a program's blob is in the program row's space.

A loader refuses in this order, and the first failing check names the refusal: the row does not
decode under the catalog; it is not a row of a `program` relation; its kind is unknown; its hash is
not 32 bytes; no `blob_size` row in its space has that key; the size row's count is not the canonical
count for its length; a chunk row lies outside the count; a chunk is over `chunkSize`; a chunk inside
the count is missing; a chunk is not its canonical length; the concatenated content does not hash to
the key. The loader hashes the content again, because a store holds whatever a writer put under a key.
-/
namespace Hidama.ProgramStore

open Hidama.TupleCodec Hidama.RelationalStore

def programLayout : Layout :=
  { name := "program", keyColumns := [⟨"program", .integer⟩],
    valueColumns := [⟨"kind", .integer⟩, ⟨"version", .integer⟩, ⟨"sha256", .bytes⟩] }

def blobLayout : Layout :=
  { name := "blob", keyColumns := [⟨"sha256", .bytes⟩, ⟨"chunk", .integer⟩],
    valueColumns := [⟨"content", .bytes⟩] }

def blobSizeLayout : Layout :=
  { name := "blob_size", keyColumns := [⟨"sha256", .bytes⟩],
    valueColumns := [⟨"length", .integer⟩, ⟨"chunks", .integer⟩] }

/-- FDB's value size limit (Known Limitations in FDB's documentation). -/
def fdbValueLimit : Nat := 100000

/-- 48 KiB. The tuple layer writes each 0x00 of a byte string as two bytes, so a chunk packs to at
    most 2 × 49,152 + 12 bytes with its catalog version: 98,316, under `fdbValueLimit`. -/
def chunkSize : Nat := 49152

def chunkCountOf (length : Nat) : Nat := (length + chunkSize - 1) / chunkSize

def chunkLengthAt (length index : Nat) : Nat := min chunkSize (length - index * chunkSize)

def hashLength : Nat := 32

inductive ProgramKind where
  | resolved
  deriving DecidableEq, Repr

def ProgramKind.number : ProgramKind → Int
  | .resolved => 1

def ProgramKind.ofNumber : Int → Option ProgramKind
  | .ofNat 1 => some .resolved
  | _ => none

/-- Later versions of a heading may append value columns, as `schema`'s own versions do. -/
def extendsHeading (layout heading : Layout) : Bool :=
  layout.name == heading.name && layout.keyColumns == heading.keyColumns &&
    heading.valueColumns.isPrefixOf layout.valueColumns

def layoutOf (catalog : Catalog) (row : Row) : Option Layout :=
  catalog.lookup row.space row.relation row.version

def hasHeading (catalog : Catalog) (heading : Layout) (row : Row) : Bool :=
  (layoutOf catalog row).any (extendsHeading · heading)

inductive Refusal where
  | undecodable
  | notProgram
  | unknownKind
  | hashLength
  | blobAbsent
  | blobLength
  | chunkExtra
  | chunkOversize
  | chunkMissing
  | chunkLength
  | blobMismatch
  deriving DecidableEq, Repr

def Refusal.text : Refusal → String
  | .undecodable => "undecodable"
  | .notProgram => "not-program"
  | .unknownKind => "unknown-kind"
  | .hashLength => "hash-length"
  | .blobAbsent => "blob-absent"
  | .blobLength => "blob-length"
  | .chunkExtra => "chunk-extra"
  | .chunkOversize => "chunk-oversize"
  | .chunkMissing => "chunk-missing"
  | .chunkLength => "chunk-length"
  | .blobMismatch => "blob-mismatch"

structure Program where
  space : Nat
  program : Int
  kind : ProgramKind
  version : Int
  hash : List UInt8
  content : List UInt8

/-- Rows that a store holds. A write replaces the row with the same key, as an FDB set does. -/
abbrev Rows := List Row

def sameKey (row other : Row) : Bool :=
  row.space == other.space && row.relation == other.relation && row.key == other.key

def writeRow (rows : Rows) (row : Row) : Rows := row :: rows.filter (!sameKey · row)

def clearKey (rows : Rows) (key : Key) : Rows := rows.filter (·.keyBytes != key)

def findSize (catalog : Catalog) (rows : Rows) (space : Nat) (hash : List UInt8) : Option (Int × Int) :=
  match rows.find? (fun row => row.space == space && row.key == [.bytes hash] &&
      hasHeading catalog blobSizeLayout row) with
  | some { value := .integer length :: .integer count :: _, .. } => some (length, count)
  | _ => none

def chunkRows (catalog : Catalog) (rows : Rows) (space : Nat) (hash : List UInt8) :
    List (Int × List UInt8) :=
  rows.filterMap fun row =>
    match row.key, row.value with
    | [.bytes key, .integer index], .bytes content :: _ =>
        if row.space == space && key == hash && hasHeading catalog blobLayout row then some (index, content)
        else none
    | _, _ => none

def findChunk (chunks : List (Int × List UInt8)) (index : Nat) : Option (List UInt8) :=
  (chunks.find? (·.1 == (index : Int))).map (·.2)

def assembleBlob (_catalog : Catalog) (_rows : Rows) (_space : Nat) (_hash : List UInt8) :
    Except Refusal (List UInt8) :=
  .error .blobAbsent

def loadRow (catalog : Catalog) (rows : Rows) (row : Row) : Except Refusal Program :=
  match hasHeading catalog programLayout row, row.key, row.value with
  | true, [.integer program], .integer kindNumber :: .integer version :: .bytes hash :: _ =>
      match ProgramKind.ofNumber kindNumber with
      | none => .error .unknownKind
      | some kind =>
          if hash.length ≠ hashLength then .error .hashLength
          else match assembleBlob catalog rows row.space hash with
            | .ok content => .ok { space := row.space, program, kind, version, hash, content }
            | .error reason => .error reason
  | _, _, _ => .error .notProgram

def loadProgram (catalog : Catalog) (rows : Rows) (key : Key) (value : Val) : Except Refusal Program :=
  match decodeRow catalog key value with
  | some row => loadRow catalog rows row
  | none => .error .undecodable

end Hidama.ProgramStore
