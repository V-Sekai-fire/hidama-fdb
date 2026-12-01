import Hidama.Storage
import Hidama.Tuple
/-!
# hidama — the content-addressed asset store, full casync model on ETNF-on-FDB (spike 5014)

A faithful port of fz's casync asset layer (`contrib/fz/src/casync`, from entities-godot's
`multiplayer_fabric_asset`) onto hidama's ETNF-on-FoundationDB design — no SQLite, no in-memory
`std::map`. The whole casync pipeline is modelled, not sketched:

* **SHA-512/256** (FIPS 180-4) — the real 80-round compression with the `K512` constants and the
  SHA-512/256 IV, 256-bit truncation; validated below against the published `"abc"` test vector. This
  is the chunk id, so the chunk key *is* the content hash: dedup and integrity come for free.
* **buzhash** content-defined chunking — the real desync 48-byte rolling window and 256-entry table
  (`kBuzhashTable`), with the exact cut rule (`len ≥ max`, or `h % discriminator == discriminator-1`,
  clamped to `[min,max]`). The `avg → discriminator` step uses the desync float formula and is shown
  with `#eval` (it is not on the evaluated proof path); tests pass a small explicit discriminator.
* **caibx index** — `caibxWrite`/`caibxParse` with the real `CA_FORMAT_*` magics, the increasing
  end-offset chunk table, and the SHA-512/256 flag + offset-monotonicity + `size ≤ max` checks.
* **compression stage** — casync stores each chunk zstd-compressed and verifies the digest on
  decompress. Reimplementing the zstd bitstream is out of scope for a spec and adds no invariant, so
  the stage is modelled with a real, concrete, invertible transform — **byte RLE** (`rleEnc`/`rleDec`,
  round-trip checked) — explicitly standing in for zstd; the store-compressed → decompress →
  verify-digest path is kept real.
* **CH_ASSET fetch/serve** — `serve` answers `CHUNK_REQUEST` with `CHUNK_REPLY`/`CHUNK_MISSING`, and
  `Fetch` (pending → serve → take+verify → complete) is a deterministic state machine over a message
  list, with the real wire magics and `encodeMsg`/`decodeMsg` round-tripped.

Only the zstd *bitstream format* is deliberately abstracted (as RLE); everything else is the real
algorithm.
-/

namespace Hidama.Asset

open Hidama.Storage (Store)

abbrev ChunkId := List UInt8  -- 32 bytes (SHA-512/256)

/-! ## SHA-512/256 (FIPS 180-4), from casync `sha512_tables.inc` -/

def K512 : Array UInt64 := #[
  0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
  0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
  0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
  0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
  0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
  0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
  0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
  0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
  0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
  0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
  0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
  0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
  0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
  0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
  0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
  0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
  0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
  0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
  0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
  0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817]

def IV512_256 : Array UInt64 := #[
  0x22312194fc2bf72c, 0x9f555fa3c84c64c2, 0x2393b86b6f53b151, 0x963877195940eabd,
  0x96283ee2a88effe3, 0xbe5e1e2553863992, 0x2b0199fc2c85b8aa, 0x0eb72ddc81c52ca2]

def rotr64 (x : UInt64) (n : Nat) : UInt64 := (x >>> UInt64.ofNat n) ||| (x <<< UInt64.ofNat (64 - n))

