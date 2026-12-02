# hidama — handoff / resume notes

Entry point for whoever works on hidama. The repo is `hidama` locally; the GitHub repo is `hidama-fdb`.

## What hidama is
A strong-consistency relational-logic store on FoundationDB for OLTP MMORPG — the Apple FDB Record
Layer *pattern*, reimplemented, not the product. Name: hidama (火玉, "fireball"). The contract is the
relational model / ETNF (no NULLs → satellite relations), programmatic relational **logic**
(Datalog/miniKanren), Zanzibar REBAC in-store, and an information-theoretically-minimal native
encoding. Full design: `docs/hidama-design.md`; roadmap: `docs/RFD.md`. Non-goals: Postgres/SQL wire,
eventual consistency, write batching, per-tenant FDB clusters, forking fdbserver.

## Architecture
One RISC-V guest substrate, two hosts:

- **Authoritative / deterministic tier** — hidama runs authoritative zones as a custom RV64I **Flow
  interpreter** (`fdbserver/workloads/FlowRVStore.cpp` in the fork). A guest ECALL is a Flow `co_await`,
  so suspend/resume at an ECALL needs no native unwind, and the interpreter is Sim2-deterministic
  (integer-only, no ambient clock or RNG). Its ECALLs drive real FDB storage — `get` / `set` / `commit`
  and a referee-gated guarded commit — against the ambient transaction.
- **Client / dirty tier** — clients and personas run guests on the **libriscv JIT** in godot-sandbox,
  for speed, off the deterministic path.
- **Ownership and authority are REBAC relations** checked inside the strict-serializable commit
  (RFD 2200): the store is the referee, and a guest can neither forge nor steal authority. The zone
  relay only routes (RFD 2493).
- The **relational-logic engine** (`fdbserver/workloads/RelEngine.{h,cpp}`) evaluates goals over
  rules-and-facts-as-data — goal-directed, fuel-bounded, deterministic. Logic is data: content-type
  resolves from a stored rule `ctype(P,T) :- ext_of(P,E), mime(E,T)`, and `web_serve` / `rebac_apply`
  take the same shape. The guest sees relational ops, never raw keys.
- The engine is an FDB **Flow (C++20 coroutine)** layer, run under the deterministic simulator
  (BUGGIFY) for seed-reproducible testing and deployed as a stateless client in prod.
- RPC keeps **QUIC/HTTP-3 external** to the sim; in-sim RPC is Flow's TCP `IConnection`. At-rest
  encryption is ZFS native; deep history goes to S3 (SeaweedFS); deployment is Kubernetes; licence MIT.

## The fork
The FDB client and source is **`V-Sekai-fire/datasource-foundationdb`** on **FoundationDB 8.0**. 8.0
removes the actor compiler — Flow actors are C++20 coroutines, and the build needs no C# toolchain.
Checkout: `/mnt/fire/1-transport/meshing-pen/6-datasource/foundationdb`. The Nix flake builds
`.#libfdb_c`.

## How to resume (build + run)
- **Build (8.0):** gcc 16 (`-fcoroutines`), boost 1.89, and a Linux dotnet-9 for vexillographer —
  `nix-shell -p gcc cmake ninja pkg-config openssl lz4 zlib jemalloc toml11 msgpack-cxx fmt boost
  dotnet-sdk_9 'python3.withPackages(ps:[ps.jinja2 ps.markupsafe])'`, then `ninja fdbserver`. Or the Nix
  flake. `-DWITH_ROCKSDB=OFF` keeps the build small.
- **Add a sim workload:** a C++20-coroutine `TestWorkload` at `fdbserver/workloads/<Name>.cpp` —
  `WorkloadFactory<T> factory(UntrustedMode::False);`, a `static constexpr auto NAME`, includes
  `fdbclient/NativeAPI.h` + `fdbserver/tester/workloads.h`, no `actorcompiler.h`. `fdb_find_sources`
  auto-globs. Run: `fdbserver -r simulation -f <toml> -s <seed> -b on`.
- **Guest ELFs:** freestanding RV64I via the unwrapped clang —
  `clang --target=riscv64 -march=rv64i -mabi=lp64 -nostdlib -static -fuse-ld=lld` (use
  `llvmPackages.clang-unwrapped`; the Nix cc-wrapper injects an x86 flag riscv rejects).
- **Long builds** run as systemd user oneshots; this desk's shell kills foreground commands at 120 s.
- **GitHub push:** via the OpenBao `github/` engine — cert login on `:8200` (client cert/key at
  `/mnt/c/Users/ernest.lee/.bao-creds/windows-c793aa/`), then `bao-fdb read github/token
  org_name=V-Sekai-fire`. Push via **plain git**, not the rfds `mix` tooling (it auto-stamps attribution).
  The fork's CI runs `format.yml` (clang-format) and `tidy.yml` (clang-tidy); `main` is protected.

## Open risks (each needs a spike)
- **R2 — process-kill failover:** register a zone host as a *true simulated process* so
  `MachineAttrition` kills the lease-holder mid-tick (spike 5008 covers the lease/fence logic against
  competing actors, not a process kill).
- **Typed, indexed schema surface:** grow schema-as-logic (spike 5019) from the flat column split to the
  RFD §API-principle surface — typed attributes, composable key-expression and secondary indexes,
  Lean-typed schemas — then fold it into `RelEngine`.
- **400K commits/s:** a target measured on a tuned multi-proxy FDB cluster on real Linux, not on this
  desk. Not a blocker.
- **Windows cross-build:** the mstorsjo llvm-mingw toolchain and a `CMAKE_SYSTEM_NAME=Windows` toolchain
  file exist (fork #30); the full Windows FDB cross-build on 8.0 is pending.

## Next steps
1. Grow the relational-logic engine: `web_serve` (the ordered chunk fold + 200/404) and `rebac_apply`
   through the guarded commit, then the typed/indexed schema surface, the Ecto adapter, and ETNF
   conformance.
2. The fdbserver HTTP/3 data plane (spike 5018): the authority request path plus static-asset GET
   serving behind the sans-io fz_quic core, BUGGIFY-gated. The real-socket transport exists
   (`FlowQuicUdp`: fz_quic over Net2/Sim2 `IUDPSocket`).
3. The Fly crash-fault deploy; the 400K measurement on a real cluster.

## Conventions
Atomic commits (one concern, sentence-case subject, no `feat:`/`fix:` prefix, no Claude attribution — the
rfds tooling auto-stamps it, so push via plain git). Full descriptive names, no abbreviations; explicit
types, no `auto`. About 3% comment density, why-not-what. TDD, red first. Durations as ISO 8601
(`PT30M`). Tests use a throwaway fdbserver — never `weftspun-fdb` (port 4700, which backs OpenBao). The
gate is `fdbserver -r simulation -b on`: fork-free and double-run bit-identical Unseed.
