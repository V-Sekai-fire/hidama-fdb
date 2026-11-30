/-!
# hidama — rotation codec: 3×3 basis ↔ swing-twist (direct)

The packet's `rot` is three Int16 swing-twist wire codes (swing rotation-vector X,
swing rotation-vector Z, twist about +Y). Upstream `contract-entity-packet` reaches
them from a 3×3 basis via a quaternion (`Basis.toQuat` → `encodeRot`), whose
trace-based `q`/`-q` branch is the SO(3) double-cover hazard that
`contract-zone-backend`'s `PolarDecomp.lean` also notes.

This module goes **3×3 basis → swing-twist directly**, no quaternion extraction
from the matrix:

* the **swing** is the shortest-arc rotation `êy → R·êy`, read straight off the
  basis's middle column `cy`; its axis lies in the XZ plane by construction, so no
  hemisphere choice is needed (`w = 1 + cy.y ≥ 0`);
* the **twist** about +Y is the residual `swing⁻¹ · R`, whose angle is read from the
  image of `êx`: a +Y rotation sends `êx → (cos φ, 0, -sin φ)`, so `φ = atan2(-z, x)`.

Float executable, verified numerically (the org pattern: cep's `RotCheck`,
PolarDecomp's `native_decide` fixtures). The exact algebraic inverse
(`basisToSwingTwist ∘ swingTwistToBasis = id`) is proved over ℝ in the separate
Mathlib-backed proof library, not here.
-/

namespace Hidama.Rot

abbrev Vec3 := Float × Float × Float

/-- A rotation as its three basis columns: `cx`, `cy`, `cz` are the images of the X, Y, Z axes. -/
structure Basis where
  cx : Vec3
  cy : Vec3
  cz : Vec3
  deriving Repr

/-- Godot `Quaternion` component order. Used only as swing/twist scratch, never extracted from a matrix. -/
structure Quat where
  x : Float
  y : Float
  z : Float
  w : Float
  deriving Repr

namespace Quat
def conj (q : Quat) : Quat := ⟨-q.x, -q.y, -q.z, q.w⟩
/-- `mul a b` applies `b` first, then `a` (Godot's `a * b`). -/
def mul (a b : Quat) : Quat :=
  ⟨a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
   a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
   a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
   a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z⟩
def norm (q : Quat) : Float := Float.sqrt (q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w)
def normalize (q : Quat) : Quat :=
  let n := q.norm; if n < 1e-12 then ⟨0,0,0,1⟩ else ⟨q.x/n, q.y/n, q.z/n, q.w/n⟩
/-- Rotate the vector `v` by the unit quaternion `r` (`r · v · conj r`), vector part. -/
def rotate (r : Quat) (v : Vec3) : Vec3 :=
  let p : Quat := ⟨v.1, v.2.1, v.2.2, 0⟩
  let o := Quat.mul (Quat.mul r p) r.conj
  (o.x, o.y, o.z)
end Quat

def PI : Float := 3.141592653589793
def SWING_LSB_PER_RAD : Float := 32767.0 / PI
def TWIST_LSB_PER_RAD : Float := 65536.0 / (2.0 * PI)

/-- A swing rotation-vector component (radians) to its Int16 code. -/
def swingCode (v : Float) : Int16 := Float.toInt16 (Float.round (v * SWING_LSB_PER_RAD))
/-- A twist angle (radians) to its Int16 code, wrapped so π and -π share a code. -/
def twistCode (theta : Float) : Int16 :=
  let k : Int := (Float.round (theta * TWIST_LSB_PER_RAD)).toInt64.toInt
  Int16.ofInt (((k + 32768) % 65536) - 32768)

-- ── direct: 3×3 basis → swing-twist codes ─────────────────────────────────────────

/-- The swing rotation vector `(rx, rz)` of a rotation whose Y axis maps to `v = cy`.
    Shortest-arc `êy → v`: the (unnormalized) swing quaternion is `(v.z, 0, -v.x, 1 + v.y)`,
    and the rotation-vector map is scale-invariant, so no normalization is needed. -/
def swingVecOf (v : Vec3) : Float × Float :=
  let sx := v.2.2            -- êy × v = (v.z, 0, -v.x)
  let sz := -v.1
  let sw := 1.0 + v.2.1      -- 1 + êy·v
  let m := Float.sqrt (sx*sx + sz*sz)
  let k := if m < 1e-9 then 2.0 else 2.0 * Float.atan2 m sw / m
  (k * sx, k * sz)

/-- The twist angle about +Y: remove the swing, then read `êx`'s image. -/
def twistAngleOf (b : Basis) : Float :=
  let v := b.cy
  let swing := Quat.normalize ⟨v.2.2, 0.0, -v.1, 1.0 + v.2.1⟩
  let cx' := Quat.rotate swing.conj b.cx         -- swing⁻¹ · R · êx
  Float.atan2 (-cx'.2.2) cx'.1                   -- +Y rotation: êx ↦ (cos φ, 0, -sin φ)

/-- 3×3 basis → the three swing-twist Int16 codes, directly (no `Basis.toQuat`). -/
def basisToSwingTwist (b : Basis) : Int16 × Int16 × Int16 :=
  let (rx, rz) := swingVecOf b.cy
  (swingCode rx, swingCode rz, twistCode (twistAngleOf b))

-- ── inverse: swing-twist codes → 3×3 basis (the decode path, for the round-trip) ────

def swingFromCodes (cx cz : Int16) : Quat :=
  let rx := Float.ofInt cx.toInt / SWING_LSB_PER_RAD
  let rz := Float.ofInt cz.toInt / SWING_LSB_PER_RAD
  let phi := Float.sqrt (rx*rx + rz*rz)
  let k := if phi < 1e-9 then 0.5 else Float.sin (phi/2.0) / phi
  ⟨k*rx, 0, k*rz, Float.cos (phi/2.0)⟩

def twistFromCode (c : Int16) : Quat :=
  let theta := Float.ofInt c.toInt / TWIST_LSB_PER_RAD
  ⟨0, Float.sin (theta/2.0), 0, Float.cos (theta/2.0)⟩

/-- The basis of a unit quaternion (Godot `Basis(Quaternion)`). -/
def basisOfQuat (q : Quat) : Basis :=
  let xx := q.x*q.x; let yy := q.y*q.y; let zz := q.z*q.z
  { cx := (1 - 2*(yy+zz), 2*(q.x*q.y + q.z*q.w), 2*(q.x*q.z - q.y*q.w))
    cy := (2*(q.x*q.y - q.z*q.w), 1 - 2*(xx+zz), 2*(q.y*q.z + q.x*q.w))
    cz := (2*(q.x*q.z + q.y*q.w), 2*(q.y*q.z - q.x*q.w), 1 - 2*(xx+yy)) }

/-- Codes → basis: build swing and twist quaternions, compose `swing · twist`, to a basis. -/
def swingTwistToBasis (c : Int16 × Int16 × Int16) : Basis :=
  basisOfQuat (Quat.mul (swingFromCodes c.1 c.2.1) (twistFromCode c.2.2))

-- ── numeric round-trip: codes → basis → codes recovers the codes (within 1 LSB) ──────

private def absDiff (a b : Int16) : Nat := (a.toInt - b.toInt).natAbs

/-- `basisToSwingTwist (swingTwistToBasis c)` recovers `c` to within `tol` LSB per component. -/
def roundTrips (c : Int16 × Int16 × Int16) (tol : Nat := 1) : Bool :=
  let d := basisToSwingTwist (swingTwistToBasis c)
  decide (absDiff d.1 c.1 ≤ tol ∧ absDiff d.2.1 c.2.1 ≤ tol ∧ absDiff d.2.2 c.2.2 ≤ tol)

/-- A spread of swing/twist codes away from the π-swing singularity (|swing| well under full scale). -/
private def samples : List (Int16 × Int16 × Int16) :=
  [(0,0,0), (1000,0,0), (0,1000,0), (0,0,1000), (5000,-5000,10000),
   (-3000,7000,-20000), (12000,3000,30000), (-15000,-2000,-30000),
   (8000,8000,0), (2000,-9000,16384), (0,0,32767), (0,0,-32768),
   (6000,6000,6000), (-6000,6000,-6000), (10000,-1000,25000)]

-- Every sample code triple survives codes → basis → codes within one LSB.
#guard samples.all (roundTrips · 1)

end Hidama.Rot