/-- One 128-byte SHA-512 block → updated 8-word state. -/
def sha512Compress (st : Array UInt64) (blk : Array UInt8) : Array UInt64 := Id.run do
  let mut w : Array UInt64 := Array.replicate 80 0
  for i in [0:16] do
    let o := i * 8
    let wi : UInt64 :=
      (blk[o]!.toUInt64 <<< 56) ||| (blk[o+1]!.toUInt64 <<< 48) ||| (blk[o+2]!.toUInt64 <<< 40) |||
      (blk[o+3]!.toUInt64 <<< 32) ||| (blk[o+4]!.toUInt64 <<< 24) ||| (blk[o+5]!.toUInt64 <<< 16) |||
      (blk[o+6]!.toUInt64 <<< 8) ||| blk[o+7]!.toUInt64
    w := w.set! i wi
  for i in [16:80] do
    let x15 := w[i-15]!
    let x2 := w[i-2]!
    let s0 := rotr64 x15 1 ^^^ rotr64 x15 8 ^^^ (x15 >>> 7)
    let s1 := rotr64 x2 19 ^^^ rotr64 x2 61 ^^^ (x2 >>> 6)
    w := w.set! i (w[i-16]! + s0 + w[i-7]! + s1)
  let mut a := st[0]!; let mut b := st[1]!; let mut c := st[2]!; let mut d := st[3]!
  let mut e := st[4]!; let mut f := st[5]!; let mut g := st[6]!; let mut hh := st[7]!
  for i in [0:80] do
    let s1 := rotr64 e 14 ^^^ rotr64 e 18 ^^^ rotr64 e 41
    let ch := (e &&& f) ^^^ ((~~~e) &&& g)
    let t1 := hh + s1 + ch + K512[i]! + w[i]!
    let s0 := rotr64 a 28 ^^^ rotr64 a 34 ^^^ rotr64 a 39
    let maj := (a &&& b) ^^^ (a &&& c) ^^^ (b &&& c)
    let t2 := s0 + maj
    hh := g; g := f; f := e; e := d + t1; d := c; c := b; b := a; a := t1 + t2
  return #[st[0]! + a, st[1]! + b, st[2]! + c, st[3]! + d, st[4]! + e, st[5]! + f, st[6]! + g, st[7]! + hh]

/-- FIPS padding: `0x80`, zeros, then the 128-bit big-endian bit length (high 64 bits zero). -/
def padMessage (msg : List UInt8) : List UInt8 :=
  let withOne := msg ++ [(0x80 : UInt8)]
  let k := (240 - withOne.length % 128) % 128
  let bitLen := msg.length * 8
  let lenBytes := (List.range 16).reverse.map (fun i => UInt8.ofNat ((bitLen >>> (i * 8)) % 256))
  withOne ++ List.replicate k 0 ++ lenBytes

def blocks128 : List UInt8 → List (Array UInt8)
  | [] => []
  | x :: rest => ((x :: rest).take 128).toArray :: blocks128 ((x :: rest).drop 128)
termination_by l => l.length
decreasing_by simp only [List.length_drop, List.length_cons]; omega

/-- SHA-512/256 of a byte string → 32-byte digest. -/
def sha512_256 (msg : List UInt8) : ChunkId := Id.run do
  let mut st := IV512_256
  for blk in blocks128 (padMessage msg) do
    st := sha512Compress st blk
  let mut out : List UInt8 := []
  for i in [0:4] do
    for j in [0:8] do
      out := out ++ [UInt8.ofNat ((st[i]!.toNat >>> ((7 - j) * 8)) % 256)]
  return out

/-! ## buzhash content-defined chunking, from casync `buzhash_table.inc` + `chunk_spans` -/

