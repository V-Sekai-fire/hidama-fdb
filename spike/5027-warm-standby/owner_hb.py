# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5027 - the island owner, as a standalone process. It claims (getting an epoch), then steps
# its island and beats a heartbeat every iteration via the fenced commit. Two failure modes it can
# play for the split-brain tests:
#   --stall-at T --stall-ms N : go dark for N ms at tick T but stay ALIVE (alive-but-slow, the false
#                               positive the standby must survive)
#   --resume-epoch E          : a RETURNING owner - skip the claim, try to resume with a stale epoch,
#                               expect the fence, and step down (re-register as standby).
import fdb, os, sys, time, json, argparse
import lease2 as L
import sim as S

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("island", type=int); ap.add_argument("me")
    ap.add_argument("target", type=int); ap.add_argument("ttl", type=int)
    ap.add_argument("--hb-ms", type=float, default=2.0)
    ap.add_argument("--status")
    ap.add_argument("--stall-at", type=int, default=-1)
    ap.add_argument("--stall-ms", type=float, default=0.0)
    ap.add_argument("--resume-epoch", type=int, default=-1)
    a = ap.parse_args()

    fdb.api_version(730); db = fdb.open()

    if a.resume_epoch >= 0:                       # returning-owner path
        st = L.read_state(db, a.island); tick = st[0] if st else 0
        blob = st[1] if st else b""
        bodies = S.deserialize(blob) if blob else S.make_two_clusters()[8:16]
        bodies = S.step(bodies, list(range(len(bodies))))
        ok, reason, cur_epoch = L.commit_tick_fenced(db, a.island, a.me, a.resume_epoch, tick,
                                                     S.serialize(bodies), a.ttl)
        lease = L.read_lease(db, a.island)
        result = dict(role="returning_owner", wrote=ok, reason=reason,
                      my_stale_epoch=a.resume_epoch, current_epoch=cur_epoch,
                      current_owner=(lease[0] if lease else None),
                      action=("stepped_down" if not ok else "ERROR_WROTE"))
        _emit(a.status, result); print("RESULT", json.dumps(result)); return

    epoch, tick, blob = L.claim_fenced(db, a.island, a.me, a.ttl)
    bodies = S.deserialize(blob) if blob else S.make_two_clusters()[8:16]
    members = list(range(len(bodies)))
    fenced = False; fenced_at = None
    while tick < a.target:
        if tick == a.stall_at and a.stall_ms > 0:
            time.sleep(a.stall_ms / 1000.0)       # alive, but silent past the miss threshold
        bodies = S.step(bodies, members)
        ok, reason, cur_epoch = L.commit_tick_fenced(db, a.island, a.me, epoch, tick,
                                                     S.serialize(bodies), a.ttl)
        if not ok:
            fenced = True; fenced_at = tick
            break
        tick += 1
        if a.status:
            _emit(a.status, dict(role="owner", epoch=epoch, tick=tick, alive=True,
                                 mono=time.monotonic(), digest=S.digest(bodies)))
        if a.hb_ms:
            time.sleep(a.hb_ms / 1000.0)
    result = dict(role="owner", epoch=epoch, final_tick=tick, fenced=fenced,
                  fenced_at=fenced_at, digest=S.digest(bodies),
                  action=("stepped_down" if fenced else "done"))
    _emit(a.status, result); print("RESULT", json.dumps(result))

def _emit(path, obj):
    if not path: return
    with open(path, "w") as f:
        f.write(json.dumps(obj) + "\n")

if __name__ == "__main__":
    main()
