# Commit-path scaling for single-row commits (design rationale)

Durable rationale distilled from spike [`5012`](../../spike/5012-commit-scaling/README.md). The spike
README is the experiment log; this is the decision record. It **empirically checks the plan in
[`scaling-consistency`](scaling-consistency.md) §"400K on ONE logical database" (from [`RFD`](../RFD.md))** — the spike's results below match the RFD's
own predictions.

## Target and non-goal
400K **single-row** commits/s on **one logical DB** (per-commit, not the 4M batched figure).
**Batching rows per commit is a non-goal**, so `rows/s = commits/s` and the per-commit pipeline
(GRV → commit proxy → resolver → tlog fsync) is the hard ceiling to scale.

## Where the writes originate (what the benchmark must model)
The committer is the **zone-sim stored proc** on 6PN / in-process (Flow RISC-V, spikes 5010/5011),
not the player. VR players are across the **WAN**; their latency is absorbed by client-side
prediction + the relay/transport, and no durable commit rides the WAN. So:
- **Server-side `C`** (commit capacity) is scaled by the commit path — this document.
- **Player-side `r`** (how often a player forces an authoritative commit) is a *separate* budget set
  by prediction + interest management, bounded by no FDB role.
- A load generator is a valid proxy for the committer only on the **low pipe** (6PN, sub-ms), because
  the player is always on the far side of it.

## Sizing model (executable)
- `spec/RecordFdb/Scaling.lean` — capacity model. `required = demand / (ρ·(1−retry)·shardBalance)`;
  role counts `n_cp,n_res,n_tlog,n_ss`. MMO factors (ρ≈0.5 tail SLA, retry, hot-shard) inflate 400K
  demand to ~1.48M provisioned → ~223 processes.
- `spec/scaling.mzn` — cost-optimal fleet (proven: ~14× perf-16x) and a budget-capped prototype planner.

## Measured whack-a-mole (spike 5012, real Fly 6PN, MMO VR-player load, 600 committers)
| commit path | commits/s | p99 |
|---|---|---|
| cp=1 res=1 log=1 | 796 | 9,109 ms |
| cp=2 res=1 log=2 | 1,963 | 2,247 ms |
| cp=4 res=2 log=3 | 2,680 | 273 ms |
| cp=4 res=4 log=4 | 2,712 | 274 ms |
| cp=6 res=4 log=6 | 2,602 | 284 ms |

Scaling the commit path cp=1→4 gave **3.4× throughput and 33× lower p99** — the commit path is the
first, whackable mole, and it scales ~with proxy count: this **validates the model's structure**
(`min(n_cp·µ_cp, …)`). It does **not** pin absolute `µ_cp`: by cp=4 the run is **offer-bound** (2
clients, 600 players each ~273 ms/commit; proxies never CPU-saturated), so ~2,700/s is a client-offer
plateau, not the proxies' ceiling, and cp=6 regresses only because storage is starved on 24 procs. A
real per-proxy `µ_cp` needs more committers (more clients / the in-store committer) to saturate the
proxies — the model's `µ_cp` stays a planning constant until then.

**Reading the signal:** `performance_limited_by` stayed `workload` the whole time — it is **not** a
"not limited" flag; it means ratekeeper isn't throttling. The real bottleneck showed up as **p99**
(9 s at cp=1). Read the mole from the latency/throughput *response* to scaling a role, not from that field.

### Round 2 — the GRV path (and more committers)
Round 1 left `grv_proxies=1`, but every commit first needs a read-version from a GRV proxy (RFD §"400K":
~2 FDB ops/commit = read-version + commit, "a scaled GRV path"). Holding the commit path at
`cp=4 res=2 log=3` and doubling the load to **4 clients / 1,600 VR-player committers**, scaling GRV:

| grv_proxies | commits/s | p99 (max) |
|---|---|---|
| 1 | 2,084 | 6,307 ms |
| 4 | **5,370** | 393 ms |
| 8 | 5,204 | 451 ms |

GRV 1→4 gave **2.6× throughput and 16× lower p99**, and broke clean past round 1's ~2,700 plateau —
so that plateau was **GRV-starved**, exactly as the RFD's "scaled GRV path" predicts. Knee at grv=4
(grv=8 regresses, co-starving other roles on 24 procs). **Two rounds together: 796 → 5,370 commits/s,
p99 9 s → ~400 ms**, from scaling *commit proxies + the GRV path* — the RFD's exact recipe.

The remaining limit is still **more committers** (the plateau moves with client count; a serial writer
is round-trip-bound ~1,000 commits/s per RFD §, so 400K is reached by launching many writer instances,
not a faster one), bounded finally by the sequencer/hot-key wall. Not yet measured: the per-proxy/
per-GRV absolute `µ` (needs CPU saturation) and the sequencer ceiling (needs enough committers to reach it).

## The whack-a-mole sequence and where it ends
Add the limiting role, the mole jumps: **commit_proxy → resolver → log_server → storage** (each
`min()` term in the model). The plateau we hit next is **offer-bound** (2 clients/600 players, each
~273 ms/commit) — "need more committers," not a cluster role. Past all of that lie two
**non-scalable** walls on one logical DB:
1. the **sequencer/master** commit-version rate (single-threaded version advancement), and
2. **hot keys** (a contended zone object = one storage server, unsplittable).

That sequencer + hot-key wall is why 400K is a **per-logical-DB** number. Beyond it the levers are
**software, not hardware**: ETNF/positional keyspace design so no hot key exists, and **sharding zones
across logical DBs** when one sequencer's version rate is the wall.

## Oversubscription (commit proxies per core)
`r*` proxies/core helps only while the core is idle during commit waits: optimal `r* ≈ 1 /
(CPU-busy-fraction per proxy)`. 1→2/core wins when **wait-bound**; 2→3/core is usually diminishing +
tail-latency cost. High `r*` is a symptom of a high-latency path; on the low pipe `r* → 1`.

## Using more CPU
The cluster sits at low CPU because it is **latency-bound, not compute-bound** (`T = C/L`,
`CPU ≈ T·cpu_per_commit`). To use the cores: (1) async offer with enough in-flight commits,
(2) remove per-commit latency via the **in-store stored-proc committer** (no client RTT), (3) one
`fdbserver` per core with split roles. Only then does the commit path become CPU-bound and scale by
adding cores.
