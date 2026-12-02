# Vendored: plausible-witness-dag

Upstream: https://github.com/fire/plausible-witness-dag (branch `main`, commit
`160b94c9c6eed3bb9ebffce919fc6f989dcafba8`).

Vendored here as a Lake path dependency of `domain/spec` so the Hidama witness-DAG
models (`Hidama.FlowRV`, `Hidama.RelEngine`) can reuse its iterative-deepening
driver, `Readback`/`Outcome`/`Level` types and `plausible`-backed `certify`.

Only change vs upstream: toolchain bump so it builds under Hidama's Lean.

- `lean-toolchain`: `leanprover/lean4:v4.30.0` -> `leanprover/lean4:v4.34.1`
- `lakefile.lean` plausible require: `@ "v4.30.0"` -> `@ "v4.34.0"`
