//! NS-RL live monitoring stream tables — v0.110.0.
//!
//! Provides:
//! - `pg_ripple.enable_er_monitoring()` — idempotent: creates three stream tables
//! - `pg_ripple.disable_er_monitoring()` — drops the three stream tables if they exist

use pgrx::prelude::*;

#[pg_schema]
mod pg_ripple {
    use pgrx::prelude::*;

    // ── enable_er_monitoring() ────────────────────────────────────────────────

    /// Create the three ER live monitoring stream tables (idempotent).
    ///
    /// Created tables:
    /// - `_pg_ripple.er_unresolved_entities` — entities with no `owl:sameAs` link
    /// - `_pg_ripple.er_cluster_sizes`        — union-find cluster size statistics
    /// - `_pg_ripple.er_resolution_dashboard` — aggregate counts
    ///
    /// ```sql
    /// SELECT pg_ripple.enable_er_monitoring();
    /// ```
    #[pg_extern(schema = "pg_ripple")]
    pub fn enable_er_monitoring() {
        // ── er_unresolved_entities ────────────────────────────────────────────
        Spi::run(
            "CREATE TABLE IF NOT EXISTS _pg_ripple.er_unresolved_entities (
                entity_id    BIGINT      NOT NULL,
                entity_iri   TEXT,
                checked_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
                PRIMARY KEY (entity_id)
            )",
        )
        .unwrap_or_else(|e| {
            pgrx::warning!("enable_er_monitoring: could not create er_unresolved_entities: {e}")
        });

        Spi::run(
            "COMMENT ON TABLE _pg_ripple.er_unresolved_entities IS \
             'ER monitoring: entities with no owl:sameAs link (v0.110.0). \
              Refreshed every ~5 s by enable_er_monitoring().'",
        )
        .ok();

        // ── er_cluster_sizes ──────────────────────────────────────────────────
        Spi::run(
            "CREATE TABLE IF NOT EXISTS _pg_ripple.er_cluster_sizes (
                canon        BIGINT      NOT NULL,
                cluster_size BIGINT      NOT NULL,
                computed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
                PRIMARY KEY (canon)
            )",
        )
        .unwrap_or_else(|e| {
            pgrx::warning!("enable_er_monitoring: could not create er_cluster_sizes: {e}")
        });

        Spi::run(
            "COMMENT ON TABLE _pg_ripple.er_cluster_sizes IS \
             'ER monitoring: union-find cluster size statistics (v0.110.0). \
              Refreshed every ~30 s by enable_er_monitoring().'",
        )
        .ok();

        // ── er_resolution_dashboard ───────────────────────────────────────────
        Spi::run(
            "CREATE TABLE IF NOT EXISTS _pg_ripple.er_resolution_dashboard (
                id                  BIGSERIAL   PRIMARY KEY,
                pending_candidates  BIGINT      NOT NULL DEFAULT 0,
                blocked_merges      BIGINT      NOT NULL DEFAULT 0,
                total_sameas_links  BIGINT      NOT NULL DEFAULT 0,
                entity_clusters     BIGINT      NOT NULL DEFAULT 0,
                largest_cluster     BIGINT      NOT NULL DEFAULT 0,
                computed_at         TIMESTAMPTZ NOT NULL DEFAULT now()
            )",
        )
        .unwrap_or_else(|e| {
            pgrx::warning!("enable_er_monitoring: could not create er_resolution_dashboard: {e}")
        });

        Spi::run(
            "COMMENT ON TABLE _pg_ripple.er_resolution_dashboard IS \
             'ER monitoring: aggregate resolution statistics (v0.110.0). \
              Refreshed every ~10 s by enable_er_monitoring().'",
        )
        .ok();

        // ── Seed er_resolution_dashboard with current counts ──────────────────
        let owl_sameas = "http://www.w3.org/2002/07/owl#sameAs";
        let total_links: i64 = Spi::get_one_with_args::<i64>(
            "SELECT COUNT(*)::bigint
             FROM _pg_ripple.vp_rare vr
             JOIN _pg_ripple.dictionary dp ON dp.id = vr.p
             WHERE dp.value = $1",
            &[pgrx::datum::DatumWithOid::from(owl_sameas)],
        )
        .unwrap_or(None)
        .unwrap_or(0);

        Spi::run_with_args(
            "INSERT INTO _pg_ripple.er_resolution_dashboard
                 (pending_candidates, blocked_merges, total_sameas_links,
                  entity_clusters, largest_cluster, computed_at)
             VALUES (0, 0, $1, 0, 0, now())",
            &[pgrx::datum::DatumWithOid::from(total_links)],
        )
        .unwrap_or_else(|e| pgrx::warning!("enable_er_monitoring: could not seed dashboard: {e}"));
    }

    // ── disable_er_monitoring() ───────────────────────────────────────────────

    /// Drop the three ER monitoring stream tables if they exist (idempotent).
    ///
    /// ```sql
    /// SELECT pg_ripple.disable_er_monitoring();
    /// ```
    #[pg_extern(schema = "pg_ripple")]
    pub fn disable_er_monitoring() {
        for table in &[
            "_pg_ripple.er_unresolved_entities",
            "_pg_ripple.er_cluster_sizes",
            "_pg_ripple.er_resolution_dashboard",
        ] {
            let sql = format!("DROP TABLE IF EXISTS {table}");
            Spi::run(&sql).unwrap_or_else(|e| {
                pgrx::warning!("disable_er_monitoring: could not drop {table}: {e}")
            });
        }
    }
}