def kBuzhashTable : Array UInt32 := #[
  0x458be752, 0xc10748cc, 0xfbbcdbb8, 0x6ded5b68, 0xb10a82b5, 0x20d75648, 0xdfc5665f, 0xa8428801,
  0x7ebf5191, 0x841135c7, 0x65cc53b3, 0x280a597c, 0x16f60255, 0xc78cbc3e, 0x294415f5, 0xb938d494,
  0xec85c4e6, 0xb7d33edc, 0xe549b544, 0xfdeda5aa, 0x882bf287, 0x3116737c, 0x05569956, 0xe8cc1f68,
  0x0806ac5e, 0x22a14443, 0x15297e10, 0x50d090e7, 0x4ba60f6f, 0xefd9f1a7, 0x5c5c885c, 0x82482f93,
  0x9bfd7c64, 0x0b3e7276, 0xf2688e77, 0x8fad8abc, 0xb0509568, 0xf1ada29f, 0xa53efdfe, 0xcb2b1d00,
  0xf2a9e986, 0x6463432b, 0x95094051, 0x5a223ad2, 0x9be8401b, 0x61e579cb, 0x1a556a14, 0x5840fdc2,
  0x9261ddf6, 0xcde002bb, 0x52432bb0, 0xbf17373e, 0x7b7c222f, 0x2955ed16, 0x9f10ca59, 0xe840c4c9,
  0xccabd806, 0x14543f34, 0x1462417a, 0x0d4a1f9c, 0x087ed925, 0xd7f8f24c, 0x7338c425, 0xcf86c8f5,
  0xb19165cd, 0x9891c393, 0x325384ac, 0x0308459d, 0x86141d7e, 0xc922116a, 0xe2ffa6b6, 0x53f52aed,
  0x2cd86197, 0xf5b9f498, 0xbf319c8f, 0xe0411fae, 0x977eb18c, 0xd8770976, 0x9833466a, 0xc674df7f,
  0x8c297d45, 0x8ca48d26, 0xc49ed8e2, 0x7344f874, 0x556f79c7, 0x6b25eaed, 0xa03e2b42, 0xf68f66a4,
  0x8e8b09a2, 0xf2e0e62a, 0x0d3a9806, 0x9729e493, 0x8c72b0fc, 0x160b94f6, 0x450e4d3d, 0x7a320e85,
  0xbef8f0e1, 0x21d73653, 0x4e3d977a, 0x1e7b3929, 0x1cc6c719, 0xbe478d53, 0x8d752809, 0xe6d8c2c6,
  0x275f0892, 0xc8acc273, 0x4cc21580, 0xecc4a617, 0xf5f7be70, 0xe795248a, 0x375a2fe9, 0x425570b6,
  0x8898dcf8, 0xdc2d97c4, 0x0106114b, 0x364dc22f, 0x1e0cad1f, 0xbe63803c, 0x5f69fac2, 0x4d5afa6f,
  0x1bc0dfb5, 0xfb273589, 0x0ea47f7b, 0x3c1c2b50, 0x21b2a932, 0x6b1223fd, 0x2fe706a8, 0xf9bd6ce2,
  0xa268e64e, 0xe987f486, 0x3eacf563, 0x1ca2018c, 0x65e18228, 0x2207360a, 0x57cf1715, 0x34c37d2b,
  0x1f8f3cde, 0x93b657cf, 0x31a019fd, 0xe69eb729, 0x8bca7b9b, 0x4c9d5bed, 0x277ebeaf, 0xe0d8f8ae,
  0xd150821c, 0x31381871, 0xafc3f1b0, 0x927db328, 0xe95effac, 0x305a47bd, 0x426ba35b, 0x1233af3f,
  0x686a5b83, 0x50e072e5, 0xd9d3bb2a, 0x8befc475, 0x487f0de6, 0xc88dff89, 0xbd664d5e, 0x971b5d18,
  0x63b14847, 0xd7d3c1ce, 0x7f583cf3, 0x72cbcb09, 0xc0d0a81c, 0x7fa3429b, 0xe9158a1b, 0x225ea19a,
  0xd8ca9ea3, 0xc763b282, 0xbb0c6341, 0x020b8293, 0xd4cd299d, 0x58cfa7f8, 0x91b4ee53, 0x37e4d140,
  0x95ec764c, 0x30f76b06, 0x5ee68d24, 0x679c8661, 0xa41979c2, 0xf2b61284, 0x4fac1475, 0x0adb49f9,
  0x19727a23, 0x15a7e374, 0xc43a18d5, 0x3fb1aa73, 0x342fc615, 0x924c0793, 0xbee2d7f0, 0x8a279de9,
  0x4aa2d70c, 0xe24dd37f, 0xbe862c0b, 0x177c22c2, 0x5388e5ee, 0xcd8a7510, 0xf901b4fd, 0xdbc13dbc,
  0x6c0bae5b, 0x64efe8c7, 0x48b02079, 0x80331a49, 0xca3d8ae6, 0xf3546190, 0xfed7108b, 0xc49b941b,
  0x32baf4a9, 0xeb833a4a, 0x88a3f1a5, 0x3a91ce0a, 0x3cc27da1, 0x7112e684, 0x4a3096b1, 0x3794574c,
  0xa3c8b6f3, 0x1d213941, 0x6e0a2e00, 0x233479f1, 0x0f4cd82f, 0x6093edd2, 0x5d7d209e, 0x464fe319,
  0xd4dcac9e, 0x0db845cb, 0xfb5e4bc3, 0xe0256ce1, 0x09fb4ed1, 0x0914be1e, 0xa5bdb2c3, 0xc6eb57bb,
  0x30320350, 0x3f397e91, 0xa67791bc, 0x86bc0e2c, 0xefa0a7e2, 0xe9ff7543, 0xe733612c, 0xd185897b,
  0x329e5388, 0x91dd236b, 0x2ecb0d93, 0xf4d82a3d, 0x35b5c03f, 0xe4e606f0, 0x05b21843, 0x37b45964,
  0x5eff22f4, 0x6027f4cc, 0x77178b3c, 0xae507131, 0x7bf7cabc, 0xf9c18d66, 0x593ade65, 0xd95ddf11]

