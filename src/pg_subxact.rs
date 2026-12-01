//! Run a unit of work that may fail inside an internal subtransaction.
//!
//! Several places keep going after one item fails: a SHACL-SPARQL constraint
//! that cannot run, a JSON writeback row, one triple of a bulk confidence
//! update.  They used `std::panic::catch_unwind` for that.  It also catches the
//! pgrx panic that carries a PostgreSQL ERROR raised from C (a failed SQL
//! statement inside SPI, `statement_timeout`, `pg_cancel_backend`), and swallowing
//! that leaves the relation, snapshot and TupleDesc references of the aborted
//! call open and the cancel lost; on a PostgreSQL built with assertions the
//! backend aborts at COMMIT (FB-0377, FB-0447).
//!
//! `try_in_subxact` is the protocol PL/pgSQL uses for `BEGIN ... EXCEPTION`: the
//! work runs in a subtransaction, which is released when it succeeds and rolled
//! back, with everything it held, when it fails.  A cancel, a shutdown or an
//! assertion failure is not an item failure and goes on up after the rollback.

use pgrx::PgSqlErrorCode;
use pgrx::pg_sys;
use pgrx::pg_sys::panic::{CaughtError, ErrorReportWithLevel};
use std::any::Any;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};

/// SQLSTATEs that end the statement or the backend instead of failing one item.
fn ends_the_statement(code: PgSqlErrorCode) -> bool {
    matches!(
        code,
        PgSqlErrorCode::ERRCODE_QUERY_CANCELED
            | PgSqlErrorCode::ERRCODE_ADMIN_SHUTDOWN
            | PgSqlErrorCode::ERRCODE_CRASH_SHUTDOWN
            | PgSqlErrorCode::ERRCODE_CANNOT_CONNECT_NOW
            | PgSqlErrorCode::ERRCODE_ASSERT_FAILURE
    )
}

/// The SQLSTATE a caught payload carries, when it carries a PostgreSQL error.
fn payload_sqlstate(payload: &(dyn Any + Send)) -> Option<PgSqlErrorCode> {
    if let Some(caught) = payload.downcast_ref::<CaughtError>() {
        return match caught {
            CaughtError::PostgresError(r) | CaughtError::ErrorReport(r) => Some(r.sql_error_code()),
            CaughtError::RustPanic { .. } => None,
        };
    }
    payload
        .downcast_ref::<ErrorReportWithLevel>()
        .map(|r| r.sql_error_code())
}

/// Run `f` in an internal subtransaction.
///
/// `Ok` is its result, with the subtransaction released.  `Err` is the message of
/// the failure, with the subtransaction rolled back: nothing `f` wrote or held
/// survives, and the caller may carry on with the next item.  A cancel, a
/// shutdown or an assertion failure is re-raised after the rollback.
pub(crate) fn try_in_subxact<R>(f: impl FnOnce() -> R) -> Result<R, String> {
    // The protocol of PL/pgSQL's exec_stmt_block: the caller's memory context and
    // resource owner are restored on both paths, and the subtransaction is always
    // closed, by Release or by Rollback.
    // SAFETY: reads of the backend's current-context globals, on its only thread.
    let old_context = unsafe { pg_sys::CurrentMemoryContext };
    // SAFETY: as above.
    let old_owner = unsafe { pg_sys::CurrentResourceOwner };
    // SAFETY: called inside a transaction, from the backend's thread; paired with
    // the Release or the Rollback below.
    unsafe {
        pg_sys::BeginInternalSubTransaction(std::ptr::null());
        // Work runs in the caller's memory context, not the subtransaction's.
        pg_sys::MemoryContextSwitchTo(old_context);
        // A subtransaction starts with no active snapshot of its own, and a
        // read-only SPI call (pgrx `select`, `get_one`) runs on the active one:
        // give it one that sees what the caller has done so far.
        pg_sys::PushActiveSnapshot(pg_sys::GetTransactionSnapshot());
    }

    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(value) => {
            // SAFETY: closes the subtransaction opened above, with the snapshot
            // pushed above on top of its snapshot stack.
            unsafe {
                pg_sys::PopActiveSnapshot();
                pg_sys::ReleaseCurrentSubTransaction();
                pg_sys::MemoryContextSwitchTo(old_context);
                pg_sys::CurrentResourceOwner = old_owner;
            }
            Ok(value)
        }
        Err(payload) => {
            // pgrx has already copied and flushed the PostgreSQL error state when
            // it turned the longjmp into this panic.  The rollback drops the
            // snapshots of this subtransaction, ours included.
            // SAFETY: closes the subtransaction opened above; the memory context
            // is switched first, as the PG_CATCH of PL/pgSQL does.
            unsafe {
                pg_sys::MemoryContextSwitchTo(old_context);
                pg_sys::RollbackAndReleaseCurrentSubTransaction();
                pg_sys::MemoryContextSwitchTo(old_context);
                pg_sys::CurrentResourceOwner = old_owner;
            }
            if payload_sqlstate(payload.as_ref()).is_some_and(ends_the_statement) {
                resume_unwind(payload);
            }
            Err(crate::worker::describe_panic(&payload))
        }
    }
}
