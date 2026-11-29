# RFD: a strong-consistency relational store on FoundationDB for OLTP MMORPG

Status: draft for review. Author: ernest.lee. Date: 2026-11-29.

## Context

We run SQLite-on-FoundationDB (`weftfdb` VFS) for a VR social network and an MMO, and need a
**strong-consistency relational OLTP store that does 400K single-row commits/s on one logical
database** — which SQLite's single-writer fence cannot.

**The contract is the relational model, not a product:** ETNF for OLTP (per C. J. Date — no
NULLs, satellite relations, 6NF-style decomposition), the discipline our `hermes` tooling already
uses. Any engine satisfying it is admissible; no SQL dialect or product is required.

**The way (owner-confirmed): a Record-Layer-style stateless relational store over FDB** — the
Apple FDB Record Layer *pattern* (not its Java code; SIGMOD 2019), reimplemented in our stack
(same philosophy as `weftfdb`). It gives the relational model strong-consistency, many-writer
scale on one logical database **with no primary**, because every operation is an FDB transaction
(strictly serializable) and all state lives in FDB.

**Target workload: OLTP MMORPG.** Small hot working set per player/zone, high commit rate, point
reads and writes. Storage is specialized for this shape; OLAP/scan-heavy is a non-goal.

### Decisions (owner, 2026-11-29)

- **Contract = the relational model, ETNF for OLTP** (relations/tuples/keys; no NULLs; satellite
  relations; 6NF-style). Product-neutral. No SQL dialect required.
