#!/usr/bin/env python3
# Pure commit-path load: each transaction is ONE single-row write + commit, no reads and no
# client-side row batching (batching is a non-goal). Multi-process to dodge the GIL; explicit TLS.
# Prints achieved commits/s and latency percentiles so a ladder over P (and over cluster size)
# calibrates the commit ceiling and where performance_limited_by flips.
import fdb, os, time, random, struct, sys, multiprocessing as mp
API = 740
CF = os.environ.get("FDB_CLUSTER_FILE", "/etc/foundationdb/fdb.cluster")
KEYSPACE = int(os.environ.get("WEFT_N", "2000000"))   # wide, so writes rarely collide (isolate commit cost)
VAL = b"x" * 100
PFX = b"/c/"
VERIFY = os.environ.get("FDB_TLS_VERIFY_PEERS", "Check.Valid=1,Subject.OU=hidama-fdb-spike").encode()

def key(i): return PFX + struct.pack(">Q", i)

def _db():
    fdb.api_version(API)
    if os.path.exists("/etc/fdbtls/cert.pem"):
        fdb.options.set_tls_cert_path("/etc/fdbtls/cert.pem")
        fdb.options.set_tls_key_path("/etc/fdbtls/key.pem")
        fdb.options.set_tls_ca_path("/etc/fdbtls/ca.pem")
        fdb.options.set_tls_verify_peers(VERIFY)
    d = fdb.open(CF)
    d.options.set_transaction_timeout(10000); d.options.set_transaction_retry_limit(10)
    return d

def _child(seed, dur, q):
    d = _db(); rng = random.Random(seed); c = e = 0; lat = []; t0 = time.time()
    while time.time() - t0 < dur:
        ts = time.time()
        try:
            tr = d.create_transaction()
            tr[key(rng.randrange(KEYSPACE))] = VAL
            tr.commit().wait(); c += 1; lat.append((time.time() - ts) * 1000.0)
        except fdb.FDBError:
            e += 1
    q.put((c, e, lat))

def pct(a, p):
    if not a: return 0.0
    a = sorted(a); return a[int(round((p / 100.0) * (len(a) - 1)))]

def run(P, dur, seed):
    q = mp.Queue(); ps = [mp.Process(target=_child, args=(seed * 1000 + i, dur, q)) for i in range(P)]
    t0 = time.time()
    for p in ps: p.start()
    C = E = 0; L = []
    for _ in ps:
        c, e, lat = q.get(); C += c; E += e; L.extend(lat)
    for p in ps: p.join()
    el = time.time() - t0
    print("P=%d commits/s=%d p50=%.1f p90=%.1f p99=%.1f errfrac=%.3f" % (
        P, C / el, pct(L, 50), pct(L, 90), pct(L, 99), E / max(C + E, 1)))

if __name__ == "__main__":
    mp.set_start_method("spawn")
    run(int(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3]))
