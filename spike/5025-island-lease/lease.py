# SPDX-FileCopyrightText: 2026 K. S. Ernest (iFire) Lee <fire@users.noreply.github.com>
# SPDX-License-Identifier: MIT
#
# Spike 5025 - the irreducible primitive: an FDB island-lease.
#   ("island_lease", island_id) -> (owner, expiry_ms)
# claim / renew / transfer / release are single serializable FDB transactions; FDB's commit IS the
# agreement (no Paxos/Raft of our own). Per-island state + committed tick live under
#   ("island_state", island_id) -> (tick:u64, serialized bodies)
# Mutual exclusion + no-double-apply = every step commit is gated in ONE txn: hold the lease AND
# compare-and-set tick == prev+1. That single invariant is what makes failover bit-identical.
import fdb, struct, time

fdb.api_version(730)

PFX_LEASE = b"\x01L"     # lease subspace
PFX_STATE = b"\x02S"     # state subspace

def _now_ms():
    return int(time.time() * 1000)

def lkey(island_id):
    return PFX_LEASE + struct.pack(">I", island_id)

def skey(island_id):
    return PFX_STATE + struct.pack(">I", island_id)

def _pack_lease(owner, expiry_ms):
    return owner.encode() + b"\x00" + struct.pack(">Q", expiry_ms)

def _unpack_lease(v):
    if v == None:  # noqa: E711  (fdb Value absence test)
        return None
    raw = bytes(v)
    i = raw.index(b"\x00")
    return raw[:i].decode(), struct.unpack(">Q", raw[i + 1:])[0]

def read_lease(db, island_id):
    @fdb.transactional
    def _t(tr):
        return _unpack_lease(tr[lkey(island_id)].wait())
    return _t(db)

def claim(db, island_id, me, ttl_ms):
    # Claim island_id iff free or expired. Returns (ok, owner_now). Serializable: concurrent
    # claims conflict on the lease key, so exactly one wins.
    @fdb.transactional
    def _t(tr):
        cur = _unpack_lease(tr[lkey(island_id)].wait())
        now = _now_ms()
        if cur is not None and cur[0] != me and cur[1] > now:
            return (False, cur[0])           # held by a live owner
        tr[lkey(island_id)] = _pack_lease(me, now + ttl_ms)
        return (True, me)
    return _t(db)

def renew(db, island_id, me, ttl_ms):
    @fdb.transactional
    def _t(tr):
        cur = _unpack_lease(tr[lkey(island_id)].wait())
        if cur is None or cur[0] != me:
            return False                     # lost the lease (someone took over)
        tr[lkey(island_id)] = _pack_lease(me, _now_ms() + ttl_ms)
        return True
    return _t(db)

def transfer(db, island_id, frm, to, ttl_ms):
    # Hand an island from frm to to in one txn (the merge path: one node takes both islands).
    @fdb.transactional
    def _t(tr):
        cur = _unpack_lease(tr[lkey(island_id)].wait())
        if cur is None or cur[0] != frm:
            return False
        tr[lkey(island_id)] = _pack_lease(to, _now_ms() + ttl_ms)
        return True
    return _t(db)

def release(db, island_id, me):
    @fdb.transactional
    def _t(tr):
        cur = _unpack_lease(tr[lkey(island_id)].wait())
        if cur is not None and cur[0] == me:
            del tr[lkey(island_id)]
    return _t(db)

def read_state(db, island_id):
    @fdb.transactional
    def _t(tr):
        v = tr[skey(island_id)].wait()
        if v == None:  # noqa: E711
            return None
        raw = bytes(v)
        tick = struct.unpack(">Q", raw[:8])[0]
        return tick, raw[8:]
    return _t(db)

def init_state(db, island_id, tick, blob):
    @fdb.transactional
    def _t(tr):
        tr[skey(island_id)] = struct.pack(">Q", tick) + blob
    return _t(db)

def commit_tick(db, island_id, me, prev_tick, new_blob, ttl_ms):
    # The gated per-tick commit. In ONE txn: verify we still hold the lease, CAS the committed
    # tick (== prev_tick -> prev_tick+1), write new state, renew. Returns (ok, reason).
    @fdb.transactional
    def _t(tr):
        cur = _unpack_lease(tr[lkey(island_id)].wait())
        if cur is None or cur[0] != me:
            return (False, "lost_lease")
        v = tr[skey(island_id)].wait()
        cur_tick = struct.unpack(">Q", bytes(v)[:8])[0] if v != None else 0  # noqa: E711
        if cur_tick != prev_tick:
            return (False, "stale_tick:%d!=%d" % (cur_tick, prev_tick))
        tr[skey(island_id)] = struct.pack(">Q", prev_tick + 1) + new_blob
        tr[lkey(island_id)] = _pack_lease(me, _now_ms() + ttl_ms)
        return (True, "")
    return _t(db)
