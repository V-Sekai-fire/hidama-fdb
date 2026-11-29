/*
 * record_layer.c — the C ABI (record_layer.h) over the Lean `@[export]` core.
 *
 * Lean OUT to C: the rl_* ABI is implemented by driving the `rl_lean_*` symbols
 * emitted from CAbi.lean, which run the record-layer logic over FdbStorage. This
 * file owns the opaque handles and the Lean runtime bring-up, and does nothing with
 * FoundationDB directly — every operation goes through Lean.
 *
 * Memory / ownership. Input rl_bytes are copied into fresh Lean ByteArrays; `@[export]`
 * emits the OWNED calling convention (it ignores `@&`), so each such argument is CONSUMED
 * by the call — we hand over the +1 reference and must NOT decref it here. We decref only
 * the returned IO result. The value handed back by rl_get / rl_get_by_index is copied into
 * a per-txn buffer owned by the rl_txn and freed on the txn's next op / commit / reset /
 * close, so a read loop neither leaks nor double-frees. rl_db owns its db_prefix copy.
 */
#include <lean/lean.h>
#include "record_layer.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

/* Runtime bring-up entry points (declared by the runtime, not by lean.h). */
void lean_initialize_runtime_module(void);

/* The Lean-exported entry points (from CAbi.lean) and CAbi's module initializer. */
extern lean_object *initialize_CAbi(uint8_t builtin, lean_object *world);
extern lean_object *rl_lean_init(lean_object *w);
extern lean_object *rl_lean_open(lean_object *cluster_file, lean_object *w);
extern lean_object *rl_lean_close(size_t dbh, lean_object *w);
extern lean_object *rl_lean_txn_begin(size_t dbh, lean_object *w);
extern lean_object *rl_lean_txn_commit(size_t txnh, lean_object *w);
extern lean_object *rl_lean_txn_reset(size_t txnh, lean_object *w);
extern lean_object *rl_lean_txn_destroy(size_t txnh, lean_object *w);
extern lean_object *rl_lean_put(size_t txnh, lean_object *prefix, lean_object *relation,
                                lean_object *pk, lean_object *record, lean_object *w);
extern lean_object *rl_lean_get(size_t txnh, lean_object *prefix, lean_object *relation,
                                lean_object *pk, lean_object *w);
extern lean_object *rl_lean_get_by_index(size_t txnh, lean_object *prefix, lean_object *index,
                                         lean_object *key, lean_object *w);

struct rl_db { size_t h; uint8_t *prefix; size_t prefix_len; };
struct rl_txn { size_t h; rl_db *db; uint8_t *last_val; size_t last_len; };

/* --- Lean runtime + FDB client: brought up exactly once per process. --- */
static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static int g_init_err = 0;

