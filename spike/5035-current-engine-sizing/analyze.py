#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
"""Turn the raw data of spike 5035 into the tables of its README and data/summary.json.

Standard library only. Reads data/bodies*.tsv, data/players/<size>/, data/commit-ceiling.jsonl.

  python3 analyze.py            print the tables and write data/summary.json
"""

import csv
import json
import math
import re
import statistics
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
DATA = HERE / "data"
TICK_BUDGET_MS = 15.625
FLY_BUDGET_MS = TICK_BUDGET_MS * 0.0625
TARGET_PLAYERS = 156_716
TARGET_ENTITIES = 20
TARGET_HERTZ = 15
LABEL = "FlowRV, desk core (Ryzen 7 3800X, WSL2), current engine"
HELD_STEADY_FROM_TICK = 64
TICK_LINE = re.compile(r"^(\d+\.\d+) .*island zone=(\d+) sim tick (\d+)\s+awake=(\d+)")


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return 0.0
    return ordered[int(fraction * (len(ordered) - 1))]


def linear_fit(points):
    """Least squares y = a + b x."""
    count = len(points)
    mean_x = sum(x for x, _ in points) / count
    mean_y = sum(y for _, y in points) / count
    slope_numerator = sum((x - mean_x) * (y - mean_y) for x, y in points)
    slope_denominator = sum((x - mean_x) ** 2 for x, _ in points)
    slope = slope_numerator / slope_denominator
    return mean_y - slope * mean_x, slope


def bodies():
    rows = defaultdict(list)
    path = DATA / "bodies.tsv"
    if not path.exists():
        return {}
    with path.open() as handle:
        for row in csv.DictReader(handle, delimiter="\t"):
            rows[(row["scene"], int(row["bodies"]))].append(
                (int(row["tick"]), int(row["wall_ns"]) / 1e6, int(row["instructions"]), int(row["awake"]))
            )
    table = []
    for (scene, count), ticks in sorted(rows.items()):
        first = HELD_STEADY_FROM_TICK if scene == "held" else 1
        steady = [tick for tick in ticks if tick[0] >= first]
        wall = [tick[1] for tick in steady]
        instructions = [tick[2] for tick in steady]
        table.append(
            {
                "scene": scene,
                "bodies": count,
                "ticks": len(steady),
                "median_ms": statistics.median(wall),
                "p95_ms": percentile(wall, 0.95),
                "max_ms": max(wall),
                "instructions_median": statistics.median(instructions),
                "ns_per_instruction": 1e6 * sum(wall) / max(1, sum(instructions)),
                "awake_median": statistics.median(tick[3] for tick in steady),
            }
        )
    fits = {}
    for scene in ("held", "rest"):
        points = [(row["bodies"], row["median_ms"]) for row in table if row["scene"] == scene and row["bodies"] <= 150]
        if len(points) >= 2:
            intercept, slope = linear_fit(points)
            fits[scene] = {
                "fixed_ms": intercept,
                "marginal_us_per_body_tick": slope * 1000.0,
                "bodies_at_budget": (TICK_BUDGET_MS - intercept) / slope,
                "bodies_at_fly_budget": (FLY_BUDGET_MS - intercept) / slope,
            }
    settle = [row for row in table if row["scene"] in ("rest", "pile")]
    fits["settle_peak_us_per_body_tick"] = statistics.median(1000.0 * row["max_ms"] / row["bodies"] for row in settle)
    within = [row["bodies"] for row in table if row["scene"] == "held" and row["p95_ms"] <= TICK_BUDGET_MS]
    fits["held_largest_measured_within_budget_p95"] = max(within) if within else 0
    resting = [row["bodies"] for row in table if row["scene"] == "rest" and row["median_ms"] <= TICK_BUDGET_MS]
    fits["rest_largest_measured_within_budget_median"] = max(resting) if resting else 0
    return {"table": table, "fits": fits, "fly": fly_quota()}


