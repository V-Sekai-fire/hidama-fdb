#!/usr/bin/env python3
# Spike 5014 — networked-physics authority load (the Oculus cube-sandbox on hidama).
#
# Players grab and throw cubes, and authority ricochets through collisions — but every ownership
# and authority change is a strict-serializable REBAC commit (the live analogue of
# spec/Hidama/Authority.lean's grabTxn/takeAuthorityTxn), so two players can never both hold a cube.
# A contested grab therefore yields exactly ONE commit; the rest see a read-conflict and fail. This
# driver drives that contention against a live FDB and measures grabs/takes/state-commits per second,
# the conflict fraction (the serialization firing), the denied fraction (the REBAC policy firing),
# and p99 — the physics-shaped load that calibrates Scaling.lean, vs 5012's synthetic value.
#
# Each action is ONE manual transaction with no auto-retry, so a conflict is observed, not hidden.
# Authority relations, keyed (zone,gid), mirror the ETNF relation tags of spec/Hidama: 9=holds
# (Authority.lean), 4=owner (=controls), 5=clock, 2=transform. (Byte-exact TupleCodec interop with
# the Lean keys is slice B; the contention semantics — the read-set that serializes — are faithful.)
import fdb, os, time, random, struct, sys, threading, multiprocessing as mp
API = 730
CF  = os.environ.get("FDB_CLUSTER_FILE", "/etc/foundationdb/fdb.cluster")
ZONES    = int(os.environ.get("MMO_ZONES", "64"))
CUBES    = int(os.environ.get("MMO_CUBES", "1024"))          # cubes per zone
HOT_FRAC = float(os.environ.get("MMO_HOT_FRAC", "0.02"))     # contested fraction (the avalanche target)
P_GRAB   = float(os.environ.get("A2_P_GRAB", "0.5"))         # action mix; remainder after take = state
P_TAKE   = float(os.environ.get("A2_P_TAKE", "0.2"))
SERVER = 0                                                   # reserved authority of an un-grabbed cube

def _k(tag, z, g): return bytes([tag]) + struct.pack(">II", z, g)
def hkey(z, g): return _k(9, z, g)
def okey(z, g): return _k(4, z, g)
def ckey(z, g): return _k(5, z, g)
def tkey(z, g): return _k(2, z, g)

# fdb returns a lazy Value proxy; the documented absence test is `== None` (not `is None`).
def _u32(v):  return None if v == None else struct.unpack(">I", bytes(v))[0]  # noqa: E711
def _u64(v):  return 0 if v == None else struct.unpack(">Q", bytes(v))[0]     # noqa: E711

def _db():
    fdb.api_version(API)
    d = fdb.open(CF)
    d.options.set_transaction_timeout(10000)
    d.options.set_transaction_retry_limit(0)   # we count conflicts ourselves; no hidden retries
    return d

def _pick_cube(rng, zone):
    hot = max(1, int(CUBES * HOT_FRAC))
    g = rng.randrange(hot) if rng.random() < 0.8 else rng.randrange(CUBES)
    return zone, g

# Each returns "ok" (writes staged, caller commits), or "denied" (REBAC policy refuses; no write).
def _grab(tr, z, g, me):
    holder = _u32(tr[hkey(z, g)].wait())          # tracked read → serializes concurrent grabs
    _ = _u32(tr[okey(z, g)].wait())
    clk = _u64(tr[ckey(z, g)].wait())
    if holder is not None and holder != me:        # blockedBy: held by another
        return "denied"
    tr[hkey(z, g)] = struct.pack(">I", me)
    tr[okey(z, g)] = struct.pack(">I", me)         # a grab takes controls too
    tr[ckey(z, g)] = struct.pack(">Q", clk + 1)
    return "ok"

def _take(tr, z, g, me):
    holder = _u32(tr[hkey(z, g)].wait())           # read holds → a concurrent grab conflicts this take
    _ = _u32(tr[okey(z, g)].wait())
    clk = _u64(tr[ckey(z, g)].wait())
    if holder is not None and holder != me:        # cannot steal authority of a held cube
        return "denied"
    tr[okey(z, g)] = struct.pack(">I", me)         # controls only; holds untouched
    tr[ckey(z, g)] = struct.pack(">Q", clk + 1)
    return "ok"

def _state(tr, z, g, me):
    owner = _u32(tr[okey(z, g)].wait())
    clk = _u64(tr[ckey(z, g)].wait())
    if (owner if owner is not None else SERVER) != me:   # only the controller commits state
        return "denied"
    tr[tkey(z, g)] = struct.pack(">iii", me % 1000, (clk % 1000), 1)  # stand-in pos/vel/accel bytes
    tr[ckey(z, g)] = struct.pack(">Q", clk + 1)
    return "ok"

def _attempt(db, rng, zone, me, st):
    z, g = _pick_cube(rng, zone)
    r = rng.random()
    act = _grab if r < P_GRAB else (_take if r < P_GRAB + P_TAKE else _state)
    ts = time.time()
    tr = db.create_transaction()
    try:
        outcome = act(tr, z, g, me)
        if outcome == "denied":
            st[3] += 1                               # denied (policy)
            return
        tr.commit().wait()
        st[0] += 1; st[4].append((time.time() - ts) * 1000.0)   # committed
    except fdb.FDBError:
        st[1] += 1                                   # conflict (serialization fired)

def _worker(seed, dur, nthreads, q):
    db = _db(); stats = [0, 0, 0, 0, []]; lock = threading.Lock(); stop = time.time() + dur
    def run(tid):
        rng = random.Random(seed * 10007 + tid)
        zone = rng.randrange(ZONES)
        me = 1 + rng.randrange(1 << 28)              # a non-zero player id (0 = SERVER)
        local = [0, 0, 0, 0, []]
        while time.time() < stop: _attempt(db, rng, zone, me, local)
        with lock:
            for i in range(4): stats[i] += local[i]
            stats[4].extend(local[4])
    ths = [threading.Thread(target=run, args=(t,)) for t in range(nthreads)]
    for t in ths: t.start()
    for t in ths: t.join()
    q.put(tuple(stats))

def pct(a, p):
    if not a: return 0.0
    a = sorted(a); return a[int(round((p / 100.0) * (len(a) - 1)))]

def main(procs, threads, dur, seed):
    q = mp.Queue(); ps = [mp.Process(target=_worker, args=(seed * 131 + i, dur, threads, q)) for i in range(procs)]
    t0 = time.time()
    for p in ps: p.start()
    C = X = D = 0; L = []
    for _ in ps:
        c, x, _unused, d, lat = q.get(); C += c; X += x; D += d; L.extend(lat)
    for p in ps: p.join()
    el = time.time() - t0; players = procs * threads
    print("players=%d committed/s=%d conflict_frac=%.3f denied_frac=%.3f p50=%.1f p90=%.1f p99=%.1f  "
          "fork_count=0 (structural: holds is one serializable key)" % (
          players, C / el, X / max(C + X, 1), D / max(C + X + D, 1),
          pct(L, 50), pct(L, 90), pct(L, 99)))

if __name__ == "__main__":
    mp.set_start_method("spawn")
    main(int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]))