static void rl_do_init(void) {
  lean_initialize_runtime_module();
  lean_object *r = initialize_CAbi(1 /* builtin */, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { g_init_err = 1; lean_dec(r); return; }
  lean_dec_ref(r);
  lean_io_mark_end_initialization();
  lean_init_task_manager(); /* runtime expects this before any Lean code runs */
  /* fs_init selects the API version and spins the network thread — once only. */
  lean_object *ir = rl_lean_init(lean_io_mk_world());
  if (lean_io_result_is_error(ir)) { g_init_err = 1; lean_dec(ir); return; }
  if (lean_unbox_uint32(lean_io_result_get_value(ir)) != 0) g_init_err = 1;
  lean_dec(ir);
}

/* A fresh owned ByteArray the Lean export will consume. */
static lean_object *mk_ba(const uint8_t *p, size_t n) {
  lean_object *ba = lean_alloc_sarray(1, n, n);
  if (n && p) memcpy(lean_sarray_cptr(ba), p, n);
  return ba;
}

static void free_last(rl_txn *t) {
  if (t->last_val) { free(t->last_val); t->last_val = NULL; }
  t->last_len = 0;
}

/* Map a raw fdb error word to an rl_status (the ABI's three named codes + default). */
static rl_status map_err(uint32_t e) {
  if (e == 0) return RL_OK;
  if (e == 1020) return RL_ERR_CONFLICT;
  if (e == 1021) return RL_ERR_COMMIT_UNKNOWN;
  return -(rl_status)e;
}

rl_status rl_open(const char *cluster_file, rl_bytes db_prefix, rl_db **out) {
  pthread_once(&g_once, rl_do_init);
  if (g_init_err) return RL_ERR_INTERNAL;
  lean_object *s = lean_mk_string(cluster_file); /* consumed by rl_lean_open */
  lean_object *r = rl_lean_open(s, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { lean_dec(r); return RL_ERR_INTERNAL; }
  lean_object *v = lean_io_result_get_value(r);
  uint32_t e = lean_unbox_uint32(lean_ctor_get(v, 0));
  size_t h = lean_unbox_usize(lean_ctor_get(v, 1));
  lean_dec(r);
  if (e != 0) return map_err(e);
  rl_db *db = (rl_db *)malloc(sizeof(*db));
  if (!db) return RL_ERR_INTERNAL;
  db->h = h;
  db->prefix_len = db_prefix.len;
  db->prefix = (uint8_t *)malloc(db_prefix.len ? db_prefix.len : 1);
  if (db_prefix.len) memcpy(db->prefix, db_prefix.data, db_prefix.len);
  *out = db;
  return RL_OK;
}

void rl_close(rl_db *db) {
  if (!db) return;
  lean_dec(rl_lean_close(db->h, lean_io_mk_world()));
  free(db->prefix);
  free(db);
}

rl_status rl_txn_begin(rl_db *db, rl_txn **out) {
  lean_object *r = rl_lean_txn_begin(db->h, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { lean_dec(r); return RL_ERR_INTERNAL; }
  lean_object *v = lean_io_result_get_value(r);
  uint32_t e = lean_unbox_uint32(lean_ctor_get(v, 0));
  size_t h = lean_unbox_usize(lean_ctor_get(v, 1));
  lean_dec(r);
  if (e != 0) return map_err(e);
  rl_txn *t = (rl_txn *)malloc(sizeof(*t));
  if (!t) return RL_ERR_INTERNAL;
  t->h = h; t->db = db; t->last_val = NULL; t->last_len = 0;
  *out = t;
  return RL_OK;
}

rl_status rl_txn_commit(rl_txn *txn) {
  free_last(txn);
  lean_object *r = rl_lean_txn_commit(txn->h, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { lean_dec(r); return RL_ERR_INTERNAL; }
  uint32_t e = lean_unbox_uint32(lean_io_result_get_value(r));
  lean_dec(r);
  return map_err(e);
}

void rl_txn_reset(rl_txn *txn) {
  free_last(txn);
  lean_dec(rl_lean_txn_reset(txn->h, lean_io_mk_world()));
}

void rl_txn_close(rl_txn *txn) {
  if (!txn) return;
  free_last(txn);
  lean_dec(rl_lean_txn_destroy(txn->h, lean_io_mk_world()));
  free(txn);
}

rl_status rl_put(rl_txn *txn, rl_bytes relation, rl_bytes pk, rl_bytes record) {
  free_last(txn);
  lean_object *pfx = mk_ba(txn->db->prefix, txn->db->prefix_len);
  lean_object *rel = mk_ba(relation.data, relation.len);
  lean_object *k = mk_ba(pk.data, pk.len);
  lean_object *rec = mk_ba(record.data, record.len);
  lean_object *r = rl_lean_put(txn->h, pfx, rel, k, rec, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { lean_dec(r); return RL_ERR_INTERNAL; }
  uint32_t e = lean_unbox_uint32(lean_io_result_get_value(r));
  lean_dec(r);
  return map_err(e);
}

/* Shared body for rl_get (primary) and rl_get_by_index (index subspace). */
static rl_status rl_get_impl(rl_txn *txn, rl_bytes sub, rl_bytes leaf, rl_bytes *out, int index) {
  free_last(txn);
  lean_object *pfx = mk_ba(txn->db->prefix, txn->db->prefix_len);
  lean_object *s = mk_ba(sub.data, sub.len);
  lean_object *l = mk_ba(leaf.data, leaf.len);
  lean_object *r = index ? rl_lean_get_by_index(txn->h, pfx, s, l, lean_io_mk_world())
                         : rl_lean_get(txn->h, pfx, s, l, lean_io_mk_world());
  if (lean_io_result_is_error(r)) { lean_dec(r); return RL_ERR_INTERNAL; }
  lean_object *v = lean_io_result_get_value(r);
  uint32_t e = lean_unbox_uint32(lean_ctor_get(v, 0));
  lean_object *inner = lean_ctor_get(v, 1);
  uint32_t present = lean_unbox_uint32(lean_ctor_get(inner, 0));
  lean_object *ba = lean_ctor_get(inner, 1);
  rl_status st;
  if (e != 0) {
    out->data = NULL; out->len = 0; st = map_err(e);
  } else if (!present) {
    out->data = NULL; out->len = 0; st = RL_ERR_NOTFOUND;
  } else {
    size_t n = lean_sarray_size(ba);
    txn->last_val = (uint8_t *)malloc(n ? n : 1);
    if (n) memcpy(txn->last_val, lean_sarray_cptr(ba), n);
    txn->last_len = n;
    out->data = txn->last_val; out->len = n; st = RL_OK;
  }
  lean_dec(r);
  return st;
}

rl_status rl_get(rl_txn *txn, rl_bytes relation, rl_bytes pk, rl_bytes *out) {
  return rl_get_impl(txn, relation, pk, out, 0);
}

rl_status rl_get_by_index(rl_txn *txn, rl_bytes index, rl_bytes key, rl_bytes *out_pk) {
  return rl_get_impl(txn, index, key, out_pk, 1);
}
