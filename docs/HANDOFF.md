# hidama — handoff / resume notes

Date: 2026-11-29. Status: **architecture decided, Flow feasibility proven, engine not yet built.**
This doc is the entry point for whoever takes over. (Repo is still named `record-fdb` locally; the
GitHub repo is `hidama-fdb`.)

## What hidama is
A strong-consistency relational-logic store on FoundationDB for OLTP MMORPG — the Apple FDB Record
Layer *pattern* reimplemented, not the product. Name: hidama (火玉, "fireball"). Contract = the
relational model / ETNF (no NULLs → satellite relations), programmatic relational **logic**
(Datalog/miniKanren), Zanzibar REBAC in-store, info-theoretically-minimal native encoding. Full RFD:
`docs/hidama-design.md` (PR #4) and the rfds register (site 5). Non-goals: Postgres/peat, SQL wire,
eventual consistency, write batching, per-tenant FDB clusters, forking fdbserver.

## Architecture (decided this session)
- **Engine = an FDB *Flow* (C++) layer**, run under FDB's **deterministic simulator** (BUGGIFY) for
  full-program seed-reproducible testing; deployed separately in prod as a stateless client. (This
  SUPERSEDES the Lean-over-`libfdb_c` prototype that is on `main` — M0/M1, reference only.)
- **FDB client/source = the fork `V-Sekai-fire/datasource-foundationdb`** (Windows fixes), NOT
  upstream. Checkout: `/mnt/fire/1-transport/meshing-pen/6-datasource/foundationdb` (FDB 7.3.82);
  binaries `~/fdb-fork`.
- **Authoring = emitter-first:** a Lean handle-based AST that emits Flow `.actor.cpp` (actor compiler
  + gcc finish). The actor compiler is now the fork's **Python** port `flow/actorcompiler_py` (byte-
  parity with the C# one, `parity.sh` is the oracle; proven by the U2 spike RFD66606-5003) — the
  build needs **no C# toolchain**. NO new AST node kinds — Flow-awareness is **emitter sugar + a
  hand-written host-call shim** (C++/fdbclient): await→`wait()`+`ACTOR`; retry→a `CommitResult`
  status-code `while` loop (shim turns Flow `Error`→code, no exceptions); choose→a
  `select(futures)→(index,value)` host-call; pointers/structs/strings/FFI = handles. **libclang is a
  non-goal** (codegen and bindings): the emitter emits text and the catalog is hand-written. Lean
  stays authoring + verification.
- **Stored procedures = vendored libriscv C++** (reversed the old "port libriscv to Lean" — the
  C++/Flow engine removes the language crossing). A step-metered **re-entrant VM driven by a Flow
  ACTOR** (async host-call = stop-at-`ECALL` → `wait()` → write-back → re-enter; fibers rejected);
  JIT everywhere (sim=prod) + fixed-point; game-sim-as-stored-proc (long-lived actor owns the VM;
  single-writer-for-liveness via a fenced ETNF lease split from stateless durability). Full design:
  `docs/design/stored-procs-under-flow-engine.md`.
- **RPC = C (ngtcp2 + nghttp3)** (Rust quinn/h3 prototype dropped). Keep **QUIC/HTTP-3 external** to
  the sim (per the existential-unknowns verdict); in-sim RPC stays on Flow's TCP `IConnection`.
- **Testing = FDB simulator + BUGGIFY** (seed-deterministic) + a **Fly.io** crash-fault deploy for
  hidama's distributed (non-Byzantine) behavior; FoundationDB presumed correct for its own consensus.
- At-rest encryption = ZFS native (not OpenBao — circular); deep history → S3 (SeaweedFS); deploy
  contract = Kubernetes; FOSS MIT.

## Status — Flow feasibility 100% PROVEN
- `libflow` builds; a hand-written `ACTOR` compiles+runs; and a custom **`HidamaWorkload :
  TestWorkload`** (stateless many-writer) runs under `fdbserver -r simulation -b on` and is
  **bit-deterministic per seed**: seed 12345 → `Unseed 63912` on both runs; seed 99999 → `79038`.
  Harness parked in `docs/sim/`. Build: incremental `ninja fdbserver` ~PT57M on 8 cores.
- Existential unknowns checked — **no architecture-threatening blockers**. See
  `docs/design/existential-unknowns.md`.

## Open PRs / registrations
- **hidama-fdb #2** (`ci-flow`: FDB+Flow build + BUGGIFY sim matrix on the 20-runner allotment):
  **PARKED as draft** per owner — do NOT run GitHub CI for hidama-fdb yet; revisit. Workflow + branch
  preserved.
- **hidama-fdb #3** (`RFD66606-5001`, the FdbStorage FFI-shim milestone RFD, draft) and **#4** (the
  current design doc `docs/hidama-design.md`): Claude attribution removed. They OVERLAP the ADR-0001
  narrative — owner to consolidate (distinct roles: one milestone RFD vs one overall design doc). NOTE:
  their commits are on the org noreply email (an over-correction) while `main` uses the real email —
  owner may want them consistent; left as-is per owner.