def rol32 (v : UInt32) (s : Nat) : UInt32 :=
  let s := s % 32
  if s == 0 then v else (v <<< UInt32.ofNat s) ||| (v >>> UInt32.ofNat (32 - s))

/-- desync's `avg → discriminator` float formula (documentation / real-use; not on the proof path). -/
def discriminatorOf (avg : Nat) : Nat :=
  let a := Float.ofNat avg
  (a / (-1.42888852e-7 * a + 1.33237515)).toUInt64.toNat

-- The real discriminator (avg = 64 KiB ⇒ ~49535). `Float` keeps it off the `#guard`-evaluated path,
-- so evaluated `chunkSpans` takes an explicit integer discriminator and `chunkSpansAvg` (below) is
-- the real entry point. Diffing a static desync-release `.caibx`'s chunk-id hexes against this port
-- is the remaining true-golden gate (desync is not installed on this box).
#eval discriminatorOf 65536

/-- Content-defined chunk boundaries, exactly `chunk_spans`: a 48-byte buzhash window, cut when the
    chunk reaches `max` or `h % disc == disc-1`, never below `min`. Returns the chunk byte-lists. -/
def chunkSpans (data : List UInt8) (min max disc : Nat) : List (List UInt8) := Id.run do
  let arr := data.toArray
  let mut spans : List (List UInt8) := []
  let mut cur : List UInt8 := []
  let mut h : UInt32 := 0
  let mut window : Array UInt8 := Array.replicate 48 0
  let mut widx : Nat := 0
  let mut len : Nat := 0
  for i in [0:arr.size] do
    let outB := window[widx]!
    let inB := arr[i]!
    window := window.set! widx inB
    widx := (widx + 1) % 48
    h := rol32 h 1 ^^^ rol32 (kBuzhashTable[outB.toNat]!) 48 ^^^ kBuzhashTable[inB.toNat]!
    cur := inB :: cur
    len := len + 1
    if Nat.blt len min then
      pure ()
    else if Nat.ble max len || (disc != 0 && h % UInt32.ofNat disc == UInt32.ofNat disc - 1) then
      spans := cur.reverse :: spans
      cur := []; h := 0; window := Array.replicate 48 0; widx := 0; len := 0
  if !cur.isEmpty then
    spans := cur.reverse :: spans
  return spans.reverse

/-- Real entry point: the discriminator comes from `avg` via the desync float formula (default
    min/avg/max = 16 KiB / 64 KiB / 256 KiB). Not on the `#guard` path (it uses `Float`). -/
def chunkSpansAvg (data : List UInt8) (min : Nat := 16384) (avg : Nat := 65536) (max : Nat := 262144) : List (List UInt8) :=
  chunkSpans data min max (discriminatorOf avg)

