# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5027 - the GHOST: a hot shadow of an island, as a standalone process. It steps the same
# deterministic sim in REAL TIME (wall-clock 64 Hz), staying bit-identical to the live owner, but
# never commits while the owner holds the lease. It watches the heartbeat; on a missed-beat it does
# a fenced claim (epoch bump) and then adopts its OWN current real-time state in one checkpoint -
# no replay of the detection-gap ticks, because its shadow is already at the real-time-current tick.
# The point this measures: a ghost turns the durable handoff into claim + one checkpoint (sub-tick)
# with ZERO catch-up, where a cold standby must replay gap/tick ticks. A ghost is cheaply hosted on
# a co-located NEIGHBOUR island's owner (the merge mechanism in reverse), so "another island" and
# "a ghost" are the same answer.
import fdb, sys, time, json, argparse
import lease2 as L
import sim as S

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("island", type=int); ap.add_argument("me")
    ap.add_argument("target", type=int); ap.add_argument("ttl", type=int)
    ap.add_argument("miss_ms", type=float); ap.add_argument("result")
    ap.add_argument("--poll-ms", type=float, default=0.3)
    ap.add_argument("--dt-ms", type=float, default=1000.0 / 64.0)
    a = ap.parse_args()
    fdb.api_version(730); db = fdb.open()

    st = L.read_state(db, a.island)
    tick0 = st[0] if st else 0
    bodies = S.deserialize(st[1]) if st else S.make_two_clusters()[8:16]
    members = list(range(len(bodies)))
    t0 = time.monotonic()
    shadow_tick = tick0                                  # absolute tick, so digests line up
    seen = False; last_seq = None; t_last_change = time.monotonic(); t_detect = None

    def rt_want():
        return tick0 + int((time.monotonic() - t0) / (a.dt_ms / 1000.0))

    def step_realtime_to(want):
        nonlocal bodies, shadow_tick
        while shadow_tick < want:
            bodies = S.step(bodies, members); shadow_tick += 1

    # Phase 1: shadow in real time, stay bit-identical to the owner, watch the heartbeat.
    while True:
        want = rt_want()
        if want > shadow_tick:
            step_realtime_to(min(want, a.target))
        hb = L.read_hb(db, a.island)
        seq = hb[2] if hb else None
        now = time.monotonic()
        if seq is None:
            t_last_change = now
        elif not seen or seq != last_seq:
            seen = True; last_seq = seq; t_last_change = now
        elif (now - t_last_change) * 1000.0 > a.miss_ms:
            t_detect = now; break
        if shadow_tick >= a.target:
            t_detect = now; break
        time.sleep(a.poll_ms / 1000.0)

    durable_before = L.read_state(db, a.island)[0]          # last tick the dead owner left
    epoch, _, _ = L.claim_fenced(db, a.island, a.me, a.ttl)  # the fence bump
    t_claim = time.monotonic()
    # catch the shadow up to real time one more time, then adopt in ONE checkpoint (no gap replay)
    step_realtime_to(min(rt_want(), a.target))
    ok, reason = L.adopt_checkpoint(db, a.island, a.me, epoch, shadow_tick, S.serialize(bodies), a.ttl)
    t_checkpoint = time.monotonic()
    out = dict(epoch=epoch, durable_before=durable_before, shadow_tick=shadow_tick,
               catchup_ticks=shadow_tick - durable_before, adopt_ok=ok, adopt_reason=reason,
               digest=S.digest(bodies), t_detect=t_detect, t_claim=t_claim, t_checkpoint=t_checkpoint)
    with open(a.result, "w") as f:
        f.write(json.dumps(out) + "\n")
    print("GHOST_RESULT", json.dumps(out))

if __name__ == "__main__":
    main()
