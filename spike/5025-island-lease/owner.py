# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5025 - a netphysd-ish island owner, as a standalone process (the failover subject).
# Claims one island's lease, steps ONLY that island at 64 Hz, commits (tick, state) to FDB each
# tick through the lease-gated CAS. A survivor runs the SAME code: on claim it adopts the last
# durable (tick, state) and resumes - the sim is a deterministic function of tick, so the resumed
# continuation is bit-identical to what the killed owner would have produced.
import fdb, os, sys, time
import lease as L
import sim as S

def run(db, island_id, me, target_tick, ttl_ms, status_path=None, slow_s=0.0):
    ok, owner_now = L.claim(db, island_id, me, ttl_ms)
    if not ok:
        return ("no_claim", owner_now)
    st = L.read_state(db, island_id)
    if st is None:
        return ("no_state", None)
    tick, blob = st
    bodies = S.deserialize(blob)
    members = list(range(len(bodies)))
    while tick < target_tick:
        bodies = S.step(bodies, members)
        ok, reason = L.commit_tick(db, island_id, me, tick, S.serialize(bodies), ttl_ms)
        if not ok:
            return ("lost", reason, tick)
        tick += 1
        if status_path:
            with open(status_path, "w") as f:
                f.write("%d %s\n" % (tick, S.digest(bodies)))
        if slow_s:
            time.sleep(slow_s)   # throttle so a kill lands mid-sim, not after completion
    return ("done", tick, S.digest(bodies))

if __name__ == "__main__":
    fdb.api_version(730)
    db = fdb.open()
    island_id = int(sys.argv[1]); me = sys.argv[2]; target = int(sys.argv[3])
    ttl = int(sys.argv[4]); status = sys.argv[5] if len(sys.argv) > 5 else None
    slow = float(sys.argv[6]) if len(sys.argv) > 6 else 0.0
    r = run(db, island_id, me, target, ttl, status, slow)
    sys.stdout.write("RESULT %r\n" % (r,)); sys.stdout.flush()
