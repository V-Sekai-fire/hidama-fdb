# Site 5 register: hidama-fdb

Arc: `urn:oid:1.3.6.1.4.1.66606.1.5` · PEN: `urn:oid:1.3.6.1.4.1.66606` · Category: 1 (documents)
· Rule: `rfd/1000-conventions.txn` in `V-Sekai-fire/rfds`

This repository allocates 5NNN serials. The PEN plan in `V-Sekai-fire/rfds` (`pen-66606.exs`)
lists this site and points here; it copies no rows. A serial is appended once, never removed and
never reused, because it is the last arc of an OID. A retitle renames a document and does not
renumber it.

## Allocated

| Serial | Document | Registered |
| --- | --- | --- |
| 5001 | [`5001-fdbstorage-ffi-shim.md`](5001-fdbstorage-ffi-shim.md) | 2026-11-29 |
| 5002 | [`spike/5002-r1-libriscv/`](../../spike/5002-r1-libriscv/README.md) — R1: libriscv suspend/resume under the JIT | 2026-11-29 |
| 5003 | [`spike/5003-emitter-actorcompiler/`](../../spike/5003-emitter-actorcompiler/README.md) — U2: emitter output through the actor compiler | 2026-11-29 |
| 5004 | [`spike/5004-float-determinism/`](../../spike/5004-float-determinism/README.md) — U3: float vs fixed-point determinism | 2026-11-29 |
| 5005 | [`5005-quic-in-flow.md`](5005-quic-in-flow.md) — U4: QUIC/HTTP-3 in Flow, or external (decided: external) | 2026-11-29 |
| 5006 | [`5006-transport-in-sim.md`](5006-transport-in-sim.md) — R3: transport in the simulation (decided: in-sim request streams) | 2026-11-29 |
| 5007 | [`spike/5007-insim-determinism/`](../../spike/5007-insim-determinism/README.md) — in-sim BUGGIFY determinism of HidamaWorkload | 2026-11-29 |
| 5008 | [`spike/5008-zone-failover/`](../../spike/5008-zone-failover/README.md) — R2: zone-authority lease, fencing, failover (pure Flow) | 2026-11-29 |
| 5009 | [`spike/5009-zone-float-determinism/`](../../spike/5009-zone-float-determinism/README.md) — hardware-float guest interp≡JIT determinism | 2026-11-29 |
| 5010 | [`spike/5010-flowrv/`](../../spike/5010-flowrv/README.md) — a RISC-V (RV64I) interpreter as a Flow ACTOR | 2026-11-29 |
| 5011 | [`spike/5011-flowrv-storage/`](../../spike/5011-flowrv-storage/README.md) — the Flow RISC-V interpreter does real FDB storage (get/set/commit via ECALL — the raw-KV storage *substrate*; the guest-facing surface is the engine's referee-gated guarded commit, see [`stored-procs-under-flow-engine.md`](../design/stored-procs-under-flow-engine.md)) | 2026-11-29 |
| 5012 | [`spike/5012-commit-scaling/`](../../spike/5012-commit-scaling/README.md) — commit-path scaling: single-row commits/s vs cluster size, calibrating the Lean/MiniZinc sizing model | 2026-11-30 |
| 5013 | [`spike/5013-entity-etnf/`](../../spike/5013-entity-etnf/README.md) — entity-server in ETNF: model the 100-byte entity packet as relations + AOI query + authoritative tick-commit (M2 first slice) | 2026-11-30 |
| 5014 | [`spike/5014-netphys-rebac/`](../../spike/5014-netphys-rebac/README.md) — networked-physics authority in REBAC (Oculus cube-sandbox on hidama): ownership/authority as REBAC relations in the serializable commit, zero forks by construction. Also: zone hand-over = one serializable commit (`domain/spec/Hidama/Zone.lean`); cross-cluster border transfer = a fenced macaroon baton-pass per RFD66606-2288 (guest capabilities as macaroons), minted from a REBAC check (RFD66606-2200), implemented in `domain/spec/Hidama/Transfer.lean` + `Macaroon.lean`; content-addressed casync asset store on ETNF (`domain/spec/Hidama/Asset.lean` + native fork impl `V-Sekai-fire/datasource-foundationdb#25`) | 2026-11-30 |
| 5015 | [`spike/5015-riscv-featureset/`](../../spike/5015-riscv-featureset/README.md) — RISC-V guest featureset, the fastest bit-perfect ISA: authoritative tier = rv64imac integer (Sim2-deterministic, ~21× mul/div, deterministic atomics); bit-perfect client = rv64gc hardware-f64 with `-ffp-contract=off` (mandatory); vectors deferred; permissive runtime (compiler-rt / Berkeley SoftFloat + FreeBSD msun, pinned libm), no GPL/LGPL | 2026-12-01 |
| 5016 | [`spike/5016-riscv-vectors-determinism/`](../../spike/5016-riscv-vectors-determinism/README.md) — RISC-V deterministic vectors (deferred): libriscv RVV is a non-functional stub; bit-perfect vectors ~2.5× via pinned-partition reductions + fleet-pinned VLEN; integer-widening RVV first when picked up; deferred for emulator reasons, not a determinism wall | 2026-12-01 |
| 5017 | [`spike/5017-xdp-quic-steer/`](../../spike/5017-xdp-quic-steer/README.md) — XDP QUIC L4 Connection-ID steering (QUIC-LB) for the game/zone-server fleet: one OS-independent decode (`quic_lb.h`) + thin Linux & ebpf-for-windows XDP adapters sharing it, XSKMAP redirect to a local AF_XDP worker; CID encoding = picoquic QUIC-LB clear method (fz_quic vendors picoquic); cross-machine DSR is a Linux-only extension | 2026-12-01 |
| 5018 | [`spike/5018-fdbserver-quic-dataplane/`](../../spike/5018-fdbserver-quic-dataplane/README.md) — fdbserver HTTP/3 data plane: move the gateway's `rebac_apply` (GRAB/TAKE/RELEASE + the 64 Hz AOI state-feed) into `fdbserver`'s fz_quic request path, verifying the RFD66606-2288 capability inside the guarded commit (RFD66606-2200 referee), with Mode A/B owner routing and a published EntityPacket wire contract (spike 5013); the scheduled build of [`edge-transport.md`](../design/edge-transport.md). The HTTP/3 transport in `fdbserver` already exists; this is the data-plane handler on top | 2026-12-01 |
| 5019 | [`spike/5019-schema-as-logic/`](../../spike/5019-schema-as-logic/README.md) — storage schema as logic: the physical layout (key/value columns, key encoding, index) of every relation is data (a `schema` relation), not per-relation C++; the storage layer keeps only a byte-KV primitive + one generic schema-driven codec + one meta-schema bootstrap. Proven standalone; to be folded into RelEngine on `datasource-foundationdb` | 2026-12-02 |
| 5020 | [`spike/5020-cube-sandbox/`](../../spike/5020-cube-sandbox/docs/the-cube-sandbox.md) — the Babylon.js + WebXR cube-sandbox client, vendored from `V-Sekai-fire/cube-sandbox`: the website and the authoritative physics both live in FDB and are reached over HTTP/3 — the static site is served from the store under `("web", path, chunk)`, the wire is the 100-byte EntityPacket with exact integer Makima prediction; a GitHub Pages workflow serves the self-contained demo. Consumes 5013/5014/5018 + [`edge-transport.md`](../design/edge-transport.md) | 2026-12-02 |
| 5021 | [`spike/5021-query-surface/`](../../spike/5021-query-surface/README.md) — the REBAC check as a recursive query on RelEngine, not code: the host seeds the membership/subgroup/grant facts and the `member`/`can_read` rules as data over a cyclic subgroup graph, and the guest issues `can_read` checks as queries; proves RelEngine evaluates recursive, multi-valued rules to a terminating fixpoint on the real `fdbserver` transaction path. Lands the recursive/multi-valued engine + fixture on `datasource-foundationdb` with a `.#fdbserver` BUGGIFY gate | 2026-12-02 |
| 5023 | [`spike/5023-aot-relengine/`](../../spike/5023-aot-relengine/README.md) — AOT-compile the RelEngine evaluator together with the rules (the Futamura first projection): a partial evaluator unrolls the generic rules-as-data evaluator against a fixed rule set, removing the rule-table scan, the byte deserialization and the generic term/predicate dispatch, built with `clang -O2 -flto`. A standalone host harness ports the fork's recursive `RelEngine.cpp` (5021); facts stay data. Differential-correct (AOT == interpreted == the `RelEngine.lean` oracle on content_type + the cyclic REBAC `check`), bit-stable across `-O0/-O1/-O2/-O2-flto`, ~2.4x overall (up to 5.6x) | 2026-12-02 |

## Retired

None.