- **REBAC contract (relationship-based access control).** The store supports Zanzibar-style
  relationship tuples + userset-rewrite checks, strongly consistent (FDB transactions → no "new
  enemy"), formalized in Lean (reusing the stack's ReBAC types). Access is relational and in-store;
  see *REBAC contract*.
- **A relational database *is* a logic engine; the query surface is relational *logic*
  (Datalog/miniKanren lineage), not a query language.** Codd's model is a fragment of first-order
  logic: ground facts (tuples in relations) + rules (queries, views, policies), answered by
  inference. The surface is composable typed relational operators **plus safe recursive rules**
  (least fixpoint — transitive closure, hierarchies); relational algebra is its non-recursive
  fragment. Relationally pure (sets not bags, no NULLs = absent facts), embedded in the host
  language (no SQL, no parser). **Scale (the Amazon/miniKanren-at-scale lesson): goal-directed, not
  whole-fixpoint.** Point queries and REBAC checks are *demand-driven* — top-down with the query's
  bindings (SLD/miniKanren) or magic-sets specializing a bottom-up pass — so evaluation only touches
  facts reachable from the query constants, via **index lookups** (a check walks edges from the
  subject/object through reverse indexes, bounded depth — Zanzibar-style, never a full least
  fixpoint). **Derived / materialized relations** are kept fresh by **semi-naive *delta*
  (incremental view maintenance)** applied in the writer's transaction, so they stay consistent
  like secondary indexes. Stratified recursion; searches/fixpoints bounded within FDB's 5 s/10 MB
  via continuations; never naive in-memory. Queries, views, and REBAC checks are the same engine.
- **API principle: maximize usability *subject to* relational theory (inviolable base contract).**
  The schema/key/index surface is typed and declarative — relations with typed attributes; PK +
  secondary indexes by composable key expressions; the minimal encoding and tuple keys are
  *derived*, not hand-written (raw bit-packing hidden). Lean's types make illegal schemas
  unrepresentable; ergonomic built-in indexes (value, unique). **Usability is optimized only in
  ways consistent with the relational model** — relational correctness (relations not bags, keys,
  ETNF, no NULLs) is never traded for ergonomics.
- **Delivery: public FOSS repo under `github.com/V-Sekai-fire`, CI/CD, TDD.** Lean core exposes a
  **C ABI** (`@[export]` → `librecordfdb` + `record_layer.h`); a native RPC over HTTP/3 (QUIC, no
  head-of-line blocking) wraps it (not PG
  wire); the Elixir integration is a **native Ecto adapter** (CockroachDB/PG wire ignored). Every
  milestone gate is a test written first; CI runs them against a real FDB; CD ships the store
  binary + the adapter as a **GitHub `mix` dependency** in dev (**Hex.pm publishing deferred to
  GA**). GitHub auth comes from the **OpenBao gh secrets engine** (cert login on :8200 →
  `GH_TOKEN`), so push is autonomous.
- **Implementation = a Record-Layer-style stateless store over FDB** (the pattern, our code).
- **FDB isolated behind an FDB-shaped `Storage` contract** (ordered, strict-serializable, atomic
  mutations, parallel futures, 5 s/10 MB + continuations). The engine never calls `libfdb_c`
  directly; FDB is an adapter; `MemStorage` honors the same contract for tests.
- **Stored procedures = a RISC-V sandbox, libriscv *ported to Lean*** (not vendored C++ — avoid a
  fragile language crossing). **JIT mandatory** for speed; **deterministic via fixed-point guests** +
  controlled codegen. Host-calls into the engine over the `Storage` contract; client layer, not FDB.
  Imperative transactional logic; the declarative side stays the relational-logic engine.
  (Highest-risk/scope item.)
- **Benchmarks are first-class (the benchmarks game):** competitive, reproducible, published;
  naive→optimized variants head-to-head vs reference impls (raw FDB, SQLite-on-FDB, PG, CockroachDB
  [Oxide's FOSS fork `oxidecomputer/cockroach`],
  SpiceDB); plain-Linux, interleaved A/B ≥3 rounds, full guarantees preserved; a CI workflow. See
  *Benchmarks*.
- **peat / PostgreSQL: NON-GOAL.** No PG compute, pageserver, safekeeper, smgr, wal-redo, PG
  extensions, or any peat/Neon component. (The original "need Postgres" dissolved into "need the
  relational model," which the FDB store satisfies directly.)
- **Strong consistency only.** Eventual consistency and conflict resolution are **forbidden**;
  every path is an FDB transaction (strict serializability; conflicts abort-and-retry, never
  resolve-by-discard).
- **No write batching (non-goal).** Each write is its own strongly-consistent commit; throughput
  comes from stateless many-writer scale, not from coalescing writes.
- **No primary / no single writer.** Many identical stateless instances write to one logical
  store; FDB supplies concurrency control.
- **FDB-only live store, one shared cluster** — per-tenant clusters are a **non-goal** (a
  well-supported shared cluster subsumes them). **Deep history / DR = an S3-API object store
  (contract), SeaweedFS expected** (FDB's continuous backup underneath; product a separated choice).
- **Performance target: 400K single-row commits/s on ONE logical database**, strongly consistent,
  no batching — the headline bar.
- **Headline capacity target:** absorb one flagship live event loaded in full (join burst +
  sustained persistence + reaction spike).
- **Deployment plane: the contract is Kubernetes (k8s API).** The store is stateless instances +
  FDB on k8s (a stateless Deployment + the FDB cluster file via ConfigMap/Secret; FDB as a
  StatefulSet or external). No operator/CRDs needed (no peat). The specific distribution (managed
  or self-hosted) is chosen elsewhere; the **contract is k8s**.
- **Record encoding: native, information-theoretically minimal.** Stored record *values* approach
  the per-tuple entropy given the catalog — zero metadata (positional from the heading; no field
  names/tags/count), each attribute bit-packed to its domain minimum (bool 1 bit; domain of N →
  ⌈log₂N⌉; bounded int → ⌈log₂range⌉; varlen → minimal length code + payload), optional entropy
  coding toward H(Pᵢ) for known-skewed domains. 6NF satellites make NULLs cost **zero** bits. Keys
  stay order-preserving (tuple layer) and are outside the minimality claim. Protobuf is a delivery
  format only, never the stored form. See *Encoding: the information-theoretic optimum*.

## The Record Layer pattern — what we build (the whole design)

A **stateless** structured/relational store directly on FDB. All state is in FDB or handed back
to the caller (cursor continuations), so you **scale writers by launching more identical
instances** (paper: "the layer itself is completely stateless"). Correctness and multi-writer
concurrency are delegated entirely to FDB's strictly-serializable transactions. What we
reimplement (language-independent pattern; **not** the Java code, no JVM):

- **Subspace per relation / logical store.** Each relation (and each logical database) is a
  contiguous FDB key-prefix (tuple-layer). One logical database = one prefix; many coexist.
- **Tuples under a clustered primary-key index**; record *values* use a **native, schema-driven
  encoding** (positional, typed from the catalog heading — no per-field tags; Protobuf is only a
  delivery format, never the stored form); a record larger than FDB's **~100 KB value limit** (key
  ≤10 KB, txn ≤10 MB) is split across
  contiguous keys.
- **Secondary indexes written in the *same* FDB transaction** as the tuple → always consistent.
  New indexes start write-only and are **backfilled online** across chunked transactions.
- **Relational query planner over indexes** (programmatic relational API — select/project/
  join/restrict; sorts only when an index supports the order). No SQL required.
- **Continuations/cursors**: an opaque position handed back to the stateless caller keeps every
  long scan inside FDB's **5 s / 10 MB** transaction limits, and lets any instance resume it.
- **Hot same-key aggregates** use FDB **atomic mutations** ("concurrent, conflict-free updates"),
  sidestepping OCC retry — counters, currency, tallies.
- **Schema/metadata** (the ETNF relations + indexes) stored separately, shared, aggressively
  client-cached.

## Architecture: hexagonal ports & adapters (Netflix-style)

Built ports-and-adapters so the relational core is pure and infrastructure is swappable and
testable without FDB:

- **Core / domain (the hexagon):** the relational model — relations, tuples, keys, ETNF/satellites,
  the native value codec, the relational-**logic** engine (algebra + safe recursion / fixpoint).
  **Pure Lean, no I/O, no FDB, no transport.** The
  `spec/` theorems are about this core.
- **Outbound (driven) port — `Storage`, an *FDB-shaped contract*.** The port models FDB's
  capabilities faithfully, not a lowest-common-denominator KV: **ordered keys**, **strictly-
  serializable transactions** (versioned reads, conflict ranges), `get/set/clear/getRange` with
  streaming modes, **parallel futures**, **atomic mutations** (ADD/MAX/…), and the **5 s / 10 MB**
  envelope + continuations. The core depends only on this contract — **never on `libfdb_c`** — so
  FDB is **isolated and swappable**, while the engine still exploits FDB's real power (range reads,
  atomics, futures, strict serializability).
  - **`FdbStorage`** — implements the contract over `libfdb_c` (the C shim). Production.
  - **`MemStorage`** — in-memory, honoring the *same* contract (ordering + strict serializability +
    atomics) so core/algebra unit tests are meaningful without a cluster.
  - Any future store must satisfy the FDB-shaped contract (ordered, strict-serializable, range
    reads, atomic ops) — that is the isolation boundary.
- **Inbound (driving) port — the relational command/query API** (put/get/getByIndex, algebra).
  - **C ABI** (`@[export]` → `librecordfdb`), **HTTP/3 RPC** (QUIC server), **Elixir Ecto adapter** —
    each drives the core through the inbound port. A new transport = a new adapter, core unchanged.

Layout: `RecordLayer/Core/` (domain + ports), `RecordLayer/Adapter/Fdb/` + `Adapter/Mem/`, inbound
adapters in `c/` (C ABI), the RPC server, `driver/` (Ecto). TDD payoff: the core + algebra are
tested against `MemStorage` (fast, deterministic); `FdbStorage` gets its own integration gate; the
strict-serializability / 400K claims are verified only on the FDB adapter.

## Meeting the ETNF relational contract on FDB

- **Relations, not tables with bag semantics.** Each relation is a set of tuples under its key;
  the store enforces keys (no duplicate tuples).
- **No NULLs → satellite relations.** An attribute that may be absent lives in its own relation
  keyed by the entity key (6NF-style). "Missing" = no tuple in the satellite, never a NULL. Each
  satellite is its own subspace; a "join" is a key-prefixed range read.
- **ETNF decomposition** keeps each relation irreducible; the key mapping makes a tuple's
  relations co-locatable (shared key prefix) so a reconstruction reads contiguous ranges.
- This is exactly the `hermes` ETNF/6NF model (build_db.exs), now over FDB instead of SQLite.

## Encoding: the information-theoretic optimum

Principle (Shannon source coding): with the catalog as the shared model held by encoder and
decoder, a stored tuple need carry only its **residual information given the schema** — the
per-tuple entropy L\* = H(V₁…Vₙ | catalog). We encode to that bound under one hard constraint,
**random-access single-row update** (we update one tuple independently, so we reach the
*per-tuple* optimum, not cross-row block compression). Concretely:

- **Zero metadata — within a catalog version.** No field names, type tags, or field count in the
  value — all positional from the heading (what undercuts Protobuf/JSON). A **catalog-version** tag
  is carried once per key-range/subspace (amortized, not per row), so records stay decodable across
  schema evolution without eroding per-row minimality; readers retain every historical schema, lazy
  re-encode on next write.
- **Per-attribute minimum.** bool → 1 bit; a domain/enum/FK of N values → ⌈log₂N⌉ bits (or a
  dictionary index); bounded int [lo,hi] → ⌈log₂(hi−lo+1)⌉ bits; unbounded int → varint/Elias;
  varlen (string/blob) → a minimal length code (Elias-γ, or ⌈log₂max⌉ if bounded) + payload.
  Bit-packed, byte-aligned once at the end (≤7 bits slack per tuple).
- **Toward entropy.** Where a domain is known-skewed (catalog statistics), optional per-attribute
  dictionary / range coding reaches H(Pᵢ) < log₂|Dᵢ|. Gated on stats, since it complicates update.
- **NULLs are free.** 6NF satellites mean an absent optional attribute is *no key* — zero bits,
  not a sentinel; even the present/absent bit is carried by key existence FDB already stores.
- **Keys are exempt.** Index/PK keys use the order-preserving tuple layer (type tags + escaping,
  not bit-minimal) — the price of range scans, outside the value's minimality claim.

Result: a stored value ≈ **Σᵢ H(Pᵢ | catalog)** bits (uniform case Σ log₂|Dᵢ|), strictly below any
self-describing or fixed-width format — which also cuts commit bytes and backup bytes. **Lean
spec** carries it: catalog-relative round-trip (decode ∘ encode = id), a **size bound**
(|encode(t)| ≤ ⌈Σ⌈log₂|Dᵢ|⌉ ∕ 8⌉ for bounded/uniform domains; = the coded length in the entropy
case), and a **no-redundancy control** by `decide` (an encoder emitting a type tag or a NULL
sentinel is provably over the bound → rejected).

## 400K on ONE logical database

A single-row write to a distinct key does **not** conflict, so concurrent writers to one store
scale with FDB's commit pipeline, not a primary:

- FDB: **4M writes/s** (13 nodes), strictly serializable, multi-writer. A single-row commit costs
  ~2 FDB ops (read-version + commit), so **400K ≈ 0.8M FDB ops/s ≈ 20%** of a 13-node cluster;
  the 25M-CCU event's ~1.25M commits/s ≈ 2.5M ops/s stays inside one cluster. **Caveat:** this is
  *per-commit* throughput (one txn/row), needing FDB tuned (many commit-proxies + a scaled GRV path)
  — **do not conflate with the 4M *batched-ops* figure** (mmo-capacity-benchmark).
- **Many stateless instances** issue those commits in parallel; FDB serializes them. Adding
  throughput = adding instances, bounded by the FDB pipeline.
- **Only genuine same-key contention** is OCC-bound (abort/retry) → that data uses atomic
  mutations instead. Distinct-key OLTP (per-player/per-entity rows) never contends — **but avoid
  monotonic keys** (sequential PKs, append-only/monotonic index entries, unsharded counters), which
  hotspot a single storage team: use random/hashed PK distribution, shard hot counters, atomic ops
  (not read-modify-write), and batch GRV.

No batching, no conflict resolution, no primary — and it is one logical database (one subspace),
not sharded into many, so the app sees a single relational store.

## Efficiency on FDB — optimize round-trips, not bytes (latency-aware)

Per the canonical latency numbers (jboner/2841832): main-memory ref ~100 ns, **intra-datacenter
round trip ~500 µs**, 1 KB over the network ~10 µs. An FDB op is ≥1 datacenter round-trip, so **the
round-trip dominates ~5000× over memory** — efficiency is minimizing and overlapping FDB round-trips,
with byte-count a distant second:

- **Parallel futures, not serial reads.** Within a transaction, issue reads concurrently (FDB
  futures pipeline) so N lookups cost ~1 round-trip of latency, not N. The goal-directed evaluator
  batches each step's lookups — a serial get-per-recursion-level is the anti-pattern.
- **Range reads over co-located subspaces.** Keys co-locate a tuple's relation + satellites + its
  index entries under a shared prefix, so one **range read** reconstructs a record / answers a scan
  in ~one round-trip, not many point gets.
- **In-instance cache of hot, immutable data** (schema/metadata, reference relations): memory hit
  ~100 ns vs ~500 µs to FDB — cache first, round-trip on miss (the LFC idea at the logic layer).
- **Prefetch along the plan.** Recursive checks (REBAC edge walks) expand breadth-parallel —
  prefetch the next level's keys together — so depth × round-trip collapses toward depth ∕ parallelism.
- **No read-modify-write for hot aggregates** → FDB **atomic mutations** (one write, no read round-trip).
- **Small values help twice** — info-theoretic encoding means less to transfer (~10 µs/KB) and fewer
  10 MB splits — but round-trips first; per-value compression rarely beats the round-trip it rides on.

**Gate:** count FDB calls/waits per operation (the stack's LD_PRELOAD call-counter; a single-row
update is 1 txn / 2 waits). A plan that adds a serial round-trip per recursion level fails review;
parallel-futures / range-read / cache-hit paths are the target.

**Why not compile the engine *into* FDB?** FDB has **no server-side compute/coprocessor** by design
— every layer is a client; that is what keeps FDB simple and robust. Forking `fdbserver` to embed
the engine is a **non-goal**: fragile, and it forfeits FDB's upgrades and reliability (its whole
value). Colocating engine instances *inside* storage servers buys little — FDB shards/rebalances
keys, so a transaction's keys usually live on other nodes anyway, and it would couple the stateless
layer to cluster topology. The two unavoidable waits (get-read-version, commit) are protocol
round-trips regardless of where compute sits. The sanctioned "compute in FDB" is the **atomic
mutation** (server-side ADD/MAX on the commit path, no read round-trip), used for aggregates.
Otherwise the engine stays a **stateless client layer** in the same datacenter as the cluster;
latency is won by round-trip minimization + caching, not embedding — matching the stack's posture
(link the engine in-process as a *client*, never fork FDB).

**Re-checked against the latency numbers (double-check) — they validate the design.** A single
*serial* writer is round-trip-bound: ~2×500 µs/commit ≈ **~1,000 commits/s**, so 400K/s is reached
by **pipelined in-flight commits + many concurrent writers** (overlapping round-trips), **not**
batching (forbidden) and **not** serial loops — FDB's 4M/s is the aggregate across that concurrency.
A serial commit loop is the anti-pattern. And since even same-DC round trips (~500 µs) — let alone
cross-continent (~150 ms, CA↔NL) — dwarf a 6.9 ms (144 Hz) frame, the store is **never on the frame
path**: the headset predicts locally, the zone ticks in memory, the store takes the async
latest-wins save. The 2012 figures are conservative (modern DC round trips often <200 µs), so our
estimates are upper bounds. (Per-value compression — Zippy 1 K ≈ 3 µs — can't beat a 500 µs round
trip; the info-theoretic encoding is for fewer bytes → fewer splits/round-trips, not per-value
latency.)

## Strong consistency

Every read and write is an FDB transaction: **strict serializability**. A write conflict aborts
and the stateless caller retries; nothing is ever resolved by discarding a write, and there is no
eventually-consistent replica or multi-master conflict layer anywhere. Secondary indexes commit
in the same transaction as their tuple, so the relational invariants (keys, index agreement,
satellite-relation consistency) hold at every commit.

## REBAC contract — relationship-based access control

Access control is **ReBAC** (Zanzibar-style), and because it is **relational by nature** it lives
*in* the store, not beside it:

- **Relationship tuples are relations.** `(object, relation, subject)` is an ETNF relation, stored
  and indexed like any other — with a reverse secondary index (subject → objects). No new storage.
- **Checks = recursive relational rules (Datalog-style).** `check(subject, relation, object)`
  evaluates union / intersection / exclusion / **tuple-to-userset** (hierarchy, e.g. `viewer =
  viewer ∪ editor ∪ parent#viewer`) as safe recursive rules (least fixpoint) over the relationship
  relations — the *same relational-logic engine* as any query; tuple-to-userset is a recursive join.
- **Strongly consistent checks.** Every check runs in an FDB strict-serializable transaction, so
  there is no "new enemy" staleness and no zookie/snapshot-token machinery; a check reflects all
  prior committed writes.
- **Formalized in Lean**, reusing the stack's ReBAC types/theorems (`lean4-rebac-integration`,
  `ipyhop-rebac-architecture`): check soundness (a grant only via a derivation), monotonicity,
  satellite-modelled optional edges (no NULLs).
