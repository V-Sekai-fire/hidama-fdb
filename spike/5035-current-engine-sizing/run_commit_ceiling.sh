#!/usr/bin/env bash
# run_commit_ceiling.sh <commit_ceiling> -- the lab cluster's transaction ceiling in netphysd's three
# transaction shapes, ramping client threads. Holds the desk lock; the lab's fdbservers stay on cores 0-3
# and the client runs on cores 4-5, as in the player runs. Appends to data/commit-ceiling.jsonl.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tool="${1:?usage: run_commit_ceiling.sh <commit_ceiling>}"
state="${T5_STATE:-$HOME/.local/state/t5-sizing}"
fdbcli="${T5_FDBCLI:-$HOME/.local/state/hidama-lab/pinned/fdbcli}"
lock="$HOME/.local/state/hidama-lab/desk.lock"
seconds="${T5_CEILING_SECONDS:-5}"
out="$here/data/commit-ceiling.jsonl"

ceiling() {
	cp "$HOME/.local/state/hidama-lab/tools/fdb.cluster" "$state/ceiling.cluster"
	"$here/pin_lab.sh" away 4,5,6,7
	trap '"$here/pin_lab.sh" restore' EXIT
	trap 'exit 1' TERM INT
	timeout 20 "$fdbcli" -C "$state/ceiling.cluster" --exec 'status json' 2>/dev/null | python3 -c '
import json, sys
c = json.load(sys.stdin)["cluster"]
print(json.dumps({"lab_processes": len(c.get("processes", {})),
    "redundancy": c.get("configuration", {}).get("redundancy_mode"),
    "storage_engine": c.get("configuration", {}).get("storage_engine"),
    "coordinators": len(c.get("configuration", {}).get("coordinators_count", []) or []) or None,
    "load": open("/proc/loadavg").read().split()[:3]}))' >>"$out" || true
	for shape in write read readwrite; do
		for threads in 1 2 4 8 16 32 64 128; do
			taskset -c 4,5 "$tool" "$state/ceiling.cluster" "$shape" "$threads" "$seconds" >>"$out"
		done
	done
}
export -f ceiling
export here tool state fdbcli seconds out
flock "$lock" bash -c ceiling
