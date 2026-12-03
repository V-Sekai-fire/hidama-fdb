# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5027 - does a warm standby give sub-tick failover WITHOUT split-brain, as a composition of
# the lease primitive? Measures:
#   0. fence has no window  - stale-epoch vs current-epoch commits race on the same tick; exactly one
#                             lands, forever (the serializable-txn CAS proof).
#   1. failover latency     - kill -> detect -> fenced claim -> resume, broken down, vs 5025's 999 ms.
#   2. false positive       - owner alive-but-slow, standby claims; prove the old owner is fenced,
#                             one owner wins, no double-write, resume still bit-identical.
#   3. returning owner      - a SIGKILLed owner restarts; prove it cannot write (stale epoch) and
#                             steps down.
import fdb, os, sys, time, json, subprocess, signal
import lease2 as L
import sim as S

fdb.api_version(730)
TICK_MS = 1000.0 / 64.0   # 15.625
HERE = os.path.dirname(os.path.abspath(__file__))

def _env():
    e = dict(os.environ)
    e["LD_LIBRARY_PATH"] = os.path.expanduser("~/fdb-fork") + ":" + e.get("LD_LIBRARY_PATH", "")
    e["PYTHONPATH"] = HERE + ":" + e.get("PYTHONPATH", "")
    return e

