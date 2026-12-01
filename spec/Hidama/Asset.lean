import Hidama.Storage
import Hidama.Tuple
/-!
# hidama — the content-addressed asset store, ported to ETNF-on-FDB (spike 5014)

fz's asset layer (`contrib/fz/src/casync`, from entities-godot's `multiplayer_fabric_asset`) is a
casync/desync content-addressed store: a **buzhash** rolling window cuts a blob into content-defined
chunks (min 16 KiB / avg 64 KiB / max 256 KiB), each chunk is identified by its **SHA-512/256** (32
bytes), stored **zstd-compressed** in a `std::map<ChunkId, Bytes>`, and an asset is a `.caibx`
**index** listing its chunks in order; chunks are fetched from a peer over `CH_ASSET` and verified on
receipt.

Brought back on hidama's design, the store *is* ETNF-on-FDB — no SQLite, no in-memory `std::map`:
* **Chunk relation** — `Chunk(id) → bytes`, keyed by the content digest. The key being the hash gives
  **dedup for free** (identical content ⇒ one key) and **integrity** (a read verifies `digest value
  == key`); present-iff, no NULLs.
* **Asset relation** — `Asset(root) → index`, where `root` is the digest of the ordered chunk-id list.
  Content-addressing the index makes an asset **immutable**: the same blob always yields the same
  root, and an edit yields a new root while unchanged chunks stay shared.

What is *not* authoritative state and is not modelled: the `CH_ASSET` request/reply/missing fetch
(`serve`/`Fetch` — dirty-tier distribution, like the zone relay) and zstd compression (a storage
optimization). The model's digest (FNV-1a) and chunker (cut after each `0x00`, a content-local
boundary) stand in for SHA-512/256 and buzhash; the dedup/round-trip/integrity invariants are what
carry over, not the exact primitives.
-/

namespace Hidama.Asset

open Hidama.Storage (Store)

abbrev ChunkId := UInt64

/-- FNV-1a content digest — the model's stand-in for casync's SHA-512/256. -/
def digest (bs : List UInt8) : ChunkId :=
  bs.foldl (fun h b => (h ^^^ b.toUInt64) * 1099511628211) 14695981039346656037

/-- 8-byte big-endian / its inverse, for keys and the index. -/
def be8 (n : Nat) : List UInt8 := (List.range 8).reverse.map (fun i => UInt8.ofNat ((n >>> (i * 8)) % 256))
def beToNat (bs : List UInt8) : Nat := bs.foldl (fun a b => a * 256 + b.toNat) 0

/-- Content-defined chunk boundaries (model: cut after each `0x00`; real casync uses a buzhash window
    with min/avg/max sizes). Content-local, so equal content yields equal chunks — the dedup lever. -/
def splitZ : List UInt8 → List UInt8 → List (List UInt8)
  | acc, [] => if acc.isEmpty then [] else [acc.reverse]
  | acc, b :: t => if b == 0 then (b :: acc).reverse :: splitZ [] t else splitZ (b :: acc) t

def chunkSpans (bs : List UInt8) : List (List UInt8) := splitZ [] bs

/-- Chunk subspace (tag 30) keyed by content digest; asset subspace (tag 31) keyed by root digest. -/
def chunkKey (id : ChunkId) : Key := TupleCodec.encode [[(30 : UInt8)], be8 id.toNat]
def assetKey (root : ChunkId) : Key := TupleCodec.encode [[(31 : UInt8)], be8 root.toNat]

def idsToBytes (ids : List ChunkId) : List UInt8 := ids.foldr (fun i acc => be8 i.toNat ++ acc) []

/-- Decode the index back into chunk ids (8 bytes each; any short tail is ignored). -/
def bytesToIds : List UInt8 → List ChunkId
  | b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: rest =>
      UInt64.ofNat (beToNat [b0, b1, b2, b3, b4, b5, b6, b7]) :: bytesToIds rest
  | _ => []

/-- Store every chunk under its own digest (the `Store.set` makes it idempotent / dedup'd). -/
def putChunks (s : Store) : List (List UInt8) → Store
  | [] => s
  | c :: rest => putChunks (Store.set s (chunkKey (digest c)) c) rest

/-- **Put** a blob: chunk it, store each chunk by content digest (dedup'd), write the index under its
    root digest, and return the root. -/
def putBlob (s : Store) (blob : List UInt8) : Store × ChunkId :=
  let spans := chunkSpans blob
  let ids   := spans.map digest
  let s     := putChunks s spans
  let idx   := idsToBytes ids
  (Store.set s (assetKey (digest idx)) idx, digest idx)

/-- Fetch the chunks an index names, verifying each (`digest value == id`), and concatenate. -/
def fetch (s : Store) : List ChunkId → Option (List UInt8)
  | [] => some []
  | id :: rest =>
      match Store.get s (chunkKey id) with
      | none => none
      | some c => if digest c == id then (fetch s rest).map (c ++ ·) else none

/-- **Get** a blob by its root: read the index, then fetch + verify + reassemble its chunks. -/
def getBlob (s : Store) (root : ChunkId) : Option (List UInt8) :=
  match Store.get s (assetKey root) with
  | none => none
  | some idx => fetch s (bytesToIds idx)

-- ── controls: round-trip, dedup, immutability, integrity, content-addressing ─────────────────────

private def A : List UInt8 := [1, 2, 0, 3, 4, 0]
private def B : List UInt8 := [9, 0, 3, 4, 0]   -- shares the content-defined chunk [3,4,0] with A
private def sAB : Store := (putBlob (putBlob [] A).1 B).1

-- Round-trip: a stored blob reassembles exactly.
#guard (let (s, r) := putBlob [] A; getBlob s r == some A)
#guard (let (s, r) := putBlob [] B; getBlob s r == some B)
-- Immutability / content addressing: the root is the digest of the index, and is independent of what
-- else is in the store (same blob ⇒ same root).
#guard ((putBlob [] A).2 == (putBlob sAB A).2)
-- The two blobs genuinely share a chunk, and the chunker is a partition (the dedup precondition).
#guard ((chunkSpans A).contains [3, 4, 0] && (chunkSpans B).contains [3, 4, 0])
#guard (chunkSpans A == [[1, 2, 0], [3, 4, 0]] && chunkSpans B == [[9, 0], [3, 4, 0]])
-- Dedup: A and B produce 4 chunk-instances but only 3 distinct ids; the shared chunk is stored once,
-- and all three distinct chunks are present.
#guard ((chunkSpans A).length + (chunkSpans B).length == 4)
#guard (digest [3,4,0] != digest [1,2,0] && digest [3,4,0] != digest [9,0] && digest [1,2,0] != digest [9,0])
#guard (Store.get sAB (chunkKey (digest [3, 4, 0])) == some [3, 4, 0])
#guard ([digest [1,2,0], digest [3,4,0], digest [9,0]].all (fun i => (Store.get sAB (chunkKey i)).isSome))
-- Content-addressing invariant: every stored chunk's value digests back to its key.
#guard (let (s, _) := putBlob [] A
        ((chunkSpans A).map digest).all
          (fun i => match Store.get s (chunkKey i) with | some c => digest c == i | none => false))
-- Integrity: tampering a chunk's bytes (without matching the key) makes the read fail, never silently
-- return corrupt data.
#guard (let (s, r) := putBlob [] A; getBlob (Store.set s (chunkKey (digest [3,4,0])) [9,9,9]) r == none)
-- Dedup is observable through a full round-trip too: B still reassembles from the merged store.
#guard (getBlob sAB (putBlob (putBlob [] A).1 B).2 == some B)

end Hidama.Asset
