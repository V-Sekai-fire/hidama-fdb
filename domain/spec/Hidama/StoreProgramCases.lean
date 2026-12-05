import Hidama.StoreRowCases
import Hidama.ProgramStore
/-!
# hidama — the program and blob cases of the relational store v1 format

One replay of `schema` rows, row writes and program loads for the gate (`lake exe store-vectors`),
which checks each step's expected outcome, and for the programs corpus (`lake exe store-corpus`). The
replay keeps the catalog and the rows written so far, because a program loads only over a stored blob.

Each refusal case has one fault, and a twin without it loads. The planted controls are a program row
whose SHA-256 does not match its blob, kind 0 and other unknown kinds, and a 31-byte hash.
-/
namespace Hidama.StoreProgramCases

open Hidama.TupleCodec Hidama.RelationalStore Hidama.ProgramStore
open Hidama.StoreRowCases (addSchemaRow)

def programEntry (relation : Int) : Entry :=
  { space := 0, relation, version := 0, layout := programLayout }

def blobEntry (relation : Int) : Entry := { space := 0, relation, version := 0, layout := blobLayout }

def programRelation : Int := -2
def blobRelation : Int := -3

def content : List UInt8 := utf8Bytes "kind 1: the greeting rule set, resolved"
def otherContent : List UInt8 := utf8Bytes "kind 1: the farewell rule set, resolved"
def hash : List UInt8 := Sha256.sha256 content
def otherHash : List UInt8 := Sha256.sha256 otherContent
def absentHash : List UInt8 := Sha256.sha256 (utf8Bytes "never written")

def blobRow (space : Nat) (relation : Int) (key : List UInt8) (value : List UInt8) : Row :=
  { space, relation, version := 0, key := [.bytes key], value := [.bytes value] }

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
  | program (name : String) (key value : List UInt8) (expected : Expected)

def schemaStep (name : String) (entry : Entry) : Step :=
  .schema name entry.row.keyBytes entry.row.valueBytes true

def writeStep (name : String) (row : Row) (stored : Bool) : Step := .write name row.keyBytes row.valueBytes stored

def programStep (name : String) (row : Row) (expected : Expected) : Step :=
  .program name row.keyBytes row.valueBytes expected

def widest : Int := 2 ^ 64 - 1

def steps : List Step := [
  .reset "programs",
  programStep "a program row before its relation's schema row is undecodable" (greetingProgram 1 hash)
    (.refused .undecodable),
  schemaStep "the program relation" (programEntry programRelation),
  schemaStep "the blob relation" (blobEntry blobRelation),
  programStep "a program row whose blob is absent is refused" (greetingProgram 1 hash) (.refused .blobAbsent),
  writeStep "a blob under its SHA-256" (blobRow 7 blobRelation hash content) true,
  programStep "a program row over its blob loads" (greetingProgram 1 hash) .loaded,
  programStep "planted: kind 0 is refused" (greetingProgram 0 hash) (.refused .unknownKind),
  programStep "planted: kind 2, reserved, is refused" (greetingProgram 2 hash) (.refused .unknownKind),
  programStep "planted: kind -1 is refused" (greetingProgram (-1) hash) (.refused .unknownKind),
  programStep "planted: the widest kind is refused" (greetingProgram widest hash) (.refused .unknownKind),
  writeStep "a blob under a 31-byte key" (blobRow 7 blobRelation (hash.take 31) content) true,
  programStep "planted: a 31-byte SHA-256 is refused" (greetingProgram 1 (hash.take 31)) (.refused .hashLength),
  programStep "a 33-byte SHA-256 is refused" (greetingProgram 1 (hash ++ [0])) (.refused .hashLength),
  programStep "an empty SHA-256 is refused" (greetingProgram 1 []) (.refused .hashLength),
  writeStep "a blob whose content does not hash to its key" (blobRow 7 blobRelation otherHash content) true,
  programStep "planted: a program row whose SHA-256 does not match its blob is refused"
    (greetingProgram 1 otherHash) (.refused .blobMismatch),
  programStep "a program row that names a blob never written is refused" (greetingProgram 1 absentHash)
    (.refused .blobAbsent),
  programStep "a program row in another space than its blob is refused"
    (programRow 8 programRelation 1 1 0 hash) (.refused .blobAbsent),
  programStep "a later program version over the same blob loads" (programRow 7 programRelation 1 1 3 hash)
    .loaded,
  writeStep "the blob under its own SHA-256 replaces the mismatched one"
    (blobRow 7 blobRelation otherHash otherContent) true,
  programStep "a second program over the replaced blob loads" (programRow 7 programRelation 2 1 0 otherHash)
    .loaded,
  programStep "a row of the blob relation is not a program" (blobRow 7 blobRelation hash content)
    (.refused .notProgram),
  .schema "a relation named program with another key" lookalikeEntry.row.keyBytes lookalikeEntry.row.valueBytes
    true,
  programStep "a row of a relation named program with another key is not a program"
    { space := 7, relation := 5, version := 0, key := [.bytes [1]], value := [.integer 1, .integer 0, .bytes hash] }
    (.refused .notProgram),
  writeStep "a blob row before its relation's schema row is rejected" (blobRow 7 (-10) hash content) false,
  .reset "programs at other relation ids",
  schemaStep "the program relation at another id" (programEntry (-9)),
  schemaStep "the blob relation at another id" (blobEntry (-10)),
  writeStep "a blob under its SHA-256" (blobRow 7 (-10) hash content) true,
  programStep "a program loads whatever ids its schema rows give" (programRow 7 (-9) 1 1 0 hash) .loaded ]

inductive Outcome where
  | reset
  | added
  | refused
  | stored
  | rejected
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
      | some row => .stored :: replay { state with rows := row :: state.rows } rest
      | none => .rejected :: replay state rest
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
  | .program _ _ _ .loaded, .loaded _ => true
  | .program _ _ _ (.refused expected), .notLoaded reason => expected == reason
  | _, _ => false

def Step.name : Step → String
  | .reset name | .schema name _ _ _ | .write name _ _ _ | .program name _ _ _ => name

def outcomes : List Outcome := replay {} steps

end Hidama.StoreProgramCases
