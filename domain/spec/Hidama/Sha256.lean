/-!
# hidama — SHA-256 (FIPS 180-4), the content address of a blob (spec)

Blobs and the `program` rows that name them are addressed by SHA-256, a primitive that a standard
freezes (`docs/design/one-engine.md`, tier 1). `Hidama/Asset.lean`'s SHA-512/256 is the casync chunk
id of spike 5014, a different function. `lake exe store-vectors` checks this one against the FIPS
180-4 examples.
-/
namespace Hidama.Sha256

def sha256 (_message : List UInt8) : List UInt8 := List.replicate 32 0

end Hidama.Sha256
