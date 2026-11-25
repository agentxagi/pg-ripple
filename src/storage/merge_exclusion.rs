//! Mutual exclusion between `compact()` and the merge worker's cycle (item 1 of
//! `docs/valorbrain/PENDENCIAS.md`).  Extracted from `merge.rs` (Q13-04, 1,000-line gate).

use pgrx::datum::DatumWithOid;
use pgrx::prelude::*;

/// Advisory-lock key pair (two-int form, a key space apart from the bigint keys
/// of promotion and of the per-predicate merge) that keeps `compact()` and the
/// merge worker's cycle from overlapping.
///
/// Both run one transaction that takes ACCESS EXCLUSIVE on the view of every
/// predicate it merges, held to commit, and then reads the views of *all*
/// predicates to rebuild the subject/object patterns.  One transaction holding
/// predicate A and waiting for the view of B while the other holds B and waits
/// for A is a deadlock (the user's `compact()` ended in ERROR, the worker's
/// cycle panicked).  `compact()` takes the lock exclusively; the worker takes it
/// shared with `pg_try_advisory_xact_lock_shared` and skips its cycle when
/// `compact()` holds it, so the worker never blocks, workers still run side by
/// side, and two `compact()` calls queue instead of deadlocking.
const MERGE_EXCLUSION_KEY: (i32, i32) = (0x5052, 0x4d58);

/// Worker side of [`MERGE_EXCLUSION_KEY`]: take it shared, until the end of the
/// transaction.  `false` means a `compact()` holds it: skip this cycle.
pub(crate) fn try_lock_merge_shared() -> bool {
    Spi::get_one_with_args::<bool>(
        "SELECT pg_try_advisory_xact_lock_shared($1, $2)",
        &[
            DatumWithOid::from(MERGE_EXCLUSION_KEY.0),
            DatumWithOid::from(MERGE_EXCLUSION_KEY.1),
        ],
    )
    .unwrap_or(None)
    .unwrap_or(false)
}

/// `compact()` side of [`MERGE_EXCLUSION_KEY`]: take it exclusively, waiting for
/// any worker cycle in progress, until the end of the transaction.
pub(super) fn lock_merge_exclusive() {
    Spi::run_with_args(
        "SELECT pg_advisory_xact_lock($1, $2)",
        &[
            DatumWithOid::from(MERGE_EXCLUSION_KEY.0),
            DatumWithOid::from(MERGE_EXCLUSION_KEY.1),
        ],
    )
    .unwrap_or_else(|e| pgrx::error!("compact: merge exclusion lock error: {e}"));
}
