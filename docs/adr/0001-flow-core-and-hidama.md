# ADR 0001 — Flow-core engine and the hidama rename

Status: accepted · Date: 2026-11-29

## Context

The initial prototype (`record-fdb`) implemented the store as a **Lean** engine over FoundationDB's
external C client (`libfdb_c`), behind a hexagonal `Storage` port, reaching M0 and most of M1
(FdbStorage, a C ABI, large-record splitting, gates). During review several decisions reshaped the
foundation. This ADR records them so the superseded prototype is not mistaken for the target design.

## Decisions

1. **Rename `record-fdb` → `hidama`** (火玉, *hi + tama*, "fireball"). "record" collides with Apple's
   FDB **Record Layer**, which we reimplement-the-pattern-not-the-product; the name invited exactly
   that confusion. `hidama` is verified distinct from existing datastores and on-brand for chibifire.

2. **The engine is an FDB *Flow* (C++) layer**, not a Lean client over `libfdb_c`. Reason: run the
   engine under FoundationDB's **deterministic simulator** (`fdbserver -r simulation` + BUGGIFY) for
   *full-program* deterministic, seed-reproducible testing of hidama's own concurrency (many stateless
   writers, retry, failover, interleavings) — the gold-standard assurance for a strong-consistency
   store. In production it deploys **separately** as a stateless client against a real cluster. This
   supersedes the Lean-over-`libfdb_c` engine (a Flow layer uses the in-process `fdbclient` NativeAPI,
   which is what the simulator can determinize; `libfdb_c` over a socket cannot be).

3. **FDB client/source = the fork `github.com/V-Sekai-fire/datasource-foundationdb`** (carries
   Windows-support fixes), not upstream FoundationDB — required for the llvm-mingw Windows cross-build.

4. **Authoring = emitter-first: a Lean handle-based AST that emits Flow `.actor.cpp`.** Lean stays the
   authoring + verification layer; the actorcompiler + a C++ compiler finish the build. No new AST node
   kinds are required — Flow-awareness is **emitter sugar plus a hand-written host-call shim**
   (C++/fdbclient):
   - pointers / FFI / structs / strings are **handles** (uint ids + buffer indexing + host-calls);
   - **await**: an async host-call recognized by name is emitted as `wait(...)`, and any function
     transitively containing one is emitted as `ACTOR Future<T>`;
   - **retry**: the host-call returns a status code (`CommitResult` ok/conflict/commitUnknown; the shim
     converts Flow `Error`→code), so OCC retry is an ordinary loop — no exceptions in the AST;
   - **choose/when**: a `select(futures[]) → (index, value)` host-call (the shim builds a dynamic N-way
     select via a `Promise` + per-future tagging actor + loser-cancellation), dispatched by an ordinary
     branch. Covers timeout and loop-choose; deterministic under the simulator.
   A build-time compile-check (emit → actorcompiler → compiler) validates the emitter's output.

5. **Transport (open):** either add QUIC/HTTP-3 to Flow's transport in the fork so the RPC is inside
   the simulation, or keep an external transport outside the sim. Decide after the engine is proven.
   The earlier Rust (quinn/h3) RPC prototype is **dropped** — the stack is Lean / C++ / Flow / Elixir.

6. **Testing:** FDB's simulator + BUGGIFY (seed-deterministic) is the concurrency oracle; a port-level
   "SimStorage" idea is dropped in favor of the real simulator. A Fly.io deploy exercises hidama's
   distributed crash-fault (non-Byzantine) behavior across stateless instances; FoundationDB is
   presumed correct for its own consensus.

## Consequences

- The pushed Lean-engine commits are a **superseded prototype**. The Flow engine is effectively a new
  C++/Flow codebase against the fork.
- Retained: the RFD design and non-goals, the name/repo, the governance/CI plan, the Elixir Ecto
  adapter, and the Lean `spec/` theorems (now a formal model + the emitter's verification layer).

## Feasibility

Proven on the development desk: `libflow` builds (boost auto-from-source; actorcompiler via mono;
`-DUSE_JEMALLOC=OFF`); a hand-written `ACTOR` compiles, links, and runs; and a simulation run is
**bit-deterministic per seed** (same seed → identical `Unseed`; different seed → different
interleaving). Full custom-workload-under-sim closes the remaining verification.
