<!--
SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
SPDX-License-Identifier: MIT
-->

# Plan — Hidama as a logic language on a full RISC-V machine, plus seed data: a model-first Lean simulation, spikes, and a live distributed demo

## Context
The live page `https://v-sekai-fire.github.io/hidama-fdb/` (published by `.github/workflows/cube-sandbox-pages.yml` from `spike/5020-cube-sandbox/`) connects through discovery (`cube-sandbox.fly.dev/cert-hash`) to netphysd on the Fly app `cube-sandbox` and plays one MuJoCo world stepped by a single leader machine. The fork `V-Sekai-fire/datasource-foundationdb` `main` carries the island layer as host C++ in netphysd: N islands per node, the island-lease with the epoch fence, predictive merge/split, the hot ghost, Morton placement with direct-or-forward routing, and the `PositionalKey` keyspace. `V-Sekai-fire/hidama-fdb` `main` carries the Lean 4 spec tree `domain/spec/Hidama/` — Lean 4.34.1, Mathlib-free, offline vendored `plausible` + `plausible-witness-dag` — with 49 `sorry`-free theorems (IslandLease 18, Value 9, PositionalKey 8, Tuple 5, Key 3, Mem 3, Storage 3) and `#guard` checks elsewhere.

The gist `fire/4534c872…` is the last known map: authority as REBAC on FDB, and "a database is a logic engine" with a RISC-V-style relational kernel. The territory also holds the island layer, the resident MuJoCo guest, the Fly cluster and a parallel local-Kubernetes track, which the map omits. The Lean model is the reconciled description of the territory.

**Outcome:** system behavior reduces to the logic language plus seed data, and the host reduces to the maximal RISC-V machine as a full platform (the RISC-V discipline); a Lean 4 model simulates the whole system with plausible-dag as BUGGIFY over the FDB placeholder; every fork-only behavior has a Lean counterpart that the C++ conforms to; every unknown has a spike; and the page plays distributed islands with live failover on a minimal, stoppable, crash-fault-tolerant Fly cluster.

**Owner decisions:** the logic language is the primitive of system behavior; the maximal RISC-V machine as a full platform is the host contract it runs on; FreeBSD and FOSS RTOSes boot on it as correctness oracles (proof of function), never as the runtime, and the workload runs bare-metal. F/D are hard float and V hard vectors. Fly shape = 3 nodes, `double`, stoppable. Done = distributed islands + failover live on the page. Host island logic = model-first; each feature moves into rules and guests as its own gated spike in staging, and the live cluster sees one cutover. Lean is the spec; C++ conforms by differential check.

## Churn: the host freezes, seed data evolves
Upgrading a cluster is the most expensive operation the system has: a host binary change is a coordinated bounce of every node, and a protocol-incompatible FDB change is worse. Because the system reduces to primitives and seed data, change lives in seed data and the primitives hold still:
- **The host is a standard platform; nothing feature-specific; one custom device.** The frozen host implements a ratified RISC-V profile on a standard virtual platform with standard devices — the most stable contract available — and exactly one non-standard device, the fact store. The guest runtime, the evaluator, physics, transport, rules and facts are all seed data; the operating systems are oracles.
- **Completeness before the freeze.** The device set is complete before any deploy: every rule set, guest and operations concern in this plan runs against it with no new device. The machine executes the whole profile.
- **FDB is pinned** to the fork's 8.0 line for the cluster's life; only patch-compatible rolling restarts happen.
- **One cutover.** The live 6-node cluster stays as it is until a single Fly event replaces it with the 3-node `double` cluster running the frozen host and the seed data. No intermediate host upgrade, re-form or migration touches a live cluster.
- **After the cutover, change is a commit.** The guest runtime, rules, guest ELFs, tunables and transport change by a guarded commit that flips the active version atomically; rollback commits the previous version. The model checks the version flip as a platform event: safety holds across it and across rollback.
- **The ratification gate counts the upgrade.** A candidate device or accelerator enters only with an irreducibility argument, a witness-DAG node, a measured need, and the cost of a cluster upgrade weighed against it. Devices version through virtio feature negotiation.

## Licensing: permissive only
Hidama is Apache-2.0 or MIT-style (hidama-fdb carries MIT; the fork carries Apache-2.0), so the plan builds on and cites only permissively licensed resources, and a new dependency passes the ratification gate only with a permissive license.

| Role | Resource | License |
|---|---|---|
| ISA semantics, the specification of record | sail-riscv | BSD-2-Clause |
| Instruction encodings | riscv-opcodes | BSD-3-Clause |
| Conformance corpus | riscv-arch-test | Apache-2.0 |
| Co-simulation and vector reference | Spike (riscv-isa-sim) | BSD-3-Clause |
| Float oracle | Berkeley SoftFloat 3 | BSD-3-Clause |
| Platform description | Devicetree Specification | Apache-2.0 |
| Firmware oracle fixture | OpenSBI | BSD-2-Clause |
| OS oracle | FreeBSD | BSD-2-Clause |
| RTOS oracles | Zephyr, NuttX, RT-Thread; FreeRTOS kernel | Apache-2.0; MIT |
| Standard-device behavior | FreeBSD and Zephyr drivers (virtio, ns16550) | BSD-2-Clause; Apache-2.0 |
| Physics | MuJoCo | Apache-2.0 |
| Store and operations | FoundationDB, fdb-kubernetes-operator | Apache-2.0 |
| Transport | picoquic, picotls; Mbed TLS under its Apache-2.0 option | MIT; Apache-2.0 |
| Rule-compilation backend | asmjit | Zlib |
| Model | Lean 4, plausible; plausible-witness-dag | Apache-2.0; MIT |
| Client prediction runtime | libriscv, godot-sandbox | BSD-3-Clause |

Roles that a non-permissive resource would fill take a permissive equivalent: the RISC-V prose specifications (CC-BY-4.0) stay uncited and sail-riscv is the specification of record; the OASIS virtio text stays uncited and the permissive drivers define standard-device behavior; QEMU (GPL-2.0) stays out, and Spike is the co-simulation reference. Build tooling (Nix, the compilers, GitHub Actions) builds the product without becoming part of it.