/-! ## compression stage — byte RLE standing in for zstd (invertible, round-trip checked) -/

def rleRuns : List UInt8 → List (Nat × UInt8)
  | [] => []
  | b :: rest =>
    match rleRuns rest with
    | (n, c) :: tl => if c == b && n < 255 then (n + 1, c) :: tl else (1, b) :: (n, c) :: tl
    | [] => [(1, b)]

def rleEnc (bs : List UInt8) : List UInt8 :=
  (rleRuns bs).foldr (fun p acc => UInt8.ofNat p.1 :: p.2 :: acc) []

def rleDec : List UInt8 → List UInt8
  | n :: c :: rest => List.replicate n.toNat c ++ rleDec rest
  | _ => []

/-! ## caibx index, from `write_caibx` / `parse_caibx` -/

def CA_FORMAT_INDEX : Nat := 0x96824d9c7b129ff9
def CA_FORMAT_TABLE : Nat := 0xe75b9e112f17417d
def CA_FORMAT_TABLE_TAIL_MARKER : Nat := 0x4b4f050e5549ecd1
def CA_FORMAT_SHA512_256 : Nat := 0x2000000000000000
def CA_FORMAT_EXCLUDE_NODUMP : Nat := 0x8000000000000000
def CA_FORMAT_INDEX_SIZE : Nat := 48
def CA_MAX_UINT64 : Nat := 0xFFFFFFFFFFFFFFFF

def u64le (v : Nat) : List UInt8 := (List.range 8).map (fun b => UInt8.ofNat ((v >>> (b * 8)) % 256))
def readU64le (bs : List UInt8) : Nat := (bs.take 8).reverse.foldl (fun a b => a * 256 + b.toNat) 0

def tableBytes : Nat → List (ChunkId × Nat) → List UInt8
  | _, [] => []
  | last, (id, sz) :: rest => u64le (last + sz) ++ id ++ tableBytes (last + sz) rest

def caibxWrite (table : List (ChunkId × Nat)) (cmin cavg cmax : Nat) : List UInt8 :=
  u64le CA_FORMAT_INDEX_SIZE ++ u64le CA_FORMAT_INDEX ++
    u64le (CA_FORMAT_SHA512_256 + CA_FORMAT_EXCLUDE_NODUMP) ++
    u64le cmin ++ u64le cavg ++ u64le cmax ++ u64le CA_MAX_UINT64 ++ u64le CA_FORMAT_TABLE ++
    tableBytes 0 table ++
    u64le 0 ++ u64le 0 ++ u64le CA_FORMAT_INDEX_SIZE ++
    u64le (16 + table.length * 40 + 40) ++ u64le CA_FORMAT_TABLE_TAIL_MARKER

/-- Parse the chunk table (end-offset u64 + 32-byte id each) until the terminating zero; `fuel`
    bounds the recursion (pass the byte count). Enforces strictly increasing offsets. -/
def parseTable : Nat → Nat → List UInt8 → Option (List (ChunkId × Nat))
  | 0, _, _ => none
  | fuel + 1, last, bs =>
    if bs.length < 8 then none
    else
      let endv := readU64le bs
      if endv == 0 then some []
      else
        let rest := bs.drop 8
        if rest.length < 32 then none
        else
          let id := rest.take 32
          if endv ≤ last then none
          else (parseTable fuel endv (rest.drop 32)).map (fun tl => (id, endv - last) :: tl)

def caibxParse (bytes : List UInt8) : Option (List (ChunkId × Nat)) :=
  if bytes.length < 64 then none
  else
    let indexType := readU64le (bytes.drop 8)
    let flags := readU64le (bytes.drop 16)
    let sizeMax := readU64le (bytes.drop 40)
    let tableSize := readU64le (bytes.drop 48)
    let tableType := readU64le (bytes.drop 56)
    if readU64le bytes != CA_FORMAT_INDEX_SIZE || indexType != CA_FORMAT_INDEX then none
    else if (flags / CA_FORMAT_SHA512_256) % 2 == 0 then none  -- SHA-512/256 flag bit must be set
    else if tableSize != CA_MAX_UINT64 || tableType != CA_FORMAT_TABLE then none
    else match parseTable bytes.length 0 (bytes.drop 64) with
      | none => none
      | some table => if table.all (fun p => p.2 ≤ sizeMax) then some table else none

