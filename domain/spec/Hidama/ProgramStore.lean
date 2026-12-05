import Hidama.RelationalStore
import Hidama.Sha256
/-!
# hidama — programs as `program` rows over content-addressed blobs (spec)

Programs are facts (`docs/design/one-engine.md`, tier 0). A `program` row names one program by an
integer id and gives its kind, its program version and the SHA-256 of a blob. A `blob` row holds the
content under its own SHA-256. Both are catalogued relations: their ids and layouts come from `schema`
rows, so this spec fixes only the headings a loader recognizes, by relation name. The ids in the cases
are fixtures; step 3b assigns the real ones.

- **Kind**: 1 is the resolved program. Every other kind is reserved, so a loader refuses it.
- **Program version**: a value column, separate from the row's catalog version. The loader watches
  one key per program, and a new version rewrites that key.
- **Blob**: one value holds the whole content, so FDB's value size limit caps a blob. The casync
  chunks of `Hidama/Asset.lean` are not this convention: they are keyed by SHA-512/256 under raw tags
  outside the catalog.
- **Blob space**: a program's blob is in the program row's space.

A loader refuses in this order, and the first failing check names the refusal: the row does not
decode under the catalog; it is not a row of a `program` relation; its kind is unknown; its hash is
not 32 bytes; no `blob` row in its space has that key; the blob's content does not hash to it. The
loader hashes the content again, because a store holds whatever a writer put under a key.
-/
namespace Hidama.ProgramStore

open Hidama.TupleCodec Hidama.RelationalStore

def programLayout : Layout :=
  { name := "program", keyColumns := [⟨"program", .integer⟩],
    valueColumns := [⟨"kind", .integer⟩, ⟨"version", .integer⟩, ⟨"sha256", .bytes⟩] }

def blobLayout : Layout :=
  { name := "blob", keyColumns := [⟨"sha256", .bytes⟩], valueColumns := [⟨"content", .bytes⟩] }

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
  | blobMismatch
  deriving DecidableEq, Repr

def Refusal.text : Refusal → String
  | .undecodable => "undecodable"
  | .notProgram => "not-program"
  | .unknownKind => "unknown-kind"
  | .hashLength => "hash-length"
  | .blobAbsent => "blob-absent"
  | .blobMismatch => "blob-mismatch"

structure Program where
  space : Nat
  program : Int
  kind : ProgramKind
  version : Int
  hash : List UInt8
  content : List UInt8

/-- Rows that a store holds, latest write first, so a later write to a key hides an earlier one. -/
abbrev Rows := List Row

def findBlob (catalog : Catalog) (rows : Rows) (space : Nat) (hash : List UInt8) : Option Row :=
  rows.find? fun row => row.space == space && row.key == [.bytes hash] && hasHeading catalog blobLayout row

def loadRow (_catalog : Catalog) (_rows : Rows) (row : Row) : Except Refusal Program :=
  .ok { space := row.space, program := 0, kind := .resolved, version := 0, hash := [], content := [] }

def loadProgram (catalog : Catalog) (rows : Rows) (key : Key) (value : Val) : Except Refusal Program :=
  match decodeRow catalog key value with
  | some row => loadRow catalog rows row
  | none => .error .undecodable

end Hidama.ProgramStore
