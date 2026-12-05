# RFD66606-5035 — the first sizing of the game server on the current engine

Every number in this spike is labelled **FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine**:
`netphysd` from `V-Sekai-fire/datasource-foundationdb` at `9bae96a` (the lab's pinned build), stepping
the MuJoCo guest (`mjc_world_guest.elf`, sha256 `b0bfc6c9…173b`) on FlowRV, against the lab's FDB 8.0
cluster. Step 10 measures again on the one engine.

## Question

One space at Cosmic Princess Kaguya scale is 156,716 players with 20 entities each at 15 Hz. How many
bodies and players does one zone hold on the current engine, how many FDB commits does a zone tick
cost, and how many netphysd nodes and how much FDB commit capacity would the space need?

## Apparatus

| File | What it does |
|---|---|
| `tick_cost.cpp` | Drives the guest through netphysd's own `NetphysCore::stepWorldTick` (no FDB, no network) and prints wall time, instructions and awake count per tick. Scenes `held`, `pile`, `rest`; `--paced` counts late ticks against the 15.625 ms deadline. |
| `commit_ceiling.c` | libfdb_c 8.0 (API 800): K threads run netphysd's three transaction shapes back to back: `write` (set + commit, the tick write), `read` (read version + 3 reads, `snapshotCube`), `readwrite` (read version + 3 reads + set + commit, one STATE push). |
| `seed_players.cpp` | Makes the load client's bot players members of a zone that may grab cubes (the REBAC facts the fork's `seed` tool writes for players 101 and 202, with the fork's `encodeTuple`). |
| `netphys_loadclient` | The player load, from the fork (PR #63, `.#netphys-loadclient`): N sessions, each grabs E cubes and streams STATE for each at 15 Hz. |
| `node_under_test.sh` | One netphysd on 127.0.0.1:7483/7484 against the lab FDB, one fresh zone per run, with the lab's netphysd environment; sizes `one` (taskset one core), `two` (two cores), `fly` (one core, `CPUQuota=6.25%`, `CPUQuotaPeriodSec=80ms`). |
| `pin_lab.sh` | Moves the lab's fdbservers off the measured cores for a locked run and puts them back. |
| `run_bodies.sh`, `run_players.sh`, `run_all_players.sh`, `run_commit_ceiling.sh` | The sweeps. Each run holds `~/.local/state/hidama-lab/desk.lock`. |
| `analyze.py` | Standard library only. Writes `data/summary.json` and prints the tables below. |
| `build.sh` | Builds the harnesses with netphysd's compiler (Nix GCC 16.2.0, glibc 2.44). |

## Results

Pending: the runs are in progress.