/-! ## the content-addressed store on ETNF-on-FDB -/

def chunkKey (id : ChunkId) : Key := TupleCodec.encode [[(30 : UInt8)], id]
def assetKey (root : ChunkId) : Key := TupleCodec.encode [[(31 : UInt8)], root]

/-- Store each chunk compressed under its content digest; `Store.set` dedups identical ids. -/
def putChunks (s : Store) : List (List UInt8) → Store
  | [] => s
  | c :: rest =>
    let id := sha512_256 c
    let s := if (Store.get s (chunkKey id)).isSome then s else Store.set s (chunkKey id) (rleEnc c)
    putChunks s rest

/-- **Put** a blob: chunk, store compressed + dedup'd, write the caibx under its root digest. -/
def putBlob (s : Store) (blob : List UInt8) (min avg max disc : Nat) : Store × ChunkId :=
  let spans := chunkSpans blob min max disc
  let s := putChunks s spans
  let caibx := caibxWrite (spans.map (fun c => (sha512_256 c, c.length))) min avg max
  (Store.set s (assetKey (sha512_256 caibx)) caibx, sha512_256 caibx)

/-- Fetch + verify (decompress, digest must equal id, size must match) + concatenate the table. -/
def gather (s : Store) : List (ChunkId × Nat) → Option (List UInt8)
  | [] => some []
  | (id, sz) :: rest =>
    match Store.get s (chunkKey id) with
    | none => none
    | some comp =>
      let plain := rleDec comp
      if sha512_256 plain == id && plain.length == sz then (gather s rest).map (plain ++ ·) else none

/-- **Get** a blob by its root: read the caibx, parse it, then gather + verify its chunks. -/
def getBlob (s : Store) (root : ChunkId) : Option (List UInt8) :=
  match Store.get s (assetKey root) with
  | none => none
  | some caibx => (caibxParse caibx).bind (gather s)

/-! ## CH_ASSET fetch/serve, from `serve` / `Fetch` -/

def CHUNK_REQUEST : UInt32 := 0x51455243
def CHUNK_REPLY : UInt32 := 0x53455243
def CHUNK_MISSING : UInt32 := 0x53494d43

inductive Msg | req (id : ChunkId) | rep (id : ChunkId) (payload : List UInt8) | miss (id : ChunkId)
  deriving BEq

def u32le (v : UInt32) : List UInt8 := (List.range 4).map (fun b => UInt8.ofNat ((v.toNat >>> (b * 8)) % 256))
def getU32le (bs : List UInt8) : UInt32 := UInt32.ofNat ((bs.take 4).reverse.foldl (fun a b => a * 256 + b.toNat) 0)

def encodeMsg : Msg → List UInt8
  | .req id => u32le CHUNK_REQUEST ++ id
  | .rep id p => u32le CHUNK_REPLY ++ id ++ p
  | .miss id => u32le CHUNK_MISSING ++ id

def decodeMsg (bs : List UInt8) : Option Msg :=
  if bs.length < 36 then none
  else
    let magic := getU32le bs
    let id := (bs.drop 4).take 32
    let payload := bs.drop 36
    if magic == CHUNK_REQUEST then (if payload.isEmpty then some (.req id) else none)
    else if magic == CHUNK_MISSING then (if payload.isEmpty then some (.miss id) else none)
    else if magic == CHUNK_REPLY then some (.rep id payload)
    else none

/-- The serving peer answers each `CHUNK_REQUEST` from its store (reply, or missing). -/
def serve (s : Store) : List Msg → List Msg
  | [] => []
  | (.req id) :: rest =>
    (match Store.get s (chunkKey id) with | some comp => Msg.rep id comp | none => Msg.miss id) :: serve s rest
  | _ :: rest => serve s rest