## Working method: TDD on GitHub
- **Every unit of work is a pull request on GitHub** — `V-Sekai-fire/hidama-fdb` for the model, spikes, docs and client; `V-Sekai-fire/datasource-foundationdb` for the machine, the guest runtime and the frozen host; `hidama-fdb-fly-spike` for the deploy. Its first commit adds the failing gate — a witness-DAG node's gold, invariant or fuzz check, or a differential case — and GitHub Actions shows it red; the following commits turn it green, while the planted-false control stays red as a passing negative test. A PR merges through the merge queue only when every check is green.
- **GitHub Actions is the evidence.** A gate counts when it runs in CI on its PR, not when it passes on a desk; PR descriptions link CI runs, not local logs. A local build may speed an inner loop; CI decides red and green.
- **CI runs every gate.** hidama-fdb: `lake build`, a `lake test` driver over every witness executable, the plausible-dag property runs at fixed seeds, the scenario export, the adapter package build, riscv-arch-test and sail-riscv conformance for the model, and `nix flake check` with real checks. datasource-foundationdb: the machine and frozen-host builds with the seal check, clang-tidy-19 and clang-format-19, the differential harnesses (lease, merge, route, guest runtime, evaluator, compiled rule sets, translation), riscv-arch-test against the C++ machine, the hard-float and hard-vector oracles, and the OS and RTOS oracle boots in lockstep co-simulation against Spike. hidama-fdb-fly-spike: ephemeral staging clusters on Fly launched from Actions with the `FLY_API_TOKEN` secret and torn down in an always-run step; the cutover workflow waits for a manual approval.
- **CI stays fast enough for TDD.** A Nix binary cache serves the fork's closure, so a PR rebuilds only what it touches; a job that exceeds hosted-runner limits runs on a self-hosted runner registered to the repository.
- **Spikes follow the same rule.** A spike is a branch and PR whose first commit is its red gate; its result is the CI run that turns it green.

## Autonomy within V-Sekai-fire
The plan executes autonomously inside the `V-Sekai-fire` GitHub organization, with no per-step approval:
- **Scope** — writes land only in `V-Sekai-fire` repositories: `hidama-fdb`, `datasource-foundationdb`, `hidama-fdb-fly-spike`, and the `fdb-kubernetes-operator` fork. Everything outside the organization is read-only: personal-account repositories (the gist, `fire/plausible-witness-dag`), upstream projects, and other sessions' branches (draft PR #55).
- **Identity** — commits authored as `K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>`, sentence-case subjects, no AI attribution, plain git; pushes and API calls through the OpenBao-minted GitHub App token for the organization, never printed.
- **Loop** — issue → branch → red commit → green commits → PR → auto-merge through the merge queue on green → issue closed. A red CI run is fixed in place by the agent that owns the PR.
- **Tracking** — every execution step and spike is an issue in `V-Sekai-fire/hidama-fdb` under one milestone; PRs link their issues; the milestone is the progress report.
- **The one approval** — the Fly cutover destroys the live cluster, so its workflow runs in a GitHub environment that waits for the owner's approval. Everything else proceeds without asking.
- **Spend** — ephemeral staging clusters launch from Actions, bill per second, and tear down in an always-run step.

## The host contract: the maximal RISC-V machine as a full platform
- **Profile** — the RVA23 extension set (RVA23U64 + RVA23S64), each extension's semantics taken from sail-riscv, the executable formal model of the ISA, its encodings from riscv-opcodes, and its conformance from riscv-arch-test. The spec tree's frontier today covers I, M, A, Zicsr, Zifencei, C, F/D (incl. Zfh, Zfbfmin) and V — 595 mnemonics at riscv-opcodes `c950683`, with N harts sharing one memory under LR/SC (`FlowRVSmp.lean`) and the RVWMO memory model with FENCE as a real barrier (`FlowRVRvwmo.lean`). The gap between that frontier and RVA23 — the privileged architecture (M/S/U modes, traps and delegation, the CSR set, Sv39/Sv48/Sv57 paging and `SFENCE.VMA`), the hypervisor extension, and the remaining mandatory extensions — is model work.
- **Platform** — a fixed platform described by a device tree (the Devicetree Specification): the RISC-V `virt` board layout — memory map, timer and software interrupts, interrupt controller, ns16550 UART, virtio-mmio slots — as the permissively licensed firmware and OS trees already encode it (OpenSBI's generic platform, Zephyr's and NuttX's `virt`-board definitions, FreeBSD's riscv support), so their stock images boot unmodified as correctness oracles. OpenSBI, the bootloaders and the OS images are pinned, content-addressed oracle fixtures, not production seed data.
- **Devices are the host's only software interface.** M-mode firmware is guest code, so SBI calls never reach the host. The host serves virtio-net (datagrams), virtio-rng (entropy), the virtual timer (time), a console, and one custom device; standard-device behavior follows the permissively licensed drivers that use it (FreeBSD's `sys/dev/virtio` and `uart`, Zephyr's drivers):
  - **The fact store** — requests are tracked fact reads (`get`, `getRange`, joining the read-set) and read-set-validated commits. Its semantics are `Hidama.Storage`'s: a key-sorted store; a transaction is a base snapshot + write overlay + read-set; `Txn.commit` validates the read-set against the live store and applies the overlay, or conflicts (`not_committed`, 1020); an ambiguous outcome reports `commitUnknown` (1021) and never counts as success. The C-ABI `FdbStorage` adapter (`adapters/lean/Adapter/Fdb/FdbStorage.lean` over `adapters/c/fdb_shim.{c,h}`) puts live FDB behind the same semantics.
- **Availability** — non-Byzantine consensus sits under the fact-store commit as its availability condition: a commit succeeds iff a quorum of coordinators is up (2 of 3 for `double`); safety holds unconditionally.
- **Determinism** — time is virtual: no host clock reaches the guest through `rdtime`, `mtime`, the timer device or WFI. Interrupts arrive at instruction boundaries the scheduler chooses; virtio completions land at points the scheduler chooses; hart interleavings are scheduler choices; floating point runs in the pinned environment. A run is a pure function of (seed data, schedule), as in a deterministic hypervisor.

