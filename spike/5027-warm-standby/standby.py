# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5027 - the warm standby. It watches the island heartbeat; when the heartbeat seq has not
# advanced for longer than the miss threshold (measured on its OWN monotonic clock, so clock skew
# can't fool it), it declares the owner dead, does a fenced claim (bumping the epoch - the fence),
# and RESUMES from the FDB-durable state (5025 proved that resume is bit-identical). It records
# monotonic timestamps so the parent can break failover latency into detect vs claim vs resume.
import fdb, sys, time, json, argparse
import lease2 as L
import sim as S

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("island", type=int); ap.add_argument("me")
    ap.add_argument("target", type=int); ap.add_argument("ttl", type=int)
    ap.add_argument("miss_ms", type=float); ap.add_argument("result")
    ap.add_argument("--poll-ms", type=float, default=0.5)
    a = ap.parse_args()
    fdb.api_version(730); db = fdb.open()

    # Arm the death-watch ONLY after an owner is established (a heartbeat seen). Treating the
    # pre-owner absence as death would race the owner's own startup claim.
    seen_owner = False; last_seq = None; t_last_change = time.monotonic()
    t_detect = None
    while True:
        hb = L.read_hb(db, a.island)
        now = time.monotonic()
        seq = hb[2] if hb else None
        if seq is None:
            t_last_change = now                      # no owner yet; not a miss
        elif not seen_owner or seq != last_seq:
            seen_owner = True; last_seq = seq; t_last_change = now
        elif (now - t_last_change) * 1000.0 > a.miss_ms:
            t_detect = now; break                    # established owner went silent
        time.sleep(a.poll_ms / 1000.0)

    epoch, tick, blob = L.claim_fenced(db, a.island, a.me, a.ttl)   # the fence bump
    t_claim = time.monotonic()
    bodies = S.deserialize(blob) if blob else S.make_two_clusters()[8:16]
    members = list(range(len(bodies)))
    resumed_from = tick; t_first_commit = None
    while tick < a.target:
        bodies = S.step(bodies, members)
        ok, reason, _ = L.commit_tick_fenced(db, a.island, a.me, epoch, tick, S.serialize(bodies), a.ttl)
        if not ok:
            with open(a.result, "w") as f:
                f.write(json.dumps(dict(error="standby_fenced", reason=reason)) + "\n")
            return
        if t_first_commit is None:
            t_first_commit = time.monotonic()
        tick += 1
    out = dict(epoch=epoch, resumed_from=resumed_from, final_tick=tick, digest=S.digest(bodies),
               t_detect=t_detect, t_claim=t_claim, t_first_commit=t_first_commit)
    with open(a.result, "w") as f:
        f.write(json.dumps(out) + "\n")
    print("STANDBY_RESULT", json.dumps(out))

if __name__ == "__main__":
    main()
