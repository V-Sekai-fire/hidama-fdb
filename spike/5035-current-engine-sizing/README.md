# RFD66606-5035 — the first sizing of the game server on the current engine

Every number in this spike is labelled **FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine**:
`netphysd` from `V-Sekai-fire/datasource-foundationdb` at `9bae96a` (the lab's pinned build), stepping
the MuJoCo guest (`mjc_world_guest.elf`, sha256 `b0bfc6c9…173b`) on FlowRV, against the lab's FDB 8.0
cluster. Step 10 of [`one-engine.md`](../../docs/design/one-engine.md) measures again on the one engine.

## Question

One space at Cosmic Princess Kaguya scale is 156,716 players with 20 entities each at 15 Hz. How many
bodies and players does one zone hold on the current engine, how many FDB commits does a zone tick
cost, and how many netphysd nodes and how much FDB commit capacity would the space need?

## Answer

**A zone on the current engine holds no player at the 64 Hz tick.** One held entity pulls an idle
zone from 61.3 Hz to 45.5 Hz. One player with 20 held entities pulls it to 10.8 Hz.

**The tick is bound by its serial FDB waits, not by CPU.** netphysd runs a zone in one loop, and the
loop waits for each FDB transaction before it goes on: a snapshot per awake cube per tick, a
transaction per committed STATE push, and the fenced tick commit. In every loaded run on one or two
cores, these waits (with the loop's packet work) are 90–97 % of the tick, and FlowRV is 3–10 %
([the serial FDB fraction](#the-serial-fdb-fraction)). Of the 3.69 ms that each held entity adds per
tick, 0.175 ms is FlowRV and 3.52 ms is FDB: the cube's snapshot (read version, then 3 reads, one after
another) takes 3.46 ms at the lab's probe latencies. By Amdahl's law, with a serial fraction s of
0.90–0.97, making everything else faster or parallel speeds a tick up by at most 1/s = 1.03–1.11 times.
Only taking the FDB waits off the tick's serial path moves it.

| FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine | one core | two cores | Fly shared-cpu-1x (quota) |
|---|---:|---:|---:|
| idle zone (16 resting cubes, no session) | 61.3 Hz, 0.19 core | 60.6 Hz, 0.20 core | 22.0 Hz, 0.06 core |
| one session holding 1 entity | 45.5 Hz | 49.0 Hz | 0.4 Hz |
| one session holding 20 entities | 10.8 Hz | 9.9 Hz | 0.3 Hz (2 of 20 grabs done) |
| players (20 entities) per zone at the 64 Hz tick | 0 | 0 | 0 |
| held entities per zone at the 64 Hz tick | 0 | 0 | 0 |
| held entities per zone at a 15 Hz tick | 10 | 5 (10 in turn with one core) | 0 |
| serial FDB fraction of a loaded tick (Amdahl bound 1/s) | 0.91–0.96 (≤ 1.10×) | 0.90–0.97 (≤ 1.11×) | – |
| loop time added per held entity-tick | 3.7 ms (0.175 ms FlowRV, 3.52 ms FDB) | 4.4 ms | – |
| loop time added per 20-entity player-tick | 96 ms | 105 ms | – |
| FlowRV time per held body-tick | 0.175 ms | 0.175 ms | – |
| FlowRV time per resting body-tick | 0.121 ms | 0.121 ms | – |
| held bodies per zone, FlowRV alone | 64 | 64 | 4 |
| FDB commits per zone-tick | 1.0 idle, 2.0 at one player, 4.0 at three | same | – |

**Two cores do not help, and more cores will not.** The two-core column ran while the desk and the
lab cluster were busier than for the one-core column (load average 6–8 against 4–5, lab commits
140–230/s against 65–125/s). To compare the two sizes on equal terms, eight runs took turns between them
under one hold of the desk lock (load average 4.5–5.6, lab commits 164–212/s). The sizes did not
differ. At 10 entities the tick ran at 17.4–18.1 Hz on one core and at 18.1–18.7 Hz on two. At 20
entities it ran at 11.0–11.5 Hz and at 10.4–11.4 Hz. This is Amdahl's law: the zone's loop is one
thread, and 95–96 % of its tick in these runs is serial FDB waits, so a second core can only give the
libfdb_c network thread room. netphysd used 1.00 core on one core, because it spins on its
level-triggered UDP socket while it waits, and at most 1.17 cores on two. So a node's maximum is its
zone's maximum, and a zone does not scale with cores. The two-core column's lower rates came from its
busier desk; on equal terms a two-core zone holds the same 10 entities at a 15 Hz tick as a one-core
zone.

**The process-per-island speedup depends on load.** The 2.2–2.6 times reported for one process per
island held with islands at rest or under light FDB load. Under this spike's load, more cores in one
island's loop buy at most 1.03–1.11 times. Separate processes do overlap their islands' FDB waits, but
under load that gain is bounded by the FDB cluster's ceiling (here about 5,900 STATE-shaped
transactions/s) and, while each loaded loop spins through its waits on a full core, by the node's
cores. The at-rest figure does not carry over to loaded islands; it needs a measurement under load
before it is cited.

### Node counts for 156,716 players (3,134,320 held entities)

One zone per netphysd node; held entities per zone from the runs above. "At the 64 Hz tick" means the
zone keeps at least 97 % of its idle rate: netphysd does not catch up a late tick, so an idle zone runs
at 61 Hz, not 64.

**Serial-FDB-bound (the current engine).** Measured.

| criterion (FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine) | held entities per zone | netphysd nodes |
|---|---:|---:|
| 64 Hz tick, as designed | 0 | none: a zone with one held entity overruns |
| 15 Hz tick (the STATE rate), one core | 10 | 313,432 |
| 15 Hz tick, two cores in turn with one core | 10 | 313,432 |
| 15 Hz tick, two cores (ramp, busier desk) | 5 | 626,864 |

**Serial fraction removed (the Flow-pipelined target).** FlowRV alone, with FDB off the tick's serial
path.

| criterion (FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine) | held bodies per zone | netphysd nodes |
|---|---:|---:|
| FlowRV alone, one core (64 Hz tick, p95) | 64 | 48,974 |
| FlowRV alone, Fly shared-cpu-1x | 4 | 783,580 |

The second regime is the target of netphysd's port to FDB's Flow runtime (stage 2: pipelined,
non-blocking commits), together with the readback fix (bug I, [datasource-foundationdb #73](https://github.com/V-Sekai-fire/datasource-foundationdb/pull/73): broadcast
each tick from the island's memory, not one FDB snapshot per awake cube), serving only the newest push
of each run ([datasource-foundationdb #70](https://github.com/V-Sekai-fire/datasource-foundationdb/pull/70)) and send-on-divergence ([#163](https://github.com/V-Sekai-fire/hidama-fdb/pull/163): send a held cube's
pose only when the authority's prediction is wrong). Its numbers are FlowRV's alone; step 10 measures
the port.

FDB capacity for the same space, as the current engine uses FDB:

- **STATE**: 47,014,800 transactions with a commit per second (each STATE push is read version + 3
  reads + set + commit). That is 8,028 times the lab cluster's ceiling for that shape (5,856/s), and
  117.5 times the 400K single-row commits/s of one logical database in
  [`commit-scaling.md`](../../docs/design/commit-scaling.md) (spike 5012).
- **Snapshots**: 200,596,480 read transactions per second at 64 Hz (one per awake cube per tick), 20,182
  times the lab's rate for that shape from one client process (9,939/s, not saturated).
- **Tick commits**: one per zone-tick, 3.1M/s for 48,974 zones at 64 Hz.

The lab cluster (3 fdbserver processes on the desk, double redundancy, ssd-2) saturates at about 16,200
blind commits/s and 5,900 STATE-shaped transactions/s; past that, more clients only add latency.

## What the tick waits on

Code at `9bae96a`, `fdbserver/netphys/netphysd_main.cpp`:

1. **One FDB snapshot per awake cube per tick** (lines 2112–2123): a fresh transaction, `snapshotCube`
   (read version + 3 reads), waited for in the loop, then broadcast. On the lab one such transaction
   takes 2.96 ms (p50, one thread), so 20 held cubes cost about 60 ms of the 93 ms tick.
2. **One FDB transaction per accepted STATE push** (line 1929, `rebacApply`): 7.35 ms p50 on the lab.
3. **One fenced tick commit per tick** in lease mode (line 2065, `leaseCommitTick`): read version + 2
   reads + the tick's writes + commit, the shape of a STATE push. An idle zone at 61 Hz raised the lab
   from 59 to 125 commits/s.
4. **The wait spins.** `runToCompletion` (lines 355–376) waits on the loop's epoll set, which holds the
   UDP socket level-triggered (line 967), and the completion eventfd is non-blocking (line 957). While a
   datagram is pending, `epoll_wait` returns at once and the loop spins: with a session connected,
   netphysd uses 0.76–1.00 of one core and 0.80–1.15 of two, and under the Fly quota the spin spends
   the 6.25 % budget, so one session drops the zone to 0.4 Hz.
5. **One datagram slot each way.** `fz_quic` keeps one datagram in and one out
   (`contrib/fz/src/transport/fz_quic.cpp` lines 40–42): netphysd takes at most one STATE per peer per
   loop turn and later ones are overwritten. One 20-entity player sends 300 STATE/s and 11.1/s commit
   (3.7 %); three players send 900/s and 10.6/s commit, three per tick. From four players on, the feed
   also loses packets: the held feed falls under the tick rate (2.0 Hz at a 4.1 Hz tick; 0.1 Hz at 8
   and 12 players), and at 8 and 12 players not all grabs finish in 20 s (130 of 160, 183 of 240).

## Gaps

- **No avatar pose relay.** A player's entities ride the cube path: every pose update is a STATE push,
  so an FDB transaction with a commit. The design relays poses at 30 Hz with interest
  ([`one-engine.md`](../../docs/design/one-engine.md), step 10).
- **No interest management.** The feed is all-to-all: every awake cube goes to every peer every tick,
  O(awake × peers) datagrams per tick, and each datagram pumps every peer. The design bounds each
  player's downstream by distance.
- **256 bodies per zone** at most (`NCUBE_MAX` in `mjc_world_guest.c`).
- **Resting bodies are not free**: 0.121 ms per body-tick asleep (pinned) against 0.175 ms held.
- **Settling is costly**: the worst settling tick costs about 1.6 ms per body; 16 settling bodies
  overrun the tick (p95 18.8 ms in `rest`, 23.8 ms in `pile`).
- **An idle zone costs 0.19 core**, three times the Fly shared-cpu-1x quota, so on that size it ticks at
  22 Hz with no player.

## Results

All tables: FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine. `analyze.py` prints them from
`data/`; `data/summary.json` holds every derived number.

### Bodies: FlowRV alone (`tick_cost`, one core)

Tick ms; `held` is steady from tick 64 (every cube held, all awake), `rest` and `pile` cover all ticks
after the RESET (they settle, then sleep).

| scene | bodies | median | p95 | max | instructions | ns/instr |
|---|---:|---:|---:|---:|---:|---:|
| held | 1 | 0.26 | 0.35 | 0.93 | 13k | 21.5 |
| held | 2 | 0.44 | 0.55 | 1.03 | 20k | 23.4 |
| held | 4 | 0.72 | 1.00 | 1.42 | 31k | 24.8 |
| held | 8 | 1.33 | 1.87 | 2.49 | 54k | 25.5 |
| held | 16 | 2.71 | 3.84 | 6.41 | 106k | 26.6 |
| held | 32 | 4.95 | 6.14 | 8.28 | 200k | 25.4 |
| held | 64 | 10.08 | 12.26 | 13.96 | 411k | 25.1 |
| held | 100 | 17.04 | 18.98 | 20.17 | 673k | 25.4 |
| held | 150 | 26.67 | 29.70 | 35.93 | 1077k | 25.0 |
| held | 200 | 55.09 | 74.78 | 107.67 | 1513k | 37.2 |
| held | 256 | 62.28 | 86.60 | 117.07 | 2052k | 32.1 |
| pile | 16 | 2.31 | 23.76 | 35.95 | 87k | 26.4 |
| pile | 32 | 4.50 | 48.58 | 80.31 | 176k | 25.3 |
| pile | 64 | 9.04 | 89.73 | 145.08 | 366k | 23.2 |
| pile | 100 | 14.78 | 134.38 | 178.84 | 603k | 22.1 |
| pile | 150 | 21.78 | 190.01 | 211.13 | 1032k | 18.9 |
| pile | 200 | 29.99 | 274.53 | 348.60 | 1501k | 18.2 |
| pile | 256 | 51.55 | 433.80 | 626.55 | 2090k | 22.3 |
| rest | 16 | 1.79 | 18.80 | 22.24 | 84k | 18.2 |
| rest | 32 | 3.60 | 36.51 | 41.63 | 166k | 17.8 |
| rest | 64 | 6.97 | 73.70 | 111.28 | 344k | 17.6 |
| rest | 100 | 11.66 | 109.98 | 154.66 | 561k | 17.4 |
| rest | 150 | 17.99 | 166.12 | 195.08 | 903k | 17.0 |
| rest | 200 | 25.60 | 235.73 | 296.51 | 1272k | 17.7 |
| rest | 256 | 35.75 | 305.25 | 344.83 | 1752k | 17.8 |

Fit of the median over 1–150 bodies: held 0.175 ms per body-tick (90 bodies at the 15.625 ms budget),
resting 0.121 ms (132 bodies). The largest measured held count with p95 inside the budget is 64.

Under the Fly quota (`CPUQuota=6.25%`, `CPUQuotaPeriodSec=80ms`, paced to 64 Hz, 320 ticks): held 1, 2
and 4 end late on 1.3 %, 0.6 % and 1.3 % of ticks; held 8 on 25.6 %; held 16 on 51.6 %. So 4 held
bodies fit.

### Players: netphysd on the lab FDB (`netphys_loadclient`, 20 s window after 5 s warmup)

`held` is the cubes the bots hold after their grabs. Tick Hz comes from netphysd's own debug line every
64 ticks inside the window; `*` marks runs with fewer than two lines in the window, where the last two
lines of the run give the rate, and `†` runs with fewer than 64 ticks in the whole run, where the held
cubes' feed rate gives it. STATE committed/s comes from the feed's clock (`hlc`, one step per committed
authority op). Commits per zone-tick are the tick commit plus the committed STATE.

One core (taskset core 7):

| sessions | entities | held | tick Hz | loop ms/tick | netphysd cores | STATE sent/s | STATE committed/s | held feed Hz | commits/zone-tick | lab commits/s |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 20 | 0 | 61.3 | 16.3 | 0.19 | - | - | - | 1.00 | 124.6 |
| 1 | 20 | 20 | 10.8 | 92.7 | 1.00 | 300.0 | 11.1 | 11.1 | 2.03 | 82.2 |
| 2 | 20 | 40 | 5.2* | 190.9 | 0.99 | 600.0 | 10.8 | 5.4 | 3.06 | 80.0 |
| 3 | 20 | 60 | 3.5 | 284.7 | 0.99 | 900.0 | 10.6 | 3.5 | 4.02 | 78.2 |
| 4 | 20 | 80 | 4.1* | 245.7 | 0.94 | 1200.0 | 9.0 | 2.0 | 3.21 | 64.8 |
| 6 | 20 | 120 | 3.0* | 328.8 | 0.98 | 1800.1 | 1.5 | 0.2 | 1.49 | 68.2 |
| 8 | 20 | 130 | 1.5* | 665.7 | 0.99 | 1950.0 | 3.6 | 0.1 | 3.40 | 73.4 |
| 12 | 20 | 183 | 1.9* | 532.9 | 1.00 | 2745.0 | 2.6 | 0.1 | 2.39 | 76.6 |
| 1 | 1 | 1 | 45.5 | 22.0 | 0.76 | 15.0 | 14.2 | 43.1 | 1.31 | 113.0 |
| 1 | 2 | 2 | 36.6 | 27.3 | 0.92 | 30.0 | 28.3 | 35.0 | 1.77 | 124.8 |
| 1 | 5 | 5 | 26.1 | 38.3 | 0.97 | 75.0 | 25.9 | 25.9 | 1.99 | 111.2 |
| 1 | 10 | 10 | 17.3 | 57.6 | 0.99 | 150.0 | 17.5 | 17.5 | 2.01 | 92.4 |

Two cores (taskset cores 6,7):

| sessions | entities | held | tick Hz | loop ms/tick | netphysd cores | STATE sent/s | STATE committed/s | held feed Hz | commits/zone-tick | lab commits/s |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 20 | 0 | 60.6 | 16.5 | 0.20 | - | - | - | 1.00 | 112.4 |
| 1 | 20 | 20 | 9.9 | 100.7 | 1.11 | 300.0 | 9.6 | 9.6 | 1.97 | 198.6 |
| 2 | 20 | 40 | 5.5* | 181.1 | 1.15 | 600.0 | 11.2 | 5.6 | 3.03 | 191.2 |
| 3 | 20 | 60 | 3.2* | 311.2 | 1.15 | 900.0 | 9.5 | 3.2 | 3.96 | 179.6 |
| 1 | 1 | 1 | 49.0 | 20.4 | 0.80 | 15.0 | 14.7 | 46.6 | 1.30 | 229.0 |
| 1 | 2 | 2 | 34.3 | 29.1 | 1.02 | 30.0 | 27.7 | 33.3 | 1.81 | 228.2 |
| 1 | 5 | 5 | 22.5 | 44.5 | 1.05 | 75.0 | 22.7 | 22.6 | 2.01 | 206.4 |
| 1 | 10 | 10 | 10.8 | 92.9 | 1.08 | 150.0 | 11.2 | 11.2 | 2.04 | 140.8 |

Fly shared-cpu-1x (core 7, `CPUQuota=6.25%`, `CPUQuotaPeriodSec=80ms`, no burst). The handshakes took
5.9 s and 8.6 s; the entity ramp was cut after one entity, as the cut order allows.

| sessions | entities | held | tick Hz | loop ms/tick | netphysd cores | STATE sent/s | STATE committed/s | held feed Hz | commits/zone-tick | lab commits/s |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 20 | 0 | 22.0 | 45.4 | 0.06 | - | - | - | 1.00 | 205.4 |
| 1 | 20 | 2 | 0.3† | 2857.1 | 0.06 | 30.0 | 0.3 | 0.3 | 1.86 | 182.0 |
| 1 | 1 | 1 | 0.4† | 2500.0 | 0.06 | 14.9 | 0.4 | 0.4 | 2.00 | 168.0 |

Fits over the runs where the feed keeps up with the tick (one core): loop ms per tick = 19.5 + 3.69 ×
held entities (one session, 1–20 entities), and + 96 ms per 20-entity player (1–3 sessions).

One core and two cores in turn (one session, `run_interleaved.sh`): eight runs under one hold of the
desk lock, started after the 1-minute load average stayed under 6. The lab's own three netphysd nodes
ran as well, on any core.

| order | size | entities | tick Hz | loop ms/tick | netphysd cores | STATE committed/s | lab probe read version / read / commit ms | load |
|---:|---|---:|---:|---:|---:|---:|---|---|
| 1 | one | 10 | 18.1 | 55.3 | 0.99 | 18.0 | 3.6 / 0.3 / 3.9 | 4.52 6.15 8.62 |
| 2 | one | 20 | 11.0 | 91.0 | 1.00 | 11.0 | 2.4 / 0.6 / 3.8 | 4.49 5.99 8.49 |
| 3 | two | 10 | 18.1 | 55.2 | 1.13 | 18.2 | 2.7 / 0.2 / 4.3 | 5.61 6.12 8.46 |
| 4 | two | 20 | 11.4 | 88.0 | 1.17 | 11.4 | 1.9 / 0.4 / 4.4 | 5.33 5.99 8.34 |
| 5 | one | 10 | 17.4 | 57.4 | 1.00 | 17.5 | 2.1 / 0.3 / 4.2 | 5.06 5.86 8.22 |
| 6 | one | 20 | 11.5 | 86.9 | 1.00 | 11.6 | 1.9 / 0.6 / 3.5 | 4.51 5.66 8.08 |
| 7 | two | 10 | 18.7 | 53.4 | 1.14 | 18.5 | 2.1 / 0.5 / 4.3 | 4.49 5.54 7.96 |
| 8 | two | 20 | 10.4 | 96.2 | 1.14 | 10.2 | 1.8 / 0.2 / 6.8 | 4.87 5.53 7.88 |

### The serial FDB fraction

Each loaded run's loop time per tick, split into FlowRV compute and the rest. FlowRV is the `tick_cost`
fits over the zone's cubes (0.175 ms per held cube, 0.121 ms per resting cube). The rest is the loop's
serial FDB waits and its packet work. The Amdahl bound, 1/s, is the most that any speedup of the rest
of the tick can give. For the runs in turn, the last column counts the FDB round trips that the code
makes per tick, at the latencies of the lab's probe in that run: read version + 3 reads per awake cube,
read version + 3 reads + commit per committed STATE push (one per tick here), and read version + 2 reads
+ commit for the tick. That gives 44–103 ms against the 51–93 ms measured, and 67 ms against 70 ms on
average. Under the Fly quota the loop is CPU-throttled instead (it spins while it waits on FDB, and the
spin spends the quota), so those runs are left out.

| runs | size | sessions | entities | awake | loop ms/tick | FlowRV ms/tick | FDB waits and the rest, ms/tick | serial fraction | Amdahl bound | FDB round trips at the probe, ms/tick |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| ramp | one | 1 | 20 | 20 | 92.7 | 3.5 | 89.2 | 0.96 | 1.04× | - |
| ramp | one | 2 | 20 | 40 | 190.9 | 7.0 | 183.9 | 0.96 | 1.04× | - |
| ramp | one | 3 | 20 | 60 | 284.7 | 10.5 | 274.2 | 0.96 | 1.04× | - |
| ramp | one | 4 | 20 | 48 | 245.7 | 14.0 | 231.7 | 0.94 | 1.06× | - |
| ramp | one | 6 | 20 | 68 | 328.8 | 21.0 | 307.8 | 0.94 | 1.07× | - |
| ramp | one | 8 | 20 | 88 | 665.7 | 26.4 | 639.4 | 0.96 | 1.04× | - |
| ramp | one | 12 | 20 | 128 | 532.9 | 38.9 | 494.0 | 0.93 | 1.08× | - |
| ramp | one | 1 | 1 | 1 | 22.0 | 2.0 | 20.0 | 0.91 | 1.10× | - |
| ramp | one | 1 | 2 | 2 | 27.3 | 2.0 | 25.3 | 0.93 | 1.08× | - |
| ramp | one | 1 | 5 | 5 | 38.3 | 2.2 | 36.1 | 0.94 | 1.06× | - |
| ramp | one | 1 | 10 | 10 | 57.6 | 2.5 | 55.2 | 0.96 | 1.04× | - |
| ramp | two | 1 | 20 | 20 | 100.7 | 3.5 | 97.2 | 0.97 | 1.04× | - |
| ramp | two | 2 | 20 | 40 | 181.1 | 7.0 | 174.1 | 0.96 | 1.04× | - |
| ramp | two | 3 | 20 | 60 | 311.2 | 10.5 | 300.7 | 0.97 | 1.03× | - |
| ramp | two | 1 | 1 | 1 | 20.4 | 2.0 | 18.4 | 0.90 | 1.11× | - |
| ramp | two | 1 | 2 | 2 | 29.1 | 2.0 | 27.1 | 0.93 | 1.08× | - |
| ramp | two | 1 | 5 | 5 | 44.5 | 2.2 | 42.3 | 0.95 | 1.05× | - |
| ramp | two | 1 | 10 | 10 | 92.9 | 2.5 | 90.4 | 0.97 | 1.03× | - |
| in turn | one | 1 | 10 | 10 | 55.3 | 2.5 | 52.8 | 0.96 | 1.05× | 62.4 |
| in turn | one | 1 | 20 | 20 | 91.0 | 3.5 | 87.5 | 0.96 | 1.04× | 102.6 |
| in turn | one | 1 | 10 | 10 | 57.4 | 2.5 | 54.9 | 0.96 | 1.05× | 43.9 |
| in turn | one | 1 | 20 | 20 | 86.9 | 3.5 | 83.4 | 0.96 | 1.04× | 89.2 |
| in turn | two | 1 | 10 | 10 | 55.2 | 2.5 | 52.7 | 0.96 | 1.05× | 48.6 |
| in turn | two | 1 | 20 | 20 | 88.0 | 3.5 | 84.5 | 0.96 | 1.04× | 76.6 |
| in turn | two | 1 | 10 | 10 | 53.4 | 2.5 | 51.0 | 0.95 | 1.05× | 50.9 |
| in turn | two | 1 | 20 | 20 | 96.2 | 3.5 | 92.7 | 0.96 | 1.04× | 63.0 |

### FDB: the lab cluster's ceiling (`commit_ceiling`)

The three shapes of netphysd's transactions, first from one client process on cores 4–5. Latency
stays near 12 ms from 32 to 128 threads for the blind write, so one process does not saturate the
cluster.

| shape | threads | transactions/s | p50 ms | p99 ms |
|---|---:|---:|---:|---:|
| write (set + commit: the tick write without lease mode) | 1 | 172 | 5.67 | 10.57 |
| write | 8 | 1,056 | 7.32 | 13.55 |
| write | 32 | 2,532 | 12.23 | 19.79 |
| write | 128 | 10,248 | 12.05 | 21.05 |
| read (read version + 3 reads: `snapshotCube`) | 1 | 321 | 2.96 | 5.51 |
| read | 8 | 2,397 | 3.20 | 7.21 |
| read | 32 | 5,386 | 5.46 | 14.28 |
| read | 128 | 9,939 | 12.30 | 21.78 |
| readwrite (read version + 3 reads + set + commit: a STATE push, or the fenced tick commit) | 1 | 136 | 7.35 | 10.62 |
| readwrite | 8 | 616 | 11.93 | 25.82 |
| readwrite | 32 | 1,163 | 26.70 | 48.13 |
| readwrite | 128 | 2,097 | 58.64 | 97.42 |

Then P client processes of 120 threads each on cores 4–7 (rates summed, the worst process's latency).
The rate stops rising at 4 processes; this is the ceiling.

| shape | processes | transactions/s | p50 ms | p99 ms |
|---|---:|---:|---:|---:|
| write | 1 | 7,937 | 14.74 | 24.16 |
| write | 2 | 13,424 | 16.85 | 37.99 |
| write | 4 | 16,038 | 28.64 | 68.26 |
| write | 8 | 16,199 | 57.00 | 184.08 |
| readwrite | 1 | 3,516 | 33.19 | 52.93 |
| readwrite | 2 | 5,055 | 44.45 | 100.89 |
| readwrite | 4 | 5,856 | 83.53 | 180.43 |
| readwrite | 8 | 5,498 | 180.64 | 531.42 |

All rows are in `data/commit-ceiling.jsonl`. A first multi-process pass ran while another track's
build held the desk at load 118; it was discarded and run again on a quiet desk (load 4).

## Method

- **Bodies.** `tick_cost` loads the guest into FlowRV and calls netphysd's own
  `NetphysCore::stepWorldTick` once per tick with netphysd's RESET op (`p[0]` = bodies) and, in `held`,
  one HOLD op per cube per tick, the target the load client streams. No FDB, no network. Core 7, the
  lab's fdbservers moved off it, the desk lock held (`run_bodies.sh`).
- **Players.** Per run, a fresh zone (9001–9032, seeded by the fork's `seed` and by `seed_players` for
  the bots' players) on a fresh netphysd with the lab's netphysd settings (lease mode, op log, debug
  log), RESET to max(16, sessions × entities) cubes. The bots open N sessions, grab E cubes each and
  stream STATE for each at 15 Hz (`run_players.sh`). netphysd runs under
  `systemd-run --user --nice=10 -p CPUWeight=20` with `taskset`; the client runs on cores 4–5; the lab's
  fdbservers run on cores 0–3 during a run.
- **Lab cluster** (`data/lab-status.txt`): 3 fdbserver processes on the desk (127.0.0.1:4501–4503), 3
  coordinators, double redundancy, ssd-2. Other tracks used the desk and the lab at the same time
  (load average 4–8; `lab commits/s` in the tables is the whole cluster).
- **Fly shared-cpu-1x.** The quota is `CPUQuota=6.25%` with `CPUQuotaPeriodSec=80ms` on the whole unit,
  so the libfdb_c network thread shares it. The 5 s initial burst of a real machine is not emulated.

## Re-run

The scripts expect the lab (`~/.local/state/hidama-lab`: cluster file, pinned guest ELF, desk lock)
and keep their own state in `~/.local/state/t5-sizing`; `T5_*` variables override the paths.

```sh
FORK=<datasource-foundationdb at 9bae96a> ./build.sh bin
SEED_ZONES=$(seq -s, 9001 9060) <fork .#seed>/bin/seed <cluster-file> <mjc_world_guest.elf>
for zone in $(seq 9001 9060); do bin/seed_players <cluster-file> "$zone" 1000 12; done
./run_bodies.sh bin/tick_cost <mjc_world_guest.elf>
./run_all_players.sh <fork .#netphys-loadclient>/bin/netphys_loadclient
./run_interleaved.sh <fork .#netphys-loadclient>/bin/netphys_loadclient
./run_commit_ceiling.sh bin/commit_ceiling
python3 analyze.py
```

## Provenance

- netphysd: `/nix/store/idpcwkydxz34lh74df57lz3cnncpna6f-foundationdb-vsekai-netphysd-8.0.1`, fork
  `9bae96a` (the lab's build); libfdb_c 8.0 API 800 from
  `/nix/store/qj0wrsv1523h4h5x1a3sspd6v3k2f4c3-foundationdb-vsekai-8.0.1`.
- Load client: `netphys_loadclient` from datasource-foundationdb PR #63 at `a8e5e24f27`, built with
  the system g++ 13 from the PR's sources (the PR's later commits change only the self-test: its
  accounting, its diagnostics and its stub server, which `run` does not use).
- `tick_cost`, `commit_ceiling`, `seed_players`: `build.sh` (GCC 16.2.0, glibc 2.44; a musl build of
  `tick_cost` runs 10–15 % faster, as FlowRV's floating point goes through libc).
- Desk: AMD Ryzen 7 3800X, WSL2, 8 vCPUs (`data/bodies-env.txt`).