## Hard float and hard vectors
F/D execute on the host FPU and V on the host SIMD (AVX2/AVX-512 on x86-64, NEON/SVE on arm64); determinism comes from pinning the IEEE environment, not from emulation. RISC-V's F/D arithmetic (add, sub, mul, div, sqrt, fused multiply-add) is correctly rounded, so conforming x86-64 and arm64 hardware agree bit for bit inside the pinned environment:
- **Pinned environment** — SSE2/AVX scalar or arm64 FP, never x87; FTZ/DAZ off, subnormals honored; the host rounding mode follows the instruction's `rm` field or `frm`; fused multiply-add only where the ISA fuses (`fmadd`, `fmsub`, `fnmadd`, `fnmsub` → hardware FMA, one rounding); the C++ build compiles with `-ffp-contract=off`.
- **ISA fixups in software** — results that are NaN become the RISC-V canonical NaN; binary32 values NaN-box in 64-bit `f` registers; `fmin`/`fmax` follow RISC-V's NaN and signed-zero rules; `fcvt` to integer saturates per RISC-V; RMM (round to nearest, ties to max magnitude) has no x86-64 rounding mode and takes a software path; accrued `fflags` map from the host flags with RISC-V's after-rounding tininess rule.
- **Vectors** — lanes map onto host SIMD under the same float environment; `vl`/`vtype` set deterministically; tail- and mask-agnostic elements resolve to undisturbed; unordered reductions (`vfredusum`, `vfwredusum`) run in the ordered sequence; fault-only-first loads trap at a fixed element.
- **Oracle** — Berkeley SoftFloat and the vector unit of Spike (riscv-isa-sim) check the hard results; they are references, never the execution path.

## Operating systems as correctness oracles
FreeBSD and FOSS RTOSes are too large to run the workload; they prove the machine instead. Each stock image — FreeBSD, Zephyr, NuttX, RT-Thread and FreeRTOS — boots on the platform, co-simulates in lockstep against Spike (commit logs compared instruction by instruction, device reads injected from the machine), reaches the image's own expected console output, and replays bit-identically across double-runs to the same console digest — including under plausible-dag schedules of interrupts, virtio completions and time. An OS boot exercises the privileged architecture, paging, traps, interrupts, the devices and SMP at a breadth no hand-written corpus reaches, so it is the proof of function beside riscv-arch-test and sail-riscv.

## The guest runtime
A small seed-data runtime provides today's guest ABI — the NETPHYS_TICK hypercall (`a7=1000`), the guarded commit (FlowRV op 32), query/next (ops 40/41) and commit-guarded (op 42) — over the platform's devices, so the existing MuJoCo and evaluator ELFs run without a rebuild. It runs bare-metal on the machine with no operating system, and it is differentially checked against today's host-side handling of the same calls in FlowRV.

## The logic layer: the primitive of system behavior
- **Specification** — `RelEngine.lean`: four irreducible primitives — unification, one resolution step (`evalGoal`), fact lookup (`factMatch`), the bounded least-fixpoint driver (fuel-bounded top-down; semi-naive `saturate` bottom-up) — and builtins, with negation derived (an emptiness test over resolution). Every behavior of the system is rules and facts that this language evaluates.
- **Reference implementation** — the evaluator as an RV64 guest on the machine; the evaluator ELF is seed data.
- **Fast paths** — compiled rule sets (see *Speed*), which are seed data, and the host C++ RelEngine (`fdbserver/workloads/RelEngine.{h,cpp}`), which serves as a staging reference and enters the frozen host only through the ratification gate, as a device, if the guest evaluator with compiled rule sets misses the 64 Hz budget (15.625 ms/tick). Each is semantically subordinate to the reference and differentially checked against it.
- **Builtins** — `ext_of`, `agg`/fold, the Morton encode, tick order (`succ`/`lt`) are code inside the evaluator ELF. Each passes the ratification gate; adding a builtin changes seed data, not the host.
- **Guarded commit** — the language's write form: a guard query over tracked reads, then a fact-store commit applies the fact delta (assert/retract). FlowRV op 32 `guardedCommit` (claim if holder is 0 or the writer; keep/release if holder is the writer) is one instance, confirmed against this form before the model treats it so.
- **Time** — facts carry a tick. A state change is a next-tick rule, whose head is one tick ahead; a message is an async fact, whose arrival tick the scheduler chooses. Both are rule conventions checked against `evalGoal`, not a new layer.
- **Where consensus goes (monotonicity)** — monotone rules need no commit of their own; non-monotone rules (negation, aggregation, or retraction over current state) go through the guarded commit. Monotone rules that read coordinated facts (routing and the merge trigger read lease facts) need no commit; a stale read is caught by the lease guard at the commit and by the routing forward.
- **One commit, not five** — the spec tree carries five commit styles: `Txn.commit` (CommitTxn, Authority grab/take/release, Zone hand-over), direct `Store` edits with no read-set (`EntityOps.commitTick`, `EntityEtnf.assert`, Transfer exit/entry, `Asset.putBlob`), FlowRV op 21 (unconditional) and op 32 `guardedCommit`, the IslandLease compare-and-set, and `Mem.runCommit`. The language has one write form; every style becomes a guard query + fact delta, and its existing `#guard`s and theorems stay green.
- **Accelerators for rule sets** — the merged netphysd island code (`NetphysLease.h`, `NetphysMerge.h`, the ghost loop, routing) and the epoll scheduler serve the live cluster until the cutover and serve as differential references in staging; the frozen host carries none of them.

## Speed: rule compilation and machine translation
Compilation is never a primitive; it is how the layers meet the 64 Hz budget, at two levels, each a pure function checked against its reference:
- **Rule compilation (the Futamura first projection)** — the evaluator specialized against a fixed rule set, so the rules become instructions: the rule-table scan, rule deserialization and generic dispatch disappear, unification becomes concrete compares, sub-goals become direct calls. Spike 5023 emits C++ for `clang -O2 -flto` (~2.4×); spike 5024 emits x86-64 through asmjit; both are differentially checked against the interpreted evaluator and `RelEngine.lean`'s goldens. Retargeted to emit RV64, a compiled rule set is a guest ELF — seed data.
- **Machine translation** — a deterministic RV64 → native translator beneath the interpreter that covers the whole profile and its harts and speeds up every guest at once, checked bit-identical against the interpreter.