- **rfds #652** — hidama registered as **site 5** (arc 66606.1.5). The `prek` gates (line-length,
  trope-density, churny-literal on `pen-66606.exs` / `1000-conventions.txn`) were being fixed by an
  agent via plain git — **VERIFY the CI is green** and the registration is clean.

## How to resume (build + run)
- **Build the Flow toolchain:** in the fork checkout — `cmake` + `ninja`, `mono-devel` (the
  actorcompiler is C#), `-DUSE_JEMALLOC=OFF`, boost builds from source automatically; `ninja flow`
  then `ninja fdbserver`.
- **Add a sim workload:** drop `fdbserver/workloads/<Name>.actor.cpp` (CMake `CONFIGURE_DEPENDS`
  auto-globs — no reconfigure), end the file with `WorkloadFactory<T> x;`, make the last include
  `flow/actorcompiler.h`, and set the toml `testName` == the workload's `NAME`. Run:
  `fdbserver -r simulation -f <toml> -s <seed> -b on`. See `docs/sim/run_sim.sh`.
- **Detach long builds with `setsid`** — this desk's shell wrapper kills foreground commands at 120s.
- **GitHub push:** via the OpenBao `github/` engine — cert login on `:8200` (client cert/key at
  `/mnt/c/Users/ernest.lee/.bao-creds/windows-c793aa/`), then `bao-fdb write github/token
  org_name=V-Sekai-fire` (bare path; the `pr` permission set does not exist). Push via **plain git**,
  NOT the rfds `mix` tooling (it auto-stamps Claude attribution).

## Open risks (from the design/verification passes)
- **R1 (load-bearing):** libriscv VM suspend/resume at `ECALL` **under JIT** — **PROVEN in isolation**
  (2026-11-29), `spike/r1-libriscv/` on branch `spike/r1-libriscv-suspend-resume`. A freestanding
  integer-only RV64 guest over vendored libriscv (emit-C→clang→`.so`→`dlopen` backend; libtcc off —
  its in-process JIT is SELinux-W^X-blocked) did 1496 ECALL suspend/resume cycles through translated
  code with PC/registers/instruction-counter preserved, and interpreter ≡ JIT host-call stream + final
  state. Remaining before building on it: drive suspend/resume from a real Flow `ACTOR` `wait()`, and
  prove in-sim BUGGIFY guest determinism under `fdbserver -r simulation`.
- **R2:** wiring the long-lived zone host into the simulator's process-spawn path (for failover tests).
- **R3:** external-transport-in-sim — resolved: keep QUIC external.
- **U3:** JIT determinism — integer/fixed-point is bit-deterministic (corroborated by the R1 spike:
  interpreter ≡ JIT, reproducible across runs, deterministic instruction-count slicing); **trap guest
  F/D opcodes**, pin the AOT toolchain, forbid in-sim compilation; the in-sim BUGGIFY determinism of a
  *guest* is still to prove.
- **U5:** Windows/Flow llvm-mingw cross-build — toolchain absent + FDB has no in-tree mingw path
  (NON-load-bearing; fallback = native-MSVC or ship the Linux binary).
- **U6:** Nix flake build of the fork + Flow — adapt nixpkgs' FDB 7.3.68 derivation; `nix build` unrun.
- **400K commits/s** — NOT provable on WSL; measure on a tuned multi-proxy FDB cluster on real Linux.

## Next steps
1. Build the **Lean→`.actor.cpp` emitter** (handle-based AST + the await/retry/choose sugar + the
   host-call shim) + a build-time compile-check (emit → actorcompiler → gcc).
2. Build the **FdbStorage engine** as Flow actors over `fdbclient` NativeAPI, tested as a
   `TestWorkload` under sim (seed-deterministic), reusing the `HidamaWorkload` pattern in `docs/sim/`.
3. **R1 proven in isolation** (`spike/r1-libriscv/`) — the JIT'd libriscv guest suspends/resumes at
   host-calls, state preserved, interpreter ≡ JIT. Still owed before the stored-proc layer: run that
   guest from a Flow `ACTOR` and assert **in-sim BUGGIFY** determinism (needs the Flow toolchain, U3).
4. Then M2 (relational-logic query + ETNF conformance), REBAC, the Ecto adapter, the benchmarks game;
   400K on a real cluster; the Fly crash-fault deploy.

## Conventions
Atomic commits (one concern, sentence-case, no `feat:`/`fix:` prefix, **NO Claude attribution** — the
rfds tooling auto-stamps it; strip via plain git). ~3% comment density. TDD (red-first). Durations as
ISO 8601 (`PT30M`, `PT1H30M`). All tests use a THROWAWAY fdbserver — NEVER `weftspun-fdb` (port 4700,
which backs OpenBao).