structure Fetch where
  table : List (ChunkId × Nat)
  loc : Store
  err : Bool

def Fetch.init (caibx : List UInt8) : Option Fetch :=
  (caibxParse caibx).map (fun t => { table := t, loc := [], err := false })

/-- Requests for chunks not yet held locally. -/
def Fetch.pending (f : Fetch) : List Msg :=
  f.table.filterMap (fun p => if (Store.get f.loc (chunkKey p.1)).isSome then none else some (Msg.req p.1))

/-- Take replies: a `CHUNK_MISSING`, or a reply failing the digest verify, fails the fetch. -/
def Fetch.take (f : Fetch) : List Msg → Fetch
  | [] => f
  | (.rep id comp) :: rest =>
    if sha512_256 (rleDec comp) == id then Fetch.take { f with loc := Store.set f.loc (chunkKey id) comp } rest
    else { f with err := true }
  | (.miss _) :: _ => { f with err := true }
  | _ :: rest => Fetch.take f rest

def Fetch.complete (f : Fetch) : Bool := f.table.all (fun p => (Store.get f.loc (chunkKey p.1)).isSome)
def fetchRound (f : Fetch) (peer : Store) : Fetch := f.take (serve peer f.pending)
def Fetch.result (f : Fetch) : Option (List UInt8) := if f.err then none else gather f.loc f.table

-- ── controls ─────────────────────────────────────────────────────────────────────────────────────

-- SHA-512/256 NIST/FIPS 180-4 test vectors (empty, "abc", and the 112-byte two-block message that
-- straddles the length word — catches padding/block-count bugs).
#guard sha512_256 "".toUTF8.toList ==
  [0xc6,0x72,0xb8,0xd1, 0xef,0x56,0xed,0x28, 0xab,0x87,0xc3,0x62, 0x2c,0x51,0x14,0x06,
   0x9b,0xdd,0x3a,0xd7, 0xb8,0xf9,0x73,0x74, 0x98,0xd0,0xc0,0x1e, 0xce,0xf0,0x96,0x7a]
#guard sha512_256 "abc".toUTF8.toList ==
  [0x53,0x04,0x8e,0x26, 0x81,0x94,0x1e,0xf9, 0x9b,0x2e,0x29,0xb7, 0x6b,0x4c,0x7d,0xab,
   0xe4,0xc2,0xd0,0xc6, 0x34,0xfc,0x6d,0x46, 0xe0,0xe2,0xf1,0x31, 0x07,0xe7,0xaf,0x23]
#guard sha512_256 ("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu").toUTF8.toList ==
  [0x39,0x28,0xe1,0x84, 0xfb,0x86,0x90,0xf8, 0x40,0xda,0x39,0x88, 0x12,0x1d,0x31,0xbe,
   0x65,0xcb,0x9d,0x3e, 0xf8,0x3e,0xe6,0x14, 0x6f,0xea,0xc8,0x61, 0xe1,0x9b,0x56,0x3a]