The pipeline is rules (data) → rule compilation, RV64 backend → RV64 ELF (data) → machine translation → native. Determinism composes because each stage passes the same gate (the question spike 5024 poses): codegen output is a pure function of its input; fuel and `R_BUDGET` cutoffs land on the same instruction as the interpreter; translated code emits hard float and hard vectors inside the pinned environment with the ISA fixups; FENCE.I invalidates translated code; tiering changes only timing.

**AOT on the authoritative path; JIT on the client and in development.** A rule commit is the compile trigger: seeding runs rule compilation ahead of time, the differential gate checks the compiled RV64 ELF against the interpreted evaluator, and the ELF commits as seed data. Each node translates each ELF ahead of time at load and caches the native code by (ELF hash, translator version, architecture); no code is generated at runtime on the authority. Between a rule commit and its compiled ELF, the interpreted evaluator serves the new rules, so hot-swap stays immediate. JIT serves where adaptivity helps and bit-identity is not load-bearing: the godot-sandbox client runs the same ELFs through libriscv binary translation for prediction (the authority corrects it), and the 5024 asmjit JIT stays the development and measurement path. The translator ships in the frozen host only if staging measures the interpreter missing budget on the bare-metal workload; otherwise rule compilation to RV64 carries the speed as seed data.

## Physics
The MuJoCo world is an RV64 program (`fdbserver/workloads/guests/mjc_world_guest.c`) that reads the tick's op facts, steps, and writes its output as facts through the fact store: poses, sleep flags, and the island representative it computes by union-find over AABB overlap (`flags >> 8`). Rules consume those facts; physics is a fact producer, not a relation the rules call. The authoritative tick runs bare-metal under the guest runtime; the operating systems boot only as correctness oracles.

## Seed data: ELFs, rules and facts
Content-addressed and SHA-gated through `fdbserver/netphys/tools/seed.cpp`. **ELFs:** the guest runtime, the evaluator, the physics world, transport. **Rules:** REBAC (`holds`, `controls`), lease (guard `owner==me ∧ epoch==e ∧ tick<expiry`), islanding (transitive closure of overlap), merge trigger (closure over swept-overlap facts), split, ghost (heartbeat, miss threshold, claim), routing (owner endpoint from lease facts), placement (Morton key over island centroids), the web server and content types (Plan E). **Facts:** the world state, the site content, the node endpoints, and the tunables — tick period, lease TTL, renew cadence, ghost miss threshold, the 12-tick merge horizon, split ticks, zones, cube count — in place of the `NETPHYSD_*` environment knobs. Seeding is a guarded commit and preserves existing zone data under repeat and concurrent seeding.

## Reductions (feature → rules)
| Feature | Rules, builtins and facts | Monotone | Coordination |
|---|---|---|---|
| REBAC check (who may act) | recursive join over `holds`/`controls` | yes | none |
| Grab / take | "not held by another" → assert `holds` | no (negation) | guarded commit |
| Release | retract `holds` | no (retraction) | guarded commit |
| STATE push | `holds(gid, me)` → replace held target | no (retraction) | guarded commit |
| RESET | retract all `holds`, reset world | no | guarded commit |
| Seed | assert unless present | no (negation) | guarded commit |
| Contact islands | transitive closure of overlap facts (lfp) | yes | none |
| Merge trigger | closure over swept-overlap facts, 12-tick horizon | yes (reads lease facts) | none |
| Merge combine | epoch-bumping transfer folded into the first merged commit | no | guarded commit |
| Split | change in component count → release + claim | no (aggregation) | guarded commit |
| Lease claim | "no live lease" over tick order | no (negation) | guarded commit |
| Lease renew | `owner==me ∧ epoch==e` → replace expiry | no (retraction) | guarded commit |
| Epoch fence | the guard of every owner commit | — | the guard itself |
| Per-tick world update | physics program writes next-tick pose facts | no (replaces state) | guarded commit |
| WORLD_HOLD re-emit | held targets → per-tick physics input facts | yes | none |
| Hot ghost shadow | physics program over committed op facts, no writes | yes | none |
| Ghost takeover | missed heartbeat (negation over a tick window) → claim + `adopt_checkpoint` | no | guarded commit |
| Failover resume | physics program re-run over durable `(tick, bodies)` | yes | none |
| Routing / discovery | owner endpoint from lease facts | yes (reads lease facts) | none |
| Placement | Morton builtin → node | yes | none |
| Web serve / content type | `ext_of` + content rules (Plan E) | yes | none |
| WebTransport / QUIC / TLS | sans-io guest over virtio-net, the timer and virtio-rng | — | none |
| Browser client | datagram facts in/out + pure functions | — | none |

