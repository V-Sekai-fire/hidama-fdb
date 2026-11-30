# RFD66606-5012 — commit-path scaling: single-row commits/s vs the limiting role

**Question.** For the 400K single-row-commits/s target (batching is a non-goal), what actually bounds
commit throughput, and does it scale the way the Lean/MiniZinc sizing model (`spec/RecordFdb/Scaling.lean`,
`spec/scaling.mzn`) assumes — linearly with commit-path role counts?

**Apparatus (local, rootful podman, $0).** The fly-spike image (Ubuntu + FDB 7.4.10) run as N
single-process nodes on an IPv6 network, memory engine (ssd stalls on overlayfs), TLS. Load is
`commit_gen.py`: a multi-process (GIL-free) generator where **each transaction is one single-row
write + commit, no reads, no row batching** — pure commit-path stress. `run.sh <N>` stands up the
cluster and ramps one client; `client_scale.sh <K> <P>` holds the cluster fixed and runs K client
containers at once. Each step records commits/s, latency percentiles, node CPU, and
`cluster.qos.performance_limited_by`.

**Procedure + observations.**
- **3 nodes, one client ramp (`evidence/N3.txt`):** commits/s plateaued ~2,600–3,000 (peak 3,071 at
  P=128). `performance_limited_by=workload` throughout; node CPU only rose to ~26 % at P=256 while the
  single client container hit 157 % CPU. So one client is the first limit, but the cluster is not CPU-bound.
- **3 nodes, 4 clients at once (`evidence/clients_K4.txt`):** 384 in-flight commits → aggregate **2,214
  commits/s, no higher than one client**, with nodes at ~10 % CPU and latency blown up (p50 11→65 ms,
  p99 17→320 ms). Flat throughput + idle nodes + inflating latency ⇒ a **serialized commit pipeline**,
  not a CPU, client, or raw-node limit.
- **Why:** on a 3-process cluster FDB recruits **1 commit proxy and 1 resolver** (all commits funnel
  through one stage). `configure commit_proxies=3 resolvers=3 logs=3` could **not** add commit proxies
  (stayed 1; resolver only 1→2) — there are not enough process slots. Commit-path parallelism needs
  **more processes**, which is why node/process count matters: to *host more commit-path roles*, not for
  raw CPU.

**Result.** Commit throughput is bound by the **commit-path pipeline (commit-proxy / resolver / log
count)**, exactly the quantity the sizing model provisions (`n_cp`, `n_res`, `n_tlog`). CPU, client
concurrency, and raw node count are not the binding constraint on a minimal cluster — they only help
once there are enough processes to recruit more commit proxies. This **validates the model's structure**
and identifies the knob to calibrate: commits/s per commit-proxy (`µ_cp`). A single co-located client
caps ~3K commits/s, so calibrating the real `µ_cp` slope needs (a) enough processes to recruit ≥3 commit
proxies and (b) enough distributed client capacity to saturate them — deferred to keep this spike at $0.

**Correction to design-of-record.** Sizing must drive commit-path **role counts** (via `configure
commit_proxies=/resolvers=/logs=`) with enough processes to host them; "add nodes" only helps insofar as
it adds those slots. The MiniZinc fleet (14× perf16 for 400K) is process-count driven, consistent with this.

## Addendum (re-test, N=9 with 3 commit proxies)
Fixing the coordinator quorum (3, not all N) let a 9-node cluster form and recruit 3 commit proxies /
3 resolvers / 3 logs. It did **not** raise throughput: single client ~2,300–2,600 commits/s; 4 clients
**1,700** (worse than 3-node/1-proxy's 2,214), nodes ≤7% CPU, p99 ~500 ms. Spreading the cluster added
intra-cluster hops over the podman bridge and raised commit latency, while CPU stayed idle. **Negative
result: the local single-host harness cannot measure commit-path scaling** — it is pinned by client +
loopback-bridge latency, not the cluster. Calibrating the real µ_cp slope requires distributed clients
on a real low-latency network (Fly at scale); not run, to conserve budget. The model structure stands;
its µ constants remain un-calibrated.
