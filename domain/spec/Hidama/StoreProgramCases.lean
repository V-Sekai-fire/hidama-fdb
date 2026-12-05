import Hidama.StoreRowCases
import Hidama.ProgramStore
/-!
# hidama — the program and blob cases of the relational store v1 format

One replay of `schema` rows, row writes and program loads for the gate (`lake exe store-vectors`),
which checks each step's expected outcome, and for the programs corpus (`lake exe store-corpus`). The
replay keeps the catalog and the rows written so far, because a program loads only over a stored blob.

Each refusal case has one fault, and a twin without it loads. The planted controls are a program row
whose SHA-256 does not match its blob, kind 0 and other unknown kinds, a 31-byte hash, a missing
chunk, a chunk past the count, and a chunk over `chunkSize`. The large blobs use the real `chunkSize`,
because the corpus fixes it for every loader.
-/
namespace Hidama.StoreProgramCases

open Hidama.TupleCodec Hidama.RelationalStore Hidama.ProgramStore
open Hidama.StoreRowCases (addSchemaRow)

def entryOf (relation : Int) (layout : Layout) : Entry := { space := 0, relation, version := 0, layout }

def programRelation : Int := -2
def blobRelation : Int := -3
def blobSizeRelation : Int := -4

def content : List UInt8 := utf8Bytes "kind 1: the greeting rule set, resolved"
def otherContent : List UInt8 := utf8Bytes "kind 1: the farewell rule set, resolved"
def hash : List UInt8 := Sha256.sha256 content
def otherHash : List UInt8 := Sha256.sha256 otherContent
def absentHash : List UInt8 := Sha256.sha256 (utf8Bytes "never written")

/-- Three chunks, the last one byte. -/
def largeContent : List UInt8 := (List.range (2 * chunkSize + 1)).map fun index => UInt8.ofNat (index * 7 % 251)
def largeHash : List UInt8 := Sha256.sha256 largeContent
def fullContent : List UInt8 := largeContent.take chunkSize
def fullHash : List UInt8 := Sha256.sha256 fullContent
def emptyHash : List UInt8 := Sha256.sha256 []

def canonicalChunks (bytes : List UInt8) : List (List UInt8) :=
  (List.range (chunkCountOf bytes.length)).map fun index => (bytes.drop (index * chunkSize)).take chunkSize

def sizeRow (space : Nat) (relation : Int) (key : List UInt8) (length count : Int) : Row :=
  { space, relation, version := 0, key := [.bytes key], value := [.integer length, .integer count] }

def chunkRow (space : Nat) (relation : Int) (key : List UInt8) (index : Int) (chunk : List UInt8) : Row :=
  { space, relation, version := 0, key := [.bytes key, .integer index], value := [.bytes chunk] }

def programRow (space : Nat) (relation : Int) (program kind version : Int) (address : List UInt8) : Row :=
  { space, relation, version := 0, key := [.integer program],
    value := [.integer kind, .integer version, .bytes address] }

def greetingProgram (kind : Int) (address : List UInt8) : Row := programRow 7 programRelation 1 kind 0 address

/-- A relation named `program` whose key is not the program heading's. -/
def lookalikeEntry : Entry :=
  { space := 7, relation := 5, version := 0,
    layout := { programLayout with keyColumns := [⟨"program", .bytes⟩] } }

inductive Expected where
  | loaded
  | refused (reason : Refusal)

inductive Step where
  | reset (name : String)
  | schema (name : String) (key value : List UInt8) (added : Bool)
  /-- A row decodes under the catalog so far and the store keeps it (`stored`), or is rejected. -/
  | write (name : String) (key value : List UInt8) (stored : Bool)
  /-- The store drops the row with this key, if any. -/
  | clear (name : String) (key : List UInt8)
  | program (name : String) (key value : List UInt8) (expected : Expected)

def schemaStep (name : String) (entry : Entry) : Step :=
  .schema name entry.row.keyBytes entry.row.valueBytes true

def writeStep (name : String) (row : Row) (stored : Bool) : Step := .write name row.keyBytes row.valueBytes stored

def programStep (name : String) (row : Row) (expected : Expected) : Step :=
  .program name row.keyBytes row.valueBytes expected

/-- The size row and the canonical chunk rows of one blob. -/
def blobSteps (name : String) (space : Nat) (blob size : Int) (key bytes : List UInt8) : List Step :=
  writeStep s!"{name}: size row" (sizeRow space size key bytes.length (chunkCountOf bytes.length)) true ::
    (canonicalChunks bytes).zipIdx.map fun (chunk, index) =>
      writeStep s!"{name}: chunk {index}" (chunkRow space blob key index chunk) true