def fly_quota():
    log = DATA / "bodies-fly-quota.log"
    if not log.exists():
        return []
    overruns = [tuple(map(int, match)) for match in re.findall(r"(\d+) of (\d+) ticks ended after", log.read_text())]
    table = []
    path = DATA / "bodies-fly-quota.tsv"
    counts = []
    if path.exists():
        with path.open() as handle:
            for row in csv.DictReader(handle, delimiter="\t"):
                if not counts or counts[-1] != int(row["bodies"]):
                    counts.append(int(row["bodies"]))
    for count, (late, total) in zip(counts, overruns):
        table.append({"bodies": count, "late_ticks": late, "ticks": total, "late_fraction": late / total})
    return table


def window_ticks(journal, zone, start, end):
    """Sim ticks per second from netphysd's 64-tick debug lines inside the window. When the zone ticks so
    slowly that fewer than two lines fall in the window, the last two lines of the run are used instead
    (both are after the RESET and the grabs, since those take less than the warmup)."""
    every = []
    for line in journal.read_text(errors="replace").splitlines():
        match = TICK_LINE.search(line)
        if match and int(match.group(2)) == zone:
            every.append((float(match.group(1)), int(match.group(3)), int(match.group(4))))
    samples = [sample for sample in every if start <= sample[0] <= end]
    source = "window"
    if len(samples) < 2:
        samples = [sample for sample in every if sample[0] <= end][-2:]
        source = "last two lines"
    if len(samples) < 2:
        return None, None, None
    rate = (samples[-1][1] - samples[0][1]) / (samples[-1][0] - samples[0][0])
    return rate, statistics.median(sample[2] for sample in samples), source


def window_cpu(cpu_file, start, end, clock_ticks):
    samples = []
    for line in cpu_file.read_text().splitlines():
        stamp, user, system = line.split("\t")
        stamp = float(stamp)
        if start <= stamp <= end:
            samples.append((stamp, int(user) + int(system)))
    if len(samples) < 2:
        return None
    return (samples[-1][1] - samples[0][1]) / clock_ticks / (samples[-1][0] - samples[0][0])


def players():
    results = defaultdict(list)
    for runs in sorted(DATA.glob("players/*/runs.jsonl")):
        folder = runs.parent
        for line in runs.read_text().splitlines():
            run = json.loads(line)
            tag = run["tag"]
            client_lines = [entry for entry in (folder / f"{tag}.client.json").read_text().splitlines() if entry.startswith("{")]
            client = json.loads(client_lines[-1]) if client_lines else {}
            end = run["ended"]
            start = end - run["seconds"]
            tick_rate, awake, tick_source = window_ticks(folder / f"{tag}.journal", run["zone"], start, end)
            cpu = window_cpu(folder / f"{tag}.cpu.tsv", start, end, run["clk_tck"])
            workload = [json.loads(entry) for entry in (folder / f"{tag}.fdb.jsonl").read_text().splitlines() if entry]
            committed = [entry.get("committed_hz") for entry in workload if entry.get("committed_hz") is not None]
            results[run["size"]].append(
                {
                    "sessions": run["sessions"],
                    "entities": run["entities"],
                    "hertz": run["hertz"],
                    "cubes": run["cubes"],
                    "tick_hz": tick_rate,
                    "tick_source": tick_source,
                    "zone_commits_per_second": None
                    if tick_rate is None
                    else tick_rate + (client.get("held_committed_per_second") or 0.0),
                    "awake_median": awake,
                    "netphysd_cores": cpu,
                    "sessions_up": client.get("sessions_up"),
                    "grabs_committed": client.get("grabs_committed"),
                    "grabs_refused": client.get("grabs_refused"),
                    "state_sent_per_second": client.get("states_per_second"),
                    "state_committed_per_second": client.get("held_committed_per_second"),
                    "held_feed_hz": client.get("held_feed_hz_mean"),
                    "feed_per_session_per_second": client.get("feed_per_session_per_second"),
                    "lab_committed_hz_end": committed[-1] if committed else None,
                    "lab_committed_hz_before": committed[0] if committed else None,
                    "load": run["load"],
                }
            )
    return results


def commit_ceiling():
    path = DATA / "commit-ceiling.jsonl"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.startswith("{")]


