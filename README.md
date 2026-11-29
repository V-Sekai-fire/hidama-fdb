# record-fdb

A strong-consistency **relational-logic store on FoundationDB** for OLTP MMORPG workloads — the
Apple FDB Record Layer *pattern* reimplemented in Lean (not the Java code, no JVM). A relational
database is a logic engine: ETNF relations (no NULLs — satellite relations), a native
information-theoretically-minimal record encoding, and a Datalog/miniKanren-lineage relational-logic
query surface. Strongly consistent (every operation is an FDB transaction), stateless, no primary.

Status: **early build (M0)**. FOSS, MIT.

## What it is

- **Relational model, ETNF for OLTP** (C. J. Date — no NULLs, satellite relations, 6NF-style). The
  contract is the relational model, not a product.
- **Record-Layer pattern on FDB:** relations as tuple-layer subspaces, clustered primary keys,
  secondary indexes maintained in the same transaction, continuations within FDB's 5 s / 10 MB.
- **A relational DB is a logic engine:** the query surface is programmatic relational *logic*
  (Datalog/miniKanren), goal-directed for point queries/REBAC, semi-naive-delta for views. No SQL.
- **Zanzibar-style REBAC** in-store (relationship tuples are relations; checks are recursive rules).
- **Stored procedures:** a RISC-V sandbox (libriscv, ported to Lean), JIT, deterministic via
  fixed-point — the same guests that run the game sim.
- **Hexagonal ports/adapters:** a pure Lean core behind an FDB-shaped `Storage` port; `FdbStorage`
  (libfdb_c) for production, `MemStorage` for tests.
- **Interfaces:** a C ABI (`librecordfdb`), an HTTP/3 (QUIC) RPC, and an Elixir **Ecto adapter**.

Design: see [`docs/RFD.md`](docs/RFD.md). Numbered RFDs (site 5, 5NNN serials): [`docs/rfd/`](docs/rfd/SERIALS.md).

## Layout

```
spec/         Lean specification + theorems (the core's invariants)
RecordLayer/  Lean core (domain + ports) and adapters
c/            C FDB shim (@[extern]) and the record_layer.h C ABI
driver/       Elixir Ecto adapter
bench/        the benchmarks game
flake.nix     reproducible toolchain (Lean, C, FoundationDB, Elixir, llvm-mingw)
```

## Build

All toolchains come from the Nix flake:

```
nix develop        # dev shell with lean4, clang, foundationdb, elixir
nix flake check    # spec build + integration gates
```

Encryption at rest is provided by **ZFS native encryption** of the FDB storage datasets (no KMS).
In-transit uses FDB TLS and QUIC/TLS.