def widest : Int := 2 ^ 64 - 1

def catalogSteps (program blob size : Int) (suffix : String) : List Step := [
  schemaStep s!"the program relation{suffix}" (entryOf program programLayout),
  schemaStep s!"the blob relation{suffix}" (entryOf blob blobLayout),
  schemaStep s!"the blob size relation{suffix}" (entryOf size blobSizeLayout) ]

def steps : List Step :=
  [ .reset "programs",
    programStep "a program row before its relation's schema row is undecodable" (greetingProgram 1 hash)
      (.refused .undecodable) ] ++
  catalogSteps programRelation blobRelation blobSizeRelation "" ++
  [ programStep "a program row whose blob is absent is refused" (greetingProgram 1 hash) (.refused .blobAbsent),
    writeStep "a chunk without its size row" (chunkRow 7 blobRelation hash 0 content) true,
    programStep "a blob with chunks but no size row is refused" (greetingProgram 1 hash) (.refused .blobAbsent),
    writeStep "a size row whose count is not the canonical count" (sizeRow 7 blobSizeRelation hash content.length 2)
      true,
    programStep "a size row whose count does not fit its length is refused" (greetingProgram 1 hash)
      (.refused .blobLength) ] ++
  blobSteps "the greeting blob" 7 blobRelation blobSizeRelation hash content ++
  [ programStep "a program row over its blob loads" (greetingProgram 1 hash) .loaded,
    programStep "planted: kind 0 is refused" (greetingProgram 0 hash) (.refused .unknownKind),
    programStep "planted: kind 2, reserved, is refused" (greetingProgram 2 hash) (.refused .unknownKind),
    programStep "planted: kind -1 is refused" (greetingProgram (-1) hash) (.refused .unknownKind),
    programStep "planted: the widest kind is refused" (greetingProgram widest hash) (.refused .unknownKind) ] ++
  blobSteps "a blob under a 31-byte key" 7 blobRelation blobSizeRelation (hash.take 31) content ++
  [ programStep "planted: a 31-byte SHA-256 is refused" (greetingProgram 1 (hash.take 31)) (.refused .hashLength),
    programStep "a 33-byte SHA-256 is refused" (greetingProgram 1 (hash ++ [0])) (.refused .hashLength),
    programStep "an empty SHA-256 is refused" (greetingProgram 1 []) (.refused .hashLength) ] ++
  blobSteps "a blob whose content does not hash to its key" 7 blobRelation blobSizeRelation otherHash content ++
  [ programStep "planted: a program row whose SHA-256 does not match its blob is refused"
      (greetingProgram 1 otherHash) (.refused .blobMismatch),
    programStep "a program row that names a blob never written is refused" (greetingProgram 1 absentHash)
      (.refused .blobAbsent),
    programStep "a program row in another space than its blob is refused"
      (programRow 8 programRelation 1 1 0 hash) (.refused .blobAbsent),
    programStep "a later program version over the same blob loads" (programRow 7 programRelation 1 1 3 hash)
      .loaded,
    writeStep "the chunk under its own SHA-256 replaces the mismatched one"
      (chunkRow 7 blobRelation otherHash 0 otherContent) true,
    programStep "a second program over the replaced blob loads" (programRow 7 programRelation 2 1 0 otherHash)
      .loaded ] ++
  blobSteps "a blob of exactly one chunk" 7 blobRelation blobSizeRelation fullHash fullContent ++
  [ programStep "a program over a blob of exactly one full chunk loads" (programRow 7 programRelation 3 1 0 fullHash)
      .loaded,
    writeStep "the empty blob: size row" (sizeRow 7 blobSizeRelation emptyHash 0 0) true,
    programStep "a program over the empty blob loads" (programRow 7 programRelation 4 1 0 emptyHash) .loaded,
    writeStep "the large blob: size row" (sizeRow 7 blobSizeRelation largeHash largeContent.length 3) true,
    writeStep "the large blob: chunk 0, one byte over the size limit"
      (chunkRow 7 blobRelation largeHash 0 (largeContent.take (chunkSize + 1))) true,
    writeStep "the large blob: chunk 1" (chunkRow 7 blobRelation largeHash 1 ((largeContent.drop chunkSize).take chunkSize))
      true,
    writeStep "the large blob: chunk 2" (chunkRow 7 blobRelation largeHash 2 (largeContent.drop (2 * chunkSize))) true,
    programStep "planted: a chunk over the size limit is refused" (programRow 7 programRelation 5 1 0 largeHash)
      (.refused .chunkOversize),
    writeStep "the large blob: chunk 0 at the size limit" (chunkRow 7 blobRelation largeHash 0 fullContent) true,
    programStep "a program over three chunks with a short last chunk loads"
      (programRow 7 programRelation 5 1 0 largeHash) .loaded,
    writeStep "a chunk past the count" (chunkRow 7 blobRelation largeHash 3 [0x2A]) true,
    programStep "planted: a chunk past the count is refused" (programRow 7 programRelation 5 1 0 largeHash)
      (.refused .chunkExtra),
    .clear "the chunk past the count is cleared" (chunkRow 7 blobRelation largeHash 3 []).keyBytes,
    programStep "the large blob loads again once the extra chunk is gone" (programRow 7 programRelation 5 1 0 largeHash)
      .loaded,
    writeStep "a chunk at a negative index" (chunkRow 7 blobRelation largeHash (-1) [0x2A]) true,
    programStep "a chunk at a negative index is refused" (programRow 7 programRelation 5 1 0 largeHash)
      (.refused .chunkExtra),
    .clear "the chunk at a negative index is cleared" (chunkRow 7 blobRelation largeHash (-1) []).keyBytes,
    .clear "chunk 1 is cleared, a gap between chunks 0 and 2" (chunkRow 7 blobRelation largeHash 1 []).keyBytes,
    programStep "planted: a missing chunk is refused" (programRow 7 programRelation 5 1 0 largeHash)
      (.refused .chunkMissing),
    writeStep "a short chunk 1 fills the gap" (chunkRow 7 blobRelation largeHash 1 [0x2A]) true,
    programStep "a short chunk before the last is refused" (programRow 7 programRelation 5 1 0 largeHash)
      (.refused .chunkLength),
    programStep "a row of the blob relation is not a program" (chunkRow 7 blobRelation hash 0 content)
      (.refused .notProgram),
    .schema "a relation named program with another key" lookalikeEntry.row.keyBytes lookalikeEntry.row.valueBytes
      true,
    programStep "a row of a relation named program with another key is not a program"
      { space := 7, relation := 5, version := 0, key := [.bytes [1]], value := [.integer 1, .integer 0, .bytes hash] }
      (.refused .notProgram),
    writeStep "a chunk row before its relation's schema row is rejected" (chunkRow 7 (-10) hash 0 content) false,
    .reset "programs at other relation ids" ] ++
  catalogSteps (-9) (-10) (-11) " at another id" ++
  blobSteps "the greeting blob" 7 (-10) (-11) hash content ++
  [ programStep "a program loads whatever ids its schema rows give" (programRow 7 (-9) 1 1 0 hash) .loaded ]