## The Lean whole-system model (`domain/spec/Hidama/`)
**Host contract**
- `FlowRV`, `FlowRVSmp`, `FlowRVRvwmo` — the machine. The model executes I, M, A, Zicsr and Zifencei; C, F/D (incl. Zfh, Zfbfmin) and V are classified but structure-only (`unsup`), while the C++ FlowRV executes RV64GC for the MuJoCo guest. The model grows, witness-first (the planted-false control red, the semantics green), grounded in sail-riscv, Mathlib-free: C as decompression to the base; F/D as hard float through Lean's native `Float`/`Float32` (the host FPU) wrapped with the pinned environment and the ISA fixups; V as hard vectors, lane-wise over the same float environment, with pinned reductions and policies; then the privileged architecture, the hypervisor extension and the remaining RVA23 extensions. Float results are checked by evaluation and differential against the oracle, since the kernel does not reduce `Float`.
- `Platform` — the platform's devices as state machines: the timer and software interrupts, the interrupt controller, the UART, virtio-mmio queues for net, rng and console, and the fact-store device.
- `Storage` — the fact store's semantics. The thin slice runs on it as it stands: the lease fence guards a monotonic epoch, and value comparison is sound for a key that only increases. The widening step strengthens it additively: a commit version per key, so the read-set check compares versions (closing the value-ABA gap, which matters for `holds`/`owner` because they toggle through grab → release → grab); tracked range reads (range and phantom conflicts); a true commutative `atomicAdd` that never conflicts; `commitUnknown` as a reachable, non-success outcome; and a **serializability theorem** over a commit history. Every dependent `#guard` (CommitTxn, Authority, Zone, Transfer) re-runs after the change; a guard whose result flips encoded non-FDB semantics and is a reported finding, not a patch-to-pass.
- `StoragePort` — one typeclass both the pure placeholder and `FdbStorage` implement, so a model scenario runs against either; the adapter shares the model's `CommitResult` and key representation.
- `Cluster` — imports `Storage` and adds crash-fault availability (3 coordinators, quorum 2, crash/recover) without changing commit semantics.
- `Boundary` — device events as facts whose arrival points the scheduler chooses: datagrams, entropy, timer ticks, interrupts and virtio completions.

The model cannot boot FreeBSD in practical time. It is gated on targeted conformance corpora — riscv-arch-test as the corpus and sail-riscv as the oracle for privileged semantics; OS boots are gated on the C++ machine.

**Logic layer**
- `RelEngine` — the specification, evaluated directly by the model. Lease facts are 4-tuples `(island, owner, epoch, expiry)`, so the model uses the multi-valued fact lookup (`getRange`) of the maximal engine (spike 5021), the form the kernel widens to without a new primitive.
- `GuardedCommit` — guard query over tracked reads → fact delta → fact-store commit.
- Rule sets import only the host contract and the logic layer; the import graph enforces the layering. Executables import specific modules, not `import Hidama` (whose root carries `main`/`check` from `RelEngineWitnesses`).

**Rule sets** — Authority, Lease, Island, Merge, Ghost, Route, Key, Transport, Client. Each is a rule set held as Lean data plus its theorems, proving *behavior = the language evaluating these rules over these facts*. IslandLease's `Record`/`Op` fold and its 18 theorems (`at_most_one_writer`, `stale_epoch_rejected`, `merge_bit_identical`, `failover_resume`, …) are the gold oracle: the rule-evaluated lease matches the fold on the same schedules. The lease rules cover release, expiry, many islands, the heartbeat, the checkpoint commit that jumps the tick (`adopt_checkpoint`), and merge order for disjoint body ids.

**Simulator** — world = (fact store, per-node machine and device state, pending device events, virtual clocks); events = device-event arrivals + platform faults; each tick, each node runs the physics program, evaluates its rules, and writes through the guarded commit. Two modes over one scheduler, reusing the existing patterns: **exhaustive** reachability over all interleavings for small worlds (FlowRVRvwmo `enabled`/`reachObs`, de-duplicated by digest) and **seeded search** for larger worlds (FlowRVSmp `Harness {init, schedule, broken}`, `runSchedule`, `schedFromSeed`). A run is a pure function of (seed data, schedule).

**BUGGIFY = plausible-dag, with Plausible deciding** — `Arbitrary` and `Shrinkable` instances generate fault schedules: device events (datagram drop, duplicate, reorder and delay; clock skew), platform faults (crash, recover, partition, address-changing replace, injected conflict, injected `commitUnknown`), and machine choices (hart interleavings as in `FlowRVSmp` `seededScheds`, RVWMO-permitted reorderings as in `FlowRVRvwmo` `reachObs`, interrupt delivery points, virtio completion points). `certify` runs with a fixed `randomSeed`, `resolve` honors the Plausible result, and a failure shrinks to a minimal counterexample schedule. Nodes carry real dependency edges (a node runs once its dependencies are green). Every node has its four checks — gold oracle, invariant, planted-false control, seeded fuzz — with no defaulted `fuzz := true`. `vendor/plausible-witness-dag` stays an unmodified subtree of `fire/plausible-witness-dag`, read-only from inside the organization: the change that makes `resolve` honor Plausible lives in a Hidama-side driver inside `hidama-fdb` that only the system nodes use. The existing FlowRV and RelEngine witness results are baselined before that change and re-checked after it; none changes silently.

**Properties** — safety: serializability, `at_most_one_writer`, no-double-hold, no node serves an island it does not lease, no `commitUnknown` counted as success. Determinism: bit-identical replay per schedule. Liveness: with ≤1 crashed coordinator of 3, commits make progress. Convergence: connected clients see the same STATE feed, and no stale datagram overwrites newer state. Merge and failover: `merge_bit_identical`, `failover_resume`.

**Conformance and CI** — Lean exports its scenarios; C++ differential harnesses replay them (generalizing `tools/lease_differential`, `tools/merge_differential`, `tools/route_differential`) against each accelerator; the guest evaluator and the fast paths replay the `RelEngine` corpora; the guest runtime replays today's host-side ECALL handling; the live-FDB gate runs the same scenarios through `StoragePort` on `FdbStorage`. GitHub Actions runs all of it on every PR (see *Working method*). Spike 5027's live gate (`spike/5027-warm-standby/lean/WarmStandby.lean`) counts `commitUnknown` as success in `transactV`; that path becomes a non-success, the gate re-runs, and its split-brain evidence stands only after the re-run.

## Reconciliation: fork-only behavior → Lean
The model build performs the reconciliation: each rule set is written against its C++ accelerator on fork `main` (`fdbserver/netphys/`), and the C++ conforms through the differential harness. The table is the starting inventory; each row is checked against fork `main` (file and symbol) before its rule set is written, and rows without a confirmed C++ home gain one or drop.

