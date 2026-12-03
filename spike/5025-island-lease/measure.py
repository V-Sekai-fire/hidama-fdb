# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5025 - measure the three unknowns the island-distribution plan (Stages 2-3) rests on:
#   1. handoff latency   - ms for lease claim / renew / transfer vs the 15.6 ms/64Hz tick budget
#   2. merge             - predictive broad-phase fires before interpenetration; merged step is
#                          collision-correct and double-run bit-identical
#   3. failover          - SIGKILL the owner mid-sim; a survivor claims the expired lease and
#                          resumes from FDB-durable state bit-identically to the un-killed baseline
import fdb, os, sys, time, subprocess, statistics as stt
import lease as L
import sim as S

fdb.api_version(730)
TICK_BUDGET_MS = 1000.0 / 64.0   # 15.625 ms

def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round((p / 100.0) * (len(xs) - 1))))]

def _wipe(db):
    @fdb.transactional
    def _t(tr):
        tr.clear_range(b"\x01", b"\x03")
    _t(db)

# -------- Unknown 1: handoff latency ----------------------------------------------------------
def measure_handoff(db, n=400):
    iid = 900
    L.init_state(db, iid, 0, S.serialize(S.make_two_clusters()[:8]))
    claim_ms, renew_ms, xfer_ms = [], [], []
    t = time.perf_counter(); L.claim(db, iid, "A", 3000); claim_ms.append((time.perf_counter() - t) * 1000)
    for _ in range(n):
        t = time.perf_counter(); L.renew(db, iid, "A", 3000); renew_ms.append((time.perf_counter() - t) * 1000)
    who = "A"
    for _ in range(n):
        other = "B" if who == "A" else "A"
        t = time.perf_counter(); ok = L.transfer(db, iid, who, other, 3000); xfer_ms.append((time.perf_counter() - t) * 1000)
        assert ok, "transfer failed"
        who = other
    # a cold claim (contended: claim an already-free/expired island)
    cold = []
    for k in range(50):
        jid = 1000 + k
        t = time.perf_counter(); L.claim(db, jid, "A", 1); cold.append((time.perf_counter() - t) * 1000)
    def row(name, xs):
        return "%-16s p50=%.3f  p99=%.3f  max=%.3f ms  (n=%d)" % (name, pct(xs, 50), pct(xs, 99), max(xs), len(xs))
    print("[handoff]")
    print("  " + row("renew", renew_ms))
    print("  " + row("transfer", xfer_ms))
    print("  " + row("claim(cold)", cold))
    print("  tick budget = %.3f ms" % TICK_BUDGET_MS)
    worst = max(pct(renew_ms, 99), pct(xfer_ms, 99), pct(cold, 99))
    verdict = "PASS" if worst < TICK_BUDGET_MS else "FAIL"
    print("  VERDICT: %s (worst p99 %.3f ms vs %.3f ms budget)" % (verdict, worst, TICK_BUDGET_MS))
    return verdict

