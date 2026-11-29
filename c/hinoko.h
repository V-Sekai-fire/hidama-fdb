/*
 * record_layer.h — the stable C ABI for record-fdb (librecordfdb).
 *
 * Exported from the Lean core via @[export]. Lets C/C++ hosts embed the store directly and lets
 * other languages bind to it. Opaque handles; all state lives in FoundationDB. Skeleton for M1.
 */
#ifndef RECORD_LAYER_H
#define RECORD_LAYER_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t rl_status; /* 0 = ok; <0 = error (see rl_err_* ); 1020/1021 surfaced from FDB */

#define RL_OK 0
#define RL_ERR_NOTFOUND (-1)
#define RL_ERR_INTERNAL (-2)           /* a Lean-side IO error crossed the ABI */
#define RL_ERR_CONFLICT (-1020)        /* FDB not_committed — retry */
#define RL_ERR_COMMIT_UNKNOWN (-1021)  /* FDB commit_unknown_result — needs idempotent retry */
/* Any other FDB error surfaces as the negated fdb error code, e.g. -1007, -1031. */

typedef struct rl_db rl_db;     /* a connection to one logical database (a subspace) */
typedef struct rl_txn rl_txn;   /* one FDB transaction (strictly serializable) */

typedef struct { const uint8_t *data; size_t len; } rl_bytes;

/* Lifecycle. cluster_file is the FDB cluster file path; db_prefix selects the logical database. */
rl_status rl_open(const char *cluster_file, rl_bytes db_prefix, rl_db **out);
void      rl_close(rl_db *db);

/* Transactions. A commit is strictly serializable and durable on return. A txn may be
 * reset and reused after commit; rl_txn_close frees it (begin owns, caller closes). */
rl_status rl_txn_begin(rl_db *db, rl_txn **out);
rl_status rl_txn_commit(rl_txn *txn);   /* may return RL_ERR_CONFLICT / RL_ERR_COMMIT_UNKNOWN */
void      rl_txn_reset(rl_txn *txn);
void      rl_txn_close(rl_txn *txn);

/* Record ops within a transaction. Secondary indexes are maintained in the same txn.
 *
 * Ownership of rl_bytes:
 *  - Input rl_bytes (relation/pk/record/index/key/db_prefix) are BORROWED by the call:
 *    the caller owns and frees them; the ABI copies what it needs before returning.
 *  - The rl_bytes written to *out / *out_pk is BORROWED FROM THE TXN: it is owned by
 *    `txn`, stays valid only until the next op / commit / reset / close on that txn,
 *    and the caller must NOT free it (copy it out if it must outlive the next op).
 *    This mirrors FDB's own get-buffer lifetime, so a read loop neither leaks nor
 *    double-frees. */
rl_status rl_put(rl_txn *txn, rl_bytes relation, rl_bytes pk, rl_bytes record);
rl_status rl_get(rl_txn *txn, rl_bytes relation, rl_bytes pk, rl_bytes *out /* borrowed */);
rl_status rl_get_by_index(rl_txn *txn, rl_bytes index, rl_bytes key,
                          rl_bytes *out_pk /* borrowed */);

#ifdef __cplusplus
}
#endif

#endif /* RECORD_LAYER_H */