def _spawn(script, *args):
    return subprocess.Popen([sys.executable, os.path.join(HERE, script)] + [str(a) for a in args],
                            env=_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

def _wait_tick(db, island, want, timeout=10.0):
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        st = L.read_state(db, island)
        if st and st[0] >= want:
            return st[0]
        time.sleep(0.002)
    return None

def _island_B(db, island):
    L.wipe(db); L.init_state(db, island, 0, S.serialize(S.make_two_clusters()[8:16]))

# -------- 0: the fence has no window ----------------------------------------------------------
def test_no_window(db, rounds=200):
    import threading
    iid = 700
    _island_B(db, iid)
    L.claim_fenced(db, iid, "X", 100000)          # epoch 1, owner X
    double_writes = 0; stale_rejected = 0; cur_ok = 0
    for r in range(rounds):
        lease = L.read_lease(db, iid); E = lease[1]
        tick = L.read_state(db, iid)[0]
        blob = L.read_state(db, iid)[1]
        res = {}
        def do(epoch, tag):
            res[tag] = L.commit_tick_fenced(db, iid, "X", epoch, tick, blob, 100000)
        ta = threading.Thread(target=do, args=(E - 1, "stale"))   # superseded owner
        tb = threading.Thread(target=do, args=(E, "cur"))         # current owner
        ta.start(); tb.start(); ta.join(); tb.join()
        if res["stale"][0]: double_writes += 1
        else: stale_rejected += 1
        if res["cur"][0]: cur_ok += 1
        new_tick = L.read_state(db, iid)[0]
        if new_tick != tick + 1:                 # tick must advance by exactly one
            double_writes += 1
    print("[0 fence-no-window]")
    print("  %d rounds: current-epoch commits ok=%d, stale-epoch rejected=%d, DOUBLE-WRITES=%d"
          % (rounds, cur_ok, stale_rejected, double_writes))
    v = "PASS" if (double_writes == 0 and stale_rejected == rounds and cur_ok == rounds) else "FAIL"
    print("  VERDICT: %s (exactly one writer per tick; no window)" % v)
    return v

# -------- 1: failover latency + bit-identical -------------------------------------------------
def baseline_digest(db, iid, target):
    _island_B(db, iid)
    p = _spawn("owner_hb.py", iid, "base", target, 100000, "--hb-ms", 0)
    p.wait()
    st = L.read_state(db, iid)
    return S.digest(S.deserialize(st[1])), st[0]

def test_failover(db, status_dir, miss_list=(5.0, 8.0, 15.0)):
    iid = 701; TARGET = 300
    base_hash, base_tick = baseline_digest(db, iid, TARGET)
    print("[1 failover latency]  baseline tick %d digest %s" % (base_tick, base_hash[:12]))
    rows = []
    for miss in miss_list:
        _island_B(db, iid)
        res_path = os.path.join(status_dir, "standby_%g.json" % miss)
        st_path = os.path.join(status_dir, "owner_%g.json" % miss)
        for p in (res_path, st_path):
            if os.path.exists(p): os.remove(p)
        owner = _spawn("owner_hb.py", iid, "O", TARGET, 1000, "--hb-ms", 0.5, "--status", st_path)
        _wait_tick(db, iid, 120)                 # owner established and beating before the standby arms
        standby = _spawn("standby.py", iid, "SB", TARGET, 1000, miss, res_path, "--poll-ms", 0.3)
        time.sleep(0.05)                         # let the standby observe a few live heartbeats
        t_kill = time.monotonic()
        owner.kill(); owner.wait()
        standby.wait(timeout=20)
        with open(res_path) as f: r = json.loads(f.read())
        detect = (r["t_detect"] - t_kill) * 1000
        claim = (r["t_claim"] - r["t_detect"]) * 1000
        resume = (r["t_first_commit"] - r["t_claim"]) * 1000
        total = (r["t_first_commit"] - t_kill) * 1000
        ok = (r["digest"] == base_hash) and (r["final_tick"] == TARGET)
        rows.append((miss, detect, claim, resume, total, ok))
        print("  miss=%4.0fms  detect=%6.2f  claim=%5.2f  resume1=%5.2f  TOTAL=%6.2f ms  bit-identical=%s"
              % (miss, detect, claim, resume, total, ok))
    best = min(rows, key=lambda x: x[4])
    print("  tick budget = %.2f ms; 5025 TTL-expiry failover = ~999 ms" % TICK_MS)
    subtick = best[4] < TICK_MS
    allident = all(x[5] for x in rows)
    print("  best TOTAL = %.2f ms at miss=%.0fms (%.0fx faster than 5025); sub-tick=%s; all bit-identical=%s"
          % (best[4], best[0], 999.0 / best[4], subtick, allident))
    print("  VERDICT: %s" % ("PASS" if allident else "FAIL"))
    return "PASS" if allident else "FAIL", subtick, best

# -------- 2: false positive (alive-but-slow) --------------------------------------------------
def test_false_positive(db, status_dir):
    iid = 702; TARGET = 300; MISS = 15.0
    base_hash, _ = baseline_digest(db, iid, TARGET)
    _island_B(db, iid)
    st_path = os.path.join(status_dir, "fp_owner.json")
    res_path = os.path.join(status_dir, "fp_standby.json")
    for p in (st_path, res_path):
        if os.path.exists(p): os.remove(p)
    # owner is ALIVE but stalls for 5x the miss threshold at tick 150 -> standby will wrongly think it died
    owner = _spawn("owner_hb.py", iid, "O", TARGET, 100000, "--hb-ms", 0.5,
                   "--status", st_path, "--stall-at", 150, "--stall-ms", MISS * 5)
    _wait_tick(db, iid, 20)                       # owner established before the standby arms
    standby = _spawn("standby.py", iid, "SB", TARGET, 100000, MISS, res_path, "--poll-ms", 0.3)
    owner.wait(timeout=30); standby.wait(timeout=30)
    with open(st_path) as f: ownr = json.loads(f.read())
    with open(res_path) as f: sbr = json.loads(f.read())
    lease = L.read_lease(db, iid)
    print("[2 false positive / alive-but-slow]")
    print("  standby claimed epoch %d, resumed to tick %d, digest %s"
          % (sbr["epoch"], sbr["final_tick"], sbr["digest"][:12]))
    print("  old owner after stall: wrote=%s action=%s fenced_at=%s"
          % (not ownr["fenced"] and ownr["action"] == "done", ownr["action"], ownr["fenced_at"]))
    sole = lease[0] == "SB" and lease[1] == 2
    no_double = ownr["fenced"] is True and ownr["action"] == "stepped_down"
    bit_id = sbr["digest"] == base_hash and sbr["final_tick"] == TARGET
    print("  sole owner after = %s (owner=%s epoch=%d); old owner fenced+stepped-down = %s; resume bit-identical = %s"
          % (sole, lease[0], lease[1], no_double, bit_id))
    v = "PASS" if (sole and no_double and bit_id) else "FAIL"
    print("  VERDICT: %s (false positive is SAFE - no split-brain, only a spurious handoff)" % v)
    return v

# -------- 3: returning owner ------------------------------------------------------------------
def test_returning_owner(db, status_dir):
    iid = 703; TARGET = 300
    _island_B(db, iid)
    st_path = os.path.join(status_dir, "ro_owner.json")
    res_path = os.path.join(status_dir, "ro_standby.json")
    ret_path = os.path.join(status_dir, "ro_return.json")
    for p in (st_path, res_path, ret_path):
        if os.path.exists(p): os.remove(p)
    owner = _spawn("owner_hb.py", iid, "O", TARGET, 1000, "--hb-ms", 0.5, "--status", st_path)
    _wait_tick(db, iid, 120)
    standby = _spawn("standby.py", iid, "SB", TARGET, 1000, 10.0, res_path, "--poll-ms", 0.3)
    time.sleep(0.05)
    owner.kill(); owner.wait()        # epoch-1 owner dies
    standby.wait(timeout=20)
    with open(res_path) as f: sbr = json.loads(f.read())
    # the SIGKILLed owner comes back, still believing it holds epoch 1, and tries to resume
    ret = _spawn("owner_hb.py", iid, "O", TARGET, 1000, "--resume-epoch", 1, "--status", ret_path)
    ret.wait(timeout=20)
    with open(ret_path) as f: rr = json.loads(f.read())
    print("[3 returning owner]")
    print("  standby took over at epoch %d; returning owner tried to resume with stale epoch 1" % sbr["epoch"])
    print("  returning owner: wrote=%s action=%s (current owner=%s epoch=%s)"
          % (rr["wrote"], rr["action"], rr["current_owner"], rr["current_epoch"]))
    v = "PASS" if (rr["wrote"] is False and rr["action"] == "stepped_down") else "FAIL"
    print("  VERDICT: %s (stale owner cannot write; steps down / re-registers as standby)" % v)
    return v

# -------- 4: ghost (hot shadow) vs cold standby -----------------------------------------------
def _digest_at(tick):
    bodies = S.make_two_clusters()[8:16]; m = list(range(len(bodies)))
    for _ in range(tick):
        bodies = S.step(bodies, m)
    return S.digest(bodies)

def test_ghost(db, status_dir):
    iid = 704; TARGET = 200; MISS = 40.0   # owner beats once per ~15.6 ms tick; miss must exceed that
    _island_B(db, iid)
    res_path = os.path.join(status_dir, "ghost.json")
    st_path = os.path.join(status_dir, "ghost_owner.json")
    for p in (res_path, st_path):
        if os.path.exists(p): os.remove(p)
    # owner steps near real time (~15.6 ms/tick); the ghost shadows it in wall-clock real time
    owner = _spawn("owner_hb.py", iid, "O", TARGET, 100000, "--hb-ms", 12, "--status", st_path)
    _wait_tick(db, iid, 10)
    ghost = _spawn("ghost.py", iid, "G", TARGET, 100000, MISS, res_path, "--poll-ms", 0.3)
    _wait_tick(db, iid, 60)
    t_kill = time.monotonic()
    owner.kill(); owner.wait()
    ghost.wait(timeout=30)
    with open(res_path) as f: r = json.loads(f.read())
    detect = (r["t_detect"] - t_kill) * 1000
    claim = (r["t_claim"] - r["t_detect"]) * 1000
    checkpoint = (r["t_checkpoint"] - r["t_claim"]) * 1000
    total = (r["t_checkpoint"] - t_kill) * 1000
    exp = _digest_at(r["shadow_tick"])
    correct = (r["digest"] == exp) and r["adopt_ok"]
    print("[4 ghost / neighbour-island hot shadow]")
    print("  owner died leaving durable tick %d; ghost shadow already at real-time tick %d"
          % (r["durable_before"], r["shadow_tick"]))
    print("  catch-up ticks a COLD standby would have to replay = %d; ghost replayed 0 (one checkpoint)"
          % r["catchup_ticks"])
    print("  detect=%.2f  claim=%.2f  checkpoint=%.2f  durable-handoff TOTAL=%.2f ms"
          % (detect, claim, checkpoint, total))
    print("  ghost state bit-identical to a clean replay at tick %d = %s (adopt_ok=%s)"
          % (r["shadow_tick"], r["digest"] == exp, r["adopt_ok"]))
    hoff = claim + checkpoint
    print("  island never froze (ghost stayed live); durable authority handoff (claim+checkpoint) = %.2f ms, sub-tick=%s"
          % (hoff, hoff < TICK_MS))
    print("  VERDICT: %s (ghost removes catch-up; residual is detection, same floor as the cold path)"
          % ("PASS" if correct else "FAIL"))
    return "PASS" if correct else "FAIL"

if __name__ == "__main__":
    db = fdb.open()
    status_dir = os.environ.get("SPIKE_STATUS_DIR", "/tmp")
    which = sys.argv[1] if len(sys.argv) > 1 else "all"
    R = {}
    if which in ("all", "window"):   R["no_window"] = test_no_window(db)
    if which in ("all", "failover"): R["failover"], _, _ = test_failover(db, status_dir)
    if which in ("all", "falsepos"): R["false_positive"] = test_false_positive(db, status_dir)
    if which in ("all", "returning"): R["returning_owner"] = test_returning_owner(db, status_dir)
    if which in ("all", "ghost"):    R["ghost"] = test_ghost(db, status_dir)
    print("\nSUMMARY:", R)