def node_counts(player_runs, ceiling):
    counts = {}
    for size, runs in player_runs.items():
        baseline = [run for run in runs if run["sessions"] == 0]
        baseline_hz = baseline[0]["tick_hz"] if baseline and baseline[0]["tick_hz"] else 64.0
        floor_hz = 0.97 * baseline_hz
        full = [run for run in runs if run["entities"] == TARGET_ENTITIES and run["sessions"] > 0]
        fitting = [run["sessions"] for run in full if run["tick_hz"] and run["tick_hz"] >= floor_hz]
        players_per_zone = max(fitting) if fitting else 0
        entity_runs = [run for run in runs if run["sessions"] == 1]
        fitting_entities = [run["entities"] for run in entity_runs if run["tick_hz"] and run["tick_hz"] >= floor_hz]
        entities_per_zone = max(fitting_entities) if fitting_entities else 0
        if players_per_zone > 0:
            nodes = math.ceil(TARGET_PLAYERS / players_per_zone)
        elif entities_per_zone > 0:
            nodes = math.ceil(TARGET_PLAYERS * TARGET_ENTITIES / entities_per_zone)
        else:
            nodes = None
        counts[size] = {
            "baseline_tick_hz": baseline_hz,
            "tick_floor_hz": floor_hz,
            "players_per_zone": players_per_zone,
            "entities_per_zone_at_one_session": entities_per_zone,
            "netphysd_nodes": nodes,
        }
    writes = [row for row in ceiling if row.get("shape") == "readwrite"]
    best = max((row["per_second"] for row in writes), default=None)
    state_commits = TARGET_PLAYERS * TARGET_ENTITIES * TARGET_HERTZ
    counts["fdb"] = {
        "state_commits_per_second_needed": state_commits,
        "snapshot_reads_per_second_needed": TARGET_PLAYERS * TARGET_ENTITIES * 64,
        "lab_readwrite_ceiling_per_second": best,
        "lab_clusters_needed": math.ceil(state_commits / best) if best else None,
    }
    return counts


def main():
    summary = {"label": LABEL, "bodies": bodies(), "players": players(), "commit_ceiling": commit_ceiling()}
    summary["node_counts"] = node_counts(summary["players"], summary["commit_ceiling"])
    (DATA / "summary.json").write_text(json.dumps(summary, indent=1, sort_keys=True) + "\n")
    print(f"label: {LABEL}")
    print("\n## bodies (tick ms; held = steady from tick 64, rest/pile = all ticks after the RESET)")
    print("| scene | bodies | median | p95 | max | instructions | ns/instr |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for row in summary["bodies"].get("table", []):
        print(
            f"| {row['scene']} | {row['bodies']} | {row['median_ms']:.2f} | {row['p95_ms']:.2f} | {row['max_ms']:.2f} "
            f"| {row['instructions_median'] / 1e3:.0f}k | {row['ns_per_instruction']:.1f} |"
        )
    print("\nfits:", json.dumps(summary["bodies"].get("fits", {}), indent=1))
    print("fly quota:", json.dumps(summary["bodies"].get("fly", []), indent=1))
    for size, runs in summary["players"].items():
        print(f"\n## players, size {size}")
        print("| sessions | entities | cubes | tick Hz | netphysd cores | STATE sent/s | STATE committed/s | held feed Hz | zone commits/s | lab commits/s |")
        print("|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for run in sorted(runs, key=lambda item: (item["entities"], item["sessions"])):
            def show(value, digits=1):
                return "-" if value is None else f"{value:.{digits}f}"
            print(
                f"| {run['sessions']} | {run['entities']} | {run['cubes']} | {show(run['tick_hz'])} "
                f"| {show(run['netphysd_cores'], 2)} | {show(run['state_sent_per_second'])} "
                f"| {show(run['state_committed_per_second'])} | {show(run['held_feed_hz'])} "
                f"| {show(run['zone_commits_per_second'])} | {show(run['lab_committed_hz_end'])} |"
            )
    print("\ncommit ceiling:")
    for row in summary["commit_ceiling"]:
        print(
            f"  {row['shape']:9s} threads {row['threads']:3d}: {row['per_second']:8.1f}/s  "
            f"p50 {row['latency_ms_p50']:.2f} ms  p99 {row['latency_ms_p99']:.2f} ms"
        )
    print("\nnode counts:", json.dumps(summary["node_counts"], indent=1))


if __name__ == "__main__":
    main()