/// Prune ER monitoring tables older than `pg_ripple.er_monitoring_retention_days`.
///
/// Called by the merge background worker on each tick (worker 0 only).
/// Skips tables that don't exist yet (before `enable_er_monitoring()` is called).
/// The existence check is explicit: a PostgreSQL ERROR raised inside SPI does not
/// come back as an `Err` that could be ignored, it unwinds the worker transaction,
/// so a missing table would panic every cycle.
/// (M16-01 v0.116.0)
pub fn er_monitoring_prune() {
    let days = crate::gucs::storage::ER_MONITORING_RETENTION_DAYS.get();
    let interval = format!("{days} days");

    // (table, timestamp column): er_unresolved_entities uses checked_at, the
    // other two use computed_at.
    for (table, column) in [
        ("er_unresolved_entities", "checked_at"),
        ("er_cluster_sizes", "computed_at"),
        ("er_resolution_dashboard", "computed_at"),
    ] {
        let exists = Spi::get_one::<bool>(&format!(
            "SELECT to_regclass('_pg_ripple.{table}') IS NOT NULL"
        ))
        .ok()
        .flatten()
        .unwrap_or(false);
        if !exists {
            continue;
        }
        Spi::run_with_args(
            &format!("DELETE FROM _pg_ripple.{table} WHERE {column} < now() - $1::interval"),
            &[pgrx::datum::DatumWithOid::from(interval.as_str())],
        )
        .unwrap_or_else(|e| pgrx::warning!("er_monitoring_prune: could not prune {table}: {e}"));
    }
}

#[cfg(any(test, feature = "pg_test"))]
#[pgrx::pg_schema]
// A16-CQ: test helper — unwrap/expect are acceptable in test-only code.
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use pgrx::prelude::*;

    fn count(table: &str) -> i64 {
        Spi::get_one::<i64>(&format!("SELECT count(*)::bigint FROM _pg_ripple.{table}"))
            .unwrap()
            .unwrap_or(0)
    }

    /// Before `enable_er_monitoring()` the three tables do not exist; the
    /// merge worker still calls the prune on every cycle.  A PostgreSQL ERROR
    /// is not an `Err` that `.ok()` can swallow: it unwinds the whole worker
    /// transaction, so the prune must not touch a table that is not there.
    #[pg_test]
    fn test_er_monitoring_prune_without_tables_is_a_noop() {
        Spi::run("SELECT pg_ripple.disable_er_monitoring()").unwrap();
        assert!(
            Spi::get_one::<bool>("SELECT to_regclass('_pg_ripple.er_unresolved_entities') IS NULL")
                .unwrap()
                .unwrap_or(false),
            "precondition: er_unresolved_entities must not exist"
        );

        super::er_monitoring_prune();
    }

    /// Only the tables that exist are pruned, and only rows older than the
    /// retention window go.
    #[pg_test]
    fn test_er_monitoring_prune_deletes_expired_rows_only() {
        Spi::run("SELECT pg_ripple.enable_er_monitoring()").unwrap();
        Spi::run("TRUNCATE _pg_ripple.er_resolution_dashboard").unwrap();
        Spi::run(
            "INSERT INTO _pg_ripple.er_unresolved_entities (entity_id, checked_at) \
             VALUES (1, now() - interval '400 days'), (2, now())",
        )
        .unwrap();
        Spi::run(
            "INSERT INTO _pg_ripple.er_cluster_sizes (canon, cluster_size, computed_at) \
             VALUES (1, 2, now() - interval '400 days'), (2, 3, now())",
        )
        .unwrap();
        Spi::run(
            "INSERT INTO _pg_ripple.er_resolution_dashboard \
             (pending_candidates, blocked_merges, total_sameas_links, \
              entity_clusters, largest_cluster, computed_at) \
             VALUES (0, 0, 0, 0, 0, now() - interval '400 days'), (0, 0, 0, 0, 0, now())",
        )
        .unwrap();

        super::er_monitoring_prune();

        assert_eq!(count("er_unresolved_entities"), 1);
        assert_eq!(count("er_cluster_sizes"), 1);
        assert_eq!(count("er_resolution_dashboard"), 1);
    }

    /// A partial set (one table dropped by hand) must not abort the pruning
    /// of the others.
    #[pg_test]
    fn test_er_monitoring_prune_with_one_table_missing() {
        Spi::run("SELECT pg_ripple.enable_er_monitoring()").unwrap();
        Spi::run("DROP TABLE _pg_ripple.er_cluster_sizes").unwrap();
        Spi::run(
            "INSERT INTO _pg_ripple.er_unresolved_entities (entity_id, checked_at) \
             VALUES (1, now() - interval '400 days'), (2, now())",
        )
        .unwrap();

        super::er_monitoring_prune();

        assert_eq!(count("er_unresolved_entities"), 1);
    }
}