- **Enforcement via a policy port (hexagon).** The inbound principal arrives through an adapter; a
  **policy port** gates store ops by a REBAC check before read/write. The check engine is core
  relational logic; the principal source is an adapter.

Net: a relationship relation + a check engine (userset rewrites) + a policy port — all within the
relational model and strong consistency, no new subsystem.

## Stored procedures — a libriscv (RISC-V) sandbox in the engine

Imperative/transactional logic (multi-step procedures beyond declarative queries) runs as **RISC-V
programs in a `libriscv` sandbox inside the engine** — the client layer, **not** in FDB (consistent
with *Efficiency*); the same sandbox the stack's godot-sandbox already uses. Why libriscv:

- **JIT mandatory; deterministic via fixed-point.** A stored proc runs inside an FDB transaction,
  so it must be deterministic (survive OCC abort-and-retry) and metered (5 s/10 MB). The game-sim
  tick budget makes **JIT/binary-translation mandatory** (interpreter is ~10–30× too slow). The
  JIT's nondeterminism is from host floats, so **guests use fixed-point arithmetic (no floats)** —
  the standard lockstep-sim technique — with controlled codegen where floats are unavoidable (strict
  IEEE/SSE, no FMA contraction, no fast-math, no x87), plus injected tick+seed, no wall-clock/RNG,
  deterministic alloc/iteration. Metering at translation boundaries. Fast (JIT) *and* deterministic.
