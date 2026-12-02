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
Apple FDB Record Layer *pattern* (not its Java code; SIGMOD 2019), which our stack reimplements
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
  **C ABI** (`@[export]` → `libhidama` + `hidama.h`); a native RPC over HTTP/3 (QUIC, no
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
  controlled codegen. Host-calls go into the **relational-logic engine** (relational queries + the referee-gated guarded commit — the REBAC authority check inside the strict-serializable commit), not the raw `Storage` port; `Storage` is the engine's own substrate, below the guest; client layer, not FDB.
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


## Parts

The full design is split across [`docs/design/`](design/):

1. [**The design**](design/the-design.md) — the Record Layer pattern, hexagonal ports & adapters, the ETNF relational contract, and the information-theoretic encoding.
2. [**Scaling, consistency & access**](design/scaling-consistency.md) — 400K commits/s on one logical database, round-trip efficiency, strong consistency, the REBAC contract, and the RISC-V stored-procedure sandbox.
3. [**Capacity & delivery**](design/capacity-delivery.md) — save-age latency, the flagship-event capacity target, completeness reviews, milestones, verification, benchmarks, delivery, non-goals, and the resolved API combinators.
4. [**Edge & transport**](design/edge-transport.md) — how a client reaches the store: HTTP/3 in `fdbserver`, the three-terminator model (no Caddy), owner-redirect routing (Mode A/B), designated-gateway CID bootstrap, and the routable Connection-ID as a capability.

Empirical scaling rationale (spike 5012): [`commit-scaling`](design/commit-scaling.md).

Guest capabilities are **macaroons minted from REBAC** (RFD66606-2288, caveats + HMAC-chain
attenuation) — used for the cross-cluster entity transfer (a fenced border crossing). Networked-physics
authority, zone hand-over, the cross-cluster transfer, and a content-addressed asset store on ETNF are
built in [spike 5014](../spike/5014-netphys-rebac/README.md) (`spec/Hidama/{Authority,Zone,Transfer,Macaroon,Asset}.lean`).

## Next steps

1. Grow the relational-logic engine: `web_serve` (the ordered chunk fold plus 200/404) and
   `rebac_apply` through the guarded commit, then the typed, indexed schema surface (spike 5019), the
   Ecto adapter, and ETNF conformance.
2. The fdbserver HTTP/3 data plane ([spike 5018](../spike/5018-fdbserver-quic-dataplane/README.md)): the
   authority request path and static-asset GET serving behind the sans-io fz_quic core, BUGGIFY-gated.
   The real-socket transport is in place (`FlowQuicUdp`: fz_quic over Net2/Sim2 `IUDPSocket`).
3. The Fly crash-fault deploy, and the 400K-commits/s measurement on a tuned multi-proxy cluster.

Build and run steps: [`building.md`](building.md).