| Behavior on fork `main` | C++ home | Lean home |
|---|---|---|
| REBAC authority: GRAB/TAKE/STATE/RELEASE, outcomes COMMITTED/DENIED/CONFLICT/ERR, RESET opcode 4 | `NetphysCore.h` `rebacApply`, `netphysd_main.cpp` | `Authority`, `Transfer` (RESET + outcome codes) |
| EntityPacket wire, request/reply codecs, island zone in `subIndex`, REDIRECT opcode 5 | `NetphysWire.h/.cpp` | `EntityPacket` (`subIndex` stamp, REDIRECT, angular-velocity field) |
| CubePose contract: `flags` bit0 asleep, `flags >> 8` island representative | `NetphysCore.h`, `mjc_world_guest.c` | physics fact-output contract |
| Resident guest, NETPHYS_TICK, per-tick WORLD_HOLD re-emit, velocity-limited hand tracker | `FlowRV.h`, `NetphysCore.h`, `netphysd_main.cpp` | physics program + a `Hold` rule set |
| Host-side guest calls: NETPHYS_TICK (`a7=1000`), ops 21, 32, 40, 41, 42 | `FlowRV.h`, `NetphysCore.h` | the guest runtime over `Platform` |
| Guest islanding: deterministic union-find over AABB overlap | `mjc_world_guest.c` `sleepIslandPass` | `Island` (lfp over overlap facts) |
| N islands per node, per-island tick and timeout, union STATE feed | `netphysd_main.cpp` `map<zone,Island>` | simulator node runtime |
| Island-lease: `LEASE_TAG` 12, `LEASE_STATE_TAG` 13, claim/renew/transfer/release/commitTick, renew cadence, timeout → retryable conflict | `NetphysLease.h` | `Lease` |
| Merge/split: 12-tick swept-AABB `predictMerge`, `contactComponents`, lower node id absorbs, split after `NETPHYSD_SPLIT_TICKS` | `NetphysMerge.h` | `Merge` |
| Hot ghost: shadow step, heartbeat, miss threshold, `adopt_checkpoint`, owner ≠ ghost | netphysd ghost loop | `Ghost` |
| Routing: owner lookup, direct-or-forward, Morton `placedHere` | `NetphysRoute.h`, `netphysd_main.cpp` | `Route` |
| `PositionalKey` keyspace: Z-order encode, positional transform rows | `NetphysKeys.h` | `PositionalKey`, `Key` |
| Transport: `fz_quic`, cert hot-reload, discovery TCP | `contrib/fz`, `netphysd_main.cpp` | `Transport` (a sans-io guest over `Platform`) |
| FlowRV executes RV64GC (C, F/D) for the MuJoCo guest | `fdbserver/netphys/FlowRV.h` | the machine's C and F/D execution semantics |
| Tunables `NETPHYSD_*` | environment | seed facts |
| Node identity derived from SHA-256 | `NetphysNodeId.h` (draft PR #55) | `Route` node identity |
| Advertised node endpoints with certificate pins | `netphysd_main.cpp`, `NetphysRoute.h` (draft PR #55) | `Route` directory facts |
| Seeded zone data preserved across repeat and concurrent seeding | `tools/seed.cpp` (draft PR #55) | seed as a guarded commit |

**Client hazards the model surfaces** (`spike/5020-cube-sandbox/index.html`, `net/*.mjs`): `CubeTrack.ingest` accepts a reordered old datagram over newer state; a reply carries `outcome + gid` with no request id, so a late DENIED reverts a newer grab; RELEASE goes out once with no ack, so a lost RELEASE leaves `holds` set; `sampleMs` is keyed by gid alone and collides across islands; `net/loopback.mjs` uses the pre-#76 signatures. Each is a planted-false case the BUGGIFY schedules find, and each fix lands with its counterexample as a regression node.

## Map and territory: docs
The docs describe the territory after the model does: `hidama-design.md` gains islands, the epoch fence, the ghost, netphysd, the full platform and the Fly cluster; `the-design.md`, `adapters/lean/README.md` and `ports/README.md` name only modules that exist and claim only what `Storage` models; `edge-transport.md` describes lease-lookup + REDIRECT routing and links `docs/rfd/5005`/`5006`; `scaling-consistency.md` and `stored-procs-under-flow-engine.md` name FlowRV as the authoritative interpreter; `existential-unknowns.md` and `hexagonal-architecture.md` carry the current spike table; `SERIALS.md` and `LOGBOOK.md` carry rows for 5015–5030; the IslandLease header and the 5025/5027 READMEs name the guest's union-find over AABB overlap (`flags >> 8`) as the island source; spike 5027's lakefile points at `adapters/`; `WitnessDag.lean` describes its checks as evaluation and names only executables that exist; `docs/sim/run_sim.sh` resolves its paths from the repo.

## Spikes for the unknowns
Each spike is throwaway, serial-numbered under `hidama-fdb/spike/`, opened as a GitHub PR whose first commit is its failing gate, gated in CI by the four checks, and lands its proven result in the model.

**Platform and machine**
1. **RVA23 gap and conformance corpus** — the RVA23 extension set against the frontier, with semantics from sail-riscv; riscv-arch-test as the corpus for the C++ machine and the model; sail-riscv as the oracle for privileged semantics.
2. **Hard float, pinned** — F/D (incl. Zfh, Zfbfmin) on the host FPU inside the pinned environment with the ISA fixups, in the C++ machine and in the model through Lean's native `Float`/`Float32`; differential against Berkeley SoftFloat on edge-case and seeded corpora, and across x86-64 and arm64 hosts; measure the MuJoCo tick.
3. **Hard vectors, pinned** — V across its 375 mnemonics on host SIMD with deterministic `vl`/`vtype`, undisturbed tail/mask elements and ordered reductions; C as decompression to the base groups; differential against Spike's vector unit and across x86-64 and arm64 hosts.
4. **FreeBSD as a correctness oracle** — stock FreeBSD riscv64 with OpenSBI on the platform; lockstep co-simulation against Spike; the expected console output; a double-run bit-identical to the console digest.
5. **RTOSes as correctness oracles** — the `virt`-board images of Zephyr, NuttX, RT-Thread and FreeRTOS to their sample outputs, in lockstep co-simulation against Spike and double-run bit-identical.
6. **Interrupt, time and device determinism** — virtual time with no host clock leak; interrupts and virtio completions at scheduler-chosen points; the oracle OS and RTOS images under plausible-dag schedules over those choices.
7. **Device-set completeness** — every rule set, guest and operations concern in this plan runs against the frozen device set in the model and in staging with no new device; any gap enters through the ratification gate before the freeze.
8. **The fact device and the guest runtime** — the fact-store device with `Storage` semantics; the guest runtime serving today's guest ABI over the devices, differential against today's host-side ECALL handling, with the MuJoCo and evaluator ELFs unchanged.

**Speed**
9. **Evaluator as an RV64 guest** (load-bearing) — the RelEngine evaluator compiled to rv64 and run on the machine; differential against `RelEngine.lean` and the host C++ evaluator on the RelEngine corpora; fuel and wall time against the 64 Hz budget.
10. **AOT rules to RV64 at seed time** — the 5023/5024 specializer retargeted from x86-64 to RV64 and run inside seeding, so a rule commit yields a compiled guest ELF; differential against the interpreted evaluator and `RelEngine.lean`; hot-swap serves interpreted rules until the compiled ELF lands.
11. **AOT machine translation at load** — an RV64 → native translator for every guest across the profile and its harts, run once per ELF at load and cached by (ELF hash, translator version, architecture); bit-identical to the interpreter under BUGGIFY double-runs; the result, on the bare-metal workload, decides whether the translator ships in the frozen host.
12. **Bare-metal tick** — the guest runtime, evaluator and physics bare-metal on the machine, interpreted and with compiled rule sets, measured against the 64 Hz budget; the input to spike 11's decision.
13. **Rules at 64 Hz** — islanding as an lfp rule set against the tick budget, on the guest evaluator and on compiled rule sets; the template for every accelerator → rules migration.

**Logic and features**
14. **Time in the language** — the `@next` and `@async` conventions checked against `evalGoal`; tick order as seed `succ`/`lt` facts over the simulator horizon, and a live tick-order builtin inside the evaluator through the ratification gate.
15. **Tunables as seed facts** — the rules read tick period, TTL, thresholds and horizons from facts; hot-swap by guarded commit.
16. **Guest adopt-bodies** — with the physics ELF as seed data, a physics op that fuses two island worlds into one solver on merge and migrates bodies on failover.
17. **Transport as a guest** — `fz_quic` (sans-io, picoquic + picotls) and TLS as an RV64 guest over virtio-net, the timer and virtio-rng; WebTransport handshake, datagram throughput and certificate rotation as seed-data changes; crypto on hard vectors; measured against the 64 Hz budget.

**Cluster and operations**
18. **Stoppable cluster wake/sleep** — Fly proxy autostart triggers on TCP/HTTP only, not UDP, and autostop judges idleness from proxied traffic. Wake through the TCP discovery fetch; the woken node starts its two peers through the Machines API; proxy autostop stays off; the guest self-stops after N idle minutes with zero WebTransport sessions. Measure cold-start-to-first-frame and quorum-formation time.
19. **Co-location budget** — every one of 3 nodes runs fdbserver and the machine (+ a ghost). Measure FDB recruitment and the 64 Hz tick on shared-cpu-1x/2 GB; size up only on measured need.
20. **Live islands on 3 nodes** — lease, merge, ghost and routing as rules on the cluster; owner ≠ ghost anti-affinity with 3 machines; UDP to the dedicated IPv4 lands on any node and routing forwards it.
21. **Minimal non-Byzantine consensus on Fly** — kill 1 of 3 → commits continue; kill 2 → commits stall without forking; recover → progress resumes with no lost or duplicated commit. The same schedule runs in the Lean simulator.
22. **Operator concerns on Fly** — machine replace changes the 6PN address and requires a coordinator change; exclusion before removal; version upgrade; fresh form vs re-form.
23. **Version flip and rollback** — a guarded commit that flips the active guest runtime, rule set, guest ELF, tunables or transport version atomically, and its rollback, as platform events in the simulator and as a live drill in staging; the page keeps playing through both.

**Conformance**
24. **Lean → C++ scenario export** — one generic harness that replays Lean-generated schedules against the machine and, through `StoragePort`, against live FDB.
25. **HTTP/3 → REBAC inside the FDB simulator** — the sans-io QUIC seam under `fdbserver -r simulation -b on` (gist tweet 7; spike 5018).

## Operations on Fly
The fdb-kubernetes-operator (`V-Sekai-fire/fdb-kubernetes-operator`) encodes the lifecycle a production FDB cluster needs. A parallel local-Kubernetes netphys deployment runs FDB under the operator (draft PR #55, another session's branch, which this plan reads but does not modify); the Fly deploy reuses its SHA-256 node identity and certificate-pinned endpoint advertisement once it lands. Without the operator, the Fly deploy reproduces each concern in `entrypoint-cluster.sh` and the spike harnesses, and the Lean simulator models each as a platform event. The table lists the standard operator concerns; the first Fly step checks each against the operator fork's own controllers and docs.

| Operator concern | Fly mechanism | Platform event in the model |
|---|---|---|
| Coordinator selection across fault domains | sorted 6PN addresses, `locality_zoneid = FLY_MACHINE_ID` | initial coordinator set |
| Coordinator change when a process moves | machine replace yields a new 6PN address → `coordinators auto` | `replace(node, addr)` |
| Exclude before removal | `fdbcli exclude` before `fly machine destroy` | `exclude(node)` |
| Maintenance mode for planned restarts | maintenance zone around partial stops | `maintenance(on/off)` |
| Whole-cluster stop and start (stoppable mode) | all three machines stop; coordinated state persists on volumes; start recovers | `stop_all`, `start_all` |
| Version upgrade | protocol-incompatible versions bounce together; patch versions roll | `upgrade(bounce)` |
| Redundancy and storage-engine changes | `configure double ssd`, `storage_migration_type` | `configure(mode)` |
| Volume lifecycle | one volume per machine; deleted only after exclusion | volume bound to node |
| Fresh form vs re-form | fresh volumes form cleanly; re-forming stale coordinated state stalls recovery | `form(fresh)` |

Target shape: 3× shared-cpu-1x/2 GB, `configure new double ssd`, 3 coordinators, `locality_zoneid = FLY_MACHINE_ID`, one dedicated IPv4 (UDP 443 for WebTransport, TCP 443 → discovery), one 1 GB volume per machine, stopped when idle, FDB pinned to the fork's 8.0 line. Staging runs as ephemeral 3-node clusters with auto-teardown (the spike 5012 harness pattern), billed per second. The world is seed data, so the single cutover is a fresh form + `seed` with the frozen host, replacing the 6-node `triple` cluster.

## Execution order
0. **Baseline in CI** — a PR that runs `lake build` plus the four witness executables (`flowrv-witnesses`, `flowrv-smp-witnesses`, `flowrv-rvwmo-witnesses`, `relengine-witnesses`) in GitHub Actions; its first CI run is the reference result, and the CI jobs it adds stay in place for every later PR.
1. **Thin end-to-end slice** — `RelEngine` evaluated directly as the specification, `Storage` as it stands as the fact store, the `GuardedCommit` write form, `Boundary` as device events, the lease rules as data, and one plausible-dag property (`at_most_one_writer` under crash, partition, drop and `commitUnknown` schedules) where Plausible decides through the Hidama-side driver, the seed is fixed, a failure shrinks, and the planted-false control fails. The gold oracle is IslandLease's `Record`/`Op` fold: the rule-evaluated lease matches it on every schedule. The baseline re-runs unchanged. The slice runs from seed to verdict before anything widens.
2. **Widen the model** — `Storage` versions + the serializability theorem (dependent `#guard` flips reported as findings); the five commit styles as one guarded commit; the `StoragePort` typeclass with `FdbStorage`; the spike 5027 `transactV` fix and gate re-run; the machine's C and F/D execution semantics; `Platform`; the remaining rule sets row by row; the physics fact-output contract; the client and its hazards; the differential harnesses; CI.
3. **Docs** — the map-and-territory list above.
4. **Spikes** 1–25, each landing its result in the model; the freeze-deciding spikes come first — 1 (RVA23 gap), 2–3 (hard float and vectors), 4–6 (OS and RTOS oracles, device determinism), 7–8 (device set, fact device and guest runtime), 9–12 (evaluator, rule compilation, translation, bare-metal tick), 17 (transport as a guest).
5. **Migrations in staging** — each feature (lease, merge, ghost, routing, transport) moves from host C++ into rules and guests as its own gated spike, differential-checked against the merged C++ as the reference, in CI and on ephemeral staging clusters launched from Actions; the live cluster stays untouched.
6. **Freeze the host** — the frozen host binary: the RVA23 machine on the `virt`-mirrored platform, the standard devices plus the fact-store device, and only the accelerators the measurements require; sealed (`readelf` NEEDED = `libfdb_c` + libc); every gate green against it in staging, including the FreeBSD and RTOS oracle boots and the version-flip drill.
7. **One cutover on Fly** — read-only status of `cube-sandbox` first (machines, volumes, IPs, cost). The cutover then destroys the live 6-node `triple` cluster and its volumes — irreversible, so its workflow waits for the owner's approval in its GitHub environment — and fresh-forms the 3-node `double` cluster with the frozen host and the seed data; wake/sleep on.
8. **Page** — the client hazard fixes (their server half is seed data); two browsers on the live page; throws across islands; kill-a-node during play.
9. **Commits only** — every change after the cutover is a seed-data version flip with rollback; a host upgrade happens only for a ratified device or an FDB patch release.
10. **Memory** — the `netphys-linear-scaling-islands` note records the logic language as the primitive of system behavior on the maximal RISC-V machine as a full platform, the island-lease as rules + a guarded commit, the frozen host with change as seed data, the fork's own 8.0 multi-node cluster as the proven substrate, and the 3-node `double` stoppable shape.

## Verification
- Every gate below runs in GitHub Actions on the PR that introduces it — red first, then green — and stays in CI for every later PR; no result counts from a local run.
- `lake build` green, no `sorry`; the model passes its conformance corpora (riscv-arch-test where it applies) across every frontier group and the privileged architecture; hard-float and hard-vector results match Berkeley SoftFloat, Spike's vector unit and the C++ machine bit for bit, on x86-64 and arm64 alike; the serializability theorem holds over `Storage`; every rule set has a witness-DAG node whose planted-false control fails; the FlowRV and RelEngine witness results match the step-0 baseline.
- As correctness oracles, stock FreeBSD riscv64 and the RTOS images boot on the C++ machine's platform, each in lockstep co-simulation against Spike, reaching its expected console output and replaying bit-identically to its console digest.
- The rule-evaluated lease matches IslandLease's `Record`/`Op` fold on every schedule; the guest evaluator and every fast path match `RelEngine.lean` on the RelEngine corpora; compiled rule sets and machine-translated guests match their interpreted references bit for bit under BUGGIFY double-runs; the guest runtime matches today's host-side ECALL handling; each rule set matches its accelerator through the differential harness with zero mismatches; the `StoragePort` gate replays the scenarios against live FDB.
- The exhaustive mode covers every interleaving of the small worlds; the seeded mode runs N schedules per property with a fixed seed and reports no counterexample; a planted bug shrinks to a minimal schedule.
- Fly: kill 1 of 3 → the page keeps playing with no visible freeze; kill 2 → commits stall without forking; recover → progress resumes; two browsers converge; a reordered or lost datagram never reverts a newer grab or leaves a cube held; cold start from stopped reaches first frame within the measured bound.
- The frozen host passes every gate in staging before the cutover; after the cutover, a guest-runtime, a rule-set, a guest-ELF and a transport version flip, and their rollbacks, keep the page playing with no host change.
- The frozen host stays sealed (`readelf` NEEDED = `libfdb_c` + libc); clang-tidy-19 + clang-format-19 green.

## Cost
Stopped: ≈ $3/mo (3 volumes + dedicated IPv4). Running: per-second billing for 3× shared-cpu-1x/2 GB. Crawler wakes stay bounded by the always-on price. Staging clusters bill per second and tear themselves down.
