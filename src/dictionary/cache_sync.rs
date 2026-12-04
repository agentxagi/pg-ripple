//! Keeping the encode and decode caches honest when dictionary rows are deleted (FB-0510).
//!
//! `vacuum_dictionary()` and `erase_subject()` delete dictionary rows.  A cache that still
//! holds the term of a deleted row hands its id to the next insert of the same term, and the
//! triple stored with it points at a row that is gone: it decodes as an empty term and the
//! insert raises no error.  Three caches hold terms: the shared-memory encode cache, which
//! the backend that deletes can empty; the encode and decode caches of the backend that
//! deletes, which it can empty too; and the same two caches in every other backend, which
//! it cannot reach.  Those compare a generation counter in shared memory, bumped when the
//! deleting transaction commits, with the one they were filled under, and drop what they
//! hold when it moved.  The counter exists only with `shared_preload_libraries`, like the
//! shared cache; without it only the deleting backend drops its caches.

use std::cell::Cell;

use super::{DECODE_CACHE, ENCODE_CACHE};

thread_local! {
    /// The transaction deleted dictionary rows: the caches must forget what they hold when
    /// it commits.
    static ROWS_DELETED: Cell<bool> = const { Cell::new(false) };
    /// Generation of the dictionary's committed deletions the local caches were filled under.
    static SEEN_GENERATION: Cell<u64> = const { Cell::new(0) };
}

/// Drop the local caches when another transaction has deleted dictionary rows since they
/// were filled.  One atomic read.
pub(super) fn sync_generation() {
    let generation = crate::shmem::dict_generation();
    SEEN_GENERATION.with(|seen| {
        if seen.get() != generation {
            ENCODE_CACHE.with(|c| c.borrow_mut().clear());
            DECODE_CACHE.with(|c| c.borrow_mut().clear());
            seen.set(generation);
        }
    });
}

/// This backend and the shared-memory cache forget every cached term.
fn forget_cached_terms() {
    crate::shmem::encode_cache_clear_all();
    ENCODE_CACHE.with(|c| c.borrow_mut().clear());
    DECODE_CACHE.with(|c| c.borrow_mut().clear());
}

/// The transaction has just deleted dictionary rows.  The caches drop their terms now, for
/// the rest of this transaction, and again when it commits, which is when the other
/// backends see the rows gone: until then they may still cache the deleted terms.
pub(crate) fn note_rows_deleted() {
    ROWS_DELETED.with(|f| f.set(true));
    forget_cached_terms();
}

/// A transaction committed.  If it deleted dictionary rows, the caches drop their terms
/// again and every other backend is told to drop its own.
pub(super) fn after_commit() {
    if ROWS_DELETED.with(|f| f.replace(false)) {
        forget_cached_terms();
        crate::shmem::bump_dict_generation();
        SEEN_GENERATION.with(|seen| seen.set(crate::shmem::dict_generation()));
    }
}

/// A transaction rolled back: a deletion it made leaves the rows where they were.
pub(super) fn after_abort() {
    ROWS_DELETED.with(|f| f.set(false));
}

// ─── Rollback and commit of the transaction that filled the caches ────────────

/// Clear both the encode and decode thread-local caches.
///
/// Called on transaction abort (XACT_EVENT_ABORT, XACT_EVENT_PARALLEL_ABORT)
/// to ensure rolled-back dictionary entries do not leak into future transactions.
/// This is critical for correctness: if a transaction is rolled back, any
/// dictionary IDs inserted during that transaction should not be served by
/// the cache in subsequent encode calls, as the dictionary rows themselves
/// have been rolled back (v0.22.0 critical fix C-2).
///
/// v0.42.0: Also evicts entries from the shared-memory encode cache so that
/// stale hash→id mappings do not leak across transaction boundaries.  Any
/// IRI/literal encoded during a rolled-back transaction would otherwise remain
/// in shmem, causing subsequent transactions to skip the SPI INSERT (shmem
/// hit) and store VP triples with non-existent dictionary IDs.
pub(crate) fn clear_caches() {
    after_abort();
    // Evict shmem entries that were inserted in this (now-aborting) transaction.
    super::TX_SHMEM_INSERTS.with(|v| {
        for &(_subid, hash128) in v.borrow().iter() {
            crate::shmem::encode_cache_evict(hash128);
        }
        v.borrow_mut().clear();
    });
    ENCODE_CACHE.with(|c| {
        c.borrow_mut().clear();
    });
    DECODE_CACHE.with(|c| {
        c.borrow_mut().clear();
    });
}

/// Anota que este termo acabou de entrar no cache de memória compartilhada,
/// junto com a subtransação corrente, para poder ser desfeito no rollback certo.
pub(super) fn track_shmem_insert(hash128: u128) {
    // SAFETY: encode só é chamado dentro de uma transação, onde
    // GetCurrentSubTransactionId() é válido; a função não aloca nem faz SPI.
    let subid = unsafe { pgrx::pg_sys::GetCurrentSubTransactionId() };
    super::TX_SHMEM_INSERTS.with(|v| v.borrow_mut().push((subid, hash128)));
}

/// Desfaz no cache compartilhado o que a subtransação `my_subid` internou.
///
/// DICT-SUBXACT-02: chamado em `SUBXACT_EVENT_ABORT_SUB`. O corte é
/// `subid >= my_subid` porque `SubTransactionId` cresce dentro da transação:
/// qualquer subtransação aberta depois desta já morreu junto com ela.
pub(crate) fn subxact_abort(my_subid: u32) {
    super::TX_SHMEM_INSERTS.with(|v| {
        let mut lista = v.borrow_mut();
        lista.retain(|&(subid, hash128)| {
            if subid >= my_subid {
                crate::shmem::encode_cache_evict(hash128);
                false
            } else {
                true
            }
        });
    });
}

/// Passa para a subtransação pai o que a subtransação `my_subid` internou.
///
/// Sem isso, um `SAVEPOINT` bem-sucedido dentro de uma transação que depois
/// aborta deixaria os termos daquele savepoint sem ninguém para desfazê-los —
/// o mesmo fantasma, um nível acima.
pub(crate) fn subxact_commit(my_subid: u32, parent_subid: u32) {
    super::TX_SHMEM_INSERTS.with(|v| {
        for entrada in v.borrow_mut().iter_mut() {
            if entrada.0 >= my_subid {
                entrada.0 = parent_subid;
            }
        }
    });
}

/// Clear per-backend decode cache on subtransaction abort.
///
/// DICT-SUBXACT-01 (v0.81.0): if a subtransaction encoded a new IRI and then
/// aborted, the LRU decode cache retains the (now-invalid) id→string mapping.
/// This function is called from the SubXactCallback on SUBXACT_EVENT_ABORT_SUB
/// to purge those stale entries.
pub(crate) fn invalidate_decode_cache() {
    DECODE_CACHE.with(|c| c.borrow_mut().clear());
    // Also clear encode cache to prevent encode → decode inconsistency within
    // the same backend after a subtransaction abort.
    ENCODE_CACHE.with(|c| c.borrow_mut().clear());
}

/// Clear the per-transaction shmem-insert tracking list after a successful
/// commit.  The shmem entries themselves are correct (their dictionary rows
/// were committed), so we only need to drop the tracking list — no eviction.
pub(crate) fn commit_cleanup() {
    super::TX_SHMEM_INSERTS.with(|v| v.borrow_mut().clear());
    after_commit();
}