inductive Outcome where
  | reset
  | added
  | refused
  | stored
  | rejected
  | cleared
  | loaded (program : Program)
  | notLoaded (reason : Refusal)

structure State where
  catalog : Catalog := []
  rows : Rows := []

def replay (state : State) : List Step → List Outcome
  | [] => []
  | .reset _ :: rest => .reset :: replay {} rest
  | .schema _ key value _ :: rest =>
      match addSchemaRow state.catalog key value with
      | some catalog => .added :: replay { state with catalog } rest
      | none => .refused :: replay state rest
  | .write _ key value _ :: rest =>
      match decodeRow state.catalog key value with
      | some row => .stored :: replay { state with rows := writeRow state.rows row } rest
      | none => .rejected :: replay state rest
  | .clear _ key :: rest => .cleared :: replay { state with rows := clearKey state.rows key } rest
  | .program _ key value _ :: rest =>
      match loadProgram state.catalog state.rows key value with
      | .ok program => .loaded program :: replay state rest
      | .error reason => .notLoaded reason :: replay state rest

def Step.holds : Step → Outcome → Bool
  | .reset _, .reset => true
  | .schema _ _ _ true, .added => true
  | .schema _ _ _ false, .refused => true
  | .write _ _ _ true, .stored => true
  | .write _ _ _ false, .rejected => true
  | .clear _ _, .cleared => true
  | .program _ _ _ .loaded, .loaded _ => true
  | .program _ _ _ (.refused expected), .notLoaded reason => expected == reason
  | _, _ => false

def Step.name : Step → String
  | .reset name | .schema name _ _ _ | .write name _ _ _ | .clear name _ | .program name _ _ _ => name

def outcomes : List Outcome := replay {} steps

end Hidama.StoreProgramCases