# -------- Unknown 2: merge correctness + determinism ------------------------------------------
def run_merge_scenario(db, record=False):
    # In-process deterministic sim; the lease transfer at merge is a real FDB txn.
    bodies = S.make_two_clusters()
    isl_a = list(range(0, 8)); isl_b = list(range(8, 16))
    # throw the max-x cube of A toward B, lifted so it crosses before the floor
    thrown = max(isl_a, key=lambda i: bodies[i][0])
    x, y, z, _, _, _ = bodies[thrown]
    bodies[thrown] = (x, 1.5, z, 30.0, 0.0, 0.0)
    _wipe(db)
    L.init_state(db, 1, 0, b""); L.init_state(db, 2, 0, b"")
    L.claim(db, 1, "A", 5000); L.claim(db, 2, "B", 5000)
    LOOKAHEAD = 12
    merged = False
    merge_tick = None; first_contact_tick = None; xfer_latency = None
    step_ms_split = []; step_ms_merged = []
    thrown_vx_before_contact = None
    max_pen_after_contact = 0.0
    for tick in range(60):
        sep = S.min_separation(bodies, isl_a, isl_b)
        if first_contact_tick is None and sep <= 0.0:
            first_contact_tick = tick
            thrown_vx_before_contact = bodies[thrown][3]
        if first_contact_tick is not None:
            max_pen_after_contact = max(max_pen_after_contact, -sep)
        if (not merged) and S.predict_merge(bodies, isl_a, isl_b, LOOKAHEAD):
            merge_tick = tick
            t = time.perf_counter()
            ok = L.transfer(db, 2, "B", "A", 5000)   # one node (A) takes the merged island
            xfer_latency = (time.perf_counter() - t) * 1000
            assert ok
            merged = True
        if merged:
            t = time.perf_counter(); bodies = S.step(bodies, isl_a + isl_b); step_ms_merged.append((time.perf_counter() - t) * 1000)
        else:
            t = time.perf_counter(); a = S.step(bodies, isl_a); step_ms_split.append((time.perf_counter() - t) * 1000)
            bodies = S.step(a, isl_b)   # B owner steps independently on A's output coords
    thrown_vx_after = bodies[thrown][3]
    final = S.digest(bodies)
    if record:
        return dict(merge_tick=merge_tick, first_contact_tick=first_contact_tick,
                    xfer_latency=xfer_latency, final=final,
                    thrown_vx_before=thrown_vx_before_contact, thrown_vx_after=thrown_vx_after,
                    max_pen=max_pen_after_contact,
                    step_split=step_ms_split, step_merged=step_ms_merged)
    return final

def measure_merge(db):
    r = run_merge_scenario(db, record=True)
    d2 = run_merge_scenario(db, record=False)   # double-run determinism
    lead = (r["first_contact_tick"] - r["merge_tick"]) if (r["first_contact_tick"] is not None and r["merge_tick"] is not None) else None
    print("[merge]")
    print("  merge predicted at tick %s; first interpenetration at tick %s; lead = %s ticks (%.1f ms warning)"
          % (r["merge_tick"], r["first_contact_tick"], lead, (lead or 0) * 15.625))
    print("  lease transfer at merge: %.3f ms" % r["xfer_latency"])
    print("  thrown-cube vx: before contact %.3f -> after %.3f (collision resolved = reversed/absorbed)"
          % (r["thrown_vx_before"], r["thrown_vx_after"]))
    print("  max penetration after contact: %.5f m (slop=%.0e)" % (r["max_pen"], S.SLOP))
    if r["step_split"]:
        print("  ms/step: split(1 island)=%.4f  merged(2 islands)=%.4f  (linear-scaling signal)"
              % (stt.mean(r["step_split"]), stt.mean(r["step_merged"]) if r["step_merged"] else float('nan')))
    print("  double-run digests: %s == %s -> %s" % (r["final"][:12], d2[:12], r["final"] == d2))
    pred_ok = lead is not None and lead > 0
    corr_ok = r["max_pen"] < 0.05 and r["thrown_vx_after"] < r["thrown_vx_before"]
    det_ok = r["final"] == d2
    verdict = "PASS" if (pred_ok and corr_ok and det_ok) else "FAIL"
    print("  VERDICT: %s (predict-before-contact=%s, collision-correct=%s, deterministic=%s)"
          % (verdict, pred_ok, corr_ok, det_ok))
    return verdict

