#!/usr/bin/env python3
# Simulated VR players on a player network — the MMORPG-shaped client for the commit spike.
# Each thread is one player with a home zone (zones are hotspot-skewed). A durable transaction is an
# AUTHORITATIVE state update: read the player's REBAC/ownership tuple, read K nearby players'
# entities (interest set), write the player's own entity, and occasionally touch the zone's shared
# object (the write-write conflict source). Most 64 Hz movement would go over the relay, not here —
# COMMIT_HZ gates how often a player commits durably (0 = flat out, to find the ceiling).
# Concurrency = PROCS × THREADS virtual players; threads give in-flight overlap (GIL frees on wait()).
import fdb, os, time, random, struct, sys, threading, multiprocessing as mp
API = 740
CF = os.environ.get("FDB_CLUSTER_FILE", "/etc/foundationdb/fdb.cluster")
ZONES      = int(os.environ.get("MMO_ZONES", "256"))
PER_ZONE   = int(os.environ.get("MMO_PER_ZONE", "4096"))     # entity slots per zone
INTEREST   = int(os.environ.get("MMO_INTEREST", "9"))        # nearby players read per commit
P_SHARED   = float(os.environ.get("MMO_P_SHARED", "0.05"))   # chance a commit also writes the zone object
COMMIT_HZ  = float(os.environ.get("MMO_COMMIT_HZ", "0"))     # durable commits/s per player; 0 = flat out
HOT_FRAC   = float(os.environ.get("MMO_HOT_FRAC", "0.2"))    # this fraction of zones draws (1-HOT_FRAC) of players
VAL = b"p" * 100
VERIFY = os.environ.get("FDB_TLS_VERIFY_PEERS", "Check.Valid=1,Subject.OU=hidama-fdb-spike").encode()

def ekey(z, e): return b"/e/" + struct.pack(">HI", z, e)   # contiguous per zone → realistic hot shard
def akey(z, e): return b"/auth/" + struct.pack(">HI", z, e)
def zkey(z):    return b"/zc/" + struct.pack(">H", z)

def _db():
    fdb.api_version(API)
    if os.path.exists("/etc/fdbtls/cert.pem"):
        fdb.options.set_tls_cert_path("/etc/fdbtls/cert.pem"); fdb.options.set_tls_key_path("/etc/fdbtls/key.pem")
        fdb.options.set_tls_ca_path("/etc/fdbtls/ca.pem"); fdb.options.set_tls_verify_peers(VERIFY)
    d = fdb.open(CF); d.options.set_transaction_timeout(10000); d.options.set_transaction_retry_limit(10)
    return d

def _pick_zone(rng):
    hot = max(1, int(ZONES * HOT_FRAC))
    return rng.randrange(hot) if rng.random() < 0.8 else rng.randrange(ZONES)

def _player(db, rng, zone, me, stats):
    period = (1.0 / COMMIT_HZ) if COMMIT_HZ > 0 else 0.0
    ts = time.time()
    try:
        tr = db.create_transaction()
        tr[akey(zone, me)].wait()                                  # REBAC/ownership read
        for _ in range(INTEREST):                                   # interest set: nearby players
            tr[ekey(zone, rng.randrange(PER_ZONE))].wait()
        tr[ekey(zone, me)] = VAL                                    # my authoritative state
        if rng.random() < P_SHARED: tr[zkey(zone)] = struct.pack(">Q", rng.getrandbits(63))
        tr.commit().wait()
        stats[0] += 1; stats[2].append((time.time() - ts) * 1000.0)
    except fdb.FDBError:
        stats[1] += 1
    if period: time.sleep(max(0.0, period - (time.time() - ts)))

def _worker(seed, dur, nthreads, q):
    db = _db(); stats = [0, 0, []]; lock = threading.Lock(); stop = time.time() + dur
    def run(tid):
        rng = random.Random(seed * 10007 + tid); zone = _pick_zone(rng); me = rng.randrange(PER_ZONE)
        local = [0, 0, []]
        while time.time() < stop: _player(db, rng, zone, me, local)
        with lock: stats[0] += local[0]; stats[1] += local[1]; stats[2].extend(local[2])
    ths = [threading.Thread(target=run, args=(t,)) for t in range(nthreads)]
    for t in ths: t.start()
    for t in ths: t.join()
    q.put((stats[0], stats[1], stats[2]))

def pct(a, p):
    if not a: return 0.0
    a = sorted(a); return a[int(round((p / 100.0) * (len(a) - 1)))]

def main(procs, threads, dur, seed):
    q = mp.Queue(); ps = [mp.Process(target=_worker, args=(seed * 131 + i, dur, threads, q)) for i in range(procs)]
    t0 = time.time()
    for p in ps: p.start()
    C = E = 0; L = []
    for _ in ps: c, e, lat = q.get(); C += c; E += e; L.extend(lat)
    for p in ps: p.join()
    el = time.time() - t0; players = procs * threads
    print("players=%d commits/s=%d p50=%.1f p90=%.1f p99=%.1f retry_frac=%.3f" % (
        players, C / el, pct(L, 50), pct(L, 90), pct(L, 99), E / max(C + E, 1)))

if __name__ == "__main__":
    mp.set_start_method("spawn")
    main(int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]))
