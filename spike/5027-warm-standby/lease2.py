# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5027 - the island-lease from 5025, plus the two things a warm standby needs:
#   * a monotonic EPOCH on the lease (the split-brain fence), and
#   * a HEARTBEAT key the owner beats and the standby watches.
# Keys:
#   L(island) lease     -> (owner, epoch:u64, expiry_ms:u64)
#   H(island) heartbeat -> (owner, epoch:u64, seq:u64, wall_ms:u64)
#   S(island) state     -> (tick:u64, bodies)
# THE CRUX: every owner write (commit_tick_fenced, beat) verifies (owner==me AND epoch==my_epoch)
# in the SAME serializable FDB transaction as the write. There is therefore no window in which a
# superseded owner and the new owner can both write - FDB's serializability closes it for free.
import fdb, struct, time

fdb.api_version(730)
PFX_L = b"\x01L"; PFX_H = b"\x01H"; PFX_S = b"\x02S"

def _now_ms(): return int(time.time() * 1000)
def lkey(i): return PFX_L + struct.pack(">I", i)
def hkey(i): return PFX_H + struct.pack(">I", i)
def skey(i): return PFX_S + struct.pack(">I", i)

def _pack(owner, *nums): return owner.encode() + b"\x00" + struct.pack(">%dQ" % len(nums), *nums)
def _unpack(v, n):
    if v == None:  # noqa: E711
        return None
    raw = bytes(v); i = raw.index(b"\x00")
    return (raw[:i].decode(),) + struct.unpack(">%dQ" % n, raw[i + 1:i + 1 + 8 * n])

def read_lease(db, i):
    @fdb.transactional
    def _t(tr): return _unpack(tr[lkey(i)].wait(), 2)   # (owner, epoch, expiry)
    return _t(db)

def read_hb(db, i):
    @fdb.transactional
    def _t(tr): return _unpack(tr[hkey(i)].wait(), 3)   # (owner, epoch, seq, wall_ms)
    return _t(db)

def read_state(db, i):
    @fdb.transactional
    def _t(tr):
        v = tr[skey(i)].wait()
        if v == None:  # noqa: E711
            return None
        raw = bytes(v); return (struct.unpack(">Q", raw[:8])[0], raw[8:])
    return _t(db)

def init_state(db, i, tick, blob):
    @fdb.transactional
    def _t(tr): tr[skey(i)] = struct.pack(">Q", tick) + blob
    return _t(db)

def claim_fenced(db, i, me, ttl_ms):
    # Standby takeover: bump the epoch (the fence) and load the durable state - ONE round-trip.
    # Only ever called by a watcher that has decided the current owner is dead.
    @fdb.transactional
    def _t(tr):
        cur = _unpack(tr[lkey(i)].wait(), 2)
        new_epoch = (cur[1] + 1) if cur is not None else 1
        now = _now_ms()
        tr[lkey(i)] = _pack(me, new_epoch, now + ttl_ms)
        tr[hkey(i)] = _pack(me, new_epoch, 0, now)
        sv = tr[skey(i)].wait()
        tick = struct.unpack(">Q", bytes(sv)[:8])[0] if sv != None else 0  # noqa: E711
        blob = bytes(sv)[8:] if sv != None else b""                        # noqa: E711
        return (new_epoch, tick, blob)
    return _t(db)

def commit_tick_fenced(db, i, me, my_epoch, prev_tick, blob, ttl_ms):
    # The fenced per-tick commit. Rejected (nothing written) if we no longer hold the current epoch.
    @fdb.transactional
    def _t(tr):
        cur = _unpack(tr[lkey(i)].wait(), 2)
        if cur is None or cur[0] != me or cur[1] != my_epoch:
            return (False, "fenced", (cur[1] if cur else -1))
        sv = tr[skey(i)].wait()
        cur_tick = struct.unpack(">Q", bytes(sv)[:8])[0] if sv != None else 0  # noqa: E711
        if cur_tick != prev_tick:
            return (False, "stale_tick:%d!=%d" % (cur_tick, prev_tick), cur[1])
        now = _now_ms()
        tr[skey(i)] = struct.pack(">Q", prev_tick + 1) + blob
        tr[hkey(i)] = _pack(me, my_epoch, prev_tick + 1, now)
        tr[lkey(i)] = _pack(me, my_epoch, now + ttl_ms)
        return (True, "", cur[1])
    return _t(db)

def adopt_checkpoint(db, i, me, my_epoch, tick, blob, ttl_ms):
    # A ghost (hot shadow) that already holds the current real-time state jumps the durable tick
    # straight to `tick` in ONE fenced txn - no per-tick CAS replay of the gap. Safe because the
    # epoch fence makes us the sole writer; the deterministic sim guarantees `blob` at `tick` is
    # exactly what the chain of per-tick commits would have produced.
    @fdb.transactional
    def _t(tr):
        cur = _unpack(tr[lkey(i)].wait(), 2)
        if cur is None or cur[0] != me or cur[1] != my_epoch:
            return (False, "fenced")
        now = _now_ms()
        tr[skey(i)] = struct.pack(">Q", tick) + blob
        tr[hkey(i)] = _pack(me, my_epoch, tick, now)
        tr[lkey(i)] = _pack(me, my_epoch, now + ttl_ms)
        return (True, "")
    return _t(db)

def beat(db, i, me, my_epoch, ttl_ms):
    # Lightweight liveness beat, decoupled from a sim step. Fenced like a commit.
    @fdb.transactional
    def _t(tr):
        cur = _unpack(tr[lkey(i)].wait(), 2)
        if cur is None or cur[0] != me or cur[1] != my_epoch:
            return (False, cur[1] if cur else -1)
        now = _now_ms()
        h = _unpack(tr[hkey(i)].wait(), 3)
        seq = (h[2] + 1) if (h and h[0] == me) else 1
        tr[hkey(i)] = _pack(me, my_epoch, seq, now)
        tr[lkey(i)] = _pack(me, my_epoch, now + ttl_ms)
        return (True, my_epoch)
    return _t(db)

def wipe(db):
    @fdb.transactional
    def _t(tr): tr.clear_range(b"\x01", b"\x03")
    return _t(db)