# -------- Unknown 3: deterministic failover ---------------------------------------------------
def measure_failover(db, cluster_file, status_dir):
    here = os.path.dirname(os.path.abspath(__file__))
    env = dict(os.environ); env["FDB_CLUSTER_FILE"] = cluster_file
    env["LD_LIBRARY_PATH"] = os.path.expanduser("~/fdb-fork") + ":" + env.get("LD_LIBRARY_PATH", "")
    env["PYTHONPATH"] = here + ":" + env.get("PYTHONPATH", "")
    py = sys.executable
    iid = 2
    TARGET = 240
    TTL = 1000  # 1 s lease

    def fresh_island():
        _wipe(db)
        L.init_state(db, iid, 0, S.serialize(S.make_two_clusters()[8:16]))

    # Baseline: one owner runs uninterrupted to TARGET; record digest.
    fresh_island()
    base = subprocess.run([py, os.path.join(here, "owner.py"), str(iid), "base", str(TARGET), str(TTL)],
                          env=env, capture_output=True, text=True)
    base_digest = L.read_state(db, iid)  # (tick, blob)
    base_hash = S.digest(S.deserialize(base_digest[1]))

    # Failover: owner B steps slowly (throttled) so a kill lands mid-sim; survivor A polls + resumes.
    fresh_island()
    statusB = os.path.join(status_dir, "ownerB.status")
    if os.path.exists(statusB): os.remove(statusB)
    procB = subprocess.Popen([py, os.path.join(here, "owner.py"), str(iid), "ownerB", str(TARGET), str(TTL), statusB, "0.004"],
                             env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    # wait until B has made real progress, then SIGKILL it mid-sim
    killed_at_tick = None
    for _ in range(500):
        time.sleep(0.01)
        if os.path.exists(statusB):
            with open(statusB) as f:
                line = f.read().split()
            if line and int(line[0]) >= 80:
                killed_at_tick = int(line[0]); break
    t_kill = time.perf_counter()
    procB.kill(); procB.wait()
    # survivor A spins trying to claim; lease must expire first (TTL), then it resumes to TARGET.
    resumed = None; t_resume_claim = None
    while True:
        ok, _ = L.claim(db, iid, "ownerA", TTL)
        if ok:
            t_resume_claim = time.perf_counter()
            break
        if time.perf_counter() - t_kill > 5.0:
            break
    # resume stepping from durable state to TARGET (owner.py would do this; do it inline for timing)
    tick, blob = L.read_state(db, iid)
    resumed_from = tick
    bodies = S.deserialize(blob); members = list(range(len(bodies)))
    while tick < TARGET:
        bodies = S.step(bodies, members)
        ok, reason = L.commit_tick(db, iid, "ownerA", tick, S.serialize(bodies), TTL)
        assert ok, reason
        tick += 1
    fail_hash = S.digest(bodies)
    kill_to_claim_ms = (t_resume_claim - t_kill) * 1000 if t_resume_claim else None

    print("[failover]")
    print("  baseline ran to tick %d, digest %s" % (base_digest[0], base_hash[:12]))
    print("  killed ownerB at ~tick %s (last durable commit before claim = tick %d)" % (killed_at_tick, resumed_from))
    print("  survivor claimed after lease expiry in %.1f ms (TTL=%d ms), resumed to tick %d"
          % (kill_to_claim_ms, TTL, TARGET))
    print("  resumed digest %s" % fail_hash[:12])
    bit_identical = (fail_hash == base_hash) and (base_digest[0] == TARGET)
    print("  VERDICT: %s (resumed == baseline, bit-identical = %s)" % ("PASS" if bit_identical else "FAIL", bit_identical))
    return "PASS" if bit_identical else "FAIL"

if __name__ == "__main__":
    db = fdb.open()
    cluster_file = os.environ["FDB_CLUSTER_FILE"]
    status_dir = os.environ.get("SPIKE_STATUS_DIR", "/tmp")
    which = sys.argv[1] if len(sys.argv) > 1 else "all"
    results = {}
    if which in ("all", "handoff"):  results["handoff"] = measure_handoff(db)
    if which in ("all", "merge"):    results["merge"] = measure_merge(db)
    if which in ("all", "failover"): results["failover"] = measure_failover(db, cluster_file, status_dir)
    print("\nSUMMARY:", results)