- **Port libriscv to Lean — don't vendor the C++.** A Lean↔C++ FFI for the compute engine is an
  interface that can fail, and the engine is core, so RISC-V is **reimplemented in Lean**:
  decode/semantics as Lean (verifiable against `spec/`), and the **JIT backend emits C → compiles via
  the flake's clang → `dlopen`** with the deterministic flags above. Only the FDB client stays C (its
  stable C ABI is unavoidable). **Highest-risk/scope item** — stage it: a Lean interpreter first (pin
  semantics + determinism in `spec/`), then the emit-C JIT for production speed.
- **Isolated & safe.** The guest cannot escape; its only effects are **host-calls** into the engine
  (vmcall-style — `query`, `put`, `getByIndex`, atomic mutations), all through the FDB-shaped
  `Storage` contract and the current transaction.
- **Embeddable, low overhead, cross-arch** (procs are RISC-V; host is any platform the flake builds).

Division of labor: the **declarative** side is the relational-logic (Datalog/miniKanren) engine; the
**imperative/transactional** side is libriscv stored procs — both in the engine, both over the
`Storage` contract, both strongly consistent. (WASM was the alternative; libriscv chosen for
determinism + the stack's existing godot-sandbox tooling.)

**Cutting a layer — the zone/game server as a stored proc.** The stack's zone logic already runs as
godot-sandbox **RISC-V guests**; running those same guests as **long-lived stored procs inside the
store engine** collapses the separate game-server tier into the store, eliminating the game↔store
network hop (the biggest round-trip class). Reconciled with the save-age model: the guest holds the
zone's **live working state in its own memory** and ticks there — it does **not** touch FDB per tick
— host-calling the engine only to **persist latest-wins at the save cadence** and to **commit
durable events (trades/purchases) transactionally**. Consequence: the data layer stays stateless,
but a zone's *live sim* is **zone-affine** (one zone → one instance); on failure another instance
reloads the zone from its FDB save-age state. The instance is then a cell running both the libriscv
sim and the relational engine over FDB — distinct from the rescinded one-box-one-cell (that was
per-database FDB clusters; this is sim/data colocation). Caveats (pass-2): **never commit per-tick**;
**JIT is mandatory** (interpreter is ~10–30× too slow for the tick) with **fixed-point guests** for
determinism — one fast *and* deterministic path, no transient/durable split. Run the sim in the **engine/client tier, never on FDB storage nodes** (it
would starve resolver/log/storage and hit the 400K tail), cgroup-isolated. A zone-affine guest is a
SPOF → cold failover (reload checkpoint + replay durable events; RPO per state class). **One guest
cannot sim 100K players** — the event is ~1,200 zone guests with spatial sharding / interest
management (AOI). An architectural option (a later milestone/variant), not M0.

## Latency-bound means save-age, not frame latency

The headset predicts locally; the zone tick holds state in memory and replicates over QUIC; a
**per-zone save thread writes to the store** (single writer for that zone's own state; a newer
save supersedes an in-flight older one — single-writer backpressure, *not* multi-writer conflict
resolution). The store is the durable save layer, so a store commit (single-digit ms) never
blocks a frame. Metric = **save-age per player-day** (worst; frequency over 1/2/5 s), not
per-commit latency. Purchases/trades that must be durable show a pending state until committed.

**Tail:** a shared FDB cluster's bulk work (large range reads, index backfills) can stretch a
~1.6–4 ms commit to 100–450 ms; under save-age this ages stored state, not play. Bound it: pace
bulk work (bounded continuation slices) and role/cluster (process-role) separation — all **within
the one shared cluster** (per-tenant clusters are a non-goal). FDB batch priority does not help
(it orders read-version admission, not the commit pipeline).

## Headline capacity target: one flagship live event

Parameterised peak: **~100K concurrent in one logical event**, ~80–100 entities per instance,
with a join burst and synchronized spikes. Three loads → three mechanisms:

| Event load | Shape | Handled by |
|---|---|---|
| **Join burst (thundering herd)** | ~300–350 joins/s, each read-heavy + a few writes | reads served from FDB (range reads over the store's indexes) + instance/FDB caches; mostly reads |
| **Sustained persistence** | 100K × 10 Hz single-row commits ≈ ~1M commits/s ≈ 2M FDB ops/s | many stateless writers; ≈ half a 13-node FDB; distinct-key, no contention |
| **Reaction spike** | ~100K near-simultaneous shared-counter increments | **FDB atomic mutations** — conflict-free, strongly consistent |

The event fits **one shared FDB cluster** with margin.

## Completeness review — essentials folded in (validation pass 1)

A web-validated review surfaced gaps, now incorporated; each maps to a milestone:
- **Metadata/catalog store + index state machine** (`WRITE_ONLY → READABLE`) + an **OnlineIndexer**
  background build — required to add an index or a derived logic-view to a *populated* store. → M1/M2.
- **Interactive transactions:** one Ecto `Repo.transaction` = one FDB transaction within 5 s/10 MB;
  QUIC round-trips eat the budget, so **multi-statement bodies are pushed into a libriscv proc**
  (one round-trip, server-side) rather than chatty client calls. → M-D + M-SP.
- **Conflict/retry + idempotency:** the adapter handles `1020 not_committed` (retry) vs `1021
  commit_unknown_result` (unknown → **versionstamp dedupe/idempotency**), with a retry loop. →
  `Storage` contract + M1.
- **Directory/prefix allocator (HCA) + tenant isolation** on the shared cluster — compact prefixes +
  isolation; **evaluate FDB native tenants**; key design is a one-way door. → M1.
- **REBAC beyond `check`:** **ListObjects / Expand**, negation, and **zookies** (consistency tokens)
  — zookies map to **versionstamps** for free. → M-R (ListObjects + zookies now; Leopard-style deep-
  set cache deferred).
- **Versionstamp / commit-version exposure:** record versions (12 B), zookies, read-your-writes
  tokens — exposed through the `Storage` contract. → M1 (CDC deferred).
- **Observability (OTel):** metrics/traces, especially **conflict/retry rate** (hot-key early
  warning), reusing the stack's appsignal-otel-guest. → M1.
- **AuthN principal model:** TLS1.3/mTLS is transport only — define how a caller **binds to a REBAC
  subject** (the policy port's principal). → M-R.

**Deferred (post-GA/later):** TTL/GC of LSN version history; backup/DR + cross-DC (but back up
**metadata atomically with data**); tenant quotas / RFD-2316 growth gate; cost-based planner + stats.
## Completeness review — pass 2 (double-check)

- **Schema-version stamp is mandatory.** "Zero-metadata" holds only *within a catalog version*; a
  catalog-version tag is carried once per key-range/subspace (amortized, not per row), readers retain
  every historical schema, lazy re-encode on next write. — essential-now (encoding refined).
- **Evolution is clean only in 6NF.** Add-attribute = new satellite (no rewrite, no NULL);
  widen/reorder/narrow/fixed→var force a new schema version and can't GC old schemas until migrated;
  narrowing needs backfill + validation. — essential-now.
- **Game-sim tick budget → JIT + fixed-point.** Interpreter is ~10–30× too slow for a 20–30 Hz
  AI/physics tick, so **JIT is mandatory**; determinism (for replay-failover of durable logic) comes
  from **fixed-point guests** + controlled codegen, not from interpreting — one fast *and*
  deterministic path, no transient/durable split. — essential-now.
- **Checkpoint RPO.** Latest-wins loses transient state since the last save on crash; define RPO per
  state class (transient = lossy/rebuilt; durable = zero-loss via transactional events). Zone-affine
  guest = SPOF → cold failover (reload checkpoint, replay durable events). — essential-now.
- **Long-lived determinism** (durable/replayable logic): pin IEEE (no fast-math) or fixed-point,
  inject tick+seed, no wall-clock/RNG, deterministic map-iteration/alloc. — essential-now.
- **Don't colocate the sim on FDB storage nodes** — heavy sim CPU starves resolver/log/storage and
  hits the 400K tail. Sim runs in the engine/client tier (separate nodes, same DC), cgroup-isolated
  — consistent with "engine is a client, not in FDB". — essential-now.
- **Query-engine safety.** The declarative engine accepts only **safe, terminating Datalog**
  (range-restricted, stratified negation, no function symbols), fuel-metered, with a transitive-
  closure cardinality cap; unbounded/Turing-complete computation goes only in **metered stored
  procs**. — essential-now.
- **Encryption + audit (ZFS, no KMS).** FDB OSS has no at-rest encryption → **ZFS native
  encryption** (`aes-256-gcm`; one encryptionroot, children per role — **storage/log/trace all
  encrypted**; AEAD MAC in the blkptr = integrity; AES-NI makes it ~marginal on FDB's IO-bound
  path). **Not OpenBao** (no-go: it stores its data *in* FDB → circular). **Key custody:** a 32-byte
  raw key in **Windows Credential Manager**, loaded by a systemd `ExecStartPre` (`zfs load-key`)
  *before* the FDB unit — the stack's `credr.ps1`/bao-seal unseal pattern, minus the circular dep.
  **No ZFS dedup** (leaks equal blocks). **Backups:** `zfs send --raw` keeps dataset images
  encrypted off-site without the key — but it does **not** cover `fdbbackup`'s logical S3 blobs, so
  the deep-history S3 backup needs **separate encryption** (or back up via raw send). Rotation =
  send|recv + secure trim (`change-key` only rewraps). **Not covered by ZFS:** in-transit (**FDB
  TLS** + **QUIC/TLS 1.3**), live exposure while the key is loaded, leaked dataset names/sizes.
  Write-audit via **versionstamped durable events**; app-field crypto only for non-range PII
  satellites (never order-preserving); read-audit deferred.
- **Backup consistency + upgrade.** Keep the **catalog in-band in the FDB keyspace** so one restore
  -version covers schema+data; continuous backup + mutation log for PITR; FDB major upgrades need a
  coordinated restart; **version the C-ABI and the libriscv guest ABI**. (upgrade deferred.)
- **Headline caveats (honesty).** **400K is *per-commit* (one txn/row)** — plausible on FDB only with
  many commit-proxies + a scaled GRV path; **do not conflate with the 4M *batched-ops* figure**
  (mmo-capacity-benchmark). The 100K event is network-trivial but **one zone guest cannot sim 100K
  players** — it is **~1,200 zone guests** with spatial sharding / interest management (AOI), as the
  sizing already assumes. — essential-now.

## Milestones (gate each on the prior)

**M0 — spike + model.** Define the ETNF→FDB key mapping (relation/satellite subspaces, tuple-layer
keys, clustered PK, one secondary index). Prototype in our stack: write a tuple + maintain its
index in one FDB transaction; read it from a *second* instance (prove statelessness). **Lean
spec** of the mapping: index-consistent-in-one-transaction, key uniqueness, satellite = absence
(no NULL), round-trip. CI `spec` job builds it.

**M1 — stateless store service.** Relations/satellites as subspaces; clustered PK; secondary
indexes maintained in-transaction; continuations for scans over the 5 s/10 MB limits; structured
records (large ones split); exposes a **C ABI** (`@[export]` → `librecordfdb` + `record_layer.h`)
and a thin **native RPC over HTTP/3 (QUIC, no head-of-line blocking)** over it (relational-algebra
ops, not PG wire). **Smoke gate:** a C test
calls the ABI; write via instance A → read via instance B → `fdbcli
getrange` shows the subspace/index layout → kill A, instance B still serves. **Many-writer gate:**
K instances, distinct-key single-row commits, strongly consistent, no lost/duplicated tuples.

**M2 — relational query + ETNF conformance + scale.** Query planner over indexes (select/project/
join/restrict); shared cached schema/metadata; online index backfill. **ETNF gate:** no NULLs
(satellites enforced), keys enforced, decomposition irreducible — checked by a conformance suite.
**400K gate:** one logical store, 10 Hz single-row commits, **≥ 400K op/s** strongly consistent,
no batching. **Latency gate** (save-age) + **event-load gate** (join burst + ~1M w/s sustained +
100K atomic increments).

**M-D — Elixir Ecto adapter (TDD, alongside M1→M2).** `driver/` implements `Ecto.Adapter` +
`Ecto.Adapter.Schema` + `Ecto.Adapter.Queryable` over the store's native RPC: Ecto query AST →
the store's relational algebra; `Repo.insert/all/update/delete`, changesets, migrations. **No SQL,
no PG/Cockroach wire.** Gate: an ExUnit suite runs a real Ecto `Repo` against a live store instance
(insert / query / update / transaction), written red-first.

**M-R — REBAC (builds on M2's relational algebra, TDD).** Relationship relation + reverse index;
a `check(subject, relation, object)` engine evaluating userset rewrites (union/intersection/
exclusion/tuple-to-userset) as relational-algebra queries; a **policy port** gating ops.
**Lean gate:** check soundness + monotonicity theorems (reusing the stack's ReBAC types).
**Consistency gate:** a write-then-check sees the write (no "new enemy").

**M-SP — stored procedures (libriscv, TDD).** Embed `libriscv`; a host-call ABI (`query`/`put`/
`getByIndex`/atomic) into the engine within the current transaction; instruction metering bounded
to the 5 s/10 MB envelope; determinism gate (same inputs → same effects across OCC retries).

**M3 — hot aggregates + ops.** Atomic-mutation index/aggregate types for contended keys;
contention/retry handling; FDB→S3 backup wired; optional pluggable index types (spatial, vector)
as the path to capabilities PG extensions would have given — as *index maintainers*, not PG.

## Verification

- **Lean gate (M0/M2):** `lake build` of the key-mapping + index-consistency theorems, incl.
  broken-writer controls proved by `decide` (stale index, NULL-instead-of-satellite, duplicate key).
- **Smoke / statelessness gate (M1):** write-A / read-B / `getrange` / kill-A-still-serves.
- **Many-writer strong-consistency gate (M1):** K instances, distinct-key commits, serializable;
  then a same-key contention test that must route to atomic mutations (OCC retry bounded).
- **ETNF conformance gate (M2):** no NULLs, satellite-relation absence semantics, key uniqueness,
  irreducible decomposition.
- **400K gate (M2):** `fdb_floor` on **plain Linux** first; one logical store at ≥ 400K single-row
  commits/s strongly consistent; report FDB ops/s and OCC abort rate; A/B ≥3 interleaved rounds.
- **Latency gate (M2):** save-age per player-day (worst; frequency over 1/2/5 s) under neighbour
  bulk load; player-day open-loop; `--dump` pooled with Python (not `od -w4`).
- **Event-load gate (M2):** replay the flagship-event trace on one FDB cluster; save-age bounded
  through burst + sustained + spike; FDB write rate flat during the (read-heavy) join burst.
- **`foundationdb.allow`:** no `fdb_transaction_set_option` without a listed reason + sign-off;
  commits strictly serializable and durable-on-return.

## Benchmarks (the benchmarks game)

Measurement is first-class — competitive, reproducible, published; the benchmarks-game ethos:
many variants of each task, head-to-head, **no cheating** (full FDB guarantees preserved — no
snapshot reads / GRV cache; `check_surface.sh` enforces).

- **Opponents (reference impls):** raw FDB (`fdb_floor`, the floor), SQLite-on-FDB (current stack
  store), **PostgreSQL** + **CockroachDB — Oxide Computer's FOSS fork** (`oxidecomputer/cockroach`;
  upstream CRDB is BSL, the Oxide fork stays FOSS and pins a reproducible version buildable in the
  flake) (OLTP relational), **SpiceDB** (Zanzibar ReBAC) for the
  check workload — plus our own naive→optimized variants.
- **Tasks:** YCSB A–F; the **400K-on-one-logical-database** write test; the **game_load player-day**
  open-loop (save-age, 16×20 Hz×90 min); the **flagship event-load** trace (join burst + ~1M w/s +
  100K atomic increments); a **REBAC check** workload (latency/throughput, deep hierarchies); a
  **recursive / transitive-closure** task for the logic engine.
- **Variants head-to-head (the game):** naive serial-get → parallel-futures → range-read →
  in-instance cache → magic-sets/goal-directed — each benchmarked so every optimization's gain (or
  regression) shows, with **FDB round-trip counts beside latency**.
- **Rules (stack-consistent):** plain **Linux** runner only (WSL/Mac host-bound, untrustworthy);
  `fdb_floor` first (second-long host waits → stop); **interleaved A/B ≥3 rounds**; report
  p50…**p99.9999/max** + hitches per player-day over 20/50/100/250/500/1000 ms; print each arm's
  binary hash (prove the arm ran the intended build).
- **Published + CI:** a `bench/` suite run by a Nix-flake GitHub Actions **benchmark workflow**
  (reproducible), results committed to the repo (a results table/page). The 400K / save-age /
  round-trip perf gates are benchmark-game entries, not one-off checks.

## Delivery — repository, CI/CD, TDD, Elixir Ecto adapter

- **Repository:** public FOSS repo under **`github.com/V-Sekai-fire`** (proposed name `record-fdb`;
  MIT license, V-Sekai convention). Monorepo: `c/` (FDB shim), `RecordLayer/` (Lean core +
  C-ABI exports + native RPC server), `include/record_layer.h` + `librecordfdb` (the C ABI),
  `spec/` (Lean theorems), `driver/` (Elixir Ecto adapter), `bench/` (the benchmarks game),
  `.github/workflows/`, `flake.nix` +
  `flake.lock`.
- **Reproducible env via a Nix flake.** `flake.nix` pins every toolchain — Lean (elan/lean4), the
  C toolchain, **llvm-mingw (ucrt)** for the Windows cross-build, **FoundationDB** client+server
  (nixpkgs), Elixir/OTP — and provides a `devShell` with a **UTF-8 locale** (`glibcLocales`,
  `LANG`/`LC_ALL=C.UTF-8`, `ELIXIR_ERL_OPTIONS=+fnu` so Elixir runs utf8, not latin1), build
  `packages` (Linux/macOS + the llvm-mingw Windows binary; the Elixir adapter is a repo `mix` dep,
  not a flake output) and `checks` (the CI gates).
  CI/CD run the flake, not ad-hoc installs; `flake.lock` makes builds reproducible.
- **C ABI from Lean (embeddable library).** The Lean core exposes a stable **C ABI** via
  `@[export]` — `include/record_layer.h`, `librecordfdb` — `rl_open/put/get/get_by_index/query/
  begin/commit/…`. Two FFI directions: C **into** Lean (`@[extern]` FDB shim) and Lean **out** to C
  (`@[export]` record-layer), per the lean4-ffi-cross-release pattern. So the store embeds directly
  in C/C++ hosts (e.g. an engine module, like the stack's "link into a C host" recipe) and binds to
  other languages.
- **Store protocol: a native binary RPC over HTTP/3 (QUIC).** Relational-algebra ops
  (put/get/delete/scan/query), our own payload, **not PG wire**, a thin wrapper over the C ABI.
  **HTTP/3 over QUIC → no head-of-line blocking** — each in-flight request is its own QUIC stream,
  so a slow scan never stalls others — matching the stack's QUIC transport. Clients (the Elixir
  adapter, future ones) speak it.
- **Elixir integration = a native Ecto adapter, CRDB/PG ignored.** `driver/` implements Ecto's
  `Adapter` + `Schema` + `Queryable` behaviours directly over the store RPC; Ecto's query AST
  (from/where/join/select — already relational) maps to the store's relational algebra. No SQL
  parser, no wire emulation — the store's relational model and Ecto's AST line up, so it is direct.
- **CI (GitHub Actions), all under the Nix flake** (`nix develop` / `nix flake check`; toolchains
  pinned by `flake.lock`): (a) build Lean + C, link `libfdb_c`; (b) `lake build` the `spec/`
  theorems; (c) integration gates against a **real FDB from the flake** (`configure new single
  memory`) — smoke, strong-consistency, ETNF-conformance, size-bound; (d) Elixir `mix test`
  running the Ecto adapter against a live store instance. All green = merge.
- **CD:** tagged releases build **all** artifacts with **`nix build`** (reproducible) — the store
  binary + `librecordfdb` for Linux/macOS, **and the Windows binary cross-compiled with llvm-mingw
  (ucrt) inside the flake**. In dev the Elixir adapter is consumed via a GitHub `mix` dep
  (`{:record_fdb, github: "V-Sekai-fire/record-fdb"}`); **Hex.pm publishing is a GA step, not dev**.
  One toolchain path, no separate Windows CI.
- **TDD:** every milestone gate is a **failing test written first** (red → green → refactor); the
  gates here and under Verification are the suite, authored before the code they check. CI enforces.
- **Code style: ~3% comment density** — sparse, meaningful comments (the *why*, not the *what*); no
  over-commenting. A CI lint flags files that stray far from it.

## Non-goals

peat / PostgreSQL and every Neon component; SQL dialect and CockroachDB/PG **wire** compatibility (ignored — the Elixir integration is a native non-SQL Ecto adapter, not wire emulation); PG C extensions (PostGIS/
pgvector) as such (capabilities return later as pluggable FDB index types); eventual consistency;
conflict resolution; write batching; multi-master via conflict resolution; **per-tenant FDB
clusters** (the shared cluster subsumes them); **forking `fdbserver` / running the engine inside
FDB storage servers** (FDB has no server-side compute — the engine is a client layer); OLAP /
scan-heavy workloads; the Java Record Layer code / a JVM. (Hex.pm publishing is **not** a non-goal — deferred to GA; dev uses a GitHub `mix` dep.)

## API combinators (resolved — no open decisions remain)

The last open item (the key-expression / index-maintainer set) is resolved — usability-first,
within relational theory:

- **Relation declaration** (typed, declarative): `relation name heading pk satellites indexes`.
  The **heading** is a type-level list of `(attr, domain)`; the **primary key** is a key expression
  over the heading — **mandatory**, a true candidate key, uniqueness enforced; **optional
  attributes become satellite relations** (no NULLs); **indexes** is a list of maintainers. Lean
  types reject references to absent/ill-typed attributes and derive the record type + encoding.
- **Key expressions** (build an order-preserving tuple key from attributes): `field a` (project a
  typed attribute), `k₁ ++ k₂` (compose composite keys — order-preserving tuple concat), and pure
  **total** `map f` for derived keys (a key is a deterministic function of the tuple). Per-domain
  order-preserving byte coding is built in.
- **Index maintainers** (kept in the record's own transaction): `value kexpr` (non-unique
  secondary; entry = kexpr ++ PK → ∅), `unique kexpr` (candidate-key constraint; entry = kexpr →
  PK; a conflicting insert fails in-txn), `aggregate (count | sum a) kexpr` (conflict-free via FDB
  **atomic mutations** — the hot path), plus a pluggable `IndexMaintainer` interface for later
  spatial/vector types. All maintainers persist through the hexagon's `Storage` port.

**Relational-theory floor (inviolable):** a relation is a set (dedup by key, no bags); every
relation has a declared key; optional data is a satellite, never a NULL; indexes are derived, never
a second source of truth.

**All decided** (see Decisions): relational-model/ETNF contract; native (info-theoretically
minimal) encoding, not Protobuf; programmatic relational **logic** (Datalog/miniKanren lineage — a
relational DB is a logic engine — no textual query language);
usability-first API within relational theory; hexagonal ports-and-adapters; shared FDB cluster;
strong-consistency only; no batching; deployment contract = Kubernetes; C ABI; HTTP/3 RPC; Elixir
Ecto adapter; FOSS MIT under V-Sekai-fire; Nix-flake CI/CD; TDD; Hex at GA. Non-goals as listed.
