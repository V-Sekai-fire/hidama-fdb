/*
 * fdb_shim.h — thin C over libfdb_c, called from Lean via @[extern] (C into Lean).
 *
 * The FDB-shaped Storage port's production adapter. Blocking wrappers first; futures/parallelism
 * added as the efficiency work lands. FDB API version 730 (7.3). Skeleton for M1.
 */
#ifndef FDB_SHIM_H
#define FDB_SHIM_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t fs_err; /* mirrors fdb error codes; 0 = ok */

/* Process-wide: select API version, set up the network, run the network thread. */
fs_err fs_init(void);

typedef struct fs_db fs_db;
typedef struct fs_txn fs_txn;

fs_err fs_open(const char *cluster_file, fs_db **out);
void   fs_close(fs_db *db);

fs_err fs_txn_begin(fs_db *db, fs_txn **out);
fs_err fs_txn_commit(fs_txn *txn);
void   fs_txn_reset(fs_txn *txn);
void   fs_txn_destroy(fs_txn *txn);

/* get returns a borrowed pointer valid until the next op / commit on this txn. */
fs_err fs_get(fs_txn *txn, const uint8_t *key, int klen,
              const uint8_t **val, int *vlen, int *present);
fs_err fs_set(fs_txn *txn, const uint8_t *key, int klen, const uint8_t *val, int vlen);
fs_err fs_clear(fs_txn *txn, const uint8_t *key, int klen);

/* atomic_add: server-side conflict-free mutation (hot aggregates). */
fs_err fs_atomic_add(fs_txn *txn, const uint8_t *key, int klen, const uint8_t *delta, int dlen);

#ifdef __cplusplus
}
#endif

#endif /* FDB_SHIM_H */