-- Chunker self-consistency golden (real min/avg/max): a sub-16 KiB input never reaches `min`, so it
-- is exactly one span = the whole input, whose id is the NIST SHA-512/256 — anchoring chunk → id to
-- the vectors above. (A static desync .caibx hex diff remains the independent true-golden gate.)
#guard chunkSpans "abc".toUTF8.toList 16384 262144 49535 == ["abc".toUTF8.toList]
#guard (chunkSpans "abc".toUTF8.toList 16384 262144 49535).map sha512_256 == [sha512_256 "abc".toUTF8.toList]
-- The compression stage is invertible (the zstd stand-in's round-trip law).
#guard rleDec (rleEnc [5,5,5,7,7,7,7]) == [5,5,5,7,7,7,7]
#guard (rleEnc [9,9,9]).length < ([9,9,9] : List UInt8).length * 2  -- it actually compresses runs

private def P : List UInt8 := [0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa]
private def A : List UInt8 := P ++ [0xAA,0xBB,0xCC]
private def B : List UInt8 := P ++ [0xDD,0xEE]
private def spansA : List (List UInt8) := chunkSpans A 1 8 4
private def spansB : List (List UInt8) := chunkSpans B 1 8 4

-- The buzhash chunker partitions the blob (nothing added or lost).
#guard spansA.flatten == A
-- Content-defined boundaries: A and B share the same first chunk (determined by the common prefix).
#guard spansA.head! == spansB.head!
-- Round-trip through the full pipeline: chunk → hash → compress → caibx → parse → decompress → verify.
#guard (let (s, r) := putBlob [] A 1 4 8 4; getBlob s r == some A)
#guard (let (s, r) := putBlob [] B 1 4 8 4; getBlob s r == some B)
-- Content-addressing invariant: every stored chunk decompresses to content whose digest is its key.
#guard (let (s, _) := putBlob [] A 1 4 8 4
        spansA.all (fun c => match Store.get s (chunkKey (sha512_256 c)) with
                             | some comp => rleDec comp == c && sha512_256 (rleDec comp) == sha512_256 c
                             | none => false))
-- Integrity: tampering a stored chunk makes the read fail — never returns corrupt bytes.
#guard (let (s, r) := putBlob [] A 1 4 8 4
        getBlob (Store.set s (chunkKey (sha512_256 spansA.head!)) (rleEnc [0x00])) r == none)
-- Dedup: A and B together yield more chunk-instances than distinct ids (the shared chunk stored once).
private def nubF [BEq α] : Nat → List α → List α
  | 0, _ => []
  | _ + 1, [] => []
  | fuel + 1, a :: t => a :: nubF fuel (t.filter (· != a))
private def distinctIds (xs : List (List UInt8)) : Nat := (nubF xs.length (xs.map sha512_256)).length
#guard distinctIds (spansA ++ spansB) < spansA.length + spansB.length
#guard (let s := (putBlob (putBlob [] A 1 4 8 4).1 B 1 4 8 4).1
        (Store.get s (chunkKey (sha512_256 spansA.head!))).isSome)

-- caibx index round-trips (header magics, increasing offsets, sizes).
#guard (let t := spansA.map (fun c => (sha512_256 c, c.length))
        caibxParse (caibxWrite t 1 4 8) == some t)
-- A non-caibx blob is rejected.
#guard (caibxParse [0,1,2,3] == none)

-- CH_ASSET wire round-trips for every message kind.
private def anId : ChunkId := sha512_256 [1,2,3]
#guard decodeMsg (encodeMsg (Msg.req anId)) == some (Msg.req anId)
#guard decodeMsg (encodeMsg (Msg.miss anId)) == some (Msg.miss anId)
#guard decodeMsg (encodeMsg (Msg.rep anId [9,9,9])) == some (Msg.rep anId [9,9,9])

-- Fetch against a complete peer reassembles the blob in one round; no error.
#guard (let (peer, root) := putBlob [] A 1 4 8 4
        match Store.get peer (assetKey root), Fetch.init (Store.get peer (assetKey root)).get! with
        | some _, some f0 =>
            let f1 := fetchRound f0 peer
            f1.complete && !f1.err && f1.result == some A
        | _, _ => false)
-- Fetch against a peer missing a chunk fails cleanly (the CHUNK_MISSING path).
#guard (let (peer, root) := putBlob [] A 1 4 8 4
        match Fetch.init (Store.get peer (assetKey root)).get! with
        | some f0 =>
            let holed := Store.clear peer (chunkKey (sha512_256 spansA.head!))
            (fetchRound f0 holed).err
        | none => false)
-- A corrupt CHUNK_REPLY is rejected by the digest verify.
#guard (let (peer, root) := putBlob [] A 1 4 8 4
        match Fetch.init (Store.get peer (assetKey root)).get! with
        | some f0 => (f0.take [Msg.rep (sha512_256 spansA.head!) (rleEnc [0xEE])]).err
        | none => false)

end Hidama.Asset
