/-!
# hidama — SHA-256 (FIPS 180-4), the content address of a blob (spec)

Blobs and the `program` rows that name them are addressed by SHA-256, a primitive that a standard
freezes (`docs/design/one-engine.md`, tier 1). `Hidama/Asset.lean`'s SHA-512/256 is the casync chunk
id of spike 5014, a different function. `lake exe store-vectors` checks this one against the FIPS
180-4 examples.
-/
namespace Hidama.Sha256

def roundConstants : Array UInt32 := #[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

def initialState : Array UInt32 :=
  #[0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]

def rotateRight (word : UInt32) (count : UInt32) : UInt32 := (word >>> count) ||| (word <<< (32 - count))

def bigEndianWord (block : Array UInt8) (index : Nat) : UInt32 :=
  (block[4 * index]!.toUInt32 <<< 24) ||| (block[4 * index + 1]!.toUInt32 <<< 16) |||
    (block[4 * index + 2]!.toUInt32 <<< 8) ||| block[4 * index + 3]!.toUInt32

def compress (state : Array UInt32) (block : Array UInt8) : Array UInt32 := Id.run do
  let mut schedule : Array UInt32 := (List.range 16).toArray.map (bigEndianWord block)
  for index in [16:64] do
    let early := schedule[index - 15]!
    let late := schedule[index - 2]!
    let sigma0 := rotateRight early 7 ^^^ rotateRight early 18 ^^^ (early >>> 3)
    let sigma1 := rotateRight late 17 ^^^ rotateRight late 19 ^^^ (late >>> 10)
    schedule := schedule.push (schedule[index - 16]! + sigma0 + schedule[index - 7]! + sigma1)
  let mut a := state[0]!
  let mut b := state[1]!
  let mut c := state[2]!
  let mut d := state[3]!
  let mut e := state[4]!
  let mut f := state[5]!
  let mut g := state[6]!
  let mut h := state[7]!
  for index in [0:64] do
    let sum1 := rotateRight e 6 ^^^ rotateRight e 11 ^^^ rotateRight e 25
    let choose := (e &&& f) ^^^ (~~~e &&& g)
    let temporary1 := h + sum1 + choose + roundConstants[index]! + schedule[index]!
    let sum0 := rotateRight a 2 ^^^ rotateRight a 13 ^^^ rotateRight a 22
    let majority := (a &&& b) ^^^ (a &&& c) ^^^ (b &&& c)
    h := g
    g := f
    f := e
    e := d + temporary1
    d := c
    c := b
    b := a
    a := temporary1 + sum0 + majority
  return #[state[0]! + a, state[1]! + b, state[2]! + c, state[3]! + d,
    state[4]! + e, state[5]! + f, state[6]! + g, state[7]! + h]

def padded (message : List UInt8) : Array UInt8 :=
  let bitLength := 8 * message.length
  let zeros := (119 - message.length % 64) % 64
  (message ++ [(0x80 : UInt8)] ++ List.replicate zeros (0 : UInt8) ++
    (List.range 8).reverse.map fun shift => UInt8.ofNat (bitLength >>> (8 * shift))).toArray

def wordBytes (word : UInt32) : List UInt8 :=
  [(word >>> 24).toUInt8, (word >>> 16).toUInt8, (word >>> 8).toUInt8, word.toUInt8]

def sha256 (message : List UInt8) : List UInt8 := Id.run do
  let blocks := padded message
  let mut state := initialState
  for blockIndex in [0:blocks.size / 64] do
    state := compress state (blocks.extract (64 * blockIndex) (64 * blockIndex + 64))
  return state.toList.flatMap wordBytes

end Hidama.Sha256
